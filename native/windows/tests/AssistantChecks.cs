using System.Text.Json;

namespace Zvukopis;

internal static class AssistantChecks
{
    private static void Check(bool condition, string message)
    {
        if (!condition) throw new InvalidOperationException(message);
    }

    internal static async Task Run(string parent)
    {
        var root = Directory.CreateDirectory(Path.Combine(parent, "assistant-only")).FullName;
        using var library = new CoreLibrary(root);
        foreach (var provider in new[] { "Codex CLI", "Claude Code" })
        {
            var model = provider == "Codex CLI" ? "qa" : "sonnet";
            await DesktopWorker.RunAsync<JsonElement>(root, new
            {
                action = "assistant_configure",
                provider,
                model,
                effort = "high",
                key = "private-key",
                question = "private-question"
            });
        }
        var prefs = await DesktopWorker.RunAsync<JsonElement>(root, new { action = "assistant_preferences" },
            progress: _ => throw new InvalidOperationException("Unexpected progress"));
        Check(prefs.GetProperty("provider").GetString() == "Claude Code" &&
            prefs.GetProperty("options").EnumerateArray().Count(p => p.GetProperty("effort").GetString() == "high") == 2,
            "provider settings survive worker restart");
        var persisted = File.ReadAllText(Path.Combine(root, "Assistant.json"));
        Check(!persisted.Contains("private-"), "keys and conversation must not be in assistant preferences");

        // A synthetic in-memory recording is sufficient to exercise pending
        // requests. Neither sender invokes a CLI, key vault or network.
        var record = new Recording
        {
            Id = Guid.NewGuid(),
            Status = "Готово",
            Title = "QA",
            Source = new Uri(Path.Combine(root, "synthetic.wav")).AbsoluteUri
        };
        library.Document.Recordings.Add(record);
        var jobs = library.Assistants;
        var waiting = new TaskCompletionSource<JsonElement>(TaskCreationOptions.RunContinuationsAsynchronously);
        CancellationToken token = default;
        var pending = jobs.Start(record, true, cancel => { token = cancel; return waiting.Task; });
        var step = JsonSerializer.SerializeToElement(new { part = 1, total = 2, stage = "progress", summary = "public" });
        jobs.Report(record.Id, true, token, step);
        Check(jobs.Progress(record.Id, true) is { Part: 1, Total: 2, Summary: "public" }, "live progress");
        jobs.Report(record.Id, true, token, JsonSerializer.SerializeToElement(new { part = 2, total = 2, stage = "progress", summary = "" }));
        Check(jobs.Progress(record.Id, true).Summary == null, "summary is scoped to current part");
        jobs.Stop(record.Id, true);
        var next = jobs.Start(record, true, _ => waiting.Task);
        jobs.Report(record.Id, true, token, step);
        Check(jobs.Progress(record.Id, true).Part == 0, "old request cannot update the next one");
        jobs.StopAll();
        waiting.SetResult(default);
        await Task.WhenAll(pending, next);
        Check(!jobs.HasActive && !jobs.InQueue(record.Id) && record.Chat == null, "cancel and exit");
        Console.WriteLine("OK assistant settings, per-part summaries, cancellation and stale progress");
    }
}
