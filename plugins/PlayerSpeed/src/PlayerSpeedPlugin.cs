using System.Globalization;
using System.Text.Json;
using CounterStrikeSharp.API;
using CounterStrikeSharp.API.Core;
using CounterStrikeSharp.API.Modules.Commands;
using CounterStrikeSharp.API.Modules.Timers;

namespace PlayerSpeed;

public class PlayerSpeedPlugin : BasePlugin
{
    public override string ModuleName => "Player Speed";
    public override string ModuleVersion => "1.1.0";
    public override string ModuleAuthor => "CS2 LAN Server Manager Contributors";
    public override string ModuleDescription => "Scales every player's movement speed with a live multiplier (css_player_speed), and restores natural CS2 movement after workshop map configs.";

    private const float MinMultiplier = 0.5f;
    private const float MaxMultiplier = 3.0f;
    private const int DefaultMaxSpeed = 320;

    private float _multiplier = 1.0f;
    private int _tick;
    private int _restoreGeneration;
    private int _restoreTick;

    private string ConfigDir => Path.Combine(Server.GameDirectory, "csgo", "addons", "counterstrikesharp", "configs", "plugins", "PlayerSpeed");
    private string ConfigPath => Path.Combine(ConfigDir, "PlayerSpeed.json");

    public override void Load(bool hotReload)
    {
        _multiplier = ReadConfig();
        AddCommand("css_player_speed", "Set player speed multiplier 0.5-3.0 (no args shows current)", OnSpeedCommand);
        AddCommand("player_speed", "Set player speed multiplier 0.5-3.0 (no args shows current)", OnSpeedCommand);
        RegisterEventHandler<EventPlayerSpawn>(OnPlayerSpawn);
        RegisterListener<Listeners.OnTick>(OnTick);
        RegisterListener<Listeners.OnMapStart>(_ => ScheduleNaturalMovementRestore());
        // Run immediately. NextFrame/timers do not fire while the dedicated server is hibernating.
        ApplyEngineLimits();
        RestoreNaturalMovement();
        ScheduleNaturalMovementRestore();
        Server.NextFrame(() =>
        {
            ApplyEngineLimits();
            // At 1.0x, leave VelocityModifier alone so tagging and vanilla movement stay untouched.
            if (!IsNormalSpeed())
                ApplyToAll(force: true);
            RestoreNaturalMovement();
            ScheduleNaturalMovementRestore();
        });
        Console.WriteLine($"[PlayerSpeed] Loaded. Multiplier {_multiplier.ToString("0.0#", CultureInfo.InvariantCulture)}x");
    }

    public override void Unload(bool hotReload)
    {
        // Put everyone back to normal speed if the plugin is unloaded mid-match.
        _multiplier = 1.0f;
        try
        {
            ApplyToAll(force: true);
            Server.ExecuteCommand($"sv_maxspeed {DefaultMaxSpeed}");
        }
        catch { }
    }


    private bool IsNormalSpeed() => Math.Abs(_multiplier - 1.0f) <= 0.001f;

    private void OnSpeedCommand(CCSPlayerController? caller, CommandInfo info)
    {
        if (info.ArgCount < 2)
        {
            info.ReplyToCommand($"[PlayerSpeed] Current player speed: {Format(_multiplier)}x");
            return;
        }

        var raw = info.GetArg(1).Trim().Replace(',', '.');
        if (!float.TryParse(raw, NumberStyles.Float, CultureInfo.InvariantCulture, out var value) || float.IsNaN(value) || float.IsInfinity(value))
        {
            info.ReplyToCommand($"[PlayerSpeed] '{info.GetArg(1)}' is not a number. Use a value from 0.5 to 3.0.");
            return;
        }

        if (value < MinMultiplier) value = MinMultiplier;
        if (value > MaxMultiplier) value = MaxMultiplier;
        value = (float)Math.Round(value, 2);

        var previous = _multiplier;
        _multiplier = value;
        WriteConfig(value);
        ApplyEngineLimits();

        if (!IsNormalSpeed())
        {
            ApplyToAll(force: true);
        }
        else if (Math.Abs(previous - 1.0f) > 0.001f)
        {
            // Returning to 1.0x: put VelocityModifier back once, then leave it alone.
            ApplyToAll(force: true);
        }

        info.ReplyToCommand($"[PlayerSpeed] Player speed set to {Format(value)}x (sv_maxspeed {(value > 1.0f ? MaxSpeedFor(value) : DefaultMaxSpeed)}).");
    }

    private HookResult OnPlayerSpawn(EventPlayerSpawn @event, GameEventInfo info)
    {
        var player = @event.Userid;
        if (player == null) return HookResult.Continue;
        if (IsNormalSpeed()) return HookResult.Continue;
        Server.NextFrame(() =>
        {
            if (IsNormalSpeed()) return;
            ApplyToPlayer(player, force: true);
        });
        return HookResult.Continue;
    }

    private void OnTick()
    {
        _restoreTick++;
        if (_restoreTick >= 128)
        {
            _restoreTick = 0;
            RestoreNaturalMovement();
        }
        if (IsNormalSpeed()) return; // vanilla movement / tagging untouched
        _tick++;
        bool periodic = (_tick % 10) == 0;
        foreach (var player in Utilities.GetPlayers())
        {
            var pawn = GetAlivePawn(player);
            if (pawn == null) continue;
            if (periodic || Math.Abs(pawn.VelocityModifier - _multiplier) > 0.02f)
            {
                SetSpeed(pawn, _multiplier);
            }
        }
    }

    private static CCSPlayerPawn? GetAlivePawn(CCSPlayerController? player)
    {
        if (player == null || !player.IsValid || player.IsHLTV) return null;
        if (!player.PawnIsAlive) return null;
        var pawn = player.PlayerPawn?.Value;
        if (pawn == null || !pawn.IsValid) return null;
        return pawn;
    }

    private void ApplyToPlayer(CCSPlayerController player, bool force)
    {
        var pawn = GetAlivePawn(player);
        if (pawn == null) return;
        if (force || Math.Abs(pawn.VelocityModifier - _multiplier) > 0.001f) SetSpeed(pawn, _multiplier);
    }

    private void ApplyToAll(bool force)
    {
        foreach (var player in Utilities.GetPlayers())
        {
            ApplyToPlayer(player, force);
        }
    }

    private static void SetSpeed(CCSPlayerPawn pawn, float value)
    {
        pawn.VelocityModifier = value;
        Utilities.SetStateChanged(pawn, "CCSPlayerPawn", "m_flVelocityModifier");
    }

    private static int MaxSpeedFor(float multiplier) => Math.Max(320, (int)Math.Ceiling(multiplier * 500));

    private void ApplyEngineLimits()
    {
        if (_multiplier > 1.0f)
            Server.ExecuteCommand($"sv_maxspeed {MaxSpeedFor(_multiplier)}");
        else
            Server.ExecuteCommand($"sv_maxspeed {DefaultMaxSpeed}");
    }

    private void ScheduleNaturalMovementRestore()
    {
        var generation = ++_restoreGeneration;
        // Workshop map cfgs (cfg/maps/<map>.cfg) run during map load and can leave
        // Quake-style movement cvars set. Reapply natural defaults after that.
        AddTimer(1.0f, () => { if (generation == _restoreGeneration) RestoreNaturalMovement(); });
        AddTimer(3.0f, () => { if (generation == _restoreGeneration) RestoreNaturalMovement(); });
    }

    private void RestoreNaturalMovement()
    {
        try
        {
            if (_multiplier > 1.0f)
                Server.ExecuteCommand($"sv_maxspeed {MaxSpeedFor(_multiplier)}");
            else
                Server.ExecuteCommand($"sv_maxspeed {DefaultMaxSpeed}");

            Server.ExecuteCommand("sv_accelerate 5.5");
            Server.ExecuteCommand("sv_friction 5.2");
            Server.ExecuteCommand("sv_stopspeed 80");
            Server.ExecuteCommand("sv_staminamax 80");
            Server.ExecuteCommand("sv_staminajumpcost 0.08");
            Server.ExecuteCommand("sv_staminalandcost 0.05");
            Server.ExecuteCommand("sv_staminarecoveryrate 60");
            Server.ExecuteCommand("sv_enablebunnyhopping 0");
            Server.ExecuteCommand("sv_autobunnyhopping 0");

            var (gravity, airAccelerate) = ReadFunMovement();
            Server.ExecuteCommand("sv_gravity " + gravity.ToString(CultureInfo.InvariantCulture));
            Server.ExecuteCommand("sv_airaccelerate " + airAccelerate.ToString(CultureInfo.InvariantCulture));
            Console.WriteLine($"[PlayerSpeed] Restored natural movement (sv_accelerate 5.5, sv_friction 5.2, sv_airaccelerate {airAccelerate.ToString(CultureInfo.InvariantCulture)}, sv_gravity {gravity.ToString(CultureInfo.InvariantCulture)}, multiplier {Format(_multiplier)}x).");
        }
        catch (Exception ex)
        {
            Console.WriteLine($"[PlayerSpeed] Could not restore natural movement: {ex.Message}");
        }
    }

    private static (int gravity, double airAccelerate) ReadFunMovement()
    {
        int gravity = 800;
        double air = 12;
        try
        {
            var path = Path.Combine(Server.GameDirectory, "..", "manager-settings.json");
            // GameDirectory is .../game/csgo, so parent of game is cs2-ds. Try both.
            var candidates = new[]
            {
                Path.GetFullPath(Path.Combine(Server.GameDirectory, "..", "..", "manager-settings.json")),
                Path.GetFullPath(Path.Combine(Server.GameDirectory, "..", "manager-settings.json")),
            };
            foreach (var candidate in candidates)
            {
                if (!File.Exists(candidate)) continue;
                using var doc = JsonDocument.Parse(File.ReadAllText(candidate));
                if (!doc.RootElement.TryGetProperty("funModes", out var fun)) break;
                if (fun.TryGetProperty("gravity", out var g) && g.TryGetInt32(out var gv)) gravity = gv;
                if (fun.TryGetProperty("airAccelerate", out var a))
                {
                    if (a.ValueKind == JsonValueKind.Number) air = a.GetDouble();
                }
                break;
            }
        }
        catch (Exception ex)
        {
            Console.WriteLine($"[PlayerSpeed] Could not read fun movement settings: {ex.Message}");
        }
        return (gravity, air);
    }

    private static string Format(float v) => v.ToString("0.0#", CultureInfo.InvariantCulture);

    private float ReadConfig()
    {
        try
        {
            if (!File.Exists(ConfigPath))
            {
                WriteConfig(1.0f);
                return 1.0f;
            }
            using var doc = JsonDocument.Parse(File.ReadAllText(ConfigPath));
            if (doc.RootElement.TryGetProperty("multiplier", out var el) && el.TryGetSingle(out var v))
            {
                if (v < MinMultiplier) v = MinMultiplier;
                if (v > MaxMultiplier) v = MaxMultiplier;
                return v;
            }
        }
        catch (Exception ex)
        {
            Console.WriteLine($"[PlayerSpeed] Could not read config: {ex.Message}");
        }
        return 1.0f;
    }

    private void WriteConfig(float value)
    {
        try
        {
            Directory.CreateDirectory(ConfigDir);
            var json = "{ \"multiplier\": " + value.ToString("0.0#", CultureInfo.InvariantCulture) + " }";
            File.WriteAllText(ConfigPath, json);
        }
        catch (Exception ex)
        {
            Console.WriteLine($"[PlayerSpeed] Could not save config: {ex.Message}");
        }
    }
}
