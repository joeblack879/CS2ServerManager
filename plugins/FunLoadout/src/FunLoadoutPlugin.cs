using System.Text.Json;
using CounterStrikeSharp.API;
using CounterStrikeSharp.API.Core;
using CounterStrikeSharp.API.Modules.Commands;
using CounterStrikeSharp.API.Modules.Utils;
using CounterStrikeSharp.API.Modules.Timers;
using CounterStrikeSharp.API.Modules.Cvars;

namespace FunLoadout;

public class FunLoadoutConfig
{
    public bool ForceLoadout { get; set; }
    public string CtPrimary { get; set; } = "";
    public string TPrimary { get; set; } = "";
    public string CtSecondary { get; set; } = "";
    public string TSecondary { get; set; } = "";
    public bool NadeHE { get; set; }
    public bool NadeFlash { get; set; }
    public bool NadeSmoke { get; set; }
    public bool NadeMolly { get; set; }
    public bool InfiniteAmmo { get; set; }

    public bool AnyGrenade => NadeHE || NadeFlash || NadeSmoke || NadeMolly;
}

public class FunLoadoutPlugin : BasePlugin
{
    public override string ModuleName => "Fun Loadout";
    public override string ModuleVersion => "1.1.0";
    public override string ModuleAuthor => "CS2 LAN Server Manager Contributors";
    public override string ModuleDescription => "Gives fun-mode weapons and grenades, and refills ammo without sv_cheats.";

    private string ConfigPath => Path.Combine(Server.GameDirectory, "csgo", "addons", "counterstrikesharp", "configs", "plugins", "FunLoadout", "FunLoadout.json");

    public override void Load(bool hotReload)
    {
        RegisterEventHandler<EventPlayerSpawn>(OnPlayerSpawn);
        RegisterEventHandler<EventWeaponFire>(OnWeaponFire);
        RegisterEventHandler<EventGrenadeThrown>(OnGrenadeThrown);
        AddTimer(0.25f, OnRefillTick, TimerFlags.REPEAT);
        ApplyInfiniteConVar();
        AddCommand("css_funloadout_apply", "Reload FunLoadout settings and give enabled grenades now", OnApplyCommand);
        AddCommand("css_funloadout_status", "List weapons held by alive players", OnStatusCommand);
        AddCommand("css_funloadout_reload", "Reload FunLoadout settings and give enabled grenades now", OnApplyCommand);
    }

    private HookResult OnPlayerSpawn(EventPlayerSpawn @event, GameEventInfo info)
    {
        var player = @event.Userid;
        if (player == null || !player.IsValid) return HookResult.Continue;
        AddTimer(0.20f, () => ApplySpawn(player));
        return HookResult.Continue;
    }

    private HookResult OnWeaponFire(EventWeaponFire @event, GameEventInfo info)
    {
        var cfg = ReadConfig();
        if (cfg == null || !cfg.InfiniteAmmo) return HookResult.Continue;
        var player = @event.Userid;
        if (player == null || !player.IsValid) return HookResult.Continue;
        AddTimer(0.05f, () => RefillAmmo(player));
        return HookResult.Continue;
    }

    private HookResult OnGrenadeThrown(EventGrenadeThrown @event, GameEventInfo info)
    {
        var cfg = ReadConfig();
        if (cfg == null || !cfg.InfiniteAmmo || !cfg.AnyGrenade) return HookResult.Continue;
        var player = @event.Userid;
        if (player == null || !player.IsValid) return HookResult.Continue;
        string thrown = @event.Weapon ?? "";
        AddTimer(1.5f, () => RestoreGrenade(player, thrown));
        return HookResult.Continue;
    }

    private void OnApplyCommand(CCSPlayerController? caller, CommandInfo info)
    {
        ApplyInfiniteConVar();
        int given = ApplyToAlivePlayers();
        info.ReplyToCommand($"FunLoadout applied to {given} alive players.");
    }


    private void OnStatusCommand(CCSPlayerController? caller, CommandInfo info)
    {
        var cfg = ReadConfig();
        info.ReplyToCommand(cfg == null ? "FunLoadout config missing" : $"ForceLoadout={cfg.ForceLoadout} HE={cfg.NadeHE} Flash={cfg.NadeFlash} Smoke={cfg.NadeSmoke} Molly={cfg.NadeMolly} InfiniteAmmo={cfg.InfiniteAmmo}");
        foreach (var player in Utilities.GetPlayers())
        {
            if (player == null || !player.IsValid) continue;
            var names = new List<string>();
            var weapons = player.PlayerPawn.Value?.WeaponServices?.MyWeapons;
            if (weapons != null)
            {
                foreach (var handle in weapons)
                {
                    var weapon = handle.Value;
                    if (weapon == null || !weapon.IsValid) continue;
                    int reserve0 = -1;
                    try { if (weapon.ReserveAmmo.Length > 0) reserve0 = weapon.ReserveAmmo[0]; } catch { }
                    int reserveMax = -1;
                    try { reserveMax = weapon.As<CCSWeaponBase>().GetVData<CCSWeaponBaseVData>().PrimaryReserveAmmoMax; } catch { }
                    names.Add($"{weapon.DesignerName}(clip {weapon.Clip1}, reserve {reserve0}, reserveMax {reserveMax})");
                }
            }
            info.ReplyToCommand($"{player.PlayerName} alive={player.PawnIsAlive} team={player.Team}: {string.Join(", ", names)}");
        }
    }

    private readonly Dictionary<int, DateTime> _missingGrenadeSince = new();

    private void OnRefillTick()
    {
        var cfg = ReadConfig();
        if (cfg == null || !cfg.InfiniteAmmo) return;
        foreach (var player in Utilities.GetPlayers())
        {
            if (player == null || !player.IsValid || !player.PawnIsAlive) continue;
            RefillAmmo(player);
            if (!cfg.AnyGrenade) continue;
            bool ct = player.Team == CsTeam.CounterTerrorist;
            bool missing = (cfg.NadeHE && !HasWeapon(player, "hegrenade"))
                || (cfg.NadeFlash && !HasWeapon(player, "flashbang"))
                || (cfg.NadeSmoke && !HasWeapon(player, "smokegrenade"))
                || (cfg.NadeMolly && !HasWeapon(player, "molotov") && !HasWeapon(player, "incgrenade"));
            int slot = player.Slot;
            if (!missing) { _missingGrenadeSince.Remove(slot); continue; }
            if (!_missingGrenadeSince.ContainsKey(slot)) { _missingGrenadeSince[slot] = DateTime.UtcNow; continue; }
            if ((DateTime.UtcNow - _missingGrenadeSince[slot]).TotalSeconds >= 1.5)
            {
                GiveMissingGrenades(player, cfg, ct);
                _missingGrenadeSince.Remove(slot);
            }
        }
    }

    private void ApplyInfiniteConVar()
    {
        try
        {
            var cfg = ReadConfig();
            var cvar = ConVar.Find("sv_infinite_ammo");
            if (cvar == null) { Server.PrintToConsole("[FunLoadout] sv_infinite_ammo not found"); return; }
            cvar.Flags &= ~ConVarFlags.FCVAR_CHEAT;
            int want = (cfg != null && cfg.InfiniteAmmo) ? 2 : 0;
            cvar.SetValue(want);
            Server.PrintToConsole($"[FunLoadout] sv_infinite_ammo set to {want} without sv_cheats; flags={cvar.Flags}");
        }
        catch (Exception ex)
        {
            Server.PrintToConsole("[FunLoadout] sv_infinite_ammo bypass failed: " + ex.Message);
        }
    }
    private FunLoadoutConfig? ReadConfig()
    {
        try
        {
            if (!File.Exists(ConfigPath)) return null;
            return JsonSerializer.Deserialize<FunLoadoutConfig>(File.ReadAllText(ConfigPath), new JsonSerializerOptions { PropertyNameCaseInsensitive = true });
        }
        catch
        {
            return null;
        }
    }

    private int ApplyToAlivePlayers()
    {
        int count = 0;
        foreach (var player in Utilities.GetPlayers())
        {
            if (player == null || !player.IsValid || !player.PawnIsAlive) continue;
            ApplySpawn(player);
            count++;
        }
        return count;
    }

    private void ApplySpawn(CCSPlayerController player)
    {
        if (player == null || !player.IsValid || !player.PawnIsAlive) return;
        var cfg = ReadConfig();
        if (cfg == null) return;
        var pawn = player.PlayerPawn.Value;
        if (pawn == null || !pawn.IsValid) return;

        bool ct = player.Team == CsTeam.CounterTerrorist;
        if (cfg.ForceLoadout)
        {
            string primary = ct ? cfg.CtPrimary : cfg.TPrimary;
            string secondary = ct ? cfg.CtSecondary : cfg.TSecondary;
            player.RemoveWeapons();
            player.GiveNamedItem("weapon_knife");
            if (!string.IsNullOrWhiteSpace(primary)) player.GiveNamedItem(primary.Trim());
            if (!string.IsNullOrWhiteSpace(secondary)) player.GiveNamedItem(secondary.Trim());
        }

        if (cfg.AnyGrenade) GiveMissingGrenades(player, cfg, ct);
        if (cfg.InfiniteAmmo) RefillAmmo(player);
    }

    private void GiveMissingGrenades(CCSPlayerController player, FunLoadoutConfig cfg, bool ct)
    {
        if (cfg.NadeHE && !HasWeapon(player, "hegrenade")) player.GiveNamedItem("weapon_hegrenade");
        if (cfg.NadeFlash && !HasWeapon(player, "flashbang")) player.GiveNamedItem("weapon_flashbang");
        if (cfg.NadeSmoke && !HasWeapon(player, "smokegrenade")) player.GiveNamedItem("weapon_smokegrenade");
        if (cfg.NadeMolly && !HasWeapon(player, "molotov") && !HasWeapon(player, "incgrenade"))
            player.GiveNamedItem(ct ? "weapon_incgrenade" : "weapon_molotov");
    }

    private void RestoreGrenade(CCSPlayerController player, string thrown)
    {
        if (player == null || !player.IsValid || !player.PawnIsAlive) return;
        var cfg = ReadConfig();
        if (cfg == null || !cfg.InfiniteAmmo) return;
        bool ct = player.Team == CsTeam.CounterTerrorist;
        string name = thrown.ToLowerInvariant();
        if (name.Contains("hegrenade") && cfg.NadeHE && !HasWeapon(player, "hegrenade")) player.GiveNamedItem("weapon_hegrenade");
        else if (name.Contains("flashbang") && cfg.NadeFlash && !HasWeapon(player, "flashbang")) player.GiveNamedItem("weapon_flashbang");
        else if (name.Contains("smoke") && cfg.NadeSmoke && !HasWeapon(player, "smokegrenade")) player.GiveNamedItem("weapon_smokegrenade");
        else if ((name.Contains("molotov") || name.Contains("incgrenade")) && cfg.NadeMolly && !HasWeapon(player, "molotov") && !HasWeapon(player, "incgrenade"))
            player.GiveNamedItem(ct ? "weapon_incgrenade" : "weapon_molotov");
        else if (cfg.AnyGrenade) GiveMissingGrenades(player, cfg, ct);
    }

    private static bool HasWeapon(CCSPlayerController player, string fragment)
    {
        var weapons = player.PlayerPawn.Value?.WeaponServices?.MyWeapons;
        if (weapons == null) return false;
        foreach (var handle in weapons)
        {
            var weapon = handle.Value;
            if (weapon == null || !weapon.IsValid) continue;
            string designer = weapon.DesignerName ?? "";
            if (designer.Contains(fragment, StringComparison.OrdinalIgnoreCase)) return true;
        }
        return false;
    }

    private static void RefillAmmo(CCSPlayerController player)
    {
        if (player == null || !player.IsValid || !player.PawnIsAlive) return;
        var weapons = player.PlayerPawn.Value?.WeaponServices?.MyWeapons;
        if (weapons == null) return;
        foreach (var handle in weapons)
        {
            var weapon = handle.Value;
            if (weapon == null || !weapon.IsValid) continue;
            string designer = weapon.DesignerName ?? "";
            if (designer.Contains("knife", StringComparison.OrdinalIgnoreCase)) continue;
            if (designer.Contains("grenade", StringComparison.OrdinalIgnoreCase) || designer.Contains("molotov", StringComparison.OrdinalIgnoreCase) || designer.Contains("flashbang", StringComparison.OrdinalIgnoreCase)) continue;
            try
            {
                int clipMax = 100;
                int reserveMax = 250;
                try
                {
                    var vdata = weapon.As<CCSWeaponBase>().GetVData<CCSWeaponBaseVData>();
                    if (vdata != null)
                    {
                        if (vdata.MaxClip1 > 0) clipMax = vdata.MaxClip1;
                        if (vdata.PrimaryReserveAmmoMax > 0) reserveMax = vdata.PrimaryReserveAmmoMax;
                    }
                }
                catch { }
                if (weapon.Clip1 >= 0 && weapon.Clip1 < clipMax) weapon.Clip1 = clipMax;
                var reserve = weapon.ReserveAmmo;
                if (reserve.Length > 0 && reserve[0] < reserveMax) reserve[0] = reserveMax;
                Utilities.SetStateChanged(weapon, "CBasePlayerWeapon", "m_iClip1");
                Utilities.SetStateChanged(weapon, "CBasePlayerWeapon", "m_pReserveAmmo");
            }
            catch
            {
            }
        }
    }
}





