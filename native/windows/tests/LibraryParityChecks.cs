using System.Security.Cryptography;
using System.Text.Json;

namespace Zvukopis;

internal static class LibraryParityChecks
{
    private static void Check(bool value, string message)
    {
        if (!value) throw new InvalidOperationException(message);
    }

    private static async Task Reject<T>(Func<Task> action) where T : Exception
    {
        try { await action(); }
        catch (T) { return; }
        throw new Exception($"Expected {typeof(T).Name}");
    }

    internal static async Task Run(string parent)
    {
        var root = Directory.CreateDirectory(Path.Combine(parent, "library-actions")).FullName;
        using var store = new CoreLibrary(root);
        var first = new Project { Id = Guid.NewGuid(), Name = "Первый", Color = 1,
            Extra = new() { ["future"] = JsonSerializer.SerializeToElement(17) } };
        var second = new Project { Id = Guid.NewGuid(), Name = "Второй", Color = 0 };
        await store.AddProjectAsync(first);
        await store.AddProjectAsync(second);
        await Reject<InvalidDataException>(() => store.EditProjectAsync(first.Id, " второй ", 5));
        var old = store.Document;
        await store.EditProjectAsync(first.Id, "  Изменённый  ", 6);
        Check(store.Document.Projects[0] is { Name: "Изменённый", Color: 6 } &&
            store.Document.Projects[0].Extra!["future"].GetInt32() == 17 && old.Projects[0].Name == first.Name,
            "edit keeps unknown project fields and prior revision");

        var id = Guid.NewGuid();
        var session = new { id, source = "Только звук", title = "Meeting", project = first.Id,
            transcribe = false, diarize = false, model = "gigaam-v4-e2e-rnnt", language = "ru",
            created = DateTimeOffset.UtcNow.ToUnixTimeSeconds() };
        var capture = await DesktopWorker.RunAsync<string>(root, new { action = "begin", session });
        await File.WriteAllBytesAsync(Path.Combine(capture, "capture.pcm"), new byte[192000]);
        var meeting = await DesktopWorker.RunAsync<Recording>(root, new { action = "finish", id });
        var line = new Phrase { Id = Guid.NewGuid(), Text = "Тест", Start = 0, End = .9 };
        meeting.Transcript.Phrases.Add(line);
        await store.CommitAsync(doc => doc.Recordings.Add(meeting));
        await DesktopWorker.RunAsync<bool>(root, new { action = "ack", id });
        Recording Current() => store.Document.Recordings.Single(r => r.Id == id);
        string media = store.MediaPath(meeting);
        await Reject<InvalidDataException>(() => store.RenameAsync(id, "Name", Guid.NewGuid()));
        await store.RenameAsync(id, " Встреча ", second.Id);
        old = store.Document;
        await store.RemoveProjectAsync(second.Id);
        Check(old.Recordings.Single().ProjectId == second.Id && Current() is { Title: "Встреча", ProjectId: null } &&
            Current().Transcript.Phrases.Single().Id == line.Id && store.MediaPath(Current()) == media, "move without losing edits");

        var copy = Path.Combine(parent, "Встреча.mp4");
        var data = await File.ReadAllBytesAsync(media);
        var picker = new TaskCompletionSource<string?>(TaskCreationOptions.RunContinuationsAsynchronously);
        var selecting = store.SelectAndSaveCopyAsync(id, () => picker.Task);
        Check(store.FileOperationActive, "picker blocks deletion and update");
        await Reject<InvalidOperationException>(() => store.RemoveRecordingAsync(id));
        picker.SetResult(null);
        await selecting;
        Check(!store.FileOperationActive && Current().Id == id, "picker cancelled");
        await File.WriteAllTextAsync(copy, "previous");
        await Reject<InvalidDataException>(() => store.SaveCopyAsync(id, Path.Combine(root, "inside.mp4")));
        await Reject<InvalidDataException>(() => store.SaveCopyAsync(id, media));
        await Reject<OperationCanceledException>(() => store.SaveCopyAsync(id, copy, new CancellationToken(true)));
        await File.AppendAllTextAsync(media, "changed");
        await Reject<InvalidDataException>(() => store.SaveCopyAsync(id, copy));
        Check(await File.ReadAllTextAsync(copy) == "previous" && !Directory.EnumerateFiles(parent, ".zv-*.tmp").Any(),
            "cancelled or invalid copy preserves destination");
        await File.WriteAllBytesAsync(media, data);
        await store.SaveCopyAsync(id, copy);
        Check(Convert.ToHexStringLower(SHA256.HashData(await File.ReadAllBytesAsync(copy))) == Current().Media!.CopyDigest &&
            !store.FileOperationActive, "independent MP4 checksum");
        Console.WriteLine("OK project edit, move, remove, safe MP4 copy, checksum and cancellation");

        var answer = JsonSerializer.SerializeToElement(new
        {
            chat = new { id = Guid.NewGuid(), question = "?", answer = "!", phraseIDs = new[] { line.Id },
                provider = "Codex CLI", settings = new { model = "test", effort = "low" }, masked = true, transcriptKey = "key" }
        });
        var minutes = JsonSerializer.SerializeToElement(new
        {
            minutes = new { summary = "minutes", decisions = Array.Empty<string>(), tasks = Array.Empty<string>() }
        });
        var jobs = store.Assistants;
        var queue = new LibraryDestination("queue", null);
        static TaskCompletionSource<JsonElement> Pending() => new(TaskCreationOptions.RunContinuationsAsynchronously);
        var delayed = Pending();
        CancellationToken stopped = default;
        Task cancelled = jobs.Start(Current(), true, token => { stopped = token; return delayed.Task; });
        Check(queue.Filter(store.Document, "", "name", jobs).Single().Id == id && jobs.HasActive, "background job in queue");
        await Reject<InvalidOperationException>(() => jobs.Start(Current(), true, _ => Task.FromResult(answer)));
        await jobs.Start(Current(), false, _ => Task.FromResult(minutes));
        Check(jobs.Phase(id, false) == AssistantPhase.Ready && jobs.Active(id, true), "independent chat and minutes");
        jobs.Stop(id, true);
        await jobs.Start(Current(), true, _ => Task.FromResult(answer));
        delayed.SetResult(answer);
        await cancelled;
        Check(stopped.IsCancellationRequested && jobs.Phase(id, true) == AssistantPhase.Ready &&
            Current().Chat!.Value.GetArrayLength() == 1 && !jobs.HasActive, "late cancelled reply ignored");
        jobs.MarkRead(id, true);
        jobs.MarkRead(id, false);
        Check(!queue.Filter(store.Document, "", "name", jobs).Any(), "completed job leaves queue");

        delayed = Pending();
        Task stale = jobs.Start(Current(), false, _ => delayed.Task);
        await store.CommitAsync(doc =>
        {
            var item = doc.Edit(id);
            item.Transcript = item.Transcript.EditPhrase(0);
            item.Transcript.Phrases[0].Text = "Исправлено";
            item.MinutesStale = true;
        });
        delayed.SetResult(minutes);
        await stale;
        Check(jobs.Phase(id, false) == AssistantPhase.Failed && jobs.InQueue(id) && Current().MinutesStale,
            "old answer not applied after transcript edit");
        Console.WriteLine("OK simultaneous background jobs, queue, cancel, unread, restart and stale transcript");

        using var reopened = new CoreLibrary(root);
        var reloaded = reopened.Document.Recordings.Single();
        Check(reloaded.ProjectId == null && reloaded.Title == "Встреча" && reloaded.Chat!.Value.GetArrayLength() == 1 &&
            reloaded.Transcript.Phrases.Single().Text == "Исправлено", "edits survive restart");
        await reopened.ClearChatAsync(reloaded);
        using (var cleared = new CoreLibrary(root))
        {
            var item = cleared.Document.Recordings.Single();
            Check(item.Chat == null && item.Minutes != null && item.Transcript.Phrases.Single().Text == "Исправлено",
                "chat only cleared");
        }
        await reopened.ToggleFavoriteAsync(id);
        await Reject<IOException>(() => store.RemoveRecordingAsync(id));
        Check(File.Exists(media) && Current().Id == id, "stale writer cannot remove files");
        delayed = Pending();
        Task closing = reopened.Assistants.Start(reloaded, false, token => { stopped = token; return delayed.Task; });
        await reopened.RemoveRecordingAsync(id);
        delayed.SetResult(minutes);
        await closing;
        Check(stopped.IsCancellationRequested && !File.Exists(media) && File.Exists(copy) &&
            !reopened.Document.Recordings.Any(), "confirmed delete cancels jobs and keeps exported MP4");

        await reopened.ImportAsync([copy], first.Id);
        var imported = reopened.Document.Recordings.Single();
        await Reject<InvalidOperationException>(() => reopened.RemoveRecordingAsync(imported.Id));
        await reopened.CommitAsync(doc =>
        {
            var item = doc.Edit(imported.Id);
            item.Media = meeting.Media;
            item.Status = "Готово";
        });
        var managed = reopened.MediaPath(reopened.Document.Recordings.Single());
        Directory.CreateDirectory(Path.GetDirectoryName(managed)!);
        File.Copy(copy, managed);
        var unknown = Path.Combine(Path.GetDirectoryName(managed)!, "unknown.txt");
        await File.WriteAllTextAsync(unknown, "preserve");
        await reopened.RemoveRecordingAsync(imported.Id);
        using var final = new CoreLibrary(root);
        Check(!final.Document.Recordings.Any() && File.Exists(copy) && File.Exists(unknown) && !File.Exists(managed),
            "deleting the imported card keeps external original and unrelated files");
        Console.WriteLine("OK persisted deletion, failed write safety, original and unrelated file preservation");
    }
}
