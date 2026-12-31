using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Media.Imaging;
using Windows.Media.Editing;
using Windows.Storage;
using Windows.System;
using static Zvukopis.Ui;

namespace Zvukopis;

public sealed partial class LibraryPage
{
    private readonly DispatcherTimer progressTimer = new() { Interval = TimeSpan.FromMilliseconds(450) };
    private static readonly string[] SortKeys = ["date", "name", "duration"];
    private static readonly string[] SortLabels = ["По дате", "По названию", "По длительности"];
    private readonly SemaphoreSlim thumbnailSlots = new(2);
    private readonly Dictionary<(Guid, string), BitmapImage> thumbnails = new();

    private async void CoverChanged(FrameworkElement sender, DataContextChangedEventArgs args)
    {
        if (sender is not Image image) return;
        var card = args.NewValue as RecordingCard;
        image.Source = card?.Cover;
        if (card?.Record.Media is not { Video: true } media) return;
        var key = (card.Record.Id, media.CopyDigest + media.Filename);
        if (thumbnails.TryGetValue(key, out var cached)) { image.Source = cached; return; }
        // Realized views only. Obsolete and recycled containers leave the
        // pending queue without opening a file.
        await thumbnailSlots.WaitAsync();
        try
        {
            if (disposed || !ReferenceEquals(image.DataContext, card)) return;
            var file = await StorageFile.GetFileFromPathAsync(library.MediaPath(card.Record));
            var clip = await MediaClip.CreateFromFileAsync(file);
            var composition = new MediaComposition();
            composition.Clips.Add(clip);
            var time = TimeSpan.FromSeconds(Math.Min(2, clip.OriginalDuration.TotalSeconds / 5));
            using var stream = await composition.GetThumbnailAsync(time, 480, 270,
                VideoFramePrecision.NearestKeyFrame);
            var bitmap = new BitmapImage();
            await bitmap.SetSourceAsync(stream);
            if (disposed) return;
            if (thumbnails.Count >= 100) thumbnails.Remove(thumbnails.Keys.First());
            thumbnails[key] = bitmap;
            if (ReferenceEquals(image.DataContext, card)) image.Source = bitmap;
        }
        catch (Exception) { App.Trace("video-poster-unavailable"); }
        finally { thumbnailSlots.Release(); }
    }

    private void RefreshProgress(object? sender, object args)
    {
        if (disposed || Visibility != Visibility.Visible) return;
        foreach (var id in library.Recognizing)
        {
            var card = Cards.FirstOrDefault(c => c.Record.Id == id);
            if (card != null && library.Fraction(id) is double fraction) card.SetProgress(fraction);
        }
    }

    private void RestoreAppearance()
    {
        Brand.Text = T("Звукопись");
        LibrarySearch.PlaceholderText = T("Найти запись или фразу");
        ImportButton.Content = T("Импорт");
        if (!RecordingActive) RecordButton.Content = T("Записать");
        var index = Math.Clamp(Settings.sort, 0, 2);
        order = SortKeys[index];
        SortButton.Content = T(SortLabels[index]);
        if (SortButton.Flyout is MenuFlyout menu)
            foreach (var item in menu.Items.OfType<MenuFlyoutItem>())
                item.Text = T(SortLabels[Array.IndexOf(SortKeys, item.Tag as string ?? "date")]);
        GridButton.IsChecked = Settings.grid;
        ListButton.IsChecked = !Settings.grid;
        Gallery.ItemsSource = Settings.grid ? Cards : null;
        RecordList.ItemsSource = Settings.grid ? null : Cards;
        SetSidebar(Settings.sidebar);
        void Label(FrameworkElement element, string title)
        {
            AutomationProperties.SetName(element, T(title));
            ToolTipService.SetToolTip(element, T(title));
        }
        Label(SidebarToggle, "Боковое меню");
        Label(GridButton, "Сетка");
        Label(ListButton, "Список");
        Label(ProjectButton, "Действия с проектом");
        Label(AppMenu, "Действия");
        var commands = new MenuFlyout();
        void Command(string title, string shortcut, Func<Task> run)
        {
            var item = new MenuFlyoutItem { Text = T(title), KeyboardAcceleratorTextOverride = shortcut };
            item.Click += async (_, _) => { try { await run(); } catch (Exception error) { ShowError(error); } };
            commands.Items.Add(item);
        }
        Command("Все записи", "Ctrl+1", () => { ShowAll(); return Task.CompletedTask; });
        Command("Создать проект", "Ctrl+N", () => EditProject(null));
        Command("Модели", "Ctrl+2", () => new ModelsDialog(library).ShowAsync(XamlRoot));
        Command("Знакомые голоса", "", () => VoiceLibrary.ShowAsync(library, XamlRoot));
        Command("Настройки", "", PreferencesDialog);
        Command("Открыть папку медиатеки", "", async () =>
        {
            if (!await Ui.OpenFolder()) throw new IOException(T("Не удалось открыть папку."));
        });
        commands.Items.Add(new MenuFlyoutSeparator());
        Command("Выйти", "Ctrl+Q", () => { App.RootWindow?.ExitApp(); return Task.CompletedTask; });
        AppMenu.Flyout = commands;
    }

    internal void OpenLatest()
    {
        var latest = library.Document.Recordings.Where(r => r.Capture != null && r.Media != null)
            .OrderByDescending(r => r.Created).FirstOrDefault();
        if (latest == null || App.RootWindow is not { } main) return;
        main.RestoreWindow();
        main.OpenEditor(latest.Id, detached: Visibility != Visibility.Visible);
    }

    private void ShowAll()
    {
        destination = new("all", null);
        query = LibrarySearch.Text = "";
        RefreshCards();
    }

    private void SetSidebar(bool visible)
    {
        var width = ActualWidth is > 0 and < 815 ? 186 : 228;
        SidebarColumn.Width = new GridLength(visible ? width : 0);
        Navigation.OpenPaneLength = width;
        Navigation.Visibility = visible ? Visibility.Visible : Visibility.Collapsed;
    }

    private void AdaptLibrary(object sender, SizeChangedEventArgs args)
    {
        SetSidebar(Navigation.Visibility == Visibility.Visible);
        var width = args.NewSize.Width;
        var small = width < 885;
        Brand.Visibility = small ? Visibility.Collapsed : Visibility.Visible;
        Heading.FontSize = small ? 21 : 28;
        LibrarySearch.Margin = new Thickness(small ? 8 : 20, 0, small ? 8 : 20, 0);
        UpdateStatus.MaxWidth = DownloadStatus.MaxWidth = small ? 88 : 210;
    }

    private void Sidebar_Click(object sender, RoutedEventArgs e)
    {
        SetSidebar(Navigation.Visibility != Visibility.Visible);
        RememberAppearance();
    }

    private async void RememberAppearance()
    {
        var grid = GridButton.IsChecked == true;
        var sidebar = Navigation.Visibility == Visibility.Visible;
        var sort = Array.IndexOf(SortKeys, order);
        try { await SavePreferences(p => p with { grid = grid, sidebar = sidebar, sort = sort }); }
        catch (Exception error) { RestoreAppearance(); RefreshCards(); ShowError(error); }
    }

    private async void LibraryShortcut(KeyboardAccelerator sender, KeyboardAcceleratorInvokedEventArgs args)
    {
        if (disposed || Visibility != Visibility.Visible || !IsEnabled || preparingImport ||
            VisualTreeHelper.GetOpenPopupsForXamlRoot(XamlRoot).Any(p => p.IsOpen)) return;
        args.Handled = true;
        try
        {
            switch (sender.Key)
            {
                case VirtualKey.O: Import_Click(this, new RoutedEventArgs()); break;
                case VirtualKey.F: LibrarySearch.Focus(FocusState.Keyboard); break;
                case VirtualKey.N: await EditProject(null); RefreshCards(); break;
                case VirtualKey.R: Record_Click(this, new RoutedEventArgs()); break;
                case VirtualKey.Number1: ShowAll(); break;
                case VirtualKey.Number2: ShowModels(); break;
                case VirtualKey.B: Sidebar_Click(this, new RoutedEventArgs()); break;
                case VirtualKey.Q: App.RootWindow?.ExitApp(); break;
            }
        }
        catch (Exception error) { ShowError(error); }
    }
}
