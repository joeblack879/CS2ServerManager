# Changelog

All notable changes to this project are documented in this file.

## [1.1.0] - 2026-12-29

### Added
- Setup & Installer tab that can take a new download from nothing to a running CS2 dedicated server.
- Automatic SteamCMD download, CS2 dedicated server install/update (app 730), live background log, self-update handling, and retries for common SteamCMD errors.
- Latest Metamod:Source 2.x Windows dev build and CounterStrikeSharp with runtime, resolved dynamically.
- Automatic `gameinfo.gi` Metamod repair after CS2 updates, plus a Repair Metamod after CS2 update button.
- Redeploy of the bundled CounterStrikeSharp plugins and configs.
- GSLT field for public internet servers (`+sv_setsteamaccount`).
- Windows Firewall Public/Private switch. Private limits traffic to LocalSubnet and Tailscale (`100.64.0.0/10`). Public opens game UDP. TCP/RCON stays LAN/Tailscale only. Only rules created by this app are changed.
- Router port-forward checklist for Public mode.
- Example settings file and expanded `.gitignore` for runtime data.

### Changed
- Default dedicated server folder is `.\cs2-server` beside the app. Existing installs are detected and can be reused.
- Hardcoded `C:\steamcmd` fallbacks were removed.
- Update CS2 now runs in the background through the installer instead of a separate console window.

## [1.0.0] - 2026-12-28

### Added
- Initial public release of the portable PowerShell + WPF CS2 LAN Server Manager and bundled plugins.
