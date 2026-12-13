@echo off
setlocal
set "HAPP_BRIDGE_PATH=%~dp0src\HappBridge.ps1"
"%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe" -NoProfile -Command "try { Start-Process -FilePath ($PSHOME + '\powershell.exe') -ArgumentList ('-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File ' + [char]34 + $env:HAPP_BRIDGE_PATH + [char]34 + ' -Restore') -Verb RunAs -ErrorAction Stop } catch { exit 1 }" <nul
