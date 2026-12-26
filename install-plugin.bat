@echo off
cd /d "%~dp0"
set "AGY=%LOCALAPPDATA%\agy\bin\agy.exe"
if not exist "%AGY%" set "AGY=agy"

echo Installing Quota Overlay plugin into Antigravity...
"%AGY%" plugin install "%~dp0."
if errorlevel 1 (
  echo.
  echo Note: If agy plugin install failed, copy this folder manually to:
  echo   %USERPROFILE%\.gemini\config\plugins\quota-overlay
  pause
  exit /b 1
)

echo Done! Starting overlay now...
start "" wscript.exe "%~dp0scripts\start.vbs"
timeout /t 2 /nobreak >nul
