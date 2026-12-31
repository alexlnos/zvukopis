using System.Diagnostics;

namespace Zvukopis;

internal static class ReliabilityChecks
{
    private static void Require(bool value, string message)
    {
        if (!value) throw new InvalidOperationException(message);
    }

    internal static void Recording(string root)
    {
        const long mib = RecordingSpace.MiB;
        Require(RecordingSpace.Evaluate(1200*mib, 0, 0, false) == DiskState.Normal,
            "ample disk space");
        Require(RecordingSpace.Evaluate(1200*mib, 14400, 0, false) == DiskState.Low,
            "reserve AAC space");
        Require(RecordingSpace.Evaluate(1200*mib, 3600, 960*mib, true) == DiskState.Stop,
            "reserve video recovery space");
        Require(RecordingSpace.Evaluate(256*mib, 0, 0, false) == DiskState.Stop, "block start");

        var route = new InputMonitor("headset");
        Require(route.Update("headset", 0) == InputState.Stable &&
            route.Update("builtin", 1000) == InputState.Switched &&
            route.Update(null, 2000) == InputState.Lost &&
            route.Update(null, 3000) == InputState.Waiting &&
            route.Update("builtin", 4000) == InputState.Restored &&
            route.Update(null, 5000) == InputState.Lost &&
            route.Update(null, 14999) == InputState.Waiting &&
            route.Update(null, 15000) == InputState.Stop, "default input transitions");
        var supplemental = new InputMonitor("headset");
        Require(supplemental.Update(null, 100, true) == InputState.Lost &&
            supplemental.Update(null, 10099, true) == InputState.Waiting &&
            supplemental.Update(null, 10100, true) == InputState.Disable,
            "keep video or system audio after microphone loss");
        for (int mask = 0; mask < 32; ++mask)
        {
            bool Flag(int bit) => (mask & (1 << bit)) != 0;
            var result = MeetingProcessing.Resolve(Flag(0), Flag(1), Flag(2), Flag(3), Flag(4));
            Require(result.Transcribe == ((mask & 11) == 11) && result.Diarize == (mask == 31),
                "capture post-processing requires sound, models and consent");
        }
        Console.WriteLine("OK optional microphone loss, primary input timeout and 32 meeting option combinations");

        var session = Directory.CreateDirectory(Path.Combine(root, Guid.NewGuid().ToString())).FullName;
        File.WriteAllText(Path.Combine(session, "pending.json"), "{}");
        File.WriteAllText(Path.Combine(session, "writer.lock"), "");
        File.WriteAllText(Path.Combine(session, "meeting.mp4"), "");
        Require(RecordingOutput.RemoveEmptySession(session) && !Directory.Exists(session), "failed start cleanup");
        Console.WriteLine("OK disk reserves, default endpoint changes, reconnect timeout, empty session cleanup");
    }

    internal static async Task InterruptedWriter(string folder)
    {
        var dir = new DirectoryInfo(folder);
        Require(dir.Parent?.Name == "Captures" && dir.Parent.Parent?.Name.StartsWith("zvuk-test-") == true &&
            Guid.TryParseExact(dir.Name, "D", out _) && File.Exists(Path.Combine(folder, "pending.json")),
            "expected disposable capture directory");
        var active = File.Open(Path.Combine(folder, "writer.lock"), FileMode.OpenOrCreate, FileAccess.Write, FileShare.None);
        var writer = new RecordingOutput(folder, false, Stopwatch.StartNew(), _ => { });
        var packet = new byte[3840];
        for (int i = 0; i < 50; i++) writer.Write(packet, 0, packet.Length);
        using var read = new FileStream(Path.Combine(folder, "capture.pcm"), FileMode.Open, FileAccess.Read, FileShare.ReadWrite);
        var deadline = Environment.TickCount64 + 8000;
        while (read.Length != 192000 && Environment.TickCount64 < deadline) await Task.Delay(100);
        Require(read.Length == 192000 && writer.State != DiskState.Failed, "periodic PCM checkpoint before close");
        // Leave a final packet in the write buffer. Exit the test helper
        // without disposing streams, releasing the session lock via the OS.
        writer.Write(packet, 0, packet.Length);
        GC.KeepAlive(active);
        GC.KeepAlive(writer);
        Environment.Exit(23);
    }

    internal static async Task SimulateInterruption(string folder)
    {
        var info = new ProcessStartInfo(Environment.ProcessPath!) { UseShellExecute = false, CreateNoWindow = true };
        if (string.Equals(Path.GetFileNameWithoutExtension(info.FileName), "dotnet", StringComparison.OrdinalIgnoreCase))
            info.ArgumentList.Add(typeof(ReliabilityChecks).Assembly.Location);
        info.ArgumentList.Add("--interrupt-pcm");
        info.ArgumentList.Add(folder);
        using var child = Process.Start(info) ?? throw new IOException("Could not start test writer");
        await child.WaitForExitAsync().WaitAsync(TimeSpan.FromSeconds(25));
        Require(child.ExitCode == 23, "test writer exited before checkpoint");
        Require(new FileInfo(Path.Combine(folder, "capture.pcm")).Length >= 192000, "durable PCM checkpoint");
        Require(!RecordingOutput.RemoveEmptySession(folder), "never remove nonempty capture");
        Console.WriteLine("OK periodic PCM checkpoint, abrupt writer exit and partial media retention");
    }

    internal static async Task Library(string root)
    {
        var clock = Stopwatch.StartNew();
        var project = new Project { Id = Guid.NewGuid(), Name = "Встречи" };
        var source = new Uri(Path.Combine(root, "стенд.mp3")).AbsoluteUri;
        using (var storage = new CoreLibrary(root))
        {
            await storage.CommitAsync(document =>
            {
                document.Projects.Add(project);
                document.Initialized = true;
                for (int i = 0; i < 10_000; i++)
                {
                    var item = new Recording
                    {
                        Id = Guid.NewGuid(), Title = $"Встреча {i:D5}", Status = "Готово",
                        Created = 700_000_000 + i, Favorite = i % 10 == 0, Source = source,
                        ProjectId = i % 2 == 0 ? project.Id : null
                    };
                    item.Transcript.Phrases.Add(new Phrase { Id = Guid.NewGuid(), End = 1.5,
                        Text = i % 100 == 0 ? "Обсуждение сметы" : "Вступление" });
                    document.Recordings.Add(item);
                }
            });
        }
        var saveMs = clock.ElapsedMilliseconds;
        clock.Restart();
        using var reopened = new CoreLibrary(root);
        var loadMs = clock.ElapsedMilliseconds;
        var doc = reopened.Document;
        Require(doc.Recordings.Count == 10_000 && doc.Recordings.DistinctBy(r => r.Id).Count() == 10_000,
            "large library identifiers");
        clock.Restart();
        var all = new LibraryDestination("all", null);
        var results = all.Filter(doc, "  СМЕТЫ ", "date").ToArray();
        Require(results.Length == 100 && results[0].Title == "Встреча 09900", "transcript filter and date");
        Require(all.Filter(doc, "09999", "name").Single().Title == "Встреча 09999", "title search");
        Require(new LibraryDestination("project", project.Id).Filter(doc, "", "name").Count() == 5_000,
            "project filter");
        var favorites = new LibraryDestination("favorites", null);
        Require(favorites.Filter(doc, "", "name").Count() == 1_000, "favorites filter");
        var filterMs = clock.ElapsedMilliseconds;
        await reopened.ToggleFavoriteAsync(results[0].Id);
        using var final = new CoreLibrary(root);
        Require(final.Document.Recordings.Count == 10_000 &&
            favorites.Filter(final.Document, "сметы", "date").Count() == 99, "edit, reload and filter");
        Console.WriteLine($"OK 10000 records, save {saveMs} ms, load {loadMs} ms, filters {filterMs} ms, edit and reload");
    }
}
