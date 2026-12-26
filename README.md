# quota-overlay
Compact always-on-top quota widget & plugin for **Google Antigravity** (Windows 10/11). Native WPF — zero dependencies.

## Features
- Live 5-hour (`1`), weekly (`2`), and hourly burn-rate (`Σ`) limits via `agy usage --json`
- Smooth 60 FPS animations & 30s auto-cycle
- Global hide/show hotkey (`Alt + H`)
- Auto-starts on Antigravity `SessionStart` with single-instance protection

## Setup
Requires [Antigravity CLI (`agy`)](https://antigravity.google/docs/getting-started/) signed in to your Google account:
```powershell
irm [https://antigravity.google/cli/install.ps1](https://antigravity.google/cli/install.ps1) | iex
& "$env:LOCALAPPDATA\agy\bin\agy.exe" login
```

## Install plugin
```powershell
git clone https://github.com/neawesome/quota-overlay
agy plugin install .\quota-overlay
```
Or download and run install-plugin.bat (scripts/start.vbs for standalone launch).
