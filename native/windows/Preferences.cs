using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using System.Text.Json;
using static Zvukopis.Ui;

namespace Zvukopis;

internal sealed record Preferences(bool english = false, int theme = 0, bool diagnostics = true,
    bool usage = true, bool updates = true, bool speakers = false, bool follow = true, bool masked = true,
    bool notifications = false, bool captions = false, double speed = 1, bool systemLanguage = false,
    bool sidebar = true, bool grid = true, int sort = 0);

internal static class Ui
{
    internal static readonly string Root = Environment.GetEnvironmentVariable("ZVUKOPIS_LIBRARY")
        ?? Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "Zvukopis");
    private static readonly Dictionary<string,string> Strings = ReadStrings();
    internal static Preferences Settings { get; set; } = new();
    internal static event Action? SettingsChanged;
    private static readonly SemaphoreSlim SettingsWriter = new(1);
    internal static bool SavingPreferences => SettingsWriter.CurrentCount == 0;

    internal static async Task SavePreferences(Func<Preferences, Preferences> update)
    {
        await SettingsWriter.WaitAsync();
        try
        {
            var settings = update(Settings);
            if (settings == Settings) return;
            await DesktopWorker.RunAsync<bool>(Root, new { action = "configure", settings });
            Settings = settings;
            ApplyLanguage();
            SettingsChanged?.Invoke();
        }
        finally { SettingsWriter.Release(); }
    }
    internal static bool English { get; private set; }
    internal static ElementTheme Theme => Settings.theme switch { 1 => ElementTheme.Light, 2 => ElementTheme.Dark, _ => ElementTheme.Default };
    internal static string T(string value) => English && Strings.TryGetValue(value, out var translated) ? translated : value;
    internal static bool Offline => Environment.GetEnvironmentVariable("ZVUKOPIS_LIBRARY") != null ||
        Environment.GetEnvironmentVariable("ZVUKOPIS_NO_NETWORK") != null;

    private static Dictionary<string,string> ReadStrings()
    {
        using var file = typeof(Ui).Assembly.GetManifestResourceStream("Zvukopis.en.json");
        return file == null ? [] : JsonSerializer.Deserialize<Dictionary<string,string>>(file) ?? [];
    }

    internal static void Load()
    {
        var path = Path.Combine(Root, "Desktop.json");
        try
        {
            using var file = JsonDocument.Parse(File.ReadAllBytes(path));
            var data = file.RootElement;
            Settings = data.Deserialize<Preferences>() ?? throw new JsonException();
            // Older builds reject new settings in Desktop.json. Keep these
            // seven view fields separate, as in zvuk_core::desktop::preferences.
            // Never source diagnostics or privacy choices from the view file.
            var view = Path.Combine(Root, "DesktopView.json");
            string[] fields = ["notifications", "captions", "speed", "systemLanguage", "sidebar", "grid", "sort"];
            if (!fields.Any(key => data.TryGetProperty(key, out _)) && File.Exists(view))
            {
                var options = JsonSerializer.Deserialize<Preferences>(File.ReadAllBytes(view)) ?? throw new JsonException();
                Settings = Settings with {
                    notifications = options.notifications, captions = options.captions, speed = options.speed,
                    systemLanguage = options.systemLanguage, sidebar = options.sidebar, grid = options.grid, sort = options.sort
                };
            }
        }
        catch (FileNotFoundException) { Settings = new(); }
        catch (DirectoryNotFoundException) { Settings = new(); }
        catch (Exception) { Settings = new(usage: false, diagnostics: false, updates: false); }
        ApplyLanguage();
    }

    private static void ApplyLanguage()
    {
        English = Settings.systemLanguage
            ? System.Globalization.CultureInfo.CurrentUICulture.TwoLetterISOLanguageName != "ru"
            : Settings.english;
        Recording.English = English;
    }

    internal static async Task<bool> OpenFolder()
    {
        try { return await Windows.System.Launcher.LaunchFolderAsync(await Windows.Storage.StorageFolder.GetFolderFromPathAsync(Root)); }
        catch { return false; }
    }

    internal static async Task Metric(string operation, bool success, double? seconds = null, long elapsed = 0)
    {
#if !DEBUG
        if (Offline || !(Settings.usage || Settings.diagnostics)) return;
        try { await DesktopWorker.RunAsync<JsonElement>(Root, new { action = "metric", operation, success, seconds, elapsed }); }
        catch (Exception) { /* Diagnostics must never block a local operation. */ }
#else
        await Task.CompletedTask;
#endif
    }
}

public sealed partial class LibraryPage
{
    private async Task PreferencesDialog()
    {
        var panel = new StackPanel { Spacing = 9, Width = Math.Clamp(XamlRoot.Size.Width - 148, 300, 442) };
        void Heading(string text) => panel.Children.Add(new TextBlock { Text = T(text), FontSize = 17,
            FontWeight = Microsoft.UI.Text.FontWeights.SemiBold, Margin = new Thickness(0, 8, 0, 0) });
        CheckBox Option(string title, bool value)
        {
            var check = new CheckBox { Content = T(title), IsChecked = value };
            panel.Children.Add(check);
            return check;
        }
        ComboBox Choose(string title, int index, params string[] items)
        {
            var box = new ComboBox { Header = T(title), ItemsSource = items.Select(T).ToArray(),
                SelectedIndex = Math.Clamp(index, 0, items.Length - 1), HorizontalAlignment = HorizontalAlignment.Stretch };
            panel.Children.Add(box);
            return box;
        }
        TextBlock Note(string text)
        {
            var label = new TextBlock { Text = T(text), TextWrapping = TextWrapping.Wrap, Opacity = .79 };
            panel.Children.Add(label);
            return label;
        }
        var dialog = new ContentDialog { XamlRoot = XamlRoot, Title = T("Настройки"),
            Content = new ScrollViewer { Content = panel, MaxHeight = Math.Max(160, XamlRoot.Size.Height - 225) },
            PrimaryButtonText = T("Сохранить"), SecondaryButtonText = T("Проверить обновления"), CloseButtonText = T("Отмена") };
        dialog.Resources["ContentDialogMaxWidth"] = 570d;
        Func<Task>? next = null;
        void Open(string title, Func<Task> show)
        {
            var button = new Button { Content = T(title), HorizontalAlignment = HorizontalAlignment.Stretch };
            button.Click += (_, _) => { next = show; dialog.Hide(); };
            panel.Children.Add(button);
        }
        var language = Choose("Язык / Language", Settings.systemLanguage ? 2 : Settings.english ? 1 : 0,
            "Русский", "English", "Системный язык");
        var theme = Choose("Оформление", Settings.theme, "Системная", "Светлая", "Тёмная");
        Heading("Медиатека");
        var grid = Choose("Вид", Settings.grid ? 0 : 1, "Сетка", "Список");
        var sort = Choose("Сортировка", Settings.sort, SortLabels);
        var sidebar = Option("Боковое меню", Settings.sidebar);
        var notifications = Option("Уведомлять о готовности", Settings.notifications);
        ToolTipService.SetToolTip(notifications, T("Уведомления о расшифровках, протоколах и ответах в чате"));
        var folder = new Button { Content = T("Открыть папку медиатеки") };
        folder.Click += async (_, _) => { if (!await Ui.OpenFolder()) folder.Content = T("Не удалось открыть папку."); };
        panel.Children.Add(folder);
        Note(T("Импорт") + " Ctrl+O   ·   " + T("Записать") + " Ctrl+Shift+R\n" +
             T("Создать проект") + " Ctrl+N   ·   " + T("Поиск") + " Ctrl+F");
        Heading("Плеер");
        var speed = Choose("Скорость воспроизведения", PlaybackSettings.Selected, PlaybackSettings.Labels);
        var follow = Option("Следить за текстом", Settings.follow);
        var captions = Option("Субтитры в видео", Settings.captions);
        Note("Щёлкните край и двигайте стрелками по 50 мс. Ctrl выбирает отдельные реплики, Shift — диапазон.");
        Heading("Модели");
        var speakers = Option("Спикеры при импорте", Settings.speakers);
        Open("Каталог…", () => new ModelsDialog(library).ShowAsync(XamlRoot));
        Open("Знакомые голоса…", () => VoiceLibrary.ShowAsync(library, XamlRoot));
        Heading("Протокол и чат");
        var mask = Option("Заменить подписи спикеров номерами", Settings.masked);
        Open("Протокол и чат…", () => AssistantConnection.ShowAsync(library, XamlRoot));
        Heading("Диагностика");
        var diagnostics = Option("Диагностика ошибок", Settings.diagnostics);
        var diagnosticState = Note("Пока нет данных");
        var usage = Option("Статистика использования", Settings.usage);
        var usageState = Note("Пока нет данных");
        Note("Диагностика не содержит текст, пути и медиа. В статистике используется случайный номер установки. Срок хранения — 90 дней.");
        Heading("Обновления");
        var updates = Option("Автоматические обновления", Settings.updates);
        var checkedAt = Note("");
        Open("Обновления…", () => ShowUpdates(false));
        DesktopStatus? status = null;
        try { status = await ReadStatus(); }
        catch (Exception) { App.Trace("status-unavailable"); }
        string DeliveryText(bool enabled, Delivery? last) => !enabled ? T("Выключено") : last == null
            ? T("Пока нет данных") : T(last.success ? "Отправлено" : "Не удалось отправить") + " · " + When(last.time);
        void Status()
        {
            diagnosticState.Text = DeliveryText(diagnostics.IsChecked == true, status?.diagnostics);
            usageState.Text = DeliveryText(usage.IsChecked == true, status?.usage);
            checkedAt.Text = T("Последняя проверка") + " · " + When(status?.@checked);
        }
        Status();
        diagnostics.Click += (_, _) => Status();
        usage.Click += (_, _) => Status();
        var action = await dialog.ShowAsync();
        if (action == ContentDialogResult.Secondary) next = () => ShowUpdates(true);
        if (next != null) { await next(); return; }
        if (action != ContentDialogResult.Primary) return;
        var notify = notifications.IsChecked == true;
        bool denied = notify && !CompletionAlerts.Register();
        var system = language.SelectedIndex == 2;
        bool english = system ? System.Globalization.CultureInfo.CurrentUICulture.TwoLetterISOLanguageName != "ru" :
            language.SelectedIndex == 1;
        await SavePreferences(p => p with {
            english = english, systemLanguage = system, theme = theme.SelectedIndex, grid = grid.SelectedIndex == 0,
            sidebar = sidebar.IsChecked == true, sort = sort.SelectedIndex, diagnostics = diagnostics.IsChecked == true,
            usage = usage.IsChecked == true, updates = updates.IsChecked == true, speakers = speakers.IsChecked == true,
            follow = follow.IsChecked == true, masked = mask.IsChecked == true, notifications = notify && !denied,
            captions = captions.IsChecked == true, speed = PlaybackSettings.Rates[speed.SelectedIndex]
        });
        if (!Settings.notifications) CompletionAlerts.Unregister();
        App.RootWindow?.ApplyAppearance();
        RestoreAppearance();
        RefreshCards();
        RefreshDownloads();
        DisplayUpdateStatus();
        if (denied) await new ContentDialog { XamlRoot = XamlRoot, Title = T("Уведомления"),
            Content = T("Разрешите уведомления для Звукописи в параметрах Windows."), CloseButtonText = "OK" }.ShowAsync();
    }
}
