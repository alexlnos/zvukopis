using System.Security.Cryptography;

namespace Zvukopis;

internal sealed record MediaComparison(string source, string copy, bool originalAvailable, bool originalMatches,
    bool copyMatches, bool canReduce, bool canTrash, long originalBytes, long copyBytes,
    bool video, bool extraTracks, double duration, bool originalMoved, bool standardMP4, bool compressed);

internal sealed partial class CoreLibrary
{
    internal Task<MediaComparison> InspectMediaAsync(Guid id, CancellationToken token = default) =>
        DesktopWorker.RunAsync<MediaComparison>(Root, new { action = "media_info", id }, token);

    private static Recording VerifyOriginal(LibraryDocument doc, Recording snapshot)
    {
        var live = doc.Edit(snapshot.Id);
        if (live.Status != "Готово" || live.Capture != null || live.OriginalMoved ||
            live.Media == null || live.Media != snapshot.Media || live.Source != snapshot.Source)
            throw new InvalidOperationException("Запись изменилась. Замена отменена.");
        return live;
    }

    internal async Task ReduceCopyAsync(Recording snapshot, CancellationToken token = default)
    {
        var id = snapshot.Id;
        ReserveFile(id, 2);
        try
        {
            var previous = snapshot.Media ?? throw new InvalidDataException("Копия недоступна.");
            var staged = await DesktopWorker.RunAsync<MediaInfo>(Root,
                new { action = "reduce_copy", id, confirmed = true }, token);
            if (staged.StandardMp4 != true || !staged.Compressed || staged.Filename == previous.Filename ||
                Path.GetFileName(staged.Filename) != staged.Filename ||
                !staged.Filename.StartsWith("media.", StringComparison.Ordinal) ||
                !staged.Filename.EndsWith(".mp4", StringComparison.Ordinal) ||
                staged.OriginalDigest != previous.OriginalDigest || staged.Copy == null || previous.Copy == null ||
                staged.Copy.Size >= previous.Copy.Size)
                throw new InvalidDataException("Не удалось проверить новую копию.");
            try
            {
                await CommitAsync(doc =>
                {
                    token.ThrowIfCancellationRequested();
                    VerifyOriginal(doc, snapshot).Media = staged;
                });
            }
            catch
            {
                // A failed commit must never unlink the previously indexed copy.
                await DiscardStage(snapshot, staged);
                throw;
            }
            try
            {
                await DesktopWorker.RunAsync<bool>(Root, new { action = "finish_copy", id, previous });
            }
            catch (Exception)
            {
                throw new IOException("Новая копия готова, но прежний файл не удалось удалить.");
            }
        }
        finally { fileOperations.TryRemove(id, out _); }
    }

    private async Task DiscardStage(Recording snapshot, MediaInfo staged)
    {
        try
        {
            var record = snapshot.Copy();
            record.Media = staged;
            string path = MediaPath(record);
            string folder = Path.GetDirectoryName(path)!;
            if (Linked(Path.GetDirectoryName(folder)!) || Linked(folder) || Linked(path)) return;
            string hash;
            await using (var input = File.OpenRead(path))
                hash = Convert.ToHexStringLower(await SHA256.HashDataAsync(input));
            if (hash == staged.CopyDigest) File.Delete(path);
        }
        catch (Exception) { /* Preserve the original commit error. */ }
    }

    internal async Task TrashOriginalAsync(Recording snapshot, Func<string, Task> recycle)
    {
        var id = snapshot.Id;
        ReserveFile(id, 2);
        try
        {
            // Keep the app's single writer until both the OS operation and
            // the library index update have finished. The worker repeats
            // identity, SHA-256, extra-track and cross-record reference checks.
            await CommitAsync(doc =>
            {
                var item = VerifyOriginal(doc, snapshot);
                if (item.Media!.ExtraTracks) throw new InvalidDataException("В оригинале есть дополнительные дорожки.");
                item.OriginalMoved = true;
            }, async () =>
            {
                var path = new Uri(snapshot.Source).LocalPath;
                using var source = File.Open(path, FileMode.Open, FileAccess.Read, FileShare.Read | FileShare.Delete);
                using var copy = File.Open(MediaPath(snapshot), FileMode.Open, FileAccess.Read, FileShare.Read);
                var verified = await DesktopWorker.RunAsync<string>(Root, new { action = "verify_trash", id, confirmed = true });
                if (!string.Equals(path, verified, StringComparison.OrdinalIgnoreCase) || Linked(path))
                    throw new InvalidDataException("Оригинал изменился. Перемещение отменено.");
                await recycle(verified);
            });
        }
        finally { fileOperations.TryRemove(id, out _); }
    }
}
