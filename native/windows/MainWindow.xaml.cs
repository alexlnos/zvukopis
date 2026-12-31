using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using System;
using System.IO;

namespace Zvukopis;

public sealed partial class MainWindow : Window
{
    private readonly Grid shell = new();
    private readonly LibraryPage libraryPage;
    private EditorPage? editorPage;
    private readonly Dictionary<Guid, (Window Window, EditorPage Page)> editors = new();
    private readonly Dictionary<Guid, PlaybackPoint> positions = new();
    private bool confirmingExit;
    internal bool CanInstallUpdate => editorPage == null && editors.Count == 0 && !libraryPage.ImportDialogActive &&
        libraryPage.SharedLibrary.ModelJobs.Active == 0 &&
        !libraryPage.SharedLibrary.Assistants.HasActive && !libraryPage.SharedLibrary.FileOperationActive && !Ui.SavingPreferences;

    internal MainWindow(CoreLibrary sharedLibrary)
    {
        App.Trace("main-window-start");
        Title = Ui.T("Звукопись");
        ExtendsContentIntoTitleBar = false;
        SystemBackdrop = new Microsoft.UI.Xaml.Media.MicaBackdrop();
        App.WindowHandle = WinRT.Interop.WindowNative.GetWindowHandle(this);
        var area = Microsoft.UI.Windowing.DisplayArea.GetFromWindowId(
            AppWindow.Id, Microsoft.UI.Windowing.DisplayAreaFallback.Primary).WorkArea;
        var width = Math.Min(1280, area.Width);
        var height = Math.Min(800, area.Height);
        AppWindow.MoveAndResize(new Windows.Graphics.RectInt32(
            area.X + (area.Width - width) / 2, area.Y + (area.Height - height) / 2, width, height));
        App.Trace("before-library");
        libraryPage = new LibraryPage(sharedLibrary);
        AppWindow.Closing += (_, args) =>
        {
            if (exiting) return;
            args.Cancel = true;
            if (!libraryPage.RecordingActive && libraryPage.TrayAvailable &&
                Environment.GetEnvironmentVariable("ZVUKOPIS_EXIT_ON_CLOSE") != "1")
            {
                AppWindow.Hide();
                return;
            }
            DispatcherQueue.TryEnqueue(ExitApp);
        };
        Closed += (_, _) => libraryPage.DisposeRecordingTray();
        shell.Children.Add(libraryPage);
        shell.RequestedTheme = Ui.Theme;
        Content = shell;
        App.Trace("after-library");
    }

    private bool exiting;

    internal void CloseForUpdate()
    {
        if (libraryPage.IsEnabled || libraryPage.RecordingActive || !CanInstallUpdate) throw new InvalidOperationException();
        exiting = true;
        try { Close(); }
        catch { exiting = false; throw; }
    }

    internal IEnumerable<nint> CaptureWindows()
    {
        yield return App.WindowHandle;
        foreach (var (window, _) in editors.Values) yield return WinRT.Interop.WindowNative.GetWindowHandle(window);
    }

    internal void RestoreWindow()
    {
        AppWindow.Show();
        if (AppWindow.Presenter is Microsoft.UI.Windowing.OverlappedPresenter presenter &&
            presenter.State == Microsoft.UI.Windowing.OverlappedPresenterState.Minimized) presenter.Restore();
        Activate();
    }

    internal async void ExitApp()
    {
        if (confirmingExit || exiting || !libraryPage.IsEnabled) return;
        confirmingExit = true;
        try
        {
            RestoreWindow();
            var store = libraryPage.SharedLibrary;
            if (editorPage != null && (!editorPage.IsEnabled || !editorPage.ReadyToLeave())) return;
            if (libraryPage.RecordingActive && !await libraryPage.FinishRecordingForExitAsync()) return;
            if (!await libraryPage.StopUpdateForExit()) return;
            if (store.ModelJobs.Active > 0)
            {
                var prompt = new ContentDialog { XamlRoot = shell.XamlRoot, Title = Ui.T("Остановить загрузки и выйти?"),
                    PrimaryButtonText = Ui.T("Остановить и выйти"), CloseButtonText = Ui.T("Отмена") };
                if (await prompt.ShowAsync() != ContentDialogResult.Primary) return;
                await store.ModelJobs.StopAllAsync();
            }
            if (store.Assistants.HasActive)
            {
                var dialog = new ContentDialog { XamlRoot = shell.XamlRoot,
                    Title = Ui.T("Остановить запросы и выйти?"),
                    Content = Ui.T("Помощник ещё работает. Если закрыть приложение, ответы не сохранятся."),
                    PrimaryButtonText = Ui.T("Остановить и выйти"), CloseButtonText = Ui.T("Отмена") };
                if (await dialog.ShowAsync() != ContentDialogResult.Primary) return;
            }
            if (store.Saving || store.FileOperationActive || libraryPage.RecordingActive || Ui.SavingPreferences ||
                libraryPage.ImportDialogActive || (editorPage != null && (!editorPage.IsEnabled || !editorPage.ReadyToLeave()))) return;
            foreach (var (window, page) in editors.Values)
                if (!page.IsEnabled || !page.ReadyToLeave()) { window.Activate(); return; }
            store.Assistants.StopAll();
            foreach (var (window, _) in editors.Values.ToArray()) window.Close();
            exiting = true;
            Close();
        }
        catch (Exception error) { App.Trace("exit-failed " + error.GetType().Name); }
        finally { confirmingExit = false; }
    }

    internal void OpenEditor(Guid id, bool detached = false, PlaybackPoint? start = null, EditHistory? history = null)
    {
        if (editorPage?.RecordingId == id) { RestoreWindow(); return; }
        if (editors.TryGetValue(id, out var existing)) { existing.Window.Activate(); return; }
        var library = libraryPage.SharedLibrary;
        var record = library.Document.Recordings.FirstOrDefault(r => r.Id == id);
        if (record == null || library.IsRemoving(id)) return;
        var resume = start ?? PositionOf(id);
        if (detached)
        {
            var window = new Window { Title = record.Title };
            var page = new EditorPage(id, library, resume, window, history);
            window.Content = page;
            var area = Microsoft.UI.Windowing.DisplayArea.GetFromWindowId(
                AppWindow.Id, Microsoft.UI.Windowing.DisplayAreaFallback.Primary).WorkArea;
            window.AppWindow.MoveAndResize(new Windows.Graphics.RectInt32(area.X + 24, area.Y + 24,
                Math.Min(1280, Math.Max(1, area.Width - 48)), Math.Min(800, Math.Max(1, area.Height - 48))));
            window.AppWindow.Closing += (_, args) =>
                args.Cancel = !page.IsEnabled || !page.ReadyToLeave() || library.Saving;
            window.Closed += (_, _) =>
            {
                page.ClosePlayer();
                editors.Remove(id);
                libraryPage.RefreshFromEditor();
            };
            editors.Add(id, (window, page));
            window.Activate();
            App.Trace("editor-window-open");
            return;
        }
        if (editorPage != null) return;
        editorPage = new EditorPage(id, library, resume);
        shell.Children.Add(editorPage);
        libraryPage.Visibility = Visibility.Collapsed;
    }

    internal void ApplyAppearance()
    {
        Title = Ui.T("Звукопись");
        shell.RequestedTheme = Ui.Theme;
        editorPage?.ApplyAppearance();
        foreach (var (_, page) in editors.Values) page.ApplyAppearance();
    }

    internal void ResumeJobs() => libraryPage.ResumeJobs();
    internal Task ConfigureMeeting(Recording item, XamlRoot owner) => libraryPage.ConfigureImport(item, root: owner);
    internal Task CancelRecognition(Guid id) => libraryPage.CancelImport(id);
    internal void RefreshMeeting(Guid id)
    {
        editorPage?.RefreshMeeting(id);
        if (editors.TryGetValue(id, out var editor)) editor.Page.RefreshMeeting(id);
        libraryPage.RefreshFromEditor();
    }
    internal void RefreshEditorChanges() => libraryPage.RefreshFromEditor();
    internal PlaybackPoint PositionOf(Guid id) => positions.GetValueOrDefault(id, PlaybackPoint.Start)
        with { Speed = PlaybackSettings.Selected };
    internal void Remember(Guid id, PlaybackPoint point) => positions[id] = point with { Playing = false };
    internal void Forget(Guid id) => positions.Remove(id);
    internal PlaybackPoint PauseForPreview(Guid id) =>
        editors.TryGetValue(id, out var editor) ? editor.Page.PauseForPreview() : PositionOf(id);

    internal void PreviewEnded(Guid id, PlaybackPoint point)
    {
        Remember(id, point);
        if (editors.TryGetValue(id, out var editor)) editor.Page.ReturnFromPreview(point);
    }

    internal async Task RenameRecord(Guid id, string title, Guid? project, bool titleChanged)
    {
        EditorPage? page = null;
        if (titleChanged && editors.TryGetValue(id, out var editor))
        {
            page = editor.Page;
            if (!page.IsEnabled || !page.ReadyToLeave()) { editor.Window.Activate(); return; }
            page.IsEnabled = false;
        }
        try
        {
            await libraryPage.SharedLibrary.RenameAsync(id, title, project);
            page?.RefreshTitle();
        }
        finally { if (page != null) page.IsEnabled = true; }
    }

    internal bool CloseEditor(Guid id)
    {
        if (!editors.TryGetValue(id, out var editor)) return true;
        if (!editor.Page.IsEnabled || !editor.Page.ReadyToLeave() || libraryPage.SharedLibrary.Saving)
        {
            editor.Window.Activate();
            return false;
        }
        editor.Window.Close();
        return !editors.ContainsKey(id);
    }

    internal void ShowLibrary()
    {
        if (editorPage is not null)
        {
            editorPage.ClosePlayer();
            shell.Children.Remove(editorPage);
            editorPage = null;
        }
        libraryPage.Visibility = Visibility.Visible;
        libraryPage.RefreshFromEditor();
    }
}
