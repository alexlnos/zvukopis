using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Windows.Media.Core;
using Windows.Media.Playback;
using Windows.Storage;
using static Zvukopis.Ui;

namespace Zvukopis;

internal readonly record struct PlaybackPoint(TimeSpan Position, int Speed, double Volume, bool Muted, bool Playing)
{
    internal static PlaybackPoint Start => new(TimeSpan.Zero, PlaybackSettings.Selected, 1, false, false);
    private static double[] Rates => PlaybackSettings.Rates;

    internal static PlaybackPoint Read(MediaPlayer? player, int? speed = null)
    {
        if (player == null) return Start;
        var session = player.PlaybackSession;
        var index = speed ?? Array.IndexOf(Rates, session.PlaybackRate);
        return new PlaybackPoint(session.Position, index >= 0 && index < Rates.Length ? index : PlaybackSettings.Selected,
            player.Volume, player.IsMuted, session.PlaybackState == MediaPlaybackState.Playing);
    }

    internal bool Restore(MediaPlayer player)
    {
        if (PlaybackGuard.Active) return false;
        var session = player.PlaybackSession;
        if (session.PlaybackState is MediaPlaybackState.None or MediaPlaybackState.Opening ||
            (Position > TimeSpan.Zero && !session.CanSeek)) return false;
        player.Volume = Volume;
        player.IsMuted = Muted;
        if (Position > TimeSpan.Zero) session.Position = Position;
        try
        {
            if (session.PlaybackRate != Rates[Speed]) session.PlaybackRate = Rates[Speed];
        }
        catch (Exception) { App.Trace("playback-rate-unavailable"); }
        if (Playing) player.Play();
        return true;
    }
}

internal static class MediaExport
{
    internal static async Task SaveAsync(Window owner, CoreLibrary library, Recording record)
    {
        // The Windows App SDK picker returns a path without opening or
        // truncating it. Validate the target before copying any data.
        var extension = Path.GetExtension(library.MediaPath(record));
        var invalid = Path.GetInvalidFileNameChars();
        string name = new string(record.Title.Select(c => invalid.Contains(c) ? '_' : c).ToArray()).Trim(' ', '.');
        var picker = new Microsoft.Windows.Storage.Pickers.FileSavePicker(owner.AppWindow.Id)
        {
            SuggestedFileName = name.Length > 0 ? name : T("Запись")
        };
        picker.FileTypeChoices.Add(extension.TrimStart('.').ToUpperInvariant(), new List<string> { extension });
        await library.SelectAndSaveCopyAsync(record.Id, async () => (await picker.PickSaveFileAsync())?.Path);
    }
}

public sealed partial class LibraryPage
{
    private PlaybackPoint InitialPlayback(Recording record, PlaybackPoint? start = null)
    {
        var point = start ?? App.RootWindow?.PositionOf(record.Id) ?? PlaybackPoint.Start;
        var line = record.SearchHit(query);
        return line == null ? point : point with { Position = TimeSpan.FromSeconds(line.Start) };
    }

    private async Task Preview(Recording record, bool fileDetails, bool fromQueue = false)
    {
        if (PlaybackGuard.Active) throw new InvalidOperationException(T("На время записи системного звука воспроизведение приостановлено."));
        if (App.RootWindow is not { } main || record.Media == null) return;
        var playlist = fileDetails ? new List<Recording> { record } :
            Cards.Select(c => c.Record).Where(r => r.Media != null && r.Status == "Готово").ToList();
        var index = playlist.FindIndex(r => r.Id == record.Id);
        if (index < 0) { playlist = [record]; index = 0; }
        var width = Math.Clamp(XamlRoot.Size.Width - 144, 300, 720);
        var video = new MediaPlayerElement { AreTransportControlsEnabled = true, AutoPlay = false };
        var title = new TextBlock { FontSize = 18, TextTrimming = TextTrimming.CharacterEllipsis };
        var details = new TextBlock { TextWrapping = TextWrapping.Wrap };
        var previous = new Button { Content = "‹  " + T("Предыдущая запись") };
        var next = new Button { Content = T("Следующая запись") + "  ›" };
        var counter = new TextBlock { VerticalAlignment = VerticalAlignment.Center };
        var toolbar = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 12,
            Visibility = !fileDetails && playlist.Count > 1 ? Visibility.Visible : Visibility.Collapsed,
            Children = { previous, counter, next } };
        var lines = new ListView { IsItemClickEnabled = true, SelectionMode = ListViewSelectionMode.Single };
        var search = new TextBox { PlaceholderText = T("Найти в расшифровке"), Text = query.Trim() };
        var content = new StackPanel { Width = width, Spacing = 10,
            Children = { toolbar, title, video, details, search, lines } };
        var dialog = new ContentDialog { XamlRoot = XamlRoot, Title = T(fileDetails ? "Файл встречи" : "Быстрый просмотр"),
            Content = new ScrollViewer { Content = content, MaxHeight = Math.Max(190, XamlRoot.Size.Height - 192),
                HorizontalScrollBarVisibility = ScrollBarVisibility.Disabled, VerticalScrollBarVisibility = ScrollBarVisibility.Auto },
            PrimaryButtonText = T(fileDetails ? "Сохранить MP4…" : "Открыть редактор"),
            SecondaryButtonText = T(fileDetails ? "Показать в проводнике" : "В новом окне"),
            CloseButtonText = T("Закрыть") };
        dialog.Resources["ContentDialogMaxWidth"] = 800d;
        MediaSource? source = null;
        VideoCaptions? captions = null;
        StorageFile? file = null;
        var timer = new DispatcherTimer { Interval = TimeSpan.FromMilliseconds(100) };
        bool restored = false, closed = false;
        var point = PlaybackPoint.Start;
        List<Phrase> matches = [];
        void Filter()
        {
            var text = search.Text.Trim();
            matches = record.Transcript.Phrases.Where(p => text.Length == 0 ||
                p.Text.Contains(text, StringComparison.CurrentCultureIgnoreCase)).ToList();
            lines.ItemsSource = matches.Select(p => $"{PhraseRow.Clock(p.Start)}   {(text.Length == 0 ? p.Text : p.Excerpt(text))}").ToList();
        }
        lines.ItemClick += (_, args) =>
        {
            var selected = lines.Items.IndexOf(args.ClickedItem);
            if (PlaybackGuard.Active || selected < 0 || selected >= matches.Count || video.MediaPlayer is not { } player) return;
            point = point with { Position = TimeSpan.FromSeconds(matches[selected].Start), Playing = true };
            if (restored) { player.PlaybackSession.Position = point.Position; player.Play(); }
        };
        search.TextChanged += (_, _) => Filter();
        timer.Tick += (_, _) =>
        {
            if (video.MediaPlayer is not { } player || !point.Restore(player)) return;
            restored = true;
            timer.Stop();
        };
        void Unload(bool stop)
        {
            timer.Stop();
            if (source == null) return;
            if (restored) point = PlaybackPoint.Read(video.MediaPlayer);
            restored = false;
            video.MediaPlayer?.Pause();
            video.Source = null;
            captions?.Dispose();
            captions = null;
            source.Dispose();
            source = null;
            if (stop) point = point with { Playing = false };
            main.PreviewEnded(record.Id, point);
        }
        async Task Load(int at)
        {
            previous.IsEnabled = next.IsEnabled = dialog.IsPrimaryButtonEnabled = dialog.IsSecondaryButtonEnabled = false;
            Unload(true);
            index = at;
            record = playlist[index];
            var media = record.Media!;
            title.Text = record.Title;
            counter.Text = $"{index + 1} / {playlist.Count}";
            video.Height = media.Video ? Math.Clamp(XamlRoot.Size.Height - 470, 144, width * 9 / 16) : 114;
            lines.Height = Math.Clamp(XamlRoot.Size.Height - video.Height - 425, 84, 200);
            search.Visibility = lines.Visibility = !fileDetails && record.Transcript.Phrases.Count > 0
                ? Visibility.Visible : Visibility.Collapsed;
            Filter();
            details.Text = "";
            try
            {
                var path = library.MediaPath(record);
                file = await StorageFile.GetFileFromPathAsync(path);
                if (closed || disposed || PlaybackGuard.Active || (fromQueue && !CanPresentQueueResult("all"))) return;
                details.Text = $"{Path.GetExtension(path).TrimStart('.').ToUpperInvariant()}  ·  {PhraseRow.Clock(media.Duration)}" +
                    $"  ·  {new FileInfo(path).Length / 1048576d:N1} {T("МиБ")}";
                point = InitialPlayback(record, main.PauseForPreview(record.Id));
                if (fromQueue) point = point with { Playing = false };
                if (search.Text.Length > 0 && matches.Count > 0)
                    point = point with { Position = TimeSpan.FromSeconds(matches[0].Start) };
                source = MediaSource.CreateFromStorageFile(file);
                captions = media.Video ? new VideoCaptions(source, record.Transcript) : null;
                video.Source = captions != null ? captions.Item : source;
                timer.Start();
                dialog.IsPrimaryButtonEnabled = dialog.IsSecondaryButtonEnabled = true;
            }
            catch (Exception)
            {
                if (!closed) details.Text = T("Для этой записи нет доступной копии.");
            }
            if (!closed) previous.IsEnabled = next.IsEnabled = playlist.Count > 1;
        }
        // Stay within the filtered playlist and wrap at either end, like the
        // Mac and GTK previews. The controls remain disabled while loading.
        previous.Click += async (_, _) => await Load((index + playlist.Count - 1) % playlist.Count);
        next.Click += async (_, _) => await Load((index + 1) % playlist.Count);
        using var guard = PlaybackGuard.Subscribe(blocked =>
        {
            if (!blocked) return;
            closed = true;
            Unload(true);
            dialog.Hide();
        });
        var result = ContentDialogResult.None;
        try
        {
            await Load(index);
            if (closed || disposed || (fromQueue && !CanPresentQueueResult("all"))) return;
            fromQueue = false;
            result = await dialog.ShowAsync();
        }
        finally
        {
            closed = true;
            Unload(fileDetails || result == ContentDialogResult.None);
        }
        if (disposed || result == ContentDialogResult.None || file == null) return;
        if (!fileDetails) main.OpenEditor(record.Id, result == ContentDialogResult.Secondary, point);
        else if (result == ContentDialogResult.Primary) await MediaExport.SaveAsync(main, library, record);
        else
        {
            var options = new Windows.System.FolderLauncherOptions();
            options.ItemsToSelect.Add(file);
            var folder = await StorageFolder.GetFolderFromPathAsync(Path.GetDirectoryName(file.Path)!);
            await Windows.System.Launcher.LaunchFolderAsync(folder, options);
        }
    }
}
