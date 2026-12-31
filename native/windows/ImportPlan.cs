namespace Zvukopis;

internal sealed record ImportPlan(string Model, string Language, Guid? Project, bool Diarize = false,
    int? SpeakerCount = null, bool WantsMinutes = false, bool Draft = false)
{
    internal static readonly string[] Languages = ["", "ru", "en", "fr", "de", "es", "it", "pt", "uk", "pl", "zh", "ja", "ko", "tr", "ar"];
    internal static readonly string[] Extensions = [".mp3", ".m4a", ".wav", ".aac", ".flac", ".ogg", ".opus",
        ".mp4", ".mov", ".mkv", ".webm", ".avi"];

    internal static bool IsSupported(string path) => Path.IsPathFullyQualified(path) &&
        !path.StartsWith(@"\\", StringComparison.Ordinal) && !path.StartsWith("//", StringComparison.Ordinal) &&
        Extensions.Contains(Path.GetExtension(path), StringComparer.OrdinalIgnoreCase);

    internal string EffectiveLanguage => Model switch
    {
        "gigaam-v4-e2e-rnnt" => "",
        "gigaam-v3-e2e-rnnt" => "ru",
        "whisper-small" or "whisper-large-v3-turbo" when Languages.Contains(Language) => Language,
        _ => throw new InvalidDataException("Проверьте выбранную модель и язык записи.")
    };

    internal void Apply(Recording item)
    {
        if (Diarize && SpeakerCount is < 1 or > 32)
            throw new InvalidDataException("Проверьте число участников.");
        item.ProjectId = Project;
        item.Model = Model;
        item.Language = EffectiveLanguage;
        item.Diarize = Diarize;
        item.SpeakerCount = Diarize ? SpeakerCount : null;
        item.WantsMinutes = WantsMinutes;
        item.Status = Draft ? "Черновик" : "В очереди";
        item.Failure = null;
    }
}

internal sealed partial class CoreLibrary
{
    internal Task ConfigureImportAsync(IReadOnlyList<string> paths, ImportPlan plan, Guid? existingId = null) =>
        CommitAsync(document =>
        {
            if (plan.Project.HasValue && !document.Projects.Any(p => p.Id == plan.Project))
                throw new InvalidDataException("Проект больше недоступен.");
            if (paths.Count == 0 || (existingId.HasValue && paths.Count != 1))
                throw new InvalidDataException("Выберите локальный файл аудио или видео.");
            foreach (var path in paths)
            {
                if (!ImportPlan.IsSupported(path))
                    throw new InvalidDataException("Выберите локальный файл аудио или видео.");
                Recording item;
                if (existingId is Guid id)
                {
                    item = document.Edit(id);
                    if (item.Transcript.Phrases.Count != 0 ||
                        (item.Capture == null
                            ? item.Status is not ("Черновик" or "Ошибка" or "Отменено") || item.Media != null
                            : item.Status is not ("Готово" or "Ошибка" or "Отменено") || item.Media == null || plan.Draft))
                        throw new InvalidOperationException("Запись изменилась в другом окне. Откройте её заново.");
                    if (item.Capture != null && !string.Equals(path, MediaPath(item), StringComparison.OrdinalIgnoreCase))
                        throw new InvalidOperationException("Нельзя заменить файл встречи.");
                    if (Uri.TryCreate(item.Source, UriKind.Absolute, out var before) && before.IsFile &&
                        item.Title == Path.GetFileNameWithoutExtension(before.LocalPath))
                        item.Title = Path.GetFileNameWithoutExtension(path);
                }
                else
                {
                    item = new Recording
                    {
                        Id = Guid.NewGuid(),
                        Title = Path.GetFileNameWithoutExtension(path),
                        Created = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds() / 1000d - 978_307_200d
                    };
                    document.Recordings.Add(item);
                }
                item.Source = new Uri(path).AbsoluteUri;
                if (item.Capture == null)
                    item.FileCreated = File.Exists(path)
                        ? new DateTimeOffset(File.GetCreationTimeUtc(path)).ToUnixTimeMilliseconds() / 1000d - 978_307_200d
                        : null;
                plan.Apply(item);
            }
            document.Initialized = true;
        });

    internal Task CancelImportAsync(Guid id) => CommitAsync(document =>
    {
        var item = document.Edit(id);
        if (item.Status != "В очереди") throw new InvalidOperationException("Обработка уже завершена.");
        item.Status = "Отменено";
        item.Failure = null;
    });

    internal async Task ClearChatAsync(Recording snapshot)
    {
        await CommitAsync(document =>
        {
            var item = document.Edit(snapshot.Id);
            if (Assistants.Active(item.Id, true) || !Nullable.Equals(item.Chat, snapshot.Chat))
                throw new InvalidOperationException("История чата изменилась. Проверьте сообщения ещё раз.");
            item.Chat = null;
        });
        Assistants.MarkRead(snapshot.Id, true);
    }
}
