using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Windows.ApplicationModel.DataTransfer;
using Windows.Storage;
using Windows.Storage.Pickers;
using static Zvukopis.Ui;

namespace Zvukopis;

public sealed partial class LibraryPage
{
    private bool preparingImport;
    internal bool ImportDialogActive => preparingImport;

    private static FileOpenPicker ImportPicker()
    {
        var picker = new FileOpenPicker { SuggestedStartLocation = PickerLocationId.DocumentsLibrary,
            CommitButtonText = T("Добавить") };
        WinRT.Interop.InitializeWithWindow.Initialize(picker, App.WindowHandle);
        foreach (var extension in ImportPlan.Extensions) picker.FileTypeFilter.Add(extension);
        return picker;
    }

    private async void Import_Click(object sender, RoutedEventArgs e)
    {
        try
        {
            if (preparingImport) return;
            var files = await ImportPicker().PickMultipleFilesAsync();
            if (files.Count > 0) await ConfigureImport(null, files.Select(f => f.Path).ToArray());
        }
        catch (Exception error) { ShowError(error); }
    }

    private void Import_DragOver(object sender, DragEventArgs args)
    {
        args.AcceptedOperation = !preparingImport && IsEnabled && args.DataView.Contains(StandardDataFormats.StorageItems)
            ? DataPackageOperation.Copy : DataPackageOperation.None;
        args.Handled = true;
    }

    private async void Import_Drop(object sender, DragEventArgs args)
    {
        if (preparingImport || disposed || !IsEnabled || !args.DataView.Contains(StandardDataFormats.StorageItems)) return;
        var deferral = args.GetDeferral();
        args.Handled = true;
        string[] paths;
        try
        {
            var items = await args.DataView.GetStorageItemsAsync();
            paths = items.OfType<StorageFile>().Select(f => f.Path).Where(ImportPlan.IsSupported).ToArray();
            args.AcceptedOperation = paths.Length > 0 ? DataPackageOperation.Copy : DataPackageOperation.None;
        }
        catch (Exception error) { ShowError(error); return; }
        finally { deferral.Complete(); }
        try { await ConfigureImport(null, paths); }
        catch (Exception error) { ShowError(error); }
    }

    internal async Task ConfigureImport(Recording? existing, string[]? input = null, XamlRoot? root = null)
    {
        if (disposed || preparingImport || !IsEnabled) return;
        var paths = input;
        if (existing != null)
        {
            // A failed import may have been created on another computer.
            // Keep the repair dialog usable even when its old path is not a Windows path.
            var path = existing.Capture != null ? library.MediaPath(existing) :
                Uri.TryCreate(existing.Source, UriKind.Absolute, out var source) && source.IsFile ? source.LocalPath : "";
            paths = [path];
        }
        if (paths == null || paths.Length == 0 || (existing == null && !paths.All(ImportPlan.IsSupported)))
            throw new InvalidDataException(T("Выберите локальный файл аудио или видео."));
        preparingImport = true;
        try
        {
            var rootView = root ?? XamlRoot;
            var initial = existing?.Model ?? library.SpeechModel;
            var lang = existing?.Language ?? "ru";
            var project = existing == null ? destination.ProjectId : existing.ProjectId;
            var count = existing?.SpeakerCount;
            var minutes = existing?.WantsMinutes == true;
            var diarize = existing?.Diarize ?? Settings.speakers;
            var previous = paths[0];
            while (true)
            {
                var models = await library.ModelsAsync();
                if (disposed) return;
                var speech = models.Where(m => m.Speech).OrderByDescending(m => m.Installed).ToArray();
                if (speech.Length == 0) throw new InvalidDataException(T("В каталоге нет моделей речи."));
                var projects = library.Document.Projects.ToArray();
                var panel = new StackPanel { Spacing = 10, Width = Math.Clamp(rootView.Size.Width - 140, 290, 445) };
                static string FileLabel(string path)
                {
                    var name = Path.GetFileName(path);
                    if (!ImportPlan.IsSupported(path) || !File.Exists(path)) return name;
                    try { return $"{name}   ·   {File.GetCreationTime(path):dd.MM.yyyy HH:mm}"; }
                    catch (IOException) { return name; }
                }
                var files = new TextBlock { TextWrapping = TextWrapping.Wrap,
                    Text = string.Join("\n", paths.Select(FileLabel)) };
                panel.Children.Add(new ScrollViewer { MaxHeight = 106, Content = files });
                if (existing?.Failure is { Length: > 0 } error)
                    panel.Children.Add(new TextBlock { TextWrapping = TextWrapping.Wrap, Text = T(error) });
                var projectPicker = new ComboBox { Header = T("Проект"), HorizontalAlignment = HorizontalAlignment.Stretch,
                    ItemsSource = projects.Select(p => p.Name).Prepend(T("Без проекта")).ToArray(),
                    SelectedIndex = Array.FindIndex(projects, p => p.Id == project) + 1 };
                panel.Children.Add(projectPicker);
                var modelPicker = new ComboBox { Header = T("Модель речи"), HorizontalAlignment = HorizontalAlignment.Stretch,
                    ItemsSource = speech.Select(m => T(m.Title) + (m.Installed ? "" : " · " + T("Не установлена"))).ToArray(),
                    SelectedIndex = Math.Max(0, Array.FindIndex(speech, m => m.Id == initial &&
                        (m.Installed || existing != null || !speech.Any(v => v.Installed)))) };
                panel.Children.Add(modelPicker);
                var language = new ComboBox { Header = T("Язык записи"), HorizontalAlignment = HorizontalAlignment.Stretch,
                    ItemsSource = new[] { "Определить автоматически","Русский","Английский","Французский","Немецкий",
                        "Испанский","Итальянский","Португальский","Украинский","Польский","Китайский","Японский",
                        "Корейский","Турецкий","Арабский" }.Select(T).ToArray(),
                    SelectedIndex = Math.Max(0, Array.IndexOf(ImportPlan.Languages, lang)) };
                panel.Children.Add(language);
                var fixedLanguage = new TextBlock();
                panel.Children.Add(fixedLanguage);
                var speakerReady = models.Any(m => m.Id == "pyannote-community-1" && m.Installed);
                var voices = new CheckBox { Content = T("Разделить по спикерам"), IsEnabled = speakerReady,
                    IsChecked = speakerReady && diarize };
                var maximum = new NumberBox { Header = T("Максимум участников (пусто — автоматически)"), Minimum = 1, Maximum = Math.Clamp(existing?.SpeakerCount ?? 12, 12, 32),
                    Value = count ?? double.NaN, Visibility = voices.IsChecked == true ? Visibility.Visible : Visibility.Collapsed };
                voices.Click += (_, _) => maximum.Visibility = voices.IsChecked == true ? Visibility.Visible : Visibility.Collapsed;
                panel.Children.Add(voices);
                panel.Children.Add(maximum);
                var review = new CheckBox { Content = T("Облачный протокол"), IsChecked = minutes };
                panel.Children.Add(review);
                var reviewHint = new TextBlock { TextWrapping = TextWrapping.Wrap,
                    Text = T("После расшифровки откроется протокол. Вы сможете проверить текст и выбрать сервис."),
                    Visibility = minutes ? Visibility.Visible : Visibility.Collapsed };
                review.Click += (_, _) => reviewHint.Visibility = review.IsChecked == true ? Visibility.Visible : Visibility.Collapsed;
                panel.Children.Add(reviewHint);
                var catalog = new Button { Content = T("Каталог…") };
                var actions = new StackPanel { Spacing = 8, Orientation = Orientation.Horizontal, Children = { catalog } };
                panel.Children.Add(actions);
                var options = new ContentDialog { XamlRoot = rootView,
                    Title = existing == null ? $"{T("Импорт файлов")} · {paths.Length}" : T("Параметры записи"),
                    Content = new ScrollViewer { Content = panel, MaxHeight = Math.Max(185, rootView.Size.Height - 208),
                        HorizontalScrollBarVisibility = ScrollBarVisibility.Disabled, VerticalScrollBarVisibility = ScrollBarVisibility.Auto },
                    PrimaryButtonText = T(existing?.Status == "Ошибка" ? "Повторить" : "Расшифровать"),
                    SecondaryButtonText = existing?.Capture == null ? T("В черновики") : "", CloseButtonText = T("Отмена") };
                options.Resources["ContentDialogMaxWidth"] = 560d;
                bool chooseModel = false, replace = false;
                catalog.Click += (_, _) => { chooseModel = true; options.Hide(); };
                void ShowSettings()
                {
                    if (modelPicker.SelectedIndex < 0) return;
                    var model = speech[modelPicker.SelectedIndex];
                    var supported = paths.All(ImportPlan.IsSupported);
                    options.IsPrimaryButtonEnabled = model.Installed && supported && paths.All(File.Exists);
                    options.IsSecondaryButtonEnabled = supported;
                    var whisper = model.Id.StartsWith("whisper", StringComparison.Ordinal);
                    language.Visibility = whisper ? Visibility.Visible : Visibility.Collapsed;
                    fixedLanguage.Visibility = whisper ? Visibility.Collapsed : Visibility.Visible;
                    fixedLanguage.Text = T("Язык записи") + " · " + T(model.Id == "gigaam-v3-e2e-rnnt"
                        ? "Русский" : "Определить автоматически");
                }
                modelPicker.SelectionChanged += (_, _) => ShowSettings();
                if (existing is { Capture: null, Media: null } && existing.Transcript.Phrases.Count == 0)
                {
                    var pick = new Button { Content = T("Выбрать файл…") };
                    var reset = new Button { Content = T("Вернуть прежний"),
                        Visibility = previous == paths[0] ? Visibility.Collapsed : Visibility.Visible };
                    pick.Click += (_, _) => { replace = true; options.Hide(); };
                    reset.Click += (_, _) => { paths[0] = previous; files.Text = FileLabel(previous);
                        reset.Visibility = Visibility.Collapsed; ShowSettings(); };
                    actions.Children.Add(pick);
                    actions.Children.Add(reset);
                }
                if (paths.Any(path => !ImportPlan.IsSupported(path) || !File.Exists(path)))
                    panel.Children.Add(new TextBlock { Text = T("Оригинал отсутствует по прежнему пути."), TextWrapping = TextWrapping.Wrap });
                ShowSettings();
                var answer = await options.ShowAsync();
                if (disposed || (answer == ContentDialogResult.None && !chooseModel && !replace)) return;
                initial = speech[modelPicker.SelectedIndex].Id;
                project = projectPicker.SelectedIndex <= 0 ? null : projects[projectPicker.SelectedIndex - 1].Id;
                lang = ImportPlan.Languages[language.SelectedIndex];
                minutes = review.IsChecked == true;
                diarize = voices.IsChecked == true;
                count = double.IsFinite(maximum.Value) ? (int)Math.Round(maximum.Value) : null;
                if (replace)
                {
                    var file = await ImportPicker().PickSingleFileAsync();
                    if (file != null && ImportPlan.IsSupported(file.Path)) paths[0] = file.Path;
                    continue;
                }
                if (chooseModel)
                {
                    var old = library.SpeechModel;
                    await new ModelsDialog(library).ShowAsync(rootView);
                    if (old != library.SpeechModel) initial = library.SpeechModel;
                    continue;
                }
                var plan = new ImportPlan(initial, lang, project, diarize, count, minutes, answer == ContentDialogResult.Secondary);
                await library.ConfigureImportAsync(paths, plan, existing?.Id);
                if (existing?.Capture == null)
                {
                    query = LibrarySearch.Text = "";
                    destination = new("queue", null);
                }
                RefreshCards();
                if (!plan.Draft) ResumeJobs();
                if (existing != null) App.RootWindow?.RefreshMeeting(existing.Id);
                break;
            }
        }
        finally { preparingImport = false; }
    }

    internal async Task CancelImport(Guid id)
    {
        try
        {
            if (await recognitionQueue.CancelAsync(id, () => library.CancelImportAsync(id)))
            {
                RefreshCards();
                App.RootWindow?.RefreshMeeting(id);
            }
        }
        catch { ResumeJobs(); throw; }
    }
}
