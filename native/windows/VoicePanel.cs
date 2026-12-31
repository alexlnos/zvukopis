using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using static Zvukopis.Ui;

namespace Zvukopis;

internal sealed record VoiceProfile(Guid id, string name);

internal static class VoiceLibrary
{
    internal static bool CheckName(TextBox field)
    {
        var valid = Transcript.ValidSpeakerName(field.Text);
        field.Description = valid || field.Text.Length == 0 ? null :
            T("Введите имя длиной от 1 до 100 символов. Не используйте служебные имена и управляющие символы.");
        return valid;
    }

    internal static async Task ShowAsync(CoreLibrary library, XamlRoot root)
    {
        while (true)
        {
            var profiles = await DesktopWorker.RunAsync<VoiceProfile[]>(library.Root, new { action = "profiles" });
            if (profiles.Length == 0)
            {
                await new ContentDialog { XamlRoot = root, Title = T("Знакомые голоса"),
                    Content = T("Нет сохранённых образцов. Добавьте образец из редактора записи."), CloseButtonText = T("Готово") }.ShowAsync();
                return;
            }
            var field = new TextBox { Header = T("Имя"), Text = profiles[0].name };
            var list = new ComboBox { ItemsSource = profiles.Select(p => p.name).ToArray(),
                HorizontalAlignment = HorizontalAlignment.Stretch, SelectedIndex = 0 };
            list.SelectionChanged += (_, _) => { if (list.SelectedIndex >= 0) field.Text = profiles[list.SelectedIndex].name; };
            var dialog = new ContentDialog { XamlRoot = root, Title = T("Знакомые голоса"),
                PrimaryButtonText = T("Переименовать"), SecondaryButtonText = T("Удалить образец"), CloseButtonText = T("Готово"),
                Content = new StackPanel { Spacing = 12, Children = { list, field } } };
            field.TextChanged += (_, _) => dialog.IsPrimaryButtonEnabled = CheckName(field);
            dialog.IsPrimaryButtonEnabled = CheckName(field);
            var answer = await dialog.ShowAsync();
            if (answer == ContentDialogResult.None || list.SelectedIndex < 0) return;
            var profile = profiles[list.SelectedIndex];
            bool remove = answer == ContentDialogResult.Secondary;
            if (remove)
            {
                var confirmation = new ContentDialog { XamlRoot = root, Title = T("Удалить образец голоса?"),
                    Content = profile.name + "\n" + T("Подписи в записях сохранятся."), PrimaryButtonText = T("Удалить образец"),
                    CloseButtonText = T("Отмена"), DefaultButton = ContentDialogButton.Close };
                if (await confirmation.ShowAsync() != ContentDialogResult.Primary) continue;
            }
            await DesktopWorker.RunAsync<bool>(library.Root, new { action = remove ? "forget" : "rename",
                id = profile.id, name = field.Text.Trim() });
        }
    }
}

public sealed partial class EditorPage
{
    private async Task Profile(string action)
    {
        if (action == "profiles") { await VoiceLibrary.ShowAsync(library, XamlRoot); return; }
        var transcript = Record.Transcript;
        var samples = transcript.Phrases.Select((phrase, index) => new SampleRow(index, phrase,
                $"{TrackLabel(transcript, phrase.Speaker)} · {phrase.End - phrase.Start:F1} {T("с")}"))
            .Where(r => r.Phrase.End - r.Phrase.Start >= 2 &&
                transcript.Names.ElementAtOrDefault(r.Phrase.Speaker) != "Без подписи")
            .GroupBy(row => row.Phrase.Speaker)
            .ToDictionary(g => g.Key, g => g.OrderByDescending(r => r.Phrase.End - r.Phrase.Start).ThenBy(r => r.Phrase.Start).Take(3).ToList());
        if (samples.Count == 0) throw new InvalidDataException(T("Нужна реплика длительностью не менее двух секунд."));
        if (action == "compare")
        {
            await CompareTracks(transcript, samples);
            return;
        }
        var ids = samples.Keys.Order().ToList();
        var speaker = new ComboBox { Header = T("Кто говорит"), HorizontalAlignment = HorizontalAlignment.Stretch,
            ItemsSource = ids.Select(i => TrackLabel(transcript, i)).ToArray(),
            SelectedIndex = Math.Max(0, ids.IndexOf(transcript.Phrases[current].Speaker)) };
        var field = new TextBox { Header = T("Имя") };
        var consent = new CheckBox { Content = new TextBlock { TextWrapping = TextWrapping.Wrap,
            Text = T("Подтверждаю согласие участника. На компьютере сохранятся имя и числовые признаки голоса.") } };
        var lines = Samples(true);
        var dialog = new ContentDialog { XamlRoot = XamlRoot, Title = T("Сохранить голос?"),
            Content = new ScrollViewer { MaxHeight = Math.Max(260, XamlRoot.Size.Height - 195),
                Content = new StackPanel { Width = Math.Clamp(XamlRoot.Size.Width - 165, 275, 575), Spacing = 10,
                    Children = { speaker, field, new TextBlock { Text = T("Выберите чистые фрагменты с одним голосом."), TextWrapping = TextWrapping.Wrap },
                        lines, consent } } },
            PrimaryButtonText = T("Сохранить"), CloseButtonText = T("Отмена"), IsPrimaryButtonEnabled = false };
        void Check() => dialog.IsPrimaryButtonEnabled = VoiceLibrary.CheckName(field) &&
            lines.SelectedItems.Count > 0 && consent.IsChecked == true;
        void SelectTrack()
        {
            if (speaker.SelectedIndex < 0) return;
            var track = ids[speaker.SelectedIndex];
            consent.IsChecked = false;
            field.Text = transcript.Label(track);
            lines.ItemsSource = samples[track];
            if (lines.IsLoaded) lines.SelectAll();
            Check();
        }
        speaker.SelectionChanged += (_, _) => SelectTrack();
        lines.Loaded += (_, _) => lines.SelectAll();
        lines.SelectionChanged += (_, _) => Check();
        field.TextChanged += (_, _) => Check();
        consent.Click += (_, _) => Check();
        SelectTrack();
        if (await SampleDialog(dialog) != ContentDialogResult.Primary || consent.IsChecked != true ||
            disposed || Record.Transcript != transcript) return;
        var phraseIds = lines.SelectedItems.Cast<SampleRow>().Select(row => row.Phrase.Id).ToArray();
        await Job<bool>("Обработка образца", new { action, id, speaker = ids[speaker.SelectedIndex],
            name = field.Text.Trim(), phraseIds, confirmed = true });
        Notice.Text = T("Образец сохранён.");
        Notice.Visibility = Visibility.Visible;
    }

    private async Task CompareTracks(Transcript transcript, Dictionary<int, List<SampleRow>> tracks)
    {
        if (!await Confirm("Сравнить голоса?", T("Голоса участников сравниваются с локальными образцами. Имена можно будет проверить."),
            "Сравнить")) return;
        var suggestions = new List<VoiceSuggestion>();
        var errors = new List<string>();
        foreach (var (speaker, samples) in tracks.OrderBy(t => t.Key))
        {
            if (disposed || Record.Transcript != transcript) return;
            try
            {
                var found = await Job<VoiceMatch[]>(T("Сравнить") + " · " + TrackLabel(transcript, speaker),
                    new { action = "compare", id, speaker, confirmed = true,
                        phraseIds = samples.Select(row => row.Phrase.Id).ToArray() });
                if (VoiceSuggestion.Best(speaker, found) is { } match) suggestions.Add(match);
            }
            catch (IOException error) { errors.Add(TrackLabel(transcript, speaker) + " · " + T(error.Message)); }
        }
        var choices = VoiceSuggestion.Unique(suggestions, transcript.Names);
        if (choices.Length == 0) throw new InvalidDataException(
            string.Join("\n", errors.Prepend(T("Надёжных совпадений не найдено."))));
        var lines = Samples(true);
        lines.ItemsSource = choices.Select(s => new SampleRow(s.Track, tracks[s.Track][0].Phrase,
            $"{TrackLabel(transcript, s.Track)} → {s.Match.name} · {s.Match.similarity:F2}")).ToList();
        var dialog = new ContentDialog { XamlRoot = XamlRoot, Title = T("Сходство с образцами"),
            PrimaryButtonText = T("Применить"), CloseButtonText = T("Отмена"), IsPrimaryButtonEnabled = false,
            Content = new StackPanel { Spacing = 10, Width = Math.Clamp(XamlRoot.Size.Width - 128, 286, 575),
                Children = { new TextBlock { TextWrapping = TextWrapping.Wrap, Text = string.Join("\n",
                    errors.Prepend(T("Прослушайте фрагменты и выберите верные имена."))) }, lines } } };
        lines.SelectionChanged += (_, _) => dialog.IsPrimaryButtonEnabled = lines.SelectedItems.Count > 0;
        if (await SampleDialog(dialog) != ContentDialogResult.Primary || disposed) return;
        var selected = lines.SelectedItems.Cast<SampleRow>().Select(row => row.Index).ToHashSet();
        await ApplyTrackNames(transcript, choices.Where(s => selected.Contains(s.Track)).ToDictionary(s => s.Track, s => s.Match.name));
    }
}
