@echo off
title Open CS2 Server firewall ports (Private)
net session >nul 2>&1
if %errorlevel% neq 0 (
  powershell -NoProfile -Command "Start-Process -FilePath '%~f0' -Verb RunAs"
  exit /b
)
powershell -NoProfile -Command "$rules = @(@{N='CS2 Server Manager - Game UDP';P='UDP'}, @{N='CS2 Server Manager - Game TCP';P='TCP'}, @{N='CS2 Server Manager - RCON TCP';P='TCP'}); foreach ($r in $rules) { Get-NetFirewallRule -DisplayName $r.N -ErrorAction SilentlyContinue | Remove-NetFirewallRule -ErrorAction SilentlyContinue; New-NetFirewallRule -DisplayName $r.N -Direction Inbound -Action Allow -Protocol $r.P -LocalPort 27015 -RemoteAddress LocalSubnet,100.64.0.0/10 -Description 'CS2 Server Manager rule' | Out-Null }; Write-Host 'Private firewall rules are in place. Game and RCON are limited to LocalSubnet and Tailscale.'"
echo.
pause
