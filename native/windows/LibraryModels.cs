using System.Globalization;
using System.Text.Json;
using System.Text.Json.Serialization;

namespace Zvukopis;

internal readonly record struct LibraryDestination(string Kind, Guid? ProjectId)
{
    internal IEnumerable<Recording> Filter(LibraryDocument document, string query, string order, AssistantJobs? jobs = null)
    {
        var text = query.Trim();
        var selectedProject = ProjectId;
        var scope = Kind switch
        {
            "favorites" => document.Recordings.Where(r => r.Favorite == true),
            "queue" => document.Recordings.Where(r => r.Status != "Готово" || jobs?.InQueue(r.Id) == true),
            "unassigned" => document.Recordings.Where(r => r.ProjectId == null),
            "project" => document.Recordings.Where(r => r.ProjectId == selectedProject),
            _ => document.Recordings.AsEnumerable(),
        };
        var records = text.Length == 0 ? scope : scope.Where(r => r.Matches(text));
        return order switch
        {
            "name" => records.OrderBy(r => r.Title, StringComparer.CurrentCultureIgnoreCase),
            "duration" => records.OrderByDescending(r => r.Media?.Duration ?? 0),
            _ => records.OrderByDescending(r => r.FileCreated ?? r.Created),
        };
    }
}

internal sealed class ModelInfo
{
    [JsonPropertyName("model")] public string Id { get; set; } = "";
    [JsonPropertyName("title")] public string Title { get; set; } = "";
    [JsonPropertyName("detail")] public string Detail { get; set; } = "";
    [JsonPropertyName("size")] public string Size { get; set; } = "";
    [JsonPropertyName("bytes")] public ulong Bytes { get; set; }
    [JsonPropertyName("installed")] public bool Installed { get; set; }
    [JsonPropertyName("speech")] public bool Speech { get; set; }
    [JsonPropertyName("downloadable")] public bool Downloadable { get; set; }
}

internal sealed class SpeakerPlan
{
    [JsonPropertyName("names")] public List<string> Names { get; set; } = new();
    [JsonPropertyName("speakers")] public List<int> Speakers { get; set; } = new();
}

internal sealed record VoiceMatch(string name, double similarity);
internal sealed record VoiceSuggestion(int Track, VoiceMatch Match)
{
    internal static VoiceSuggestion? Best(int track, VoiceMatch[] scores)
    {
        if (scores.Length == 0 || scores[0].similarity < .65 ||
            (scores.Length > 1 && scores[0].similarity - scores[1].similarity < .1)) return null;
        return new(track, scores[0]);
    }
    internal static VoiceSuggestion[] Unique(IEnumerable<VoiceSuggestion> matches, List<string> existing) =>
        matches.GroupBy(m => m.Match.name).Where(g => g.Count() == 1 && !existing.Contains(g.Key))
            .Select(g => g.Single()).OrderBy(m => m.Track).ToArray();
}

public sealed class LibraryDocument
{
    // Each writer replaces the changed record before touching it. The old
    // document remains readable until Rust commits the candidate.
    internal LibraryDocument Candidate()
    {
        var next = (LibraryDocument)MemberwiseClone();
        next.Projects = new List<Project>(Projects);
        next.Recordings = new List<Recording>(Recordings);
        return next;
    }

    internal Recording Edit(Guid id)
    {
        var index = Recordings.FindIndex(item => item.Id == id);
        if (index < 0) throw new InvalidOperationException("Запись больше недоступна.");
        return Recordings[index] = Recordings[index].Copy();
    }
    [JsonPropertyName("projects")] public List<Project> Projects { get; set; } = new();
    [JsonPropertyName("recordings")] public List<Recording> Recordings { get; set; } = new();
    [JsonPropertyName("selectedModel")] public string? SelectedModel { get; set; }
    [JsonPropertyName("hasSeenGigaAM4")] public bool? HasSeenGigaAM4 { get; set; }
    [JsonPropertyName("provider")] public string Provider { get; set; } = "Codex CLI";
    [JsonPropertyName("assistantSettings")] public JsonElement? AssistantSettings { get; set; }
    [JsonPropertyName("initialized")] public bool Initialized { get; set; }
    [JsonExtensionData] public Dictionary<string, JsonElement>? Extra { get; set; }
}

public sealed class Project
{
    [JsonPropertyName("id")] public Guid Id { get; set; }
    [JsonPropertyName("name")] public string Name { get; set; } = "";
    [JsonPropertyName("color")] public int Color { get; set; }
    [JsonExtensionData] public Dictionary<string, JsonElement>? Extra { get; set; }
}

public sealed class Recording
{
    internal bool CanRemove => Status is "Готово" or "Черновик" or "Ошибка" or "Отменено";
    internal static bool English { get; set; }
    internal Recording Copy() => (Recording)MemberwiseClone();
    [JsonPropertyName("id")] public Guid Id { get; set; }
    [JsonPropertyName("title")] public string Title { get; set; } = "";
    [JsonPropertyName("created")] public double Created { get; set; }
    [JsonPropertyName("fileCreated")] public double? FileCreated { get; set; }
    [JsonPropertyName("favorite")] public bool? Favorite { get; set; }
    [JsonPropertyName("source")] public string Source { get; set; } = "";
    [JsonPropertyName("projectID")] public Guid? ProjectId { get; set; }
    [JsonPropertyName("model")] public string Model { get; set; } = "gigaam-v4-e2e-rnnt";
    [JsonPropertyName("language")] public string Language { get; set; } = "ru";
    [JsonPropertyName("diarize")] public bool Diarize { get; set; }
    [JsonPropertyName("wantsMinutes")] public bool WantsMinutes { get; set; }
    [JsonPropertyName("speakerCount")] public int? SpeakerCount { get; set; }
    [JsonPropertyName("status")] public string Status { get; set; } = "Черновик";
    [JsonPropertyName("failure")] public string? Failure { get; set; }
    [JsonPropertyName("media")] public MediaInfo? Media { get; set; }
    [JsonPropertyName("capture")] public string? Capture { get; set; }
    [JsonPropertyName("transcript")] public Transcript Transcript { get; set; } = new();
    [JsonPropertyName("minutes")] public JsonElement? Minutes { get; set; }
    [JsonPropertyName("chat")] public JsonElement? Chat { get; set; }
    [JsonPropertyName("minutesStale")] public bool MinutesStale { get; set; }
    [JsonPropertyName("originalMoved")] public bool OriginalMoved { get; set; }
    [JsonExtensionData] public Dictionary<string, JsonElement>? Extra { get; set; }

    public bool Matches(string query)
    {
        if (string.IsNullOrWhiteSpace(query)) return true;
        var comparison = StringComparison.CurrentCultureIgnoreCase;
        return Title.Contains(query, comparison)
            || Transcript.Phrases.Any(phrase => phrase.Text.Contains(query, comparison));
    }

    internal Phrase? SearchHit(string query)
    {
        var text = query.Trim();
        return text.Length == 0 ? null : Transcript.Phrases.FirstOrDefault(phrase =>
            phrase.Text.Contains(text, StringComparison.CurrentCultureIgnoreCase));
    }

    public string DateLabel()
    {
        var date = DateTimeOffset.FromUnixTimeMilliseconds((long)(((FileCreated ?? Created) + 978_307_200.0) * 1000)).LocalDateTime;
        var today = DateTime.Today;
        var day = date.Date == today ? (English ? "today" : "сегодня") :
            date.Date == today.AddDays(-1) ? (English ? "yesterday" : "вчера") :
            date.ToString(date.Year == today.Year ? "d MMMM" : "d MMMM yyyy", CultureInfo.GetCultureInfo(English ? "en-GB" : "ru-RU"));
        return $"{day}, {date:HH:mm}";
    }
}

public sealed class ProcessedFile
{
    [JsonIgnore] public string? SpeakerError { get; set; }
    [JsonPropertyName("media")] public MediaInfo Media { get; set; } = new();
    [JsonPropertyName("transcript")] public Transcript Transcript { get; set; } = new();
    [JsonPropertyName("fileCreated")] public double? FileCreated { get; set; }
    [JsonPropertyName("peaks")] public List<byte> Peaks { get; set; } = new();
}

public sealed class MediaInfo
{
    [JsonPropertyName("filename")] public string Filename { get; set; } = "";
    [JsonPropertyName("video")] public bool Video { get; set; }
    [JsonPropertyName("duration")] public double Duration { get; set; }
    [JsonPropertyName("compressed")] public bool Compressed { get; set; }
    [JsonPropertyName("extraTracks")] public bool ExtraTracks { get; set; }
    [JsonPropertyName("original")] public FileIdentity? Original { get; set; }
    [JsonPropertyName("copy")] public FileIdentity? Copy { get; set; }
    [JsonPropertyName("originalDigest")] public string OriginalDigest { get; set; } = "";
    [JsonPropertyName("copyDigest")] public string CopyDigest { get; set; } = "";
    [JsonPropertyName("standardMP4")] public bool? StandardMp4 { get; set; }
    [JsonExtensionData] public Dictionary<string, JsonElement>? Extra { get; set; }
}

public sealed class FileIdentity
{
    [JsonPropertyName("volume")] public ulong Volume { get; set; }
    [JsonPropertyName("inode")] public ulong Inode { get; set; }
    [JsonPropertyName("size")] public long Size { get; set; }
    [JsonPropertyName("modified")] public double Modified { get; set; }
    [JsonExtensionData] public Dictionary<string, JsonElement>? Extra { get; set; }
}

public sealed class Transcript
{
    // MaxLength in a TextBox counts UTF-16 code units and can split a grapheme.
    internal static bool ValidSpeakerName(string name)
    {
        name = name.Trim();
        return name.Length > 0 && new StringInfo(name).LengthInTextElements <= 100 &&
            !name.EnumerateRunes().Any(r => System.Text.Rune.GetUnicodeCategory(r) is
                UnicodeCategory.Control or UnicodeCategory.Format or UnicodeCategory.LineSeparator or UnicodeCategory.ParagraphSeparator) &&
            !name.Equals("Без подписи", StringComparison.OrdinalIgnoreCase) &&
            !name.Equals("Unassigned", StringComparison.OrdinalIgnoreCase);
    }

    internal void Assign(int index, int selected, string name)
    {
        var phrase = Phrases[index];
        var count = Math.Max(1, Names.Count);
        if (selected == phrase.Speaker && name == Label(selected)) return;
        if (selected < 0 || selected > count || name.Length > 0 && !ValidSpeakerName(name))
            throw new InvalidDataException("Проверьте имя и номер спикера.");
        if (Names.Count == 0) Names.Add("");
        if (selected == count) Names.Add("");
        if (name != Label(selected)) Names[selected] = name;
        phrase.Speaker = selected;
        phrase.ManualSpeaker = true;
    }

    internal Transcript EditPhrase(int index)
    {
        var copy = (Transcript)MemberwiseClone();
        copy.Phrases = new List<Phrase>(Phrases);
        copy.Phrases[index] = Phrases[index].Copy();
        return copy;
    }

    internal string Label(int speaker)
    {
        if (speaker < 0 || Names.Count == 0) return "";
        if (speaker < Names.Count && Names[speaker].Length > 0 && Names[speaker] != $"Спикер {speaker + 1}")
            return Recording.English && Names[speaker] == "Без подписи" ? "Unassigned" : Names[speaker];
        return Recording.English ? $"Speaker {speaker+1}" : $"Спикер {speaker + 1}";
    }
    [JsonPropertyName("phrases")] public List<Phrase> Phrases { get; set; } = new();
    [JsonPropertyName("names")] public List<string> Names { get; set; } = new();
    [JsonExtensionData] public Dictionary<string, JsonElement>? Extra { get; set; }
}

public sealed class Phrase
{
    internal string Excerpt(string query)
    {
        var at = Text.IndexOf(query.Trim(), StringComparison.CurrentCultureIgnoreCase);
        var start = Math.Max(0, at - 12);
        if (start > 0 && char.IsLowSurrogate(Text[start])) start--;
        return (start == 0 ? "" : "…") + Text[start..].ReplaceLineEndings(" ");
    }
    internal Phrase Copy() => (Phrase)MemberwiseClone();
    [JsonPropertyName("id")] public Guid Id { get; set; }
    [JsonPropertyName("start")] public double Start { get; set; }
    [JsonPropertyName("end")] public double End { get; set; }
    [JsonPropertyName("speaker")] public int Speaker { get; set; }
    [JsonPropertyName("manualSpeaker")] public bool? ManualSpeaker { get; set; }
    [JsonPropertyName("text")] public string Text { get; set; } = "";
    [JsonPropertyName("wordStarts")] public List<double>? WordStarts { get; set; }
    [JsonExtensionData] public Dictionary<string, JsonElement>? Extra { get; set; }
}
