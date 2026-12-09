@echo off
cd /d "%~dp0"
if not exist "%~dp0Patch.ps1" (
    echo "Patch.ps1" is not found next to this file.
    pause
    exit /b 1
)

if /i "%~1"=="-Test" (
    if not exist "%~dp0tools\patch-tester\nvenc-benchmark.ps1" (
        echo "tools\patch-tester\nvenc-benchmark.ps1" is not found.
        pause
        exit /b 1
    )
    powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0tools\patch-tester\nvenc-benchmark.ps1"
    goto :done
)

set "ARGS=%*"
if "%~1"=="" (
    set "ARGS=-Menu"
)

REM -ExecutionPolicy Bypass applies to this process only. Scripts downloaded as a zip
REM carry the Mark-of-the-Web, so the default policy would refuse to run them.
REM The policy setting itself is not changed.
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0Patch.ps1" %ARGS%

:done
set "RC=%ERRORLEVEL%"
if not "%RC%"=="0" (
    echo.
    echo Operation failed with exit code %RC%. See the messages above.
    pause
) else if "%~1"=="" (
    echo.
    pause
)
exit /b %RC%
