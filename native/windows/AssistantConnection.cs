using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Windows.Security.Credentials;
using static Zvukopis.Ui;

namespace Zvukopis;

// The model list and per-provider defaults are shared with GTK. Secrets stay
// entirely out of the preferences file, command line, logs and preview.
internal sealed class AssistantConnection : IDisposable
{
    private sealed record Model(string id, string title, string[] levels);
    private sealed record Option(string provider, string model, string effort, Model[] models);
    private sealed record Saved(string provider, Option[] options);
    private sealed record Catalog(Model[] models);
    private sealed record Status(bool signedIn);
    private const string Resource = "ru.zvukopis.desktop";
    private readonly string root;
    private readonly Saved saved;
    private readonly ComboBox provider = Selector("Подключение"), model = Selector("Модель"), effort = Selector("Уровень рассуждения");
    private readonly TextBox custom = new() { PlaceholderText = T("Название модели"), MaxLength = 100 };
    private readonly PasswordBox key = new() { PlaceholderText = T("Ключ API или сохранённый ключ"), MaxLength = 1024 };
    private readonly TextBlock status = new() { TextWrapping = TextWrapping.Wrap };
    private readonly CheckBox save = new() { Content = T("Сохранить в хранилище Windows") };
    private readonly StackPanel account = new() { Spacing = 6 }, credentials = new() { Spacing = 6 };
    private readonly Button login = new() { Content = T("Войти в Codex…") };
    private readonly Button check = new() { Content = T("Проверить вход") };
    private readonly Button local = new() { Content = T("Встроенные модели Codex") };
    private readonly Button refresh = new() { Content = T("Обновить список моделей") };
    private readonly Button stop = new() { Content = T("Отменить") };
    private readonly StackPanel panel = new() { Spacing = 8 };
    private readonly Dictionary<string, (string model, string effort)> choices = new();
    private CancellationTokenSource? operation;
    private Model[] catalog = [];
    private Model[]? codexModels;
    private string[] levels = [];
    private bool changing, closed;
    internal FrameworkElement Panel => panel;
    internal string Target => saved.options[provider.SelectedIndex].provider;
    internal string ModelId => model.SelectedIndex >= 0 && model.SelectedIndex < catalog.Length
        ? catalog[model.SelectedIndex].id : custom.Text.Trim();
    internal string Effort => effort.SelectedIndex > 0 && effort.SelectedIndex <= levels.Length ? levels[effort.SelectedIndex - 1] : "";
    internal string ModelLabel => $"{(ModelId.Length > 0 ? ModelId : T("Авто"))} · {Level(Effort)}";

    private static ComboBox Selector(string header) =>
        new() { Header = T(header), HorizontalAlignment = HorizontalAlignment.Stretch };
    internal static string Level(string level) => T(level switch
    {
        "none" => "Без рассуждений",
        "minimal" => "Минимальный",
        "low" => "Низкий",
        "medium" => "Средний",
        "high" => "Высокий",
        "xhigh" => "Очень высокий",
        "max" => "Максимальный",
        "ultra" => "Ультра",
        "persistent" => "Длительный",
        _ => "Авто"
    });

    internal static Task<AssistantConnection> Create(CoreLibrary library, bool standalone = false) =>
        Load(library.Root, standalone);
    private static async Task<AssistantConnection> Load(string root, bool standalone)
    {
        var options = await DesktopWorker.RunAsync<Saved>(root, new { action = "assistant_preferences" });
        return new AssistantConnection(root, options, standalone);
    }

    private AssistantConnection(string root, Saved saved, bool standalone)
    {
        this.root = root;
        this.saved = saved;
        foreach (var option in saved.options) choices[option.provider] = (option.model, option.effort);
        provider.ItemsSource = saved.options.Select(o => o.provider).ToArray();
        provider.SelectedIndex = Math.Max(0, Array.FindIndex(saved.options, o => o.provider == saved.provider));
        provider.SelectionChanged += (_, _) => { if (!changing && provider.SelectedIndex >= 0) ChangeProvider(); };
        model.SelectionChanged += (_, _) =>
        {
            if (changing || model.SelectedIndex < 0) return;
            SetLevels("");
            Remember();
        };
        effort.SelectionChanged += (_, _) => Remember();
        custom.TextChanged += (_, _) => Remember();
        panel.Children.Add(provider);
        panel.Children.Add(model);
        panel.Children.Add(custom);
        panel.Children.Add(effort);
        account.Children.Add(new StackPanel { Spacing = 8, Orientation = Orientation.Horizontal, Children = { login, check } });
        account.Children.Add(local);
        account.Children.Add(refresh);
        account.Children.Add(stop);
        credentials.Children.Add(key);
        if (!standalone) credentials.Children.Add(save);
        var store = new Button { Content = T("Сохранить ключ") };
        var remove = new Button { Content = T("Удалить ключ…") };
        var erase = new MenuFlyoutItem { Text = T("Удалить ключ") };
        remove.Flyout = new MenuFlyout { Items = { erase } };
        credentials.Children.Add(new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8, Children = { store, remove } });
        store.Click += (_, _) => ManageKey(false);
        erase.Click += (_, _) => ManageKey(true);
        login.Click += (_, _) => _ = Codex("codex_login");
        check.Click += (_, _) => _ = Codex("codex_status");
        local.Click += (_, _) => _ = Codex("codex_models");
        refresh.Click += (_, _) => _ = Codex("codex_models", true);
        stop.Click += (_, _) => operation?.Cancel();
        panel.Children.Add(account);
        panel.Children.Add(credentials);
        panel.Children.Add(status);
        ChangeProvider();
    }

    private void ChangeProvider()
    {
        operation?.Cancel();
        operation = null;
        status.Text = key.Password = "";
        save.IsChecked = false;
        bool codex = Target == "Codex CLI";
        account.Visibility = codex ? Visibility.Visible : Visibility.Collapsed;
        credentials.Visibility = codex ? Visibility.Collapsed : Visibility.Visible;
        Busy(false);
        LoadModels(codex && codexModels is not null ? codexModels : saved.options[provider.SelectedIndex].models);
    }

    private void LoadModels(Model[] models)
    {
        changing = true;
        var previous = choices[Target];
        catalog = models;
        var index = Array.FindIndex(catalog, m => m.id == previous.model);
        model.ItemsSource = catalog.Select(m => T(m.title)).Append(T("Другая модель…")).ToArray();
        custom.Text = index == -1 ? previous.model : "";
        model.SelectedIndex = index == -1 ? catalog.Length : index;
        SetLevels(previous.effort);
        changing = false;
    }

    private void SetLevels(string previous)
    {
        var before = changing;
        changing = true;
        bool other = model.SelectedIndex < 0 || model.SelectedIndex >= catalog.Length;
        custom.Visibility = other ? Visibility.Visible : Visibility.Collapsed;
        levels = other ? [] : catalog[model.SelectedIndex].levels;
        effort.ItemsSource = levels.Prepend("").Select(Level).ToArray();
        effort.SelectedIndex = Array.IndexOf(levels, previous) + 1;
        effort.IsEnabled = levels.Length > 0;
        changing = before;
    }

    private void Remember()
    {
        if (!changing && provider.SelectedIndex >= 0) choices[Target] = (ModelId, Effort);
    }

    private void Busy(bool active)
    {
        login.IsEnabled = check.IsEnabled = local.IsEnabled = refresh.IsEnabled = !active;
        stop.Visibility = active ? Visibility.Visible : Visibility.Collapsed;
    }

    private async Task Codex(string action, bool refresh = false)
    {
        using var current = new CancellationTokenSource();
        operation?.Cancel();
        operation = current;
        status.Text = T(action == "codex_login" ? "Завершите вход в браузере…" : "Проверка…");
        Busy(true);
        try
        {
            if (action == "codex_models")
            {
                var data = await DesktopWorker.RunAsync<Catalog>(root, new { action, refresh, confirmed = refresh }, current.Token);
                if (closed || operation != current) return;
                var auto = saved.options[provider.SelectedIndex].models[0];
                var items = data.models.Prepend(auto).ToList();
                var previous = choices[Target];
                if (!items.Any(m => m.id == previous.model) && catalog.FirstOrDefault(m => m.id == previous.model) is { } old)
                    items.Add(old);
                codexModels = items.ToArray();
                LoadModels(codexModels);
                status.Text = T("Список моделей обновлён.");
                return;
            }
            var reply = await DesktopWorker.RunAsync<Status>(root,
                new { action, confirmed = action == "codex_login" }, current.Token);
            if (operation == current && !closed) status.Text = T(reply.signedIn ? "Вход сохранён" : "Нужен вход в Codex");
        }
        catch (Exception e)
        {
            if (operation == current && !closed) status.Text = T(current.IsCancellationRequested ? "Отменено" : e.Message);
        }
        finally { if (operation == current) { operation = null; Busy(false); } }
    }

    private static string Service(string target) => target == "Claude Code" ? "Anthropic API" : target;

    private void ManageKey(bool delete)
    {
        try
        {
            if (delete)
            {
                var vault = new PasswordVault();
                vault.Remove(vault.Retrieve(Resource, Service(Target)));
                status.Text = T("Ключ удалён.");
            }
            else
            {
                if (key.Password.Length == 0) { status.Text = T("Введите ключ API."); return; }
                Credential(Target, key.Password, true);
                status.Text = T("Ключ сохранён.");
            }
            key.Password = "";
        }
        catch (Exception) { status.Text = T("Проверьте ключ и хранилище учётных данных Windows."); }
    }

    internal string ReadKey() => Credential(Target, key.Password, save.IsChecked == true);
    private static string Credential(string target, string supplied, bool store)
    {
        if (target == "Codex CLI") return "";
        var service = Service(target);
        try
        {
            var vault = new PasswordVault();
            if (supplied.Length > 0)
            {
                if (supplied.Any(c => c < '!' || c > '~' || c is '"' or '\\')) throw new InvalidDataException();
                if (store) vault.Add(new PasswordCredential(Resource, service, supplied));
                return supplied;
            }
            var credential = vault.Retrieve(Resource, service);
            credential.RetrievePassword();
            return credential.Password;
        }
        catch (Exception) { throw new InvalidDataException(T("Введите ключ или проверьте хранилище учётных данных Windows.")); }
    }

    internal async Task Persist()
    {
        Remember();
        var target = Target;
        var modified = choices.Where(c => c.Key != target && saved.options.Any(o => o.provider == c.Key &&
            (o.model != c.Value.model || o.effort != c.Value.effort))).Select(c => c.Key).Append(target).ToArray();
        foreach (var name in modified)
        {
            var selected = choices[name];
            await DesktopWorker.RunAsync<Saved>(root, new
            {
                action = "assistant_configure",
                provider = name,
                model = selected.model,
                effort = selected.effort
            });
        }
    }

    internal static async Task ShowAsync(CoreLibrary library, XamlRoot root)
    {
        using var connection = await Create(library, true);
        var dialog = new ContentDialog
        {
            XamlRoot = root,
            Title = T("Протокол и чат"),
            Content = new ScrollViewer
            {
                Content = connection.Panel,
                Width = Math.Clamp(root.Size.Width - 138, 280, 430),
                MaxHeight = Math.Max(190, root.Size.Height - 225)
            },
            PrimaryButtonText = T("Сохранить"),
            CloseButtonText = T("Закрыть")
        };
        if (await dialog.ShowAsync() == ContentDialogResult.Primary) await connection.Persist();
    }

    public void Dispose()
    {
        closed = true;
        operation?.Cancel();
        key.Password = "";
    }
}
