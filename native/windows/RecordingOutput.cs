using System.Diagnostics;
using System.Runtime.InteropServices;

namespace Zvukopis;

internal enum DiskState { Normal, Low, Stop, Failed }

internal static class RecordingSpace
{
    internal const long MiB = 1024 * 1024;

    // The Rust worker streams the waveform. Finalizing PCM still requires
    // space for AAC and a torn video may need a copy of the complete prefix.
    internal static DiskState Evaluate(long available, long seconds, long bytes, bool video)
    {
        var output = video ? bytes : checked(seconds * 24_000);
        var left = available - output;
        if (left <= 256 * MiB) return DiskState.Stop;
        return left <= 1024 * MiB ? DiskState.Low : DiskState.Normal;
    }

    internal static DiskState Check(string folder, bool video, long seconds = 0, long bytes = 0)
    {
        return Evaluate(Available(folder), seconds, bytes, video);
    }

    private static long Available(string path)
    {
        if (!GetDiskFreeSpaceExW(path, out var available, IntPtr.Zero, IntPtr.Zero))
            throw new IOException("Cannot check recording space.");
        return available;
    }

    [DllImport("kernel32.dll", ExactSpelling = true, CharSet = CharSet.Unicode)]
    private static extern bool GetDiskFreeSpaceExW(string path, out long available, nint total, nint free);
}

// ScreenRecorderLib accepts a seekable Stream. Owning that stream lets us
// checkpoint fragmented MP4 and PCM via the writer's own handle, even when
// the window is minimized or its dispatcher is busy.
internal sealed class RecordingOutput : Stream
{
    private readonly FileStream file;
    private readonly object gate = new();
    private readonly string folder;
    private readonly bool video;
    private readonly Stopwatch elapsed;
    private readonly Action<DiskState> notify;
    private readonly Timer timer;
    private DiskState state;
    private bool closed, dirty;

    internal RecordingOutput(string folder, bool video, Stopwatch elapsed, Action<DiskState> notify)
    {
        this.folder = folder;
        this.video = video;
        this.elapsed = elapsed;
        this.notify = notify;
        file = new FileStream(Path.Combine(folder, video ? "meeting.mp4" : "capture.pcm"),
            FileMode.CreateNew, FileAccess.ReadWrite, FileShare.Read, 64 * 1024);
        timer = new Timer(_ => Checkpoint(), null, 3000, 3000);
    }

    internal DiskState State { get { lock (gate) return state; } }

    // Called only after a failed start in this process. Refuse to discard
    // even a partial media file or any directory with unknown contents.
    internal static bool RemoveEmptySession(string folder)
    {
        try
        {
            if (!Guid.TryParseExact(Path.GetFileName(folder), "D", out _)) return false;
            using (File.Open(Path.Combine(folder, "writer.lock"), FileMode.Open, FileAccess.Write, FileShare.None))
            {
                var files = new DirectoryInfo(folder).GetFileSystemInfos();
                foreach (var item in files)
                {
                    if (item is not FileInfo f || (f.Attributes & FileAttributes.ReparsePoint) != 0) return false;
                    if (f.Name is "writer.lock" or "pending.json") continue;
                    if (f.Name is ("silent.video" or "microphone.ms") && f.Length <= 16) continue;
                    if (f.Name is not ("capture.pcm" or "meeting.mp4") || f.Length != 0) return false;
                }
                File.Delete(Path.Combine(folder, "capture.pcm"));
                File.Delete(Path.Combine(folder, "meeting.mp4"));
                File.Delete(Path.Combine(folder, "silent.video"));
                File.Delete(Path.Combine(folder, "microphone.ms"));
                File.Delete(Path.Combine(folder, "pending.json"));
            }
            File.Delete(Path.Combine(folder, "writer.lock"));
            Directory.Delete(folder);
            return true;
        }
        catch (IOException) { return false; }
        catch (UnauthorizedAccessException) { return false; }
    }

    private void Report(DiskState next)
    {
        if (state == next || state == DiskState.Failed ||
            (state == DiskState.Stop && next != DiskState.Failed)) return;
        state = next;
        notify(next);
    }

    internal void Checkpoint()
    {
        lock (gate)
        {
            if (closed || state == DiskState.Failed) return;
            try
            {
                if (dirty) { file.Flush(flushToDisk: true); dirty = false; }
                var seconds = (long)Math.Ceiling(elapsed.Elapsed.TotalSeconds);
                Report(RecordingSpace.Check(folder, video, seconds, file.Length));
            }
            catch (Exception) { Report(DiskState.Failed); }
        }
    }

    // Managed stream callbacks originate on native Media Foundation threads.
    // A write error must stop the session without unwinding through native code.
    private T Access<T>(Func<FileStream, T> action, T failure)
    {
        lock (gate)
        {
            if (closed || state == DiskState.Failed) return failure;
            try { return action(file); }
            catch (Exception) { Report(DiskState.Failed); return failure; }
        }
    }

    public override bool CanSeek => true;
    public override bool CanRead => true;
    public override bool CanWrite => true;
    public override long Length => Access(f => f.Length, 0L);
    public override long Position { get => Access(f => f.Position, 0L); set => Seek(value, SeekOrigin.Begin); }
    public override long Seek(long offset, SeekOrigin origin) => Access(f => f.Seek(offset, origin), -1L);
    public override int Read(byte[] buffer, int offset, int count) => Access(f => f.Read(buffer, offset, count), 0);
    public override void Flush() => Access(f => { f.Flush(); return true; }, false);
    public override void SetLength(long value) => Access(f => { f.SetLength(value); return dirty = true; }, false);
    public override void Write(byte[] buffer, int offset, int count) =>
        Access(f => { f.Write(buffer, offset, count); return dirty = true; }, false);

    protected override void Dispose(bool disposing)
    {
        if (disposing)
        {
            lock (gate)
            {
                if (closed) return;
                closed = true;
                timer.Dispose();
                try { file.Flush(flushToDisk: true); }
                catch (Exception) { Report(DiskState.Failed); }
                try { file.Dispose(); }
                catch (Exception) { Report(DiskState.Failed); }
            }
        }
        base.Dispose(disposing);
    }
}

internal readonly record struct MeetingProcessing(bool Transcribe, bool Diarize)
{
    internal static MeetingProcessing Resolve(bool hasSound, bool speechInstalled,
        bool voicesInstalled, bool transcribe, bool voices)
    {
        bool enabled = hasSound && speechInstalled && transcribe;
        return new(enabled, enabled && voicesInstalled && voices);
    }
}

// Track the outage across unsuccessful reopen attempts. An endpoint that
// changes ID without a gap (USB unplug) still needs one visible notification.
internal enum InputState { Stable, Lost, Waiting, Switched, Restored, Disable, Stop }
internal sealed class InputMonitor(string initialId)
{
    private string current = initialId;
    private long? lostAt;

    internal InputState Update(string? active, long milliseconds, bool optional = false)
    {
        if (string.IsNullOrEmpty(active))
        {
            if (lostAt == null) { lostAt = milliseconds; return InputState.Lost; }
            if (milliseconds - lostAt.Value < 10_000) return InputState.Waiting;
            return optional ? InputState.Disable : InputState.Stop;
        }
        var result = active != current ? InputState.Switched :
            lostAt.HasValue ? InputState.Restored : InputState.Stable;
        lostAt = null;
        current = active;
        return result;
    }
}
