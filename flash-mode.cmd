@echo off
rem flash-mode portable launcher (double-click to open the GUI)
setlocal
set "PS=%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe"
if not exist "%PS%" set "PS=powershell.exe"
if "%~1"=="" (
  start "" /min "%PS%" -NoProfile -STA -ExecutionPolicy Bypass -WindowStyle Hidden -File "%~dp0flash-mode.ps1" -Mode Gui
) else (
  "%PS%" -NoProfile -STA -ExecutionPolicy Bypass -File "%~dp0flash-mode.ps1" %*
)
endlocal
