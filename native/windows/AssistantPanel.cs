using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using System.Text;
using System.Text.Json;
using Windows.ApplicationModel.DataTransfer;

namespace Zvukopis;

internal static class AssistantLabels
{
    internal static string Problem(string error)
    {
        var start = error.IndexOf(" · ", StringComparison.Ordinal);
        string prefix = "";
        if (start > 0 && error[..start].Split('/') is [string current, string total] &&
            int.TryParse(current, out _) && int.TryParse(total, out _))
        {
            prefix = error[..(start + 3)];
            error = error[(start + 3)..];
        }
        string suffix = "";
        var end = error.LastIndexOf(" (", StringComparison.Ordinal);
        if (end > 0 && error.EndsWith(" с)", StringComparison.Ordinal) && end + 5 < error.Length &&
            uint.TryParse(error[(end + 2)..^3], out var seconds))
        {
            suffix = $" ({seconds} {(Ui.English ? "s" : "с")})";
            error = error[..end];
        }
        return prefix + Ui.T(error) + suffix;
    }

    internal static string Status(AssistantJobs jobs, Guid id)
    {
        string Label(bool chat) => jobs.Phase(id, chat) switch
        {
            AssistantPhase.Running => Ui.T(chat ? "Ожидание ответа в чате…" : "Составляем протокол…"),
            AssistantPhase.Saving => Ui.T("Сохранение…"),
            AssistantPhase.Failed => Ui.T(chat ? "Не удалось получить ответ" : "Не удалось составить протокол"),
            AssistantPhase.Ready => Ui.T(chat ? "Ответ в чате готов" : "Протокол готов"),
            _ => ""
        };
        var minutes = Label(false);
        var answer = Label(true);
        return minutes.Length == 0 ? answer : answer.Length == 0 ? minutes : minutes + " · " + answer;
    }
}

public sealed partial class EditorPage
{
    private void AssistantChanged(Guid recordingId, bool chat)
    {
        if (!disposed && recordingId == id) UpdateAssistantStatus();
    }

    private void UpdateAssistantStatus()
    {
        AssistantStatusLabel.Text = AssistantLabels.Status(library.Assistants, id);
        AssistantStatus.Visibility = AssistantStatusLabel.Text.Length == 0 ? Visibility.Collapsed : Visibility.Visible;
    }

    private async void AssistantStatus_Click(object sender, RoutedEventArgs args)
    {
        if (!ReadyToLeave()) return;
        var jobs = library.Assistants;
        var chat = jobs.Phase(id, false) == AssistantPhase.Idle ||
            (jobs.Active(id, false) && jobs.Phase(id, true) is AssistantPhase.Ready or AssistantPhase.Failed);
        try { await Assistant(chat); }
        catch (OperationCanceledException) { }
        catch (Exception error) { ShowError(error); }
    }

    private static TextBox ReviewText(string exact)
    {
        // Single-line WinUI inputs silently drop text after the first newline.
        // Set the mode before assigning Text, then check the actual control.
        var display = new TextBox
        {
            AcceptsReturn = true,
            TextWrapping = TextWrapping.Wrap,
            IsReadOnly = true,
            IsSpellCheckEnabled = false,
            IsTextPredictionEnabled = false
        };
        display.Text = exact;
        if (display.Text.ReplaceLineEndings("\n") != exact.ReplaceLineEndings("\n"))
            throw new InvalidDataException(Ui.T("Не удалось показать весь текст. Отправка отменена."));
        return display;
    }
    private static (string Text, List<(string Label, int Index)> Links) AssistantHistory(Recording record, bool chat)
    {
        var result = new StringBuilder();
        var links = new List<(string Label, int Index)>();
        var positions = new Dictionary<Guid, int>();
        var phrases = record.Transcript.Phrases;
        for (int i = 0; i < phrases.Count; i++) positions[phrases[i].Id] = i;

        void Cite(string label, JsonElement item)
        {
            if (!item.TryGetProperty("phraseIDs", out var refs) || refs.ValueKind != JsonValueKind.Array) return;
            var seen = new HashSet<Guid>();
            foreach (var p in refs.EnumerateArray())
                if (p.ValueKind == JsonValueKind.String && p.TryGetGuid(out var guid) &&
                    seen.Add(guid) && positions.TryGetValue(guid, out var index))
                    links.Add(($"{label}  ·  {PhraseRow.Clock(phrases[index].Start)}", index));
        }

        if (chat && record.Chat is { ValueKind: JsonValueKind.Array } messages)
        {
            // The newest answer and its citations are visible first.
            int number = messages.GetArrayLength();
            foreach (var item in messages.EnumerateArray().Reverse())
            {
                var label = $"{Ui.T("Ответ")} {number--}";
                result.AppendLine($"{Ui.T("Вы")} · {item.GetProperty("question").GetString()}")
                    .AppendLine(label).AppendLine(item.GetProperty("answer").GetString()).AppendLine();
                Cite(label, item);
            }
        }
        if (!chat && record.Minutes is { ValueKind: JsonValueKind.Object } m)
        {
            if (record.MinutesStale)
                result.AppendLine(Ui.T("Расшифровка изменилась. Проверьте предыдущий протокол.")).AppendLine();
            result.AppendLine(m.GetProperty("summary").GetString());
            int i = 0;
            foreach (var decision in m.GetProperty("decisions").EnumerateArray())
                result.AppendLine().AppendLine($"{Ui.T("Решение")} {++i}").AppendLine(decision.GetString());
            var decisions = i;
            i = 0;
            foreach (var t in m.GetProperty("tasks").EnumerateArray())
                result.AppendLine().AppendLine($"{Ui.T("Задача")} {++i}")
                    .AppendLine($"{t.GetProperty("what")}  {t.GetProperty("who")}  {t.GetProperty("when")}".TrimEnd());
            if (m.TryGetProperty("notes", out var notes) && notes.ValueKind == JsonValueKind.Array)
                foreach (var note in notes.EnumerateArray())
                {
                    var kind = note.GetProperty("kind").GetString();
                    int index = note.GetProperty("index").GetInt32();
                    if (index < 0) continue;
                    if (kind == "decision" && index < decisions) Cite($"{Ui.T("Решение")} {index + 1}", note);
                    if (kind == "task" && index < i) Cite($"{Ui.T("Задача")} {index + 1}", note);
                }
        }
        return (result.ToString().TrimEnd(), links);
    }

    private async Task Assistant(bool chat)
    {
        var jobs = library.Assistants;
        if (jobs.Active(id, chat))
        {
            var progress = new TextBlock { TextWrapping = TextWrapping.Wrap };
            var detail = new TextBlock { TextWrapping = TextWrapping.Wrap, IsTextSelectionEnabled = true };
            var bar = new ProgressBar { IsIndeterminate = true };
            var timer = new DispatcherTimer { Interval = TimeSpan.FromMilliseconds(300) };
            void Render()
            {
                var value = jobs.Progress(id, chat);
                var stage = Ui.T(value.Stage ?? "Ожидание ответа…");
                var parts = value.Total > 0 ? $" · {value.Part}/{value.Total}" : "";
                progress.Text = $"{stage}{parts} · {PhraseRow.Clock(value.Elapsed.TotalSeconds)}";
                detail.Text = value.Summary ?? "";
                bar.IsIndeterminate = value.Total < 2;
                if (value.Total > 1) bar.Value = (value.Part - 1) * 100d / value.Total;
            }
            Render();
            timer.Tick += (_, _) => Render();
            var currentJob = new ContentDialog
            {
                XamlRoot = XamlRoot,
                Title = Ui.T(chat ? "Чат по записи" : "Протокол встречи"),
                Content = new StackPanel
                {
                    Spacing = 10,
                    Children = {
                    progress, bar, new ScrollViewer { MaxHeight=200, Content=detail },
                    new TextBlock { TextWrapping=TextWrapping.Wrap,
                        Text = Ui.T("Запрос выполняется в фоне. Результат появится в редакторе и на карточке записи.") } }
                },
                PrimaryButtonText = Ui.T("Остановить"),
                CloseButtonText = Ui.T("Закрыть")
            };
            void Changed(Guid changed, bool kind)
            {
                if (changed == id && kind == chat && jobs.Phase(id, chat) != AssistantPhase.Running) currentJob.Hide();
            }
            if (jobs.Phase(id, chat) == AssistantPhase.Saving) return;
            jobs.Changed += Changed;
            timer.Start();
            try
            {
                if (await currentJob.ShowAsync() == ContentDialogResult.Primary) jobs.Stop(id, chat);
            }
            finally { timer.Stop(); jobs.Changed -= Changed; }
            return;
        }
        var problem = jobs.Error(id, chat);
        jobs.MarkRead(id, chat);
        var record = Record;
        var (result, targets) = AssistantHistory(record, chat);
        var compare = result.Length != 0;
        if (!compare && rows.Count == 0) throw new InvalidOperationException(Ui.T("Сначала расшифруйте запись."));
        var width = Math.Clamp(XamlRoot.Size.Width - 136, 300, compare ? 960 : 430);
        var content = new StackPanel { Width = width, Spacing = 10 };
        if (problem != null) content.Children.Add(new TextBlock { TextWrapping = TextWrapping.Wrap, Text = AssistantLabels.Problem(problem) });
        // Same virtualized row template, separate selection. Browsing a citation
        // does not dismiss the dialog, alter a draft or start playback.
        var transcript = new ListView
        {
            ItemsSource = rows,
            ItemTemplate = Phrases.ItemTemplate,
            SelectionMode = ListViewSelectionMode.Single
        };
        var listen = new Button { Content = Ui.T("С фразы"), IsEnabled = source != null && rows.Count > 0 };
        if (compare)
        {
            var wide = width >= 680;
            var panes = new Grid { ColumnSpacing = 16, RowSpacing = 10 };
            panes.ColumnDefinitions.Add(new ColumnDefinition());
            panes.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
            if (wide) panes.ColumnDefinitions.Add(new ColumnDefinition());
            else panes.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
            var height = Math.Clamp(XamlRoot.Size.Height - 405, wide ? 195 : 132, wide ? 440 : 180);
            var history = ReviewText(result);
            history.Height = height;
            history.VerticalContentAlignment = VerticalAlignment.Top;
            Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(history, Ui.T(chat ? "Чат" : "Протокол"));
            panes.Children.Add(history);
            var right = new StackPanel { Spacing = 6 };
            Grid.SetColumn(right, wide ? 1 : 0);
            Grid.SetRow(right, wide ? 0 : 1);
            var controls = new Grid { ColumnSpacing = 8 };
            controls.ColumnDefinitions.Add(new ColumnDefinition());
            controls.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
            Grid.SetColumn(listen, 1);
            controls.Children.Add(listen);
            if (targets.Count > 0)
            {
                var jump = new ComboBox
                {
                    HorizontalAlignment = HorizontalAlignment.Stretch,
                    PlaceholderText = Ui.T("Источники"),
                    ItemsSource = targets.Select(t => t.Label).ToArray()
                };
                Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(jump, Ui.T("Источники"));
                jump.SelectionChanged += (_, _) =>
                {
                    if (jump.SelectedIndex < 0) return;
                    int i = targets[jump.SelectedIndex].Index;
                    if (i >= rows.Count) return;
                    transcript.SelectedIndex = i;
                    transcript.ScrollIntoView(rows[i]);
                };
                transcript.SelectionChanged += (_, _) =>
                {
                    if (jump.SelectedIndex >= 0 && targets[jump.SelectedIndex].Index != transcript.SelectedIndex)
                        jump.SelectedIndex = -1;
                };
                transcript.Loaded += (_, _) => jump.SelectedIndex = 0;
                controls.Children.Add(jump);
            }
            else
            {
                controls.Children.Add(new TextBlock { Text = Ui.T("Расшифровка"), VerticalAlignment = VerticalAlignment.Center });
                if (rows.Count > 0) transcript.SelectedIndex = 0;
            }
            transcript.Height = height - 40;
            Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(transcript, Ui.T("Расшифровка"));
            right.Children.Add(controls);
            right.Children.Add(transcript);
            panes.Children.Add(right);
            content.Children.Add(panes);
            listen.Click += (_, _) =>
            {
                if (PlaybackGuard.Active || Player.MediaPlayer is not { } player || source == null || disposed) return;
                if (player.PlaybackSession.PlaybackState == Windows.Media.Playback.MediaPlaybackState.Playing)
                {
                    player.Pause();
                    return;
                }
                int index = transcript.SelectedIndex;
                if (index < 0 || index >= record.Transcript.Phrases.Count) return;
                SeekTo(record.Transcript.Phrases[index].Start);
                player.Play();
            };
            transcript.SelectionChanged += (_, _) => Player.MediaPlayer?.Pause();
        }
        var prompt = new TextBox { PlaceholderText = Ui.T("Вопрос о записи"), MaxLength = 2000 };
        using var connection = await AssistantConnection.Create(library);
        if (disposed) return;
        if (chat)
        {
            if (record.Chat is { ValueKind: JsonValueKind.Array } messages && messages.GetArrayLength() > 0)
            {
                var answers = messages.EnumerateArray().Reverse().Select(m => m.GetProperty("answer").GetString() ?? "").ToList();
                var choice = new ComboBox
                {
                    ItemsSource = Enumerable.Range(1, answers.Count).Reverse()
                    .Select(i => $"{Ui.T("Ответ")} {i}").ToList(),
                    SelectedIndex = 0
                };
                var copy = new Button { Content = Ui.T("Скопировать ответ") };
                copy.Click += (_, _) =>
                {
                    try
                    {
                        var data = new DataPackage();
                        data.SetText(answers[choice.SelectedIndex]);
                        Clipboard.SetContent(data);
                        copy.Content = Ui.T("Скопировано");
                    }
                    catch (Exception) { copy.Content = Ui.T("Не удалось скопировать ответ."); }
                };
                choice.SelectionChanged += (_, _) => copy.Content = Ui.T("Скопировать ответ");
                content.Children.Add(new StackPanel { Orientation = Orientation.Horizontal, Spacing = 10, Children = { choice, copy } });
            }
            else
            {
                foreach (var sample in new[] { "О чём договорились?", "Кто за что отвечает и какие сроки назвали?", "Что осталось нерешённым?" })
                {
                    var question = new HyperlinkButton { Content = Ui.T(sample), Padding = new Thickness(0, 2, 0, 2) };
                    question.Click += (_, _) => { prompt.Text = Ui.T(sample); prompt.Focus(FocusState.Programmatic); };
                    content.Children.Add(question);
                }
            }
            content.Children.Add(prompt);
        }
        var mask = new CheckBox { Content = Ui.T("Заменить подписи спикеров номерами"), IsChecked = Ui.Settings.masked };
        if (compare)
            content.Children.Add(new Expander
            {
                Header = Ui.T("Настройки отправки"),
                Content = connection.Panel,
                HorizontalAlignment = HorizontalAlignment.Stretch,
                HorizontalContentAlignment = HorizontalAlignment.Stretch
            });
        else content.Children.Add(connection.Panel);
        content.Children.Add(mask);
        var d = new ContentDialog
        {
            XamlRoot = XamlRoot,
            Title = Ui.T(chat ? "Чат по записи" : "Протокол встречи"),
            Content = new ScrollViewer
            {
                Content = content,
                MaxHeight = Math.Max(220, XamlRoot.Size.Height - 200),
                HorizontalScrollBarVisibility = ScrollBarVisibility.Disabled,
                VerticalScrollBarVisibility = ScrollBarVisibility.Auto
            },
            PrimaryButtonText = Ui.T("Проверить текст"),
            IsPrimaryButtonEnabled = rows.Count > 0,
            SecondaryButtonText = compare && rows.Count > 0 ? Ui.T("К реплике") : "",
            CloseButtonText = Ui.T("Закрыть")
        };
        if (compare) d.Resources["ContentDialogMaxWidth"] = 1060d;
        var clear = false;
        if (chat && compare)
        {
            var clearButton = new Button { Content = Ui.T("Очистить чат…") };
            clearButton.Click += (_, _) => { clear = true; d.Hide(); };
            content.Children.Add(clearButton);
        }
        void RefreshListen(object? sender, object args)
        {
            if (!disposed && Player.MediaPlayer is { } player)
            {
                listen.IsEnabled = !PlaybackGuard.Active && transcript.SelectedIndex >= 0 && source != null;
                listen.Content = Ui.T(player.PlaybackSession.PlaybackState == Windows.Media.Playback.MediaPlaybackState.Playing
                    ? "Пауза" : "С фразы");
            }
        }
        ContentDialogResult action;
        if (compare) clock.Tick += RefreshListen;
        try { action = await d.ShowAsync(); }
        finally
        {
            if (compare) clock.Tick -= RefreshListen;
            if (!disposed) Player.MediaPlayer?.Pause();
        }
        if (disposed) return;
        var masked = mask.IsChecked == true;
        if (masked != Ui.Settings.masked) await Ui.SavePreferences(p => p with { masked = masked });
        if (clear)
        {
            if (await Confirm("Очистить чат этой записи?",
                Ui.T("Вопросы и ответы удалятся с этого компьютера. Расшифровка и протокол сохранятся."),
                "Очистить чат"))
                await library.ClearChatAsync(record);
            else if (!disposed) await Assistant(true);
            return;
        }
        if (action == ContentDialogResult.Secondary)
        {
            var index = transcript.SelectedIndex;
            if (index < 0 || index >= rows.Count) return;
            Phrases.SelectedIndex = index;
            Phrases.ScrollIntoView(rows[index]);
            PlayPhrase_Click(this, new RoutedEventArgs());
            return;
        }
        if (action != ContentDialogResult.Primary) return;
        if (chat && string.IsNullOrWhiteSpace(prompt.Text)) throw new InvalidOperationException(Ui.T("Введите вопрос."));
        await connection.Persist();
        if (disposed) return;
        var target = connection.Target;
        var request = new Dictionary<string, object>
        {
            ["id"] = id,
            ["action"] = "preview",
            ["provider"] = target,
            ["model"] = connection.ModelId,
            ["effort"] = connection.Effort,
            ["masked"] = masked,
            ["question"] = chat ? prompt.Text : "",
            ["english"] = Ui.English
        };
        var preview = await DesktopWorker.RunAsync<JsonElement>(library.Root, request);
        if (disposed) return;
        var messagesToSend = preview.GetProperty("messages");
        var indexToSend = 0;
        foreach (var message in messagesToSend.EnumerateArray())
        {
            indexToSend++;
            var exact = $"{preview.GetProperty("instruction")}\n\n{message.GetString()}";
            var body = ReviewText(exact);
            body.Width = 420;
            body.Height = Math.Clamp(XamlRoot.Size.Height - 350, 120, 370);
            if (!await Confirm($"{target} · {connection.ModelLabel} · {indexToSend}/{messagesToSend.GetArrayLength()}", new StackPanel
            {
                Spacing = 8,
                Children = {
                new TextBlock { Text = Ui.T("Проверьте личные сведения. Запросы будут отправлены после подтверждения всех частей. Медиа останутся на компьютере."), TextWrapping = TextWrapping.Wrap }, body }
            },
                indexToSend == messagesToSend.GetArrayLength() ? $"{Ui.T("Отправить")}: {target}" : Ui.T("Подтвердить часть"))) return;
            if (disposed) return;
            if (body.Text.ReplaceLineEndings("\n") != exact.ReplaceLineEndings("\n"))
                throw new InvalidDataException(Ui.T("Не удалось показать весь текст. Отправка отменена."));
        }
        request["confirmations"] = indexToSend;
        request["action"] = "send"; request["approved"] = preview;
        request["key"] = connection.ReadKey();
        request["progress"] = true;
        var root = library.Root;
        var dispatcher = DispatcherQueue;
        var jobId = id;
        _ = jobs.Start(record, chat, token => DesktopWorker.RunAsync<JsonElement>(root, request, token,
            progress => dispatcher.TryEnqueue(() => jobs.Report(jobId, chat, token, progress))));
    }
}
