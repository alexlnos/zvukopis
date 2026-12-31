using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Shapes;
using Windows.ApplicationModel.DataTransfer;
using Windows.Media.Playback;
using Windows.Storage.Pickers;

namespace Zvukopis;

public sealed partial class EditorPage
{
    private int zoom = 1;
    private readonly Rectangle cursor = new() { Width = 2, Height = 60, Fill = new SolidColorBrush(Microsoft.UI.Colors.OrangeRed) };
    private int playingLine = -1;
    private int playingWord = -1;
    private TextBlock? highlighted;
    private double Position => Player.MediaPlayer?.PlaybackSession.Position.TotalSeconds ?? 0;

    // Measured on the two-voice CPU fixture. After the first completed
    // analysis, retain only a rolling speed estimate for this process.
    private static double? voiceRate;

    private async Task<T> Job<T>(string title, object request)
    {
        using var cancel = new CancellationTokenSource();
        var stage = new TextBlock { TextWrapping = TextWrapping.Wrap };
        var timer = new DispatcherTimer { Interval = TimeSpan.FromSeconds(1) };
        var start = System.Diagnostics.Stopwatch.StartNew();
        var bar = new ProgressBar { IsIndeterminate = true, Maximum = 1 };
        var duration = typeof(T) == typeof(SpeakerPlan) ? Record.Media?.Duration ?? 0 : 0;
        var budget = duration * (voiceRate ?? 2.94);
        void RefreshTime()
        {
            var seconds = start.Elapsed.TotalSeconds;
            var line = $"{Ui.T("Прошло")} {PhraseRow.Clock(seconds)}";
            if (budget > seconds)
            {
                bar.IsIndeterminate = false;
                bar.Value = Math.Min(.99, seconds / budget);
                line += $"  ·  {Ui.T("Осталось примерно")} {PhraseRow.Clock(Math.Ceiling(budget - seconds))}";
            }
            else if (budget > 0)
            {
                bar.IsIndeterminate = true;
                line += "  ·  " + Ui.T("Оценка превышена, анализ продолжается");
            }
            stage.Text = line;
        }
        RefreshTime();
        timer.Tick += (_, _) => RefreshTime();
        var dialog = new ContentDialog { XamlRoot = XamlRoot, Title = Ui.T(title), CloseButtonText = Ui.T("Остановить"),
            Content = new StackPanel { Spacing = 12, Children = { bar, stage } } };
        var finished = false;
        dialog.Closing += (_, _) => { if (!finished) cancel.Cancel(); };
        var opened = dialog.ShowAsync();
        timer.Start();
        try
        {
            var result = await DesktopWorker.RunAsync<T>(library.Root, request, cancel.Token);
            cancel.Token.ThrowIfCancellationRequested();
            if (duration >= 15 && !cancel.IsCancellationRequested)
            {
                var pace = Math.Clamp(start.Elapsed.TotalSeconds / duration, .001, 100);
                voiceRate = voiceRate is double previous ? (previous + pace) / 2 : pace;
            }
            return result;
        }
        finally
        {
            timer.Stop();
            finished = true;
            dialog.Hide();
            await opened;
        }
    }

    private void Timeline_SizeChanged(object sender, SizeChangedEventArgs e) => DrawTimeline();
    private void ZoomIn_Click(object sender, RoutedEventArgs e) => ZoomAtCursor(Math.Min(64, zoom * 2));
    private void ZoomOut_Click(object sender, RoutedEventArgs e) => ZoomAtCursor(Math.Max(1, zoom / 2));
    private async void Speed_Changed(object sender, SelectionChangedEventArgs e)
    {
        if (disposed || Speed.SelectedIndex < 0 || !IsLoaded) return;
        var rate = PlaybackSettings.Rates[Speed.SelectedIndex];
        try
        {
            if (Player.MediaPlayer is { } p) p.PlaybackSession.PlaybackRate = rate;
            if (rate != Ui.Settings.speed) await Ui.SavePreferences(settings => settings with { speed = rate });
        }
        catch (Exception error) { UpdatePlaybackSettings(); ShowError(error); }
    }
    private void DrawTimeline()
    {
        if (Timeline == null || disposed || TimelineScroll.ActualWidth <= 0 || Record.Media is not { Duration: > 0 } media) return;
        var width = Math.Max(1, TimelineScroll.ActualWidth - 1) * zoom;
        Timeline.Width = width;
        Timeline.Children.Clear();
        var palette = new[] { Microsoft.UI.Colors.RoyalBlue, Microsoft.UI.Colors.SeaGreen,
            Microsoft.UI.Colors.MediumPurple, Microsoft.UI.Colors.DarkOrange }.Select(c => new SolidColorBrush(c)).ToArray();
        var factor = width / media.Duration;
        foreach (var p in Record.Transcript.Phrases)
        {
            var segment = new Rectangle { Width = Math.Max(1, (p.End - p.Start) * factor - 1),
                Height = 60, Fill = palette[Math.Abs(p.Speaker % palette.Length)], Opacity = .24 };
            Canvas.SetLeft(segment, p.Start * factor);
            Timeline.Children.Add(segment);
        }
        // Group all peaks in one geometry, regardless of the media length.
        var geometry = new PathGeometry();
        var count = Math.Min(Math.Min((int)width / 3, 4096), peaks.Length);
        for (int i = 0; i < count; i++)
        {
            int a = (int)((long)i * peaks.Length / count), b = (int)((long)(i + 1) * peaks.Length / count);
            byte peak = 0;
            for (int j = a; j < b; j++) peak = Math.Max(peak, peaks[j]);
            var h = peak / 255.0 * 25;
            var x = i * width / count;
            var bar = new PathFigure { StartPoint = new Windows.Foundation.Point(x, 30 - h), IsClosed = false };
            bar.Segments.Add(new LineSegment { Point = new Windows.Foundation.Point(x, 30 + h + 1) });
            geometry.Figures.Add(bar);
        }
        Timeline.Children.Add(new Microsoft.UI.Xaml.Shapes.Path { Data = geometry, Stroke = palette[0], StrokeThickness = 1.7 });
        Timeline.Children.Add(marker);
        Timeline.Children.Add(cursor);
        DrawOverview();
        UpdateTimelineSelection();
    }

    private static TextBlock? Body(DependencyObject root)
    {
        if (root is TextBlock t && t.FontSize == 15) return t;
        for (int i = 0; i < VisualTreeHelper.GetChildrenCount(root); i++)
            if (Body(VisualTreeHelper.GetChild(root, i)) is { } body) return body;
        return null;
    }

    private void TrackPosition(MediaPlaybackSession session)
    {
        if (Record.Media is not { Duration: > 0 } media || Timeline.ActualWidth <= 0) return;
        var seconds = session.Position.TotalSeconds;
        var x = seconds / media.Duration * Timeline.ActualWidth;
        Canvas.SetLeft(cursor, x);
        Canvas.SetLeft(overviewCursor, Overview.ActualWidth * seconds / media.Duration);
        if (Follow.IsChecked != true || HasDraft() || gesture != null || selection != null ||
            selectedEdge.HasValue || previewingSample) return;
        if (x < TimelineScroll.HorizontalOffset || x > TimelineScroll.HorizontalOffset + TimelineScroll.ViewportWidth)
            TimelineScroll.ChangeView(Math.Max(0, x - TimelineScroll.ViewportWidth / 5), null, null, true);
        var lines = Record.Transcript.Phrases;
        var line = TimelineEdit.Hit(lines, seconds);
        var word = line < 0 ? -1 : lines[line].WordStarts?.FindLastIndex(t => t <= seconds) ?? -1;
        if (playingLine == line && playingWord == word) return;
        if (highlighted != null) highlighted.TextHighlighters.Clear();
        highlighted = null;
        if (line != -1 && line != playingLine)
        {
            Phrases.SelectedIndex = line;
            Phrases.ScrollIntoView(rows[line]);
        }
        playingLine = line;
        playingWord = word;
        if (line < 0 || word < 0 || Phrases.ContainerFromIndex(line) is not { } item || Body(item) is not { } text) return;
        var words = System.Text.RegularExpressions.Regex.Matches(text.Text, @"\S+");
        if (word >= words.Count) return;
        var token = words[word];
        var mark = new Microsoft.UI.Xaml.Documents.TextHighlighter {
            Background = (Brush)Application.Current.Resources["AccentFillColorDefaultBrush"],
            Foreground = (Brush)Application.Current.Resources["TextOnAccentFillColorPrimaryBrush"]
        };
        mark.Ranges.Add(new Microsoft.UI.Xaml.Documents.TextRange { StartIndex = token.Index, Length = token.Length });
        text.TextHighlighters.Add(mark);
        highlighted = text;
    }

    private void Actions_Click(object sender, RoutedEventArgs args)
    {
        if (!ReadyToLeave()) return;
        var menu = new MenuFlyout();
        void Add(string name, Func<Task> act, bool pause = true)
        {
            var item = new MenuFlyoutItem { Text = Ui.T(name) };
            item.Click += async (_, _) =>
            {
                try { if (pause) Player.MediaPlayer?.Pause(); await act(); }
                catch (OperationCanceledException) { }
                catch (Exception ex) { ShowError(ex); }
            };
            menu.Items.Add(item);
        }
        Add("Протокол", () => Assistant(false));
        Add("Чат по записи", () => Assistant(true));
        if (owner == null) Add("В отдельном окне", () => { Detach(); return Task.CompletedTask; }, false);
        Add(Record.Capture != null ? "Сохранить MP4…" : "Сохранить файл записи…",
            () => MediaExport.SaveAsync(owner ?? App.RootWindow!, library, Record));
        if (library.Assistants.Phase(id, false) == AssistantPhase.Running)
            Add("Остановить составление протокола", () => { library.Assistants.Stop(id, false); return Task.CompletedTask; });
        if (library.Assistants.Phase(id, true) == AssistantPhase.Running)
            Add("Остановить ответ в чате", () => { library.Assistants.Stop(id, true); return Task.CompletedTask; });
        if (current >= 0)
        {
            menu.Items.Add(new MenuFlyoutSeparator());
            Add("Изменить границы…", () => Structural("retime"));
            Add("Разделить по курсору", () => Structural("split"));
            Add(selection == null ? "Объединить со следующей" : "Объединить", () => Structural("merge"));
            Add("Объединить дорожки…", () => Structural("merge_speaker"));
            Add("Сохранить голос…", () => Profile("enroll"));
            Add("Сравнить голос…", () => Profile("compare"));
            Add("Знакомые голоса…", () => Profile("profiles"));
        }
        menu.ShowAt((FrameworkElement)sender);
    }

    private void Detach()
    {
        if (owner != null || App.RootWindow is not { } main || !ReadyToLeave()) return;
        var point = CurrentPosition;
        main.ShowLibrary();
        main.OpenEditor(id, true, point, history);
    }

    private async Task<bool> Confirm(string title, object content, string action)
    {
        var dialog = new ContentDialog { XamlRoot = XamlRoot, Title = Ui.T(title), Content = content,
            PrimaryButtonText = Ui.T(action), CloseButtonText = Ui.T("Отмена") };
        return await dialog.ShowAsync() == ContentDialogResult.Primary;
    }

    private async Task Structural(string op)
    {
        var record = Record;
        var t = record.Transcript;
        var i = current;
        object command;
        int remove = 1, add = 1;
        if (op == "split")
        {
            var seconds = Position;
            i = t.Phrases.FindIndex(p => seconds >= p.Start && seconds < p.End);
            if (i < 0) throw new InvalidOperationException("Переместите курсор внутрь реплики.");
            command = new { op, seconds };
            add = 2;
        }
        else if (op == "merge")
        {
            var range = selection == null ? new TimelineRange(i, i + 1) :
                selection.Merge ?? throw new InvalidOperationException(Ui.T("Выберите пропущенные реплики."));
            if (range.End > t.Phrases.Count) throw new InvalidOperationException("Это последняя реплика.");
            var title = range.Count == 2 ? "Объединить две реплики?" : "Объединить выбранные реплики?";
            var info = $"{Ui.T("Реплик")} · {range.Count}\n{Ui.T("Останется автор первой реплики.")}";
            if (!await Confirm(title, info, "Объединить")) return;
            if (Record.Transcript != t) throw new InvalidOperationException(Ui.T("Расшифровка изменилась."));
            i = range.Start;
            remove = range.Count;
            command = new { op, start = i, end = range.End };
        }
        else if (op == "retime")
        {
            var start = new NumberBox { Header = Ui.T("Начало, с"), Value = t.Phrases[i].Start, SmallChange = .01 };
            var end = new NumberBox { Header = Ui.T("Конец, с"), Value = t.Phrases[i].End, SmallChange = .01 };
            if (!await Confirm("Время реплики", new StackPanel { Children = { start, end } }, "Сохранить")) return;
            command = new { op, index = i, start = start.Value, end = end.Value, duration = record.Media!.Duration };
        }
        else
        {
            var source = t.Phrases[i].Speaker;
            var targets = new ComboBox { HorizontalAlignment = HorizontalAlignment.Stretch };
            var keys = Enumerable.Range(0,t.Names.Count).Where(j => j != source).ToList();
            if (keys.Count == 0) throw new InvalidOperationException("Для объединения нужны две дорожки.");
            foreach (int k in keys)
            {
                var phrases = t.Phrases.Where(p => p.Speaker == k).ToArray();
                targets.Items.Add($"{t.Label(k)} · {PhraseRow.Clock(phrases.Sum(p => p.End-p.Start))} · реплик: {phrases.Length}");
            }
            targets.SelectedIndex = 0;
            if (!await Confirm($"Перенести все реплики «{t.Label(source)}» к другому спикеру?", targets, "Объединить")) return;
            command = new { op, source, target = keys[targets.SelectedIndex], manual = true };
        }
        await ApplyStructural(record, op, command, i, remove, add);
    }

    private async Task ApplyStructural(Recording record, string op, object command, int i, int remove, int add)
    {
        IsEnabled = false;
        try
        {
            var t = record.Transcript;
            Transcript edited;
            try { edited = await Task.Run(() => library.EditTranscript(record, command)); }
            catch (IOException) { throw new InvalidOperationException("Проверьте границы реплики, положение курсора и число слов."); }
            EditChange change = op == "merge_speaker"
                ? new EditChange.Voices(t.Phrases.Select(p => p.Id).ToArray(),
                    new SpeakerPlan { Names = edited.Names, Speakers = edited.Phrases.Select(p => p.Speaker).ToList() },
                    true, true, edited.Phrases.Select(p => p.ManualSpeaker).ToArray())
                : EditChange.Range.From(t, edited, i, remove, add);
            await history.ApplyAsync(EditAction.Edit, change);
            RefreshRows();
            Phrases.SelectedIndex = i;
            Phrases.ScrollIntoView(rows[i]);
        }
        finally { IsEnabled = true; }
    }

    private async Task<string?> ExportPreview(Recording record, string format)
    {
        var names = new CheckBox { Content = Ui.T("Имена спикеров"), IsChecked = true };
        var time = new CheckBox { Content = Ui.T("Время"), IsChecked = true, IsEnabled = format is not ("srt" or "vtt") };
        var clean = new CheckBox { Content = Ui.T("Убрать слова-паразиты") };
        var text = new TextBox { IsReadOnly = true, TextWrapping = TextWrapping.Wrap, AcceptsReturn = true, Height = 255 };
        var dialog = new ContentDialog { XamlRoot = XamlRoot, Title = $"{Ui.T("Экспорт")} · {format.ToUpperInvariant()}",
            Content = new StackPanel { Width = 420, Children = { names, time, clean, text } },
            PrimaryButtonText = Ui.T("Сохранить…"), SecondaryButtonText = Ui.T("Копировать"), CloseButtonText = Ui.T("Отмена") };
        var generation = 0;
        var rendered = "";
        async Task Render()
        {
            var current = ++generation;
            var n = names.IsChecked == true; var t = time.IsChecked == true; var c = clean.IsChecked == true;
            dialog.IsPrimaryButtonEnabled = dialog.IsSecondaryButtonEnabled = false;
            var result = await Task.Run(() => library.Export(record, format, n, t, c));
            if (generation != current) return;
            rendered = result;
            text.Text = result;
            dialog.IsPrimaryButtonEnabled = dialog.IsSecondaryButtonEnabled = true;
        }
        foreach (var check in new[] { names, time, clean }) check.Click += async (_, _) =>
        {
            try { await Render(); } catch (Exception) { text.Text = "Не удалось подготовить экспорт."; }
        };
        await Render();
        var action = await dialog.ShowAsync();
        if (action == ContentDialogResult.Secondary)
        {
            var data = new DataPackage();
            data.SetText(rendered);
            Clipboard.SetContent(data);
        }
        return action == ContentDialogResult.Primary ? rendered : null;
    }
}
