using System.Security.Cryptography;
using System.Text;
using Zvukopis;

// Local console integration test: no WebView, cloud provider or user library.
static void Check(bool condition, string detail)
{
    if (!condition) throw new InvalidOperationException(detail);
}
static string Hash(string text) => Convert.ToHexStringLower(SHA256.HashData(Encoding.UTF8.GetBytes(text)));
if (args is ["--interrupt-pcm", var testFolder])
{
    await ReliabilityChecks.InterruptedWriter(testFolder);
    return;
}
if (args.Length is < 2 or > 3) throw new ArgumentException("Expected public meeting MP3, test Models and optional two-voice library");
Check(CaptureSelection.Matches("Дисплей 1","", @"\\.\DISPLAY1") &&
      CaptureSelection.Matches("Display 2",null, @"\\.\DISPLAY2") &&
      !CaptureSelection.Matches("Дисплей 1", "", @"\\.\DISPLAY10") &&
      !CaptureSelection.Matches("", "", @"\\.\DISPLAY1") &&
      !CaptureSelection.Matches("Meeting", "", @"\\.\DISPLAY1"),"exact display identity");
if (args.Length == 3)
{
    using var speakers = new CoreLibrary(args[2]);
    var pair = speakers.Document.Recordings.Single(r => r.Id == Guid.Parse("92c35ff0-9046-47d2-895c-8503fc21dcaf"));
    var plan = await speakers.AnalyzeAsync(pair);
    Check(plan.Names.Count == 2 && plan.Speakers.SequenceEqual([0, 1, 0, 1, 0, 1]), "two-voice inference");
    Console.WriteLine("OK 2 synthetic voices, all 6 assignments");
}
var root = Directory.CreateTempSubdirectory("zvuk-test-").FullName;
try
{
    var models = Directory.CreateDirectory(Path.Combine(root, "Models")).FullName;
    foreach (var m in new[] { "gigaam-v4-e2e-rnnt-Q8_0.gguf", "silero-vad-v6.2-F32.gguf" })
        File.Copy(Path.Combine(args[1], m), Path.Combine(models, m));
    var source = Path.Combine(root, "тест №1 #.mp3");
    File.Copy(args[0], source);
    using var library = new CoreLibrary(root);
    Environment.SetEnvironmentVariable("ZVUKOPIS_NO_NETWORK", "1");
    ReliabilityChecks.Recording(root);
    await LibraryParityChecks.Run(root);
    await ScreenChecks.Run(library);
    await AssistantChecks.Run(root);
    await ImportChecks.Run(library, source);
    await ReliabilityChecks.Library(Directory.CreateDirectory(Path.Combine(root, "large")).FullName);
    var prefs = await DesktopWorker.RunAsync<System.Text.Json.JsonElement>(root, new { action = "preferences" });
    Check(prefs.GetProperty("usage").GetBoolean() && prefs.GetProperty("diagnostics").GetBoolean(), "default preferences");
    await DesktopWorker.RunAsync<bool>(root, new { action = "configure", settings = new { usage = false, diagnostics = true, theme = 2 } });
    var savedPrefs = await DesktopWorker.RunAsync<System.Text.Json.JsonElement>(root, new { action = "preferences" });
    Check(!savedPrefs.GetProperty("usage").GetBoolean() && savedPrefs.GetProperty("diagnostics").GetBoolean()
        && savedPrefs.GetProperty("theme").GetInt32() == 2, "preferences after restart");
    var session = new { id = Guid.NewGuid(), source = "Только звук", title = "Test", transcribe = false, diarize = false,
        model = "gigaam-v4-e2e-rnnt", language = "ru", created = DateTimeOffset.UtcNow.ToUnixTimeSeconds() };
    var capture = await DesktopWorker.RunAsync<string>(root, new { action = "begin", session });
    await ReliabilityChecks.SimulateInterruption(capture);
    var pending = await DesktopWorker.RunAsync<Guid[]>(root, new { action = "pending" });
    Check(pending.SequenceEqual([session.id]), "interrupted session discoverable on restart");
    var meeting = await DesktopWorker.RunAsync<Recording>(root, new { action = "finish", session.id });
    Check(meeting.Id == session.id && meeting.Media is { Duration: > .9 and < 1.1, Video: false } && meeting.Status == "Готово", "PCM recovery");
    await library.CommitAsync(doc => doc.Recordings.Add(meeting));
    await DesktopWorker.RunAsync<bool>(root, new { action = "ack", session.id });
    await library.QueueMeetingAsync(session.id);
    var queuedMeeting = library.Document.Recordings.Single(r => r.Id == session.id);
    Check(queuedMeeting.Status == "В очереди" && new Uri(queuedMeeting.Source).LocalPath == library.MediaPath(meeting)
        && queuedMeeting.Media?.CopyDigest == meeting.Media?.CopyDigest, "deferred recognition keeps captured file");
    try
    {
        await library.QueueMeetingAsync(session.id);
        throw new Exception("duplicate meeting job");
    }
    catch (InvalidOperationException) { }
    await library.CommitAsync(doc => doc.Recordings.RemoveAll(r => r.Id == meeting.Id));
    Check(!Directory.Exists(capture), "marker cleanup");
    Console.WriteLine("OK preferences, PCM recovery, commit and cleanup");
    var catalog = await library.ModelsAsync();
    Check(catalog.Count(m => m.Speech) == 4 &&
          catalog.Single(m => m.Id == "pyannote-community-1") is { Downloadable: true, Speech: false },
          "speaker package / speech grouping");
    Check(catalog.Single(m => m.Id == "gigaam-v4-e2e-rnnt").Installed &&
          catalog.Single(m => m.Id == "silero-vad-v6.2").Installed, "model verification");
    var project = new Project { Id = Guid.NewGuid(), Name = "Планёрки" };
    await library.AddProjectAsync(project);
    try
    {
        await library.AddProjectAsync(new Project { Id = Guid.NewGuid(), Name = "планёрки" });
        throw new Exception("duplicate project");
    }
    catch (InvalidDataException) { Check(library.Document.Projects.Count == 1, "project rollback"); }
    await library.ImportAsync([source], project.Id);
    var record = library.Document.Recordings.Single();
    Check(record.ProjectId == project.Id, "project assignment");
    // A second queued ID is a deterministic barrier: consuming it means the
    // first callback has returned and the first ID must be available again.
    var missing = record.Copy();
    missing.Model = "whisper-small";
    var barrier = missing.Copy();
    barrier.Id = Guid.NewGuid();
    var advanced = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
    var repeated = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
    var attempts = 0;
    using (var retryQueue = new RecognitionQueue(library, (id, file, error) =>
    {
        if (file != null || error == null) repeated.TrySetException(new Exception("unexpected model"));
        if (id == barrier.Id) advanced.TrySetResult();
        else if (++attempts == 2) repeated.TrySetResult();
        return Task.CompletedTask;
    }))
    {
        retryQueue.Enqueue(missing);
        retryQueue.Enqueue(barrier);
        await advanced.Task.WaitAsync(TimeSpan.FromSeconds(10));
        retryQueue.Enqueue(missing);
        await repeated.Task.WaitAsync(TimeSpan.FromSeconds(10));
    }
    Console.WriteLine("OK retry after completion for same ID");
    var done = new TaskCompletionSource<ProcessedFile>(TaskCreationOptions.RunContinuationsAsynchronously);
    int completions = 0;
    using var queue = new RecognitionQueue(library, (id, file, error) =>
    {
        Interlocked.Increment(ref completions);
        if (file is null) done.TrySetException(new Exception(error));
        else done.TrySetResult(file);
        return Task.CompletedTask;
    });
    queue.Enqueue(record);
    queue.Enqueue(record);
    var result = await done.Task.WaitAsync(TimeSpan.FromMinutes(3));
    Check(completions == 1, "duplicate recognition");
    var phrases = result.Transcript.Phrases;
    var times = phrases.SelectMany(p => p.WordStarts ?? []).ToArray();
    Check(phrases.Count == 11 && times.Length == 79, "ASR count");
    // Linux/CUDA control in 16 kHz samples. Allow one 20 ms frame for
    // boundaries and compare the full text separately without normalization.
    Check(Hash(string.Join("\n", phrases.Select(p => p.Text))) ==
        "5bd0a571316bf46fa9ac28137bb583410b7e5ade5a3d2f8ac404a8e3e63bc5a0", "text");
    int[] boundaries = [0,40640,40640,116800,116800,200320,200320,238720,238720,313600,
        313600,370944,371584,437504,437504,477824,477824,534144,534144,567424,567424,609408];
    var bounds = phrases.SelectMany(p => new[] { p.Start, p.End });
    var seam = bounds.Zip(boundaries, (t, value) => Math.Abs(Math.Round(t * 16000) - value)).Max();
    Check(seam <= 320 && phrases.All(p => p.Start >= 0 && p.Start < p.End)
        && phrases.Zip(phrases.Skip(1)).All(pair => pair.First.End <= pair.Second.Start), "phrase bounds");
    int[] reference = [3200,8960,11520,19200,28800,43520,46080,53760,56320,58240,74240,78720,85120,87040,91520,103040,119040,136960,144000,154240,156160,164480,167040,179200,186880,201600,204800,211840,219520,225280,228480,240000,243200,250880,271360,274560,286720,293760,297600,315520,328320,334080,336000,345600,353920,359680,374784,377344,380544,383104,388864,391424,406144,409984,415744,420864,424064,438784,446464,454144,461824,467584,481024,491904,497024,503424,505344,511744,515584,517504,536064,550784,553344,559104,569344,577024,584064,597504,601984];
    var delta = times.Zip(reference, (t, value) => Math.Abs(Math.Round(t * 16000) - value)).Max();
    Check(delta <= 640, "word alignment");
    Check(result.Media.Copy is { Inode: > 0 } copy && result.Media.Original is { Inode: > 0 } original
        && original.Inode != copy.Inode && result.Media.CopyDigest == result.Media.OriginalDigest, "file identity");
    Check(result.FileCreated is double date && Math.Abs(date + 978307200 -
        new DateTimeOffset(File.GetCreationTimeUtc(source)).ToUnixTimeMilliseconds() / 1000.0) < .01, "birth time");
    Console.WriteLine($"OK 11 phrases; bounds delta {seam / 16:F1} ms; 79 words delta {delta / 16:F1} ms; file IDs and date");
    var history = new EditHistory(library, record.Id);
    await history.ApplyAsync(EditAction.Edit, new EditChange.Title("test"));
    await library.CommitAsync(doc =>
    {
        var r = doc.Edit(record.Id);
        r.Media = result.Media;
        r.Transcript = result.Transcript;
        r.Status = "Готово";
    });
    await history.ApplyAsync(EditAction.Undo);
    var ready = library.Document.Recordings.Single();
    var split = library.EditTranscript(ready, new { op = "split", seconds = ready.Transcript.Phrases[0].WordStarts![2] });
    Check(split.Phrases.Count == 12, "split");
    var originalIds = ready.Transcript.Phrases.Select(p => p.Id).ToArray();
    await history.ApplyAsync(EditAction.Edit, EditChange.Range.From(ready.Transcript,split,0,1,2));
    var divided = library.Document.Recordings.Single();
    Check(divided.MinutesStale && divided.Transcript.Phrases.Count == 12, "split commit");
    var joined = library.EditTranscript(divided,new { op = "merge", start = 0, end = 2 });
    Check(joined.Phrases[0].Text == ready.Transcript.Phrases[0].Text, "merge text");
    await history.ApplyAsync(EditAction.Edit,EditChange.Range.From(divided.Transcript,joined,0,2,1));
    await history.ApplyAsync(EditAction.Undo);
    await history.ApplyAsync(EditAction.Undo);
    await history.ApplyAsync(EditAction.Redo);
    await history.ApplyAsync(EditAction.Undo);
    Check(library.Document.Recordings.Single().Transcript.Phrases.Select(p=>p.Id).SequenceEqual(originalIds), "undo restores IDs");
    var span = new TimelineRange(3, 1);
    Check(span.Start == 1 && span.End == 4 && span.Count == 3, "reverse timeline selection");
    var group = library.EditTranscript(ready, new { op = "merge", start = span.Start, end = span.End });
    await history.ApplyAsync(EditAction.Edit, EditChange.Range.From(ready.Transcript, group, span.Start, span.Count, 1));
    var union = library.Document.Recordings.Single().Transcript.Phrases;
    Check(union.Count == phrases.Count - 2 && union[1].End == phrases[3].End &&
          union[1].Text == string.Join(" ", phrases.Skip(1).Take(3).Select(p => p.Text)), "range merge");
    await history.ApplyAsync(EditAction.Undo);
    Check(TimelineEdit.Hit(phrases, phrases[1].Start) == 1 &&
        TimelineEdit.Hit(phrases, phrases[^1].End) == -1 &&
        TimelineEdit.Edge(phrases[1], 20 * phrases[1].End, 20) == false, "timeline hit testing");
    var limits = TimelineEdit.Resize(phrases, 1, false, double.MaxValue, result.Media.Duration);
    Check(limits.End == phrases[2].Start, "right edge cannot trim next phrase");
    var trim = TimelineEdit.Resize(phrases, 1, true, phrases[1].End, result.Media.Duration);
    Check(Math.Abs(trim.End - trim.Start - .12) < .00001, "minimum phrase width");
    var retimed = library.EditTranscript(ready, new { op = "retime", index = 1, start = trim.Start,
        end = trim.End, duration = result.Media.Duration });
    await history.ApplyAsync(EditAction.Edit, EditChange.Range.From(ready.Transcript, retimed, 1, 1, 1));
    Check(library.Document.Recordings.Single().Transcript.Phrases[1].WordStarts == null, "discard invalid word times");
    await history.ApplyAsync(EditAction.Undo);
    await history.ApplyAsync(EditAction.Redo);
    await history.ApplyAsync(EditAction.Undo);
    var restoredLines = library.Document.Recordings.Single().Transcript.Phrases;
    Check(restoredLines.Select(p => p.Id).SequenceEqual(originalIds) && restoredLines[1].Start == phrases[1].Start &&
          restoredLines[1].WordStarts!.SequenceEqual(phrases[1].WordStarts!), "undo timeline restores words and IDs");
    Console.WriteLine("OK range merge, edge limits and retime undo/redo");
    var preview = await DesktopWorker.RunAsync<System.Text.Json.JsonElement>(root, new { action = "preview", id = ready.Id, provider = "OpenAI API", model = "test" });
    Check(preview.GetProperty("messages").GetArrayLength() == 1, "assistant preview");
    Console.WriteLine("OK editor split, merge, undo/redo and no-network preview");
    Check(ready.Status == "Готово" && File.Exists(library.MediaPath(ready)), "undo reverted import");
    var two = library.EditText(ready, 1, ready.Transcript.Phrases[1].Text);
    two.Assign(1, 1, "Ирина");
    var manual = EditChange.Line.From(two, 1, true);
    var example = ready.Copy();
    var revert = manual.Apply(example);
    Check(example.Transcript.Phrases[1] is { Speaker: 1, ManualSpeaker: true }
        && example.Transcript.Phrases[0].Speaker == 0 && example.Transcript.Label(1) == "Ирина",
        "manual speaker must affect one phrase");
    var grouping = EditChange.Voices.From(example, new SpeakerPlan
    {
        Names = ["Ирина", ""], Speakers = example.Transcript.Phrases.Select(p => p.Speaker == 1 ? 0 : 1).ToList()
    });
    var previous = grouping.Apply(example);
    Check(example.Diarize && example.Transcript.Phrases[1].Speaker == 0
          && example.Transcript.Phrases[0].Speaker == 1, "speaker assignment");
    previous.Apply(example);
    revert.Apply(example);
    Check(!example.Diarize && example.Transcript.Names.Count == 0 && example.Transcript.Phrases[1].Speaker == 0
          && example.Transcript.Phrases[1].WordStarts == ready.Transcript.Phrases[1].WordStarts,
          "undo speakers without losing words");
    var edited = library.EditText(ready, 0, "test");
    edited.Names.Add("Demo");
    await history.ApplyAsync(EditAction.Edit, EditChange.Line.From(edited, 0, true));
    Check(library.Document.Recordings.Single().Transcript.Phrases[0].WordStarts == null, "stale word timing");
    await history.ApplyAsync(EditAction.Undo);
    await history.ApplyAsync(EditAction.Redo);
    Check(library.Document.Recordings.Single().Transcript.Label(0) == "Demo", "speaker name");
    await history.ApplyAsync(EditAction.Undo);
    using var reopened = new CoreLibrary(root);
    var restored = reopened.Document.Recordings.Single();
    Check(Hash(reopened.Export(restored, "txt")) == "790de8d9136f292f50d3b821ac026336563892133542ef2825b7f7b2ee965493", "TXT control sum");
    Check(reopened.Export(restored, "srt").Split(" --> ").Length == 12, "SRT cues");
    var vtt = reopened.Export(restored, "vtt");
    Check(vtt.StartsWith("WEBVTT\n\n") && vtt.Split(" --> ").Length == 12, "VTT cues");
    using var structured = System.Text.Json.JsonDocument.Parse(reopened.Export(restored, "json"));
    Check(structured.RootElement.GetProperty("segments").GetArrayLength() == 11, "JSON segments");
    await reopened.ToggleFavoriteAsync(record.Id);
    try { await history.ApplyAsync(EditAction.Redo); throw new Exception("stale write accepted"); }
    catch (IOException) { Check(history.CanRedo && !history.CanUndo, "failed save consumed undo history"); }
    Console.WriteLine("OK import, edit, undo/redo, reload, TXT identical to Linux, SRT/VTT/JSON, stale writer");
}
finally
{
    Directory.Delete(root, recursive: true);
}
