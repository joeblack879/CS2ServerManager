@echo off
title Update CS2 Dedicated Server
REM Updates the CS2 dedicated server with SteamCMD (anonymous login).
REM Looks for steamcmd.exe in .\steamcmd beside this script, then in this folder,
REM then one folder up. The server folder defaults to .\cs2-server when that folder
REM already contains the dedicated server; otherwise this script's folder is used
REM if cs2.exe is already there.
set "MANAGER_DIR=%~dp0"
if "%MANAGER_DIR:~-1%"=="\" set "MANAGER_DIR=%MANAGER_DIR:~0,-1%"
set "SERVER_DIR=%MANAGER_DIR%\cs2-server"
if exist "%MANAGER_DIR%\game\bin\win64\cs2.exe" set "SERVER_DIR=%MANAGER_DIR%"
if not exist "%SERVER_DIR%" mkdir "%SERVER_DIR%"
set "STEAMCMD=%MANAGER_DIR%\steamcmd\steamcmd.exe"
if not exist "%STEAMCMD%" set "STEAMCMD=%MANAGER_DIR%\steamcmd.exe"
if not exist "%STEAMCMD%" set "STEAMCMD=%MANAGER_DIR%\..\steamcmd.exe"
if not exist "%STEAMCMD%" (
  echo Could not find steamcmd.exe. Use Setup ^& Installer in the Manager, or put SteamCMD in .\steamcmd\
  pause
  exit /b 1
)
"%STEAMCMD%" +force_install_dir "%SERVER_DIR%" +login anonymous +app_update 730 validate +quit
echo.
echo SteamCMD finished. Check the messages above for success or errors.
if exist "%MANAGER_DIR%\server.cfg" if not exist "%SERVER_DIR%\server.cfg" copy /Y "%MANAGER_DIR%\server.cfg" "%SERVER_DIR%\server.cfg"
if exist "%SERVER_DIR%\server.cfg" if exist "%SERVER_DIR%\game\csgo\cfg" copy /Y "%SERVER_DIR%\server.cfg" "%SERVER_DIR%\game\csgo\cfg\server.cfg"
if exist "%MANAGER_DIR%\patch-gameinfo.ps1" powershell -NoProfile -ExecutionPolicy Bypass -File "%MANAGER_DIR%\patch-gameinfo.ps1" -GameInfoPath "%SERVER_DIR%\game\csgo\gameinfo.gi"
pause
