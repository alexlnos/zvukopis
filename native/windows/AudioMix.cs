using NAudio.CoreAudioApi;
using NAudio.Wave;
using NAudio.Wave.SampleProviders;
using System.Diagnostics;

namespace Zvukopis;

// A shared output clock drains both WASAPI queues. A silent desktop may
// legitimately produce no loopback callbacks; it must not stall the microphone.
internal sealed class AudioMix : IDisposable
{
    private sealed class Input : IDisposable
    {
        private readonly WasapiCapture device;
        private readonly BufferedWaveProvider buffer;
        private bool suppressed, discardNext;
        internal ISampleProvider Samples { get; private set; }
        internal readonly string Id;
        internal volatile bool Stopped, Denied;

        internal Input(bool loopback, MMDevice endpoint, bool suppress = false)
        {
            suppressed = suppress;
            Id = endpoint.ID;
            device = loopback ? new WasapiLoopbackCapture(endpoint) : new WasapiCapture(endpoint);
            try
            {
                buffer = new BufferedWaveProvider(device.WaveFormat) { BufferDuration = TimeSpan.FromSeconds(2),
                    DiscardOnBufferOverflow = true, ReadFully = true };
                Samples = Reader();
                device.DataAvailable += (_, e) =>
                {
                    lock (buffer)
                    {
                        if (suppressed || e.BytesRecorded == 0) return;
                        if (discardNext) { discardNext = false; return; }
                        buffer.AddSamples(e.Buffer, 0, e.BytesRecorded);
                    }
                };
                device.RecordingStopped += (_, e) =>
                {
                    Denied = e.Exception?.HResult == unchecked((int)0x80070005);
                    Stopped = true;
                };
                device.StartRecording();
            }
            catch { Dispose(); throw; }
        }

        private ISampleProvider Reader()
        {
            ISampleProvider mono = buffer.ToSampleProvider();
            if (mono.WaveFormat.Channels == 2) mono = mono.ToMono();
            if (mono.WaveFormat.Channels != 1) throw new InvalidOperationException("Unsupported audio layout");
            return new WdlResamplingSampleProvider(mono, 48000);
        }

        internal void Suppress(bool value)
        {
            lock (buffer)
            {
                if (suppressed == value) return;
                suppressed = value;
                buffer.ClearBuffer();
                if (!suppressed)
                {
                    // Drop resampler history and the first WASAPI packet,
                    // which can straddle the end of the muted interval.
                    Samples = Reader();
                    discardNext = true;
                }
            }
        }

        public void Dispose()
        {
            try { device.Dispose(); }
            catch (Exception) { /* A disconnected device may already have invalidated its client. */ }
        }
    }

    private Input? mic, system;
    private readonly RecordingOutput? output;
    private readonly Action<float,float> levels;
    private readonly Action failed;
    private readonly float[] a = new float[960], b = new float[960];
    private readonly byte[] pcm = new byte[3840];
    private readonly object gate = new();
    private readonly Timer timer;
    private readonly Stopwatch clock = new();
    private long blocks;
    private bool closed, paused;
    private bool muted;
    internal bool Muted
    {
        set { lock (gate) { muted = value; mic?.Suppress(muted || paused); } }
    }
    internal bool Paused
    {
        set
        {
            lock (gate)
            {
                paused = value;
                if (paused) clock.Stop(); else clock.Start();
                mic?.Suppress(muted || paused);
                system?.Suppress(paused);
            }
        }
    }

    internal AudioMix(RecordingOutput? output, MMDevice? microphone, MMDevice? loopback,
        Action<float,float> onLevels, Action error, bool startPaused = false)
    {
        this.output = output;
        levels = onLevels;
        failed = error;
        try
        {
            paused = startPaused;
            if (microphone != null) mic = new Input(false, microphone, paused);
            if (loopback != null) system = new Input(true, loopback, paused);
            if (!paused) clock.Start();
            timer = new Timer(Tick, null, 40, 20);
        }
        catch { mic?.Dispose(); system?.Dispose(); throw; }
    }

    // Stop listening after an unrecoverable input loss. Preserve the mix
    // clock and any loopback samples until the meeting itself ends.
    internal void ReleaseMicrophone()
    {
        Input? old;
        lock (gate) { muted = true; old = mic; mic = null; }
        old?.Dispose();
    }

    // Only the UI calls this method, and only for sources enabled by the
    // user. The mix timer continues to write silence while a device opens.
    // Never substitute a different endpoint after access was revoked.
    internal string? FollowDefault(bool loopback, MMDevice? endpoint)
    {
        var old = loopback ? system : mic;
        if (old?.Denied == true) throw new UnauthorizedAccessException();
        if (old != null && !old.Stopped && old.Id == endpoint?.ID) return old.Id;
        lock (gate)
        {
            if (loopback) system = null; else mic = null;
        }
        old?.Dispose();
        if (endpoint == null) return null;
        Input next;
        try { next = new Input(loopback, endpoint, paused || (!loopback && muted)); }
        catch (Exception e) when (e.HResult != unchecked((int)0x80070005)) { return null; }
        lock (gate)
        {
            next.Suppress(paused || (!loopback && muted));
            if (loopback) system = next; else mic = next;
        }
        return next.Id;
    }

    private void Tick(object? _)
    {
        lock (gate)
        {
            if (closed) return;
            try
            {
                if (paused) return;
                // The timer is a wake-up, not the audio clock. Preserve 48kHz
                // over long meetings even if timer callbacks coalesce.
                long target = clock.ElapsedMilliseconds / 20;
                if (target == blocks) return;
                if (target - blocks > 100) throw new IOException("Audio clock interrupted.");
                while (blocks < target)
                {
                    Array.Clear(a);
                    Array.Clear(b);
                    if (!muted) mic?.Samples.Read(a, 0, a.Length);
                    system?.Samples.Read(b, 0, b.Length);
                    float left = 0, right = 0;
                    for (int i = 0; i < a.Length; i++)
                    {
                        left = Math.Max(left, Math.Abs(a[i]));
                        right = Math.Max(right, Math.Abs(b[i]));
                        var sample = (short)(Math.Clamp(a[i] + b[i], -1f, 1f) * 32767);
                        pcm[4*i] = pcm[4*i+2] = (byte)sample;
                        pcm[4*i+1] = pcm[4*i+3] = (byte)(sample >> 8);
                    }
                    output?.Write(pcm, 0, pcm.Length);
                    if (++blocks == target) levels(left, right);
                }
            }
            catch (Exception) { timer.Change(Timeout.Infinite, Timeout.Infinite); failed(); }
        }
    }

    public void Dispose()
    {
        lock (gate) { if (closed) return; closed = true; timer.Dispose(); }
        mic?.Dispose();
        system?.Dispose();
    }
}
