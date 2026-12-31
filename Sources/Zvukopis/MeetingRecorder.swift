import AppKit
import Combine
import ZvukCore

enum MeetingDiskSpace: Equatable {
    case plenty, low, critical
    static let reserve: Int64 = 256 * 1024 * 1024
    static let warning: Int64 = 1024 * 1024 * 1024
    init(bytes: Int64) {
        self = bytes < Self.reserve ? .critical : (bytes < Self.warning ? .low : .plenty)
    }
    static func available(_ root: URL) -> Int64? {
        guard
            let values = try? root.resourceValues(forKeys: [
                .volumeAvailableCapacityKey, .volumeAvailableCapacityForImportantUsageKey,
            ])
        else { return nil }
        return [
            values.volumeAvailableCapacity.map(Int64.init),
            values.volumeAvailableCapacityForImportantUsage,
        ].compactMap { $0 }.min()
    }
}

@MainActor final class MeetingMeter: ObservableObject {
    @Published private(set) var elapsed = 0
    @Published private(set) var peaks = Array(repeating: Float(0), count: 20)
    func update(_ seconds: Double, _ peak: Float) {
        let time = Int(seconds)
        if time != elapsed { elapsed = time }
        peaks = Array(peaks.dropFirst()) + [min(1, sqrt(max(0, peak)))]
    }
    func reset() {
        elapsed = 0
        peaks = Array(repeating: 0, count: 20)
    }
}

@MainActor final class MeetingRecorder: ObservableObject {
    enum State: Equatable {
        case idle, starting, recording, paused, saving
        var live: Bool { self == .recording || self == .paused }
        var label: String {
            switch self {
            case .idle: localized("Записать встречу")
            case .starting: localized("Подготовка…")
            case .recording: localized("Идёт запись")
            case .paused: localized("На паузе")
            case .saving: localized("Сохраняем MP4…")
            }
        }
    }
    private unowned let studio: Studio
    private let defaults: UserDefaults
    private let overlayKey = "meeting.overlay"
    let meter = MeetingMeter()
    @Published private(set) var state: State = .idle
    @Published private(set) var options = MeetingOptions()
    @Published private(set) var lastSaved: UUID?
    @Published private(set) var micBusy = false
    @Published private(set) var microphone = false
    @Published private(set) var microphoneNotice: String?
    @Published private(set) var diskWarning: String?
    @Published var overlay: Bool {
        didSet { defaults.set(overlay, forKey: overlayKey) }
    }
    @Published private(set) var problem: String?
    @Published private(set) var access: MeetingAccess?
    @Published private(set) var recoveryFile: URL?
    private var engine: MeetingEngine?
    private var recordingInterval: Measurements.Interval?
    private var draft: Recording?
    var activeID: UUID? { draft?.id }
    private var signal: String?
    private var pendingInputChange: Bool?
    private var micTask: Task<Void, Never>?
    private var activity: NSObjectProtocol?
    private var stopTask: Task<Bool, Never>?
    private var nextDiskCheck = ContinuousClock.now
    private let capacity: (URL) -> Int64?
    private var sessionID = UUID()
    init(
        studio: Studio, defaults: UserDefaults = .standard,
        capacity: @escaping (URL) -> Int64? = MeetingDiskSpace.available
    ) {
        self.studio = studio
        self.defaults = defaults
        self.capacity = capacity
        overlay = defaults.object(forKey: "meeting.overlay") as? Bool ?? true
    }
    func clearProblem() {
        problem = nil
        access = nil
        recoveryFile = nil
    }
    private func session(id: UUID) -> MeetingSession {
        MeetingSession(
            report: { [weak self] elapsed, level in
                Task { @MainActor [weak self] in
                    guard let self, self.sessionID == id, self.state.live else { return }
                    self.meter.update(elapsed, level)
                    if ContinuousClock.now >= self.nextDiskCheck {
                        self.checkDiskSpace()
                    }
                }
            },
            inputChanged: { [weak self] connected in
                Task { @MainActor [weak self] in
                    guard let self, self.sessionID == id else { return }
                    self.changedInput(connected)
                }
            },
            failure: { [weak self] message in
                Task { @MainActor [weak self] in
                    guard let self, self.sessionID == id else { return }
                    self.interrupt(message)
                }
            })
    }
    private func changedInput(_ connected: Bool) {
        if state == .starting {
            pendingInputChange = connected
            return
        }
        guard state.live, microphone, !micBusy else { return }
        microphone = connected
        let notice =
            connected
            ? localized("Запись переключена на микрофон по умолчанию.")
            : localized("Микрофон недоступен. Запись продолжается без микрофона.")
        microphoneNotice = notice
        studio.notify(notice)
    }
    func checkDiskSpace() {
        nextDiskCheck = .now + .seconds(3)
        guard state.live, let bytes = capacity(studio.storage.root) else { return }
        switch MeetingDiskSpace(bytes: bytes) {
        case .critical:
            interrupt(localized("На диске заканчивается место. Запись остановлена."))
        case .low:
            guard diskWarning == nil else { return }
            let warning = localized("На диске осталось меньше 1 ГиБ. Освободите место, чтобы продолжить запись.")
            diskWarning = warning
            studio.notify(warning)
        case .plenty:
            if diskWarning != nil { diskWarning = nil }
        }
    }
    private func interrupt(_ message: String) {
        if state == .starting { signal = message }
        if state.live {
            signal = message
            stop()
        }
    }
    func start(_ plan: MeetingOptions, using substitute: MeetingEngine? = nil) async {
        guard state == .idle, !studio.loadFailed, !studio.finishing else { return }
        clearProblem()
        guard plan.valid else {
            problem = localized("Выберите окно встречи или включите звук.")
            return
        }
        if let bytes = capacity(studio.storage.root), MeetingDiskSpace(bytes: bytes) == .critical {
            Measurements.shared.begin(.captureStart, source: plan.source).end(.failed, failure: .diskSpace)
            problem = localized("Для начала записи освободите хотя бы 256 МиБ на диске.")
            return
        }
        #if DEBUG
            if Capture.target != nil && substitute == nil { return }
        #endif
        state = .starting
        let startup = Measurements.shared.begin(.captureStart, source: plan.source)
        options = plan
        signal = nil
        pendingInputChange = nil
        meter.reset()
        let id = UUID()
        sessionID = id
        let source = substitute ?? session(id: id)
        let model = studio.library.selectedModel ?? studio.speech.first ?? .gigaAM4
        var item = Recording(
            source: studio.storage.root, projectID: plan.projectID, model: model,
            language: model == .gigaAM ? "ru" : "", diarize: plan.voices && studio.installed.contains(.voices))
        item.capture = plan.source
        let title = plan.title.trimmingCharacters(in: .whitespacesAndNewlines)
        item.title = title.isEmpty ? Self.defaultTitle() : String(title.prefix(200))
        do {
            item = try studio.storage.beginMeeting(item)
            draft = item
            try await source.start(plan, url: item.source)
            startup.end()
            recordingInterval = Measurements.shared.begin(.recording, source: plan.source)
            engine = source
            microphone = plan.microphone
            activity = ProcessInfo.processInfo.beginActivity(
                options: .userInitiated, reason: localized("Запись встречи"))
            state = .recording
            if let pendingInputChange { changedInput(pendingInputChange) }
            checkDiskSpace()
            if case .meeting = studio.sheet { studio.sheet = nil }
            if signal != nil { stop() }
        } catch {
            startup.fail(error, fallback: error is MeetingAccess ? .permission : .engine)
            if draft != nil {
                if !FileManager.default.fileExists(atPath: item.source.path) {
                    studio.storage.forgetMeetingMarker(item.id)
                    let dir = studio.storage.folder(item.id)
                    if (try? FileManager.default.contentsOfDirectory(atPath: dir.path).isEmpty) == true {
                        try? FileManager.default.removeItem(at: dir)
                    }
                } else {
                    recoveryFile = item.source
                }
            }
            draft = nil
            options.window = nil
            state = .idle
            access = error as? MeetingAccess
            problem =
                access?.errorDescription ?? (error as? Issue)?.message
                ?? localized("Не удалось начать запись. Проверьте разрешения, источник и место на диске.")
        }
    }
    static func defaultTitle(date: Date = Date()) -> String {
        let f = DateFormatter()
        f.locale = InterfaceLanguage.current.locale
        f.dateFormat = InterfaceLanguage.current == .en ? "MMMM d, HH:mm" : "d MMMM, HH:mm"
        return localized("Встреча \(f.string(from: date))")
    }
    func togglePause() {
        guard state.live else { return }
        let pause = state == .recording
        engine?.pause(pause)
        state = pause ? .paused : .recording
    }
    func toggleMic() {
        guard state.live, !micBusy, let engine else { return }
        let enable = !microphone
        micBusy = true
        microphoneNotice = nil
        clearProblem()
        micTask = Task {
            defer {
                micBusy = false
                micTask = nil
            }
            do {
                try await engine.microphone(enable)
                microphone = enable
            } catch {
                if !Task.isCancelled {
                    access = error as? MeetingAccess
                    problem =
                        access?.errorDescription ?? (error as? Issue)?.message
                        ?? localized("Проверьте микрофон в настройках звука.")
                }
            }
        }
    }
    @discardableResult func stop() -> Task<Bool, Never>? {
        if let stopTask { return stopTask }
        guard state.live, let engine, let draft else { return nil }
        if state == .recording { engine.pause(true) }
        state = .saving
        micTask?.cancel()
        let task = Task { () -> Bool in
            defer {
                if let activity {
                    ProcessInfo.processInfo.endActivity(activity)
                    self.activity = nil
                }
                self.draft = nil
                self.engine = nil
                options.window = nil
                microphone = false
                microphoneNotice = nil
                diskWarning = nil
                state = .idle
                stopTask = nil
            }
            await micTask?.value
            clearProblem()
            let saving = Measurements.shared.begin(.captureSave, source: options.source)
            defer { recordingInterval = nil }
            do {
                let wave = try await engine.stop()
                let file = try await studio.storage.inspectMeeting(draft)
                try? wave.write(to: studio.storage.wave(file.id), options: .atomic)
                let hasAudio = wave.contains { $0 > 0 }
                guard studio.acceptMeeting(file, transcribe: options.transcribe && hasAudio) else {
                    throw Issue(
                        localized(
                            "Не удалось сохранить индекс медиатеки. MP4 оставлен на диске. Освободите место и откройте приложение заново."
                        )
                    )
                }
                lastSaved = file.id
                saving.end()
                let failure: MeasurementSample.Failure? =
                    signal != nil ? .interrupted : !hasAudio && options.hasSound ? .silent : nil
                recordingInterval?.end(
                    failure == nil ? .success : .failed, failure: failure,
                    mediaSeconds: file.media?.duration,
                    droppedFrames: options.source == .audio ? nil : engine.droppedFrames)
                if let signal {
                    problem = localized("\(signal) Доступная часть сохранена.")
                } else if !hasAudio && options.hasSound {
                    problem = localized("Звука нет. Файл сохранён без расшифровки. Проверьте источники звука.")
                }
                if let problem { studio.error = problem }
                studio.notify(localized("Запись встречи сохранена."))
                return true
            } catch {
                saving.fail(error, fallback: .storage)
                recordingInterval?.fail(error, fallback: .interrupted)
                if let file = studio.storage.interruptedMedia(draft.id) {
                    recoveryFile = file
                } else {
                    studio.storage.forgetMeetingMarker(draft.id)
                }
                let detail = (error as? Issue)?.message ?? AppFailure.message(error, during: .save)
                problem = [
                    signal, detail, recoveryFile != nil ? localized("Проверьте файл через меню записи.") : nil,
                ]
                .compactMap { $0 }.joined(separator: " ")
                studio.error = problem
                return false
            }
        }
        stopTask = task
        return task
    }
    #if DEBUG
        func demo(_ plan: MeetingOptions, state: State) {
            guard Capture.target != nil, engine == nil else { return }
            options = plan
            microphone = plan.microphone
            for n in 0..<20 { meter.update(754, Float((n * 7) % 15 + 1) / 20) }
            self.state = state
        }
    #endif
}

extension Studio {
    /// An already playable capture remains available even if ASR is disabled,
    /// fails, is cancelled or hasn't been installed yet.
    @discardableResult func acceptMeeting(_ meeting: Recording, transcribe: Bool) -> Bool {
        guard !loadFailed, !finishing, meeting.capture != nil, let media = meeting.media,
            storage.copy(meeting) == meeting.source, (try? FileIdentity(meeting.source)) == media.copy,
            recording(meeting.id) == nil
        else { return false }
        var record = meeting
        if !library.projects.contains(where: { $0.id == record.projectID }) { record.projectID = nil }
        record.status = transcribe && speech.contains(record.model) ? .queued : .ready
        record.diarize = record.diarize && installed.contains(.voices)
        library.recordings.insert(record, at: 0)
        guard persist() else {
            library.recordings.removeAll { $0.id == record.id }
            return false
        }
        storage.acknowledgeMeeting(record.id)
        if record.status == .queued { startNext() }
        return true
    }
    func recoverMeetings() async {
        guard !recoveringMeetings, !loadFailed else { return }
        recoveringMeetings = true
        defer { recoveringMeetings = false }
        let files = storage
        let pending = await Task.detached { files.pendingMeetings() }.value
        for draft in pending {
            guard !finishing else { return }
            if recorder.activeID == draft.id { continue }
            if recording(draft.id) != nil {
                storage.acknowledgeMeeting(draft.id)
                continue
            }
            guard storage.interruptedMedia(draft.id) != nil else {
                storage.forgetMeetingMarker(draft.id)
                continue
            }
            do {
                let record = try await storage.recoverMeeting(draft)
                if acceptMeeting(record, transcribe: false) {
                    notify(localized("Прерванная запись добавлена в медиатеку."))
                }
            } catch {
                self.error =
                    localized(
                        "Не удалось открыть прерванную запись. Проверьте файл в медиатеке: Media/\(draft.id.uuidString)/media.mp4."
                    )
            }
        }
    }
}
