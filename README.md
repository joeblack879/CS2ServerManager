# CS2 LAN Server Manager

Host a private **Counter-Strike 2** night with friends and family without fighting config files, RCON passwords, or Workshop map IDs. **CS2 LAN Server Manager** is a portable Windows control panel for a CS2 LAN dedicated server, bundled with six custom CounterStrikeSharp plugins that turn a regular LAN match into a playground: HL2DM-style SLAM tripmines, live X-Ray, gravity and speed sliders, a Quake/UT chat soundboard, fun loadouts, and automatic map rotation.

Double-click the launcher, pick a map, and share a `connect` command. The Manager auto-detects your LAN IP, generates its own RCON password on first run, and keeps vanilla CS2 movement defaults intact even after Workshop maps try to rewrite them.

![CS2 Server Manager](docs/screenshot-manager.png)

---

## Download

Get the latest ready-to-run ZIP from GitHub Releases:

**[https://github.com/joeblack879/CS2ServerManager/releases/latest](https://github.com/joeblack879/CS2ServerManager/releases/latest)**

Source, plugin C# projects, and this README also live in the repository:

**[https://github.com/joeblack879/CS2ServerManager](https://github.com/joeblack879/CS2ServerManager)**

A copy-paste Steam Guide / Discussion post is in [`STEAM-GUIDE-POST.txt`](STEAM-GUIDE-POST.txt).

---

## Why it makes LAN nights easy (and fun)

Setting up a CS2 dedicated server usually means SteamCMD, Metamod, CounterStrikeSharp, firewall rules, and a pile of console commands. This Manager puts the whole match in one 1280×940 window:

- Start, stop, restart, and update the dedicated server
- See **This PC** and **LAN** `connect` commands with one-click Copy buttons
- Switch Deathmatch, Casual, Competitive, or Wingman, then load any built-in or Workshop map
- Flip fun rules live: X-Ray, SLAMs, gravity, player speed, weapons, and grenades

Then the custom plugins do the party tricks.

### HL2DM SLAM Tripmines (`SlamMines`)

Wall-mounted laser tripmines and satchel charges inspired by **Half-Life 2: Deathmatch**.

- Hold **F** for 1 second while aiming at a nearby wall or surface to plant a laser tripmine
- Hold **F** away from walls to drop a remote satchel
- Quick-tap **F** (or type `!det`) to detonate
- Lethal blast with proper kill-feed credit to the planter — no more suicide credit
- `!slams` shows how many you have left
- Toggle SLAMs on or off from the Manager (`SLAMs: ON`)

### One-Click X-Ray Through Walls (`AllPlayerXray`)

Toggle full-server X-Ray live mid-match from the Manager. Everyone sees every player and bot through walls until you turn it off. Console: `css_xray_all 1/0`.

### Live Gravity & Player Speed Sliders (`PlayerSpeed`)

Dial in low-gravity moon jumps or faster/slower movement without restarting.

- Gravity presets include **200 Moon**, **230 Scoutsman**, **400 Low**, and **800 Normal**
- Player Speed runs from **0.5x** to **3.0x** (default **1.0x**)
- Changes apply live from the sliders
- The plugin automatically protects vanilla CS2 movement defaults so Workshop maps cannot permanently break strafe speed

### Quake/UT Announcer & Chat Soundboard (`ChatSoundboard`)

Trigger **76+** classic Quake/UT male and female announcer clips and bomb countdowns right from in-game chat:

- `!godlike`, `!monsterkill`, `!holyshit`, `!headshot`, `!firstblood`, `!rampage`, `!wickedsick`
- Female pack: `!fgodlike`, `!fmonsterkill`, `!pentakill`, and more
- Bomb countdown: `!bomb10`, `!bomb5`, `!bomb1`
- Type `!sounds` to list every trigger
- 5 second cooldown so the announcer stays fun
- Optional custom sound packs via `ChatSoundboard.json`

The built-in list uses the Quake Sounds Workshop addon **3461824328**. Custom sounds from your own Workshop sound addon can be added in the plugin config (see below).

### Unified Tabbed Map Browser with Live Screenshots

Browse built-in CS2 maps and Workshop maps in one place:

- Category tabs: **All**, **Original CS2**, **Workshop CS2**, **Workshop HL2DM**, **Versus** (1v1 / 1v1v1 / arenas)
- Search, thumbnails, hover/preview card, and a large screenshot pane
- Automatic background thumbnail caching from Steam into a `map-previews` folder
- Add a Workshop map by pasting a Workshop URL or ID

### One-Click Game Mode Switching & Workshop Map Loading

Pick **Deathmatch**, **Casual**, **Competitive**, or **Wingman**, then click **Load Map**. The Manager syncs `game_type` / `game_mode` before switching to any built-in or Workshop map, so you can play a Workshop map in Deathmatch without restarting the server. **Start Server** can also launch straight into the selected Workshop map.

### Weapon Rules, Presets & Deathmatch Grenades (`FunLoadout`)

Custom weapon presets with synced buy menus, plus grenades enabled in Deathmatch. FunLoadout gives the weapons and grenades chosen in the Manager and refills ammo without `sv_cheats`.

### Automatic Map Rotation (`MapRotation`)

When a match ends, the server automatically rotates to a different map from your Workshop list.

- `!nextmap` shows the next map
- `!skipmap` changes now
- `css_maprotation 1/0` toggles rotation

### Zero-Hassle LAN Setup

- Auto-detects your LAN IP
- One-click Copy buttons for `connect` commands
- Auto-generated RCON password on first run
- Windows Firewall helper scripts
- SteamCMD updater (`Update CS2`)

---

## What's included

```
CS2-Server-Manager.ps1          The Manager GUI (Windows PowerShell 5.1 + WPF)
Launch-CS2-Manager.vbs          Double-click launcher (no console window)
update-cs2-server.bat           Updates the dedicated server with SteamCMD, then re-applies server.cfg and the Metamod line
patch-gameinfo.ps1              Re-adds the Metamod:Source search path to gameinfo.gi after updates
open-firewall-as-admin.bat      Allows UDP/TCP 27015 on Private networks
allow-cs2-lan-public-firewall-as-admin.bat   Optional: also allow 27015 on Public networks
start-cs2-lan-deathmatch.bat    Simple command-line start (optional)
server.cfg                      Clean starter server config
game/csgo/cfg/gamemode_deathmatch_server.cfg   Deathmatch fun-mode overrides
game/csgo/addons/counterstrikesharp/plugins/<Plugin>/    Ready-to-use compiled plugins
game/csgo/addons/counterstrikesharp/configs/plugins/<Plugin>/   Default plugin configs
plugins/<Plugin>/bin/           Same compiled plugin + default config, for manual installs
plugins/<Plugin>/src/           Full C# source (.cs + .csproj) so you can inspect or rebuild
docs/screenshot-manager.png     Manager UI screenshot
README.md, STEAM-GUIDE-POST.txt, LICENSE.txt
```

### Manager features

- Start / Stop / Restart the dedicated server, update it with SteamCMD, open the server folder.
- Shows the connect commands for this PC (`connect localhost:27015`) and for other PCs on your LAN, with Copy buttons.
- Match settings: server name, game mode (Deathmatch, Competitive, Casual, Wingman), bots and bot difficulty, free-for-all, free armor, cheats.
- **Unified Maps browser** with category tabs (**All**, **Original CS2**, **Workshop CS2**, **Workshop HL2DM**, **Versus**), search, thumbnails, and a large preview card. Map previews are downloaded/extracted automatically into a `map-previews` folder.
- **Load Map** switches the server to the Game Mode you selected before loading the map, so you can play any Workshop map in Deathmatch without restarting. **Start Server** can launch straight into a selected Workshop map.
- Add Workshop maps by pasting a Workshop URL or ID.
- Live match controls: X-Ray toggle, SLAM toggle, **Gravity** and **Player Speed** sliders, weapon/grenade/loadout options, and a server console command box.

### Custom plugins

| Plugin | What it does |
|---|---|
| **AllPlayerXray** | Server-side toggle that shows every player and bot through walls for everyone (`css_xray_all 1/0`, or the X-Ray toggle in the Manager). |
| **ChatSoundboard** | Chat commands (`!` or `/`) that play Quake/UT announcer sounds for everyone, e.g. `!headshot`, `!godlike`, `!firstblood`. Type `!sounds` to list them. 5 second cooldown. Optional custom sounds can be added through its config (see below). |
| **FunLoadout** | Gives the fun-mode weapons and grenades chosen in the Manager and refills ammo without `sv_cheats`. |
| **MapRotation** | When a match ends, switches to a different map from your Workshop map list (`!nextmap`, `!skipmap`, `css_maprotation 1/0`). |
| **PlayerSpeed** | Scales every player's movement speed with a live multiplier from 0.5x to 3.0x (`css_player_speed`, or the Player Speed slider). Defaults to 1.0. Also restores natural CS2 movement after Workshop maps change movement cvars. |
| **SlamMines** | HL2DM-style SLAM: hold **F** for 1 second while aiming at a nearby wall to place a laser tripmine; hold F away from walls to drop a remote satchel; quick-tap F or type `!det` to detonate. `!slams` shows how many you have left. |

---

## Prerequisites

1. **Windows 10/11** with Windows PowerShell 5.1 (built in).
2. **SteamCMD** - https://developer.valvesoftware.com/wiki/SteamCMD - used to install the CS2 dedicated server (app 730). A common layout is `C:\steamcmd\steamcmd.exe` with the server in `C:\steamcmd\cs2-ds\`.
3. **Metamod:Source** (CS2 build) - https://www.sourcemm.net/downloads.php?branch=master or https://cs2.poggu.me/metamod/installation/
4. **CounterStrikeSharp** (with runtime) - https://docs.cssharp.dev/docs/guides/getting-started.html or https://github.com/roflmuffin/CounterStrikeSharp/releases
5. Optional: **MultiAddonManager** - https://github.com/Source2ZE/MultiAddonManager - lets the server mount extra Workshop addons such as the sound pack.
6. Optional: **WeaponRestrict** - a CounterStrikeSharp plugin used by the Manager's weapon restriction options.
7. Optional, for the chat soundboard sounds: **Quake Sounds** Workshop addon **3461824328** - https://steamcommunity.com/sharedfiles/filedetails/?id=3461824328 - plus the QuakeSounds CounterStrikeSharp plugin that comes with it.

Metamod, CounterStrikeSharp, MultiAddonManager, WeaponRestrict and QuakeSounds are third-party projects and are **not** included in this bundle. Install them from their own pages and follow their licenses.

---

## Quick start

1. **Download** the latest ZIP from [GitHub Releases](https://github.com/joeblack879/CS2ServerManager/releases/latest).
2. **Install the dedicated server** with SteamCMD, for example:
   ```
   steamcmd +force_install_dir C:\steamcmd\cs2-ds +login anonymous +app_update 730 validate +quit
   ```
3. **Install Metamod:Source and CounterStrikeSharp** into `game\csgo\` and make sure `game\csgo\gameinfo.gi` loads Metamod (the included `patch-gameinfo.ps1` adds that line if it is missing).
4. **Extract this bundle into the server folder** (for example `C:\steamcmd\cs2-ds\`) so that `CS2-Server-Manager.ps1` sits next to the `game` folder. The compiled plugins and configs land in `game\csgo\addons\counterstrikesharp\` automatically.
   - If you already have a `server.cfg`, back it up first; the starter `server.cfg` will replace it.
5. **Optional:** install MultiAddonManager, WeaponRestrict, and the Quake Sounds addon/plugin (3461824328) for the soundboard.
6. **Run `open-firewall-as-admin.bat`** once and accept the admin prompt.
7. **Double-click `Launch-CS2-Manager.vbs`.** On first run the Manager creates `manager-settings.json` with a new random RCON password.
8. Pick a **Game Mode** and a **map** in the Maps browser, then click **Start Server**.
9. **Connect:**
   - On the server PC, open the CS2 console and type `connect localhost:27015`.
   - On other PCs on the same network, type the LAN connect command shown in the Manager header, e.g. `connect <server LAN IP>:27015`.

---

## Feature quick reference

- **Maps:** use the category tabs (All, Original CS2, Workshop CS2, Workshop HL2DM, Versus) or the search box, click a map to preview it, then click **Load Map**.
- **Workshop map in Deathmatch:** choose **Deathmatch** as the Game Mode, pick the Workshop map, click **Load Map**. The Manager switches the mode before loading the map.
- **X-Ray:** toggle in Live Match & Fun Controls.
- **SLAM tripmines:** enable the SLAM toggle, then hold **F** for 1 second (aim at a wall for a laser tripmine, aim away for a remote satchel). Quick-tap F or `!det` detonates satchels.
- **Gravity / Player Speed:** drag the sliders; changes apply live.
- **Chat soundboard:** type `!sounds` in chat to see the list, then e.g. `!holyshit`, `!rampage`, `!wickedsick`.
- **Auto map rotation:** enabled by default; `!nextmap` shows the next map, `!skipmap` changes now.

### Optional custom soundboard sounds

The soundboard works out of the box with the Quake/UT announcer pack (3461824328). To add sounds from your own Workshop sound addon, edit
`game\csgo\addons\counterstrikesharp\configs\plugins\ChatSoundboard\ChatSoundboard.json`:

```json
{
  "customSoundEventsFile": "soundevents/soundevents_custom_sounds.vsndevts",
  "customSounds": [
    { "trigger": "airhorn", "sound": "custom_sounds.airhorn", "label": "Airhorn" }
  ]
}
```

`trigger` is what players type (`!airhorn`), `sound` is the sound event name inside the addon, and `customSoundEventsFile` is the addon's soundevents file to precache. The addon must be mounted on the server (for example with MultiAddonManager).

---

## Rebuilding the plugins

Each plugin's source is in `plugins/<Plugin>/src/`. The `.csproj` expects `CounterStrikeSharp.API.dll` two folders up (`..\..\CounterStrikeSharp.API.dll`). Copy the API DLL from `game\csgo\addons\counterstrikesharp\api\` into the `plugins\` folder, then run (with the .NET 10 SDK):

```
dotnet build plugins\PlayerSpeed\src\PlayerSpeed.csproj -c Release
```

Repeat for the other plugins (`AllPlayerXray`, `ChatSoundboard`, `FunLoadout`, `MapRotation`, `SlamMines`).

---

## Notes

- LAN only: the server starts with `+sv_lan 1`. Don't forward ports to expose it to the internet.
- `manager-settings.json`, `console.log` and `map-previews\` are created by the Manager as you use it. They stay on your PC and are not part of this repository.
- Everything is portable: the Manager uses the folder it lives in as the server folder, detects your LAN IP address automatically, and creates its own random RCON password the first time it runs. No personal settings are included.
- Licensed under the MIT License (see LICENSE.txt).
