using System.Text.Json;

namespace Zvukopis;

// No user library, credentials, device access, real downloads or shell operations.
internal static class ScreenChecks
{
    private static void Check(bool condition, string detail)
    {
        if (!condition) throw new InvalidOperationException(detail);
    }

    internal static async Task Run(CoreLibrary library)
    {
        Check(Transcript.ValidSpeakerName(new string('Ж', 100)) &&
            Transcript.ValidSpeakerName(string.Concat(Enumerable.Repeat("🙂", 100))) &&
            Transcript.ValidSpeakerName(string.Concat(Enumerable.Repeat("е\u0301", 100))) &&
            Transcript.ValidSpeakerName(string.Concat(Enumerable.Repeat("и\u0306\u0301", 100))) &&
            Transcript.ValidSpeakerName(string.Concat(Enumerable.Repeat("👍🏿", 100))) &&
            !Transcript.ValidSpeakerName(string.Concat(Enumerable.Repeat("е\u0301", 101))) &&
            !Transcript.ValidSpeakerName(new string('Ж', 101)) &&
            !Transcript.ValidSpeakerName("А\tБ") && !Transcript.ValidSpeakerName("Без подписи"),
            "profile names and speaker labels use the same grapheme limit");
        var firstPlayer = new List<bool>();
        var secondPlayer = new List<bool>();
        using (var editor = PlaybackGuard.Subscribe(firstPlayer.Add))
        {
            PlaybackGuard.SetRecording(true);
            using (var preview = PlaybackGuard.Subscribe(secondPlayer.Add))
            {
                PlaybackGuard.SetRecording(true);
                Check(PlaybackGuard.Active && firstPlayer.SequenceEqual([true]) && secondPlayer.SequenceEqual([true]),
                    "existing and newly attached players blocked exactly once");
            }
            PlaybackGuard.SetRecording(false);
            Check(!PlaybackGuard.Active && firstPlayer.SequenceEqual([true, false]) && secondPlayer.SequenceEqual([true]),
                "closed preview unsubscribed");
            using var failure = PlaybackGuard.Subscribe(blocked => { if (blocked) throw new IOException(); });
            try { PlaybackGuard.SetRecording(true); throw new Exception("unblocked system capture"); }
            catch (AggregateException) { }
            finally { PlaybackGuard.SetRecording(false); }
        }
        Console.WriteLine("OK process-wide playback suppression, late players, release and failed capture guard");
        var record = new Recording
        {
            Id = Guid.NewGuid(), Title = "Аудио", SpeakerCount = 4,
            Transcript = new Transcript
            {
                Names = ["Анна", "Иван"],
                Phrases = Enumerable.Range(0, 10).Select(i => new Phrase
                {
                    Id = Guid.NewGuid(), Start = i * 4 + .25, End = i * 4 + 3, Speaker = i < 5 ? 0 : 1,
                    Text = i == 8 ? "Начало длинной реплики, искомое место." : "Текст",
                    ManualSpeaker = i is 4 or 9 ? true : null
                }).ToList()
            }
        };
        var lines = record.Transcript.Phrases;
        var hit = record.SearchHit(" ИСКОМОЕ ");
        Check(hit?.Start == 32.25 && hit.Excerpt("искомое").StartsWith('…') && hit.Excerpt("искомое").Contains("искомое"),
            "first search excerpt at real phrase time");
        var selection = new PhraseSelection();
        selection.Toggle(0); selection.Toggle(2);
        Check(selection.Count == 2 && !selection.Merge.HasValue, "sparse selection has no implicit merge");
        selection.Fill();
        Check(selection.Merge is { Start: 0, End: 3 }, "fill missing phrase");
        selection.Toggle(1);
        Check(!selection.Merge.HasValue, "remove middle phrase");
        var (start, end) = TimelineEdit.Nudge(lines, 1, true, false, 40);
        Check(start == 4.2 && end == 7, "left boundary moves 50ms");
        (start, end) = TimelineEdit.Nudge(lines, 1, false, true, 40);
        Check(start == 4.25 && end == 7.05, "right boundary moves 50ms");
        var planned = new SpeakerPlan { Names = ["X", "Y"], Speakers = [1, 1, 1, 0, 0, 0, 0, 0, 1, 1] };
        var protectedPlan = new SpeakerReview(record.Transcript, planned, keepManual: true);
        Check(protectedPlan.AllowsSelection && protectedPlan.Protected == 2 && protectedPlan.Changed.SequenceEqual([3, 8]),
            "reapply names at 60 percent support and protect manual assignments");
        var undo = protectedPlan.Accept([3], 2).Apply(record);
        Check(record.SpeakerCount == 2 && record.Transcript.Phrases[3].Speaker == 1 && record.Transcript.Phrases[8].Speaker == 1,
            "accept exactly one proposed change");
        var redo = undo.Apply(record);
        Check(record.SpeakerCount == 4 && record.Transcript.Phrases[3].Speaker == 0, "undo analysis and limit");
        redo.Apply(record).Apply(record);
        var unlocked = record.Transcript.EditPhrase(4);
        unlocked.Phrases[4].ManualSpeaker = null;
        var restore = EditChange.Line.From(unlocked, 4, false).Apply(record);
        Check(record.Transcript.Phrases[4].ManualSpeaker == null && record.Transcript.Phrases[9].ManualSpeaker == true,
            "allow reanalysis for one phrase only");
        restore.Apply(record);
        var replace = new SpeakerReview(record.Transcript, planned, keepManual: false);
        replace.Accept([4], 0).Apply(record);
        Check(record.SpeakerCount == null && record.Transcript.Phrases[4] is { ManualSpeaker: null, Speaker: 1 } &&
            record.Transcript.Phrases[9].ManualSpeaker == true, "manual reset only on accepted changes");
        var single = new SpeakerReview(record.Transcript, new SpeakerPlan { Names = ["A"],
            Speakers = Enumerable.Repeat(0, lines.Count).ToList() }, keepManual: false);
        Check(!single.AllowsSelection && single.Proposal.Names.Count == 1, "different track roster requires full acceptance");
        var a = VoiceSuggestion.Best(0, [new("Алина", .91), new("Борис", .70)])!;
        var b = VoiceSuggestion.Best(1, [new("Борис", .81)])!;
        Check(VoiceSuggestion.Best(0, [new("A", .64)]) == null &&
            VoiceSuggestion.Best(0, [new("A", .8), new("B", .73)]) == null &&
            VoiceSuggestion.Unique([a, b], []).Length == 2 &&
            VoiceSuggestion.Unique([a, b, a with { Track = 2 }], ["Борис"]).Length == 0, "unique confident matches");
        Console.WriteLine("OK search time, sparse selection, 50ms edges, partial assignments, undo, unlocking and match filters");

        var folder = Path.Combine(library.Root, "screen-checks");
        var modelCache = Path.Combine(folder, "hub");
        var oldCache = Environment.GetEnvironmentVariable("HF_HUB_CACHE");
        try
        {
            Directory.CreateDirectory(folder);
            Environment.SetEnvironmentVariable("HF_HUB_CACHE", modelCache);
            var catalog = await library.ModelsAsync();
            Check(catalog.Any(m => m.Id == "silero-vad-v6.3" && m.Downloadable), "Silero 6.3 listed and downloadable");
            const string filename = "silero-vad-v6.2-F32.gguf";
            var snapshot = Directory.CreateDirectory(Path.Combine(modelCache, "models--handy-computer--silero-vad-v6.2-gguf",
                "snapshots", "example")).FullName;
            File.Copy(Path.Combine(library.Root, "Models", filename), Path.Combine(snapshot, filename));
            var found = await DesktopWorker.RunAsync<JsonElement[]>(folder, new { action = "find_models" });
            Check(found.Length == 1 && found[0].GetProperty("model").GetString() == "silero-vad-v6.2", "automatic discovery");
            await DesktopWorker.RunAsync<bool>(folder, new { action = "local_model", model = "silero-vad-v6.2",
                path = found[0].GetProperty("path").GetString() });
            Check(File.Exists(Path.Combine(folder, "Models", filename)) && File.Exists(Path.Combine(snapshot, filename)), "copy from verified cache");

            await DesktopWorker.RunAsync<bool>(folder, new { action = "configure",
                settings = new { systemLanguage = true, sidebar = false, grid = false, sort = 2 } });
            var prefs = await DesktopWorker.RunAsync<JsonElement>(folder, new { action = "preferences" });
            Check(prefs.GetProperty("systemLanguage").GetBoolean() && !prefs.GetProperty("sidebar").GetBoolean() &&
                !prefs.GetProperty("grid").GetBoolean() && prefs.GetProperty("sort").GetInt32() == 2, "persistent layout and language");
            await File.WriteAllTextAsync(Path.Combine(folder, "usage-status.json"), """{"success":true,"time":123}""");
            await File.WriteAllTextAsync(Path.Combine(folder, "diagnostics-status.json"), """{"success":false,"time":456}""");
            var updates = Directory.CreateDirectory(Path.Combine(folder, "Updates")).FullName;
            await File.WriteAllTextAsync(Path.Combine(updates, "checked.json"), "789");
            var status = await DesktopWorker.RunAsync<JsonElement>(folder, new { action = "desktop_status" });
            Check(status.GetProperty("checked").GetInt64() == 789 && status.GetProperty("usage").GetProperty("success").GetBoolean()
                && !status.GetProperty("diagnostics").GetProperty("success").GetBoolean() &&
                !status.GetProperty("downloading").GetBoolean(), "channel deliveries and update check date");
            try
            {
                await DesktopWorker.RunAsync<bool>(folder, new { action = "update_control", command = "pause" });
                throw new Exception("idle update cannot be paused");
            }
            catch (IOException) { }
            Console.WriteLine("OK verified model discovery and copy, Silero 6.3 catalog, layout persistence, delivery states and update controls");
        }
        finally
        {
            Environment.SetEnvironmentVariable("HF_HUB_CACHE", oldCache);
            if (Directory.Exists(folder)) Directory.Delete(folder, true);
        }
    }
}
