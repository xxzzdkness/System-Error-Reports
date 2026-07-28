@echo off
setlocal EnableExtensions
set "SCRIPT=%~dp0CollectDiagnostics.ps1"
if not exist "%SCRIPT%" (
  echo Collector script not found: "%SCRIPT%"
  exit /b 10
)

fltmc >nul 2>&1
if errorlevel 1 (
  powershell.exe -NoProfile -ExecutionPolicy Bypass -Command "$p = Start-Process -FilePath 'powershell.exe' -Verb RunAs -Wait -PassThru -ArgumentList @('-NoProfile','-ExecutionPolicy','Bypass','-File',([char]34 + $env:SCRIPT + [char]34)); exit $p.ExitCode"
  goto :launcher_exit
)

powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%SCRIPT%"
exit /b %errorlevel%

:launcher_exit
exit /b %errorlevel%
