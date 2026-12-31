using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Controls.Primitives;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Shapes;
using System.Collections.ObjectModel;
using System.Text;
using Windows.Media.Core;
using Windows.Media.Playback;
using Windows.Storage;
using Windows.Storage.Pickers;

namespace Zvukopis;

public sealed partial class EditorPage : Page
{
    private readonly CoreLibrary library;
    private readonly Guid id;
    private readonly ObservableCollection<PhraseRow> rows = new();
    private readonly EditHistory history;
    private MediaSource? source;
    private VideoCaptions? videoCaptions;
    private bool minutesOffered;
    private bool disposed;
    private readonly DispatcherTimer clock = new() { Interval = TimeSpan.FromMilliseconds(200) };
    private readonly List<int> matches = new();
    private int current = -1;
    private bool refreshing, updatingSeek;
    private readonly long fullWindowCallback;
    private byte[] peaks = [];
    private readonly Window? owner;
    private PlaybackPoint? pendingPosition;
    private readonly IDisposable playbackGuard;
    internal Guid RecordingId => id;

    internal EditorPage(Guid id, CoreLibrary library, PlaybackPoint position, Window? owner = null, EditHistory? edits = null)
    {
        this.id = id;
        this.library = library;
        this.owner = owner;
        pendingPosition = position;
        history = edits ?? new EditHistory(library, id);
        if (owner != null) history.Applied += RefreshDetached;
        InitializeComponent();
        SizeChanged += (_, args) =>
        {
            var compact = args.NewSize.Width < 900;
            TranscriptHeading.FontSize = compact ? 16 : 20;
            StatusText.MaxLines = compact ? 2 : 4;
            AnalyzeButton.Content = compact ? Ui.T("Спикеры") : Ui.T("Разделить по спикерам");
            LineTitle.FontSize = compact ? 14 : 18;
            LineTitle.TextWrapping = TextWrapping.Wrap;
            foreach (var button in Transport.Children.OfType<Button>())
                button.Padding = new Thickness(compact ? 7 : 11, 6, compact ? 7 : 11, 6);
        };
        library.Assistants.Changed += AssistantChanged;
        fullWindowCallback = Player.RegisterPropertyChangedCallback(MediaPlayerElement.IsFullWindowProperty,
            (element, _) =>
            {
                var media = (MediaPlayerElement)element;
                media.AreTransportControlsEnabled = media.IsFullWindow;
            });
        ApplyLabels();
        playbackGuard = PlaybackGuard.Subscribe(BlockPlayback);
        Follow.IsChecked = Ui.Settings.follow;
        Phrases.ItemsSource = rows;
        TitleText.Text = Record.Title;
        Speed.ItemsSource = PlaybackSettings.Labels;
        Speed.SelectedIndex = position.Speed;
        CaptionsButton.IsChecked = Ui.Settings.captions;
        Ui.SettingsChanged += UpdatePlaybackSettings;
        Phrases.PointerWheelChanged += (_, _) => Follow.IsChecked = false;
        RefreshRows();
        if (Record.Failure is { Length: > 0 } warning)
        {
            Notice.Text = warning;
            Notice.Visibility = Visibility.Visible;
        }
        UpdateAssistantStatus();
        Loaded += (_, _) => { LoadPlayer(); OfferMinutes(); };
        clock.Tick += Clock_Tick;
        Unloaded += (_, _) => ClosePlayer();
    }

    private void ApplyLabels()
    {
        static void Label(FrameworkElement control, string label)
        {
            ToolTipService.SetToolTip(control, Ui.T(label));
            AutomationProperties.SetName(control, Ui.T(label));
        }
        Label(TogglePlaybackButton, "Пуск или пауза");
        Label(BackButton, "К медиатеке");
        Label(SaveTitleButton, "Сохранить название");
        Label(ZoomOutButton, "Уменьшить масштаб");
        Label(ZoomInButton, "Увеличить масштаб");
        Label(Search, "Найти в расшифровке (Ctrl+F)");
        AutomationProperties.SetName(TitleText, Ui.T("Название записи"));
        AutomationProperties.SetName(ExportFormat, Ui.T("Формат экспорта"));
        AutomationProperties.SetName(Seek, Ui.T("Позиция воспроизведения"));
        AutomationProperties.SetName(PhraseText, Ui.T("Текст реплики"));
        AutomationProperties.SetName(Speed, Ui.T("Скорость воспроизведения"));
        Label(SoundToggleButton, "Включить или выключить звук");
        ToolTipService.SetToolTip(Follow, Ui.T("Следить за текущей репликой"));
        if (current < 0) LineTitle.Text = Ui.T("Реплика");
        else if (current < Record.Transcript.Phrases.Count)
        {
            var p = Record.Transcript.Phrases[current];
            LineTitle.Text = Timing(current, p.Start, p.End);
        }
        Label(VideoVolume, "Громкость");
        Label(FullWindow, "На весь экран");
        Label(CaptionsButton, "Субтитры в видео");
        Label(ClearRange, "Снять выделение");
        Label(Timeline, "Щёлкните край и двигайте стрелками по 50 мс. Ctrl выбирает отдельные реплики, Shift — диапазон.");
        Label(CenterCursor, "Вернуться к курсору");
        Label(Overview, "Перетащите рамку обзора или её границу");
        Label(TrackMenu, "Дорожки спикеров");
        FillRange.Content = Ui.T("Выбрать пропущенные");
        UnlockSpeaker.Content = Ui.T("Снять защиту назначения");
        RequestedTheme = Ui.Theme;
        Follow.Content = Ui.T("За текстом");
        ExportButton.Content = Ui.T("Экспорт");
        AnalyzeButton.Content = Ui.T("Разделить по спикерам");
        TranscribeButton.Content = Ui.T("Расшифровать");
        SavePhraseButton.Content = Ui.T("Сохранить реплику");
        SpeakerChoice.Header = Ui.T("Кто говорит");
        SpeakerText.Header = Ui.T("Имя спикера");
        Search.PlaceholderText = Ui.T("Найти в расшифровке");
        MoreButton.Content = Ui.T("Действия");
        TranscriptHeading.Text = Ui.T("Расшифровка");

        MediaError.Text = Ui.T("Файл записи недоступен. Проверьте исходный файл или повторите импорт.");
        TitleText.PlaceholderText = Ui.T("Название записи");
        RewindButton.Content = Ui.T("−5 с");
        ForwardButton.Content = Ui.T("+5 с");
        PlayPhraseButton.Content = Ui.T("С фразы");
        Label(RewindButton, "Назад на 5 секунд");
        Label(ForwardButton, "Вперёд на 5 секунд");
        Label(Previous, "Предыдущее совпадение");
        Label(Next, "Следующее совпадение");
        Label(UndoButton, "Отменить правку");
        Label(RedoButton, "Вернуть правку");
        SpeakerText.PlaceholderText = Ui.T("Имя для всех его реплик");
    }

    internal void ApplyAppearance()
    {
        if (disposed) return;
        RequestedTheme = Ui.Theme;
        ApplyLabels();
        Follow.IsChecked = Ui.Settings.follow;
        MediaTitle.Text = Ui.T(Record.Media?.Video == true ? "Видео" : "Аудиозапись");
        var speed = Speed.SelectedIndex;
        Speed.ItemsSource = PlaybackSettings.Labels;
        Speed.SelectedIndex = speed;
        // Refresh translated row metadata without replacing an unsaved draft.
        if (!IsEnabled) return;
        if (HasDraft() || selection != null || selectedEdge != null)
        {
            for (int i = 0; i < rows.Count; ++i) rows[i].UpdateMeta(Record.Transcript.Phrases[i], Record.Transcript);
        }
        else RefreshRows();
        UpdateAssistantStatus();
    }

    private async void OfferMinutes()
    {
        if (minutesOffered || disposed || Record is not { Status: "Готово", WantsMinutes: true, Minutes: null } ||
            rows.Count == 0 || library.Assistants.Active(id, false)) return;
        minutesOffered = true;
        try { await Assistant(false); }
        catch (OperationCanceledException) { }
        catch (Exception error) { ShowError(error); }
    }

    private void UpdatePlaybackSettings()
    {
        if (disposed) return;
        Speed.SelectedIndex = PlaybackSettings.Selected;
        CaptionsButton.IsChecked = Ui.Settings.captions;
        if (pendingPosition is { } point) pendingPosition = point with { Speed = PlaybackSettings.Selected };
    }

    private async void Captions_Click(object sender, RoutedEventArgs args)
    {
        var enabled = CaptionsButton.IsChecked == true;
        try { await Ui.SavePreferences(settings => settings with { captions = enabled }); }
        catch (Exception error) { UpdatePlaybackSettings(); ShowError(error); }
    }

    private void RefreshDetached()
    {
        if (disposed || owner == null) return;
        owner.Title = Record.Title;
        App.RootWindow?.RefreshEditorChanges();
    }

    private PlaybackPoint CurrentPosition => pendingPosition ??
        PlaybackPoint.Read(Player.MediaPlayer, Speed.SelectedIndex);

    private void BlockPlayback(bool blocked)
    {
        if (disposed) return;
        foreach (var control in Transport.Children.Concat(VideoTools.Children).OfType<Control>())
            control.IsEnabled = !blocked;
        Seek.IsEnabled = !blocked;
        if (source == null) return;
        if (blocked)
        {
            StopSample();
            pendingPosition = CurrentPosition with { Playing = false };
            if (Player.MediaPlayer is { } player)
            {
                player.IsMuted = true;
                player.Pause();
            }
            Player.IsFullWindow = false;
            // Detaching the source also blocks Play from hardware keys and
            // Windows' transport controls, independent of the app's buttons.
            Player.Source = null;
            MediaError.Text = Ui.T("На время записи системного звука воспроизведение приостановлено.");
            MediaError.Visibility = Visibility.Visible;
        }
        else
        {
            if (pendingPosition is { } p) pendingPosition = p with { Playing = false };
            Player.Source = videoCaptions != null ? videoCaptions.Item : source;
            MediaError.Visibility = Visibility.Collapsed;
        }
    }

    internal PlaybackPoint PauseForPreview()
    {
        var point = CurrentPosition;
        Player.MediaPlayer?.Pause();
        if (pendingPosition != null) pendingPosition = point with { Playing = false };
        return point;
    }

    internal void ReturnFromPreview(PlaybackPoint point)
    {
        if (disposed) return;
        Speed.SelectedIndex = point.Speed;
        pendingPosition = point;
    }

    internal void RefreshTitle()
    {
        if (disposed) return;
        history.ForgetTitles();
        TitleText.Text = Record.Title;
        UndoButton.IsEnabled = history.CanUndo;
        RedoButton.IsEnabled = history.CanRedo;
        if (owner != null) owner.Title = Record.Title;
    }

    internal void ClosePlayer()
    {
        if (disposed) return;
        StopSample();
        playbackGuard.Dispose();
        disposed = true;
        Ui.SettingsChanged -= UpdatePlaybackSettings;
        library.Assistants.Changed -= AssistantChanged;
        history.Applied -= RefreshDetached;
        App.RootWindow?.Remember(id, CurrentPosition);
        clock.Stop();
        clock.Tick -= Clock_Tick;
        Player.UnregisterPropertyChangedCallback(MediaPlayerElement.IsFullWindowProperty, fullWindowCallback);
        // WinUI owns the implicit MediaPlayer. Its transport controls can still
        // receive playback callbacks while the page is being removed.
        Player.MediaPlayer?.Pause();
        videoCaptions?.Dispose();
        videoCaptions = null;
        Player.Source = null;
        source?.Dispose();
        source = null;
        App.Trace("editor-player-closed");
    }

    private Recording Record => library.Document.Recordings.Single(record => record.Id == id);

    private async void LoadPlayer()
    {
        try
        {
            var record = Record;
            if (record.Media == null)
            {
                Player.Visibility = Transport.Visibility = Visibility.Collapsed;
                MediaError.Visibility = Visibility.Visible;
                return;
            }
            var path = library.MediaPath(record);
            var video = record.Media?.Video == true;
            MediaTitle.Text = Ui.T(video ? "Видео" : "Аудиозапись");
            Player.Visibility = video ? Visibility.Visible : Visibility.Collapsed;
            if (!File.Exists(path))
            {
                Player.Visibility = Visibility.Collapsed;
                MediaError.Visibility = Visibility.Visible;
                Transport.Visibility = Visibility.Collapsed;
                return;
            }
            var file = await StorageFile.GetFileFromPathAsync(path);
            if (disposed) return;
            source = MediaSource.CreateFromStorageFile(file);
            if (video) videoCaptions = new VideoCaptions(source, record.Transcript);
            if (PlaybackGuard.Active) BlockPlayback(true);
            else Player.Source = videoCaptions != null ? videoCaptions.Item : source;
            App.Trace("editor-source-set");
            Seek.Maximum = Math.Max(.1, record.Media!.Duration);
            Elapsed.Text = "00:00";
            Duration.Text = PhraseRow.Clock(Seek.Maximum);
            Wave.Visibility = video ? Visibility.Collapsed : Visibility.Visible;
            AudioPanel.Visibility = Visibility.Visible;
            VideoTools.Visibility = video ? Visibility.Visible : Visibility.Collapsed;
            clock.Start();
            var wave = new FileInfo(System.IO.Path.Combine(System.IO.Path.GetDirectoryName(path)!, "wave.bin"));
            if (wave.Exists && wave.Length is > 0 and < 16000000)
            {
                try { peaks = await File.ReadAllBytesAsync(wave.FullName); }
                catch (IOException) { return; }
                if (disposed) return;
                if (!video) DrawWave();
                DrawTimeline();
            }
        }
        catch (Exception error)
        {
            if (disposed) return;
            Player.Visibility = Visibility.Collapsed;
            MediaError.Visibility = Visibility.Visible;
            ShowError(error);
        }
    }

    internal void RefreshMeeting(Guid changed)
    {
        if (disposed || changed != id || Record.Capture == null) return;
        Notice.Text = Record.Failure ?? "";
        Notice.Visibility = string.IsNullOrEmpty(Notice.Text) ? Visibility.Collapsed : Visibility.Visible;
        RefreshRows();
        if (IsLoaded) OfferMinutes();
    }

    private async void Transcribe_Click(object sender, RoutedEventArgs e)
    {
        if (!ReadyToLeave() || !TranscribeButton.IsEnabled) return;
        TranscribeButton.IsEnabled = false;
        try
        {
            if (App.RootWindow is not { } main) return;
            if (Record.Status == "В очереди") await main.CancelRecognition(id);
            else await main.ConfigureMeeting(Record, XamlRoot);
        }
        catch (Exception error)
        {
            TranscribeButton.IsEnabled = true;
            ShowError(error);
        }
        finally { if (!disposed) TranscribeButton.IsEnabled = true; }
    }

    private void RefreshRows()
    {
        ResetTimelineSelection();
        var selected = Phrases.SelectedIndex;
        var record = Record;
        videoCaptions?.Update(record.Transcript);
        refreshing = true;
        current = -1;
        var voices = record.Transcript.Names.Count(n => n != "Без подписи");
        StatusText.Text = $"{Ui.T("Реплик")}: {record.Transcript.Phrases.Count}" + (voices == 0 ? "" : $"   ·   {Ui.T("Спикеров")}: {voices}");
        rows.Clear();
        foreach (var phrase in record.Transcript.Phrases)
        {
            rows.Add(new PhraseRow(phrase, record.Transcript));
        }
        refreshing = false;
        SavePhraseButton.IsEnabled = ExportButton.IsEnabled = AnalyzeButton.IsEnabled = rows.Count > 0;
        var saved = record.Capture != null && record.Media != null && rows.Count == 0;
        AnalyzeButton.Visibility = saved ? Visibility.Collapsed : Visibility.Visible;
        TranscribeButton.Visibility = saved ? Visibility.Visible : Visibility.Collapsed;
        if (saved)
        {
            var queued = record.Status == "В очереди";
            var installed = library.HasSpeechModel;
            TranscribeButton.IsEnabled = true;
            TranscribeButton.Content = Ui.T(queued ? "Отменить расшифровку" : "Расшифровать");
            StatusText.Text = Ui.T(queued ? "Обработка…" : installed ? "Запись сохранена без расшифровки."
                : "Запись сохранена. Для расшифровки установите и выберите модель в разделе «Модели».");
        }
        if (rows.Count > 0)
        {
            Phrases.SelectedIndex = selected >= 0 && selected < rows.Count ? selected : 0;
        }
        UndoButton.IsEnabled = history.CanUndo;
        RedoButton.IsEnabled = history.CanRedo;
        UpdateSearch();
        DrawTimeline();
    }

    private void Phrases_SelectionChanged(object sender, SelectionChangedEventArgs e)
    {
        if (refreshing || Phrases.SelectedIndex < 0 || Phrases.SelectedIndex >= Record.Transcript.Phrases.Count) return;
        if (HasDraft())
        {
            refreshing = true;
            Phrases.SelectedIndex = current;
            refreshing = false;
            WarnDraft();
            return;
        }
        LoadPhrase(Phrases.SelectedIndex);
    }

    private void LoadPhrase(int index)
    {
        current = index;
        var transcript = Record.Transcript;
        var phrase = transcript.Phrases[index];
        UnlockSpeaker.Visibility = phrase.ManualSpeaker == true ? Visibility.Visible : Visibility.Collapsed;
        ResetTimelineSelection();
        PhraseText.Text = phrase.Text;
        refreshing = true;
        var names = Enumerable.Range(0, Math.Max(1, transcript.Names.Count))
            .Select(i => transcript.Names.Count == 0 ? Ui.T("Спикер 1") : transcript.Label(i)).ToList();
        names.Add(Ui.T("Новый спикер…"));
        SpeakerChoice.ItemsSource = names;
        SpeakerChoice.SelectedIndex = phrase.Speaker;
        SpeakerText.Text = transcript.Label(phrase.Speaker);
        refreshing = false;
        Notice.Visibility = Visibility.Collapsed;
    }

    private void Speaker_Changed(object sender, SelectionChangedEventArgs e)
    {
        if (refreshing || SpeakerChoice.SelectedIndex < 0) return;
        var transcript = Record.Transcript;
        SpeakerText.Text = SpeakerChoice.SelectedIndex < transcript.Names.Count
            ? transcript.Label(SpeakerChoice.SelectedIndex) : "";
    }

    private bool HasDraft()
    {
        if (current < 0 || current >= Record.Transcript.Phrases.Count) return false;
        var phrase = Record.Transcript.Phrases[current];
        return phrase.Text != PhraseText.Text || phrase.Speaker != SpeakerChoice.SelectedIndex ||
            Record.Transcript.Label(phrase.Speaker) != SpeakerText.Text.Trim();
    }

    private void WarnDraft()
    {
        Notice.Text = "Сохраните правку реплики или нажмите Esc, чтобы её отменить.";
        Notice.Visibility = Visibility.Visible;
    }

    private void Discard_Invoked(KeyboardAccelerator sender, KeyboardAcceleratorInvokedEventArgs args)
    {
        if (Player.IsFullWindow) { Player.IsFullWindow = false; args.Handled = true; }
        else if (gesture != null || selection != null || selectedEdge != null) { ResetTimelineSelection(); args.Handled = true; }
        else if (HasDraft()) { LoadPhrase(current); args.Handled = true; }
        else if (TitleText.Text != Record.Title) { TitleText.Text = Record.Title; Notice.Visibility = Visibility.Collapsed; args.Handled = true; }
    }

    private async void SavePhrase_Click(object sender, RoutedEventArgs e)
    {
        var index = Phrases.SelectedIndex;
        if (index < 0 || index >= Record.Transcript.Phrases.Count) return;
        var record = Record;
        var text = PhraseText.Text;
        var speaker = SpeakerText.Text.Trim();
        var selected = SpeakerChoice.SelectedIndex;
        if (!HasDraft()) return;
        IsEnabled = false;
        try
        {
            var transcript = await Task.Run(() => library.EditText(record, index, text));
            transcript.Assign(index, selected, speaker);
            await history.ApplyAsync(EditAction.Edit, EditChange.Line.From(transcript, index, true));
            RefreshRows();
        }
        catch (Exception error) { ShowError(error); }
        finally { IsEnabled = true; }
    }

    private async void SaveTitle_Click(object sender, RoutedEventArgs e)
    {
        var title = TitleText.Text.Trim();
        if (title.Length == 0 || title == Record.Title) return;
        await ApplyHistoryAsync(EditAction.Edit, new EditChange.Title(title));
    }

    private async void Undo_Click(object sender, RoutedEventArgs e) => await ApplyHistoryAsync(EditAction.Undo);

    private async void Redo_Click(object sender, RoutedEventArgs e) => await ApplyHistoryAsync(EditAction.Redo);

    private async Task ApplyHistoryAsync(EditAction action, EditChange? edit = null)
    {
        if (action != EditAction.Edit && HasDraft()) { WarnDraft(); return; }
        IsEnabled = false;
        try
        {
            if (await history.ApplyAsync(action, edit))
            {
                TitleText.Text = Record.Title;
                Notice.Visibility = Visibility.Collapsed;
            }
            else RefreshRows();
            UndoButton.IsEnabled = history.CanUndo;
            RedoButton.IsEnabled = history.CanRedo;
        }
        catch (Exception error) { ShowError(error); }
        finally { IsEnabled = true; }
    }

    private void PlayPhrase_Click(object sender, RoutedEventArgs e)
    {
        if (PlaybackGuard.Active) return;
        var index = Phrases.SelectedIndex;
        if (index < 0 || index >= Record.Transcript.Phrases.Count || Player.MediaPlayer is null) return;
        Player.MediaPlayer.PlaybackSession.Position = TimeSpan.FromSeconds(Record.Transcript.Phrases[index].Start);
        Player.MediaPlayer.Play();
    }

    private void Clock_Tick(object? sender, object e)
    {
        if (disposed || PlaybackGuard.Active || Player.MediaPlayer is not { } player) return;
        var session = player.PlaybackSession;
        if (pendingPosition is { } start && start.Restore(player)) pendingPosition = null;
        PlaySymbol.Symbol = session.PlaybackState == MediaPlaybackState.Playing ? Symbol.Pause : Symbol.Play;
        TrackPosition(session);
        if (AudioPanel.Visibility != Visibility.Visible) return;
        updatingSeek = true;
        Seek.Value = session.Position.TotalSeconds;
        Elapsed.Text = PhraseRow.Clock(Seek.Value);
        if (VideoTools.Visibility == Visibility.Visible)
        {
            VideoVolume.Value = player.Volume * 100;
            VolumeSymbol.Glyph = player.IsMuted || player.Volume == 0 ? "\uE74F" : "\uE767";
        }
        updatingSeek = false;
    }

    private void Toggle_Click(object sender, RoutedEventArgs e)
    {
        if (PlaybackGuard.Active) return;
        if (Player.MediaPlayer is not { } player) return;
        if (player.PlaybackSession.PlaybackState == MediaPlaybackState.Playing) player.Pause();
        else player.Play();
    }

    private void Mute_Click(object sender, RoutedEventArgs e)
    {
        if (Player.MediaPlayer is not { } player) return;
        player.IsMuted = !player.IsMuted;
        VolumeSymbol.Glyph = player.IsMuted ? "\uE74F" : "\uE767";
    }

    private void FullWindow_Click(object sender, RoutedEventArgs e) => Player.IsFullWindow = true;

    private void VideoVolume_Changed(object sender, RangeBaseValueChangedEventArgs e)
    {
        if (updatingSeek || source == null || Player.MediaPlayer is not { } player) return;
        player.Volume = e.NewValue / 100;
        if (player.Volume > 0) player.IsMuted = false;
    }

    private void SeekTo(double seconds)
    {
        if (PlaybackGuard.Active) return;
        if (Player.MediaPlayer is not { } player) return;
        player.PlaybackSession.Position = TimeSpan.FromSeconds(Math.Clamp(seconds, 0, Record.Media?.Duration ?? 0));
    }

    private void Rewind_Click(object sender, RoutedEventArgs e) => SeekTo((Player.MediaPlayer?.PlaybackSession.Position.TotalSeconds ?? 0) - 5);
    private void Forward_Click(object sender, RoutedEventArgs e) => SeekTo((Player.MediaPlayer?.PlaybackSession.Position.TotalSeconds ?? 0) + 5);
    private void Seek_Changed(object sender, RangeBaseValueChangedEventArgs e)
    {
        if (!updatingSeek && source != null) SeekTo(e.NewValue);
    }

    private void Wave_Tapped(object sender, TappedRoutedEventArgs e) =>
        SeekTo(e.GetPosition(Wave).X / Math.Max(1, Wave.ActualWidth) * Seek.Maximum);
    private void Wave_SizeChanged(object sender, SizeChangedEventArgs e) => DrawWave();
    private void DrawWave()
    {
        Wave.Children.Clear();
        var bars = Math.Min(peaks.Length, (int)Wave.ActualWidth / 5);
        if (bars == 0) return;
        var accent = (Brush)Application.Current.Resources["AccentTextFillColorPrimaryBrush"];
        for (var i = 0; i < bars; ++i)
        {
            int start = i * peaks.Length / bars, end = (i + 1) * peaks.Length / bars;
            byte peak = 0;
            for (int j = start; j < end; j++) peak = Math.Max(peak, peaks[j]);
            var height = Math.Max(3, 88 * peak / 255.0);
            var bar = new Rectangle { Width = 3, Height = height, RadiusX = 1.5, RadiusY = 1.5, Fill = accent };
            Canvas.SetLeft(bar, i * Wave.ActualWidth / bars);
            Canvas.SetTop(bar, (92 - height) / 2);
            Wave.Children.Add(bar);
        }
    }

    private void Find_Invoked(KeyboardAccelerator sender, KeyboardAcceleratorInvokedEventArgs args)
    {
        Search.Focus(FocusState.Keyboard);
        Search.SelectAll();
        args.Handled = true;
    }
    private void Search_Changed(object sender, TextChangedEventArgs args) => UpdateSearch();
    private void UpdateSearch()
    {
        if (Next == null) return;
        matches.Clear();
        var query = Search.Text.Trim();
        if (query.Length > 0)
            for (var i = 0; i < rows.Count; i++)
                if (rows[i].Text.Contains(query, StringComparison.CurrentCultureIgnoreCase)) matches.Add(i);
        Next.IsEnabled = Previous.IsEnabled = matches.Count > 0;
        MatchCount.Text = query.Length == 0 ? "" : $"{matches.Count}";
    }

    private void Jump(bool forward)
    {
        if (matches.Count == 0) return;
        if (HasDraft()) { WarnDraft(); return; }
        int pos = forward ? matches.FindIndex(i => i > current) : matches.FindLastIndex(i => i < current);
        if (pos == -1) pos = forward ? 0 : matches.Count - 1;
        Phrases.SelectedIndex = matches[pos];
        Phrases.ScrollIntoView(rows[matches[pos]]);
        MatchCount.Text = $"{pos + 1} из {matches.Count}";
    }

    private void Previous_Click(object sender, RoutedEventArgs e) => Jump(false);
    private void Next_Click(object sender, RoutedEventArgs e) => Jump(true);
    private void Search_KeyDown(object sender, KeyRoutedEventArgs e)
    {
        if (e.Key == Windows.System.VirtualKey.Enter) { Jump(true); e.Handled = true; }
    }

    private async void Export_Click(object sender, RoutedEventArgs e)
    {
        if (!ReadyToLeave()) return;
        try
        {
            var format = (ExportFormat.SelectedItem as ComboBoxItem)?.Tag?.ToString() ?? "txt";
            var record = Record;
            var output = await ExportPreview(record, format);
            if (output == null) return;
            var picker = new FileSavePicker
            {
                SuggestedStartLocation = PickerLocationId.DocumentsLibrary,
                SuggestedFileName = SafeFilename(record.Title),
                CommitButtonText = "Экспорт",
            };
            picker.FileTypeChoices.Add(format.ToUpperInvariant(), new List<string> { $".{format}" });
            picker.DefaultFileExtension = $".{format}";
            WinRT.Interop.InitializeWithWindow.Initialize(picker, owner == null ? App.WindowHandle :
                WinRT.Interop.WindowNative.GetWindowHandle(owner));
            var file = await picker.PickSaveFileAsync();
            if (file is null) return;
            await File.WriteAllTextAsync(file.Path, output, new UTF8Encoding(false));
            _ = Ui.Metric("export", true);
        }
        catch (Exception error)
        {
            ShowError(error);
        }
    }

    private static string SafeFilename(string title)
    {
        var invalid = System.IO.Path.GetInvalidFileNameChars();
        var result = new string(title.Select(character => invalid.Contains(character) ? '_' : character).ToArray()).Trim();
        return result.Length > 0 ? result : "transcript";
    }

    internal bool ReadyToLeave()
    {
        if (HasDraft()) { WarnDraft(); return false; }
        if (TitleText.Text == Record.Title) return true;
        Notice.Text = "Сохраните название или нажмите Esc для отмены.";
        Notice.Visibility = Visibility.Visible;
        TitleText.Focus(FocusState.Keyboard);
        return false;
    }

    private void Back_Click(object sender, RoutedEventArgs e)
    {
        if (!ReadyToLeave()) return;
        if (owner != null) { owner.Close(); App.RootWindow?.Activate(); }
        else App.RootWindow?.ShowLibrary();
    }

    private async void ShowError(Exception error)
    {
        if (disposed || XamlRoot is null) return;
        var dialog = new ContentDialog
        {
            XamlRoot = XamlRoot,
            Title = Ui.T("Звукопись"),
            Content = Ui.T(error.Message),
            CloseButtonText = "OK",
        };
        await dialog.ShowAsync();
    }
}

public sealed class PhraseRow : System.ComponentModel.INotifyPropertyChanged
{
    public event System.ComponentModel.PropertyChangedEventHandler? PropertyChanged;
    private bool marked;
    public bool Marked
    {
        get => marked;
        internal set { if (marked != value) { marked = value; PropertyChanged?.Invoke(this, new(nameof(Marked))); } }
    }
    public string SelectLabel => Ui.T("Выбрать реплику") + " " + Meta;
    public string Meta { get; private set; } = "";
    public string Text { get; }

    internal PhraseRow(Phrase phrase, Transcript transcript)
    {
        UpdateMeta(phrase, transcript);
        Text = phrase.Text;
    }

    internal void UpdateMeta(Phrase phrase, Transcript transcript)
    {
        var label = transcript.Label(phrase.Speaker);
        var speaker = label.Length == 0 ? "" : $" · {label}";
        Meta = $"{Clock(phrase.Start)}{speaker}";
        PropertyChanged?.Invoke(this, new(nameof(Meta)));
    }

    internal static string Clock(double seconds)
    {
        var value = TimeSpan.FromMilliseconds(Math.Round(Math.Max(0, seconds) * 1000));
        return value.TotalHours >= 1 ? value.ToString(@"hh\:mm\:ss") : value.ToString(@"mm\:ss");
    }
}
