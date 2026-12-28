@echo off
title Allow CS2 LAN on Public networks
REM Optional: only needed if Windows treats your LAN as a Public network.
net session >nul 2>&1
if %errorlevel% neq 0 (
  powershell -NoProfile -Command "Start-Process -FilePath '%~f0' -Verb RunAs"
  exit /b
)
powershell -NoProfile -Command "Set-NetFirewallRule -DisplayName 'CS2 Dedicated Server LAN (UDP 27015)' -Profile Private,Public; Set-NetFirewallRule -DisplayName 'CS2 Dedicated Server LAN (TCP 27015)' -Profile Private,Public; Get-NetFirewallRule -DisplayName 'CS2 Dedicated Server LAN*' | Format-Table DisplayName,Enabled,Profile,Action -AutoSize"
echo.
echo Done. UDP and TCP 27015 are allowed on Private and Public networks.
pause
