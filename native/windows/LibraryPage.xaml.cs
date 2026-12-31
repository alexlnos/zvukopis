using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Media.Imaging;
using System;
using System.IO;
using System.Windows.Input;
using Windows.Storage.Pickers;
using static Zvukopis.Ui;

namespace Zvukopis;

public sealed partial class LibraryPage : Page
{
    private readonly CoreLibrary library;
    private readonly RecognitionQueue recognitionQueue;
    private LibraryDestination destination = new("all", null);
    private string query = "";
    private string order = "date";
    private bool disposed;

    private List<RecordingCard> Cards { get; set; } = new();
    private readonly Dictionary<string, BitmapImage?> covers = new();
    internal CoreLibrary SharedLibrary => library;

    internal void RefreshFromEditor()
    {
        if (!disposed && Visibility == Visibility.Visible) RefreshCards();
    }

    internal LibraryPage(CoreLibrary sharedLibrary)
    {
        InitializeComponent();
        AllowDrop = true;
        SizeChanged += AdaptLibrary;
        DragOver += Import_DragOver;
        Drop += Import_Drop;
        library = sharedLibrary;
        RestoreAppearance();
        library.ModelJobs.Changed += RefreshDownloads;
        library.Assistants.Changed += AssistantChanged;
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(ProjectButton, T("Действия с проектом"));
        ToolTipService.SetToolTip(ProjectButton, T("Действия с проектом"));
        var dispatcher = DispatcherQueue;
        recognitionQueue = new RecognitionQueue(library, (id, result, error) =>
        {
            var applied = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
            if (!dispatcher.TryEnqueue(async () =>
            {
                try
                {
                    if (!disposed) await ApplyRecognitionAsync(id, result, error);
                }
                catch (Exception ex) { ShowError(ex); }
                finally { applied.TrySetResult(); }
            })) applied.TrySetResult();
            return applied.Task;
        });
        Gallery.ItemTemplate = (DataTemplate)Resources["RecordingTemplate"];
        RecordList.ItemTemplate = (DataTemplate)Resources["RowTemplate"];
        Gallery.Loaded += (_, _) => App.Trace($"gallery-loaded {Gallery.ActualWidth}x{Gallery.ActualHeight}");
        App.Trace("before-refresh");
        RefreshCards();
        ResumeJobs();
        progressTimer.Tick += RefreshProgress;
        progressTimer.Start();
        Loaded += (_, _) => InitRecordingTray();
        Loaded += FirstRecovery;
        App.Trace("after-refresh");
        Unloaded += (_, _) =>
        {
            disposed = true;
            library.ModelJobs.Changed -= RefreshDownloads;
            library.Assistants.Changed -= AssistantChanged;
            updateTimer.Stop();
            progressTimer.Stop();
            recognitionQueue.Dispose();
            library.Dispose();
        };
    }

    private void RefreshCards()
    {
        RefreshNavigation();
        var projects = new Dictionary<Guid, string>();
        foreach (var item in library.Document.Projects) projects.TryAdd(item.Id, item.Name);
        var unassigned = T("Без проекта");
        // Replace the view once, sharing the three packaged bitmaps. Adding
        // thousands of individual items feeds a layout event per recording.
        var next = new List<RecordingCard>();
        foreach (var record in destination.Filter(library.Document, query, order, library.Assistants))
        {
            var project = record.ProjectId is Guid id ? projects.GetValueOrDefault(id) : null;
            var path = library.Cover(record);
            if (!covers.TryGetValue(path, out var cover))
                covers[path] = cover = File.Exists(path) ? new BitmapImage(new Uri(Path.GetFullPath(path))) : null;
            next.Add(new RecordingCard(record, project ?? unassigned, cover, ToggleFavorite,
                AssistantLabels.Status(library.Assistants, record.Id), query));
        }
        Cards = next;
        if (ListButton.IsChecked == true) RecordList.ItemsSource = Cards;
        else Gallery.ItemsSource = Cards;
        App.Trace($"cards={Cards.Count}; source={(Gallery.ItemsSource is System.Collections.ICollection items ? items.Count : -1)}");
        Heading.Text = query.Trim().Length > 0 ? $"{T("Найдено")}: {Cards.Count}" :
            destination.Kind == "project" ? Title(destination) : T(Title(destination));
        ProjectButton.Visibility = destination.ProjectId == null ? Visibility.Collapsed : Visibility.Visible;
        ProjectButton.Flyout = destination.ProjectId is Guid selected ? ProjectMenu(selected) : null;
        UpdateLayoutMode();
        EmptyState.Visibility = Cards.Count == 0 ? Visibility.Visible : Visibility.Collapsed;
        EmptyState.Text = query.Trim().Length > 0
            ? "Ничего не найдено\nПроверьте название или фразу из записи."
            : destination.Kind switch
            {
                "favorites" => "В избранном пока пусто\nПоставьте звезду на обложке нужной записи.",
                "queue" => "Очередь пуста",
                "unassigned" => "Все записи распределены по проектам",
                "project" => "В проекте пока нет записей\nНажмите «Импорт», чтобы добавить аудио или видео.",
                _ => "Добавьте первую запись\nСкачайте модель в разделе «Модели», затем нажмите «Импорт».",
            };
        if (English) EmptyState.Text = string.Join("\n", EmptyState.Text.Split('\n').Select(T));
    }

    private void Layout_Click(object sender, RoutedEventArgs e)
    {
        var list = ReferenceEquals(sender, ListButton);
        GridButton.IsChecked = !list;
        ListButton.IsChecked = list;
        Gallery.ItemsSource = list ? null : Cards;
        RecordList.ItemsSource = list ? Cards : null;
        UpdateLayoutMode();
        RememberAppearance();
    }

    private void UpdateLayoutMode()
    {
        var list = ListButton.IsChecked == true;
        Gallery.Visibility = Cards.Count > 0 && !list ? Visibility.Visible : Visibility.Collapsed;
        RecordList.Visibility = Cards.Count > 0 && list ? Visibility.Visible : Visibility.Collapsed;
    }

    private void RefreshNavigation()
    {
        var records = library.Document.Recordings;
        Navigation.MenuItems.Clear();
        AddNavigation("Все записи", Symbol.Library, new("all", null), records.Count);
        AddNavigation("Избранное", Symbol.Favorite, new("favorites", null), records.Count(record => record.Favorite == true));
        AddNavigation("Очередь", Symbol.List, new("queue", null),
            records.Count(record => record.Status != "Готово" || library.Assistants.InQueue(record.Id)));
        AddNavigation("Без проекта", Symbol.Home, new("unassigned", null), records.Count(record => record.ProjectId is null));
        Navigation.MenuItems.Add(new NavigationViewItemHeader { Content = T("Проекты") });
        var counts = records.Where(r => r.ProjectId.HasValue).CountBy(r => r.ProjectId!.Value).ToDictionary();
        foreach (var project in library.Document.Projects)
        {
            var destination = new LibraryDestination("project", project.Id);
            var entry = AddNavigation(project.Name, Symbol.Folder, destination, counts.GetValueOrDefault(project.Id));
            entry.ContextFlyout = ProjectMenu(project.Id);
            entry.Icon = new SymbolIcon(Symbol.Folder) { Foreground = ProjectBrush(project.Color) };
        }
        Navigation.MenuItems.Add(new NavigationViewItem
        {
            Content = T("Создать проект"), Icon = new SymbolIcon(Symbol.Add), Tag = "new-project"
        });
        Navigation.FooterMenuItems.Clear();
        Navigation.FooterMenuItems.Add(new NavigationViewItem
        {
            Content = T("Модели"),
            Icon = new SymbolIcon(Symbol.Download),
            Tag = "models",
        });
        Navigation.FooterMenuItems.Add(new NavigationViewItem
        {
            Content = T("Настройки"), Icon = new SymbolIcon(Symbol.Setting), Tag = "preferences"
        });
        Navigation.SelectedItem = Navigation.MenuItems.FirstOrDefault(item =>
            item is NavigationViewItem navigationItem && Equals(navigationItem.Tag, destination));
    }

    private NavigationViewItem AddNavigation(string title, Symbol icon, LibraryDestination destination, int count)
    {
        if (destination.Kind != "project") title = T(title);
        var entry = new NavigationViewItem
        {
            Content = count > 0 ? $"{title}  ·  {count}" : title,
            Icon = new SymbolIcon(icon),
            Tag = destination,
        };
        Navigation.MenuItems.Add(entry);
        return entry;
    }

    private string Title(LibraryDestination destination) => destination.Kind switch
    {
        "favorites" => "Избранное",
        "queue" => "Очередь",
        "unassigned" => "Без проекта",
        "project" => library.Document.Projects.FirstOrDefault(project => project.Id == destination.ProjectId)?.Name ?? "Записи",
        _ => "Все записи",
    };

    internal void ResumeJobs()
    {
        foreach (var record in library.Document.Recordings.Where(record => record.Status == "В очереди").ToArray())
        {
            recognitionQueue.Enqueue(record);
        }
    }

    private async Task ApplyRecognitionAsync(Guid id, ProcessedFile? result, string? error)
    {
        var committedResult = false;
        await library.CommitAsync(document =>
        {
            var record = document.Edit(id);
            if (record.Status != "В очереди") return;
            if (result is not null)
            {
                record.Media = result.Media;
                record.Transcript = result.Transcript;
                record.FileCreated = result.FileCreated;
                record.Status = "Готово";
                record.Failure = result.SpeakerError;
                record.Diarize = result.Transcript.Names.Count > 0;
                committedResult = true;
            }
            else
            {
                record.Status = "Ошибка";
                record.Failure = error?.StartsWith("media tool failed", StringComparison.Ordinal) == true
                    ? "Не удалось прочитать файл. Проверьте, открывается ли он в плеере, и повторите импорт."
                    : error ?? "Ошибка обработки";
            }
        });
        _ = Metric("transcription", result != null, result?.Media.Duration);
        if (committedResult && !disposed) CompletionAlerts.Show("Расшифровка готова.");
        App.RootWindow?.RefreshMeeting(id);
        if (!disposed) RefreshCards();
        // The recognition worker waits for this commit. A dialog must never
        // hold up the worker or delay the next import.
        if (committedResult && CanPresentQueueResult("queue"))
            DispatcherQueue.TryEnqueue(Microsoft.UI.Dispatching.DispatcherQueuePriority.Low,
                () => _ = PresentQueueResult(id));
    }

    [System.Runtime.InteropServices.DllImport("user32.dll")]
    private static extern nint GetForegroundWindow();

    private bool CanPresentQueueResult(string section) =>
        !disposed && IsLoaded && IsEnabled && Visibility == Visibility.Visible &&
        destination.Kind == section && string.IsNullOrWhiteSpace(query) &&
        !RecordingActive && !PlaybackGuard.Active &&
        App.RootWindow is { CanInstallUpdate: true } && GetForegroundWindow() == App.WindowHandle &&
        !VisualTreeHelper.GetOpenPopupsForXamlRoot(XamlRoot).Any(p => p.IsOpen) &&
        !library.Document.Recordings.Any(r => r.Status == "В очереди");

    private async Task PresentQueueResult(Guid id)
    {
        if (!CanPresentQueueResult("queue")) return;
        try
        {
            var record = library.Document.Recordings.FirstOrDefault(r => r.Id == id);
            if (record is not { Status: "Готово", Media: not null }) return;
            ShowAll();
            App.Trace("queue-complete");
            if (record is { Capture: null, Media.Original: not null })
            {
                await OriginalAndCopy(id, fromQueue: true);
                record = library.Document.Recordings.FirstOrDefault(r => r.Id == id);
            }
            if (record is { Status: "Готово", Media: not null } && CanPresentQueueResult("all"))
                await Preview(record, false, fromQueue: true);
        }
        catch (OperationCanceledException) { }
        catch (Exception error)
        {
            if (CanPresentQueueResult("all")) ShowError(error);
        }
    }

    private void Search_TextChanged(AutoSuggestBox sender, AutoSuggestBoxTextChangedEventArgs args)
    {
        query = sender.Text;
        RefreshCards();
    }

    private async void Navigation_ItemInvoked(NavigationView sender, NavigationViewItemInvokedEventArgs args)
    {
        if (args.InvokedItemContainer is not NavigationViewItem item) return;
        if (Equals(item.Tag, "preferences"))
        {
            try { await PreferencesDialog(); }
            catch (Exception ex) { ShowError(ex); }
            RefreshNavigation();
            return;
        }
        if (Equals(item.Tag, "new-project"))
        {
            try { await EditProject(null); }
            catch (Exception ex) { ShowError(ex); }
            RefreshCards();
            return;
        }
        if (Equals(item.Tag, "models"))
        {
            ShowModels();
            return;
        }
        if (item.Tag is LibraryDestination selected)
        {
            destination = selected;
            RefreshCards();
        }
    }

    private void Sort_Click(object sender, RoutedEventArgs e)
    {
        if (sender is not MenuFlyoutItem item) return;
        order = item.Tag?.ToString() ?? "date";
        SortButton.Content = item.Text;
        RefreshCards();
        RememberAppearance();
    }

    private async void ToggleFavorite(Guid id)
    {
        try
        {
            await library.ToggleFavoriteAsync(id);
            RefreshCards();
        }
        catch (Exception error)
        {
            ShowError(error);
        }
    }

    private async void Gallery_ItemClick(object sender, ItemClickEventArgs e)
    {
        if (e.ClickedItem is not RecordingCard card) return;
        try
        {
            var item = card.Record;
            if (item.Status == "Готово" || (item.Capture != null && item.Media != null))
                App.RootWindow?.OpenEditor(item.Id, start: InitialPlayback(item));
            else if (item.Status is "Ошибка" or "Черновик" or "Отменено")
                await ConfigureImport(item);
        }
        catch (Exception ex) { ShowError(ex); }
    }

    private async void ShowModels()
    {
        try { await new ModelsDialog(library).ShowAsync(XamlRoot); }
        catch (Exception error) { ShowError(error); }
        RefreshNavigation();
    }

    private async void ShowError(Exception error)
    {
        if (disposed || XamlRoot is null) return;
        var dialog = new ContentDialog
        {
            XamlRoot = XamlRoot,
            Title = T("Звукопись"),
            Content = T(error.Message),
            CloseButtonText = "OK",
        };
        try { await dialog.ShowAsync(); }
        catch (System.Runtime.InteropServices.COMException) { App.Trace("dialog-busy"); }
    }
}

public sealed class RecordingCard : System.ComponentModel.INotifyPropertyChanged
{
    public event System.ComponentModel.PropertyChangedEventHandler? PropertyChanged;
    public string FavoriteLabel => T("Избранное");
    public string ActionsLabel => T("Действия");
    internal Recording Record { get; }
    public string Title => Record.Title;
    private readonly string originalDetail;
    public string Detail { get; private set; }
    public string Hit { get; }
    public Visibility HitVisibility => Hit == "" ? Visibility.Collapsed : Visibility.Visible;
    internal void SetProgress(double? fraction)
    {
        var label = fraction.HasValue ? $"{T("Расшифровка")} · {fraction.Value:P0} · {originalDetail}" : originalDetail;
        if (Detail == label) return;
        Detail = label;
        PropertyChanged?.Invoke(this, new(nameof(Detail)));
    }
    public BitmapImage? Cover { get; }
    public string FavoriteGlyph => Record.Favorite == true ? "\uE735" : "\uE734";
    public Brush FavoriteColor => new SolidColorBrush(Record.Favorite == true ? Microsoft.UI.Colors.Gold : Microsoft.UI.Colors.White);
    public string MediaIcon => Record.Media?.Video == true ? "\uE714" : "\uE8D6";
    public string Duration { get; }
    public Visibility DurationVisibility => Record.Media is null ? Visibility.Collapsed : Visibility.Visible;
    public ICommand FavoriteCommand { get; }

    public RecordingCard(Recording record, string project, BitmapImage? cover, Action<Guid> toggleFavorite, string statusLabel = "", string query = "")
    {
        Record = record;
        FavoriteCommand = new RelayCommand(() => toggleFavorite(record.Id));
        var status = record.Status == "Готово" ? "" : $" · {T(record.Status)}";
        originalDetail = Detail = (statusLabel.Length == 0 ? "" : statusLabel + " · ") + $"{project} · {record.DateLabel()}{status}";
        var first = record.SearchHit(query);
        Hit = first == null ? "" : $"{PhraseRow.Clock(first.Start)}  {first.Excerpt(query)}";
        Cover = cover;
        if (record.Media is not null)
        {
            var duration = TimeSpan.FromSeconds(record.Media.Duration);
            Duration = duration.TotalHours >= 1
                ? duration.ToString(@"h\:mm\:ss")
                : duration.ToString(@"mm\:ss");
        }
        else
        {
            Duration = "";
        }
    }
}

internal sealed class RelayCommand : ICommand
{
    private readonly Action action;
    internal RelayCommand(Action action) => this.action = action;
    public event EventHandler? CanExecuteChanged;
    public bool CanExecute(object? parameter) => true;
    public void Execute(object? parameter) => action();
    internal void Notify() => CanExecuteChanged?.Invoke(this, EventArgs.Empty);
}
