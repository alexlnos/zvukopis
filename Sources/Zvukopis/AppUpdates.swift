import AppKit
import Combine
import UpdateKit
import ZvukCore

@MainActor final class AppUpdates: ObservableObject {
    enum State: Equatable {
        case idle, checking, current, downloading, verifying, ready, stopped, installing, failed
        var active: Bool { self == .checking || self == .downloading || self == .verifying }
    }
    static let interval: TimeInterval = 6 * 60 * 60
    private let defaults: UserDefaults
    private let source: (any UpdateSource)?
    private var timer: Timer?
    private var task: Task<Void, Never>?
    private var transfer: UpdateTransfer?
    @Published private(set) var paused = false
    private var request = UUID()
    private var automaticRequest = false
    private var handoff: Pipe?
    private var helper: Process?
    private var started = false
    let current: String
    @Published private(set) var state = State.idle
    @Published private(set) var offer: UpdateOffer?
    @Published private(set) var received: Int64 = 0
    @Published private(set) var error: String?
    @Published private(set) var lastCheck: Date?
    @Published private(set) var prompt = false
    @Published private(set) var automatic: Bool
    var release: Release? { offer?.release }
    var progress: Double {
        guard let size = release?.size, size > 0 else { return 0 }
        return min(1, Double(received) / Double(size))
    }

    init(source: (any UpdateSource)? = nil, defaults: UserDefaults = .standard) {
        self.defaults = defaults
        current = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "—"
        automatic = defaults.object(forKey: "updates.automatic") as? Bool ?? true
        lastCheck = defaults.object(forKey: "updates.lastCheck") as? Date
        if let source {
            self.source = source
        } else if let info = try? AppIdentity(app: Bundle.main.bundleURL) {
            self.source = UpdateStore(app: info)
        } else {
            self.source = nil
        }
    }
    func start() {
        guard !started, let source else { return }
        started = true
        timer = Timer.scheduledTimer(withTimeInterval: Self.interval, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in self?.check(automatically: true) }
        }
        if let store = source as? UpdateStore,
            let raw = try? String(contentsOf: store.failure, encoding: .utf8),
            let problem = UpdateError(rawValue: raw)
        {
            try? FileManager.default.removeItem(at: store.failure)
            error = InterfaceLanguage.current.label(problem.rawValue)
            state = .failed
            prompt = true
            return
        }
        check(automatically: true, restore: true)
    }
    func setAutomatic(_ value: Bool) {
        automatic = value
        defaults.set(value, forKey: "updates.automatic")
        if value { check(automatically: true) } else if automaticRequest && state.active { cancel() }
    }
    func later() {
        prompt = false
        if state == .ready { defaults.set(release?.version, forKey: "updates.deferred") }
    }
    func cancel() {
        guard state.active else { return }
        request = UUID()
        task?.cancel()
        task = nil
        transfer = nil
        paused = false
        state = offer == nil ? .idle : .stopped
        received = 0
    }
    func togglePause() {
        guard state == .downloading, let transfer else { return }
        transfer.setPaused(!paused)
        paused = transfer.paused
    }
    private func ready(_ item: UpdateOffer) {
        offer = item
        received = item.release.size
        state = .ready
        prompt = defaults.string(forKey: "updates.deferred") != item.release.version
    }
    private func progressHandler(_ id: UUID, size: Int64) -> UpdateProgress {
        { [weak self] bytes in
            Task { @MainActor [weak self] in
                guard let self, self.request == id, self.state == .downloading, bytes > self.received else {
                    return
                }
                self.received = min(bytes, size)
                if bytes >= size { self.state = .verifying }
            }
        }
    }
    @discardableResult
    func check(automatically: Bool = false, restore: Bool = false) -> Task<Void, Never>? {
        guard !state.active, state != .installing, !automatically || automatic || restore else { return nil }
        guard let source else {
            state = .failed
            error = localized("Обновления доступны в установленной версии Звукописи.")
            return nil
        }
        let previous = state == .ready ? offer : nil
        let id = UUID()
        request = id
        automaticRequest = automatically
        state = .checking
        error = nil
        prompt = false
        received = 0
        offer = nil
        let action = Task {
            var cached = previous
            var measure = Measurements.shared.begin(.updateCheck)
            var outcome: MeasurementSample.Outcome = .success
            var problem: MeasurementSample.Failure?
            defer {
                measure.end(request == id ? outcome : .cancelled, failure: problem)
                if request == id {
                    task = nil
                    transfer = nil
                    paused = false
                }
            }
            do {
                if restore || previous != nil {
                    cached = try? await source.restore()
                    guard request == id else { return }
                    if automatically && !automatic {
                        if let cached { ready(cached) } else { state = .idle }
                        return
                    }
                }
                let latest = try await source.latest()
                guard request == id else { return }
                lastCheck = Date()
                defaults.set(lastCheck, forKey: "updates.lastCheck")
                guard let latest else {
                    state = .current
                    return
                }
                if cached == latest {
                    ready(latest)
                    return
                }
                offer = latest
                measure.end()
                measure = Measurements.shared.begin(.updateDownload)
                let control = UpdateTransfer()
                transfer = control
                state = .downloading
                try await source.download(
                    latest, transfer: control, progress: progressHandler(id, size: latest.release.size))
                guard request == id else { return }
                ready(latest)
            } catch {
                guard request == id else { return }
                outcome = .failed
                switch error as? UpdateError {
                case .signature, .checksum, .manifest, .archive: problem = .integrity
                case .storage, .disk: problem = .storage
                case .network: problem = .offline
                default: problem = .service
                }
                if let cached, (error as? UpdateError) == .network {
                    ready(cached)
                    self.error = localized("Нет связи с GitHub. Ранее загруженная версия доступна для установки.")
                } else {
                    state = .failed
                    self.error = InterfaceLanguage.current.label(
                        (error as? UpdateError)?.rawValue ?? UpdateError.network.rawValue)
                }
            }
        }
        task = action
        return action
    }

    func install(_ studio: Studio) {
        guard state == .ready, let offer, let store = source as? UpdateStore,
            studio.updateBlocker == nil, case .updates = studio.sheet
        else { return }
        let live = Bundle.main.bundleURL
        state = .installing
        prompt = false
        error = nil
        Task {
            let measure = Measurements.shared.begin(.updateInstall)
            do {
                try Installation.preflight(live)
                guard try await store.restore() == offer else { throw UpdateError.checksum }
                // No suspension between the final idle check and the quit request.
                guard studio.updateBlocker == nil, case .updates = studio.sheet else {
                    measure.end(.cancelled)
                    state = .ready
                    return
                }
                guard studio.persist() else { throw UpdateError.storage }
                let process = Process()
                let pipe = Pipe()
                process.executableURL = live.appending(path: Installation.helper)
                process.arguments = [String(getpid()), offer.release.sha256]
                process.standardInput = pipe
                process.standardOutput = FileHandle.nullDevice
                process.standardError = FileHandle.nullDevice
                try process.run()
                measure.end()
                helper = process
                handoff = pipe
                studio.sheet = nil
                NSApp.terminate(nil)
                // If an OS dialog vetoes the quit, invalidate this request.
                if handoff != nil {
                    try? pipe.fileHandleForWriting.close()
                    handoff = nil
                    state = .ready
                    prompt = true
                }
            } catch {
                measure.fail(error, fallback: .storage)
                state = .failed
                self.error = InterfaceLanguage.current.label(
                    (error as? UpdateError)?.rawValue ?? UpdateError.install.rawValue)
            }
        }
    }
    func finish() {
        timer?.invalidate()
        timer = nil
        request = UUID()
        task?.cancel()
        if let handle = handoff?.fileHandleForWriting {
            try? handle.write(contentsOf: Data([1]))
            try? handle.close()
            handoff = nil
        }
    }
    #if DEBUG
        func demo(_ phase: State) {
            guard Capture.target != nil else { return }
            transfer = phase == .downloading ? UpdateTransfer() : nil
            paused = false
            let item = Release(version: "0.4.1", build: 17, minimumSystem: "14.0", size: 24_400_000, sha256: "")
            offer = UpdateOffer(release: item, envelope: Data())
            received = phase == .ready ? item.size : 15_128_000
            state = phase
            prompt = phase == .ready
            lastCheck = Date()
        }
    #endif
}
