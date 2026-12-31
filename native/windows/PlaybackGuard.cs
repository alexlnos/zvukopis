namespace Zvukopis;

// Process-wide capture state. All transitions and subscriptions are owned
// by the WinUI dispatcher, including detached editors and transient players.
internal static class PlaybackGuard
{
    private static readonly HashSet<Action<bool>> listeners = [];
    internal static bool Active { get; private set; }

    internal static IDisposable Subscribe(Action<bool> apply)
    {
        if (Active) apply(true);
        listeners.Add(apply);
        return new Subscription(apply);
    }

    internal static void SetRecording(bool active)
    {
        if (active == Active) return;
        Active = active;
        List<Exception>? errors = null;
        foreach (var apply in listeners.ToArray())
        {
            try { apply(active); }
            catch (Exception error) { (errors ??= []).Add(error); }
        }
        // Never start system loopback if even one player could still output
        // audio. MeetingCapture disposes its sources on a failed start.
        if (active && errors != null) throw new AggregateException(errors);
    }

    private sealed class Subscription(Action<bool> apply) : IDisposable
    {
        public void Dispose() => listeners.Remove(apply);
    }
}
