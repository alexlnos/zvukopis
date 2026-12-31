using System.Text.Json;
using System.Text.Json.Serialization;

namespace Zvukopis;

/// <summary>Owns the Rust store and preserves all document data during edits.</summary>
internal sealed partial class CoreLibrary : IDisposable
{
    private static readonly JsonSerializerOptions JsonOptions = new()
    {
        PropertyNameCaseInsensitive = false,
        DefaultIgnoreCondition = JsonIgnoreCondition.WhenWritingNull,
        WriteIndented = false,
    };
    private readonly CoreStore store;
    private readonly SemaphoreSlim writer = new(1, 1);
    private bool disposed;

    internal CoreLibrary(string root)
    {
        Root = root;
        store = new CoreStore(root);
        Document = JsonSerializer.Deserialize<LibraryDocument>(store.Read(), JsonOptions)
            ?? throw new InvalidDataException("The core returned an empty library");
        Assistants = new AssistantJobs(this);
    }

    internal string Root { get; }
    internal LibraryDocument Document { get; private set; }
    internal bool Saving => writer.CurrentCount == 0;
    internal AssistantJobs Assistants { get; }

    internal async Task CommitAsync(Action<LibraryDocument> change, Func<Task>? beforeWrite = null)
    {
        await writer.WaitAsync();
        try
        {
            ObjectDisposedException.ThrowIf(disposed, this);
            var candidate = Document.Candidate();
            change(candidate);
            if (beforeWrite != null) await beforeWrite();
            await Task.Run(() => Response<bool>(store.Write(JsonSerializer.Serialize(candidate, JsonOptions))));
            Document = candidate;
        }
        finally
        {
            writer.Release();
        }
    }

    private static string Snapshot(Recording record) => JsonSerializer.Serialize(record, JsonOptions);

    internal Transcript EditText(Recording record, int index, string text)
    {
        var command = JsonSerializer.Serialize(new { op = "set_text", index, text });
        return Response<Transcript>(NativeCore.Edit(Snapshot(record), command));
    }

    internal Transcript EditTranscript(Recording record, object command) =>
        Response<Transcript>(NativeCore.Edit(Snapshot(record), JsonSerializer.Serialize(command)));

    internal string Export(Recording record, string format, bool speakers = true, bool timecodes = true, bool clean = false)
    {
        var options = JsonSerializer.Serialize(new
        {
            format,
            speakers, timecodes, clean,
            english = Recording.English,
        });
        return Response<string>(NativeCore.Export(Snapshot(record), options));
    }

    private static T Response<T>(string json)
    {
        using var response = JsonDocument.Parse(json);
        if (!response.RootElement.TryGetProperty("ok", out var ok) || !ok.GetBoolean())
        {
            var message = response.RootElement.TryGetProperty("error", out var error)
                ? error.GetString() ?? "Core operation failed"
                : "Core operation failed";
            throw new IOException(message);
        }
        return response.RootElement.GetProperty("value").Deserialize<T>(JsonOptions)
            ?? throw new InvalidDataException("Empty core result");
    }

    internal string SpeechModel => Document.SelectedModel ?? "gigaam-v4-e2e-rnnt";
    internal bool HasSpeechModel => File.Exists(ModelPath(SpeechModel));

    internal Task QueueMeetingAsync(Guid id) => CommitAsync(document =>
    {
        var record = document.Edit(id);
        if (record.Capture == null || record.Media == null || record.Transcript.Phrases.Count != 0 ||
            record.Status is not ("Готово" or "Ошибка" or "Отменено") || !HasSpeechModel)
            throw new InvalidOperationException("Проверьте запись и выбранную модель.");
        record.Model = SpeechModel;
        record.Language = record.Model == "gigaam-v3-e2e-rnnt" ? "ru" : "";
        record.Source = new Uri(MediaPath(record)).AbsoluteUri;
        record.Status = "В очереди";
        record.Failure = null;
    });

    private string ModelPath(string model)
    {
        var suffix = model.Contains("gigaam", StringComparison.OrdinalIgnoreCase) ? "-Q8_0" : "-F16";
        return Path.Combine(Root, "Models", model + suffix + ".gguf");
    }

    private readonly System.Collections.Concurrent.ConcurrentDictionary<Guid, byte> recognizing = new();
    private string ProgressPath(Guid id) => Path.Combine(Root, "Progress", id.ToString().ToUpperInvariant() + ".json");
    internal Guid[] Recognizing => recognizing.Keys.ToArray();
    internal double? Fraction(Guid id)
    {
        if (!recognizing.ContainsKey(id)) return null;
        try
        {
            using var file = File.Open(ProgressPath(id), FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete);
            if (file.Length > 4096) return null;
            using var progress = JsonDocument.Parse(file);
            var n = progress.RootElement.GetProperty("fraction").GetDouble();
            return double.IsFinite(n) ? Math.Clamp(n, 0, 1) : null;
        }
        catch (Exception) { return null; } // An atomic progress update can race this read.
    }

    internal async Task<ProcessedFile> ProcessFileAsync(Recording record, CancellationToken cancel)
    {
        if (!File.Exists(ModelPath(record.Model)))
            throw new FileNotFoundException($"В разделе «Модели» установите {record.Model}.");
        string path = ProgressPath(record.Id);
        try
        {
            Directory.CreateDirectory(Path.GetDirectoryName(path)!);
            if (Linked(Path.GetDirectoryName(path)!)) throw new IOException();
            File.Delete(path);
            using var fresh = new FileStream(path, FileMode.CreateNew, FileAccess.Write);
            fresh.Write("{\"fraction\":0}"u8);
        }
        catch (Exception) { /* Progress must not block recognition. */ }
        recognizing[record.Id] = 0;
        try { return await Recognize(record, cancel); }
        finally
        {
            recognizing.TryRemove(record.Id, out _);
            try { if (!Linked(Path.GetDirectoryName(path)!)) File.Delete(path); }
            catch (Exception) { }
        }
    }

    private async Task<ProcessedFile> Recognize(Recording record, CancellationToken cancel)
    {
        var file = await DesktopWorker.RunAsync<ProcessedFile>(Root, new { action = "recognize", record }, cancel);
        if (record.Diarize)
        {
            var snapshot = record.Copy();
            snapshot.Media = file.Media;
            snapshot.Transcript = file.Transcript;
            try
            {
                file.Transcript = await DesktopWorker.RunAsync<Transcript>(Root,
                    new { action = "import_voices", record = snapshot }, cancel);
            }
            catch (Exception) when (!cancel.IsCancellationRequested)
            {
                file.SpeakerError = "Текст сохранён. Повторите разделение по спикерам в редакторе.";
            }
        }
        cancel.ThrowIfCancellationRequested();
        return file;
    }

    internal Task ToggleFavoriteAsync(Guid id) => CommitAsync(document =>
    {
        var record = document.Edit(id);
        record.Favorite = record.Favorite != true;
    });

    internal Task AddProjectAsync(Project project) => CommitAsync(document =>
    {
        if (document.Projects.Any(p => p.Id == project.Id)) throw new InvalidDataException("Проект уже существует.");
        document.Projects.Add(ProjectChange(document, project, project.Name, project.Color));
    });

    internal Task ImportAsync(IEnumerable<string> paths, Guid? projectId = null, bool diarize = false,
        int? count = null, string language = "ru") =>
        ConfigureImportAsync(paths.ToArray(), new ImportPlan(SpeechModel, language, projectId, diarize, count));

    internal string MediaPath(Recording record)
    {
        var filename = record.Media?.Filename;
        if (string.IsNullOrEmpty(filename)
            || Path.GetFileName(filename) != filename
            || !filename.StartsWith("media.", StringComparison.Ordinal))
        {
            throw new InvalidDataException("Invalid managed media filename");
        }
        return Path.Combine(Root, "Media", record.Id.ToString().ToUpperInvariant(), filename);
    }

    internal string Resource(string filename)
    {
        var root = Environment.GetEnvironmentVariable("ZVUKOPIS_RESOURCES")
            ?? Path.Combine(AppContext.BaseDirectory, "Resources");
        return Path.Combine(root, filename);
    }

    internal string Cover(Recording record)
    {
        // The bundled artwork is deterministic and matches the macOS rule.
        // Video cards replace the placeholder when their thumbnail is ready.
        // Guid.ToByteArray stores the first UInt32 little-endian; byte 3 is
        // the first byte in canonical UUID/network order used by Rust/Swift.
        var index = record.Id.ToByteArray()[3] % 3;
        return Resource($"Cover-{index}.jpg");
    }

    internal Task<ModelInfo[]> ModelsAsync() =>
        Task.Run(() => Response<ModelInfo[]>(NativeCore.Models(Root)));

    internal Task<SpeakerPlan> AnalyzeAsync(Recording record) =>
        Task.Run(() => Response<SpeakerPlan>(NativeCore.Speakers(Root, Snapshot(record))));

    internal Task InstallAsync(ModelInfo model, IProgress<double> progress, CancellationToken cancellation) =>
        Task.Run(() => Response<bool>(NativeCore.Download(Root, model.Id, (n, total) =>
        {
            if (cancellation.IsCancellationRequested || total == 0) return 0;
            try { progress.Report((double)n / total); return 1; }
            catch { return 0; } // never unwind from managed code across the ABI
        })), cancellation);

    public void Dispose()
    {
        if (disposed) return;
        disposed = true;
        Assistants.Dispose();
        _ = CloseAfterWriteAsync();
    }

    private async Task CloseAfterWriteAsync()
    {
        await writer.WaitAsync().ConfigureAwait(false);
        try { store.Dispose(); }
        finally { writer.Release(); }
    }
}
