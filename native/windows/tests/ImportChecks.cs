using System.Diagnostics;
using System.Security.Cryptography;
using System.Text.Json;

namespace Zvukopis;

internal static class ImportChecks
{
    private static void Check(bool condition, string detail)
    {
        if (!condition) throw new InvalidOperationException(detail);
    }

    internal static async Task Run(CoreLibrary library, string source)
    {
        var root = library.Root;
        var settings = await DesktopWorker.RunAsync<JsonElement>(root, new { action = "preferences" });
        Check(!settings.GetProperty("captions").GetBoolean() && !settings.GetProperty("notifications").GetBoolean() &&
            settings.GetProperty("speed").GetDouble() == 1, "player defaults");
        await DesktopWorker.RunAsync<bool>(root, new { action = "configure",
            settings = new { captions = true, notifications = true, speed = .5 } });
        settings = await DesktopWorker.RunAsync<JsonElement>(root, new { action = "preferences" });
        Check(settings.GetProperty("captions").GetBoolean() && settings.GetProperty("notifications").GetBoolean() &&
            settings.GetProperty("speed").GetDouble() == .5, "preferences after worker restart");
        Check(ImportPlan.Languages.Length == 15 && ImportPlan.Languages.All(code =>
            new ImportPlan("whisper-small", code, null).EffectiveLanguage == code), "14 languages and auto");
        Check(ImportPlan.IsSupported(source) && !ImportPlan.IsSupported("relative.mp3") &&
            !ImportPlan.IsSupported(Path.Combine(root, "not-a-clip.txt")), "drop filter");

        var sandbox = Directory.CreateTempSubdirectory("zv-source-");
        try
        {
            var missing = Path.Combine(sandbox.FullName, "unavailable.mp3");
            var wav = Path.Combine(sandbox.FullName, "import source.wav");
            var options = new ImportPlan("whisper-small", "ar", null, WantsMinutes: true, Draft: true);
            await library.ConfigureImportAsync([missing], options);
            Recording Single() => library.Document.Recordings.Single();
            var id = Single().Id;
            using (var reopen = new CoreLibrary(root))
                Check(reopen.Document.Recordings.Single() is { Status: "Черновик", Language: "ar", WantsMinutes: true },
                    "draft persisted");
            await library.CommitAsync(doc =>
            {
                var row = doc.Edit(id);
                row.Status = "Ошибка";
                row.Failure = "Файл не найден.";
                row.Title = "Custom title";
            });
            using (var ffmpeg = Process.Start(new ProcessStartInfo("ffmpeg")
            {
                UseShellExecute = false, CreateNoWindow = true,
                ArgumentList = { "-nostdin", "-v", "error", "-i", source, "-ar", "16000", "-ac", "1", "-c:a", "pcm_s16le", wav }
            })!)
            {
                await ffmpeg.WaitForExitAsync().WaitAsync(TimeSpan.FromSeconds(60));
                Check(ffmpeg.ExitCode == 0, "synthetic WAV");
            }
            await library.ConfigureImportAsync([wav], options with { Model = "gigaam-v4-e2e-rnnt", Draft = false }, id);
            Check(Single() is { Title: "Custom title", Status: "В очереди", Failure: null, Language: "" } &&
                Single().Id == id && new Uri(Single().Source).LocalPath == wav, "repair failed import without losing identity");
            var active = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
            using (var running = new RecognitionQueue(library, (_, _, _) => throw new Exception("cancelled job delivered"),
                async (r, token) =>
                {
                    var worker = library.ProcessFileAsync(r, token);
                    active.SetResult();
                    return await worker;
                }))
            {
                running.Enqueue(Single());
                await active.Task.WaitAsync(TimeSpan.FromSeconds(10));
                Check(library.Recognizing.Contains(id) && library.Fraction(id) is >= 0 and <= 1, "progress attached to current ID");
                Check(await running.CancelAsync(id, () => library.CancelImportAsync(id)), "active recognition cancellation");
                Check(!library.Recognizing.Contains(id) && !File.Exists(Path.Combine(root, "Progress", id.ToString().ToUpperInvariant() + ".json")),
                    "cancellation removes stale progress");
                Check(Single().Status == "Отменено" && File.Exists(wav), "source survived cancellation");
            }
            await library.ConfigureImportAsync([wav], options with { Model = "gigaam-v4-e2e-rnnt", Draft = false }, id);
            var result = await library.ProcessFileAsync(Single(), CancellationToken.None);
            await library.CommitAsync(doc =>
            {
                var row = doc.Edit(id);
                row.Media = result.Media;
                row.Transcript = result.Transcript;
                row.Status = "Готово";
            });
            Check(Single().Transcript.Phrases.Count > 0, "worker retry");
            Console.WriteLine("OK settings, draft, 14 languages, file replacement, active worker cancellation and retry");
            var initial = Single();
            var ids = initial.Transcript.Phrases.Select(p => p.Id).ToArray();
            var info = await library.InspectMediaAsync(id);
            Check(info.originalMatches && info.copyMatches && info.canReduce && info.canTrash, "verify imported WAV");
            await library.ReduceCopyAsync(initial);
            var reduced = await library.InspectMediaAsync(id);
            Check(reduced is { compressed: true, standardMP4: true, canReduce: false, copyMatches: true } &&
                reduced.copyBytes < info.copyBytes && !File.Exists(info.copy) && File.Exists(info.source) &&
                ids.SequenceEqual(Single().Transcript.Phrases.Select(p => p.Id)), "reduce without replacing transcript");
            Check(Convert.ToHexStringLower(SHA256.HashData(await File.ReadAllBytesAsync(reduced.copy))) == Single().Media!.CopyDigest,
                "reduced media digest");
            bool reached = false;
            try
            {
                // Never call the real Recycle Bin from an automated test.
                await library.TrashOriginalAsync(Single(), path =>
                {
                    reached = path == wav;
                    throw new OperationCanceledException();
                });
                throw new Exception("expected cancellation");
            }
            catch (OperationCanceledException) { }
            Check(reached && !Single().OriginalMoved && File.Exists(wav), "cancelled recycle kept original");
            await File.AppendAllTextAsync(wav, "modified");
            var changed = await library.InspectMediaAsync(id);
            Check(!changed.canTrash && !changed.originalMatches && changed.copyMatches, "changed original rejected");
            try
            {
                await library.TrashOriginalAsync(Single(), _ => throw new Exception("unverified original action"));
                throw new Exception("expected changed file rejection");
            }
            catch (IOException) { }
            await library.RemoveRecordingAsync(id);
            Check(File.Exists(wav), "external original survived deletion");
            Console.WriteLine("OK media_info, reduce_copy, finish_copy, transcript IDs, digest, verify_trash and mismatch");
            await QueueChecks(library, wav);
        }
        finally { sandbox.Delete(true); }
    }

    private static async Task QueueChecks(CoreLibrary library, string path)
    {
        await library.ImportAsync([path, path, path]);
        var rows = library.Document.Recordings.ToArray();
        var started = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var resume = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var done = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var completed = new List<Guid>();
        using var queue = new RecognitionQueue(library, (id, _, _) =>
        {
            completed.Add(id);
            if (completed.Count == 3) done.TrySetResult();
            return Task.CompletedTask;
        }, async (record, token) =>
        {
            if (record.Id == rows[0].Id)
            {
                started.TrySetResult();
                await resume.Task.WaitAsync(token);
            }
            return new ProcessedFile();
        });
        foreach (var row in rows) queue.Enqueue(row);
        await started.Task.WaitAsync(TimeSpan.FromSeconds(10));
        Check(await queue.CancelAsync(rows[1].Id, () => library.CancelImportAsync(rows[1].Id)), "cancel pending job");
        Check(library.Document.Recordings[1].Status == "Отменено", "pending cancellation saved");
        await library.ConfigureImportAsync([path], new ImportPlan("whisper-small", "fr", null), rows[1].Id);
        queue.Enqueue(library.Document.Recordings[1]);
        resume.SetResult();
        await done.Task.WaitAsync(TimeSpan.FromSeconds(10));
        Check(completed.SequenceEqual([rows[0].Id, rows[2].Id, rows[1].Id]), "cancel exactly one queued job and requeue after remaining jobs");
        await library.CommitAsync(doc => doc.Recordings.Clear());
        Console.WriteLine("OK cancel pending job and retry same ID, other jobs keep their order");
    }
}
