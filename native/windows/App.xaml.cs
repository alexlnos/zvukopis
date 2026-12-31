using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;

namespace Zvukopis;

public sealed partial class App : Application
{
    internal static nint WindowHandle;
    internal static MainWindow? RootWindow { get; private set; }
    private Window? window;
    // The installer checks for this handle before switching or deleting binaries.
    private readonly Mutex running = new(false, @"Local\ru.zvukopis.windows.running");
    public App() => InitializeComponent();
    protected override void OnLaunched(LaunchActivatedEventArgs args)
    {
        try
        {
            Trace("launch");
            // Child processes use the same packaged FFmpeg tools as the main application.
            if (File.Exists(Path.Combine(AppContext.BaseDirectory, "ffmpeg.exe")))
                Environment.SetEnvironmentVariable("PATH", AppContext.BaseDirectory + ";" + Environment.GetEnvironmentVariable("PATH"));
            Ui.Load();
            CoreLibrary library;
            try { library = new CoreLibrary(Ui.Root); }
            catch (Exception error)
            {
                // Never acknowledge a failed update or start a blank library over a damaged index.
                Trace($"library-open-error {error.GetType().Name}");
                var problem = new Window { Title = Ui.T("Звукопись") };
                var panel = new StackPanel { Spacing = 16, Padding = new Thickness(32), MaxWidth = 610,
                    HorizontalAlignment = HorizontalAlignment.Center, VerticalAlignment = VerticalAlignment.Center };
                panel.Children.Add(new TextBlock { Text = Ui.T("Не удалось открыть медиатеку"), FontSize = 24,
                    TextWrapping = TextWrapping.Wrap });
                var reason = error switch
                {
                    LibraryOpenException failure => failure.Message,
                    System.Text.Json.JsonException => LibraryOpenException.Index,
                    _ => "Проверьте доступ к папке и свободное место. Если индекс повреждён, восстановите его из резервной копии. Запись в медиатеку отключена."
                };
                panel.Children.Add(new TextBlock { Text = Ui.T(reason), TextWrapping = TextWrapping.Wrap });
                panel.Children.Add(new TextBlock { Text = Ui.T("Файлы медиатеки не изменены. После исправления перезапустите приложение."),
                    TextWrapping = TextWrapping.Wrap });
                panel.Children.Add(new TextBlock { Text = Ui.Root, TextWrapping = TextWrapping.Wrap,
                    IsTextSelectionEnabled = true });
                var folder = new Button { Content = Ui.T("Открыть папку медиатеки") };
                folder.Click += async (_, _) => { if (!await Ui.OpenFolder()) folder.Content = Ui.T("Не удалось открыть папку."); };
                var quit = new Button { Content = Ui.T("Выйти") };
                quit.Click += (_, _) => problem.Close();
                panel.Children.Add(new StackPanel { Spacing = 12, Orientation = Orientation.Horizontal,
                    Children = { folder, quit } });
                problem.Content = new ScrollViewer { Content = panel, RequestedTheme = Ui.Theme };
                window = problem;
                problem.Activate();
                return;
            }
            window = new MainWindow(library);
            RootWindow = window as MainWindow;
            if (Ui.Settings.notifications) CompletionAlerts.Register();
            window.Closed += (_, _) => CompletionAlerts.Unregister();
            Trace("window-created");
            window.Activate();
            Trace("window-activated");
            // The library must open, first layout must complete and the UI
            // thread must dispatch work before Setup can commit this build.
            window.DispatcherQueue.TryEnqueue(Microsoft.UI.Dispatching.DispatcherQueuePriority.Low,
                UpdateHandoff.NotifyReady);
        }
        catch (Exception error)
        {
            Trace($"launch-error {error.GetType().FullName}");
            throw;
        }
    }

    internal static void Trace(string stage)
    {
        if (Environment.GetEnvironmentVariable("ZVUKOPIS_TRACE") is { Length: > 0 } path)
        {
            File.AppendAllText(path, $"{DateTimeOffset.UtcNow:O} {stage}\n");
        }
    }
}
