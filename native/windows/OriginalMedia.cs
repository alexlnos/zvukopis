using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Windows.Media.Core;
using Windows.Storage;
using static Zvukopis.Ui;

namespace Zvukopis;

public sealed partial class LibraryPage
{
    private async Task<TValue> MediaJob<TValue>(string title, Func<CancellationToken, Task<TValue>> action, bool canCancel = true)
    {
        using var cancel = new CancellationTokenSource();
        var dialog = new ContentDialog { XamlRoot = XamlRoot, Title = T(title),
            Content = new ProgressBar { IsIndeterminate = true, Width = 320 },
            CloseButtonText = canCancel ? T("Отмена") : "" };
        bool done = false;
        dialog.Closing += (_, args) =>
        {
            if (done) return;
            if (canCancel) cancel.Cancel();
            else args.Cancel = true;
        };
        var visible = dialog.ShowAsync();
        try { return await action(cancel.Token); }
        finally
        {
            done = true;
            dialog.Hide();
            await visible;
        }
    }

    private async Task OriginalAndCopy(Guid id, bool fromQueue = false)
    {
        while (!disposed)
        {
            var record = library.Document.Recordings.FirstOrDefault(r => r.Id == id);
            if (record is not { Capture: null, Media.Original: { } original, Status: "Готово" }) return;
            var info = await MediaJob("Проверка файлов…", token => library.InspectMediaAsync(id, token));
            if (disposed || (fromQueue && !CanPresentQueueResult("all"))) return;
            if (new Uri(record.Source).LocalPath != info.source || library.MediaPath(record) != info.copy)
                throw new InvalidDataException(T("Запись изменилась в другом окне. Откройте её заново."));
            var result = await ShowComparison(info, fromQueue);
            fromQueue = false;
            if (result == ContentDialogResult.None || disposed) return;
            bool reduce = result == ContentDialogResult.Primary;
            if ((reduce && !info.canReduce) || (!reduce && !info.canTrash)) return;
            var prompt = new ContentDialog { XamlRoot = XamlRoot,
                Title = T(reduce ? "Пересоздать копию из оригинала?" : "Переместить оригинал в Корзину?"),
                Content = info.source + "\n\n" + T(reduce
                    ? "Заменим копию только после проверки и только если новый MP4 меньше. Качество может измениться. Оригинал, текст и таймкоды сохранятся."
                    : "Оригинал переместится в Корзину Windows. В медиатеке останутся проверенная копия и расшифровка."),
                PrimaryButtonText = T(reduce ? "Уменьшить копию" : "Переместить в Корзину"),
                DefaultButton = ContentDialogButton.Close, CloseButtonText = T("Отмена") };
            if (await prompt.ShowAsync() != ContentDialogResult.Primary) continue;
            if (disposed || App.RootWindow?.CloseEditor(id) != true) return;
            try
            {
                if (reduce)
                    await MediaJob("Подготовка MP4…", async token => { await library.ReduceCopyAsync(record, token); return true; });
                else
                    await MediaJob("Проверка файлов…", async _ =>
                    {
                        await library.TrashOriginalAsync(record, path =>
                        {
                            if (!string.Equals(path, info.source, StringComparison.Ordinal))
                                throw new IOException(T("Оригинал изменился. Перемещение отменено."));
                            return RecycleOriginal.MoveAsync(path, original);
                        });
                        return true;
                    }, canCancel: false);
            }
            finally { RefreshFromEditor(); }
        }
    }

    private static string MediaSize(long bytes) => $"{bytes / 1048576d:N2} {T("МиБ")}";

    private async Task<ContentDialogResult> ShowComparison(MediaComparison info, bool fromQueue)
    {
        var panel = new StackPanel { Width = Math.Clamp(XamlRoot.Size.Width - 140, 306, 468), Spacing = 12 };
        void Text(string text) => panel.Children.Add(new TextBlock
            { Text = text, TextWrapping = TextWrapping.Wrap, IsTextSelectionEnabled = true });
        void Reveal(string title, string path)
        {
            var button = new Button { Content = T(title) };
            button.Click += async (_, _) =>
            {
                try
                {
                    var options = new Windows.System.FolderLauncherOptions();
                    options.ItemsToSelect.Add(await StorageFile.GetFileFromPathAsync(path));
                    var folder = await StorageFolder.GetFolderFromPathAsync(Path.GetDirectoryName(path)!);
                    if (!await Windows.System.Launcher.LaunchFolderAsync(folder, options)) throw new IOException();
                }
                catch { button.Content = T("Не удалось открыть папку."); }
            };
            panel.Children.Add(button);
        }
        using var source = info.copyMatches ? MediaSource.CreateFromStorageFile(await StorageFile.GetFileFromPathAsync(info.copy)) : null;
        if (fromQueue && !CanPresentQueueResult("all")) return ContentDialogResult.None;
        var player = new MediaPlayerElement { Height = info.video ? 190 : 92, AutoPlay = false, AreTransportControlsEnabled = true };
        if (source != null && !PlaybackGuard.Active)
        {
            player.Source = source;
            panel.Children.Add(player);
        }
        Text(T("Оригинал") + " · " + MediaSize(info.originalBytes) + "\n" + info.source);
        if (info.originalAvailable) Reveal("Показать оригинал в проводнике", info.source);
        Text(T("Копия в Звукописи") + " · " + MediaSize(info.copyBytes) + " · " +
            Path.GetExtension(info.copy).TrimStart('.').ToUpperInvariant() + " · " + PhraseRow.Clock(info.duration));
        if (info.copyMatches) Reveal("Показать копию в проводнике", info.copy);
        if (!info.copyMatches) Text(T("Копия отсутствует или изменилась. Оригинал останется на месте."));
        if (info.originalMoved) Text(T("Оригинал перемещён в Корзину."));
        else if (!info.originalAvailable) Text(T("Оригинал отсутствует по прежнему пути."));
        else if (!info.originalMatches) Text(T("Оригинал изменился. Перемещение отменено."));
        else if (info.copyMatches) Text(T("Оба файла проверены по контрольным суммам."));
        if (info.copyBytes < info.originalBytes)
            Text(T("Сэкономлено") + " · " + MediaSize(info.originalBytes - info.copyBytes));
        if (info.compressed)
            Text(T("После преобразования качество может отличаться. Для монтажа сохраните оригинал."));
        if (info.extraTracks) Text(T("В оригинале есть дополнительные дорожки. Оригинал оставлен на месте."));
        var canTrash = info.canTrash && RecycleOriginal.Supported(info.source);
        if (info.canTrash && !canTrash) Text(T("Для этого файла безопасная Корзина недоступна."));
        if (!info.canTrash && !info.extraTracks && info.originalMatches && info.copyMatches)
            Text(T("Оригинал используется другой записью или находится внутри медиатеки."));
        var dialog = new ContentDialog { XamlRoot = XamlRoot, Title = T("Оригинал и копия"),
            Content = new ScrollViewer { Content = panel, MaxHeight = Math.Max(190, XamlRoot.Size.Height - 210) },
            PrimaryButtonText = info.canReduce ? T("Уменьшить копию…") : "",
            SecondaryButtonText = canTrash ? T("В Корзину…") : "",
            CloseButtonText = T("Готово"), DefaultButton = ContentDialogButton.Close };
        dialog.Resources["ContentDialogMaxWidth"] = 610d;
        using var guard = PlaybackGuard.Subscribe(blocked =>
        {
            if (!blocked) return;
            player.MediaPlayer?.Pause();
            player.Source = null;
        });
        try { return await dialog.ShowAsync(); }
        finally { player.MediaPlayer?.Pause(); player.Source = null; }
    }
}
