@echo off
title Update CS2 Dedicated Server
REM Updates the CS2 dedicated server in this folder with SteamCMD (anonymous login).
REM Looks for steamcmd.exe one folder up (e.g. C:\steamcmd\steamcmd.exe), then in this folder,
REM then at C:\steamcmd\steamcmd.exe. Edit STEAMCMD below if yours is somewhere else.
set "SERVER_DIR=%~dp0"
if "%SERVER_DIR:~-1%"=="\" set "SERVER_DIR=%SERVER_DIR:~0,-1%"
set "STEAMCMD=%SERVER_DIR%\..\steamcmd.exe"
if not exist "%STEAMCMD%" set "STEAMCMD=%SERVER_DIR%\steamcmd.exe"
if not exist "%STEAMCMD%" set "STEAMCMD=C:\steamcmd\steamcmd.exe"
if not exist "%STEAMCMD%" (
  echo Could not find steamcmd.exe. Edit update-cs2-server.bat and set STEAMCMD to its full path.
  pause
  exit /b 1
)
"%STEAMCMD%" +force_install_dir "%SERVER_DIR%" +login anonymous +app_update 730 validate +quit
echo.
echo SteamCMD finished. Check the messages above for success or errors.
if exist "%SERVER_DIR%\server.cfg" copy /Y "%SERVER_DIR%\server.cfg" "%SERVER_DIR%\game\csgo\cfg\server.cfg"
if exist "%SERVER_DIR%\patch-gameinfo.ps1" powershell -NoProfile -ExecutionPolicy Bypass -File "%SERVER_DIR%\patch-gameinfo.ps1"
pause
