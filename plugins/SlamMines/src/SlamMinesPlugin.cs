using System.Drawing;
using System.Runtime.InteropServices;
using System.Text.Json;
using CounterStrikeSharp.API;
using CounterStrikeSharp.API.Core;
using CounterStrikeSharp.API.Modules.Commands;
using CounterStrikeSharp.API.Modules.Memory;
using CounterStrikeSharp.API.Modules.Cvars;
using CounterStrikeSharp.API.Modules.Utils;

namespace SlamMines;

public class SlamMinesPlugin : BasePlugin
{
    public override string ModuleName => "SlamMines";
    public override string ModuleVersion => "1.0.0";
    public override string ModuleAuthor => "CS2 LAN Server Manager Contributors";
    public override string ModuleDescription => "HL2DM-style SLAM tripmines (laser) and remote satchels, placed by holding F for 1 second.";

    private const int SlamsPerSpawn = 10;
    private const int MaxActivePerPlayer = 10;
    private const float WallReach = 110f;
    private const float BeamMaxLength = 350f;
    private const float ArmDelay = 1.2f;
    private const float UseDebounce = 0.5f;
    private const float TriggerRadius = 32f;
    private const int ExplosionDamage = 150;   // at the blast center
    private const float ExplosionRadius = 280f;
    private const float ExplosionEdgeDamage = 30f; // at ExplosionRadius, linear falloff

    private const string TripmineModel = "weapons/models/c4/weapon_c4.vmdl";
    private const string SatchelModel = "weapons/models/grenade/hegrenade/weapon_hegrenade.vmdl";
    private const float TripmineThickness = 3.5f;
    private const string BeamSprite = "materials/sprites/laserbeam.vtex";

    private enum SlamKind { Tripmine, Satchel }

    private sealed class Slam
    {
        public int Id;
        public int OwnerSlot;
        public string OwnerName = "";
        public CsTeam OwnerTeam;
        public SlamKind Kind;
        public CPhysicsProp? Prop;
        public CBeam? Beam;
        public uint PropIndex;
        public Vector Pos = new();
        public Vector BeamStart = new();
        public Vector BeamEnd = new();
        public float PlaceTime;
        public bool Armed;
        public bool Dead;
    }

    private sealed class PlayerState
    {
        public bool Holding;
        public bool PrevInspect;
        public bool HoldCompleted;
        public float HoldStart;
        public float LastProgressPrint;
        public int Remaining = SlamsPerSpawn;
    }

    private readonly List<Slam> _slams = new();
    private readonly Dictionary<int, PlayerState> _states = new();
    private readonly HashSet<uint> _pendingShot = new();
    private bool _enabled = true;
    private int _nextId = 1;
    private int _tick;
    private ConVar? _ffaCvar;
    private string _selfTestLate = "";
    private string _lastBlastReport = "";

    private sealed class Blast
    {
        public Vector Pos = new();
        public float Time;
        public int OwnerSlot;
        public CCSPlayerPawn? OwnerPawn;
    }
    private readonly List<Blast> _recentBlasts = new();
    private readonly Dictionary<int, (int Slot, float Time)> _blastVictims = new();
    private readonly Dictionary<int, (int Slot, float Time)> _slamDeaths = new();

    private string ConfigDir => Path.Combine(Server.GameDirectory, "csgo", "addons", "counterstrikesharp", "configs", "plugins", "SlamMines");
    private string ConfigPath => Path.Combine(ConfigDir, "SlamMines.json");

    public override void Load(bool hotReload)
    {
        _enabled = ReadConfig();

        RegisterListener<Listeners.OnServerPrecacheResources>(manifest =>
        {
            manifest.AddResource(TripmineModel);
            manifest.AddResource(SatchelModel);
            manifest.AddResource(BeamSprite);
            manifest.AddResource(ExplosionParticle);
            manifest.AddResource(BigExplosionParticle);
        });
        RegisterListener<Listeners.OnTick>(OnTick);
        RegisterListener<Listeners.OnPlayerButtonsChanged>(OnButtonsChanged);
        RegisterListener<Listeners.OnMapStart>(_ => { _slams.Clear(); _pendingShot.Clear(); });
        RegisterListener<Listeners.OnMapEnd>(() => { _slams.Clear(); _pendingShot.Clear(); });
        RegisterListener<Listeners.OnEntityTakeDamagePre>(OnEntityTakeDamagePre);
        RegisterListener<Listeners.OnClientDisconnect>(slot => RemoveSlamsOfSlot(slot, "disconnect"));

        RegisterEventHandler<EventRoundStart>(OnRoundStart);
        RegisterEventHandler<EventPlayerSpawn>(OnPlayerSpawn);
        RegisterEventHandler<EventPlayerDisconnect>(OnPlayerDisconnect);
        RegisterEventHandler<EventPlayerDeath>(OnPlayerDeathCancelHold);

        // Hold-to-plant keys. +css_slam / -css_slam arrive when a player binds: bind t "+css_slam".
        AddCommand("+css_slam", "Hold to plant a SLAM (bind t \"+css_slam\")", OnHoldStartCommand);
        AddCommand("-css_slam", "Release SLAM hold", OnHoldEndCommand);
        AddCommand("+slam", "Hold to plant a SLAM", OnHoldStartCommand);
        AddCommand("-slam", "Release SLAM hold", OnHoldEndCommand);
        // Listened for in case the client forwards them (CS2 keeps +spray_menu client-side).
        AddCommandListener("+spray_menu", OnSprayStartListener, HookMode.Pre);
        AddCommandListener("-spray_menu", OnSprayEndListener, HookMode.Pre);
        // F key (default bind: bind f "+lookatweapon") is sent to the server, so no client bind is needed.
        AddCommandListener("+lookatweapon", OnSprayStartListener, HookMode.Pre);
        AddCommandListener("-lookatweapon", OnSprayEndListener, HookMode.Pre);
        RegisterEventHandler<EventPlayerHurt>(OnPlayerHurtCredit, HookMode.Pre);
        RegisterEventHandler<EventPlayerDeath>(OnPlayerDeathCredit, HookMode.Pre);
        RegisterListener<Listeners.OnEntityTakeDamagePre>(OnBlastDamageCredit);

        AddCommand("css_slam_enabled", "Enable/disable SLAM tripmines: css_slam_enabled [1|0]", OnEnabledCommand);
        AddCommand("css_slam", "Place a SLAM (tripmine if aiming at a nearby wall, otherwise remote satchel) or detonate your satchels", OnSlamCommand);
        AddCommand("css_det", "Detonate your remote SLAM satchels", OnDetCommand);
        AddCommand("css_slams", "Show remaining SLAMs", OnSlamsCommand);
        AddCommand("css_slam_selftest", "Server console: spawn test SLAM entities away from players", OnSelfTestCommand);

        // Cold boot loads plugins before any map/server exists; PrecacheModel then fatals the server.
        // Normal map loads precache via the OnServerPrecacheResources listener above. Only hot reload has a live server.
        if (hotReload)
        {
            try { Server.PrecacheModel(TripmineModel); } catch { }
            try { Server.PrecacheModel(SatchelModel); } catch { }
        }

    }

    public override void Unload(bool hotReload)
    {
        RemoveAllSlams();
    }

    // ---------------- config ----------------

    private bool ReadConfig()
    {
        try
        {
            if (!File.Exists(ConfigPath))
            {
                WriteConfig(true);
                return true;
            }
            using var doc = JsonDocument.Parse(File.ReadAllText(ConfigPath));
            if (doc.RootElement.TryGetProperty("enabled", out var el))
            {
                if (el.ValueKind == JsonValueKind.True) return true;
                if (el.ValueKind == JsonValueKind.False) return false;
                if (el.ValueKind == JsonValueKind.Number && el.TryGetInt32(out var n)) return n != 0;
            }
        }
        catch (Exception ex)
        {
            Console.WriteLine($"[SlamMines] Could not read config: {ex.Message}");
        }
        return true;
    }

    private void WriteConfig(bool enabled)
    {
        try
        {
            Directory.CreateDirectory(ConfigDir);
            File.WriteAllText(ConfigPath, "{ \"enabled\": " + (enabled ? "true" : "false") + " }");
        }
        catch (Exception ex)
        {
            Console.WriteLine($"[SlamMines] Could not save config: {ex.Message}");
        }
    }

    // ---------------- commands ----------------


    private void OnSelfTestCommand(CCSPlayerController? caller, CommandInfo info)
    {
        if (caller != null && caller.IsValid && !caller.IsHLTV) { info.ReplyToCommand("[SLAM] Server console only."); return; }
        string mode = info.ArgCount >= 2 ? info.GetArg(1).Trim().ToLowerInvariant() : "props";
        if (mode == "result") { info.ReplyToCommand("[SlamMines] selftest late: " + _selfTestLate); return; }
        if (mode == "blast") { info.ReplyToCommand("[SlamMines] last blast: " + _lastBlastReport); return; }
        if (mode == "blastdirect")
        {
            // Runs the real SLAM blast-damage code at a bot that is far from every human.
            var all = Utilities.GetPlayers().Where(p => p != null && p.IsValid && p.PawnIsAlive && p.PlayerPawn?.Value != null && p.PlayerPawn.Value.AbsOrigin != null).ToList();
            CCSPlayerController? best = null; float bestDist = 0;
            foreach (var b in all.Where(p => p.IsBot))
            {
                float nearest = float.MaxValue;
                foreach (var h in all.Where(p => !p.IsBot))
                {
                    float dd = Length(Sub(b.PlayerPawn.Value!.AbsOrigin, h.PlayerPawn.Value!.AbsOrigin));
                    if (dd < nearest) nearest = dd;
                }
                if (nearest > bestDist) { bestDist = nearest; best = b; }
            }
            if (best == null || bestDist < 450f) { info.ReplyToCommand($"[SlamMines] blastdirect skipped (best {bestDist:0})"); return; }
            var bp = best.PlayerPawn.Value!.AbsOrigin;
            var fake = new Slam { Id = 9999, OwnerSlot = -1, OwnerName = "SelfTest", Kind = SlamKind.Tripmine };
            ApplyBlastDamage(fake, new Vector(bp.X + 40f, bp.Y, bp.Z + 30f), null);
            info.ReplyToCommand($"[SlamMines] blastdirect near {best.PlayerName} (nearest human {bestDist:0}): " + _lastBlastReport);
            return;
        }
        if (mode == "positions")
        {
            var sb = new List<string>();
            foreach (var p in Utilities.GetPlayers())
            {
                var pw = p?.PlayerPawn?.Value;
                if (p == null || !p.IsValid || pw == null || !pw.IsValid || pw.AbsOrigin == null) continue;
                sb.Add($"{p.PlayerName}{(p.IsBot ? "(bot)" : "")} slot={p.Slot} alive={p.PawnIsAlive} hp={pw.Health} team={p.Team} pos=({pw.AbsOrigin.X:0},{pw.AbsOrigin.Y:0},{pw.AbsOrigin.Z:0})");
            }
            info.ReplyToCommand("[SlamMines] positions: " + string.Join(" | ", sb));
            return;
        }
        if (mode == "hurtbot")
        {
            // Damage test: env_explosion with small radius placed on a bot that is far from every human.
            CCSPlayerController? best = null; float bestDist = 0;
            var all = Utilities.GetPlayers().Where(p => p != null && p.IsValid && p.PawnIsAlive && p.PlayerPawn?.Value != null && p.PlayerPawn.Value.AbsOrigin != null).ToList();
            foreach (var b in all.Where(p => p.IsBot))
            {
                float nearest = float.MaxValue;
                foreach (var h in all.Where(p => !p.IsBot))
                {
                    float dd = Length(Sub(b.PlayerPawn.Value!.AbsOrigin, h.PlayerPawn.Value!.AbsOrigin));
                    if (dd < nearest) nearest = dd;
                }
                if (nearest > bestDist) { bestDist = nearest; best = b; }
            }
            if (best == null || bestDist < 400f) { info.ReplyToCommand($"[SlamMines] hurtbot skipped: no bot far enough from humans (best {bestDist:0})"); return; }
            var bp = best.PlayerPawn.Value!.AbsOrigin;
            _selfTestLate = "";
            try
            {
                var env = Utilities.CreateEntityByName<CEnvExplosion>("env_explosion");
                if (env == null) { info.ReplyToCommand("[SlamMines] hurtbot env=null"); return; }
                int mag = ExplosionDamage;
                if (info.ArgCount >= 3 && int.TryParse(info.GetArg(2), out var m)) mag = m;
                env.Magnitude = mag;
                env.RadiusOverride = (int)ExplosionRadius;
                env.Spawnflags = 2;
                env.Teleport(new Vector(bp.X, bp.Y, bp.Z + 10f), new QAngle(0, 0, 0), new Vector(0, 0, 0));
                env.DispatchSpawn();
                int hpBefore = best.PlayerPawn.Value!.Health;
                env.AcceptInput("Explode");
                var bref = best;
                AddTimer(0.3f, () => { try { _selfTestLate += $" bot {bref.PlayerName} hp before={hpBefore} after={(bref.PlayerPawn?.Value?.Health.ToString() ?? "?")} alive={bref.PawnIsAlive};"; } catch { } });
                AddTimer(0.5f, () => { try { if (env.IsValid) env.Remove(); } catch { } });
                info.ReplyToCommand($"[SlamMines] hurtbot: exploded near bot {best.PlayerName} (nearest human {bestDist:0} units), hp before {hpBefore}");
            }
            catch (Exception ex) { info.ReplyToCommand("[SlamMines] hurtbot error " + ex.Message); }
            return;
        }
        _selfTestLate = "";
        var report = new List<string>();
        try
        {
            Vector basePos = new(0, 0, 300);
            float top = float.MinValue;
            foreach (var p in Utilities.GetPlayers())
            {
                var pw = p?.PlayerPawn?.Value;
                if (p == null || !p.IsValid || !p.PawnIsAlive || pw == null || !pw.IsValid || pw.AbsOrigin == null) continue;
                if (pw.AbsOrigin.Z > top) { top = pw.AbsOrigin.Z; basePos = new Vector(pw.AbsOrigin.X, pw.AbsOrigin.Y, pw.AbsOrigin.Z + 200f); }
            }
            report.Add($"base=({basePos.X:0},{basePos.Y:0},{basePos.Z:0})");

            try
            {
                var opts = new TraceOptions { InteractsAs = Contents.Empty, InteractsWith = Contents.Solid | Contents.Window, InteractsExclude = Contents.Empty };
                var tr = Trace.TraceEndShape(basePos, new Vector(basePos.X, basePos.Y, basePos.Z - 2000f), null!, opts);
                report.Add($"traceDown hit={tr.DidHit()} frac={tr.Fraction:0.000} normal=({tr.Normal.X:0.00},{tr.Normal.Y:0.00},{tr.Normal.Z:0.00})");
                var tr2 = Trace.TraceEndShape(basePos, new Vector(basePos.X + 2000f, basePos.Y, basePos.Z), null!, opts);
                report.Add($"traceX hit={tr2.DidHit()} frac={tr2.Fraction:0.000} normal=({tr2.Normal.X:0.00},{tr2.Normal.Y:0.00},{tr2.Normal.Z:0.00})");
            }
            catch (Exception ex) { report.Add("trace error: " + ex.Message); }

            var prop = SpawnProp(TripmineModel, basePos, new QAngle(0, 0, 0), shootable: true);
            report.Add(prop == null ? "prop=null" : $"prop idx={prop.Index} valid={prop.IsValid} health={prop.Health} model={prop.CBodyComponent?.SceneNode?.GetSkeletonInstance()?.ModelState?.ModelName}");
            var sat = SpawnProp(SatchelModel, new Vector(basePos.X + 20f, basePos.Y, basePos.Z), new QAngle(0, 0, 0), shootable: false);
            report.Add(sat == null ? "satchel=null" : $"satchel idx={sat.Index} valid={sat.IsValid} model={sat.CBodyComponent?.SceneNode?.GetSkeletonInstance()?.ModelState?.ModelName}");

            try
            {
                var ph = Utilities.CreateEntityByName<CPhysicsProp>("prop_physics_override");
                if (ph != null)
                {
                    ph.SetModel(TripmineModel);
                    ph.DispatchSpawn();
                    ph.Teleport(new Vector(basePos.X, basePos.Y + 20f, basePos.Z), new QAngle(0, 0, 0), new Vector(0, 0, 0));
                    ph.MoveType = MoveType_t.MOVETYPE_NONE;
                    ph.AcceptInput("DisableMotion");
                    report.Add($"phys idx={ph.Index} valid={ph.IsValid} model={ph.CBodyComponent?.SceneNode?.GetSkeletonInstance()?.ModelState?.ModelName}");
                    var phRef = ph;
                    AddTimer(2.0f, () => { try { _selfTestLate += $" phys after 2s valid={phRef.IsValid} pos={(phRef.IsValid ? phRef.AbsOrigin.ToString() : "-")};"; Console.WriteLine($"[SlamMines] selftest phys after 2s valid={phRef.IsValid} pos={(phRef.IsValid ? phRef.AbsOrigin.ToString() : "-")}"); if (phRef.IsValid) phRef.Remove(); } catch (Exception ex) { Console.WriteLine("[SlamMines] phys check error " + ex.Message); } });
                }
                else report.Add("phys=null");
            }
            catch (Exception ex) { report.Add("phys error: " + ex.Message); }
            if (prop != null) { var pr = prop; AddTimer(2.0f, () => { try { _selfTestLate += $" spawned prop after 2s valid={pr.IsValid};"; Console.WriteLine($"[SlamMines] selftest dynprop after 2s valid={pr.IsValid}"); } catch { } }); }

            CBeam? beam = null;
            try
            {
                beam = Utilities.CreateEntityByName<CBeam>("env_beam");
                if (beam != null)
                {
                    beam.Width = 0.25f;
                    beam.EndWidth = 0.25f;
                    beam.Render = Color.FromArgb(150, 255, 40, 40);
                    beam.SetModel(BeamSprite);
                    beam.Teleport(basePos, new QAngle(0, 0, 0), new Vector(0, 0, 0));
                    beam.DispatchSpawn();
                    beam.EndPos.X = basePos.X + 200f;
                    beam.EndPos.Y = basePos.Y;
                    beam.EndPos.Z = basePos.Z;
                    Utilities.SetStateChanged(beam, "CBeam", "m_vecEndPos");
                    report.Add($"beam idx={beam.Index} valid={beam.IsValid} designer={beam.DesignerName}");
                }
                else report.Add("beam=null");
            }
            catch (Exception ex) { report.Add("beam error: " + ex.Message); }

            CHEGrenadeProjectile? he = null;
            if (mode == "he" || mode == "explode" || mode == "detinput" || mode == "initinput")
            {
                try
                {
                    he = Utilities.CreateEntityByName<CHEGrenadeProjectile>("hegrenade_projectile");
                    if (he != null)
                    {
                        he.Teleport(basePos, new QAngle(0, 0, 0), new Vector(0, 0, 0));
                        he.DispatchSpawn();
                        he.Damage = 0f;
                        he.DmgRadius = 1f;
                        he.DetonateTime = mode == "explode" ? Server.CurrentTime : Server.CurrentTime + 30f;
                        if (mode == "detinput" || mode == "initinput")
                        {
                            he.DetonateTime = Server.CurrentTime + 30f;
                            try { he.AcceptInput(mode == "detinput" ? "Detonate" : "InitializeSpawnFromWorld"); report.Add("input sent " + mode); }
                            catch (Exception ex) { report.Add("input error " + ex.Message); }
                        }
                        report.Add($"he idx={he.Index} valid={he.IsValid} dmg={he.Damage} radius={he.DmgRadius} detonateAt={he.DetonateTime:0.00} now={Server.CurrentTime:0.00}");
                    }
                    else report.Add("he=null");
                }
                catch (Exception ex) { report.Add("he error: " + ex.Message); }
            }

            CEnvExplosion? env = null;
            if (mode == "env")
            {
                try
                {
                    env = Utilities.CreateEntityByName<CEnvExplosion>("env_explosion");
                    if (env != null)
                    {
                        env.Magnitude = 0;
                        env.RadiusOverride = 1;
                        env.Spawnflags = 1 | 2;
                        env.Teleport(basePos, new QAngle(0, 0, 0), new Vector(0, 0, 0));
                        env.DispatchSpawn();
                        env.AcceptInput("Explode");
                        report.Add($"env idx={env.Index} valid={env.IsValid}");
                    }
                    else report.Add("env=null");
                }
                catch (Exception ex) { report.Add("env error: " + ex.Message); }
            }

            var cleanup = new List<CBaseEntity>();
            if (prop != null) cleanup.Add(prop);
            if (sat != null) cleanup.Add(sat);
            if (beam != null) cleanup.Add(beam);
            if (he != null) cleanup.Add(he);
            if (env != null) cleanup.Add(env);
            AddTimer(mode == "explode" ? 1.5f : 4.0f, () =>
            {
                foreach (var e in cleanup)
                {
                    try
                    {
                        bool valid = e.IsValid;
                        _selfTestLate += $" cleanup {e.DesignerName} valid={valid};"; Console.WriteLine($"[SlamMines] selftest cleanup {e.DesignerName} valid={valid}");
                        if (valid) e.Remove();
                    }
                    catch (Exception ex) { Console.WriteLine("[SlamMines] selftest cleanup error: " + ex.Message); }
                }
            });
            if (he != null)
            {
                var heRef = he;
                AddTimer(0.5f, () => { try { _selfTestLate += $" he after 0.5s valid={heRef.IsValid};"; Console.WriteLine($"[SlamMines] selftest he after 0.5s valid={heRef.IsValid}"); } catch { } });
            }
        }
        catch (Exception ex)
        {
            report.Add("selftest error: " + ex);
        }
        string line = "[SlamMines] selftest " + mode + ": " + string.Join(" | ", report);
        Console.WriteLine(line);
        info.ReplyToCommand(line);
    }

    private static string StateText(bool on) => on ? "SLAM_ENABLED=1" : "SLAM_ENABLED=0";

    private void OnEnabledCommand(CCSPlayerController? caller, CommandInfo info)
    {
        if (caller != null && caller.IsValid && !caller.IsHLTV)
        {
            // Players can't flip the server toggle from chat.
            info.ReplyToCommand($"[SLAM] {StateText(_enabled)}");
            return;
        }
        if (info.ArgCount >= 2)
        {
            var arg = info.GetArg(1).Trim().ToLowerInvariant();
            bool? want = arg switch
            {
                "1" or "on" or "true" => true,
                "0" or "off" or "false" => false,
                _ => null
            };
            if (want == null)
            {
                info.ReplyToCommand("Usage: css_slam_enabled [1|0]");
            }
            else if (want.Value != _enabled)
            {
                _enabled = want.Value;
                WriteConfig(_enabled);
                if (!_enabled) RemoveAllSlams();
                Server.PrintToChatAll(_enabled
                    ? " \x04[SLAM]\x01 SLAM tripmines are \x04ON\x01. Press \x04E\x01 at a nearby wall to place a tripmine."
                    : " \x04[SLAM]\x01 SLAM tripmines are \x02OFF\x01.");
            }
            else
            {
                WriteConfig(_enabled);
            }
        }
        info.ReplyToCommand($"[SLAM] {StateText(_enabled)} ({(_enabled ? "ON" : "OFF")})");
    }

    private static bool IsLivePlayer(CCSPlayerController? p) =>
        p != null && p.IsValid && !p.IsHLTV;

    private void OnSlamCommand(CCSPlayerController? caller, CommandInfo info)
    {
        if (!IsLivePlayer(caller)) { info.ReplyToCommand("[SLAM] Players only."); return; }
        if (!_enabled) { caller!.PrintToChat(" \x04[SLAM]\x01 SLAM tripmines are turned off."); return; }
        HandleUse(caller!);
    }

    private void OnDetCommand(CCSPlayerController? caller, CommandInfo info)
    {
        if (!IsLivePlayer(caller)) { info.ReplyToCommand("[SLAM] Players only."); return; }
        if (!_enabled) { caller!.PrintToChat(" \x04[SLAM]\x01 SLAM tripmines are turned off."); return; }
        int n = DetonateSatchels(caller!.Slot);
        if (n == 0) caller.PrintToChat(" \x04[SLAM]\x01 You have no remote satchels out.");
    }

    private void OnSlamsCommand(CCSPlayerController? caller, CommandInfo info)
    {
        if (!IsLivePlayer(caller)) { info.ReplyToCommand($"[SLAM] {StateText(_enabled)}"); return; }
        var st = GetState(caller!.Slot);
        int active = _slams.Count(s => !s.Dead && s.OwnerSlot == caller.Slot);
        int satchels = _slams.Count(s => !s.Dead && s.OwnerSlot == caller.Slot && s.Kind == SlamKind.Satchel);
        caller.PrintToChat($" \x04[SLAM]\x01 {(_enabled ? "" : "(OFF) ")}SLAMs left this spawn: \x04{st.Remaining}\x01/{SlamsPerSpawn}. Active: {active} (satchels: {satchels}).");
        caller.PrintToChat(" \x04[SLAM]\x01 Hold \x04F\x01 for 1 second while aiming at a nearby wall = laser tripmine. Hold F 1 second away from walls = drop remote satchel. Quick-tap F (satchel out) or \x04!det\x01 = detonate.");
    }

    private HookResult OnRoundStart(EventRoundStart @event, GameEventInfo info)
    {
        RemoveAllSlams();
        foreach (var st in _states.Values) st.Remaining = SlamsPerSpawn;
        return HookResult.Continue;
    }

    private HookResult OnPlayerSpawn(EventPlayerSpawn @event, GameEventInfo info)
    {
        var p = @event.Userid;
        if (p == null || !p.IsValid) return HookResult.Continue;
        GetState(p.Slot).Remaining = SlamsPerSpawn;
        return HookResult.Continue;
    }

    private HookResult OnPlayerDisconnect(EventPlayerDisconnect @event, GameEventInfo info)
    {
        var p = @event.Userid;
        if (p == null) return HookResult.Continue;
        try { RemoveSlamsOfSlot(p.Slot, "disconnect"); _states.Remove(p.Slot); } catch { }
        return HookResult.Continue;
    }

    private PlayerState GetState(int slot)
    {
        if (!_states.TryGetValue(slot, out var st))
        {
            st = new PlayerState();
            _states[slot] = st;
        }
        return st;
    }

    // ---------------- tick ----------------


    private void OnButtonsChanged(CCSPlayerController player, PlayerButtons pressed, PlayerButtons released)
    {
        if (player == null || !player.IsValid || player.IsHLTV || player.IsBot) return;
        if ((pressed & PlayerButtons.Inspect) != 0) BeginHold(player);
        if ((released & PlayerButtons.Inspect) != 0) EndHold(player);
    }



    private void OnTick()
    {
        _tick++;
        try
        {
            if (_pendingShot.Count > 0)
            {
                var shot = _pendingShot.ToList();
                _pendingShot.Clear();
                foreach (var idx in shot)
                {
                    var s = _slams.FirstOrDefault(x => !x.Dead && x.PropIndex == idx);
                    if (s != null) Detonate(s, "shot");
                }
            }

            var players = Utilities.GetPlayers();

            // F key: CS2 sends inspect as button bit 35 (PlayerButtons.Inspect), not as a +lookatweapon command.
            float now = Server.CurrentTime;
            foreach (var p in players)
            {
                if (p == null || !p.IsValid || p.IsHLTV || p.IsBot) continue;
                var st = GetState(p.Slot);
                bool inspect = IsInspectHeld(p);
                bool wasDown = st.PrevInspect;
                st.PrevInspect = inspect;
                if (!_enabled) continue;
                if (inspect && !wasDown) BeginHold(p);
                else if (!inspect && wasDown) EndHold(p);
            }

            // Hold-to-plant progress.
            foreach (var p in players)
            {
                if (p == null || !p.IsValid || p.IsHLTV) continue;
                if (!_states.TryGetValue(p.Slot, out var st) || !st.Holding || st.HoldCompleted) continue;
                if (!_enabled || !p.PawnIsAlive) { st.Holding = false; st.HoldCompleted = false; continue; }
                float held = now - st.HoldStart;
                if (held >= HoldSeconds)
                {
                    st.HoldCompleted = true;
                    try { PlaceFromHold(p); } catch (Exception ex) { Console.WriteLine("[SlamMines] hold place failed: " + ex.Message); }
                    continue;
                }
                if (now - st.LastProgressPrint >= 0.1f)
                {
                    st.LastProgressPrint = now;
                    p.PrintToCenter($"Planting SLAM... {held:0.0}s / {HoldSeconds:0.0}s");
                }
            }

            if (_slams.Count == 0) return;

            // Validate entities, arm, trigger.
            bool ffa = IsFreeForAll();
            foreach (var s in _slams.ToList())
            {
                if (s.Dead) continue;
                if (s.Prop == null || !s.Prop.IsValid)
                {
                    // Prop vanished (round cleanup etc.)
                    RemoveSlamEntities(s);
                    s.Dead = true;
                    continue;
                }

                if (s.Kind != SlamKind.Tripmine) continue;

                if (!s.Armed)
                {
                    if (now - s.PlaceTime >= ArmDelay)
                    {
                        s.Armed = true;
                        CreateBeam(s);
                        try { s.Prop.EmitSound("buttons.blip1"); } catch { }
                        var owner = FindPlayerBySlot(s.OwnerSlot);
                        if (owner != null && owner.PawnIsAlive) owner.PrintToCenter("SLAM Tripmine armed!");
                    }
                    continue;
                }

                if (s.Beam == null || !s.Beam.IsValid)
                {
                    CreateBeam(s);
                }

                foreach (var p in players)
                {
                    if (p == null || !p.IsValid || p.IsHLTV || !p.PawnIsAlive) continue;
                    // HL2DM behavior: anyone alive who crosses an armed beam sets it off, including the planter
                    // and teammates. The 1.2s arming delay gives the planter time to step clear.
                    var pawn = p.PlayerPawn?.Value;
                    if (pawn == null || !pawn.IsValid || pawn.AbsOrigin == null) continue;
                    var o = pawn.AbsOrigin;
                    var a = new Vector(o.X, o.Y, o.Z + 12f);
                    var b = new Vector(o.X, o.Y, o.Z + 64f);
                    if (SegmentDistance(a, b, s.BeamStart, s.BeamEnd) < TriggerRadius)
                    {
                        Detonate(s, "laser");
                        break;
                    }
                }
            }

            _slams.RemoveAll(s => s.Dead);
        }
        catch (Exception ex)
        {
            if (_tick % 640 == 0) Console.WriteLine($"[SlamMines] tick error: {ex}");
        }
    }

    private HookResult OnEntityTakeDamagePre(CBaseEntity victim, CTakeDamageInfo info)
    {
        try
        {
            if (victim == null || !victim.IsValid || _slams.Count == 0) return HookResult.Continue;
            uint idx = victim.Index;
            var s = _slams.FirstOrDefault(x => !x.Dead && x.PropIndex == idx);
            if (s != null && s.Kind == SlamKind.Tripmine)
            {
                _pendingShot.Add(idx);
            }
        }
        catch { }
        return HookResult.Continue;
    }

    private bool IsFreeForAll()
    {
        try
        {
            _ffaCvar ??= ConVar.Find("mp_teammates_are_enemies");
            if (_ffaCvar == null) return false;
            return _ffaCvar.GetPrimitiveValue<bool>();
        }
        catch { return false; }
    }

    private static bool IsEnemy(CCSPlayerController p, Slam s, bool ffa)
    {
        if (ffa) return true;
        if (p.Team != CsTeam.Terrorist && p.Team != CsTeam.CounterTerrorist) return false;
        return p.Team != s.OwnerTeam;
    }

    private static CCSPlayerController? FindPlayerBySlot(int slot)
    {
        foreach (var p in Utilities.GetPlayers())
            if (p != null && p.IsValid && !p.IsHLTV && p.Slot == slot) return p;
        return null;
    }


    private const float HoldSeconds = 1.0f;

    private HookResult OnSprayStartListener(CCSPlayerController? player, CommandInfo info)
    {
        if (player != null) Console.WriteLine($"[SlamMines] key command '{info.GetCommandString}' from {player.PlayerName}");
        BeginHold(player);
        return HookResult.Continue;
    }

    private HookResult OnSprayEndListener(CCSPlayerController? player, CommandInfo info)
    {
        EndHold(player);
        return HookResult.Continue;
    }

    private void OnHoldStartCommand(CCSPlayerController? caller, CommandInfo info) => BeginHold(caller);
    private void OnHoldEndCommand(CCSPlayerController? caller, CommandInfo info) => EndHold(caller);

    private static bool IsInspectHeld(CCSPlayerController p)
    {
        const ulong inspectBit = (ulong)PlayerButtons.Inspect; // 1UL << 35
        try
        {
            if (((ulong)p.Buttons & inspectBit) != 0) return true;
        }
        catch { }
        try
        {
            var pawn = p.PlayerPawn?.Value;
            var ms = pawn?.MovementServices;
            if (ms != null)
            {
                var states = ms.Buttons.ButtonStates;
                if (states.Length > 0 && (states[0] & inspectBit) != 0) return true;
            }
        }
        catch { }
        return false;
    }

    private void BeginHold(CCSPlayerController? player)
    {
        if (!IsLivePlayer(player) || player!.IsBot) return;
        if (!_enabled) { player.PrintToChat(" \x04[SLAM]\x01 SLAM tripmines are turned off."); return; }
        if (!player.PawnIsAlive) return;
        var st = GetState(player.Slot);
        if (st.Holding) return; // ignore repeats while held
        st.Holding = true;
        st.HoldCompleted = false;
        st.HoldStart = Server.CurrentTime;
        st.LastProgressPrint = 0f;
        player.PrintToCenter($"Planting SLAM... 0.0s / {HoldSeconds:0.0}s");
    }

    private void EndHold(CCSPlayerController? player)
    {
        if (!IsLivePlayer(player)) return;
        var st = GetState(player!.Slot);
        if (!st.Holding) return;
        bool completed = st.HoldCompleted;
        st.Holding = false;
        st.HoldCompleted = false;
        if (completed || !_enabled) return;
        if (!player.PawnIsAlive) return;

        // Released early: quick tap detonates a remote satchel if one is out, otherwise cancels.
        int n = DetonateSatchels(player.Slot);
        if (n == 0) player.PrintToCenter("SLAM plant cancelled");
    }

    private void PlaceFromHold(CCSPlayerController player)
    {
        var pawn = player.PlayerPawn?.Value;
        if (!player.PawnIsAlive || pawn == null || !pawn.IsValid || pawn.AbsOrigin == null) return;

        var eye = GetEyePosition(pawn);
        var fwd = Forward(pawn.EyeAngles);
        var end = new Vector(eye.X + fwd.X * WallReach, eye.Y + fwd.Y * WallReach, eye.Z + fwd.Z * WallReach);

        bool hasHit = false;
        TraceResult hit = default;
        try
        {
            var opts = new TraceOptions { InteractsAs = Contents.Empty, InteractsWith = Contents.Solid | Contents.Window, InteractsExclude = Contents.Empty };
            var tr = Trace.TraceEndShape(eye, end, pawn, opts);
            if (tr.DidHit() && tr.Fraction < 1.0f) { hit = tr; hasHit = true; }
        }
        catch (Exception ex) { Console.WriteLine($"[SlamMines] trace failed: {ex.Message}"); }

        if (hasHit && Math.Abs(hit.Normal.Z) < 0.6f)
        {
            PlaceTripmine(player, pawn, hit);
            return;
        }
        // Held 1s away from a wall: drop a satchel (detonation is the quick tap / !det).
        DropSatchel(player, pawn, fwd);
    }

    private HookResult OnPlayerDeathCancelHold(EventPlayerDeath @event, GameEventInfo info)
    {
        var p = @event.Userid;
        if (p != null && _states.TryGetValue(p.Slot, out var st)) { st.Holding = false; st.HoldCompleted = false; }
        return HookResult.Continue;
    }

    // ---------------- use logic ----------------

    private void HandleUse(CCSPlayerController player)
    {
        var pawn = player.PlayerPawn?.Value;
        if (!player.PawnIsAlive || pawn == null || !pawn.IsValid || pawn.AbsOrigin == null) return;

        var eye = GetEyePosition(pawn);
        var ang = pawn.EyeAngles;
        var fwd = Forward(ang);
        var end = new Vector(eye.X + fwd.X * WallReach, eye.Y + fwd.Y * WallReach, eye.Z + fwd.Z * WallReach);

        bool hasHit = false;
        TraceResult hit = default;
        try
        {
            var opts = new TraceOptions
            {
                InteractsAs = Contents.Empty,
                InteractsWith = Contents.Solid | Contents.Window,
                InteractsExclude = Contents.Empty
            };
            var tr = Trace.TraceEndShape(eye, end, pawn, opts);
            if (tr.DidHit() && tr.Fraction < 1.0f) { hit = tr; hasHit = true; }
        }
        catch (Exception ex)
        {
            Console.WriteLine($"[SlamMines] trace failed: {ex.Message}");
        }

        bool wall = false;
        if (hasHit)
        {
            var n = hit.Normal;
            // Walls are mostly vertical surfaces; floors/ceilings drop a satchel instead.
            if (Math.Abs(n.Z) < 0.6f) wall = true;
        }

        if (wall && hasHit)
        {
            PlaceTripmine(player, pawn, hit);
            return;
        }

        // Not aiming at a close wall: detonate satchels if any, otherwise drop one.
        if (DetonateSatchels(player.Slot) > 0) return;
        DropSatchel(player, pawn, fwd);
    }

    private bool CanPlace(CCSPlayerController player)
    {
        var st = GetState(player.Slot);
        if (st.Remaining <= 0)
        {
            player.PrintToChat($" \x04[SLAM]\x01 No SLAMs left — you get {SlamsPerSpawn} per spawn.");
            return false;
        }
        return true;
    }

    private void EnforceActiveLimit(int slot)
    {
        var mine = _slams.Where(s => !s.Dead && s.OwnerSlot == slot).OrderBy(s => s.Id).ToList();
        while (mine.Count >= MaxActivePerPlayer)
        {
            var oldest = mine[0];
            mine.RemoveAt(0);
            RemoveSlamEntities(oldest);
            oldest.Dead = true;
        }
        _slams.RemoveAll(s => s.Dead);
    }

    private void PlaceTripmine(CCSPlayerController player, CCSPlayerPawn pawn, TraceResult hit)
    {
        if (!CanPlace(player)) return;
        EnforceActiveLimit(player.Slot);

        var n = hit.Normal;
        var hp = hit.HitPoint;
        // Bottom sits flush on the wall surface (small offset avoids z-fighting).
        var pos = new Vector(hp.X + n.X * 0.5f, hp.Y + n.Y * 0.5f, hp.Z + n.Z * 0.5f);

        // Mount the mine by its flat bottom: rotate so the model's local +Z (top face) points out of the
        // wall along the normal, which is also the laser direction. Source up-vector for roll 0 is
        // (sin(pitch)cos(yaw), sin(pitch)sin(yaw), cos(pitch)); pitch = atan2(horizontal, nz) gives
        // +90 on a vertical wall, which lays local +X down and local +Z straight out along yaw.
        float horiz = (float)Math.Sqrt(n.X * n.X + n.Y * n.Y);
        float yaw = (float)(Math.Atan2(n.Y, n.X) * 180.0 / Math.PI);
        float pitch = (float)(Math.Atan2(horiz, n.Z) * 180.0 / Math.PI);
        var angles = new QAngle(pitch, yaw, 0f);

        var prop = SpawnProp(TripmineModel, pos, angles, shootable: true);
        if (prop == null)
        {
            player.PrintToChat(" \x04[SLAM]\x01 Could not place the tripmine.");
            return;
        }

        // Laser goes straight out from the wall, up to 350 units or the opposite wall.
        // Start the laser just outside the top face of the C4 (about 3 units thick) along the normal.
        float beamOffset = 0.5f + TripmineThickness + 1.5f;
        var beamStart = new Vector(hp.X + n.X * beamOffset, hp.Y + n.Y * beamOffset, hp.Z + n.Z * beamOffset);
        var far = new Vector(beamStart.X + n.X * BeamMaxLength, beamStart.Y + n.Y * BeamMaxLength, beamStart.Z + n.Z * BeamMaxLength);
        var beamEnd = far;
        try
        {
            var opts = new TraceOptions { InteractsAs = Contents.Empty, InteractsWith = Contents.Solid | Contents.Window, InteractsExclude = Contents.Empty };
            var tr = Trace.TraceEndShape(beamStart, far, prop, opts);
            if (tr.DidHit() && tr.Fraction < 1.0f)
                beamEnd = new Vector(tr.HitPoint.X, tr.HitPoint.Y, tr.HitPoint.Z);
        }
        catch { }

        var s = new Slam
        {
            Id = _nextId++,
            OwnerSlot = player.Slot,
            OwnerName = player.PlayerName,
            OwnerTeam = player.Team,
            Kind = SlamKind.Tripmine,
            Prop = prop,
            PropIndex = prop.Index,
            Pos = pos,
            BeamStart = beamStart,
            BeamEnd = beamEnd,
            PlaceTime = Server.CurrentTime,
            Armed = false
        };
        _slams.Add(s);
        var st = GetState(player.Slot);
        st.Remaining--;
        try { prop.EmitSound("c4.disarmfinish"); } catch { }
        player.PrintToChat($" \x04[SLAM]\x01 Tripmine placed — arming in 1.2s. SLAMs left: \x04{st.Remaining}\x01");
    }

    private void DropSatchel(CCSPlayerController player, CCSPlayerPawn pawn, Vector fwd)
    {
        if (!CanPlace(player)) return;
        EnforceActiveLimit(player.Slot);

        var o = pawn.AbsOrigin;
        float fx = fwd.X, fy = fwd.Y;
        float len = (float)Math.Sqrt(fx * fx + fy * fy);
        if (len < 0.01f) { fx = 1; fy = 0; len = 1; }
        fx /= len; fy /= len;
        var start = new Vector(o.X + fx * 36f, o.Y + fy * 36f, o.Z + 24f);
        var down = new Vector(start.X, start.Y, start.Z - 200f);
        var pos = new Vector(start.X, start.Y, o.Z + 2f);
        try
        {
            var opts = new TraceOptions { InteractsAs = Contents.Empty, InteractsWith = Contents.Solid | Contents.Window, InteractsExclude = Contents.Empty };
            var tr = Trace.TraceEndShape(start, down, pawn, opts);
            if (tr.DidHit() && tr.Fraction < 1.0f)
                pos = new Vector(tr.HitPoint.X, tr.HitPoint.Y, tr.HitPoint.Z + 1.5f);
        }
        catch { }

        var prop = SpawnProp(SatchelModel, pos, new QAngle(0f, pawn.EyeAngles.Y, 0f), shootable: false);
        if (prop == null)
        {
            player.PrintToChat(" \x04[SLAM]\x01 Could not drop the satchel.");
            return;
        }

        var s = new Slam
        {
            Id = _nextId++,
            OwnerSlot = player.Slot,
            OwnerName = player.PlayerName,
            OwnerTeam = player.Team,
            Kind = SlamKind.Satchel,
            Prop = prop,
            PropIndex = prop.Index,
            Pos = pos,
            PlaceTime = Server.CurrentTime,
            Armed = true
        };
        _slams.Add(s);
        var st = GetState(player.Slot);
        st.Remaining--;
        player.PrintToChat($" \x04[SLAM]\x01 SLAM Satchel dropped — quick-tap F or !det to detonate! SLAMs left: \x04{st.Remaining}\x01");
    }


    private const string ExplosionParticle = "particles/explosions_fx/explosion_hegrenade_brief.vpcf";

    private void SpawnExplosionFx(Vector pos)
    {
        try
        {
            var fx = Utilities.CreateEntityByName<CParticleSystem>("info_particle_system");
            if (fx == null) return;
            fx.EffectName = ExplosionParticle;
            fx.StartActive = true;
            fx.Teleport(new Vector(pos.X, pos.Y, pos.Z + 4f), new QAngle(0, 0, 0), new Vector(0, 0, 0));
            fx.DispatchSpawn();
            fx.AcceptInput("Start");
            var f = fx;
            AddTimer(4.0f, () => { try { if (f.IsValid) f.Remove(); } catch { } });
        }
        catch (Exception ex) { Console.WriteLine("[SlamMines] explosion fx failed: " + ex.Message); }
    }

    private Blast? FindRecentBlast(Vector? victimPos)
    {
        float now = Server.CurrentTime;
        _recentBlasts.RemoveAll(b => now - b.Time > 0.5f);
        if (_recentBlasts.Count == 0) return null;
        Blast? best = null;
        float bestD = float.MaxValue;
        foreach (var b in _recentBlasts)
        {
            float d = victimPos == null ? 0f : Length(Sub(victimPos, b.Pos));
            if (d < bestD) { bestD = d; best = b; }
        }
        if (victimPos != null && bestD > ExplosionRadius + 80f) return null;
        return best;
    }

    private HookResult OnBlastDamageCredit(CBaseEntity victim, CTakeDamageInfo info)
    {
        try
        {
            if (_recentBlasts.Count == 0 || victim == null || !victim.IsValid) return HookResult.Continue;
            if ((info.BitsDamageType & DamageTypes_t.DMG_BLAST) == 0) return HookResult.Continue;
            var b = FindRecentBlast(victim.AbsOrigin);
            if (b == null || b.OwnerPawn == null || !b.OwnerPawn.IsValid) return HookResult.Continue;
            info.Attacker.Raw = b.OwnerPawn.EntityHandle.Raw;
        }
        catch { }
        return HookResult.Continue;
    }

    private HookResult OnPlayerHurtCredit(EventPlayerHurt @event, GameEventInfo info)
    {
        try
        {
            if (_recentBlasts.Count == 0) return HookResult.Continue;
            var victim = @event.Userid;
            var attacker = @event.Attacker;
            if (attacker != null && attacker.IsValid) return HookResult.Continue; // already credited to a player
            var vp = victim?.PlayerPawn?.Value?.AbsOrigin;
            var b = FindRecentBlast(vp);
            if (b == null) return HookResult.Continue;
            var owner = FindPlayerBySlot(b.OwnerSlot);
            if (owner == null || !owner.IsValid) return HookResult.Continue;
            @event.Attacker = owner;
            if (victim != null) _blastVictims[victim.Slot] = (b.OwnerSlot, Server.CurrentTime);
        }
        catch { }
        return HookResult.Continue;
    }

    private HookResult OnPlayerDeathCredit(EventPlayerDeath @event, GameEventInfo info)
    {
        try
        {
            var victim = @event.Userid;
            if (victim == null) return HookResult.Continue;
            if (_slamDeaths.TryGetValue(victim.Slot, out var sd) && Server.CurrentTime - sd.Time < 2.0f)
            {
                var slamOwner = FindPlayerBySlot(sd.Slot);
                if (slamOwner != null && slamOwner.IsValid && sd.Slot != victim.Slot)
                {
                    @event.Attacker = slamOwner;
                    @event.Weapon = "hegrenade";
                }
                else if (sd.Slot == victim.Slot)
                {
                    @event.Weapon = "hegrenade";
                }
                return HookResult.Continue;
            }
            var attacker = @event.Attacker;
            if (attacker != null && attacker.IsValid) return HookResult.Continue;
            int ownerSlot = -1;
            if (_blastVictims.TryGetValue(victim.Slot, out var v) && Server.CurrentTime - v.Time < 1.0f) ownerSlot = v.Slot;
            else
            {
                var b = FindRecentBlast(victim.PlayerPawn?.Value?.AbsOrigin);
                if (b != null) ownerSlot = b.OwnerSlot;
            }
            if (ownerSlot < 0) return HookResult.Continue;
            var owner = FindPlayerBySlot(ownerSlot);
            if (owner == null || !owner.IsValid) return HookResult.Continue;
            @event.Attacker = owner;
            @event.Weapon = "hegrenade";
        }
        catch { }
        return HookResult.Continue;
    }


    private const string BigExplosionParticle = "particles/explosions_fx/explosion_c4_500.vpcf";

    private void SpawnBigExplosionFx(Vector pos)
    {
        try
        {
            var fx = Utilities.CreateEntityByName<CParticleSystem>("info_particle_system");
            if (fx == null) return;
            fx.EffectName = BigExplosionParticle;
            fx.StartActive = true;
            fx.Teleport(new Vector(pos.X, pos.Y, pos.Z + 6f), new QAngle(0, 0, 0), new Vector(0, 0, 0));
            fx.DispatchSpawn();
            fx.AcceptInput("Start");
            var f = fx;
            AddTimer(5.0f, () => { try { if (f.IsValid) f.Remove(); } catch { } });
        }
        catch (Exception ex) { Console.WriteLine("[SlamMines] big explosion fx failed: " + ex.Message); }
    }

    private void SpawnShake(Vector pos)
    {
        try
        {
            var shake = Utilities.CreateEntityByName<CEnvShake>("env_shake");
            if (shake == null) return;
            shake.Amplitude = 16f;
            shake.Frequency = 60f;
            shake.Duration = 1.0f;
            shake.Radius = 900f;
            shake.Teleport(pos, new QAngle(0, 0, 0), new Vector(0, 0, 0));
            shake.DispatchSpawn();
            shake.AcceptInput("StartShake");
            var sh = shake;
            AddTimer(1.5f, () => { try { if (sh.IsValid) sh.Remove(); } catch { } });
        }
        catch (Exception ex) { Console.WriteLine("[SlamMines] shake failed: " + ex.Message); }
    }


    [StructLayout(LayoutKind.Sequential)]
    private struct AttackerInfo_t
    {
        public bool NeedInit;
        public bool IsPawn;
        public bool IsWorld;
        public uint AttackerPawn;
        public int AttackerPlayerSlot;
        public int TeamChecked;
        public int Team;
    }

    private bool TryDealAttributedDamage(CCSPlayerPawn victim, CCSPlayerController? owner, int ownerSlot, int damage)
    {
        IntPtr ptr = IntPtr.Zero;
        IntPtr ptr2 = IntPtr.Zero;
        try
        {
            CCSPlayerPawn? attackerPawn = null;
            CCSPlayerController? attacker = owner;
            if (attacker == null || !attacker.IsValid) attacker = FindPlayerBySlot(ownerSlot);
            if (attacker != null && attacker.IsValid)
            {
                var ap = attacker.PlayerPawn?.Value;
                if (ap != null && ap.IsValid) attackerPawn = ap;
            }
            if (attackerPawn == null || attacker == null) return false;

            int size = Schema.GetClassSize("CTakeDamageInfo");
            if (size <= 0 || size > 4096) return false;
            ptr = Marshal.AllocHGlobal(size);
            for (int i = 0; i < size; i++) Marshal.WriteByte(ptr, i, 0);
            var damageInfo = new CTakeDamageInfo(ptr);

            var attackerInfo = new AttackerInfo_t
            {
                NeedInit = true,
                IsPawn = true,
                AttackerPawn = attackerPawn.EntityHandle.Raw,
                AttackerPlayerSlot = attacker.Slot,
            };
            int infoOffset = 0x88;
            try
            {
                int off = Schema.GetSchemaOffset("CTakeDamageInfo", "m_AttackerInfo");
                if (off > 0 && off < size) infoOffset = off;
            }
            catch { }
            if (infoOffset + Marshal.SizeOf<AttackerInfo_t>() <= size)
                Marshal.StructureToPtr(attackerInfo, new IntPtr(ptr.ToInt64() + infoOffset), false);

            Schema.SetSchemaValue(damageInfo.Handle, "CTakeDamageInfo", "m_hInflictor", attackerPawn.EntityHandle.Raw);
            Schema.SetSchemaValue(damageInfo.Handle, "CTakeDamageInfo", "m_hAttacker", attackerPawn.EntityHandle.Raw);
            damageInfo.Damage = damage;
            damageInfo.OriginalDamage = damage;
            damageInfo.BitsDamageType = DamageTypes_t.DMG_BLAST;
            damageInfo.DamageFlags = TakeDamageFlags_t.DFLAG_IGNORE_ARMOR;

            int size2 = Schema.GetClassSize("CTakeDamageResult");
            if (size2 <= 0 || size2 > 4096) return false;
            ptr2 = Marshal.AllocHGlobal(size2);
            for (int i = 0; i < size2; i++) Marshal.WriteByte(ptr2, i, 0);
            var damageResult = new CTakeDamageResult(ptr2);
            Schema.SetSchemaValue(damageResult.Handle, "CTakeDamageResult", "m_pOriginatingInfo", damageInfo.Handle);
            damageResult.HealthBefore = victim.Health;
            damageResult.HealthLost = damage;
            damageResult.DamageDealt = damage;
            damageResult.PreModifiedDamage = damage;
            damageResult.TotalledHealthLost = damage;
            damageResult.TotalledDamageDealt = damage;
            damageResult.WasDamageSuppressed = false;

            VirtualFunctions.CBaseEntity_TakeDamageOldFunc.Invoke(victim, damageInfo, damageResult);
            return !victim.IsValid || victim.Health <= 0 || victim.LifeState != 0;
        }
        catch (Exception ex)
        {
            Console.WriteLine("[SlamMines] attributed damage failed: " + ex.Message);
            return false;
        }
        finally
        {
            if (ptr != IntPtr.Zero) Marshal.FreeHGlobal(ptr);
            if (ptr2 != IntPtr.Zero) Marshal.FreeHGlobal(ptr2);
        }
    }

    private void ApplyBlastDamage(Slam s, Vector pos, CCSPlayerController? owner)
    {
        // Measure from a point pushed out of the wall so a wall-mounted mine still reaches the hallway.
        var center = new Vector(pos.X, pos.Y, pos.Z);
        var hits = new List<string>();
        foreach (var p in Utilities.GetPlayers())
        {
            try
            {
                if (p == null || !p.IsValid || p.IsHLTV || !p.PawnIsAlive) continue;
                var pawn = p.PlayerPawn?.Value;
                if (pawn == null || !pawn.IsValid || pawn.AbsOrigin == null) continue;
                var o = pawn.AbsOrigin;
                // Closest point on the player's body (feet to head) to the blast.
                float cx = o.X, cy = o.Y;
                float cz = Math.Clamp(center.Z, o.Z, o.Z + 72f);
                float dx = cx - center.X, dy = cy - center.Y, dz = cz - center.Z;
                float dist = (float)Math.Sqrt(dx * dx + dy * dy + dz * dz);
                if (dist > ExplosionRadius) continue;

                float t = Math.Clamp(dist / ExplosionRadius, 0f, 1f);
                int dmg = (int)MathF.Round(ExplosionDamage - (ExplosionDamage - ExplosionEdgeDamage) * t);
                if (dmg < 1) continue;

                int before = pawn.Health;
                int armorBefore = pawn.ArmorValue;
                int after = before - dmg;
                bool killed = after <= 0;

                if (!killed)
                {
                    pawn.Health = after;
                    Utilities.SetStateChanged(pawn, "CBaseEntity", "m_iHealth");
                }
                else
                {
                    // Native attributed damage so the kill feed, scoreboard, and DM score credit the planter.
                    // A planter killed by their own SLAM is still a self-kill.
                    bool credited = TryDealAttributedDamage(pawn, owner, s.OwnerSlot, Math.Max(dmg, before + armorBefore + 100));
                    if (!credited)
                    {
                        pawn.Health = 0;
                        Utilities.SetStateChanged(pawn, "CBaseEntity", "m_iHealth");
                        try { pawn.CommitSuicide(false, true); } catch (Exception ex) { Console.WriteLine("[SlamMines] CommitSuicide failed: " + ex.Message); }
                    }
                    _slamDeaths[p.Slot] = (s.OwnerSlot, Server.CurrentTime);
                }

                bool self = p.Slot == s.OwnerSlot;
                string ownerName = owner != null && owner.IsValid ? owner.PlayerName : s.OwnerName;
                if (killed)
                {
                    if (self) Server.PrintToChatAll($" \x04[SLAM]\x01 {p.PlayerName} was blown up by their own SLAM!");
                    else Server.PrintToChatAll($" \x04[SLAM]\x01 {ownerName} blew up {p.PlayerName} with a SLAM!");
                    if (owner != null && owner.IsValid && !self) owner.PrintToCenter($"SLAM kill: {p.PlayerName}");
                }
                else
                {
                    p.PrintToChat($" \x04[SLAM]\x01 SLAM blast hit you for \x02{dmg}\x01 damage.");
                }
                hits.Add($"{p.PlayerName} d={dist:0} dmg={dmg} hp {before}->{pawn.Health} armor={armorBefore} killed={killed} aliveAfter={p.PawnIsAlive}");
            }
            catch (Exception ex)
            {
                Console.WriteLine("[SlamMines] blast damage error: " + ex.Message);
            }
        }
        _lastBlastReport = $"SLAM #{s.Id} blast at ({pos.X:0},{pos.Y:0},{pos.Z:0}): " + (hits.Count == 0 ? "nobody in range" : string.Join(" | ", hits));
        Console.WriteLine("[SlamMines] " + _lastBlastReport);
    }

    private CPhysicsProp? SpawnProp(string model, Vector pos, QAngle angles, bool shootable)
    {
        try
        {
            var prop = Utilities.CreateEntityByName<CPhysicsProp>("prop_physics_override");
            if (prop == null) return null;
            prop.SetModel(model);
            prop.DispatchSpawn();
            prop.Teleport(pos, angles, new Vector(0, 0, 0));
            prop.MoveType = MoveType_t.MOVETYPE_NONE;
            try { prop.AcceptInput("DisableMotion"); } catch { }
            if (shootable)
            {
                prop.Health = 10000;
                prop.MaxHealth = 10000;
                prop.TakeDamageFlags = TakeDamageFlags_t.DFLAG_ALWAYS_FIRE_DAMAGE_EVENTS;
            }
            // No glow / x-ray: SLAM props must be hidden by walls like any normal prop.
            prop.Glow.Glowing = false;
            prop.Glow.GlowType = 0;
            prop.Glow.EligibleForScreenHighlight = false;
            return prop;
        }
        catch (Exception ex)
        {
            Console.WriteLine($"[SlamMines] prop spawn failed: {ex.Message}");
            return null;
        }
    }

    private void CreateBeam(Slam s)
    {
        try
        {
            var beam = Utilities.CreateEntityByName<CBeam>("env_beam");
            if (beam == null) return;
            bool isT = s.OwnerTeam == CsTeam.Terrorist;
            var color = isT ? Color.FromArgb(150, 255, 40, 40) : Color.FromArgb(150, 40, 170, 255);
            beam.Width = 0.25f;
            beam.EndWidth = 0.25f;
            beam.Render = color;
            beam.SetModel(BeamSprite);
            beam.Teleport(s.BeamStart, new QAngle(0, 0, 0), new Vector(0, 0, 0));
            beam.DispatchSpawn();
            beam.EndPos.X = s.BeamEnd.X;
            beam.EndPos.Y = s.BeamEnd.Y;
            beam.EndPos.Z = s.BeamEnd.Z;
            Utilities.SetStateChanged(beam, "CBeam", "m_vecEndPos");
            s.Beam = beam;
        }
        catch (Exception ex)
        {
            Console.WriteLine($"[SlamMines] beam spawn failed: {ex.Message}");
        }
    }

    private int DetonateSatchels(int slot)
    {
        var list = _slams.Where(s => !s.Dead && s.OwnerSlot == slot && s.Kind == SlamKind.Satchel).ToList();
        foreach (var s in list) Detonate(s, "remote");
        _slams.RemoveAll(s => s.Dead);
        return list.Count;
    }

    private void Detonate(Slam s, string reason)
    {
        if (s.Dead) return;
        s.Dead = true;
        var pos = new Vector(s.Pos.X, s.Pos.Y, s.Pos.Z);
        if (s.Prop != null && s.Prop.IsValid && s.Prop.AbsOrigin != null)
            pos = new Vector(s.Prop.AbsOrigin.X, s.Prop.AbsOrigin.Y, s.Prop.AbsOrigin.Z);
        RemoveSlamEntities(s);

        var owner = FindPlayerBySlot(s.OwnerSlot);
        CCSPlayerPawn? ownerPawn = null;
        if (owner != null)
        {
            var pw = owner.PlayerPawn?.Value;
            if (pw != null && pw.IsValid) ownerPawn = pw;
        }

        // Visuals + sound: env_explosion with damage disabled (spawnflag 1), so it never double-damages.
        try
        {
            var ex = Utilities.CreateEntityByName<CEnvExplosion>("env_explosion");
            if (ex != null)
            {
                ex.Magnitude = ExplosionDamage;
                ex.RadiusOverride = (int)ExplosionRadius;
                ex.Spawnflags = 1 | 2; // no damage, repeatable
                ex.Teleport(new Vector(pos.X, pos.Y, pos.Z + 6f), new QAngle(0, 0, 0), new Vector(0, 0, 0));
                ex.DispatchSpawn();
                ex.AcceptInput("Explode");
                var ent = ex;
                AddTimer(0.25f, () => { try { if (ent.IsValid) ent.Remove(); } catch { } });
            }
        }
        catch (Exception ex2)
        {
            Console.WriteLine($"[SlamMines] env_explosion failed: {ex2.Message}");
        }
        SpawnExplosionFx(pos);
        SpawnBigExplosionFx(pos);
        SpawnShake(pos);

        // Guaranteed blast damage: distance-based, hits every alive player in range (owner included).
        ApplyBlastDamage(s, pos, owner);
        Console.WriteLine($"[SlamMines] SLAM #{s.Id} ({s.Kind}) of {s.OwnerName} detonated ({reason}).");
    }

    private static void RemoveSlamEntities(Slam s)
    {
        try { if (s.Beam != null && s.Beam.IsValid) s.Beam.Remove(); } catch { }
        try { if (s.Prop != null && s.Prop.IsValid) s.Prop.Remove(); } catch { }
        s.Beam = null;
        s.Prop = null;
    }

    private void RemoveAllSlams()
    {
        foreach (var s in _slams) { RemoveSlamEntities(s); s.Dead = true; }
        _slams.Clear();
        _pendingShot.Clear();
    }

    private void RemoveSlamsOfSlot(int slot, string reason)
    {
        foreach (var s in _slams.Where(x => x.OwnerSlot == slot).ToList()) { RemoveSlamEntities(s); s.Dead = true; }
        _slams.RemoveAll(s => s.Dead);
    }

    // ---------------- math ----------------

    private static Vector GetEyePosition(CCSPlayerPawn pawn)
    {
        var o = pawn.AbsOrigin;
        float vz = 64f;
        try { vz = pawn.ViewOffset.Z; } catch { }
        if (vz < 10f) vz = 64f;
        return new Vector(o.X, o.Y, o.Z + vz);
    }

    private static Vector Forward(QAngle a)
    {
        double p = a.X * Math.PI / 180.0;
        double y = a.Y * Math.PI / 180.0;
        return new Vector((float)(Math.Cos(p) * Math.Cos(y)), (float)(Math.Cos(p) * Math.Sin(y)), (float)(-Math.Sin(p)));
    }

    private static float Dot(Vector a, Vector b) => a.X * b.X + a.Y * b.Y + a.Z * b.Z;
    private static Vector Sub(Vector a, Vector b) => new(a.X - b.X, a.Y - b.Y, a.Z - b.Z);

    // Distance between segments p1-q1 and p2-q2 (Ericson, Real-Time Collision Detection).
    private static float SegmentDistance(Vector p1, Vector q1, Vector p2, Vector q2)
    {
        const float eps = 1e-6f;
        var d1 = Sub(q1, p1);
        var d2 = Sub(q2, p2);
        var r = Sub(p1, p2);
        float a = Dot(d1, d1);
        float e = Dot(d2, d2);
        float f = Dot(d2, r);
        float s, t;
        if (a <= eps && e <= eps) return Length(r);
        if (a <= eps)
        {
            s = 0f;
            t = Math.Clamp(f / e, 0f, 1f);
        }
        else
        {
            float c = Dot(d1, r);
            if (e <= eps)
            {
                t = 0f;
                s = Math.Clamp(-c / a, 0f, 1f);
            }
            else
            {
                float b = Dot(d1, d2);
                float denom = a * e - b * b;
                s = denom > eps ? Math.Clamp((b * f - c * e) / denom, 0f, 1f) : 0f;
                t = (b * s + f) / e;
                if (t < 0f) { t = 0f; s = Math.Clamp(-c / a, 0f, 1f); }
                else if (t > 1f) { t = 1f; s = Math.Clamp((b - c) / a, 0f, 1f); }
            }
        }
        var c1 = new Vector(p1.X + d1.X * s, p1.Y + d1.Y * s, p1.Z + d1.Z * s);
        var c2 = new Vector(p2.X + d2.X * t, p2.Y + d2.Y * t, p2.Z + d2.Z * t);
        return Length(Sub(c1, c2));
    }

    private static float Length(Vector v) => (float)Math.Sqrt(v.X * v.X + v.Y * v.Y + v.Z * v.Z);
}
