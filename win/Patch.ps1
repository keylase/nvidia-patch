<#
.SYNOPSIS
    Auto-detects Windows platform and NVIDIA driver version, then applies NVENC .1337 patches.
.DESCRIPTION
    Patches System32\nvencodeapi64.dll and SysWOW64\nvencodeapi.dll with automatic backups under
    win\backup\<version>\. Supports -Beta bytecode scanning (reusing BYTECODE_GENERATIONS from
    win/tools/autopatch/autopatch.py), -Rollback, -DryRun, and interactive -Menu.
#>
[CmdletBinding()]
param(
    [string]$DriverVersion,
    [string]$Platform,
    [switch]$DryRun,
    [switch]$Rollback,
    [switch]$Beta,
    [switch]$Menu
)

$ErrorActionPreference = 'Stop'

function Request-Elevation {
    param([string]$ScriptPath, [hashtable]$BoundParams)
    $argsOut = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$ScriptPath`"")
    foreach ($k in $BoundParams.Keys) {
        $v = $BoundParams[$k]
        if ($v -is [System.Management.Automation.SwitchParameter] -or $v -is [bool]) {
            if ([bool]$v) { $argsOut += "-$k" }
        } else {
            $argsOut += "-$k", "`"$v`""
        }
    }
    Write-Host 'Requesting Administrator privileges...' -ForegroundColor Yellow
    $p = Start-Process -FilePath 'powershell.exe' -ArgumentList ($argsOut -join ' ') -Verb RunAs -Wait -PassThru
    exit $p.ExitCode
}

function Get-WindowsPlatformDir {
    $os = [System.Environment]::OSVersion.Version
    $instType = (Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion' -Name InstallationType -EA SilentlyContinue).InstallationType
    if (-not $instType -or $instType -eq 'Client') {
        if ($os.Major -ge 10) { return 'win10_x64' }
        return 'win7_x64'
    }
    if ($os.Major -lt 10) { return 'ws2012_x64' }
    if ($os.Build -lt 17763) { return 'ws2016_x64' }
    if ($os.Build -lt 20348) { return 'ws2019_x64' }
    return 'ws2022_x64'
}

function Get-InstalledDriverVersion {
    $smi = Get-Command 'nvidia-smi' -EA SilentlyContinue
    if ($smi) {
        $out = & $smi.Source --query-gpu=driver_version --format=csv,noheader 2>$null
        if ($LASTEXITCODE -eq 0 -and $out) {
            $ver = ($out | Select-Object -First 1).Trim()
            if ($ver -match '^\d+\.\d+$') { return $ver }
        }
    }
    $dll = Join-Path $env:WINDIR 'System32\nvencodeapi64.dll'
    if ((Test-Path $dll) -and ((Get-Item $dll).VersionInfo.FileVersion -match '\d+\.\d+\.(\d+)\.(\d+)')) {
        $raw = $Matches[1] + $Matches[2].PadLeft(4, '0')
        if ($raw.Length -ge 5) {
            $t = $raw.Substring($raw.Length - 5)
            return $t.Substring(0, 3) + '.' + $t.Substring(3, 2)
        }
    }
    throw 'Unable to auto-detect NVIDIA driver version. Pass -DriverVersion explicitly.'
}

function Resolve-PatchDirectory {
    param([string]$PlatformRoot, [string]$Version)
    $direct = Join-Path $PlatformRoot $Version
    if (Test-Path $direct -PathType Container) { return $direct }

    $hits = @("nsd_$Version", "quadro_$Version", "rtx_$Version") |
        ForEach-Object { Join-Path $PlatformRoot $_ } |
        Where-Object { Test-Path $_ -PathType Container }
    if ($hits.Count -eq 1) { return $hits[0] }
    if ($hits.Count -gt 1) {
        throw "Multiple variants found for $Version ($((($hits | ForEach-Object { Split-Path $_ -Leaf }) -join ', '))). Pass -DriverVersion."
    }
    return $null
}

function Convert-RvaToFileOffset {
    param([byte[]]$PeBytes, [long]$Rva)
    if ($PeBytes.Length -lt 0x40 -or $PeBytes[0] -ne 0x4D -or $PeBytes[1] -ne 0x5A) { return $null }
    $pe = [BitConverter]::ToInt32($PeBytes, 0x3C)
    if ($pe -lt 0 -or ($pe + 24) -gt $PeBytes.Length -or $PeBytes[$pe] -ne 0x50 -or $PeBytes[$pe + 1] -ne 0x45) { return $null }

    $numSec = [BitConverter]::ToUInt16($PeBytes, $pe + 6)
    $optSize = [BitConverter]::ToUInt16($PeBytes, $pe + 20)
    $secTable = $pe + 24 + $optSize
    for ($i = 0; $i -lt $numSec; $i++) {
        $s = $secTable + ($i * 40)
        if (($s + 40) -gt $PeBytes.Length) { break }
        $vSize = [BitConverter]::ToUInt32($PeBytes, $s + 8)
        $vAddr = [BitConverter]::ToUInt32($PeBytes, $s + 12)
        $rSize = [BitConverter]::ToUInt32($PeBytes, $s + 16)
        $rPtr  = [BitConverter]::ToUInt32($PeBytes, $s + 20)
        if ($Rva -ge $vAddr -and $Rva -lt ($vAddr + [Math]::Max($vSize, $rSize))) {
            return ($Rva - $vAddr + $rPtr)
        }
    }
    return $null
}

function Resolve-1337Patch {
    param([byte[]]$DllBytes, [string]$PatchFilePath)
    $lines = Get-Content -Path $PatchFilePath -Encoding ASCII
    if (-not $lines -or $lines.Count -lt 2 -or -not $lines[0].Trim().StartsWith('>')) {
        throw "Invalid .1337 file: $PatchFilePath"
    }
    $entries = foreach ($line in $lines[1..($lines.Count - 1)]) {
        $t = $line.Trim()
        if (-not $t) { continue }
        if ($t -notmatch '^([0-9A-Fa-f]+):([0-9A-Fa-f]{2})->([0-9A-Fa-f]{2})$') {
            throw "Unrecognized line in ${PatchFilePath}: '$t'"
        }
        [PSCustomObject]@{ Addr = [Convert]::ToInt64($Matches[1], 16); Old = [Convert]::ToByte($Matches[2], 16); New = [Convert]::ToByte($Matches[3], 16) }
    }

    # Try PE RVA-to-file-offset first (standard for autopatch .1337), then raw file offset fallback
    foreach ($useRva in @($true, $false)) {
        $mapped = @(); $valid = $true
        foreach ($e in $entries) {
            $off = if ($useRva) { Convert-RvaToFileOffset -PeBytes $DllBytes -Rva $e.Addr } else { $e.Addr }
            if ($null -eq $off -or $off -lt 0 -or $off -ge $DllBytes.Length) { $valid = $false; break }
            $mapped += [PSCustomObject]@{ Offset = [int]$off; OldByte = $e.Old; NewByte = $e.New }
        }
        if (-not $valid) { continue }
        $isOrig = ($mapped | Where-Object { $DllBytes[$_.Offset] -ne $_.OldByte }).Count -eq 0
        $isNew  = ($mapped | Where-Object { $DllBytes[$_.Offset] -ne $_.NewByte }).Count -eq 0
        if ($isOrig -or $isNew) {
            return [PSCustomObject]@{ Mapped = $mapped; IsPatched = $isNew; IsOriginal = $isOrig }
        }
    }
    return [PSCustomObject]@{ Mapped = @(); IsPatched = $false; IsOriginal = $false }
}

function Get-BytecodeGenerations {
    $autopatch = Join-Path $PSScriptRoot 'tools\autopatch\autopatch.py'
    if (-not (Test-Path $autopatch)) { throw "Missing autopatch.py at $autopatch" }
    $src = Get-Content -Path $autopatch -Raw
    if ($src -notmatch '(?s)BYTECODE_GENERATIONS\s*=\s*\((.*?)\n\)') {
        throw "Could not parse BYTECODE_GENERATIONS from $autopatch"
    }
    $block = $Matches[1]
    $pairs = [regex]::Matches($block, '\(\s*"([0-9A-Fa-f]+)"\s*,\s*"([0-9A-Fa-f]+)"\s*\)')
    $list = foreach ($m in $pairs) {
        @{ Search = $m.Groups[1].Value; Replace = $m.Groups[2].Value }
    }
    if ($list.Count -eq 0) { throw "No bytecode pairs parsed from $autopatch" }
    return $list
}

function Find-BytePatternOffsets {
    param([byte[]]$Data, [byte[]]$Pattern)
    $hits = @(); $first = $Pattern[0]; $limit = $Data.Length - $Pattern.Length
    for ($i = 0; $i -le $limit; $i++) {
        if ($Data[$i] -ne $first) { continue }
        $ok = $true
        for ($j = 1; $j -lt $Pattern.Length; $j++) {
            if ($Data[$i + $j] -ne $Pattern[$j]) { $ok = $false; break }
        }
        if ($ok) { $hits += $i; if ($hits.Count -gt 1) { break } }
    }
    return $hits
}

function Set-SystemFileWritable {
    param([string]$FilePath)
    & takeown.exe /F $FilePath /A | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "takeown failed on $FilePath (exit $LASTEXITCODE)" }
    & icacls.exe $FilePath /grant '*S-1-5-32-544:F' | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "icacls failed on $FilePath (exit $LASTEXITCODE)" }
}

function Write-PatchedDll {
    param([string]$DllPath, [byte[]]$Bytes, [object[]]$Mapped, [string]$BackupDir, [switch]$DryRun)
    if ($DryRun) { Write-Host "  [DRY-RUN] Ready to patch ($($Mapped.Count) bytes)." -ForegroundColor Yellow; return }
    if (-not (Test-Path $BackupDir)) { New-Item -ItemType Directory -Path $BackupDir -Force | Out-Null }
    $bak = Join-Path $BackupDir ("$(Split-Path $DllPath -Leaf).bak")
    if (-not (Test-Path $bak)) { Copy-Item $DllPath $bak -Force; Write-Host "  Backup saved: $bak" -ForegroundColor Gray }
    Set-SystemFileWritable -FilePath $DllPath
    foreach ($e in $Mapped) { $Bytes[$e.Offset] = $e.NewByte }
    [System.IO.File]::WriteAllBytes($DllPath, $Bytes)
    Write-Host "  [OK] Patch applied ($($Mapped.Count) bytes)." -ForegroundColor Green
}

function Invoke-DllPatch {
    param([string]$DllPath, [string]$PatchFilePath, [string]$BackupDir, [switch]$DryRun)
    Write-Host "`nTarget: $DllPath`nPatch : $PatchFilePath" -ForegroundColor Cyan
    if (-not (Test-Path $DllPath)) { throw "Target DLL not found: $DllPath" }
    $bytes = [System.IO.File]::ReadAllBytes($DllPath)
    $res = Resolve-1337Patch -DllBytes $bytes -PatchFilePath $PatchFilePath
    if ($res.IsPatched) { Write-Host '  [OK] Already patched.' -ForegroundColor Green; return }
    if (-not $res.IsOriginal) { throw "Byte mismatch in $DllPath for $PatchFilePath." }
    Write-PatchedDll -DllPath $DllPath -Bytes $bytes -Mapped $res.Mapped -BackupDir $BackupDir -DryRun:$DryRun
}

function Invoke-BetaBytecodePatch {
    param([string]$DllPath, [string]$BackupDir, [object[]]$Generations, [switch]$DryRun)
    Write-Host "`nTarget: $DllPath" -ForegroundColor Cyan
    Write-Host 'Mode  : Beta auto-patch (bytecode signature scan)' -ForegroundColor Yellow
    if (-not (Test-Path $DllPath)) { throw "Target DLL not found: $DllPath" }
    $bytes = [System.IO.File]::ReadAllBytes($DllPath)

    foreach ($g in $Generations) {
        $sBytes = [byte[]]@(); for ($i = 0; $i -lt $g.Search.Length; $i += 2) { $sBytes += [Convert]::ToByte($g.Search.Substring($i, 2), 16) }
        $rBytes = [byte[]]@(); for ($i = 0; $i -lt $g.Replace.Length; $i += 2) { $rBytes += [Convert]::ToByte($g.Replace.Substring($i, 2), 16) }

        $orig = Find-BytePatternOffsets -Data $bytes -Pattern $sBytes
        if ($orig.Count -eq 1) {
            $mapped = for ($i = 0; $i -lt $sBytes.Length; $i++) {
                if ($sBytes[$i] -ne $rBytes[$i]) { [PSCustomObject]@{ Offset = $orig[0] + $i; OldByte = $sBytes[$i]; NewByte = $rBytes[$i] } }
            }
            Write-Host ("  Matched signature $($g.Search) at 0x{0:X}" -f $orig[0]) -ForegroundColor Gray
            Write-PatchedDll -DllPath $DllPath -Bytes $bytes -Mapped $mapped -BackupDir $BackupDir -DryRun:$DryRun
            return
        }
        $patched = Find-BytePatternOffsets -Data $bytes -Pattern $rBytes
        if ($patched.Count -eq 1) {
            Write-Host ("  [OK] Already patched (signature matched at 0x{0:X})." -f $patched[0]) -ForegroundColor Green
            return
        }
    }
    throw "No known NVENC bytecode signature matched unambiguously in $DllPath."
}

function Invoke-Rollback {
    param([string]$BackupDir, [string[]]$TargetDlls, [switch]$DryRun)
    if (-not (Test-Path $BackupDir)) { throw "Backup directory not found: $BackupDir" }
    foreach ($dll in $TargetDlls) {
        $bak = Join-Path $BackupDir ("$(Split-Path $dll -Leaf).bak")
        if (-not (Test-Path $bak)) { Write-Host "  [SKIP] No backup: $bak" -ForegroundColor Yellow; continue }
        if ($DryRun) { Write-Host "  [DRY-RUN] Would restore $bak -> $dll" -ForegroundColor Yellow; continue }
        Set-SystemFileWritable -FilePath $dll
        Copy-Item $bak $dll -Force
        Write-Host "  [OK] Restored $dll" -ForegroundColor Green
    }
}

function Confirm-MenuAction {
    param([string]$Title, [string[]]$Warnings, [ConsoleColor]$Color = [ConsoleColor]::Yellow)
    Write-Host "`n[WARNING] $Title" -ForegroundColor $Color
    foreach ($w in $Warnings) { Write-Host "  - $w" -ForegroundColor $Color }
    return ((Read-Host "`nAre you sure you want to continue? [y/N]").Trim() -match '^(y|yes)$')
}

function Get-PatchStatusSummary {
    param([string[]]$TargetDlls, [string]$PatchDir)
    $states = @()
    $gens = if (-not $PatchDir) { Get-BytecodeGenerations } else { $null }

    for ($idx = 0; $idx -lt $TargetDlls.Count; $idx++) {
        $dll = $TargetDlls[$idx]
        if (-not (Test-Path $dll)) { $states += 'missing'; continue }
        $bytes = [System.IO.File]::ReadAllBytes($dll)

        if ($PatchDir) {
            $pFile = Join-Path $PatchDir ($(if ($idx -eq 0) { 'nvencodeapi64.1337' } else { 'nvencodeapi.1337' }))
            if (-not (Test-Path $pFile)) { $states += 'unknown'; continue }
            $res = Resolve-1337Patch -DllBytes $bytes -PatchFilePath $pFile
            if ($res.IsPatched) { $states += 'patched' }
            elseif ($res.IsOriginal) { $states += 'unpatched' }
            else { $states += 'unknown' }
        } else {
            $found = 'unknown'
            foreach ($g in $gens) {
                $sBytes = [byte[]]@(); for ($i = 0; $i -lt $g.Search.Length; $i += 2) { $sBytes += [Convert]::ToByte($g.Search.Substring($i, 2), 16) }
                $rBytes = [byte[]]@(); for ($i = 0; $i -lt $g.Replace.Length; $i += 2) { $rBytes += [Convert]::ToByte($g.Replace.Substring($i, 2), 16) }
                if ((Find-BytePatternOffsets -Data $bytes -Pattern $rBytes).Count -eq 1) { $found = 'patched'; break }
                if ((Find-BytePatternOffsets -Data $bytes -Pattern $sBytes).Count -eq 1) { $found = 'unpatched'; break }
            }
            $states += $found
        }
    }

    if (($states | Where-Object { $_ -ne 'patched' }).Count -eq 0)   { return @{ Text = 'Patched (Session limit removed)'; Color = [ConsoleColor]::Green } }
    if (($states | Where-Object { $_ -ne 'unpatched' }).Count -eq 0) { return @{ Text = 'Unpatched (Session limit active)'; Color = [ConsoleColor]::Yellow } }
    if (($states -contains 'patched') -and ($states -contains 'unpatched')) { return @{ Text = 'Partially patched (x64/x86 mismatch)'; Color = [ConsoleColor]::Yellow } }
    return @{ Text = 'Unknown (Modified or unrecognized DLL)'; Color = [ConsoleColor]::DarkGray }
}

function Show-InteractiveMenu {
    param([string]$PlatformName, [string]$VersionName, [bool]$IsSupported, [hashtable]$PatchStatus)
    Write-Host '============================================' -ForegroundColor Cyan
    Write-Host ' NVIDIA NVENC Patch - Windows' -ForegroundColor Cyan
    Write-Host '============================================' -ForegroundColor Cyan
    Write-Host "  Platform       : $PlatformName" -ForegroundColor White
    Write-Host "  Driver Version : $VersionName" -ForegroundColor White
    if ($IsSupported) { Write-Host '  Support Status : Officially supported' -ForegroundColor Green }
    else              { Write-Host '  Support Status : Not officially supported' -ForegroundColor Red }
    Write-Host '  Patch Status   : ' -NoNewline -ForegroundColor White
    Write-Host $PatchStatus.Text -ForegroundColor $PatchStatus.Color
    Write-Host '--------------------------------------------' -ForegroundColor DarkGray

    if ($IsSupported) {
        Write-Host '  [1] Apply NVENC Patch ' -NoNewline -ForegroundColor White
        Write-Host '(Officially supported)' -ForegroundColor Green
    } else {
        Write-Host '  [1] Apply NVENC Patch (Not officially supported - disabled)' -ForegroundColor DarkGray
    }
    Write-Host '  [2] Rollback (Restore Original DLLs)' -ForegroundColor White
    Write-Host '  [3] Dry-Run (Check Status Only)' -ForegroundColor White
    Write-Host '  [4] Test NVENC (Run Benchmark)' -ForegroundColor White
    $betaLabel = if ($IsSupported) { '  [5] Beta Auto-Patch (Experimental)' } else { '  [5] Beta Auto-Patch (Experimental - Only option for unsupported driver)' }
    Write-Host $betaLabel -ForegroundColor Red
    Write-Host ''

    $valid = if ($IsSupported) { @('1','2','3','4','5') } else { @('2','3','4','5') }
    while ($true) {
        $c = (Read-Host ($(if ($IsSupported) { 'Select an option [1-5]: ' } else { 'Select an option [2-5]: ' }))).Trim()
        if ($valid -contains $c) { return $c }
        Write-Host "Invalid selection '$c'. Choose one of: $($valid -join ', ')." -ForegroundColor Yellow
    }
}

# --- Main ---

$winRoot = $PSScriptRoot
$detectedPlatform = if ($Platform) { $Platform } else { Get-WindowsPlatformDir }
$detectedVersion  = if ($DriverVersion) { $DriverVersion } else { Get-InstalledDriverVersion }
$patchDir         = Resolve-PatchDirectory -PlatformRoot (Join-Path $winRoot $detectedPlatform) -Version $detectedVersion
$isSupported      = ($null -ne $patchDir)

$targetDlls       = @((Join-Path $env:WINDIR 'System32\nvencodeapi64.dll'), (Join-Path $env:WINDIR 'SysWOW64\nvencodeapi.dll'))

if ($Menu) {
    $patchStatus = Get-PatchStatusSummary -TargetDlls $targetDlls -PatchDir $patchDir
    $sel = Show-InteractiveMenu -PlatformName $detectedPlatform -VersionName $detectedVersion -IsSupported $isSupported -PatchStatus $patchStatus
    switch ($sel) {
        '1' {
            if (-not (Confirm-MenuAction -Title 'Applying Official NVENC Patch' -Color Yellow -Warnings @(
                'Modifies signed NVIDIA system DLLs in System32 and SysWOW64.',
                'Close apps using NVENC (OBS, Discord, browsers, Plex) before continuing.',
                "A backup will be saved under win\backup\$detectedVersion\ for rollback."
            ))) { Write-Host 'Operation cancelled.' -ForegroundColor Gray; exit 0 }
        }
        '2' {
            $bakCheck = Join-Path (Join-Path $winRoot 'backup') $detectedVersion
            if (-not (Test-Path $bakCheck)) {
                Write-Host "`n[INFO] No backup found for driver $detectedVersion ($bakCheck). Nothing to roll back." -ForegroundColor Yellow
                exit 0
            }
            if (-not (Confirm-MenuAction -Title 'Rolling Back to Original DLLs' -Color Yellow -Warnings @(
                'Restores backed-up originals and re-enables the NVENC session limit.'
            ))) { Write-Host 'Operation cancelled.' -ForegroundColor Gray; exit 0 }
            $Rollback = $true
        }
        '3' { $DryRun = $true; if (-not $isSupported) { $Beta = $true } }
        '4' {
            $bench = Join-Path $winRoot 'tools\patch-tester\nvenc-benchmark.ps1'
            if (-not (Test-Path $bench)) { Write-Host "[ERROR] Not found: $bench" -ForegroundColor Red; exit 1 }
            & $bench; exit $LASTEXITCODE
        }
        '5' {
            if (-not (Confirm-MenuAction -Title 'EXPERIMENTAL: Beta Auto-Patch' -Color Red -Warnings @(
                'Patches system DLLs using heuristic bytecode matching without an official .1337 file.',
                'An incompatible driver may break NVENC until rolled back or reinstalled.',
                "A backup will be saved under win\backup\$detectedVersion\ for rollback."
            ))) { Write-Host 'Operation cancelled.' -ForegroundColor Gray; exit 0 }
            $Beta = $true
        }
    }
    Write-Host ''
}

$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $DryRun -and -not $isAdmin) {
    $fwd = @{}; foreach ($k in $PSBoundParameters.Keys) { if ($k -ne 'Menu') { $fwd[$k] = $PSBoundParameters[$k] } }
    if ($Rollback) { $fwd['Rollback'] = $true }
    if ($Beta)     { $fwd['Beta'] = $true }
    Request-Elevation -ScriptPath $PSCommandPath -BoundParams $fwd
}

Write-Host "Platform      : $detectedPlatform`nDriver Version: $detectedVersion" -ForegroundColor White
$backupDir  = Join-Path (Join-Path $winRoot 'backup') $detectedVersion

try {
    if ($Rollback) { Invoke-Rollback -BackupDir $backupDir -TargetDlls $targetDlls -DryRun:$DryRun; exit 0 }
    if ($Beta) {
        if ($patchDir) { Write-Host "Note: Official patch folder exists ($patchDir), running Beta scan as requested." -ForegroundColor Yellow }
        $gens = Get-BytecodeGenerations
        foreach ($dll in $targetDlls) { Invoke-BetaBytecodePatch -DllPath $dll -BackupDir $backupDir -Generations $gens -DryRun:$DryRun }
        Write-Host "`nDone. Run option [4] Test NVENC in RunPatch.bat to verify." -ForegroundColor Green
        exit 0
    }
    if (-not $patchDir) {
        throw "Unsupported driver '$detectedVersion' (no .1337 folder under '$detectedPlatform'). Re-run with -Beta or choose [5] Beta Auto-Patch in RunPatch.bat."
    }

    Write-Host "Patch Folder  : $patchDir" -ForegroundColor White
    Invoke-DllPatch -DllPath $targetDlls[0] -PatchFilePath (Join-Path $patchDir 'nvencodeapi64.1337') -BackupDir $backupDir -DryRun:$DryRun
    Invoke-DllPatch -DllPath $targetDlls[1] -PatchFilePath (Join-Path $patchDir 'nvencodeapi.1337')   -BackupDir $backupDir -DryRun:$DryRun
    Write-Host "`nDone." -ForegroundColor Green
} catch {
    Write-Host "`n[ERROR] $($_.Exception.Message)" -ForegroundColor Red
    Write-Host 'If a DLL is locked in memory, close apps using NVENC (OBS, Discord, browsers, Plex) and retry.' -ForegroundColor Yellow
    exit 1
}
