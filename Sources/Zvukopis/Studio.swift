import SwiftUI
import UniformTypeIdentifiers
import UserNotifications
import ZvukCore

enum Destination: Hashable {
    case all, favorites, queue, unassigned
    case project(UUID)
    case models
    case recording(UUID)
}

enum Panel: Identifiable {
    case project(UUID?)
    case settings, modelSettings
    case updates
    case meeting, meetingControls
    case importing([URL], UUID?)
    case rename(UUID)
    case source(UUID)
    case export(UUID)
    var id: String { String(describing: self) }
}

@MainActor final class Studio: ObservableObject {
    enum CodexAccess: Equatable {
        case unchecked, checking, missing, saved, rejected, signingIn, verified
        var canSend: Bool { self == .saved || self == .verified }
        var status: String {
            switch self {
            case .unchecked, .checking: localized("Проверка…")
            case .missing: localized("Нужен вход")
            case .saved: localized("Вход сохранён")
            case .rejected: localized("Войдите заново")
            case .signingIn: localized("Вход в браузере…")
            case .verified: localized("Запрос выполнен")
            }
        }
    }
    struct Download {
        let id: UUID
        let task: Task<Void, Never>
        var fraction = 0.0
    }

    let storage: Storage
    lazy var recorder = MeetingRecorder(studio: self)
    var recoveringMeetings = false
    let updates = AppUpdates()
    @Published var library = Library()
    @Published var destination = Destination.all
    @Published var previewID: UUID?
    @Published var videoOnly = false
    private(set) var returnPage = Destination.all
    let players = PlayerStore()
    var editorWindows = Set<UUID>()
    var focusEditor: ((UUID) -> Void)?
    @Published private var fileOperations = Set<UUID>()
    @Published var sheet: Panel?
    @Published var error: String?
    @Published var installed = Set<SpeechModel>()
    @Published var discovered = [SpeechModel: URL]()
    @Published private(set) var downloads: [SpeechModel: Download] = [:]
    @Published private(set) var downloadErrors: [SpeechModel: String] = [:]
    @Published var working: UUID?
    @Published var fraction = 0.0
    @Published var initialTime = 0.0
    @Published var query = ""
    @Published var loadFailed = false
    @Published private(set) var codexAccess = CodexAccess.unchecked
    @Published private(set) var loginFailure: String?
    @Published private(set) var codexModels = [AssistantModel]()
    @Published private(set) var loadingModels = false
    @Published private(set) var modelWarning: String?
    @Published var assistantStates: [AssistantTarget: AssistantState] = [:]
    @Published var questions: [UUID: String] = [:]
    private var loginTask: Task<Void, Never>?
    private var job: Task<Void, Never>?
    @Published private(set) var localJob: Task<Void, Never>?
    var canAnalyze: Bool { !finishing && !loadFailed && working == nil && downloads.isEmpty && localJob == nil }
    var updateBlocker: String? {
        if loadFailed || finishing { return localized("Сначала откройте медиатеку без ошибок.") }
        if recorder.state != .idle { return localized("Завершите запись встречи и дождитесь сохранения файла.") }
        if working != nil || localJob != nil
            || library.recordings.contains(where: { $0.status == .queued || $0.status.working })
        {
            return localized("Дождитесь завершения обработки записей.")
        }
        if !downloads.isEmpty { return localized("Дождитесь загрузки моделей.") }
        if !fileOperations.isEmpty { return localized("Дождитесь завершения операции с файлом.") }
        if hasAssistantJobs { return localized("Дождитесь завершения запросов в протоколе и чате.") }
        if loginTask != nil || loadingModels { return localized("Дождитесь завершения подключения к сервису.") }
        return nil
    }
    func showUpdates(check: Bool = false) {
        guard sheet == nil else { return }
        sheet = .updates
        if check && updates.state != .ready { updates.check() }
    }
    private var pendingSelection: SpeechModel?
    private(set) var finishing = false
    private var saveWork: Task<Void, Never>?
    private var started = false

    init(storage: Storage = Storage()) {
        self.storage = storage
    }
    var selectedProject: UUID? {
        if case .project(let id) = libraryPage { return id }
        return nil
    }
    var speech: [SpeechModel] { SpeechModel.allCases.filter { installed.contains($0) && $0.isSpeech } }
    func start() {
        guard !started else { return }
        started = true
        do { library = try storage.load() } catch {
            loadFailed = true
            self.error = localized(
                "Медиатека не открылась. Файлы не изменены. \(AppFailure.message(error,during:.open))")
            return
        }
        scan()
        if installed.contains(.gigaAM4), library.hasSeenGigaAM4 != true {
            if library.selectedModel == .gigaAM { library.selectedModel = .gigaAM4 }
            library.hasSeenGigaAM4 = true
            persist()
        }
        if speech.isEmpty && library.recordings.isEmpty { show(.models) }
        restoreFileDates()
        Task { await self.recoverMeetings() }
        startNext()
    }
    func finish() {
        guard !finishing else { return }
        finishing = true
        for state in assistantStates.values { state.job?.task?.cancel() }
        assistantStates.removeAll()
        job?.cancel()
        loginTask?.cancel()
        localJob?.cancel()
        for download in downloads.values { download.task.cancel() }
        persist()
        updates.finish()
    }
    func scan() {
        installed = Set(SpeechModel.allCases.filter { $0.exists(in: storage) })
        discovered = Dictionary(
            uniqueKeysWithValues: SpeechModel.allCases.compactMap { m in
                m.discovered().map { (m, $0) }
            })
        if !speech.contains(where: { $0 == library.selectedModel }) { library.selectedModel = speech.first }
    }
    func checkCLI(refresh: Bool = false) {
        guard loginTask == nil, codexAccess != .checking,
            refresh || (codexAccess != .rejected && !codexAccess.canSend)
        else { return }
        loginFailure = nil
        codexAccess = .checking
        loginTask = Task {
            defer { loginTask = nil }
            let saved = await Provider.codex.codexLogin()
            guard !Task.isCancelled, codexAccess == .checking else { return }
            codexAccess = saved ? .saved : .missing
        }
    }
    func availableModels(_ provider: Provider) -> [AssistantModel] {
        AssistantModel.choices(provider) + (provider == .codex ? codexModels : [])
    }
    func assistant(_ provider: Provider) -> AssistantSettings {
        guard let saved = library.assistantSettings?[provider.rawValue],
            let model = availableModels(provider).first(where: { $0.id == saved.model })
        else { return .defaults(provider) }
        return AssistantSettings(model: model.id, effort: model.levels.contains(saved.effort) ? saved.effort : "")
    }
    func chooseAssistant(_ settings: AssistantSettings, for provider: Provider) {
        guard let model = availableModels(provider).first(where: { $0.id == settings.model }),
            settings.effort.isEmpty || model.levels.contains(settings.effort)
        else { return }
        var options = library.assistantSettings ?? [:]
        options[provider.rawValue] = settings
        library.assistantSettings = options
        persist()
    }
    func loadCodexModels(refresh: Bool = false) {
        guard !loadingModels, refresh || codexModels.isEmpty, Provider.codex.present else { return }
        loadingModels = true
        modelWarning = nil
        Task {
            let models = await AssistantModel.codexCatalog(refresh: refresh)
            if !models.isEmpty {
                codexModels = models
            } else {
                modelWarning = localized(
                    "Не удалось прочитать список моделей. Обновите Codex CLI или выберите «Авто».")
            }
            loadingModels = false
        }
    }
    func reportCodexFailure() { codexAccess = .rejected }
    func reportCodexSuccess() { codexAccess = .verified }

    /// Only invoked from the login button. The CLI opens the official browser
    /// flow and owns the credentials. Login never resumes a failed upload.
    func signInCodex() {
        guard loginTask == nil, Provider.codex.present else { return }
        let previous = codexAccess
        codexAccess = .signingIn
        loginFailure = nil
        loginTask = Task {
            defer { loginTask = nil }
            do {
                let result = try await Command.run(
                    "codex", ["login"], in: FileManager.default.temporaryDirectory, timeout: 240)
                guard result.code == 0, await Provider.codex.codexLogin() else { throw MinutesFailure.expired }
                try Task.checkCancellation()
                codexAccess = .saved
            } catch {
                codexAccess = previous
                if !Task.isCancelled {
                    loginFailure = localized(
                        "Вход не завершён. Выполните codex login в Терминале и обновите статус.")
                }
            }
        }
    }
    func cancelCodexLogin() { if codexAccess == .signingIn { loginTask?.cancel() } }
    func show(_ page: Destination) {
        videoOnly = false
        if case .recording(let id) = page {
            if editorWindows.contains(id), let focusEditor {
                focusEditor(id)
                return
            }
            returnPage = libraryPage == .models ? .all : libraryPage
            previewID = id
            destination = page
            return
        }
        previewID = nil
        query = ""
        destination = page
    }
    var libraryPage: Destination {
        if case .recording = destination { return returnPage }
        return destination
    }
    var isEditing: Bool {
        if case .recording = destination { return true }
        return false
    }
    func closeEditor() {
        guard isEditing else { return }
        destination = returnPage
        videoOnly = false
        if let id = previewID, let record = recording(id), !includes(record) {
            show(.all)
            previewID = id
        }
    }
    func selectPreview(_ r: Recording) {
        if r.status == .ready && storage.copy(r) == nil {
            error = localized("Для этой записи нет доступной копии.")
            return
        }
        guard r.playable else {
            open(r)
            return
        }
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let match =
            term.isEmpty ? nil : r.transcript.phrases.first { $0.text.localizedCaseInsensitiveContains(term) }
        initialTime = match?.start ?? players.position(r.id)
        if let match { players.seek(r.id, to: match.start) }
        videoOnly = false
        previewID = r.id
    }
    func includes(_ r: Recording) -> Bool {
        guard r.matches(query.trimmingCharacters(in: .whitespacesAndNewlines)) else { return false }
        switch libraryPage {
        case .favorites: return r.favorite == true
        case .queue: return inQueue(r)
        case .unassigned: return r.projectID == nil
        case .project(let id): return r.projectID == id
        default: return true
        }
    }
    func toggleFavorite(_ id: UUID) {
        change(id) { $0.favorite = $0.favorite != true }
    }
    // A second editor window may still be checking an original or replacing
    // its copy when the user asks to delete the same recording in the library.
    func reserveFile(_ id: UUID) -> Bool {
        guard recording(id) != nil, !finishing else { return false }
        return fileOperations.insert(id).inserted
    }
    func releaseFile(_ id: UUID) { fileOperations.remove(id) }
    // Backfill only unchanged originals. Their paths may now be inaccessible,
    // on external volumes or occupied by unrelated files.
    private func restoreFileDates() {
        let candidates = library.recordings.filter {
            $0.capture == nil && !$0.originalMoved && $0.fileCreated == nil && $0.media != nil
        }
        guard !candidates.isEmpty else { return }
        Task {
            let dates = await Task.detached(priority: .utility) {
                candidates.compactMap { r -> (UUID, URL, Date)? in
                    guard let media = r.media, (try? FileIdentity(r.source)) == media.original,
                        let date = Recording.creationDate(of: r.source)
                    else { return nil }
                    return (r.id, r.source, date)
                }
            }.value
            guard !finishing, !dates.isEmpty else { return }
            for (id, source, date) in dates {
                change(id, save: false) {
                    if $0.source == source && $0.fileCreated == nil && !$0.originalMoved { $0.fileCreated = date }
                }
            }
            persist()
        }
    }
    func recording(_ id: UUID) -> Recording? { library.recordings.first { $0.id == id } }
    func change(_ id: UUID, save: Bool = true, _ update: (inout Recording) -> Void) {
        guard let i = library.recordings.firstIndex(where: { $0.id == id }) else { return }
        update(&library.recordings[i])
        if save { persist() }
    }
    @discardableResult func persist() -> Bool {
        saveWork?.cancel()
        guard started, !loadFailed else { return false }
        do {
            try storage.save(library)
            return true
        } catch {
            Measurements.shared.begin(.librarySave).fail(error, fallback: .storage)
            self.error = localized("Не удалось сохранить медиатеку. \(AppFailure.message(error,during:.save))")
            return false
        }
    }
    /// Speaker analysis and replacement copies share the queue's media resources.
    func runLocalJob(_ operation: @escaping @MainActor () async -> Void) -> Task<Void, Never>? {
        guard canAnalyze else { return nil }
        let task = Task {
            await operation()
            self.localJob = nil
            self.startNext()
        }
        localJob = task
        return task
    }

    /// The new media uses a different name. An interrupted index write always
    /// leaves a valid file for the last successfully saved library.
    func reduceCopy(_ original: Recording) async throws {
        guard let old = original.media, let oldFile = storage.copy(original) else {
            throw Issue(localized("Копия недоступна."))
        }
        let new = try await Media.smallerCopy(original, storage: storage)
        let newFile = storage.folder(original.id).appending(path: new.filename)
        var committed = false
        defer {
            if !committed, (try? FileIdentity(newFile)) == new.copy {
                try? FileManager.default.removeItem(at: newFile)
            }
        }
        try Task.checkCancellation()
        guard !finishing, let live = recording(original.id), live.status == .ready, !live.originalMoved,
            live.source == original.source, live.media?.copy == old.copy, live.media?.copyDigest == old.copyDigest,
            storage.copy(live) == oldFile, try FileIdentity(live.source) == new.original,
            try FileIdentity(newFile) == new.copy, try FileIdentity(oldFile) == old.copy
        else { throw Issue(localized("Запись изменилась. Замена отменена.")) }
        change(live.id, save: false) { $0.media = new }
        guard persist() else {
            change(live.id, save: false) { $0.media = old }
            throw Issue(localized("Не удалось записать изменения. Старая копия сохранена."))
        }
        committed = true
        if (try? FileIdentity(oldFile)) == old.copy {
            do { try FileManager.default.removeItem(at: oldFile) } catch {
                throw Issue(localized("Новая копия готова, но прежний файл не удалось удалить."))
            }
        }
    }

    /// Only restore editor fields. Renaming a recording or regenerating its
    /// minutes during the same editor session must survive a transcript undo.
    func edit(_ original: Recording, revision: Recording, immediate: Bool) -> Bool {
        guard let live = recording(original.id), live.id == revision.id, live.status == .ready,
            live.transcript == original.transcript, live.media?.copyDigest == original.media?.copyDigest
        else {
            error = localized("Запись изменилась. Откройте её заново перед правкой.")
            return false
        }
        change(original.id, save: false) {
            $0.transcript = revision.transcript
            $0.diarize = revision.diarize
            $0.speakerCount = revision.speakerCount
            $0.minutesStale = $0.minutes != nil && ($0.minutes != revision.minutes || revision.minutesStale)
        }
        if immediate {
            if persist() { return true }
            change(original.id, save: false) { $0 = live }
            return false
        }
        saveWork?.cancel()
        saveWork = Task {
            try? await Task.sleep(for: .milliseconds(350))
            if !Task.isCancelled { persist() }
        }
        return true
    }
    func open(_ r: Recording) {
        if r.status == .ready || (r.capture != nil && r.media != nil) {
            let term = query.trimmingCharacters(in: .whitespaces)
            initialTime =
                term.isEmpty
                ? players.position(r.id)
                : r.transcript.phrases.first { $0.text.localizedCaseInsensitiveContains(term) }?.start ?? 0
            show(.recording(r.id))
        } else if [.draft, .failed, .cancelled].contains(r.status) {
            sheet = .importing([r.source], r.id)
        } else {
            show(.queue)
        }
    }
    func transcribeCapture(_ item: Recording) {
        guard item.canTranscribeCapture, sheet == nil else { return }
        sheet = .importing([item.source], item.id)
    }
    func pickFiles() {
        guard sheet == nil, !loadFailed else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        panel.allowedContentTypes = Media.extensions.compactMap { UTType(filenameExtension: $0) }
        panel.prompt = localized("Добавить")
        if panel.runModal() == .OK { importFiles(panel.urls) }
    }
    func importFiles(_ urls: [URL]) {
        guard !loadFailed else { return }
        let valid = urls.filter { $0.isFileURL && Media.extensions.contains($0.pathExtension.lowercased()) }
        if valid.isEmpty {
            error = localized("Выберите локальный файл аудио или видео.")
            return
        }
        sheet = .importing(valid, nil)
    }
    func enqueue(_ records: [Recording], start: Bool) {
        for var record in records.reversed() {
            record.status = start ? .queued : .draft
            record.failure = nil
            if let i = library.recordings.firstIndex(where: { $0.id == record.id }) {
                library.recordings[i] = record
            } else {
                library.recordings.insert(record, at: 0)
            }
        }
        sheet = nil
        show(.queue)
        if persist() { startNext() }
    }
    func cancel(_ id: UUID) {
        if id == working {
            job?.cancel()
        } else {
            change(id) { if $0.status == .queued { $0.status = .cancelled } }
        }
    }
    func startNext() {
        guard !finishing, working == nil, localJob == nil, downloads.isEmpty,
            let r = library.recordings.first(where: { $0.status == .queued })
        else { return }
        working = r.id
        fraction = 0
        change(r.id) { $0.status = .preparing }
        job = Task {
            let measurement = Measurements.shared.begin(.transcription, model: r.model)
            do {
                let (media, transcript) = try await Recognition.process(r, storage: storage) { stage, p in
                    Task { @MainActor in
                        guard self.working == r.id else { return }
                        self.fraction = p
                        if self.recording(r.id)?.status != stage { self.change(r.id) { $0.status = stage } }
                    }
                }
                try Task.checkCancellation()
                change(r.id, save: false) {
                    $0.media = media
                    $0.transcript = transcript
                    $0.status = .ready
                }
                if persist() {
                    measurement.end(mediaSeconds: media.duration)
                    notify(localized("Расшифровка готова."))
                    if destination == .queue && sheet == nil
                        && !library.recordings.contains(where: { $0.status == .queued })
                    {
                        if let ready = recording(r.id) {
                            show(.all)
                            selectPreview(ready)
                        }
                        if r.capture == nil { sheet = .source(r.id) }
                    }
                } else {
                    measurement.end(.failed, failure: .storage)
                }
            } catch {
                measurement.fail(error, fallback: .engine)
                let cancelled = Task.isCancelled || error is CancellationError
                change(r.id) {
                    $0.status = cancelled ? .cancelled : .failed
                    $0.failure = cancelled ? nil : AppFailure.message(error, during: .processing)
                }
            }
            working = nil
            job = nil
            startNext()
        }
    }
    func notify(_ message: String) {
        guard UserDefaults.standard.bool(forKey: "notify"), Bundle.main.bundleIdentifier != nil else { return }
        let c = UNMutableNotificationContent()
        c.title = localized("Звукопись")
        c.body = message
        UNUserNotificationCenter.current().add(
            UNNotificationRequest(identifier: UUID().uuidString, content: c, trigger: nil)
        ) { _ in }
    }
    func delete(_ r: Recording) {
        guard let r = recording(r.id), r.status != .queued, !r.status.working else { return }
        guard !fileOperations.contains(r.id) else {
            error = localized("Дождитесь завершения операции с файлом в другом окне.")
            return
        }
        let old = library
        library.recordings.removeAll { $0.id == r.id }
        guard persist() else {
            library = old
            return
        }
        stopAssistant(.minutes(r.id))
        stopAssistant(.chat(r.id))
        questions[r.id] = nil
        players.remove(r.id)
        if previewID == r.id {
            previewID = nil
            videoOnly = false
        }
        if destination == .recording(r.id) { show(.all) }
        let folder = storage.folder(r.id)
        if FileManager.default.fileExists(atPath: folder.path) {
            do { try FileManager.default.removeItem(at: folder) } catch {
                self.error = AppFailure.message(error, during: .delete)
            }
        }
    }
    func install(_ m: SpeechModel, from: URL? = nil) {
        startDownload(m) { [storage] report in
            try await m.install(in: storage, from: from, progress: report)
        }
    }
    func selectModel(_ model: SpeechModel) {
        pendingSelection = nil
        library.selectedModel = model
        persist()
    }
    func startDownload(
        _ model: SpeechModel,
        operation: @escaping @Sendable (@escaping @Sendable (Double) -> Void) async throws -> Void
    ) {
        guard !finishing, working == nil, localJob == nil, downloads[model] == nil, !installed.contains(model)
        else { return }
        let id = UUID()
        downloadErrors[model] = nil
        if model.isSpeech { pendingSelection = model }
        let task = Task {
            let measure = Measurements.shared.begin(.modelInstall, model: model)
            do {
                try Task.checkCancellation()
                try await operation { progress in
                    Task { @MainActor in
                        // Old delegate callbacks can still arrive after a retry.
                        guard let current = self.downloads[model], current.id == id,
                            !current.task.isCancelled, progress.isFinite,
                            progress > current.fraction + 0.005 || progress == 1
                        else { return }
                        self.downloads[model]?.fraction = min(progress, 1)
                    }
                }
                try Task.checkCancellation()
                // A slower download must not override a more recent choice.
                if pendingSelection == model { library.selectedModel = model }
                if model == .gigaAM4 { library.hasSeenGigaAM4 = true }
                measure.end()
            } catch {
                measure.fail(error, fallback: .model)
                if !Task.isCancelled { downloadErrors[model] = AppFailure.message(error, during: .model) }
            }
            if pendingSelection == model { pendingSelection = nil }
            downloads[model] = nil
            guard !finishing else { return }
            scan()
            persist()
            startNext()
        }
        downloads[model] = Download(id: id, task: task)
    }
    func stopDownload(_ model: SpeechModel) { downloads[model]?.task.cancel() }
    func uninstall(_ m: SpeechModel) {
        guard working == nil, localJob == nil, downloads.isEmpty else { return }
        do {
            try FileManager.default.removeItem(at: m.path(in: storage))
            scan()
            persist()
        } catch {
            self.error = AppFailure.message(error, during: .delete)
        }
    }
}
