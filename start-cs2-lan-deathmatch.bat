@echo off
title CS2 LAN Deathmatch
REM Simple command-line start (the Manager GUI is the recommended way).
REM Change the map by editing +map below. Examples: de_dust2, de_mirage, de_inferno, de_nuke, de_ancient, de_anubis
REM Change the mode by editing +game_alias below. Examples: deathmatch, competitive, casual, wingman
REM Connect on this PC in the CS2 console: connect localhost:27015
REM Connect from other PCs on the LAN: connect <this PC's LAN IP>:27015
cd /d "%~dp0"
set "SERVER_DIR=%~dp0"
if exist "%~dp0cs2-server\game\bin\win64\cs2.exe" set "SERVER_DIR=%~dp0cs2-server\"
"%SERVER_DIR%game\bin\win64\cs2.exe" -dedicated -console -usercon -port 27015 +sv_lan 1 +game_alias deathmatch +map de_dust2 +exec server.cfg
pause
