using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using static Zvukopis.Ui;

namespace Zvukopis;

public sealed record SampleRow(int Index, Phrase Phrase, string Description)
{
    public string Title => $"{PhraseRow.Clock(Phrase.Start)}   {Description}";
    public string ListenLabel => T("Прослушать") + " " + Title;
    public string Text => Phrase.Text;
}

public sealed partial class EditorPage
{
    private bool previewingSample;
    private readonly DispatcherTimer sampleTimer = new() { Interval = TimeSpan.FromMilliseconds(45) };
    private double sampleEnd;

    private void ListenSample_Click(object sender, RoutedEventArgs e)
    {
        if (sender is Button { DataContext: SampleRow row }) Listen(row.Phrase);
    }

    private void Listen(Phrase phrase)
    {
        if (PlaybackGuard.Active || Player.MediaPlayer is not { } player || disposed) return;
        if (previewingSample && sampleEnd == phrase.End) { StopSample(); return; }
        StopSample();
        previewingSample = true;
        sampleEnd = phrase.End;
        SeekTo(phrase.Start);
        player.Play();
        sampleTimer.Tick += EndSample;
        sampleTimer.Start();
    }

    private void EndSample(object? sender, object e)
    {
        if (disposed || Position >= sampleEnd) StopSample();
    }

    private void StopSample()
    {
        sampleTimer.Stop();
        sampleTimer.Tick -= EndSample;
        if (previewingSample && !disposed) Player.MediaPlayer?.Pause();
        previewingSample = false;
    }

    private ListView Samples(bool multiple) => new()
    {
        Height = Math.Clamp(XamlRoot.Size.Height - 495, 120, 360),
        SelectionMode = multiple ? ListViewSelectionMode.Multiple : ListViewSelectionMode.None,
        ItemTemplate = (DataTemplate)Resources["SampleRow"]
    };

    private async Task<ContentDialogResult> SampleDialog(ContentDialog dialog)
    {
        dialog.Resources["ContentDialogMaxWidth"] = 705d;
        try { return await dialog.ShowAsync(); }
        finally { StopSample(); }
    }

    private async void UnlockSpeaker_Click(object sender, RoutedEventArgs e)
    {
        if (!ReadyToLeave() || current < 0) return;
        var t = Record.Transcript.EditPhrase(current);
        t.Phrases[current].ManualSpeaker = null;
        await ApplyHistoryAsync(EditAction.Edit, EditChange.Line.From(t, current, Record.MinutesStale));
    }

    private async Task ApplyTrackNames(Transcript transcript, Dictionary<int, string> changes)
    {
        if (Record.Transcript != transcript) throw new InvalidOperationException(T("Расшифровка изменилась."));
        var names = transcript.Names.ToList();
        if (names.Count == 0) names.Add("");
        foreach (var (i, name) in changes)
        {
            if (name.Length == 0 || !Transcript.ValidSpeakerName(name))
                throw new InvalidDataException(T("Проверьте имя и номер спикера."));
            names[i] = name;
        }
        var plan = new SpeakerPlan { Names = names, Speakers = transcript.Phrases.Select(p => p.Speaker).ToList() };
        await ApplyHistoryAsync(EditAction.Edit, EditChange.Voices.From(Record, plan));
    }

    private async void Analyze_Click(object sender, RoutedEventArgs e)
    {
        if (!ReadyToLeave()) return;
        Player.MediaPlayer?.Pause();
        var record = Record;
        var transcript = record.Transcript;
        bool keep = true;
        int count = record.SpeakerCount ?? 0;
        IsEnabled = false;
        try
        {
            while (!disposed && Record.Transcript == transcript)
            {
                var number = new ComboBox { Header = T("Число спикеров"), HorizontalAlignment = HorizontalAlignment.Stretch,
                    ItemsSource = Enumerable.Range(1, Math.Clamp(record.SpeakerCount ?? 12, 12, 32)).Select(n => n.ToString()).Prepend(T("Определить автоматически")).ToArray(),
                    SelectedIndex = Math.Clamp(count, 0, 32) };
                var protect = new CheckBox { Content = T("Сохранить ручные назначения"), IsChecked = keep,
                    Visibility = transcript.Phrases.Any(p => p.ManualSpeaker == true) ? Visibility.Visible : Visibility.Collapsed };
                var setup = new StackPanel { Spacing = 10, Children = { number, protect,
                    new TextBlock { TextWrapping = TextWrapping.Wrap,
                        Text = T("Сначала проверьте изменения. До подтверждения прежняя разметка сохранится.") } } };
                if (!await Confirm("Разделение по спикерам", setup, "Начать анализ")) return;
                count = number.SelectedIndex;
                keep = protect.IsChecked == true;
                SpeakerPlan detected;
                try
                {
                    detected = count == 1 ? new SpeakerPlan { Names = ["Спикер 1"],
                        Speakers = Enumerable.Repeat(0, transcript.Phrases.Count).ToList() } :
                        await Job<SpeakerPlan>("Определяем спикеров", new { action = "voices", id, speakerCount = count, keepManual = false });
                }
                catch (OperationCanceledException) { continue; }
                if (disposed || Record.Transcript != transcript) return;
                var review = new SpeakerReview(transcript, detected, keep);
                var next = new Transcript { Names = review.Proposal.Names };
                var changes = review.Changed.Select(i =>
                {
                    var p = transcript.Phrases[i];
                    var from = transcript.Label(p.Speaker);
                    if (from == "") from = T("Без подписи");
                    var label = $"{from} → {next.Label(review.Proposal.Speakers[i])}";
                    if (!keep && p.ManualSpeaker == true) label += " · " + T("Снять защиту назначения");
                    return new SampleRow(i, p, label);
                }).ToList();
                var lines = Samples(review.AllowsSelection);
                lines.ItemsSource = changes;
                lines.Visibility = changes.Count > 0 ? Visibility.Visible : Visibility.Collapsed;
                var all = new Button { Content = T("Снять все"), Visibility = review.AllowsSelection && changes.Count > 0
                    ? Visibility.Visible : Visibility.Collapsed };
                var info = $"{T("Спикеров")} · {next.Names.Count(n => n != "Без подписи")}     " +
                    $"{T("Изменений")} · {changes.Count}     {T("Защищено")} · {review.Protected}";
                var prompt = new ContentDialog { XamlRoot = XamlRoot, Title = T("Проверка разметки"),
                    Content = new StackPanel { Width = Math.Clamp(XamlRoot.Size.Width - 125, 290, 608), Spacing = 8,
                        Children = { new TextBlock { Text = info, TextWrapping = TextWrapping.Wrap },
                        new TextBlock { TextWrapping = TextWrapping.Wrap, Text = T(changes.Count == 0 ? "Изменений нет." :
                            review.AllowsSelection ? "Выберите изменения." : "Состав дорожек изменился. Можно применить всю разметку.") },
                        all, lines } },
                    PrimaryButtonText = T("Применить"), SecondaryButtonText = T("К параметрам"), CloseButtonText = T("Отмена"),
                    IsPrimaryButtonEnabled = changes.Count > 0 };
                if (review.AllowsSelection)
                {
                    lines.Loaded += (_, _) => lines.SelectAll();
                    lines.SelectionChanged += (_, _) =>
                    {
                        prompt.IsPrimaryButtonEnabled = lines.SelectedItems.Count > 0;
                        all.Content = T(lines.SelectedItems.Count == changes.Count ? "Снять все" : "Выбрать все");
                    };
                    all.Click += (_, _) => { if (lines.SelectedItems.Count == changes.Count) lines.SelectedItems.Clear(); else lines.SelectAll(); };
                }
                var answer = await SampleDialog(prompt);
                if (answer == ContentDialogResult.Secondary) continue;
                if (answer != ContentDialogResult.Primary || disposed || Record.Transcript != transcript) return;
                var choices = lines.SelectedItems.Cast<SampleRow>().Select(row => row.Index).ToHashSet();
                await history.ApplyAsync(EditAction.Edit, review.Accept(choices, count));
                _ = Metric("speakers", true);
                RefreshRows();
                break;
            }
        }
        catch (OperationCanceledException) { }
        catch (Exception error) { ShowError(error); }
        finally { IsEnabled = true; }
    }
}
