@echo off
title Allow CS2 Server on Public networks
REM Sets the manager's own firewall rules to Public game access.
REM CS2 RCON uses TCP on the game port, so TCP stays limited to LocalSubnet and Tailscale.
net session >nul 2>&1
if %errorlevel% neq 0 (
  powershell -NoProfile -Command "Start-Process -FilePath '%~f0' -Verb RunAs"
  exit /b
)
powershell -NoProfile -Command "Get-NetFirewallRule -DisplayName 'CS2 Server Manager - Game UDP' -ErrorAction SilentlyContinue | Remove-NetFirewallRule -ErrorAction SilentlyContinue; New-NetFirewallRule -DisplayName 'CS2 Server Manager - Game UDP' -Direction Inbound -Action Allow -Protocol UDP -LocalPort 27015 -RemoteAddress Any -Description 'CS2 Server Manager rule' | Out-Null; foreach ($n in @('CS2 Server Manager - Game TCP','CS2 Server Manager - RCON TCP')) { Get-NetFirewallRule -DisplayName $n -ErrorAction SilentlyContinue | Remove-NetFirewallRule -ErrorAction SilentlyContinue }; New-NetFirewallRule -DisplayName 'CS2 Server Manager - Game TCP' -Direction Inbound -Action Allow -Protocol TCP -LocalPort 27015 -RemoteAddress LocalSubnet,100.64.0.0/10 -Description 'CS2 Server Manager rule' | Out-Null; New-NetFirewallRule -DisplayName 'CS2 Server Manager - RCON TCP' -Direction Inbound -Action Allow -Protocol TCP -LocalPort 27015 -RemoteAddress LocalSubnet,100.64.0.0/10 -Description 'CS2 Server Manager rule' | Out-Null; Get-NetFirewallRule -DisplayName 'CS2 Server Manager*' | Format-Table DisplayName,Enabled,Profile,Action -AutoSize"
echo.
echo Done. Game UDP 27015 is allowed from anywhere. TCP/RCON stays on LocalSubnet and Tailscale.
pause
