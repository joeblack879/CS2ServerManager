using System.Text.Json;
using CounterStrikeSharp.API;
using CounterStrikeSharp.API.Core;
using CounterStrikeSharp.API.Modules.Commands;
using CounterStrikeSharp.API.Modules.Utils;

namespace ChatSoundboard;

public class ChatSoundboardPlugin : BasePlugin
{
    public override string ModuleName => "ChatSoundboard";
    public override string ModuleVersion => "1.1.0";
    public override string ModuleAuthor => "CS2 LAN Server Manager Contributors";
    public override string ModuleDescription => "Chat commands that play the Quake/UT announcer sounds (and optional custom sounds) for everyone.";

    private const float CooldownSeconds = 5.0f;
    private DateTime _lastPlayUtc = DateTime.MinValue;

    // Chat trigger -> sound event name from Workshop pack 3461824328
    // (soundevents/soundevents_quakesounds.vsndevts). Event names are played with EmitSound.
    private static readonly (string Trigger, string Sound, string Label)[] Sounds =
    [
        ("assassin", "QuakeSoundsD.Assassin", "Assassin"),
        ("bullseye", "QuakeSoundsD.Bullseye", "Bullseye"),
        ("comboking", "QuakeSoundsD.Comboking", "Combo King"),
        ("combowhore", "QuakeSoundsD.Combowhore", "Combo Whore"),
        ("dominating", "QuakeSoundsD.Dominating", "Dominating"),
        ("doublekill", "QuakeSoundsD.Doublekill", "Double Kill"),
        ("eagleeye", "QuakeSoundsD.Eagleeye", "Eagle Eye"),
        ("excellent", "QuakeSoundsD.Excellent", "Excellent"),
        ("firstblood", "QuakeSoundsD.Firstblood", "First Blood"),
        ("flawless", "QuakeSoundsD.Flawless", "Flawless Victory"),
        ("godlike", "QuakeSoundsD.Godlike", "Godlike"),
        ("qhaha", "QuakeSoundsD.Haha", "Haha (Quake)"),
        ("hattrick", "QuakeSoundsD.Hattrick", "Hat Trick"),
        ("headhunter", "QuakeSoundsD.Headhunter", "Headhunter"),
        ("headshot", "QuakeSoundsD.Headshot", "Headshot"),
        ("holyshit", "QuakeSoundsD.Holyshit", "Holy Shit"),
        ("humiliating", "QuakeSoundsD.Humiliating", "Humiliating"),
        ("humiliation", "QuakeSoundsD.Humiliation", "Humiliation"),
        ("impressive", "QuakeSoundsD.Impressive", "Impressive"),
        ("killingmachine", "QuakeSoundsD.Killingmachine", "Killing Machine"),
        ("killingspree", "QuakeSoundsD.Killingspree", "Killing Spree"),
        ("ludicrouskill", "QuakeSoundsD.Ludicrouskill", "Ludicrous Kill"),
        ("maniac", "QuakeSoundsD.Maniac", "Maniac"),
        ("massacre", "QuakeSoundsD.Massacre", "Massacre"),
        ("megakill", "QuakeSoundsD.Megakill", "Mega Kill"),
        ("monsterkill", "QuakeSoundsD.Monsterkill", "Monster Kill"),
        ("multikill", "QuakeSoundsD.Multikill", "Multi Kill"),
        ("outstanding", "QuakeSoundsD.Outstanding", "Outstanding"),
        ("ownage", "QuakeSoundsD.Ownage", "Ownage"),
        ("pancake", "QuakeSoundsD.Pancake", "Pancake"),
        ("payback", "QuakeSoundsD.Payback", "Payback"),
        ("perfect", "QuakeSoundsD.Perfect", "Perfect"),
        ("play", "QuakeSoundsD.Play", "Play"),
        ("prepare", "QuakeSoundsD.Prepare", "Prepare"),
        ("rampage", "QuakeSoundsD.Rampage", "Rampage"),
        ("retribution", "QuakeSoundsD.Retribution", "Retribution"),
        ("teamkiller", "QuakeSoundsD.Teamkiller", "Team Killer"),
        ("triplekill", "QuakeSoundsD.Triplekill", "Triple Kill"),
        ("ultrakill", "QuakeSoundsD.Ultrakill", "Ultra Kill"),
        ("unstoppable", "QuakeSoundsD.Unstoppable", "Unstoppable"),
        ("vengeance", "QuakeSoundsD.Vengeance", "Vengeance"),
        ("wickedsick", "QuakeSoundsD.Wickedsick", "Wicked Sick"),

        ("fbottomfeeder", "QuakeSoundsF.Bottomfeeder", "Bottom Feeder (female)"),
        ("fdominating", "QuakeSoundsF.Dominating", "Dominating (female)"),
        ("ffirstblood", "QuakeSoundsF.Firstblood", "First Blood (female)"),
        ("fgodlike", "QuakeSoundsF.Godlike", "Godlike (female)"),
        ("fheadshot", "QuakeSoundsF.Headshot", "Headshot (female)"),
        ("hexakill", "QuakeSoundsF.Hexakill", "Hexa Kill (female)"),
        ("fholyshit", "QuakeSoundsF.Holyshit", "Holy Shit (female)"),
        ("fhumiliation", "QuakeSoundsF.Humiliation", "Humiliation (female)"),
        ("fkillingspree", "QuakeSoundsF.Killingspree", "Killing Spree (female)"),
        ("fmonsterkill", "QuakeSoundsF.Monsterkill", "Monster Kill (female)"),
        ("fmultikill", "QuakeSoundsF.Multikill", "Multi Kill (female)"),
        ("pentakill", "QuakeSoundsF.Pentakill", "Penta Kill (female)"),
        ("fprepare", "QuakeSoundsF.Prepare", "Prepare (female)"),
        ("quadrakill", "QuakeSoundsF.Quadrakill", "Quadra Kill (female)"),
        ("frampage", "QuakeSoundsF.Rampage", "Rampage (female)"),
        ("shutdown", "QuakeSoundsF.Shutdown", "Shutdown (female)"),
        ("fultrakill", "QuakeSoundsF.Ultrakill", "Ultra Kill (female)"),
        ("funstoppable", "QuakeSoundsF.Unstoppable", "Unstoppable (female)"),
        ("fwickedsick", "QuakeSoundsF.Wickedsick", "Wicked Sick (female)"),
        ("lastmanstanding", "QuakeSoundsF.Lastmanstanding", "Last Man Standing (female)"),

        ("forcewithyoualways", "QuakeSoundsE.Forcewithyoualways", "Force With You Always"),
        ("oneandonly", "QuakeSoundsE.Oneandonly", "One And Only"),

        ("bomb1", "BombSounds.Sec1", "Bomb 1 sec"),
        ("bomb2", "BombSounds.Sec2", "Bomb 2 sec"),
        ("bomb3", "BombSounds.Sec3", "Bomb 3 sec"),
        ("bomb4", "BombSounds.Sec4", "Bomb 4 sec"),
        ("bomb5", "BombSounds.Sec5", "Bomb 5 sec"),
        ("bomb6", "BombSounds.Sec6", "Bomb 6 sec"),
        ("bomb7", "BombSounds.Sec7", "Bomb 7 sec"),
        ("bomb8", "BombSounds.Sec8", "Bomb 8 sec"),
        ("bomb9", "BombSounds.Sec9", "Bomb 9 sec"),
        ("bomb10", "BombSounds.Sec10", "Bomb 10 sec"),
        ("bomb20", "BombSounds.Sec20", "Bomb 20 sec"),
        ("bomb30", "BombSounds.Sec30", "Bomb 30 sec"),
    ];

    // ---------------------------------------------------------------------------
    // OPTIONAL custom sound pack.
    //
    // Besides the Quake/UT announcer above, you can add your own chat sounds from any
    // Workshop sound addon that ships a soundevents file. They are read from:
    //   game/csgo/addons/counterstrikesharp/configs/plugins/ChatSoundboard/ChatSoundboard.json
    //
    // Example ChatSoundboard.json (leave "customSounds" empty to use only the Quake/UT sounds):
    // {
    //   "customSoundEventsFile": "soundevents/soundevents_custom_sounds.vsndevts",
    //   "customSounds": [
    //     { "trigger": "airhorn", "sound": "custom_sounds.airhorn", "label": "Airhorn" },
    //     { "trigger": "crickets", "sound": "custom_sounds.crickets", "label": "Crickets" }
    //   ]
    // }
    //
    // "trigger" is what players type in chat (!airhorn or /airhorn), "sound" is the sound
    // event name inside your addon, and "label" is only used in the command description.
    // The addon must be mounted on the server (for example with MultiAddonManager) and
    // clients must have it downloaded, otherwise the command plays nothing.
    // ---------------------------------------------------------------------------
    private readonly List<(string Trigger, string Sound, string Label)> _customSounds = new();
    private string _customSoundEventsFile = "";

    private string CustomConfigPath => Path.Combine(Server.GameDirectory, "csgo", "addons", "counterstrikesharp", "configs", "plugins", "ChatSoundboard", "ChatSoundboard.json");

    private sealed class CustomSoundEntry
    {
        public string Trigger { get; set; } = "";
        public string Sound { get; set; } = "";
        public string Label { get; set; } = "";
    }

    private sealed class SoundboardConfig
    {
        public string CustomSoundEventsFile { get; set; } = "";
        public List<CustomSoundEntry> CustomSounds { get; set; } = new();
    }

    private void LoadCustomSounds()
    {
        _customSounds.Clear();
        _customSoundEventsFile = "";
        try
        {
            string path = CustomConfigPath;
            if (!File.Exists(path)) return;
            var cfg = JsonSerializer.Deserialize<SoundboardConfig>(File.ReadAllText(path),
                new JsonSerializerOptions { PropertyNameCaseInsensitive = true, ReadCommentHandling = JsonCommentHandling.Skip, AllowTrailingCommas = true });
            if (cfg == null) return;
            _customSoundEventsFile = (cfg.CustomSoundEventsFile ?? "").Trim();
            foreach (var e in cfg.CustomSounds ?? new List<CustomSoundEntry>())
            {
                string trigger = (e.Trigger ?? "").Trim().TrimStart('!', '/').ToLowerInvariant();
                string sound = (e.Sound ?? "").Trim();
                if (trigger.Length == 0 || sound.Length == 0) continue;
                if (Sounds.Any(s => s.Trigger == trigger)) continue; // never override a built-in Quake/UT trigger
                string label = string.IsNullOrWhiteSpace(e.Label) ? trigger : e.Label.Trim();
                _customSounds.Add((trigger, sound, label));
            }
        }
        catch (Exception ex)
        {
            Console.WriteLine($"[ChatSoundboard] Could not read custom sound config: {ex.Message}");
        }
    }

    public override void Load(bool hotReload)
    {
        LoadCustomSounds();

        // Precache the optional custom soundevent file on map load. The QuakeSounds plugin
        // precaches soundevents/soundevents_quakesounds.vsndevts separately.
        RegisterListener<Listeners.OnServerPrecacheResources>(manifest =>
        {
            if (_customSoundEventsFile.Length > 0)
            {
                manifest.AddResource(_customSoundEventsFile);
            }
        });

        foreach (var entry in Sounds)
        {
            string trigger = entry.Trigger;
            string sound = entry.Sound;
            AddCommand("css_" + trigger, "Play " + entry.Label + " for everyone", (caller, command) =>
            {
                OnSoundCommand(caller, command, trigger, sound);
            });
        }

        foreach (var entry in _customSounds)
        {
            string trigger = entry.Trigger;
            string sound = entry.Sound;
            string shown = trigger.Replace("'", "");
            AddCommand("css_" + trigger, "Play " + entry.Label + " for everyone", (caller, command) =>
            {
                OnSoundCommand(caller, command, shown, sound);
            });
        }

        // Chat alias for custom triggers that contain characters command parsing may drop
        // (for example an apostrophe). Built-in triggers are handled by the commands above.
        RegisterListener<Listeners.OnPlayerChat>((player, message, teamOnly) =>
        {
            if (player is not { IsValid: true } || _customSounds.Count == 0) return;
            string text = message.Trim().ToLowerInvariant().Replace('\u2019', '\'');
            if (text.Length < 2 || (text[0] != '!' && text[0] != '/')) return;
            string typed = text.Substring(1);
            foreach (var entry in _customSounds)
            {
                if (entry.Trigger == typed && typed.Contains('\''))
                {
                    OnSoundCommand(player, null!, typed, entry.Sound);
                    return;
                }
            }
        });

        AddCommand("css_sounds", "List chat soundboard commands", OnSoundsCommand);
        AddCommand("css_soundlist", "List chat soundboard commands", OnSoundsCommand);
    }

    private void OnSoundCommand(CCSPlayerController? caller, CommandInfo? command, string trigger, string sound)
    {
        DateTime now = DateTime.UtcNow;
        double elapsed = (now - _lastPlayUtc).TotalSeconds;
        if (elapsed < CooldownSeconds)
        {
            int wait = (int)Math.Ceiling(CooldownSeconds - elapsed);
            if (wait < 1) wait = 1;
            Reply(caller, command, $" {ChatColors.Orange}[Sound]{ChatColors.Default} Wait {wait}s before playing another sound.");
            return;
        }

        var listeners = Utilities.GetPlayers()
            .Where(p => p is { IsValid: true, IsBot: false, IsHLTV: false })
            .ToList();

        if (listeners.Count == 0)
        {
            Reply(caller, command, $" {ChatColors.Orange}[Sound]{ChatColors.Default} No players to hear the sound.");
            return;
        }

        _lastPlayUtc = now;

        // Same playback path QuakeSounds uses for this pack's sound events:
        // emit once on each listener so everyone hears it at full volume.
        foreach (var listener in listeners)
        {
            RecipientFilter single = [listener];
            listener.EmitSound(sound, single);
        }

        string name = caller is { IsValid: true } ? caller.PlayerName : "Console";
        string line = $" {ChatColors.Green}[Sound]{ChatColors.Default} {name} played !{trigger}";
        foreach (var listener in listeners)
        {
            listener.PrintToChat(line);
        }

        if (caller == null && command != null)
        {
            command.ReplyToCommand(line);
        }
    }

    private void OnSoundsCommand(CCSPlayerController? caller, CommandInfo command)
    {
        Reply(caller, command, $" {ChatColors.Green}[Sound]{ChatColors.Default} Type one of these in chat (! or /). 5 second cooldown between sounds.");

        const int perLine = 8;
        if (_customSounds.Count > 0)
        {
            Reply(caller, command, $" {ChatColors.Gold}Custom soundboard:");
            PrintTriggerLines(caller, command, _customSounds.Select(s => "!" + s.Trigger).ToList(), perLine);
        }
        Reply(caller, command, $" {ChatColors.Gold}Quake/UT announcer:");
        PrintTriggerLines(caller, command, Sounds.Select(s => "!" + s.Trigger).ToList(), perLine);
    }

    private static void PrintTriggerLines(CCSPlayerController? caller, CommandInfo command, List<string> triggers, int perLine)
    {
        for (int i = 0; i < triggers.Count; i += perLine)
        {
            string chunk = string.Join(" ", triggers.Skip(i).Take(perLine));
            Reply(caller, command, $" {ChatColors.Lime}{chunk}");
        }
    }

    private static void Reply(CCSPlayerController? caller, CommandInfo command, string message)
    {
        if (caller is { IsValid: true })
        {
            caller.PrintToChat(message);
        }
        else
        {
            command.ReplyToCommand(message);
        }
    }
}
