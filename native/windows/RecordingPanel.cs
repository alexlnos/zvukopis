using Microsoft.UI;
using Microsoft.UI.Windowing;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Shapes;
using System.Runtime.InteropServices;
using Windows.Graphics;
using static Zvukopis.Ui;

namespace Zvukopis;

internal enum RecordingCommand { Pause = 1, Mute, TogglePanel, Controls, Finish, Home, Latest, Record, Quit }

internal readonly record struct RecordingStatus(string Time, bool Paused, bool HasMic,
    bool Muted, bool Shown, bool CanShow)
{
    internal string Title => $"{T(Paused ? "На паузе" : "Запись")} · {Time}";
    internal string PauseAction => T(Paused ? "Продолжить" : "Пауза");
    internal string MicAction => T(Muted ? "Вкл. микрофон" : "Выкл. микрофон");
    internal string PanelAction => T(Shown ? "Скрыть панель" : "Показать панель");
}

internal sealed class RecordingPanel : IDisposable
{
    private readonly Window window = new();
    private readonly nint handle;
    private readonly TextBlock time = new() { FontSize = 16, FontWeight = Microsoft.UI.Text.FontWeights.SemiBold,
        FontFamily = new FontFamily("Consolas"), VerticalAlignment = VerticalAlignment.Center, IsTextScaleFactorEnabled = false };
    private readonly FontIcon signal = new() { FontSize = 14 };
    private readonly Rectangle[] bars = new Rectangle[14];
    private readonly Button mic, pause;
    private readonly Action<RecordingCommand> send;
    private readonly SolidColorBrush amber = Brush(255, 170, 65), mint = Brush(44, 215, 195),
        red = Brush(255, 74, 83), white = new(Colors.White);
    private readonly int width;
    private bool disposed;
    private RecordingStatus last;
    private static SolidColorBrush Brush(byte r, byte g, byte b) =>
        new(Windows.UI.Color.FromArgb(255, r, g, b));

    internal RecordingPanel(bool microphone, Action<RecordingCommand> command)
    {
        send = command;
        window.Title = T("Управление записью");
        handle = WinRT.Interop.WindowNative.GetWindowHandle(window);
        var host = window.AppWindow;
        var presenter = OverlappedPresenter.Create();
        presenter.IsAlwaysOnTop = true;
        presenter.IsResizable = presenter.IsMaximizable = presenter.IsMinimizable = false;
        presenter.SetBorderAndTitleBar(false, false);
        host.SetPresenter(presenter);
        host.IsShownInSwitchers = false;
        host.Closing += (_, args) =>
        {
            if (disposed) return;
            args.Cancel = true;
            if (last.Shown) send(RecordingCommand.TogglePanel);
        };

        var meter = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 2, VerticalAlignment = VerticalAlignment.Center };
        for (int i = 0; i < bars.Length; i++)
        {
            bars[i] = new Rectangle { Width = 2, Height = 3, RadiusX = 1, RadiusY = 1,
                VerticalAlignment = VerticalAlignment.Center, Fill = mint };
            meter.Children.Add(bars[i]);
        }
        var drag = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 10,
            Background = new SolidColorBrush(Colors.Transparent), Padding = new Thickness(6, 0, 9, 0),
            Children = { signal, time, meter } };
        ToolTipService.SetToolTip(drag, T("Перетащить панель"));
        PointInt32? offset = null;
        drag.PointerPressed += (_, args) =>
        {
            if (!args.GetCurrentPoint(drag).Properties.IsLeftButtonPressed ||
                !GetCursorPos(out var pos) || !drag.CapturePointer(args.Pointer)) return;
            offset = new(pos.X - host.Position.X, pos.Y - host.Position.Y);
            args.Handled = true;
        };
        drag.PointerMoved += (_, args) =>
        {
            if (offset is not { } origin || !args.GetCurrentPoint(drag).Properties.IsLeftButtonPressed ||
                !GetCursorPos(out var pos)) return;
            host.Move(new PointInt32(pos.X - origin.X, pos.Y - origin.Y));
        };
        drag.PointerCaptureLost += (_, _) => offset = null;
        drag.PointerReleased += (_, args) =>
        {
            offset = null;
            drag.ReleasePointerCapture(args.Pointer);
        };
        var row = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 3,
            HorizontalAlignment = HorizontalAlignment.Center, RequestedTheme = ElementTheme.Dark,
            Children = { drag, new Rectangle { Width = 1, Height = 24, Fill = Brush(82, 89, 101) } } };
        mic = Add(RecordingCommand.Mute);
        mic.Visibility = microphone ? Visibility.Visible : Visibility.Collapsed;
        pause = Add(RecordingCommand.Pause);
        var stop = Add(RecordingCommand.Finish);
        stop.Background = Brush(210, 41, 53);
        Describe(stop, "\uE71A", T("Завершить и сохранить"), white);
        Describe(Add(RecordingCommand.TogglePanel), "\uE70D", T("Скрыть панель"), white);
        window.Content = new Grid { Background = Brush(26, 31, 39), RequestedTheme = ElementTheme.Dark, Children = { row } };
        width = microphone ? 354 : 315;

        Button Add(RecordingCommand action)
        {
            var button = new Button { Content = new FontIcon { FontSize = 16, IsTextScaleFactorEnabled = false },
                Width = 36, Height = 36, MinWidth = 0, MinHeight = 0, CornerRadius = new CornerRadius(18),
                Padding = new Thickness(0), BorderThickness = new Thickness(0), Background = new SolidColorBrush(Colors.Transparent),
                VerticalAlignment = VerticalAlignment.Center };
            button.Click += (_, _) => send(action);
            row.Children.Add(button);
            return button;
        }
    }

    private static void Describe(Button button, string glyph, string action, Brush color)
    {
        var icon = (FontIcon)button.Content;
        icon.Glyph = glyph;
        icon.Foreground = color;
        ToolTipService.SetToolTip(button, action);
        AutomationProperties.SetName(button, action);
    }

    internal void Render(RecordingStatus state, double peak)
    {
        if (state != last)
        {
            signal.Glyph = state.Paused ? "\uE769" : "\uEA3B";
            signal.Foreground = state.Paused ? amber : red;
            time.Text = state.Time;
            time.Foreground = white;
            AutomationProperties.SetName(time, state.Title);
            Describe(pause, state.Paused ? "\uE768" : "\uE769", state.PauseAction, white);
            Describe(mic, state.Muted ? "\uEC54" : "\uE720", state.MicAction, state.Muted ? amber : white);
            last = state;
        }
        for (int i = 0; i < bars.Length; i++)
        {
            bars[i].Fill = state.Paused ? amber : mint;
            bars[i].Height = state.Paused ? 3 : i + 1 == bars.Length ?
                3 + 21 * Math.Sqrt(Math.Clamp(peak, 0, 1)) : bars[i + 1].Height;
        }
    }

    internal bool Show(bool display, RecordingStatus state)
    {
        // Apply before showing the first frame. A failed opt-out must never
        // put the panel in a monitor recording.
        if (display && (!OperatingSystem.IsWindowsVersionAtLeast(10, 0, 19041) ||
            !SetWindowDisplayAffinity(handle, 0x11) ||
            !GetWindowDisplayAffinity(handle, out var flag) || flag != 0x11)) return false;
        var area = DisplayArea.GetFromWindowId(App.RootWindow!.AppWindow.Id, DisplayAreaFallback.Primary).WorkArea;
        double scale = GetDpiForWindow(App.WindowHandle) / 96d;
        int w = (int)Math.Ceiling(width * scale), h = (int)Math.Ceiling(54 * scale);
        window.AppWindow.MoveAndResize(new RectInt32(area.X + (area.Width - w) / 2,
            area.Y + area.Height - h - (int)(24 * scale), w, h));
        Render(state, 0);
        window.AppWindow.Show(false);
        return true;
    }

    internal void Hide() => window.AppWindow.Hide();

    public void Dispose()
    {
        if (disposed) return;
        disposed = true;
        window.Close();
    }

    [DllImport("user32.dll")] private static extern uint GetDpiForWindow(nint h);
    [DllImport("user32.dll")] private static extern bool SetWindowDisplayAffinity(nint h, uint affinity);
    [DllImport("user32.dll")] private static extern bool GetWindowDisplayAffinity(nint h, out uint affinity);
    [DllImport("user32.dll")] private static extern bool GetCursorPos(out PointInt32 point);
}
