using System.Collections.Concurrent;

namespace Zvukopis;

internal sealed class RecognitionQueue : IDisposable
{
    private sealed class Item(Recording record)
    {
        internal readonly Recording Record = record;
        internal readonly CancellationTokenSource Cancellation = new();
        internal readonly TaskCompletionSource Stopped = new(TaskCreationOptions.RunContinuationsAsynchronously);
        internal bool Started, Cancelling, Committing;
    }

    private readonly Func<Guid, ProcessedFile?, string?, Task> completed;
    private readonly Func<Recording, CancellationToken, Task<ProcessedFile>> process;
    private readonly BlockingCollection<Item> jobs = new();
    private readonly CancellationTokenSource shutdown = new();
    private readonly Dictionary<Guid, Item> scheduled = new();
    private readonly Task worker;
    private bool disposed;

    internal RecognitionQueue(CoreLibrary library, Func<Guid, ProcessedFile?, string?, Task> completed,
        Func<Recording, CancellationToken, Task<ProcessedFile>>? process = null)
    {
        this.completed = completed;
        this.process = process ?? library.ProcessFileAsync;
        worker = Task.Run(Run);
    }

    internal void Enqueue(Recording record)
    {
        lock (scheduled)
        {
            if (disposed || scheduled.ContainsKey(record.Id)) return;
            var item = new Item(record);
            scheduled.Add(record.Id, item);
            jobs.Add(item);
        }
    }

    // Reserve the ID until the caller has committed "Отменено". This also
    // prevents a concurrent ResumeJobs from resubmitting the old snapshot.
    internal async Task<bool> CancelAsync(Guid id, Func<Task> persist)
    {
        Item item;
        lock (scheduled)
        {
            if (disposed || !scheduled.TryGetValue(id, out var active) || active.Cancelling || active.Committing)
                return false;
            item = active;
            item.Cancelling = true;
            if (!item.Started) item.Stopped.TrySetResult();
            else item.Cancellation.Cancel();
        }
        try
        {
            await item.Stopped.Task;
            if (disposed) return false;
            await persist();
            return true;
        }
        finally
        {
            lock (scheduled) scheduled.Remove(id);
        }
    }

    private async Task Run()
    {
        try
        {
            foreach (var item in jobs.GetConsumingEnumerable(shutdown.Token))
            {
                var record = item.Record;
                try
                {
                    lock (scheduled)
                    {
                        if (disposed || item.Cancelling) continue;
                        item.Started = true;
                    }
                    ProcessedFile? result = null;
                    string? error = null;
                    try { result = await process(record, item.Cancellation.Token).ConfigureAwait(false); }
                    catch (Exception exception) { error = exception.Message; }
                    lock (scheduled)
                    {
                        if (disposed || item.Cancelling) continue;
                        item.Committing = true;
                    }
                    await completed(record.Id, result, error).WaitAsync(shutdown.Token).ConfigureAwait(false);
                }
                finally
                {
                    lock (scheduled)
                    {
                        // A queued cancellation may have been followed by a
                        // retry with the same ID before this item was drained.
                        if (!item.Cancelling) scheduled.Remove(record.Id);
                        item.Cancellation.Dispose();
                        item.Stopped.TrySetResult();
                    }
                }
            }
        }
        catch (OperationCanceledException) when (shutdown.IsCancellationRequested) { }
    }

    public void Dispose()
    {
        lock (scheduled)
        {
            if (disposed) return;
            disposed = true;
            foreach (var item in scheduled.Values)
            {
                if (item.Started && !item.Committing && !item.Cancelling) item.Cancellation.Cancel();
                if (!item.Started) item.Stopped.TrySetResult();
            }
        }
        shutdown.Cancel();
        jobs.CompleteAdding();
        _ = worker.ContinueWith(_ =>
        {
            while (jobs.TryTake(out var pending)) pending.Cancellation.Dispose();
            jobs.Dispose();
            shutdown.Dispose();
        }, TaskScheduler.Default);
    }
}
