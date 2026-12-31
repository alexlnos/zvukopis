using Microsoft.UI;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Controls.Primitives;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media;
using static Zvukopis.Ui;

namespace Zvukopis;

public sealed partial class LibraryPage
{
    private static readonly (Windows.UI.Color Color, string Label)[] Palette =
    [
        (Colors.RoyalBlue, "Синий"), (Colors.MediumPurple, "Фиолетовый"),
        (Colors.DeepPink, "Розовый"), (Colors.IndianRed, "Красный"),
        (Colors.DarkOrange, "Оранжевый"), (Colors.Goldenrod, "Золотой"),
        (Colors.SeaGreen, "Зелёный"), (Colors.DarkCyan, "Бирюзовый")
    ];

    private static SolidColorBrush ProjectBrush(int index) =>
        new(Palette[Math.Clamp(index, 0, Palette.Length - 1)].Color);

    private void MenuAction(MenuFlyout menu, string title, Func<Task> action)
    {
        var item = new MenuFlyoutItem { Text = T(title) };
        if (title == "Открыть редактор") Microsoft.UI.Xaml.Automation.AutomationProperties.SetAutomationId(item, "OpenEditor");
        item.Click += async (_, _) =>
        {
            if (disposed) return;
            try { await action(); }
            catch (OperationCanceledException) { }
            catch (Exception error) { ShowError(error); }
        };
        menu.Items.Add(item);
    }

    private MenuFlyout ProjectMenu(Guid id)
    {
        var menu = new MenuFlyout();
        MenuAction(menu, "Изменить проект…", () => EditProject(id));
        MenuAction(menu, "Удалить проект…", () => RemoveProject(id));
        return menu;
    }

    private async Task EditProject(Guid? id)
    {
        var old = library.Document.Projects.FirstOrDefault(p => p.Id == id);
        if (id.HasValue && old == null) return;
        var name = new TextBox { Header = T("Название проекта"), MaxLength = Math.Max(80, old?.Name.Length ?? 0),
            Text = old?.Name ?? "", MinWidth = 320 };
        var color = new ComboBox { Header = T("Цвет"), HorizontalAlignment = HorizontalAlignment.Stretch };
        for (var i = 0; i < Palette.Length; i++)
        {
            color.Items.Add(new StackPanel { Orientation = Orientation.Horizontal, Spacing = 10,
                Children = { new FontIcon { Glyph = "\uE91F", FontSize = 16, Foreground = ProjectBrush(i) },
                             new TextBlock { Text = T(Palette[i].Label) } } });
        }
        color.SelectedIndex = Math.Clamp(old?.Color ?? library.Document.Projects.Count % Palette.Length, 0, Palette.Length - 1);
        var dialog = new ContentDialog
        {
            XamlRoot = XamlRoot, Title = T(old == null ? "Новый проект" : "Изменить проект"),
            Content = new StackPanel { Spacing = 12, Children = { name, color } },
            PrimaryButtonText = T(old == null ? "Создать" : "Сохранить"), CloseButtonText = T("Отмена"),
            DefaultButton = ContentDialogButton.Primary, IsPrimaryButtonEnabled = old != null
        };
        name.TextChanged += (_, _) => dialog.IsPrimaryButtonEnabled = name.Text.Trim().Length > 0 &&
            !library.Document.Projects.Any(p => p.Id != id && p.Name.Equals(name.Text.Trim(), StringComparison.CurrentCultureIgnoreCase));
        dialog.Opened += (_, _) => { name.Focus(FocusState.Programmatic); name.SelectAll(); };
        if (await dialog.ShowAsync() != ContentDialogResult.Primary) return;
        if (old != null) await library.EditProjectAsync(old.Id, name.Text, color.SelectedIndex);
        else
        {
            var project = new Project { Id = Guid.NewGuid(), Name = name.Text.Trim(), Color = color.SelectedIndex };
            await library.AddProjectAsync(project);
            destination = new("project", project.Id);
        }
        RefreshCards();
    }

    private async Task RemoveProject(Guid id)
    {
        var project = library.Document.Projects.FirstOrDefault(p => p.Id == id);
        if (project == null) return;
        var dialog = new ContentDialog { XamlRoot = XamlRoot, Title = T("Удалить проект?"),
            Content = project.Name + "\n\n" + T("Записи останутся в медиатеке в разделе «Без проекта»."),
            PrimaryButtonText = T("Удалить проект"), CloseButtonText = T("Отмена"), DefaultButton = ContentDialogButton.Close };
        if (await dialog.ShowAsync() != ContentDialogResult.Primary) return;
        await library.RemoveProjectAsync(id);
        if (destination.ProjectId == id) destination = new("all", null);
        RefreshCards();
    }

    private async Task Rename(Recording record)
    {
        var name = new TextBox { Header = T("Название записи"), MinWidth = 320,
            MaxLength = Math.Max(255, record.Title.Length), Text = record.Title };
        var projects = library.Document.Projects.ToArray();
        var picker = new ComboBox { Header = T("Проект"), HorizontalAlignment = HorizontalAlignment.Stretch,
            ItemsSource = projects.Select(p => p.Name).Prepend(T("Без проекта")).ToArray(),
            SelectedIndex = 1 + Array.FindIndex(projects, p => p.Id == record.ProjectId) };
        var dialog = new ContentDialog { XamlRoot = XamlRoot, Title = T("Название и проект"),
            Content = new StackPanel { Spacing = 12, Children = { name, picker } },
            PrimaryButtonText = T("Сохранить"), CloseButtonText = T("Отмена"), DefaultButton = ContentDialogButton.Primary };
        dialog.Opened += (_, _) => { name.Focus(FocusState.Programmatic); name.SelectAll(); };
        name.TextChanged += (_, _) => dialog.IsPrimaryButtonEnabled = !string.IsNullOrWhiteSpace(name.Text);
        if (await dialog.ShowAsync() != ContentDialogResult.Primary) return;
        if (picker.SelectedIndex < 0) return;
        var current = library.Document.Recordings.FirstOrDefault(r => r.Id == record.Id);
        if (current == null || current.Title != record.Title || current.ProjectId != record.ProjectId)
            throw new InvalidOperationException(T("Запись изменилась в другом окне. Откройте её заново."));
        var title = name.Text.Trim();
        await App.RootWindow!.RenameRecord(record.Id, title,
            picker.SelectedIndex == 0 ? null : projects[picker.SelectedIndex - 1].Id, title != record.Title);
        RefreshCards();
    }

    private async Task DeleteRecording(Recording record)
    {
        var warning = record.Capture != null
            ? T("Файл встречи, расшифровка, чат и протокол будут удалены. Это может быть единственный экземпляр записи.")
            : T("Копия в медиатеке, расшифровка, чат и протокол будут удалены. Оригинал останется на диске.");
        if (library.Assistants.Active(record.Id, false) || library.Assistants.Active(record.Id, true))
            warning += "\n\n" + T("Текущие запросы по этой записи остановятся.");
        var dialog = new ContentDialog { XamlRoot = XamlRoot, Title = T("Удалить запись из медиатеки?"),
            Content = record.Title + "\n\n" + warning, PrimaryButtonText = T("Удалить запись"),
            CloseButtonText = T("Отмена"), DefaultButton = ContentDialogButton.Close };
        if (await dialog.ShowAsync() != ContentDialogResult.Primary || App.RootWindow?.CloseEditor(record.Id) == false) return;
        try { await library.RemoveRecordingAsync(record.Id); }
        finally
        {
            if (library.Document.Recordings.All(r => r.Id != record.Id)) App.RootWindow?.Forget(record.Id);
            RefreshCards();
        }
    }

    private void CardMenu_Click(object sender, RoutedEventArgs args)
    {
        if (sender is FrameworkElement { DataContext: RecordingCard card } anchor)
            RecordingMenu(card.Record.Id)?.ShowAt(anchor);
    }

    private void Recording_ContextRequested(UIElement sender, ContextRequestedEventArgs args)
    {
        if (sender is not FrameworkElement { DataContext: RecordingCard card } anchor ||
            RecordingMenu(card.Record.Id) is not { } menu) return;
        args.Handled = true;
        if (args.TryGetPosition(anchor, out var point))
            menu.ShowAt(anchor, new FlyoutShowOptions { Position = point });
        else menu.ShowAt(anchor);
    }

    private MenuFlyout? RecordingMenu(Guid id)
    {
        var record = library.Document.Recordings.FirstOrDefault(r => r.Id == id);
        if (record == null || library.IsRemoving(id)) return null;
        var menu = new MenuFlyout();
        void Add(string title, Func<Task> action) => MenuAction(menu, title, action);
        void Command(string title, Action action) => Add(title, () => { action(); return Task.CompletedTask; });
        if (record.Media != null || record.Status == "Готово")
        {
            if (record.Media != null) Add("Быстрый просмотр", () => Preview(record, false));
            Command("Открыть редактор", () => App.RootWindow?.OpenEditor(id, false, InitialPlayback(record)));
            Command("В новом окне", () => App.RootWindow?.OpenEditor(id, true, InitialPlayback(record)));
            menu.Items.Add(new MenuFlyoutSeparator());
        }
        Command(record.Favorite == true ? "Убрать из избранного" : "В избранное", () => ToggleFavorite(id));
        Add("Название и проект…", () => Rename(record));
        if (record.Capture != null && record.Media != null)
        {
            Add("Файл встречи…", () => Preview(record, true));
            Add("Сохранить MP4…", () => MediaExport.SaveAsync(App.RootWindow!, library, record));
            if (record.Transcript.Phrases.Count == 0 && record.Status is "Готово" or "Ошибка" or "Отменено")
                Add("Расшифровать…", () => ConfigureImport(record));
        }
        if (record.Capture == null && record.Status is "Черновик" or "Отменено" or "Ошибка")
            Add(record.Status == "Ошибка" ? "Проверить и повторить…" : "Параметры записи…", () => ConfigureImport(record));
        if (record.Status == "В очереди")
            Add("Отменить расшифровку", () => CancelImport(id));
        if (record.Capture == null && record.Status == "Готово" && record.Media != null)
            Add("Оригинал и копия…", () => OriginalAndCopy(id));
        if (library.Assistants.Phase(id, false) == AssistantPhase.Running)
            Command("Остановить составление протокола", () => library.Assistants.Stop(id, false));
        if (library.Assistants.Phase(id, true) == AssistantPhase.Running)
            Command("Остановить ответ в чате", () => library.Assistants.Stop(id, true));
        if (record.CanRemove)
        {
            menu.Items.Add(new MenuFlyoutSeparator());
            Add("Удалить запись…", () => DeleteRecording(record));
        }
        return menu;
    }

    private void AssistantChanged(Guid id, bool chat)
    {
        if (disposed) return;
        var phase = library.Assistants.Phase(id, chat);
        if (phase is AssistantPhase.Ready or AssistantPhase.Failed)
            _ = Metric(chat ? "chat" : "minutes", phase == AssistantPhase.Ready);
        if (phase == AssistantPhase.Ready) CompletionAlerts.Show(chat ? "Ответ в чате готов" : "Протокол готов");
        RefreshFromEditor();
    }
}
