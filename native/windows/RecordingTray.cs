using System.Runtime.InteropServices;
using static Zvukopis.Ui;

namespace Zvukopis;

// The tray owns no capture state. Commands run on the WinUI dispatcher after
// TrackPopupMenu exits, and are checked against the current session again.
internal sealed class RecordingTray : IDisposable
{
    private const uint TrayCallback = 0x8000 + 313;
    private const uint IconId = 1;
    private readonly uint explorerRestarted = RegisterWindowMessageW("TaskbarCreated");
    private readonly SubclassProc callback;
    private readonly nint window = App.WindowHandle;
    private readonly Action<RecordingCommand> send;
    private readonly nint recordingIcon, pauseIcon;
    private readonly bool idle;
    private IconData icon;
    private RecordingStatus state;
    private bool attached, disposed, menuOpen;
    internal bool Visible { get; private set; }

    internal RecordingTray(Action<RecordingCommand> command, RecordingStatus initial, bool idle = false)
    {
        this.idle = idle;
        recordingIcon = DrawIcon(false, idle);
        pauseIcon = idle ? 0 : DrawIcon(true, false);
        send = command;
        callback = Handle;
        attached = SetWindowSubclass(window, callback, TrayCallback, 0);
        icon = new IconData { Size = (uint)Marshal.SizeOf<IconData>(), Window = window,
            Id = IconId, Flags = 1 | 2 | 4, Callback = TrayCallback };
        Update(initial);
    }

    internal void Update(RecordingStatus next)
    {
        if (disposed || !attached || (Visible && state == next)) return;
        state = next;
        icon.Tip = idle ? T("Звукопись") : $"{T("Звукопись")} · {state.Title}";
        icon.Icon = state.Paused ? pauseIcon : recordingIcon;
        Visible = Shell_NotifyIconW(Visible ? 1u : 0u, ref icon);
    }

    internal void Notify(string message)
    {
        if (!Visible || disposed) return;
        var notice = icon;
        notice.Flags = 0x10; // NIF_INFO
        notice.InfoTitle = T("Звукопись");
        notice.Info = message;
        notice.InfoFlags = PlaybackGuard.Active ? 0x12u : 2u; // NIIF_WARNING
        Shell_NotifyIconW(1, ref notice);
    }

    private nint Handle(nint hwnd, uint msg, nuint w, nint l, nuint id, nuint data)
    {
        try
        {
            if (!disposed && msg == explorerRestarted && msg != 0)
            {
                Visible = false;
                Update(state);
                if (idle && !Visible) App.RootWindow?.DispatcherQueue.TryEnqueue(() => App.RootWindow?.RestoreWindow());
            }
            if (!disposed && msg == TrayCallback && w == IconId)
            {
                if (!menuOpen && (l == 0x202 || l == 0x205 || l == 0x7B))
                    App.RootWindow?.DispatcherQueue.TryEnqueue(ShowMenu);
                return 0;
            }
        }
        catch (Exception) { App.Trace("tray-unavailable"); }
        return DefSubclassProc(hwnd, msg, w, l);
    }

    private void ShowMenu()
    {
        if (disposed || menuOpen || !GetCursorPos(out var p)) return;
        var menu = CreatePopupMenu();
        if (menu == 0) return;
        menuOpen = true;
        try
        {
            if (idle)
            {
                AppendMenuW(menu, 0, (uint)RecordingCommand.Home, T("Открыть Звукопись"));
                AppendMenuW(menu, 0, (uint)RecordingCommand.Record, T("Записать встречу"));
                AppendMenuW(menu, 0, (uint)RecordingCommand.Latest, T("Открыть последнюю запись"));
                AppendMenuW(menu, 0x800, 0, null);
                AppendMenuW(menu, 0, (uint)RecordingCommand.Quit, T("Выйти"));
            }
            else
            {
                AppendMenuW(menu, 3, 0, state.Title);
                AppendMenuW(menu, 0x800, 0, null);
                AppendMenuW(menu, 0, (uint)RecordingCommand.Pause, state.PauseAction);
                if (state.HasMic) AppendMenuW(menu, 0, (uint)RecordingCommand.Mute, state.MicAction);
                if (state.CanShow) AppendMenuW(menu, 0, (uint)RecordingCommand.TogglePanel, state.PanelAction);
                AppendMenuW(menu, 0, (uint)RecordingCommand.Controls, T("Управление записью"));
                AppendMenuW(menu, 0x800, 0, null);
                AppendMenuW(menu, 0, (uint)RecordingCommand.Finish, T("Завершить и сохранить"));
                AppendMenuW(menu, 0, (uint)RecordingCommand.Quit, T("Сохранить и выйти"));
            }
            SetForegroundWindow(window);
            var selected = TrackPopupMenu(menu, 0x102, p.X, p.Y, 0, window, 0);
            PostMessageW(window, 0, 0, 0);
            if (!disposed && selected != 0) send((RecordingCommand)selected);
        }
        finally { DestroyMenu(menu); menuOpen = false; }
    }

    public void Dispose()
    {
        if (disposed) return;
        disposed = true;
        if (menuOpen) EndMenu();
        if (attached)
        {
            Shell_NotifyIconW(2, ref icon);
            RemoveWindowSubclass(window, callback, TrayCallback);
        }
        if (recordingIcon != 0) DestroyIcon(recordingIcon);
        if (pauseIcon != 0) DestroyIcon(pauseIcon);
        Visible = false;
    }

    // A red disc / amber pause bars stay recognizable at notification size.
    private static nint DrawIcon(bool paused, bool idle)
    {
        var mask = new byte[32 * 4];
        var pixels = new uint[32 * 32];
        for (int y = 0; y < 32; y++)
        for (int x = 0; x < 32; x++)
        {
            bool ink = paused ? (x is >= 6 and <= 12 or >= 19 and <= 25) && y is >= 4 and <= 27
                : Math.Pow(x - 15.5, 2) + Math.Pow(y - 15.5, 2) <= 169;
            if (idle) ink = x >= 2 && x < 31 && (x-2)%6<4 && Math.Abs(y-16) <= new int[] { 5, 10, 14, 8, 4 }[(x-2)/6];
            if (ink) pixels[y * 32 + x] = idle ? 0xff489cff : paused ? 0xffffad43 : 0xffff414c;
            else mask[y * 4 + x / 8] |= (byte)(128 >> (x % 8));
        }
        return CreateIcon(0, 32, 32, 1, 32, mask, pixels);
    }

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    private struct IconData
    {
        internal uint Size;
        internal nint Window;
        internal uint Id, Flags, Callback;
        internal nint Icon;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 128)] internal string Tip;
        internal uint State, StateMask;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 256)] internal string Info;
        internal uint Timeout;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 64)] internal string InfoTitle;
        internal uint InfoFlags;
        internal Guid Guid;
        internal nint Balloon;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct Point { internal int X, Y; }
    private delegate nint SubclassProc(nint hwnd, uint msg, nuint w, nint l, nuint id, nuint data);
    [DllImport("comctl32.dll")] private static extern bool SetWindowSubclass(nint h, SubclassProc proc, nuint id, nuint data);
    [DllImport("comctl32.dll")] private static extern bool RemoveWindowSubclass(nint h, SubclassProc proc, nuint id);
    [DllImport("comctl32.dll")] private static extern nint DefSubclassProc(nint h, uint msg, nuint w, nint l);
    [DllImport("shell32.dll", ExactSpelling = true)] private static extern bool Shell_NotifyIconW(uint action, ref IconData icon);
    [DllImport("user32.dll", CharSet = CharSet.Unicode, ExactSpelling = true)] private static extern uint RegisterWindowMessageW(string name);
    [DllImport("user32.dll")] private static extern nint CreateIcon(nint module, int w, int h, byte planes, byte bits, byte[] mask, uint[] color);
    [DllImport("user32.dll")] private static extern bool DestroyIcon(nint icon);
    [DllImport("user32.dll")] private static extern bool GetCursorPos(out Point point);
    [DllImport("user32.dll")] private static extern bool SetForegroundWindow(nint window);
    [DllImport("user32.dll")] private static extern bool PostMessageW(nint h, uint msg, nuint w, nint l);
    [DllImport("user32.dll")] private static extern nint CreatePopupMenu();
    [DllImport("user32.dll", CharSet = CharSet.Unicode, ExactSpelling = true)] private static extern bool AppendMenuW(nint menu, uint flags, nuint id, string? text);
    [DllImport("user32.dll")] private static extern uint TrackPopupMenu(nint menu, uint flags, int x, int y, int reserved, nint h, nint rect);
    [DllImport("user32.dll")] private static extern bool DestroyMenu(nint menu);
    [DllImport("user32.dll")] private static extern bool EndMenu();
}
