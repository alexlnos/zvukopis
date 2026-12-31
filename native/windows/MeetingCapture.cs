using Microsoft.UI.Xaml;
using Microsoft.UI.Windowing;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media.Imaging;
using NAudio.CoreAudioApi;
using ScreenRecorderLib;
using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Runtime.InteropServices.WindowsRuntime;
using Windows.Graphics.Capture;
using static Zvukopis.Ui;

namespace Zvukopis;

public sealed partial class LibraryPage
{
    internal bool RecordingActive { get; private set; }
    private MeetingCapture? activeCapture;
    private RecordingTray? idleTray;
    private TaskCompletionSource<bool>? exitSave;
    internal bool TrayAvailable => idleTray?.Visible == true;
    internal void InitRecordingTray()
    {
        if (disposed || RecordingActive || idleTray != null) return;
        try { idleTray = new RecordingTray(IdleCommand, default, idle: true); }
        catch (Exception) { App.Trace("idle-tray-unavailable"); }
    }
    internal void DisposeRecordingTray() { idleTray?.Dispose(); idleTray = null; }
    private void IdleCommand(RecordingCommand command)
    {
        if (disposed || RecordingActive || App.RootWindow == null) return;
        App.RootWindow.RestoreWindow();
        switch (command)
        {
            case RecordingCommand.Record when RecordButton.IsEnabled && !ImportDialogActive:
                Record_Click(RecordButton, new RoutedEventArgs());
                break;
            case RecordingCommand.Latest: OpenLatest(); break;
            case RecordingCommand.Quit: App.RootWindow.ExitApp(); break;
        }
    }
    internal async Task<bool> FinishRecordingForExitAsync()
    {
        if (exitSave == null) return !RecordingActive;
        var saved = exitSave.Task;
        if (activeCapture != null && !await activeCapture.RequestExit()) return false;
        return await saved;
    }
    internal void ShowRecordingControls() => activeCapture?.RestoreControls();
    private async void FirstRecovery(object sender, RoutedEventArgs e)
    {
        Loaded -= FirstRecovery;
        await RecoverMeetings();
        if (!disposed) StartUpdates();
    }

    private async Task<bool> RecoverMeetings(string? notice = null)
    {
        try
        {
            var failed = false;
            foreach (var id in await DesktopWorker.RunAsync<Guid[]>(library.Root, new { action = "pending" }))
            {
                try
                {
                    if (!library.Document.Recordings.Any(r => r.Id == id))
                    {
                        var record = await DesktopWorker.RunAsync<Recording>(library.Root, new { action = "finish", id });
                        await library.CommitAsync(doc =>
                        {
                            if (doc.Recordings.Any(item => item.Id == id)) return;
                            if (!doc.Projects.Any(p => p.Id == record.ProjectId)) record.ProjectId = null;
                            doc.Recordings.Add(record);
                            doc.Initialized = true;
                        });
                        RefreshCards();
                        ResumeJobs();
                    }
                    await DesktopWorker.RunAsync<bool>(library.Root, new { action = "ack", id });
                    _ = Ui.Metric("recording", true);
                }
                catch (Exception) { failed = true; }
            }
            if (failed) throw new IOException();
        }
        catch (Exception)
        {
            var message = T("Не все встречи удалось восстановить. Файлы сохранены в медиатеке.");
            ShowError(new IOException(notice == null ? message : T(notice) + "\n" + message));
            return false;
        }
        if (notice != null) ShowError(new IOException(T(notice)));
        return notice == null;
    }

    private async void Record_Click(object sender, RoutedEventArgs args)
    {
        if (RecordingActive) return;
        RecordingActive = true;
        DisposeRecordingTray();
        exitSave = new TaskCompletionSource<bool>(TaskCreationOptions.RunContinuationsAsynchronously);
        var saved = false;
        RecordButton.IsEnabled = false;
        try
        {
            using var capture = new MeetingCapture(library, destination.ProjectId);
            activeCapture = capture;
            await capture.Show(XamlRoot);
            activeCapture = null;
            if (capture.HasRecording)
            {
                RecordButton.Content = T("Завершаем запись…");
                saved = await RecoverMeetings(capture.StopReason);
            }
            else if (capture.StopReason is { } reason) ShowError(new IOException(T(reason)));
            else saved = true;
        }
        catch (Exception) { ShowError(new IOException(T("Не удалось открыть запись. Проверьте разрешения, аудиоустройства и компоненты Media Foundation."))); }
        finally
        {
            activeCapture = null; RecordingActive = false;
            RecordButton.Content = T("Записать");
            RecordButton.IsEnabled = true;
            exitSave?.TrySetResult(saved);
            exitSave = null;
            InitRecordingTray();
        }
    }
}

internal sealed class MeetingCapture(CoreLibrary library, Guid? project) : IDisposable
{
    private static readonly string[] Sources = ["Экран", "Окно", "Только звук"];
    private static string MeetingTitle()
    {
        var culture = System.Globalization.CultureInfo.GetCultureInfo(English ? "en-US" : "ru-RU");
        return T("Встреча") + " " + DateTime.Now.ToString(English ? "MMMM d, HH:mm" : "d MMMM, HH:mm", culture);
    }
    private readonly TextBox title = new() { Header = T("Название"), PlaceholderText = MeetingTitle() };
    private readonly ComboBox projectPicker = new() { Header = T("Проект"), HorizontalAlignment = HorizontalAlignment.Stretch };
    private Guid?[] projects = [];
    private readonly Button access = new() { Content = T("Доступ к захвату экрана"), Visibility = Visibility.Collapsed };
    private readonly Button micAccess = new() { Content = T("Доступ к микрофону"), Visibility = Visibility.Collapsed };
    private readonly ComboBox source = new() { ItemsSource = Sources.Select(T).ToArray(), SelectedIndex = 0 };
    private readonly CheckBox mic = new() { Content = T("Микрофон"), IsChecked = true };
    private readonly CheckBox system = new() { Content = T("Системный звук") };
    private readonly CheckBox transcribe = new() { Content = T("Расшифровать после сохранения"), IsChecked = true };
    private readonly CheckBox voices = new() { Content = T("Разделить по спикерам"), IsChecked = Settings.speakers };
    private readonly ProgressBar inputLevel = new() { Maximum = 1, Width = 150 };
    private readonly ProgressBar outputLevel = new() { Maximum = 1, Width = 150 };
    private readonly Image image = new() { Height = 160, Visibility = Visibility.Collapsed };
    private readonly TextBlock status = new() { TextWrapping = TextWrapping.Wrap, Text = T("Для проверки источников нажмите «Предпросмотр».") };
    private readonly Button pause = new() { Content = T("Пауза"), Visibility = Visibility.Collapsed };
    private readonly Button mute = new() { Content = T("Выкл. микрофон"), Visibility = Visibility.Collapsed };
    private readonly CheckBox overlay = new() { Content = T("Панель поверх окон") };
    private readonly StackPanel setup = new() { Spacing = 10 };
    private readonly TextBlock warning = new() { TextWrapping = TextWrapping.Wrap, Visibility = Visibility.Collapsed };
    private RecordingPanel? panel;
    private RecordingTray? tray;
    private bool canShow = true, showing, minimized;
    private string PanelFlag => Path.Combine(library.Root, ".recording-panel-hidden");
    private readonly ContentDialog dialog = new() { Title = T("Запись встречи"), PrimaryButtonText = T("Записать"),
        SecondaryButtonText = T("Предпросмотр"), CloseButtonText = T("Отмена") };
    private readonly Stopwatch elapsed = new();
    private readonly DispatcherTimer timer = new() { Interval = TimeSpan.FromMilliseconds(100) };
    private Recorder? recorder;
    private CaptureAudioSource? audioInput;
    private FileStream? writerLock;
    private RecordingOutput? output, lateMicrophone;
    private readonly Dictionary<nint,uint> hiddenWindows = new();
    [DllImport("user32.dll")] private static extern bool SetWindowDisplayAffinity(nint hwnd, uint affinity);
    [DllImport("user32.dll")] private static extern bool GetWindowDisplayAffinity(nint hwnd, out uint affinity);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    private static extern int MessageBoxW(nint owner, string text, string title, uint flags);

    private void ExcludeWindows()
    {
        if (App.RootWindow == null) throw new InvalidOperationException();
        foreach (var handle in App.RootWindow.CaptureWindows())
        {
            if (!GetWindowDisplayAffinity(handle, out var previous)) throw new InvalidOperationException();
            hiddenWindows.TryAdd(handle, previous);
            if (!SetWindowDisplayAffinity(handle, 0x11) ||
                !GetWindowDisplayAffinity(handle, out var current) || current != 0x11)
                throw new InvalidOperationException();
        }
    }

    internal async Task<bool> RequestExit()
    {
        if (closing) return true;
        if (busy) return false;
        RestoreControls();
        if (recording)
        {
            if (MessageBoxW(App.WindowHandle, T("Активная запись будет завершена и добавлена в медиатеку."),
                T("Сохранить и выйти?"), 0x124) != 6) return false;
            await Finish();
        }
        else dialog.Hide();
        return true;
    }
    private InputMonitor? microphoneRoute, systemRoute;
    private long nextAudioCheck;
    internal string? StopReason { get; private set; }
    private const string LowSpace = "Мало места на диске. Освободите место, иначе запись завершится автоматически.";
    private const string DiskFailure = "Не удалось записать данные на диск. Проверьте восстановление встречи в медиатеке.";
    private const string DeviceFailure = "Запись остановлена. Аудиоустройство недоступно.";
    private AudioMix? sound;
    private bool voicesInstalled;
    private bool paused, muted, ready, busy, recording, closing;
    private RecordingSourceBase? chosen;
    private GraphicsCaptureItem? picked;
    private int? pickedPid;
    private TaskCompletionSource<bool>? completion;
    private int framePending;
    internal bool HasRecording { get; private set; }

    public async Task Show(XamlRoot root)
    {
        dialog.XamlRoot = root;
        source.SelectionChanged += (_, _) =>
        {
            if (ready || recording) return;
            ClearSelection();
            access.Visibility = micAccess.Visibility = Visibility.Collapsed;
            status.Text = T(source.SelectedIndex == 1
                ? "Проверьте окно в предпросмотре. Свёрнутые или защищённые окна могут давать чёрный кадр."
                : "Для проверки источников нажмите «Предпросмотр».");
        };
        overlay.IsChecked = !File.Exists(PanelFlag);
        overlay.Click += (_, _) =>
        {
            if (recording) SetPanel(overlay.IsChecked == true);
            RememberPanel();
        };
        if (library.HasSpeechModel)
        {
            var models = await library.ModelsAsync();
            voicesInstalled = models.Any(m => m.Id == "pyannote-community-1" && m.Installed);
        }
        if (!voicesInstalled)
        {
            voices.IsChecked = false;
            ToolTipService.SetToolTip(voices, T("В разделе «Модели» скачайте «Разделение по спикерам»."));
        }
        transcribe.Click += (_,_) => Controls();
        mic.Click += (_,_) => Controls();
        system.Click += (_,_) => Controls();
        setup.Children.Add(title);
        setup.Children.Add(source);
        var appSound = new TextBlock { TextWrapping = TextWrapping.Wrap, Visibility = Visibility.Collapsed,
            Text = T("Может быть слышен звук других вкладок и окон выбранного приложения.") };
        void UpdatePrivacy() => appSound.Visibility = source.SelectedIndex == 1 && system.IsChecked == true
            ? Visibility.Visible : Visibility.Collapsed;
        source.SelectionChanged += (_, _) => UpdatePrivacy();
        system.Click += (_, _) => UpdatePrivacy();
        setup.Children.Add(appSound);
        setup.Children.Add(new StackPanel { Orientation = Orientation.Horizontal, Spacing = 10, Children = { mic, inputLevel } });
        setup.Children.Add(new TextBlock { Text = T("Микрофон следует за выбором устройства по умолчанию в Windows."), TextWrapping = TextWrapping.Wrap });
        setup.Children.Add(new StackPanel { Orientation = Orientation.Horizontal, Spacing = 10, Children = { system, outputLevel } });
        if (!library.HasSpeechModel)
        {
            transcribe.IsChecked = false;
            setup.Children.Add(new TextBlock { TextWrapping = TextWrapping.Wrap,
                Text = T("Запись сохранится без расшифровки. Установите модель в разделе «Модели», чтобы расшифровать её позже.") });
        }
        setup.Children.Add(transcribe);
        setup.Children.Add(voices);
        var list = library.Document.Projects.ToArray();
        projects = list.Select(p => (Guid?)p.Id).Prepend(null).ToArray();
        projectPicker.ItemsSource = list.Select(p => p.Name).Prepend(T("Без проекта")).ToArray();
        projectPicker.SelectedIndex = Math.Max(0, Array.IndexOf(projects, project));
        setup.Children.Add(projectPicker);
        async Task OpenPermission(string target)
        {
            try
            {
                if (!await Windows.System.Launcher.LaunchUriAsync(new Uri(target)))
                    await Windows.System.Launcher.LaunchUriAsync(new Uri("ms-settings:privacy"));
            }
            catch (Exception) { Warn("Откройте настройки конфиденциальности Windows и повторите выбор источника."); }
        }
        access.Click += async (_, _) => await OpenPermission(source.SelectedIndex == 2
            ? "ms-settings:sound" : "ms-settings:privacy-graphicscaptureprogrammatic");
        micAccess.Click += async (_, _) => await OpenPermission("ms-settings:privacy-microphone");
        setup.Children.Add(access);
        setup.Children.Add(micAccess);
        setup.Children.Add(image);
        setup.Children.Add(new TextBlock { Text = T("Предупредите участников о записи."), TextWrapping = TextWrapping.Wrap });
        // Keep permission feedback and controls visible when the preview or
        // the permission shortcut makes the setup form taller than the window.
        var scroll = new ScrollViewer
        {
            MaxHeight = Math.Max(95, root.Size.Height - 270),
            Content = new StackPanel { Spacing = 10, Children = { setup, overlay } }
        };
        var controls = new StackPanel
        {
            Orientation = Orientation.Horizontal, Spacing = 10, Children = { pause, mute }
        };
        dialog.Content = new StackPanel
        {
            Width = Math.Clamp(root.Size.Width - 105, 240, 428), Spacing = 8,
            Children = { scroll, status, warning, controls }
        };
        scroll.SizeChanged += (_, _) =>
        {
            if (!recording && (ready || access.Visibility == Visibility.Visible))
                scroll.ChangeView(null, scroll.ScrollableHeight, null, true);
        };
        dialog.PrimaryButtonClick += async (_, args) =>
        {
            args.Cancel = true;
            if (recording) await Finish();
            else await Begin(true);
        };
        dialog.SecondaryButtonClick += async (_, args) =>
        {
            args.Cancel = true;
            if (ready) { await StopPreview(); ClearSelection(); Controls(); }
            else await Begin(false);
        };
        dialog.Closing += (_, args) => args.Cancel = !closing && (busy || recording);
        pause.Click += (_, _) => Command(RecordingCommand.Pause);
        mute.Click += (_, _) => Command(RecordingCommand.Mute);
        timer.Tick += async (_, _) =>
        {
            if (busy || closing || (!recording && !ready)) return;
            if (!paused && Environment.TickCount64 >= nextAudioCheck)
            {
                nextAudioCheck = Environment.TickCount64 + 1000;
                if (!CheckInputs())
                {
                    if (recording) { StopReason = DeviceFailure; await Finish(); }
                    else { await StopPreview(); Controls(); status.Text = T("Доступ к источнику прерван."); }
                    return;
                }
            }
            RefreshRecording();
        };
        Controls();
        await dialog.ShowAsync();
        await StopPreview();
    }

    private void RememberPanel()
    {
        if (!canShow) return;
        try
        {
            if (overlay.IsChecked == true) File.Delete(PanelFlag);
            else
            {
                Directory.CreateDirectory(library.Root);
                if (!File.Exists(PanelFlag)) File.Open(PanelFlag, FileMode.CreateNew).Dispose();
            }
        }
        catch (Exception) { Warn("Не удалось запомнить видимость панели."); }
    }

    private void Warn(string text)
    {
        warning.Text = T(text);
        warning.Visibility = Visibility.Visible;
        tray?.Notify(warning.Text);
    }

    private async Task DiskChanged(RecordingOutput? sender, DiskState state)
    {
        if ((output != sender && lateMicrophone != sender) || sender == null || !recording || closing || busy) return;
        if (state is DiskState.Stop or DiskState.Failed)
        {
            StopReason = state == DiskState.Stop ? "Запись остановлена из-за нехватки места на диске." : DiskFailure;
            await Finish();
        }
        else if (state == DiskState.Low) Warn(LowSpace);
        else if (warning.Text == T(LowSpace)) warning.Visibility = Visibility.Collapsed;
    }

    private bool CheckInputs()
    {
        try
        {
            using var devices = new MMDeviceEnumerator();
            return Check(microphoneRoute, false) && Check(systemRoute, true);

            bool Check(InputMonitor? route, bool loopback)
            {
                if (route == null) return true;
                var flow = loopback ? DataFlow.Render : DataFlow.Capture;
                bool optional = !loopback && recording && (recorder != null || systemRoute != null);
                string? id = null;
                try
                {
                    using var endpoint = devices.HasDefaultAudioEndpoint(flow, Role.Console)
                        ? devices.GetDefaultAudioEndpoint(flow, Role.Console) : null;
                    id = sound == null || (loopback && recorder != null) ? endpoint?.ID : sound.FollowDefault(loopback, endpoint);
                }
                catch (Exception e) when (e.HResult == unchecked((int)0x80070490)) { /* device removal in progress */ }
                catch (Exception e) when (optional && e.HResult == unchecked((int)0x80070005))
                {
                    return DisableMicrophone();
                }
                var change = route.Update(id, Environment.TickCount64, optional);
                switch (change)
                {
                    case InputState.Stop: return false;
                    case InputState.Disable: return DisableMicrophone();
                    case InputState.Lost:
                        Warn(loopback ? "Системный звук недоступен. Ищем новый выход по умолчанию." :
                            "Микрофон отключён. Ищем новый вход по умолчанию.");
                        break;
                    case InputState.Restored:
                    case InputState.Switched:
                        Warn(loopback ? "Системный звук снова доступен." :
                            change == InputState.Restored ? "Микрофон снова доступен." : "Используется новый микрофон по умолчанию.");
                        break;
                }
                return true;
            }
        }
        catch (Exception) { return false; }
    }

    private RecordingStatus State => new(elapsed.Elapsed.ToString(@"hh\:mm\:ss"), paused,
        true, muted || mic.IsChecked != true, showing, canShow);

    private void SetPanel(bool visible)
    {
        if (visible && canShow)
        {
            try
            {
                panel ??= new RecordingPanel(true, Command);
                showing = panel.Show(source.SelectedIndex == 0, State with { Shown = true });
            }
            catch (Exception) { showing = false; }
            if (!showing)
            {
                canShow = false;
                overlay.IsEnabled = false;
                Warn("Панель недоступна. Управляйте записью в этом окне или через значок в трее.");
                RestoreControls();
            }
        }
        else { panel?.Hide(); showing = false; }
        overlay.IsChecked = showing;
        RefreshRecording();
    }

    private void RefreshRecording()
    {
        if (!recording || busy) return;
        var info = State;
        if (status.Text != info.Title) status.Text = info.Title;
        if (!Equals(pause.Content, info.PauseAction)) pause.Content = info.PauseAction;
        if (!Equals(mute.Content, info.MicAction)) mute.Content = info.MicAction;
        if (showing) panel?.Render(info, Math.Max(muted ? 0 : inputLevel.Value, outputLevel.Value));
        tray?.Update(info);
    }

    internal void RestoreControls()
    {
        if (App.RootWindow?.AppWindow.Presenter is OverlappedPresenter host && host.State == OverlappedPresenterState.Minimized)
            host.Restore();
        App.RootWindow?.Activate();
        minimized = false;
    }

    private void StartControls()
    {
        setup.Visibility = Visibility.Collapsed;
        try { tray = new RecordingTray(Command, State); }
        catch (Exception) { App.Trace("tray-unavailable"); }
        SetPanel(overlay.IsChecked == true);
        // The taskbar always brings back the regular controls, even after
        // Explorer restarts or a user hides the floating window.
        if (canShow && (showing || tray?.Visible == true) &&
            App.RootWindow?.AppWindow.Presenter is OverlappedPresenter host)
        {
            host.Minimize();
            minimized = true;
        }
        timer.Start();
        if (output?.State == DiskState.Low) Warn(LowSpace);
    }

    private bool SetRecorderMicVolume(float volume)
    {
        if (audioInput == null || recorder == null) return false;
        var previous = audioInput.Volume;
        audioInput.Volume = volume;
        if (recorder.GetDynamicOptionsBuilder().SetUpdatedAudioSource(audioInput).Apply()) return true;
        audioInput.Volume = previous;
        return false;
    }

    private bool DisableMicrophone()
    {
        // A video recording may already contain a native microphone.
        // Never allow that source to become audible on a later reconnect.
        if (audioInput != null && !muted && !SetRecorderMicVolume(0)) return false;
        sound?.ReleaseMicrophone();
        microphoneRoute = null;
        mic.IsChecked = false;
        muted = true;
        inputLevel.Value = 0;
        Warn("Микрофон недоступен. Запись продолжается без него.");
        return true;
    }

    private void EnableMicrophone()
    {
        using var devices = new MMDeviceEnumerator();
        using var input = devices.GetDefaultAudioEndpoint(DataFlow.Capture, Role.Console);
        if (audioInput != null)
        {
            if (!SetRecorderMicVolume(1)) throw new InvalidOperationException();
        }
        else if (sound == null)
        {
            // ScreenRecorderLib cannot add a new device during capture.
            // Defer even creating WASAPI input until the explicit command.
            var folder = Path.GetDirectoryName(writerLock!.Name)!;
            var dispatcher = status.DispatcherQueue;
            RecordingOutput? pcm = null;
            try
            {
                pcm = new RecordingOutput(folder, false, elapsed,
                    state => dispatcher.TryEnqueue(async () => await DiskChanged(pcm, state)));
                File.WriteAllText(Path.Combine(folder,"microphone.ms"),
                    elapsed.ElapsedMilliseconds.ToString(System.Globalization.CultureInfo.InvariantCulture));
                var stream = new AudioMix(pcm, input, null,
                    (level, _) => dispatcher.TryEnqueue(() => { if (lateMicrophone == pcm) inputLevel.Value = level; }),
                    () => dispatcher.TryEnqueue(async () => {
                        if (lateMicrophone == pcm && recording) { StopReason = DeviceFailure; await Finish(); }
                    }), startPaused: paused);
                lateMicrophone = pcm;
                sound = stream;
            }
            catch
            {
                pcm?.Dispose();
                if (pcm != null && new FileInfo(Path.Combine(folder,"capture.pcm")).Length == 0)
                    File.Delete(Path.Combine(folder,"capture.pcm"));
                throw;
            }
        }
        else if (sound.FollowDefault(false, input) == null) throw new InvalidOperationException();
        microphoneRoute = new InputMonitor(input.ID);
        mic.IsChecked = true;
        muted = false;
        if (sound != null) sound.Muted = false;
    }

    private async void Command(RecordingCommand command)
    {
        if (!recording || busy || closing) return;
        try
        {
            switch (command)
            {
                case RecordingCommand.Pause:
                    if (paused) recorder?.Resume(); else recorder?.Pause();
                    paused = !paused;
                    if (sound != null) sound.Paused = paused;
                    if (paused) elapsed.Stop(); else elapsed.Start();
                    break;
                case RecordingCommand.Quit:
                    App.RootWindow?.ExitApp();
                    return;
                case RecordingCommand.Mute when mic.IsChecked != true:
                    EnableMicrophone();
                    break;
                case RecordingCommand.Mute:
                    if (audioInput != null && !SetRecorderMicVolume(muted ? 1 : 0))
                        throw new InvalidOperationException();
                    muted = !muted;
                    if (sound != null) sound.Muted = muted;
                    break;
                case RecordingCommand.TogglePanel:
                    SetPanel(!showing);
                    RememberPanel();
                    return;
                case RecordingCommand.Controls:
                    RestoreControls();
                    return;
                case RecordingCommand.Finish:
                    await Finish();
                    return;
            }
            RefreshRecording();
        }
        catch (Exception)
        {
            Warn("Команда не выполнена. Проверьте устройство записи.");
            RestoreControls();
        }
    }

    private void CloseControls()
    {
        timer.Stop();
        elapsed.Stop();
        tray?.Dispose();
        tray = null;
        panel?.Dispose();
        panel = null;
        showing = false;
    }

    private void Controls()
    {
        foreach (Control c in new Control[] { title, source, mic, system, transcribe, voices, projectPicker, access, micAccess })
            c.IsEnabled = !busy && !ready && !recording;
        overlay.IsEnabled = canShow && !busy;
        transcribe.IsEnabled = transcribe.IsEnabled && library.HasSpeechModel &&
            (mic.IsChecked == true || system.IsChecked == true);
        pause.IsEnabled = mute.IsEnabled = !busy;
        dialog.IsPrimaryButtonEnabled = dialog.IsSecondaryButtonEnabled = !busy;
        voices.IsEnabled = transcribe.IsEnabled && transcribe.IsChecked == true && voicesInstalled;
        dialog.PrimaryButtonText = T(recording ? "Завершить" : "Записать");
        dialog.SecondaryButtonText = T(recording ? "" : ready ? "Закрыть просмотр" : "Предпросмотр");
        dialog.CloseButtonText = recording ? "" : T("Отмена");
        mute.Visibility = recording ? Visibility.Visible : Visibility.Collapsed;
        pause.Visibility = recording ? Visibility.Visible : Visibility.Collapsed;
    }

    private async Task<RecordingSourceBase> Pick()
    {
        if (!GraphicsCaptureSession.IsSupported()) throw new InvalidOperationException();
        var picker = new GraphicsCapturePicker();
        WinRT.Interop.InitializeWithWindow.Initialize(picker, App.WindowHandle);
        var item = await picker.PickSingleItemAsync() ?? throw new OperationCanceledException();
        // Never substitute the primary display or an arbitrarily selected window
        // if the picker gave an ambiguous label.
        var windows = Recorder.GetWindows().Where(w => w.Title == item.DisplayName).ToList();
        var displays = Recorder.GetDisplays()
            .Where(d => CaptureSelection.Matches(item.DisplayName,d.FriendlyName,d.DeviceName)).ToList();
        if (source.SelectedIndex == 1 && displays.Count == 0)
        {
            var found = windows.Single();
            if (!found.IsValidWindow() || found.Pid == null || found.Pid == Environment.ProcessId) throw new InvalidOperationException();
            picked = item;
            pickedPid = found.Pid;
            return new WindowRecordingSource(found.Handle) { IsBorderRequired = true };
        }
        if (source.SelectedIndex != 0 || windows.Count != 0) throw new InvalidOperationException();
        var display = displays.Single();
        if (!CaptureSelection.SameSize(display.DeviceName, item.Size.Width, item.Size.Height)) throw new InvalidOperationException();
        picked = item;
        return new DisplayRecordingSource(display.DeviceName) { RecorderApi = RecorderApi.WindowsGraphicsCapture, IsBorderRequired = true };
    }

    private void ClearSelection()
    {
        chosen = null;
        picked = null;
        pickedPid = null;
    }

    private bool StillSelected()
    {
        if (picked == null) return false;
        if (chosen is WindowRecordingSource window)
            return Recorder.GetWindows().Any(w => w.Handle == window.Handle && w.IsValidWindow() &&
                w.Pid == pickedPid && w.Title == picked.DisplayName);
        return chosen is DisplayRecordingSource screen &&
            CaptureSelection.SameSize(screen.DeviceName,picked.Size.Width,picked.Size.Height) &&
            Recorder.GetDisplays().Count(d => d.DeviceName == screen.DeviceName &&
                CaptureSelection.Matches(picked.DisplayName,d.FriendlyName,d.DeviceName)) == 1;
    }

    private async Task Begin(bool write)
    {
        if (busy || recording) return;
        busy = true;
        Controls();
        string? folder = null;
        warning.Visibility = Visibility.Collapsed;
        try
        {
            var microphone = mic.IsChecked == true;
            var loopback = system.IsChecked == true;
            access.Visibility = micAccess.Visibility = Visibility.Collapsed;
            access.Content = T(source.SelectedIndex == 2 ? "Настройки звука" : "Доступ к захвату экрана");
            if (source.SelectedIndex == 2 && !microphone && !loopback) { status.Text = T("Выберите хотя бы один источник звука."); return; }
            if (ready) await StopPreview();
            bool video = source.SelectedIndex != 2;
            if (video)
            {
                chosen ??= await Pick();
                if (!StillSelected()) throw new InvalidOperationException();
                if (source.SelectedIndex == 0) ExcludeWindows();
                if (loopback && pickedPid.HasValue && !OperatingSystem.IsWindowsVersionAtLeast(10, 0, 20348))
                {
                    status.Text = T("Эта версия Windows не поддерживает звук отдельного приложения. Выключите системный звук.");
                    return;
                }
            }
            using var devices = new MMDeviceEnumerator();
            using var input = microphone ? devices.GetDefaultAudioEndpoint(DataFlow.Capture, Role.Console) : null;
            using var speakers = loopback ? devices.GetDefaultAudioEndpoint(DataFlow.Render, Role.Console) : null;
            var dispatcher = status.DispatcherQueue;
            if (write)
            {
                Directory.CreateDirectory(library.Root);
                if (RecordingSpace.Check(library.Root, video) == DiskState.Stop)
                {
                    status.Text = T("Недостаточно места для записи. Освободите место на диске.");
                    return;
                }
                var processing = MeetingProcessing.Resolve(microphone || loopback, library.HasSpeechModel,
                    voicesInstalled, transcribe.IsChecked == true, voices.IsChecked == true);
                var session = new { id = Guid.NewGuid(), project = projects[Math.Max(0, projectPicker.SelectedIndex)], source = Sources[source.SelectedIndex],
                    title = string.IsNullOrWhiteSpace(title.Text) ? MeetingTitle() : title.Text.Trim(),
                    created = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds()/1000d,
                    model = library.SpeechModel, language = library.SpeechModel == "gigaam-v3-e2e-rnnt" ? "ru" : "",
                    transcribe = processing.Transcribe, diarize = processing.Diarize };
                folder = await DesktopWorker.RunAsync<string>(library.Root, new { action = "begin", session });
                writerLock = File.Open(Path.Combine(folder,"writer.lock"), FileMode.OpenOrCreate, FileAccess.Write, FileShare.None);
                if (!microphone && !loopback) File.WriteAllText(Path.Combine(folder,"silent.video"), "1");
                RecordingOutput? current = null;
                current = new RecordingOutput(folder, video, elapsed, state =>
                    dispatcher.TryEnqueue(async () => await DiskChanged(current, state)));
                output = current;
            }
            PlaybackGuard.SetRecording(loopback && !pickedPid.HasValue);
            microphoneRoute = input == null ? null : new InputMonitor(input.ID);
            systemRoute = speakers == null ? null : new InputMonitor(speakers.ID);
            if (video)
            {
                // Creating the recovery session awaited the worker. Verify the
                // chosen window and process once more before enabling audio.
                if (!StillSelected()) throw new InvalidOperationException();
                StartVideo(microphone, loopback);
            }
            else
            {
                AudioMix? current = null;
                current = new AudioMix(output, input, speakers, (a,b) =>
                    dispatcher.TryEnqueue(() =>
                    {
                        if (sound != current || current == null) return;
                        inputLevel.Value = a; outputLevel.Value = b;
                    }),
                    () => dispatcher.TryEnqueue(async () =>
                    {
                        if (sound != current || current == null) return;
                        if (recording) { StopReason = DeviceFailure; await Finish(); }
                        else await StopPreview();
                    }));
                sound = current;
            }
            recording = write;
            ready = !write;
            HasRecording = write;
            if (write) elapsed.Restart();
            else timer.Start();
            status.Text = T(write ? "Идёт запись" : "Предпросмотр · файл не создаётся");
        }
        catch (OperationCanceledException) { access.Visibility = Visibility.Visible; status.Text = T("Выбор отменён."); }
        catch (Exception)
        {
            access.Visibility = Visibility.Visible;
            if (mic.IsChecked == true) micAccess.Visibility = Visibility.Visible;
            var owned = writerLock != null;
            DisposeSources(); ClearSelection();
            if (owned && folder != null) RecordingOutput.RemoveEmptySession(folder);
            status.Text = T("Проверьте разрешения и аудиоустройства. В системном окне выберите источник указанного типа с уникальным названием.");
        }
        finally
        {
            if (!recording && !ready) { DisposeSources(); ClearSelection(); }
            busy = false; Controls();
            if (!recording && (ready || access.Visibility == Visibility.Visible))
                (ready ? (FrameworkElement)image : access).StartBringIntoView();
        }
        if (recording)
        {
            try { StartControls(); }
            catch (Exception) { RestoreControls(); timer.Start(); Warn("Панель недоступна. Управляйте записью в этом окне или через значок в трее."); }
            RefreshRecording();
        }
    }

    private void StartVideo(bool microphone, bool loopback)
    {
        var options = RecorderOptions.Default;
        // The library's defaults can include the primary display and loopback.
        // Start with an empty allow-list and add only the user's choices.
        options.SourceOptions.RecordingSources.Clear();
        options.AudioOptions.AudioSources.Clear();
        options.SourceOptions.RecordingSources.Add(chosen!);
        options.VideoEncoderOptions.IsFragmentedMp4Enabled = true;
        options.VideoEncoderOptions.IsHardwareEncodingEnabled = true;
        options.VideoEncoderOptions.Framerate = 24;
        options.AudioOptions.IsAudioEnabled = microphone || loopback;
        options.AudioOptions.IsAudioPacketPreviewEnabled = microphone || loopback;
        if (microphone)
        {
            // ScreenRecorderLib 7 pins CaptureAudioSource.Default to a
            // specific device ID. An empty ID enables its WASAPI default
            // route and reconnect logic while retaining the source volume.
            audioInput = new CaptureAudioSource(string.Empty);
            options.AudioOptions.AudioSources.Add(audioInput);
        }
        if (loopback)
            options.AudioOptions.AudioSources.Add(pickedPid.HasValue
                ? new ProcessAudioSource(pickedPid.Value)
                : new LoopbackAudioSource(string.Empty));
        options.OutputOptions.IsVideoFramePreviewEnabled = output == null;
        options.OutputOptions.VideoFramePreviewSize = new ScreenSize(0, 160);
        image.Visibility = output == null ? Visibility.Visible : Visibility.Collapsed;
        var run = new TaskCompletionSource<bool>(TaskCreationOptions.RunContinuationsAsynchronously);
        completion = run;
        var active = Recorder.CreateRecorder(options);
        var ui = status.DispatcherQueue;
        recorder = active;
        active.OnRecordingComplete += (_,_) =>
        {
            run.TrySetResult(true);
            ui.TryEnqueue(async () =>
            {
                if (recorder != active || busy) return;
                if (recording) await Finish(); else { await StopPreview(); ClearSelection(); }
            });
        };
        active.OnRecordingFailed += (_,_) =>
        {
            run.TrySetResult(false);
            ui.TryEnqueue(async () => {
                if (recorder != active || busy) return;
                if (recording) await Finish(); else { await StopPreview(); ClearSelection(); }
                status.Text = T("Источник недоступен или запись была прервана.");
            });
        };
        active.OnAudioPacketRecorded += (_,args) =>
        {
            foreach (var packet in args.AudioData.Sources)
            {
                var level = Math.Clamp((double)packet.Gain,0,1);
                var input = packet.Id == audioInput?.ID;
                ui.TryEnqueue(() => { if (recorder != active) return; if (input) inputLevel.Value = level; else outputLevel.Value = level; });
            }
        };
        long? darkSince = null;
        var warnedDark = false;
        active.OnFrameRecorded += (_,args) =>
        {
            var data = args.BitmapData;
            if (data == null || data.Width <= 0 || data.Height <= 0 ||
                data.Length != data.Width * data.Height * 4 || data.Length > 16_000_000 ||
                Interlocked.Exchange(ref framePending,1)!=0) return;
            var pixels = new byte[data.Length];
            Marshal.Copy(data.Data, pixels,0,pixels.Length);
            int width = data.Width, height = data.Height;
            ui.TryEnqueue(() => {
                try
                {
                    if (recorder != active) return;
                    if (!recording && !warnedDark)
                    {
                        // Preview pixels are already in memory. Never widen the
                        // capture scope to work around an unavailable window.
                        var dark = true;
                        for (int y = 1; y < height - 1 && dark; y += 4)
                        for (int x = 1; x < width - 1; x += 4)
                        {
                            int n = 4 * (y * width + x);
                            if (pixels[n] > 18 || pixels[n + 1] > 18 || pixels[n + 2] > 18)
                            {
                                dark = false;
                                break;
                            }
                        }
                        if (dark) darkSince ??= Environment.TickCount64;
                        else darkSince = null;
                        if (darkSince is long start && Environment.TickCount64 - start > 2000)
                        {
                            warnedDark = true;
                            Warn("В предпросмотре чёрный кадр. Разверните выбранное окно и проверьте, разрешена ли его запись.");
                        }
                    }
                    var bitmap = new WriteableBitmap(width,height);
                    using var stream = bitmap.PixelBuffer.AsStream();
                    stream.Write(pixels);
                    bitmap.Invalidate();
                    image.Source = bitmap;
                }
                finally { Interlocked.Exchange(ref framePending,0); }
            });
        };
        active.Record(output ?? Stream.Null);
    }

    private async Task StopSources()
    {
        sound?.Dispose(); sound = null;
        if (recorder != null && completion != null)
        {
            if (!completion.Task.IsCompleted) recorder.Stop();
            if (!await completion.Task.WaitAsync(TimeSpan.FromSeconds(25)) && recording)
                StopReason ??= "Источник недоступен или запись была прервана.";
        }
        DisposeSources();
    }
    private async Task StopPreview()
    {
        if (!ready) return;
        timer.Stop();
        ready = false;
        var wasBusy = busy;
        busy = true;
        Controls();
        try { await StopSources(); }
        catch (Exception) { status.Text = T("Доступ к источнику прерван."); }
        finally { DisposeSources(); busy = wasBusy; Controls(); }
    }
    private async Task Finish()
    {
        if (busy || !recording) return;
        busy = true; Controls(); CloseControls();
        status.Text = T("Завершаем запись…");
        var folder = writerLock == null ? null : Path.GetDirectoryName(writerLock.Name);
        try { await StopSources(); }
        catch { StopReason ??= "Источник недоступен или запись была прервана."; DisposeSources(); }
        if (StopReason != null && folder != null && RecordingOutput.RemoveEmptySession(folder))
            HasRecording = false;
        recording = false; closing = true;
        if (minimized) RestoreControls();
        dialog.Hide();
    }
    private void DisposeSources()
    {
        try
        {
            sound?.Dispose();
            recorder?.Dispose();
        }
        finally
        {
            sound = null; recorder = null; audioInput = null;
            microphoneRoute = systemRoute = null;
            foreach (var (handle, previous) in hiddenWindows) SetWindowDisplayAffinity(handle, previous);
            hiddenWindows.Clear();
            PlaybackGuard.SetRecording(false);
            lateMicrophone?.Dispose();
            if (lateMicrophone?.State == DiskState.Failed) StopReason = DiskFailure;
            lateMicrophone = null;
            output?.Dispose();
            if (output?.State == DiskState.Failed) StopReason = DiskFailure;
            output = null;
            writerLock?.Dispose(); writerLock = null;
        }
        inputLevel.Value = outputLevel.Value = 0;
        image.Source = null; image.Visibility = Visibility.Collapsed;
    }
    public void Dispose() { CloseControls(); DisposeSources(); ClearSelection(); }
}
