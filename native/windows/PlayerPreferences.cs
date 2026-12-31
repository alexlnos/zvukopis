using Microsoft.Windows.AppNotifications;
using Microsoft.Windows.AppNotifications.Builder;
using System.Globalization;
using Windows.Media.Core;
using Windows.Media.Playback;

namespace Zvukopis;

internal static class PlaybackSettings
{
    internal static readonly double[] Rates = [.5, .75, 1, 1.25, 1.5, 2];
    internal static string[] Labels => Rates.Select(rate =>
        rate.ToString("0.##", CultureInfo.GetCultureInfo(Ui.English ? "en-US" : "ru-RU")) + "×").ToArray();
    internal static int Selected => Array.IndexOf(Rates, Ui.Settings.speed) is int index && index >= 0 ? index : 2;
}

// Native timed text stays with the video in full-window mode and follows the
// actual playback clock on seek, pause, speed changes and returning to a clip.
internal sealed class VideoCaptions : IDisposable
{
    private const string TrackId = "zvukopis.transcript";
    private readonly TimedMetadataTrack track = new(TrackId, "", TimedMetadataKind.Caption);
    private readonly List<TimedTextCue> cues = new();
    private Transcript? transcript;
    private volatile bool enabled;
    internal MediaPlaybackItem Item { get; }

    internal VideoCaptions(MediaSource source, Transcript transcript)
    {
        enabled = Ui.Settings.captions;
        Update(transcript);
        source.ExternalTimedMetadataTracks.Add(track);
        Item = new MediaPlaybackItem(source);
        Item.TimedMetadataTracksChanged += TracksChanged;
        Apply();
        Ui.SettingsChanged += SettingsChanged;
    }

    internal void Update(Transcript content)
    {
        if (transcript == content) return;
        transcript = content;
        foreach (var cue in cues) track.RemoveCue(cue);
        cues.Clear();
        foreach (var phrase in content.Phrases)
        {
            if (phrase.Start < 0 || phrase.End <= phrase.Start || string.IsNullOrWhiteSpace(phrase.Text)) continue;
            var cue = new TimedTextCue { Id = phrase.Id.ToString(), StartTime = TimeSpan.FromSeconds(phrase.Start),
                Duration = TimeSpan.FromSeconds(phrase.End - phrase.Start) };
            cue.Lines.Add(new TimedTextLine { Text = phrase.Text });
            track.AddCue(cue);
            cues.Add(cue);
        }
    }

    private void SettingsChanged()
    {
        enabled = Ui.Settings.captions;
        Apply();
    }
    private void TracksChanged(MediaPlaybackItem sender, Windows.Foundation.Collections.IVectorChangedEventArgs args) => Apply();
    private void Apply()
    {
        try
        {
            var list = Item.TimedMetadataTracks;
            for (int i = 0; i < list.Count; i++)
                if (list[i].Id == TrackId)
                    list.SetPresentationMode((uint)i, enabled ? TimedMetadataTrackPresentationMode.PlatformPresented :
                        TimedMetadataTrackPresentationMode.Disabled);
        }
        catch (Exception) { App.Trace("caption-track-unavailable"); }
    }

    public void Dispose()
    {
        Ui.SettingsChanged -= SettingsChanged;
        Item.TimedMetadataTracksChanged -= TracksChanged;
    }
}

internal static class CompletionAlerts
{
    private static bool registered;

    private static void Activate(AppNotificationManager sender, AppNotificationActivatedEventArgs args)
    {
        App.RootWindow?.DispatcherQueue.TryEnqueue(() => App.RootWindow?.RestoreWindow());
    }

    internal static bool Register()
    {
        try
        {
            var manager = AppNotificationManager.Default;
            if (!registered)
            {
                manager.NotificationInvoked += Activate;
                try { manager.Register(); }
                catch { manager.NotificationInvoked -= Activate; throw; }
                registered = true;
            }
            var enabled = manager.Setting == AppNotificationSetting.Enabled;
            App.Trace(enabled ? "notifications-enabled" : "notifications-disabled");
            return enabled;
        }
        catch (Exception) { App.Trace("notifications-unavailable"); return false; }
    }

    internal static void Show(string label)
    {
        if (!Ui.Settings.notifications || !Register()) return;
        try
        {
            // No file names, participant names or transcript fragments on the lock screen.
            var builder = new AppNotificationBuilder().AddText(Ui.T("Звукопись")).AddText(Ui.T(label));
            if (PlaybackGuard.Active) builder.MuteAudio();
            var notice = builder.BuildNotification();
            AppNotificationManager.Default.Show(notice);
            App.Trace(notice.Id == 0 ? "notification-rejected" : "notification-accepted");
            if (notice.Id != 0 && !string.IsNullOrEmpty(Environment.GetEnvironmentVariable("ZVUKOPIS_TRACE")))
                _ = VerifyDelivery(notice.Id);
        }
        catch (Exception) { App.Trace("notify-failed"); }
    }

    private static async Task VerifyDelivery(uint id)
    {
        try
        {
            // In a diagnostic run check only this app's own notification ID.
            // Never log a notification body, a file path or the meeting title.
            for (int attempt = 0; attempt < 4 && registered; attempt++)
            {
                await Task.Delay(500);
                if (!registered) return;
                var own = await AppNotificationManager.Default.GetAllAsync();
                if (own.Any(n => n.Id == id)) { App.Trace("notification-in-center"); return; }
            }
            App.Trace("notification-unconfirmed");
        }
        catch (Exception) { App.Trace("notification-query-unavailable"); }
    }

    internal static void Unregister()
    {
        if (!registered) return;
        registered = false;
        try
        {
            AppNotificationManager.Default.NotificationInvoked -= Activate;
            AppNotificationManager.Default.Unregister();
        }
        catch (Exception) { App.Trace("notification-cleanup"); }
    }
}
