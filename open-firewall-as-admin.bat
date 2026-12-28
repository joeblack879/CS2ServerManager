@echo off
title Open CS2 LAN firewall ports
net session >nul 2>&1
if %errorlevel% neq 0 (
  powershell -NoProfile -Command "Start-Process -FilePath '%~f0' -Verb RunAs"
  exit /b
)
powershell -NoProfile -Command "if (-not (Get-NetFirewallRule -DisplayName 'CS2 Dedicated Server LAN (UDP 27015)' -ErrorAction SilentlyContinue)) { New-NetFirewallRule -DisplayName 'CS2 Dedicated Server LAN (UDP 27015)' -Direction Inbound -Action Allow -Protocol UDP -LocalPort 27015 -Profile Private | Out-Null }; if (-not (Get-NetFirewallRule -DisplayName 'CS2 Dedicated Server LAN (TCP 27015)' -ErrorAction SilentlyContinue)) { New-NetFirewallRule -DisplayName 'CS2 Dedicated Server LAN (TCP 27015)' -Direction Inbound -Action Allow -Protocol TCP -LocalPort 27015 -Profile Private | Out-Null }; Write-Host 'Firewall rules are in place.'"
echo.
pause
