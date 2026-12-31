using System.Text.Json;

namespace Zvukopis;

internal enum AssistantPhase { Idle, Running, Saving, Ready, Failed }

// The library owns each operation. Its sender never depends on an editor's
// XamlRoot, timer or lifetime. Accessed on the same UI thread as CoreLibrary.
internal sealed class AssistantJobs(CoreLibrary library) : IDisposable
{
    private sealed class Job
    {
        internal AssistantPhase Phase = AssistantPhase.Running;
        internal CancellationTokenSource? Cancellation = new();
        internal string? Error;
        internal readonly System.Diagnostics.Stopwatch Elapsed = System.Diagnostics.Stopwatch.StartNew();
        internal string? Stage, Summary;
        internal int Part, Total;
    }

    private readonly Dictionary<(Guid Id, bool Chat), Job> jobs = new();
    private bool disposed;
    internal event Action<Guid, bool>? Changed;
    internal bool HasActive => jobs.Values.Any(j => j.Phase is AssistantPhase.Running or AssistantPhase.Saving);
    internal AssistantPhase Phase(Guid id, bool chat) => jobs.GetValueOrDefault((id, chat))?.Phase ?? AssistantPhase.Idle;
    internal string? Error(Guid id, bool chat) => jobs.GetValueOrDefault((id, chat))?.Error;
    internal bool Active(Guid id, bool chat) => Phase(id, chat) is AssistantPhase.Running or AssistantPhase.Saving;
    internal bool InQueue(Guid id) => Active(id, false) || Active(id, true) ||
        Phase(id, false) == AssistantPhase.Failed || Phase(id, true) == AssistantPhase.Failed;

    internal (int Part, int Total, TimeSpan Elapsed, string? Stage, string? Summary) Progress(Guid id, bool chat)
    {
        if (!jobs.TryGetValue((id, chat), out var job) || job.Phase != AssistantPhase.Running) return default;
        return (job.Part, job.Total, job.Elapsed.Elapsed, job.Stage, job.Summary);
    }

    internal void Report(Guid id, bool chat, CancellationToken token, JsonElement data)
    {
        if (token.IsCancellationRequested || !jobs.TryGetValue((id, chat), out var job) ||
            job.Phase != AssistantPhase.Running || job.Cancellation?.Token != token) return;
        var part = data.GetProperty("part").GetInt32();
        if (job.Part != part) job.Summary = null;
        job.Part = part;
        job.Total = data.GetProperty("total").GetInt32();
        job.Stage = data.GetProperty("stage").GetString();
        if (data.GetProperty("summary").GetString() is { Length: > 0 } summary) job.Summary = summary;
    }

    internal void MarkRead(Guid id, bool chat)
    {
        if (Phase(id, chat) is AssistantPhase.Ready or AssistantPhase.Failed)
        {
            jobs.Remove((id, chat));
            Changed?.Invoke(id, chat);
        }
    }

    internal void Stop(Guid id, bool chat)
    {
        if (Phase(id, chat) != AssistantPhase.Running) return;
        var job = jobs[(id, chat)];
        // Removing first prevents a delayed reply or cancellation callback
        // from winning a race with a new request for this same recording.
        jobs.Remove((id, chat));
        job.Cancellation?.Cancel();
        Changed?.Invoke(id, chat);
    }

    internal void Forget(Guid id)
    {
        foreach (bool chat in new[] { false, true })
            if (jobs.Remove((id, chat), out var job)) job.Cancellation?.Cancel();
    }

    internal void StopAll()
    {
        foreach (var target in jobs.Keys.ToArray()) Stop(target.Id, target.Chat);
    }

    internal Task Start(Recording snapshot, bool chat, Func<CancellationToken, Task<JsonElement>> send)
    {
        ObjectDisposedException.ThrowIf(disposed, this);
        if (Active(snapshot.Id, chat)) throw new InvalidOperationException("Запрос уже выполняется.");
        var job = new Job();
        jobs[(snapshot.Id, chat)] = job;
        Changed?.Invoke(snapshot.Id, chat);
        return RunAsync(snapshot, chat, send, job);
    }

    private async Task RunAsync(Recording snapshot, bool chat, Func<CancellationToken, Task<JsonElement>> send, Job job)
    {
        var id = snapshot.Id;
        using var cancellation = job.Cancellation!;
        var token = cancellation.Token;
        bool Current() => !disposed && jobs.GetValueOrDefault((id, chat)) == job;
        void Validate(Recording? live)
        {
            token.ThrowIfCancellationRequested();
            if (!Current() || live?.Status != "Готово" || live.Transcript != snapshot.Transcript ||
                (chat && !Nullable.Equals(live.Chat, snapshot.Chat)))
                throw new InvalidDataException("Расшифровка или история чата изменилась. Проверьте текст ещё раз.");
        }
        try
        {
            Validate(library.Document.Recordings.FirstOrDefault(r => r.Id == id));
            var response = await send(token);
            token.ThrowIfCancellationRequested();
            await library.CommitAsync(doc =>
            {
                token.ThrowIfCancellationRequested();
                var record = doc.Edit(id);
                Validate(record);
                if (chat)
                {
                    var history = record.Chat is { ValueKind: JsonValueKind.Array } previous
                        ? previous.EnumerateArray().ToList() : new List<JsonElement>();
                    history.Add(response.GetProperty("chat"));
                    record.Chat = JsonSerializer.SerializeToElement(history);
                }
                else
                {
                    record.Minutes = response.GetProperty("minutes").Clone();
                    record.MinutesStale = record.WantsMinutes = false;
                }
                // A committed write cannot be cancelled. Do not offer Stop
                // while the Rust writer is replacing the library index.
                job.Phase = AssistantPhase.Saving;
                Changed?.Invoke(id, chat);
            });
            job.Phase = AssistantPhase.Ready;
        }
        catch (Exception) when (token.IsCancellationRequested || !Current()) { return; }
        catch (Exception ex)
        {
            job.Error = ex.Message;
            job.Phase = AssistantPhase.Failed;
        }
        finally
        {
            job.Elapsed.Stop();
            job.Summary = null;
            job.Cancellation = null;
            if (Current()) Changed?.Invoke(id, chat);
        }
    }

    public void Dispose()
    {
        disposed = true;
        Changed = null;
        foreach (var job in jobs.Values) job.Cancellation?.Cancel();
        jobs.Clear();
    }
}
