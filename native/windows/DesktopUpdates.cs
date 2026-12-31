using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using System.Text.Json;
using static Zvukopis.Ui;

namespace Zvukopis;

internal sealed record Delivery(bool success, long time);
internal sealed record DesktopStatus(Delivery? diagnostics, Delivery? usage, long? @checked,
    bool downloading, bool paused, long received, long total);

public sealed partial class LibraryPage
{
    private readonly DispatcherTimer updateTimer = new() { Interval = TimeSpan.FromHours(6) };
    private bool checkingUpdate;
    private void StartUpdates()
    {
        _ = Metric("startup", true);
        if (UpdateHandoff.RolledBack)
        {
            // Do not immediately offer the same failed build again.
            App.Trace("update-rollback");
            ShowError(new IOException(T("Обновление не удалось. Запущена предыдущая версия. Медиатека сохранена.")));
            return;
        }
#if !DEBUG
        if (Offline) return;
        updateTimer.Tick += (_,_) => _ = CheckUpdate(true);
        updateTimer.Start();
        _ = CheckUpdate(true);
#endif
    }

    private bool CanRestartForUpdate() =>
        !disposed && Visibility == Visibility.Visible && !RecordingActive && !library.Saving &&
        App.RootWindow?.CanInstallUpdate == true &&
        !library.Document.Recordings.Any(r => r.Status == "В очереди");

    private string? readyVersion;
    private bool cachedUpdate, cancelRequested, updatesOpen;
    private string updateMessage = "";
    private Task? updateJob;

    private static string When(long? utc)
    {
        if (utc == null || utc < 0 || utc > 253402300799L) return T("Пока нет данных");
        return DateTimeOffset.FromUnixTimeSeconds(utc.Value).ToLocalTime().ToString("dd.MM.yyyy HH:mm");
    }

    private Task<DesktopStatus> ReadStatus() =>
        DesktopWorker.RunAsync<DesktopStatus>(library.Root, new { action = "desktop_status" });

    private async Task ControlTransfer(string command)
    {
        await DesktopWorker.RunAsync<bool>(library.Root, new { action = "update_control", command });
        if (command == "cancel") cancelRequested = true;
    }

    internal async Task<bool> StopUpdateForExit()
    {
        if (!checkingUpdate || updateJob == null) return true;
        try
        {
            if ((await ReadStatus()).downloading)
            {
                var prompt = new ContentDialog { XamlRoot = XamlRoot,
                    Title = T("Остановить загрузку обновления и выйти?"),
                    PrimaryButtonText = T("Остановить и выйти"), CloseButtonText = T("Отмена") };
                if (await prompt.ShowAsync() != ContentDialogResult.Primary) return false;
            }
            if (checkingUpdate) await ControlTransfer("cancel");
            await updateJob.WaitAsync(TimeSpan.FromSeconds(30));
            return true;
        }
        catch (Exception) { return !checkingUpdate; }
    }

    private void DisplayUpdateStatus()
    {
        if (disposed) return;
        UpdateStatus.Content = T(checkingUpdate ? "Проверка обновлений" : "Обновление") +
            (readyVersion == null ? "" : " · " + readyVersion);
        UpdateStatus.Visibility = checkingUpdate || readyVersion != null ? Visibility.Visible : Visibility.Collapsed;
    }

    private async Task CheckUpdate(bool automatic)
    {
        if (checkingUpdate || disposed || (automatic && !Settings.updates)) return;
        checkingUpdate = true;
        cancelRequested = false;
        updateMessage = "";
        DisplayUpdateStatus();
        try
        {
            var check = DesktopWorker.RunAsync<JsonElement>(library.Root, new { action = "update", automatic });
            updateJob = check;
            var info = await check;
            if (disposed) return;
            readyVersion = info.ValueKind == JsonValueKind.Object ? info.GetProperty("version").GetString() : null;
            cachedUpdate = readyVersion != null && info.TryGetProperty("cached", out var cached) && cached.GetBoolean();
            if (readyVersion == null) updateMessage = "Установлена актуальная версия.";
        }
        catch (Exception error)
        {
            updateMessage = cancelRequested ? "Загрузка отменена" : error.Message;
        }
        finally
        {
            checkingUpdate = false;
            DisplayUpdateStatus();
        }
    }

    private async void UpdateStatus_Click(object sender, RoutedEventArgs e)
    {
        try { await ShowUpdates(false); }
        catch (Exception error) { ShowError(error); }
    }

    private async Task ShowUpdates(bool check)
    {
        if (updatesOpen || disposed) return;
        updatesOpen = true;
        if (check && !checkingUpdate) _ = CheckUpdate(false);
        var version = typeof(App).Assembly.GetName().Version?.ToString(3) ?? "";
        var header = new TextBlock { Text = $"{T("Установленная версия")} · {version}", FontSize = 16 };
        var date = new TextBlock();
        var message = new TextBlock { TextWrapping = TextWrapping.Wrap };
        var status = new TextBlock { TextWrapping = TextWrapping.Wrap };
        var progress = new ProgressBar { Maximum = 1 };
        var pause = new Button();
        var cancel = new Button { Content = T("Отменить загрузку") };
        var controls = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8, Children = { pause, cancel } };
        var releases = new HyperlinkButton { Content = T("Релизы на GitHub"),
            NavigateUri = new Uri("https://github.com/alexlnos/zvukopis/releases") };
        var panel = new StackPanel { Width = Math.Clamp(XamlRoot.Size.Width - 150, 285, 432), Spacing = 10,
            Children = { header, date, message, progress, controls, releases, status } };
        var dialog = new ContentDialog { XamlRoot = XamlRoot, Title = T("Обновление"),
            Content = panel, PrimaryButtonText = T("Установить"), IsPrimaryButtonEnabled = false,
            SecondaryButtonText = T("Проверить ещё раз"), CloseButtonText = T("Позже") };
        dialog.Resources["ContentDialogMaxWidth"] = 542d;
        var timer = new DispatcherTimer { Interval = TimeSpan.FromMilliseconds(640) };
        bool busy = false, paused = false, closed = false;
        async Task Refresh()
        {
            if (busy || closed || disposed) return;
            busy = true;
            try
            {
                var info = await ReadStatus();
                if (closed || disposed) return;
                date.Text = $"{T("Последняя проверка")} · {When(info.@checked)}";
                var running = checkingUpdate || info.downloading;
                paused = info.paused;
                controls.Visibility = info.downloading ? Visibility.Visible : Visibility.Collapsed;
                progress.Visibility = running ? Visibility.Visible : Visibility.Collapsed;
                progress.IsIndeterminate = !info.downloading;
                progress.Value = Math.Clamp(info.received / (double)Math.Max(1, info.total), 0, 1);
                pause.Content = T(paused ? "Продолжить" : "Пауза");
                pause.IsEnabled = cancel.IsEnabled = !cancelRequested;
                dialog.IsSecondaryButtonEnabled = !running;
                dialog.IsPrimaryButtonEnabled = !running && readyVersion != null && CanRestartForUpdate();
                var transfer = T(paused ? "Загрузка приостановлена" : "Загрузка") +
                    $" · {progress.Value:P0}   {info.received / 1e6:F1} / {info.total / 1e6:F1} {T("МБ")}";
                message.Text = info.downloading ? transfer : running ? T("Проверка обновлений") + "…" :
                    readyVersion == null ? T(updateMessage) : $"{T("Обновление")} {readyVersion}\n" +
                    (cachedUpdate ? T("Доступен ранее проверенный пакет.") + "\n" : "") +
                    T("Подпись проверена. После установки Звукопись перезапустится. Если новая версия не откроется, восстановится предыдущая.");
                status.Text = !running && readyVersion != null && !dialog.IsPrimaryButtonEnabled
                    ? T("Закройте редакторы и дождитесь окончания обработки.") : "";
            }
            catch (Exception error) { status.Text = T(error.Message); }
            finally { busy = false; }
        }
        async Task Command(string command)
        {
            pause.IsEnabled = cancel.IsEnabled = false;
            try { await ControlTransfer(command); }
            catch (Exception error) { status.Text = T(error.Message); }
            await Refresh();
        }
        pause.Click += async (_, _) => await Command(paused ? "resume" : "pause");
        cancel.Click += async (_, _) => await Command("cancel");
        dialog.SecondaryButtonClick += (sender, args) => { args.Cancel = true; _ = CheckUpdate(false); };
        timer.Tick += async (_, _) => await Refresh();
        try
        {
            await Refresh();
            timer.Start();
            if (await dialog.ShowAsync() != ContentDialogResult.Primary || !CanRestartForUpdate() ||
                readyVersion is not { } approved || checkingUpdate) return;
            closed = true;
            timer.Stop();
            IsEnabled = false;
            try { await UpdateHandoff.Install(library.Root, approved, CanRestartForUpdate); }
            catch (Exception)
            {
                throw new IOException(T("Не удалось установить обновление. Проверьте соединение и дождитесь окончания обработки."));
            }
            finally { if (!disposed) IsEnabled = true; }
        }
        finally
        {
            closed = true;
            timer.Stop();
            updatesOpen = false;
        }
    }
}
