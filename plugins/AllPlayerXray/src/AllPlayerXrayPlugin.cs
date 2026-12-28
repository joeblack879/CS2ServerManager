using System.Drawing;
using CounterStrikeSharp.API;
using CounterStrikeSharp.API.Core;
using CounterStrikeSharp.API.Modules.Commands;
using CounterStrikeSharp.API.Modules.Utils;

namespace AllPlayerXray;

public class AllPlayerXrayPlugin : BasePlugin
{
    public override string ModuleName => "All Player Xray";
    public override string ModuleVersion => "1.0.0";
    public override string ModuleAuthor => "CS2 LAN Server Manager Contributors";
    public override string ModuleDescription => "Server-side toggle that shows every player and bot through walls for everyone.";

    private sealed class GlowPair
    {
        public required CDynamicProp GlowEnt { get; init; }
        public required CDynamicProp ModelRelay { get; init; }
    }

    private readonly Dictionary<int, GlowPair> _glows = new();
    private readonly HashSet<int> _pending = new();
    private bool _enabled;
    private bool _roundInProgress;
    private int _generation;

    public override void Load(bool hotReload)
    {
        RegisterListener<Listeners.CheckTransmit>(OnCheckTransmit);
        RegisterListener<Listeners.OnMapStart>(OnMapStart);

        RegisterEventHandler<EventRoundEnd>(OnRoundEnd);
        RegisterEventHandler<EventRoundStart>(OnRoundStart);
        RegisterEventHandler<EventPlayerDeath>(OnPlayerDeath);
        RegisterEventHandler<EventPlayerDisconnect>(OnPlayerDisconnect);
        RegisterEventHandler<EventPlayerSpawn>(OnPlayerSpawn, HookMode.Post);
        RegisterEventHandler<EventPlayerTeam>(OnPlayerTeam);

        AddCommand("css_xray_all", "Toggle x-ray outlines for everyone. Usage: css_xray_all [1|0]", OnXrayCommand);

        AddTimer(1.0f, () =>
        {
            if (_roundInProgress) return;
            _roundInProgress = true;
            if (_enabled) ScheduleAllAlive();
        });
    }

    public override void Unload(bool hotReload)
    {
        _enabled = false;
        _roundInProgress = false;
        _generation++;
        _pending.Clear();
        RemoveAllGlows();
    }

    private void OnMapStart(string mapName)
    {
        _roundInProgress = false;
        _generation++;
        _pending.Clear();
        _glows.Clear();

        int gen = _generation;
        AddTimer(3.0f, () =>
        {
            if (gen != _generation || _roundInProgress) return;
            _roundInProgress = true;
            if (_enabled) ScheduleAllAlive();
        });
    }

    private void OnXrayCommand(CCSPlayerController? caller, CommandInfo command)
    {
        string arg = command.ArgCount >= 2 ? command.GetArg(1).Trim() : "";
        if (arg.Length == 0)
        {
            command.ReplyToCommand(_enabled ? "XRAY_ALL=1" : "XRAY_ALL=0");
            return;
        }

        bool? want = ParseToggle(arg);
        if (want == null)
        {
            command.ReplyToCommand("Usage: css_xray_all [1|0]");
            command.ReplyToCommand(_enabled ? "XRAY_ALL=1" : "XRAY_ALL=0");
            return;
        }

        if (want.Value) Enable();
        else Disable();

        command.ReplyToCommand(_enabled ? "XRAY_ALL=1" : "XRAY_ALL=0");
    }

    private static bool? ParseToggle(string arg)
    {
        if (arg == "1" || arg.Equals("on", StringComparison.OrdinalIgnoreCase) || arg.Equals("true", StringComparison.OrdinalIgnoreCase))
            return true;
        if (arg == "0" || arg.Equals("off", StringComparison.OrdinalIgnoreCase) || arg.Equals("false", StringComparison.OrdinalIgnoreCase))
            return false;
        return null;
    }

    private void Enable()
    {
        _enabled = true;
        if (_roundInProgress) ScheduleAllAlive();
    }

    private void Disable()
    {
        _enabled = false;
        _generation++;
        _pending.Clear();
        RemoveAllGlows();
    }

    private HookResult OnRoundEnd(EventRoundEnd @event, GameEventInfo info)
    {
        _roundInProgress = false;
        _generation++;
        _pending.Clear();
        RemoveAllGlows();
        return HookResult.Continue;
    }

    private HookResult OnRoundStart(EventRoundStart @event, GameEventInfo info)
    {
        _roundInProgress = true;
        if (!_enabled) return HookResult.Continue;

        int gen = _generation;
        AddTimer(0.5f, () =>
        {
            if (gen != _generation || !_roundInProgress || !_enabled) return;
            ScheduleAllAlive();
        });
        return HookResult.Continue;
    }

    private HookResult OnPlayerSpawn(EventPlayerSpawn @event, GameEventInfo info)
    {
        var player = @event.Userid;
        if (!_enabled || !_roundInProgress) return HookResult.Continue;
        if (!IsPlayerEntityValid(player)) return HookResult.Continue;
        ScheduleGlow(player);
        return HookResult.Continue;
    }

    private HookResult OnPlayerDeath(EventPlayerDeath @event, GameEventInfo info)
    {
        var player = @event.Userid;
        if (player == null) return HookResult.Continue;
        _pending.Remove(player.Slot);
        RemoveGlow(player.Slot);
        return HookResult.Continue;
    }

    private HookResult OnPlayerDisconnect(EventPlayerDisconnect @event, GameEventInfo info)
    {
        var player = @event.Userid;
        if (player == null) return HookResult.Continue;
        _pending.Remove(player.Slot);
        RemoveGlow(player.Slot);
        return HookResult.Continue;
    }

    private HookResult OnPlayerTeam(EventPlayerTeam @event, GameEventInfo info)
    {
        var player = @event.Userid;
        if (player == null) return HookResult.Continue;
        if (!_enabled || !_roundInProgress) return HookResult.Continue;
        if (!IsPlayerValid(player) || !player.PawnIsAlive) return HookResult.Continue;
        if (player.Team != CsTeam.Terrorist && player.Team != CsTeam.CounterTerrorist)
        {
            RemoveGlow(player.Slot);
            return HookResult.Continue;
        }
        ScheduleGlow(player);
        return HookResult.Continue;
    }

    private void OnCheckTransmit(CCheckTransmitInfoList infoList)
    {
        foreach ((CCheckTransmitInfo info, CCSPlayerController? viewer) in infoList)
        {
            if (!IsPlayerEntityValid(viewer)) continue;

            foreach (var (slot, data) in _glows.ToList())
            {
                if (!data.GlowEnt.IsValid || !data.ModelRelay.IsValid)
                {
                    RemoveGlow(slot);
                    continue;
                }

                bool show = _enabled && viewer.Slot != slot;
                if (show)
                {
                    info.TransmitEntities.Add(data.ModelRelay);
                    info.TransmitEntities.Add(data.GlowEnt);
                }
                else
                {
                    info.TransmitEntities.Remove(data.ModelRelay);
                    info.TransmitEntities.Remove(data.GlowEnt);
                }
            }
        }
    }

    private void ScheduleAllAlive()
    {
        foreach (var player in Utilities.GetPlayers())
        {
            if (!IsPlayerValid(player) || !player.PawnIsAlive) continue;
            if (player.Team != CsTeam.Terrorist && player.Team != CsTeam.CounterTerrorist) continue;
            ScheduleGlow(player);
        }
    }

    private void ScheduleGlow(CCSPlayerController player)
    {
        int slot = player.Slot;
        _pending.Remove(slot);
        RemoveGlow(slot);
        _pending.Add(slot);
        int gen = _generation;

        AddTimer(0.5f, () =>
        {
            _pending.Remove(slot);
            if (gen != _generation || !_roundInProgress || !_enabled) return;
            if (!IsPlayerValid(player) || !player.PawnIsAlive) return;
            if (player.Team != CsTeam.Terrorist && player.Team != CsTeam.CounterTerrorist) return;
            RemoveGlow(slot);
            CreateGlow(player);
        });
    }

    private void RemoveGlow(int slot)
    {
        if (!_glows.TryGetValue(slot, out var data)) return;
        try { if (data.GlowEnt.IsValid) data.GlowEnt.Remove(); } catch { }
        try { if (data.ModelRelay.IsValid) data.ModelRelay.Remove(); } catch { }
        _glows.Remove(slot);
    }

    private void RemoveAllGlows()
    {
        foreach (var slot in _glows.Keys.ToList())
            RemoveGlow(slot);
        _glows.Clear();
    }

    private void CreateGlow(CCSPlayerController player)
    {
        int slot = player.Slot;
        if (_glows.ContainsKey(slot)) return;

        var pawn = player.PlayerPawn?.Value;
        if (pawn == null || !pawn.IsValid || !player.PawnIsAlive) return;

        string? model = pawn.CBodyComponent?.SceneNode?.GetSkeletonInstance()?.ModelState?.ModelName;
        if (string.IsNullOrWhiteSpace(model) || !model.EndsWith(".vmdl", StringComparison.OrdinalIgnoreCase))
            return;

        var modelRelay = Utilities.CreateEntityByName<CDynamicProp>("prop_dynamic");
        if (modelRelay == null) return;

        var glowEntity = Utilities.CreateEntityByName<CDynamicProp>("prop_dynamic");
        if (glowEntity == null)
        {
            modelRelay.DispatchSpawn();
            modelRelay.Remove();
            return;
        }

        modelRelay.Spawnflags = 256;
        glowEntity.Spawnflags = 256;
        modelRelay.SetModel(model);
        glowEntity.SetModel(model);
        modelRelay.DispatchSpawn();
        glowEntity.DispatchSpawn();

        _glows[slot] = new GlowPair { GlowEnt = glowEntity, ModelRelay = modelRelay };

        Server.NextFrame(() =>
        {
            if (!_glows.ContainsKey(slot) || !modelRelay.IsValid || !glowEntity.IsValid || !_enabled)
            {
                RemoveGlow(slot);
                return;
            }

            if (!IsPlayerValid(player) || !player.PawnIsAlive)
            {
                RemoveGlow(slot);
                return;
            }

            var livePawn = player.PlayerPawn?.Value;
            if (livePawn == null || !livePawn.IsValid)
            {
                RemoveGlow(slot);
                return;
            }

            modelRelay.Render = Color.Transparent;
            modelRelay.RenderMode = RenderMode_t.kRenderNone;
            glowEntity.Render = Color.FromArgb(1, 0, 0, 0);

            bool isT = player.Team == CsTeam.Terrorist;
            glowEntity.Glow.GlowRange = 5000;
            glowEntity.Glow.GlowRangeMin = 0;
            glowEntity.Glow.GlowColorOverride = isT
                ? Color.FromArgb(255, 255, 100, 0)
                : Color.FromArgb(255, 0, 180, 255);
            glowEntity.Glow.GlowTeam = -1;
            glowEntity.Glow.GlowType = 3;
            glowEntity.Glow.Glowing = true;

            modelRelay.AcceptInput("FollowEntity", livePawn, modelRelay, "!activator");
            glowEntity.AcceptInput("FollowEntity", modelRelay, glowEntity, "!activator");
        });
    }

    private static bool IsPlayerEntityValid(CCSPlayerController? player) =>
        player != null && player.IsValid && !player.IsHLTV;

    private static bool IsPlayerValid(CCSPlayerController? player) =>
        IsPlayerEntityValid(player) &&
        player.PlayerPawn != null &&
        player.PlayerPawn.IsValid &&
        true;
}

