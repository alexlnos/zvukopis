using System.Collections.Concurrent;
using System.Security.Cryptography;

namespace Zvukopis;

internal sealed partial class CoreLibrary
{
    // A picker may outlive its editor. Reserve until the verified copy has
    // finished, and re-read the record after the picker returns.
    private readonly ConcurrentDictionary<Guid, byte> fileOperations = new();
    internal bool FileOperationActive => !fileOperations.IsEmpty;
    internal bool IsRemoving(Guid id) => fileOperations.TryGetValue(id, out var code) && code != 0;

    private static Project ProjectChange(LibraryDocument document, Project old, string name, int color)
    {
        name = name.Trim();
        if (name.Length == 0 || document.Projects.Any(p =>
            p.Id != old.Id && p.Name.Equals(name, StringComparison.CurrentCultureIgnoreCase)))
            throw new InvalidDataException("Укажите уникальное название проекта.");
        // Candidate() shares the previous project's object. Never mutate it
        // before the store has accepted the new revision.
        return new Project { Id = old.Id, Name = name, Color = color, Extra = old.Extra };
    }

    internal Task EditProjectAsync(Guid id, string name, int color) => CommitAsync(document =>
    {
        int index = document.Projects.FindIndex(p => p.Id == id);
        if (index < 0) throw new InvalidDataException("Проект больше недоступен.");
        document.Projects[index] = ProjectChange(document, document.Projects[index], name, color);
    });

    internal Task RemoveProjectAsync(Guid id) => CommitAsync(document =>
    {
        if (document.Projects.RemoveAll(p => p.Id == id) == 0)
            throw new InvalidDataException("Проект больше недоступен.");
        // One pass even if all ten thousand records share this project.
        for (int i = 0; i < document.Recordings.Count; i++)
        {
            var item = document.Recordings[i];
            if (item.ProjectId != id) continue;
            var copy = item.Copy();
            copy.ProjectId = null;
            document.Recordings[i] = copy;
        }
    });

    internal Task RenameAsync(Guid id, string title, Guid? project) => CommitAsync(document =>
    {
        if (string.IsNullOrWhiteSpace(title)) throw new InvalidDataException("Введите название записи.");
        if (project.HasValue && !document.Projects.Any(p => p.Id == project))
            throw new InvalidDataException("Проект больше недоступен.");
        var item = document.Edit(id);
        item.Title = title.Trim();
        item.ProjectId = project;
    });

    private void ReserveFile(Guid id, byte code = 0)
    {
        if (!fileOperations.TryAdd(id, code))
            throw new InvalidOperationException("Дождитесь завершения операции с файлом в другом окне.");
    }

    internal async Task RemoveRecordingAsync(Guid id)
    {
        ReserveFile(id, 1);
        try
        {
            Recording? removed = null;
            await CommitAsync(document =>
            {
                removed = document.Recordings.SingleOrDefault(item => item.Id == id)
                    ?? throw new InvalidOperationException("Запись больше недоступна.");
                if (!removed.CanRemove) throw new InvalidOperationException("Дождитесь окончания обработки.");
                document.Recordings.Remove(removed);
            });
            Assistants.Forget(id);
            // No delayed completion may remove a replacement or an external
            // original. Cleanup is limited to known files in this one folder.
            var remaining = Document;
            await Task.Run(() => RemoveOwnedFiles(removed!, remaining));
        }
        finally { fileOperations.TryRemove(id, out _); }
    }

    private void RemoveOwnedFiles(Recording record, LibraryDocument remaining)
    {
        var media = Path.Combine(Root, "Media");
        var folder = Path.Combine(media, record.Id.ToString().ToUpperInvariant());
        if (!Directory.Exists(folder)) return;
        if (Linked(media) || Linked(folder)) throw new IOException("Не удалось безопасно удалить копию записи.");
        var paths = new List<string> { Path.Combine(folder, "wave.bin") };
        if (record.Media != null) paths.Add(MediaPath(record));
        foreach (string path in paths)
        {
            if (!File.Exists(path) || Linked(path)) continue;
            bool Original(Recording r) => Uri.TryCreate(r.Source, UriKind.Absolute, out var source) &&
                source.IsFile && string.Equals(source.LocalPath, path, StringComparison.OrdinalIgnoreCase);
            if ((record.Capture == null && Original(record)) || remaining.Recordings.Any(Original)) continue;
            File.Delete(path);
        }
        if (!Directory.EnumerateFileSystemEntries(folder).Any()) Directory.Delete(folder);
    }

    private static bool Linked(string path) => (File.GetAttributes(path) & FileAttributes.ReparsePoint) != 0;

    private static string ResolveDirectory(string path)
    {
        var directory = new DirectoryInfo(Path.GetFullPath(path));
        var parent = directory.Parent;
        if (parent == null) return directory.FullName;
        var resolved = Path.Combine(ResolveDirectory(parent.FullName), directory.Name);
        return Directory.ResolveLinkTarget(resolved, true)?.FullName ?? resolved;
    }

    internal Task SaveCopyAsync(Guid id, string destination, CancellationToken token = default) =>
        SelectAndSaveCopyAsync(id, () => Task.FromResult<string?>(destination), token);

    internal async Task SelectAndSaveCopyAsync(Guid id, Func<Task<string?>> choose, CancellationToken token = default)
    {
        ReserveFile(id);
        try
        {
            token.ThrowIfCancellationRequested();
            var destination = await choose();
            if (destination == null) return;
            var record = Document.Recordings.SingleOrDefault(r => r.Id == id)
                ?? throw new InvalidOperationException("Запись больше недоступна.");
            var source = MediaPath(record);
            await Task.Run(() => CopyOutsideLibrary(record, source, destination, token), token);
        }
        finally { fileOperations.TryRemove(id, out _); }
    }

    private async Task CopyOutsideLibrary(Recording record, string source, string destination, CancellationToken token)
    {
        if (!Path.IsPathFullyQualified(destination) ||
            !string.Equals(Path.GetExtension(source), Path.GetExtension(destination), StringComparison.OrdinalIgnoreCase))
            throw new InvalidDataException("Проверьте имя и расширение файла.");
        var filename = Path.GetFileName(destination);
        var folder = ResolveDirectory(Path.GetDirectoryName(destination)!);
        var root = ResolveDirectory(Root);
        var relative = Path.GetRelativePath(root, folder);
        if (!Path.IsPathRooted(relative) && relative != ".." && !relative.StartsWith(".." + Path.DirectorySeparatorChar))
            throw new InvalidDataException("Выберите папку вне медиатеки Звукописи.");
        destination = Path.Combine(folder, filename);
        var mediaFolder = Path.GetDirectoryName(source)!;
        if (Linked(source) || Linked(mediaFolder) || Linked(Path.GetDirectoryName(mediaFolder)!) ||
            (File.Exists(destination) && Linked(destination)))
            throw new IOException("Не удалось безопасно скопировать файл.");
        if (record.Capture == null && Uri.TryCreate(record.Source, UriKind.Absolute, out var original) &&
            original.IsFile && string.Equals(original.LocalPath, destination, StringComparison.OrdinalIgnoreCase))
            throw new IOException("Выберите имя, отличное от оригинала.");
        // Create in the destination directory. Even a full disk, cancellation
        // or checksum failure leaves an existing destination file untouched.
        string temp = Path.Combine(folder, $".zv-{Guid.NewGuid():N}.tmp");
        const int blockSize = 1024 * 1024;
        await using var input = new FileStream(source, FileMode.Open, FileAccess.Read, FileShare.Read, blockSize, true);
        bool created = false;
        try
        {
            await using (var output = new FileStream(temp, FileMode.CreateNew, FileAccess.ReadWrite, FileShare.None, blockSize, true))
            {
                created = true;
                await input.CopyToAsync(output, blockSize, token);
                output.Flush(flushToDisk: true);
                output.Position = 0;
                var digest = Convert.ToHexStringLower(await SHA256.HashDataAsync(output, token));
                string expected = record.Media!.CopyDigest;
                if (string.IsNullOrEmpty(expected))
                {
                    input.Position = 0;
                    expected = Convert.ToHexStringLower(await SHA256.HashDataAsync(input, token));
                }
                if (input.Length == 0 || !digest.Equals(expected, StringComparison.OrdinalIgnoreCase))
                    throw new InvalidDataException("Контрольная сумма копии не совпадает.");
            }
            token.ThrowIfCancellationRequested();
            File.Move(temp, destination, overwrite: true);
            created = false;
        }
        finally { if (created) File.Delete(temp); }
    }
}
