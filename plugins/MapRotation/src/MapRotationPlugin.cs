using System.Text;
using System.Text.Json;
using CounterStrikeSharp.API;
using CounterStrikeSharp.API.Core;
using CounterStrikeSharp.API.Modules.Commands;
using CounterStrikeSharp.API.Modules.Cvars;
using CounterStrikeSharp.API.Modules.Timers;
using CounterStrikeSharp.API.Modules.Utils;

namespace MapRotation;

public sealed class MapEntry
{
    public string Id { get; set; } = "";      // workshop id, empty for stock maps
    public string Label { get; set; } = "";
    public string StockMap { get; set; } = ""; // stock map name when Id is empty
    public List<string> InternalMaps { get; set; } = new();

    public string Key => Id.Length > 0 ? "ws:" + Id : "stock:" + StockMap;
    public bool IsWorkshop => Id.Length > 0;
}

public sealed class HistoryEntry
{
    public string Key { get; set; } = "";
    public string Map { get; set; } = "";
    public string Label { get; set; } = "";
}

public class MapRotationPlugin : BasePlugin
{
    public override string ModuleName => "MapRotation";
    public override string ModuleVersion => "1.0.0";
    public override string ModuleAuthor => "CS2 LAN Server Manager Contributors";
    public override string ModuleDescription => "Switches to a different map from the Workshop map list when a match ends.";

    private static readonly string[] StockFallback =
    {
        "de_dust2", "de_mirage", "de_inferno", "de_nuke", "de_anubis", "de_ancient", "de_vertigo"
    };

    private const int HistoryLimit = 10;
    private const float MatchEndDelay = 6.0f;
    private const float SkipDelay = 2.0f;

    private readonly Random _rng = new();
    private bool _enabled = true;
    private bool _switching;
    private int _switchGeneration;
    private CounterStrikeSharp.API.Modules.Timers.Timer? _pendingTimer;
    private MapEntry? _prepick;
    private string _lastLaunchedWorkshopId = "";
    private string _currentWorkshopId = "";
    private readonly List<HistoryEntry> _history = new();
    private readonly Dictionary<string, List<string>> _internalCache = new(StringComparer.OrdinalIgnoreCase);

    private string ConfigDir => Path.Combine(Server.GameDirectory, "csgo", "addons", "counterstrikesharp", "configs", "plugins", "MapRotation");
    private string ConfigPath => Path.Combine(ConfigDir, "MapRotation.json");
    private string HistoryPath => Path.Combine(ConfigDir, "history.json");

    private IEnumerable<string> SettingsCandidates()
    {
        // Server.GameDirectory is .../game/csgo, so the server root is two levels up.
        yield return Path.GetFullPath(Path.Combine(Server.GameDirectory, "..", "..", "manager-settings.json"));
        yield return Path.GetFullPath(Path.Combine(Server.GameDirectory, "..", "manager-settings.json"));
    }

    private IEnumerable<string> WorkshopRoots()
    {
        yield return Path.Combine(Server.GameDirectory, "bin", "win64", "steamapps", "workshop", "content", "730");
        yield return Path.GetFullPath(Path.Combine(Server.GameDirectory, "..", "steamapps", "workshop", "content", "730"));
    }

    public override void Load(bool hotReload)
    {
        _enabled = ReadConfig();
        ReadHistory();

        AddCommand("css_nextmap", "Show (and pre-pick) the next map", OnNextMapCommand);
        AddCommand("css_skipmap", "Switch to a different map now", OnSkipMapCommand);
        AddCommand("css_maprotation", "Enable/disable automatic map rotation: css_maprotation [1|0]", OnToggleCommand);

        RegisterEventHandler<EventCsWinPanelMatch>(OnMatchEnd);
        RegisterListener<Listeners.OnMapStart>(OnMapStart);

        Server.NextFrame(() =>
        {
            NoteCurrentMap();
            var pool = LoadPool(out var source);
            Console.WriteLine($"[MapRotation] Loaded. Enabled={_enabled}. Current map '{Server.MapName}' (workshop {(_currentWorkshopId.Length > 0 ? _currentWorkshopId : "none")}). Pool {pool.Count} from {source}. mp_match_restart_delay={ReadRestartDelay():0.#}");
        });
    }

    public override void Unload(bool hotReload)
    {
        CancelPending();
    }

    private void OnMapStart(string mapName)
    {
        CancelPending();
        _switching = false;
        _prepick = null;
        Server.NextFrame(NoteCurrentMap);
    }

    // ---------- match end ----------

    private HookResult OnMatchEnd(EventCsWinPanelMatch @event, GameEventInfo info)
    {
        if (!_enabled) return HookResult.Continue;
        if (_switching) return HookResult.Continue;

        var next = ResolveNext();
        if (next == null)
        {
            Server.PrintToChatAll($" {ChatColors.Green}[MapRotation]{ChatColors.Default} No different map available to switch to.");
            return HookResult.Continue;
        }

        _switching = true;
        float delay = MatchEndDelay;
        float restart = ReadRestartDelay();
        if (restart > 0 && restart <= delay + 1.0f)
            delay = Math.Max(1.0f, restart - 2.0f);

        Server.PrintToChatAll($" {ChatColors.Green}[MapRotation]{ChatColors.Default} Next map: {ChatColors.Lime}{next.Label}{ChatColors.Default} — switching in {delay:0} seconds...");
        Console.WriteLine($"[MapRotation] Match ended on '{Server.MapName}'. Next: {next.Label} ({next.Key}) in {delay:0.#}s (mp_match_restart_delay={restart:0.#}).");
        ScheduleSwitch(next, delay);
        return HookResult.Continue;
    }

    private void ScheduleSwitch(MapEntry next, float delay)
    {
        CancelPending();
        int gen = ++_switchGeneration;
        _pendingTimer = AddTimer(delay, () =>
        {
            if (gen != _switchGeneration) return;
            _pendingTimer = null;
            Launch(next);
        }, TimerFlags.STOP_ON_MAPCHANGE);
    }

    private void CancelPending()
    {
        _switchGeneration++;
        try { _pendingTimer?.Kill(); } catch { }
        _pendingTimer = null;
    }

    private void Launch(MapEntry next)
    {
        try
        {
            RecordHistory(next.Key, next.IsWorkshop ? "" : next.StockMap, next.Label);
            if (next.IsWorkshop)
            {
                _lastLaunchedWorkshopId = next.Id;
                WriteHistory();
                Console.WriteLine($"[MapRotation] Switching to workshop map {next.Id} ({next.Label}).");
                Server.ExecuteCommand($"host_workshop_map {next.Id}");
            }
            else
            {
                _lastLaunchedWorkshopId = "";
                WriteHistory();
                Console.WriteLine($"[MapRotation] Switching to stock map {next.StockMap}.");
                Server.ExecuteCommand($"changelevel {next.StockMap}");
            }
        }
        catch (Exception ex)
        {
            Console.WriteLine("[MapRotation] Switch failed: " + ex.Message);
            _switching = false;
        }
    }

    // ---------- commands ----------

    private void OnNextMapCommand(CCSPlayerController? caller, CommandInfo info)
    {
        var pool = LoadPool(out var source);
        var next = ResolveNext(pool);
        string current = Server.MapName;
        string curId = _currentWorkshopId.Length > 0 ? $" (workshop {_currentWorkshopId})" : "";
        string msg = next == null
            ? $"[MapRotation] Pool: {pool.Count} maps from {source}. Current map: {current}{curId}. No different map available."
            : $"[MapRotation] Pool: {pool.Count} maps from {source}. Current map: {current}{curId}. Next map: {next.Label}{(next.IsWorkshop ? $" (workshop {next.Id})" : "")}. Rotation {(_enabled ? "ON" : "OFF")}.";
        info.ReplyToCommand(msg);
        if (caller != null && caller.IsValid)
            caller.PrintToChat($" {ChatColors.Green}[MapRotation]{ChatColors.Default} Next map: {ChatColors.Lime}{(next?.Label ?? "none")}{ChatColors.Default}");
        Console.WriteLine(msg);
    }

    private void OnSkipMapCommand(CCSPlayerController? caller, CommandInfo info)
    {
        if (_switching)
        {
            info.ReplyToCommand("[MapRotation] A map switch is already pending.");
            return;
        }
        var next = ResolveNext();
        if (next == null)
        {
            info.ReplyToCommand("[MapRotation] No different map available to switch to.");
            return;
        }
        _switching = true;
        string who = caller != null && caller.IsValid ? caller.PlayerName : "console";
        Server.PrintToChatAll($" {ChatColors.Green}[MapRotation]{ChatColors.Default} {who} skipped the map. Next map: {ChatColors.Lime}{next.Label}{ChatColors.Default} — switching in {SkipDelay:0} seconds...");
        info.ReplyToCommand($"[MapRotation] Skipping to {next.Label} in {SkipDelay:0} seconds.");
        ScheduleSwitch(next, SkipDelay);
    }

    private void OnToggleCommand(CCSPlayerController? caller, CommandInfo info)
    {
        if (info.ArgCount < 2)
        {
            info.ReplyToCommand($"[MapRotation] Automatic map rotation is {(_enabled ? "ON" : "OFF")}. Usage: css_maprotation [1|0]");
            return;
        }
        var arg = info.GetArg(1).Trim().ToLowerInvariant();
        if (arg is "1" or "on" or "true") _enabled = true;
        else if (arg is "0" or "off" or "false") _enabled = false;
        else
        {
            info.ReplyToCommand("[MapRotation] Usage: css_maprotation [1|0]");
            return;
        }
        WriteConfig();
        info.ReplyToCommand($"[MapRotation] Automatic map rotation is now {(_enabled ? "ON" : "OFF")}.");
    }

    // ---------- selection ----------

    private MapEntry? ResolveNext(List<MapEntry>? pool = null)
    {
        pool ??= LoadPool(out _);
        if (_prepick != null)
        {
            var still = pool.FirstOrDefault(p => p.Key == _prepick.Key);
            if (still != null && !IsCurrent(still))
            {
                _prepick = still;
                return still;
            }
            _prepick = null;
        }
        _prepick = PickNext(pool);
        return _prepick;
    }

    private MapEntry? PickNext(List<MapEntry> pool)
    {
        var notCurrent = pool.Where(p => !IsCurrent(p)).GroupBy(p => p.Key).Select(g => g.First()).ToList();
        if (notCurrent.Count == 0) return null;

        var recent = new HashSet<string>(_history.Select(h => h.Key), StringComparer.OrdinalIgnoreCase);
        // Also treat history map names as recent, so the same map under another workshop id counts as played.
        var recentMaps = new HashSet<string>(_history.Select(h => h.Map).Where(m => m.Length > 0), StringComparer.OrdinalIgnoreCase);

        var fresh = notCurrent.Where(p => !recent.Contains(p.Key) && !p.InternalMaps.Any(m => recentMaps.Contains(m)) && !(p.StockMap.Length > 0 && recentMaps.Contains(p.StockMap))).ToList();
        if (fresh.Count == 0)
        {
            // Shuffle bag exhausted: reset history but keep the current map excluded.
            Console.WriteLine("[MapRotation] All maps in the pool were played recently; resetting history.");
            var currentEntries = _history.Where(h => IsHistoryCurrent(h)).ToList();
            _history.Clear();
            _history.AddRange(currentEntries);
            WriteHistory();
            fresh = notCurrent;
        }
        return fresh[_rng.Next(fresh.Count)];
    }

    private bool IsHistoryCurrent(HistoryEntry h)
    {
        string map = Server.MapName ?? "";
        if (h.Map.Length > 0 && h.Map.Equals(map, StringComparison.OrdinalIgnoreCase)) return true;
        if (_currentWorkshopId.Length > 0 && h.Key == "ws:" + _currentWorkshopId) return true;
        return false;
    }

    private bool IsCurrent(MapEntry e)
    {
        string map = (Server.MapName ?? "").Trim();
        if (map.Length == 0) return false;

        if (!e.IsWorkshop)
            return e.StockMap.Equals(map, StringComparison.OrdinalIgnoreCase);

        if (_currentWorkshopId.Length > 0 && e.Id == _currentWorkshopId) return true;

        // Last workshop id launched by MapRotation, but only if it still corresponds to the current map
        // (or its contents are unknown because it has not been inspected).
        if (_lastLaunchedWorkshopId.Length > 0 && e.Id == _lastLaunchedWorkshopId)
        {
            if (e.InternalMaps.Count == 0 || e.InternalMaps.Any(m => m.Equals(map, StringComparison.OrdinalIgnoreCase)))
                return true;
        }

        if (e.InternalMaps.Any(m => m.Equals(map, StringComparison.OrdinalIgnoreCase))) return true;

        if (e.Label.Contains(map, StringComparison.OrdinalIgnoreCase)) return true;
        if (e.Label.Equals(map, StringComparison.OrdinalIgnoreCase)) return true;
        return false;
    }

    // ---------- pool ----------

    private List<MapEntry> LoadPool(out string source)
    {
        foreach (var path in SettingsCandidates().Distinct(StringComparer.OrdinalIgnoreCase))
        {
            try
            {
                if (!File.Exists(path)) continue;
                string text = File.ReadAllText(path).TrimStart('\uFEFF');
                using var doc = JsonDocument.Parse(text);
                if (!doc.RootElement.TryGetProperty("workshopMaps", out var arr) || arr.ValueKind != JsonValueKind.Array) continue;
                var list = new List<MapEntry>();
                foreach (var el in arr.EnumerateArray())
                {
                    string id = "";
                    string label = "";
                    if (el.ValueKind == JsonValueKind.Object)
                    {
                        if (el.TryGetProperty("id", out var idEl)) id = idEl.ValueKind == JsonValueKind.Number ? idEl.GetRawText() : (idEl.GetString() ?? "");
                        if (el.TryGetProperty("label", out var lbEl)) label = lbEl.GetString() ?? "";
                    }
                    else if (el.ValueKind == JsonValueKind.String || el.ValueKind == JsonValueKind.Number)
                    {
                        id = el.ValueKind == JsonValueKind.Number ? el.GetRawText() : (el.GetString() ?? "");
                    }
                    id = id.Trim();
                    if (id.Length == 0 || !id.All(char.IsDigit)) continue;
                    if (list.Any(x => x.Id == id)) continue;
                    var entry = new MapEntry { Id = id, Label = string.IsNullOrWhiteSpace(label) ? id : label.Trim() };
                    entry.InternalMaps = LookupInternalMaps(id);
                    list.Add(entry);
                }
                if (list.Count > 0)
                {
                    source = "manager-settings.json";
                    return list;
                }
            }
            catch (Exception ex)
            {
                Console.WriteLine($"[MapRotation] Could not read {path}: {ex.Message}");
            }
        }

        source = "stock fallback";
        return StockFallback.Select(m => new MapEntry { StockMap = m, Label = m }).ToList();
    }

    private List<string> LookupInternalMaps(string id)
    {
        string? dir = null;
        foreach (var root in WorkshopRoots())
        {
            var d = Path.Combine(root, id);
            if (Directory.Exists(d)) { dir = d; break; }
        }
        if (dir == null) return new List<string>();

        try
        {
            var files = Directory.GetFiles(dir, "*.vpk")
                .Where(f => f.EndsWith("_dir.vpk", StringComparison.OrdinalIgnoreCase) || !Path.GetFileNameWithoutExtension(f).Contains('_'))
                .ToList();
            string stamp = string.Join(";", files.Select(f => f + ":" + File.GetLastWriteTimeUtc(f).Ticks + ":" + new FileInfo(f).Length));
            if (_internalCache.TryGetValue(id + "|" + stamp, out var cached)) return cached;

            var names = new List<string>();
            foreach (var f in files)
            {
                foreach (var n in ReadVpkMapNames(f))
                    if (!names.Contains(n, StringComparer.OrdinalIgnoreCase)) names.Add(n);
            }
            _internalCache[id + "|" + stamp] = names;
            return names;
        }
        catch (Exception ex)
        {
            Console.WriteLine($"[MapRotation] Could not inspect workshop {id}: {ex.Message}");
            return new List<string>();
        }
    }

    private static List<string> ReadVpkMapNames(string path)
    {
        var result = new List<string>();
        using var fs = File.OpenRead(path);
        using var br = new BinaryReader(fs);
        if (fs.Length < 12) return result;
        uint sig = br.ReadUInt32();
        if (sig != 0x55aa1234) return result;
        uint ver = br.ReadUInt32();
        br.ReadUInt32(); // tree size
        fs.Position = ver == 2 ? 28 : 12;

        string ReadStr()
        {
            var bytes = new List<byte>();
            int b;
            while ((b = br.Read()) > 0) bytes.Add((byte)b);
            return Encoding.UTF8.GetString(bytes.ToArray());
        }

        while (true)
        {
            string ext = ReadStr();
            if (ext.Length == 0) break;
            while (true)
            {
                string p = ReadStr();
                if (p.Length == 0) break;
                while (true)
                {
                    string name = ReadStr();
                    if (name.Length == 0) break;
                    br.ReadUInt32(); // crc
                    ushort preload = br.ReadUInt16();
                    br.ReadUInt16(); // archive
                    br.ReadUInt32(); // offset
                    br.ReadUInt32(); // length
                    br.ReadUInt16(); // terminator
                    if (preload > 0) fs.Position += preload;
                    if (p.Equals("maps", StringComparison.OrdinalIgnoreCase) && (ext.Equals("vpk", StringComparison.OrdinalIgnoreCase) || ext.Equals("bsp", StringComparison.OrdinalIgnoreCase)))
                        result.Add(name);
                }
            }
        }
        return result;
    }

    // ---------- current map tracking ----------

    private void NoteCurrentMap()
    {
        try
        {
            var pool = LoadPool(out _);
            string map = Server.MapName ?? "";
            _currentWorkshopId = "";

            // Prefer the id MapRotation itself launched if it matches the loaded map.
            if (_lastLaunchedWorkshopId.Length > 0)
            {
                var launched = pool.FirstOrDefault(p => p.Id == _lastLaunchedWorkshopId);
                if (launched != null && (launched.InternalMaps.Any(m => m.Equals(map, StringComparison.OrdinalIgnoreCase)) || launched.Label.Contains(map, StringComparison.OrdinalIgnoreCase)))
                    _currentWorkshopId = launched.Id;
            }
            if (_currentWorkshopId.Length == 0)
            {
                var match = pool.FirstOrDefault(p => p.IsWorkshop && p.InternalMaps.Any(m => m.Equals(map, StringComparison.OrdinalIgnoreCase)));
                if (match == null)
                    match = pool.FirstOrDefault(p => p.IsWorkshop && p.Label.Contains(map, StringComparison.OrdinalIgnoreCase));
                if (match != null) _currentWorkshopId = match.Id;
            }

            string key = _currentWorkshopId.Length > 0 ? "ws:" + _currentWorkshopId : "map:" + map.ToLowerInvariant();
            var last = _history.LastOrDefault();
            if (last == null || !(last.Key == key || (last.Map.Length > 0 && last.Map.Equals(map, StringComparison.OrdinalIgnoreCase))))
            {
                _history.Add(new HistoryEntry { Key = key, Map = map, Label = pool.FirstOrDefault(p => p.Key == key)?.Label ?? map });
            }
            else if (last.Map.Length == 0)
            {
                last.Map = map;
            }
            while (_history.Count > HistoryLimit) _history.RemoveAt(0);
            WriteHistory();
        }
        catch (Exception ex)
        {
            Console.WriteLine("[MapRotation] NoteCurrentMap failed: " + ex.Message);
        }
    }

    private void RecordHistory(string key, string map, string label)
    {
        _history.RemoveAll(h => h.Key == key);
        _history.Add(new HistoryEntry { Key = key, Map = map, Label = label });
        while (_history.Count > HistoryLimit) _history.RemoveAt(0);
    }

    private static float ReadRestartDelay()
    {
        try
        {
            var cv = ConVar.Find("mp_match_restart_delay");
            if (cv == null) return 0;
            if (float.TryParse(cv.StringValue, System.Globalization.NumberStyles.Float, System.Globalization.CultureInfo.InvariantCulture, out var v)) return v;
        }
        catch { }
        return 0;
    }

    // ---------- persistence ----------

    private bool ReadConfig()
    {
        try
        {
            if (!File.Exists(ConfigPath))
            {
                _enabled = true;
                WriteConfig();
                return true;
            }
            using var doc = JsonDocument.Parse(File.ReadAllText(ConfigPath).TrimStart('\uFEFF'));
            if (doc.RootElement.TryGetProperty("enabled", out var el))
            {
                if (el.ValueKind == JsonValueKind.False) return false;
                if (el.ValueKind == JsonValueKind.True) return true;
                if (el.ValueKind == JsonValueKind.Number) return el.GetInt32() != 0;
            }
        }
        catch (Exception ex)
        {
            Console.WriteLine("[MapRotation] Could not read config: " + ex.Message);
        }
        return true;
    }

    private void WriteConfig()
    {
        try
        {
            Directory.CreateDirectory(ConfigDir);
            File.WriteAllText(ConfigPath, "{ \"enabled\": " + (_enabled ? "true" : "false") + " }\n");
        }
        catch (Exception ex)
        {
            Console.WriteLine("[MapRotation] Could not save config: " + ex.Message);
        }
    }

    private void ReadHistory()
    {
        try
        {
            if (!File.Exists(HistoryPath)) return;
            using var doc = JsonDocument.Parse(File.ReadAllText(HistoryPath).TrimStart('\uFEFF'));
            var root = doc.RootElement;
            if (root.TryGetProperty("lastWorkshopId", out var lw)) _lastLaunchedWorkshopId = lw.GetString() ?? "";
            if (root.TryGetProperty("played", out var arr) && arr.ValueKind == JsonValueKind.Array)
            {
                foreach (var el in arr.EnumerateArray())
                {
                    var h = new HistoryEntry();
                    if (el.TryGetProperty("key", out var k)) h.Key = k.GetString() ?? "";
                    if (el.TryGetProperty("map", out var m)) h.Map = m.GetString() ?? "";
                    if (el.TryGetProperty("label", out var l)) h.Label = l.GetString() ?? "";
                    if (h.Key.Length > 0) _history.Add(h);
                }
            }
            while (_history.Count > HistoryLimit) _history.RemoveAt(0);
        }
        catch (Exception ex)
        {
            Console.WriteLine("[MapRotation] Could not read history: " + ex.Message);
        }
    }

    private void WriteHistory()
    {
        try
        {
            Directory.CreateDirectory(ConfigDir);
            var sb = new StringBuilder();
            sb.Append("{ \"lastWorkshopId\": ").Append(JsonSerializer.Serialize(_lastLaunchedWorkshopId)).Append(", \"played\": [");
            for (int i = 0; i < _history.Count; i++)
            {
                if (i > 0) sb.Append(", ");
                var h = _history[i];
                sb.Append("{ \"key\": ").Append(JsonSerializer.Serialize(h.Key))
                  .Append(", \"map\": ").Append(JsonSerializer.Serialize(h.Map))
                  .Append(", \"label\": ").Append(JsonSerializer.Serialize(h.Label)).Append(" }");
            }
            sb.Append("] }\n");
            File.WriteAllText(HistoryPath, sb.ToString());
        }
        catch (Exception ex)
        {
            Console.WriteLine("[MapRotation] Could not save history: " + ex.Message);
        }
    }
}
