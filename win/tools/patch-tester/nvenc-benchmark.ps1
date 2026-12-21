<#
.SYNOPSIS
    Runs a 3-stage NVENC benchmark and concurrency test using FFmpeg and saves the report.
#>
$ErrorActionPreference = 'Stop'

$env:Path = [System.Environment]::GetEnvironmentVariable('Path', 'Machine') + ';' +
            [System.Environment]::GetEnvironmentVariable('Path', 'User')

$ffmpegCmd = Get-Command 'ffmpeg' -ErrorAction SilentlyContinue
if (-not $ffmpegCmd) {
    Write-Host '[ERROR] ffmpeg.exe was not found in PATH!' -ForegroundColor Red
    exit 1
}
$ffmpeg = $ffmpegCmd.Source

$now = Get-Date
$timestampDisplay = $now.ToString('yyyy-MM-dd HH:mm:ss')
$timestampFile = $now.ToString('yyyy-MM-dd_HH-mm-ss')
$Host.UI.RawUI.WindowTitle = "NVENC Benchmark - $timestampDisplay"

$reportsDir = Join-Path $PSScriptRoot 'reports'
if (-not (Test-Path $reportsDir)) {
    New-Item -ItemType Directory -Path $reportsDir -Force | Out-Null
}
$logPath = Join-Path $reportsDir ("nvenc_benchmark_$timestampFile.txt")

$gpuInfo = (& nvidia-smi --query-gpu=name,driver_version --format=csv,noheader 2>$null)
if (-not $gpuInfo) {
    $gpuInfo = 'GPU/Driver not detected via nvidia-smi'
}

$lines = @()
$lines += '============================================================'
$lines += "TEST DATE: $timestampDisplay"
$lines += "HARDWARE / DRIVER: $gpuInfo"
$lines += '============================================================'

Write-Host '1/3 - RAW THROUGHPUT TEST (1 Single Stream - Preset P4)...' -ForegroundColor Cyan
$t1 = Measure-Command {
    & $ffmpeg -loglevel error -f lavfi -i color=c=blue:s=1920x1080:r=60 -t 10 `
        -vf format=nv12,hwupload_cuda -c:v h264_nvenc -preset p4 -f null -
}
$fpsPeak = [math]::Round(600 / $t1.TotalSeconds, 1)
$lines += "[1/3] Raw Throughput (1080p P4): $fpsPeak fps (~$([math]::Floor($fpsPeak / 30))x 1080p30 streams)"

$sessions = 15
$framesPerSession = 600
Write-Host "2/3 - CONCURRENCY TEST ($sessions Simultaneous Sessions)..." -ForegroundColor Cyan
$procs = 1..$sessions | ForEach-Object {
    Start-Process -NoNewWindow -PassThru -FilePath $ffmpeg -ArgumentList (
        "-loglevel error -f lavfi -i color=c=green:s=1920x1080:r=60 -frames:v $framesPerSession " +
        '-vf format=nv12,hwupload_cuda -c:v h264_nvenc -preset p4 -surfaces 8 -f null -'
    )
}
$t2 = Measure-Command { $procs | Wait-Process }
$failed = ($procs | Where-Object { $_.ExitCode -ne 0 }).Count
$succeeded = $sessions - $failed
$fpsTotal = [math]::Round(($succeeded * $framesPerSession) / $t2.TotalSeconds, 1)
$fpsAvg = if ($succeeded -gt 0) { [math]::Round($fpsTotal / $succeeded, 1) } else { 0 }

$lines += "[2/3] Concurrency ($sessions sessions): Succeeded = $succeeded | Failed = $failed | Time = $([math]::Round($t2.TotalSeconds, 2))s"
$lines += "      Aggregate FPS = $fpsTotal fps | Avg per Session = $fpsAvg fps"

Write-Host '3/3 - MAX QUALITY TEST (Preset P7 + Tune HQ + 2-Pass)...' -ForegroundColor Cyan
$t3 = Measure-Command {
    & $ffmpeg -loglevel error -f lavfi -i color=c=red:s=1920x1080:r=60 -t 10 `
        -vf format=nv12,hwupload_cuda -c:v h264_nvenc -preset p7 -tune hq -multipass fullres -f null -
}
$fpsQuality = [math]::Round(600 / $t3.TotalSeconds, 1)
$lines += "[3/3] Max Quality (1080p P7): $fpsQuality fps"
$lines += '============================================================'

$lines | ForEach-Object { Write-Host $_ -ForegroundColor White }
$lines | Out-File -FilePath $logPath -Encoding utf8
Write-Host "Report saved: $logPath" -ForegroundColor Green
