using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using static Zvukopis.Ui;

namespace Zvukopis;

internal sealed partial class CoreLibrary
{
    private ModelDownloads? modelJobs;
    internal ModelDownloads ModelJobs => modelJobs ??= new ModelDownloads(this);
}

internal sealed class ModelDownloads(CoreLibrary library)
{
    internal sealed class Transfer
    {
        internal CancellationTokenSource? Cancellation;
        internal Task Completion = Task.CompletedTask;
        internal double Fraction;
        internal bool Busy;
        internal bool? Installed;
        internal string? Error;
    }

    private readonly Dictionary<string, Transfer> items = new();
    internal event Action? Changed;
    internal int Active => items.Values.Count(t => t.Busy);
    internal Transfer Get(string id)
    {
        if (!items.TryGetValue(id, out var value)) items[id] = value = new Transfer();
        return value;
    }

    internal async Task StopAllAsync()
    {
        var running = items.Values.Where(t => t.Busy).ToArray();
        foreach (var item in running) item.Cancellation?.Cancel();
        await Task.WhenAll(running.Select(t => t.Completion));
    }

    internal void Start(ModelInfo model, bool remove = false, string? path = null)
    {
        var item = Get(model.Id);
        if (item.Busy) return;
        item.Completion = Run();
        async Task Run()
        {
            bool download = !remove && path == null;
            using var stop = new CancellationTokenSource();
            item.Busy = true;
            item.Error = null;
            item.Cancellation = download ? stop : null;
            item.Fraction = 0;
            Changed?.Invoke();
            try
            {
                if (download)
                {
                    await library.InstallAsync(model, new Progress<double>(fraction =>
                    {
                        if (item.Cancellation != stop || stop.IsCancellationRequested) return;
                        var next = Math.Clamp(fraction, 0, 1);
                        if (next < 1 && next - item.Fraction < .003) return;
                        item.Fraction = next;
                        Changed?.Invoke();
                    }), stop.Token);
                    _ = Metric("modelInstall", true);
                }
                else
                {
                    if (remove && library.Document.Recordings.Any(r => r.Status == "В очереди"))
                        throw new InvalidDataException("Дождитесь окончания обработки.");
                    await DesktopWorker.RunAsync<bool>(library.Root, new {
                        action = remove ? "remove_model" : "local_model", model = model.Id, path, confirmed = remove
                    });
                }
                item.Installed = !remove;
            }
            catch (Exception error)
            {
                item.Error = stop.IsCancellationRequested ? "Загрузка отменена" : error.Message;
            }
            finally
            {
                item.Cancellation = null;
                item.Busy = false;
                Changed?.Invoke();
            }
        }
    }
}

public sealed partial class LibraryPage
{
    private void Downloads_Click(object sender, RoutedEventArgs e) => ShowModels();

    private void RefreshDownloads()
    {
        if (disposed) return;
        var count = library.ModelJobs.Active;
        DownloadStatus.Content = $"{T("Загрузки")} · {count}";
        DownloadStatus.Visibility = count > 0 ? Visibility.Visible : Visibility.Collapsed;
    }
}

internal sealed class ModelsDialog(CoreLibrary library)
{
    private readonly List<Action> refresh = new();
    private sealed record Candidate(string model, string path);
    private readonly Dictionary<string, string> found = new();
    private bool closed;

    internal async Task ShowAsync(XamlRoot root)
    {
        var panel = new StackPanel { Width = Math.Clamp(root.Size.Width - 124, 360, 660), Spacing = 10 };
        var checking = new TextBlock { Text = T("Проверяем файлы…") };
        panel.Children.Add(checking);
        var dialog = new ContentDialog
        {
            XamlRoot = root, Title = T("Модели"), Content = new ScrollViewer {
                Content = panel, MaxHeight = Math.Clamp(root.Size.Height - 215, 210, 554),
                VerticalScrollBarVisibility = ScrollBarVisibility.Auto,
                HorizontalScrollBarVisibility = ScrollBarVisibility.Disabled
            }, CloseButtonText = T("Готово")
        };
        dialog.Resources["ContentDialogMaxWidth"] = 760d;
        dialog.Opened += async (_, _) =>
        {
            try
            {
                var models = await library.ModelsAsync();
                if (closed) return;
                panel.Children.Remove(checking);
                void Group(string title, bool speech)
                {
                    var heading = new TextBlock { Text = title, FontSize = 18,
                        FontWeight = Microsoft.UI.Text.FontWeights.SemiBold,
                        Margin = new Thickness(0, speech ? 0 : 10, 0, 0) };
                    panel.Children.Add(heading);
                    if (speech)
                    {
                        var intro = new TextBlock { TextWrapping = TextWrapping.Wrap, Opacity = .82 };
                        panel.Children.Add(intro);
                        void Explain()
                        {
                            var installed = models.Any(m => m.Speech && m.Installed);
                            heading.Text = installed ? title : T("Выберите модель распознавания");
                            intro.Text = T(installed ? "Выбранная модель будет использоваться при импорте. Распознавание работает без интернета."
                                                   : "Для начала скачайте одну модель речи с Hugging Face. Аудио и видео останутся на компьютере.");
                        }
                        refresh.Add(Explain);
                        Explain();
                    }
                    var list = new StackPanel();
                    foreach (var model in models.Where(m => m.Speech == speech))
                    {
                        if (list.Children.Count > 0) list.Children.Add(new Border { Height = 1,
                            Background = (Microsoft.UI.Xaml.Media.Brush)Application.Current.Resources["DividerStrokeColorDefaultBrush"] });
                        list.Children.Add(Row(model));
                    }
                    panel.Children.Add(new Border { Child = list, CornerRadius = new CornerRadius(9),
                        Padding = new Thickness(14, 0, 14, 0),
                        Background = (Microsoft.UI.Xaml.Media.Brush)Application.Current.Resources["CardBackgroundFillColorDefaultBrush"] });
                }
                Group(T("Распознавание речи"), true);
                Group(T("Дополнительно"), false);
                try
                {
                    var matches = await DesktopWorker.RunAsync<Candidate[]>(library.Root, new { action = "find_models" });
                    if (closed) return;
                    foreach (var item in matches) found[item.model] = item.path;
                    RefreshAll();
                }
                catch (Exception) { App.Trace("discovery-unavailable"); }
            }
            catch { panel.Children.Clear(); checking.Text = "Не удалось проверить модели. Проверьте папку медиатеки."; panel.Children.Add(checking); }
        };
        void RefreshAll() { if (!closed) foreach (var run in refresh) run(); }
        library.ModelJobs.Changed += RefreshAll;
        try { await dialog.ShowAsync(); }
        finally
        {
            closed = true;
            library.ModelJobs.Changed -= RefreshAll;
            refresh.Clear();
        }
    }

    private Grid Row(ModelInfo model)
    {
        var grid = new Grid { ColumnSpacing = 12, MinHeight = 64, Padding = new Thickness(0, 8, 0, 8) };
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        grid.ColumnDefinitions.Add(new ColumnDefinition());
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(118) });
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(36) });
        grid.Children.Add(new FontIcon { Glyph = model.Speech ? "\uE8D6" :
            model.Id == "pyannote-community-1" ? "\uE716" : "\uE720", FontSize = 20,
            Foreground = (Microsoft.UI.Xaml.Media.Brush)Application.Current.Resources["AccentTextFillColorPrimaryBrush"] });
        var body = new StackPanel { Spacing = 3, VerticalAlignment = VerticalAlignment.Center };
        var label = new TextBlock { Text = T(model.Title), FontWeight = Microsoft.UI.Text.FontWeights.SemiBold, TextWrapping = TextWrapping.Wrap };
        var detail = new TextBlock
        {
            FontSize = 13, TextWrapping = TextWrapping.Wrap,
            HorizontalAlignment = HorizontalAlignment.Left,
            Opacity = 0.78
        };
        var bar = new ProgressBar { Maximum = 1, Visibility = Visibility.Collapsed };
        body.Children.Add(label);
        body.Children.Add(detail);
        body.Children.Add(bar);
        Grid.SetColumn(body, 1);
        grid.Children.Add(body);
        var size = new TextBlock { Text = model.Size, Opacity = .8, VerticalAlignment = VerticalAlignment.Center, FontSize = 13 };
        Grid.SetColumn(size, 2);
        grid.Children.Add(size);
        var button = new Button { HorizontalAlignment = HorizontalAlignment.Stretch, VerticalAlignment = VerticalAlignment.Center };
        Grid.SetColumn(button, 3);
        grid.Children.Add(button);
        var state = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 6,
            HorizontalAlignment = HorizontalAlignment.Center, VerticalAlignment = VerticalAlignment.Center };
        state.Children.Add(new FontIcon { Glyph = "\uE73E", FontSize = 14,
            Foreground = (Microsoft.UI.Xaml.Media.Brush)Application.Current.Resources["SystemFillColorSuccessBrush"] });
        state.Children.Add(new TextBlock { Text = T(model.Speech ? "Выбрана" : "Готово") });
        Grid.SetColumn(state, 3);
        grid.Children.Add(state);
        var transfer = library.ModelJobs.Get(model.Id);
        if (!transfer.Busy) transfer.Installed = model.Installed;
        var file = new Button { Style = (Style)Application.Current.Resources["SubtleButtonStyle"], Padding = new Thickness(6) };
        Grid.SetColumn(file, 4);
        grid.Children.Add(file);
        var remove = new MenuFlyoutItem { Text = T("Удалить модель") + " · " + T(model.Title) };
        var removal = new MenuFlyout { Items = { remove } };
        remove.Click += (_, _) => library.ModelJobs.Start(model, remove: true);
        var useFound = new Button { Content = T("Скопировать найденную модель"), Visibility = Visibility.Collapsed };
        body.Children.Add(useFound);
        useFound.Click += (_, _) =>
        {
            if (found.TryGetValue(model.Id, out var path)) library.ModelJobs.Start(model, path: path);
        };
        file.Click += async (_, _) =>
        {
            if (model.Installed || transfer.Busy) return;
            try
            {
                var picker = new Windows.Storage.Pickers.FileOpenPicker();
                picker.FileTypeFilter.Add(".gguf");
                if (model.Id == "silero-vad-v6.3") picker.FileTypeFilter.Add(".jit");
                WinRT.Interop.InitializeWithWindow.Initialize(picker, App.WindowHandle);
                var path = (await picker.PickSingleFileAsync())?.Path;
                if (!closed && path != null && !model.Installed) library.ModelJobs.Start(model, path: path);
            }
            catch (Exception error) { detail.Text = T(error.Message); }
        };
        void Refresh()
        {
            if (transfer.Installed is bool installed) model.Installed = installed;
            file.IsEnabled = !transfer.Busy;
            file.Visibility = model.Installed || model.Id != "pyannote-community-1" ? Visibility.Visible : Visibility.Collapsed;
            if (file.Content is not SymbolIcon icon || icon.Symbol != (model.Installed ? Symbol.Delete : Symbol.OpenFile))
                file.Content = new SymbolIcon(model.Installed ? Symbol.Delete : Symbol.OpenFile);
            file.Flyout = model.Installed ? removal : null;
            var help = T(model.Installed ? "Удалить модель" : "Установить из файла…");
            ToolTipService.SetToolTip(file, help);
            Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(file, help);
            var selected = library.SpeechModel == model.Id;
            var ready = model.Installed && (!model.Speech || selected) && !transfer.Busy;
            state.Visibility = ready ? Visibility.Visible : Visibility.Collapsed;
            button.Visibility = ready ? Visibility.Collapsed : Visibility.Visible;
            bar.Visibility = transfer.Busy ? Visibility.Visible : Visibility.Collapsed;
            var local = found.GetValueOrDefault(model.Id);
            useFound.Visibility = !transfer.Busy && !model.Installed && local != null ? Visibility.Visible : Visibility.Collapsed;
            if (transfer.Busy)
            {
                var rate = transfer.Fraction;
                bar.Value = rate;
                bar.IsIndeterminate = rate == 0 || rate == 1;
                button.Content = T(transfer.Cancellation == null ? "Обработка…" : "Отменить");
                button.IsEnabled = transfer.Cancellation is { IsCancellationRequested: false };
                detail.Text = transfer.Cancellation == null ? T("Проверяем файлы…") :
                    rate == 0 ? T("Подключение…") : rate >= 1 ? T("Проверка SHA-256…") :
                    $"{T("Загрузка")} · {rate:P0} · {model.Bytes * rate / 1e6:F1} {T("МБ")}";
            }
            else
            {
                detail.Text = T(transfer.Error ?? model.Detail);
                if (!model.Installed && local != null) detail.Text += "\n" + local;
                button.IsEnabled = model.Installed || model.Downloadable;
                button.Content = T(model.Installed ? "Выбрать" : "Скачать");
            }
            Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(button, $"{button.Content} · {model.Title}");
        }
        refresh.Insert(0, Refresh);
        Refresh();
        button.Click += async (_, _) =>
        {
            if (transfer.Busy) { transfer.Cancellation?.Cancel(); button.IsEnabled = false; return; }
            if (!model.Installed) { library.ModelJobs.Start(model); return; }
            try
            {
                await library.CommitAsync(doc => doc.SelectedModel = model.Id);
                transfer.Error = null;
            }
            catch { transfer.Error = "Не удалось сохранить выбор."; }
            if (!closed) foreach (var update in refresh) update();
        };
        return grid;
    }
}
