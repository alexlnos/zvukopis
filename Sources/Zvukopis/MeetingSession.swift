import AVFoundation
import AppKit
import ScreenCaptureKit
import ZvukCore

struct MeetingWindow: Identifiable, Equatable {
    let id: CGWindowID
    let owner: pid_t
    let label: String
}

struct MeetingOptions: Equatable {
    var source: MeetingSource = .display
    var displayID = CGMainDisplayID()
    var window: MeetingWindow?
    var systemSound = true
    var microphone = true
    var title = ""
    var projectID: UUID?
    var transcribe = true
    var voices = false
    var needsScreen: Bool { source != .audio || systemSound }
    var hasSound: Bool { systemSound || microphone }
    var valid: Bool { (source != .window || window != nil) && (source != .audio || hasSound) }

    func resolved(transcribe: Bool, voices: Bool, installed: Set<SpeechModel>) -> Self {
        var result = self
        if source != .window { result.window = nil }
        result.transcribe = transcribe && hasSound && installed.contains(where: \.isSpeech)
        result.voices = result.transcribe && voices && installed.contains(.voices)
        return result
    }
}

enum MeetingAccess: LocalizedError {
    case screen, microphone
    var errorDescription: String? {
        switch self {
        case .screen:
            localized(
                "Разрешите «Звукописи» запись экрана и системного звука в разделе «Конфиденциальность и безопасность». Если macOS попросит, перезапустите приложение."
            )
        case .microphone:
            localized(
                "Разрешите «Звукописи» доступ к микрофону в разделе «Конфиденциальность и безопасность» или отключите микрофон перед записью."
            )
        }
    }
    @MainActor func openSettings() {
        let key = self == .screen ? "Privacy_ScreenCapture" : "Privacy_Microphone"
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(key)") {
            NSWorkspace.shared.open(url)
        }
    }
    @MainActor static func content(request: Bool) async throws -> SCShareableContent {
        guard CGPreflightScreenCaptureAccess() || (request && CGRequestScreenCaptureAccess()) else {
            throw MeetingAccess.screen
        }
        do { return try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true) } catch {
            throw MeetingAccess.screen
        }
    }
    @MainActor static func windows(in content: SCShareableContent) -> [MeetingWindow] {
        return content.windows.compactMap { window -> MeetingWindow? in
            guard let owner = window.owningApplication, owner.processID != getpid(), window.windowLayer == 0,
                window.frame.width >= 100, window.frame.height >= 70, !owner.applicationName.isEmpty
            else { return nil }
            let title = window.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let detail = title.isEmpty ? "\(Int(window.frame.width)) × \(Int(window.frame.height))" : title
            return MeetingWindow(
                id: window.windowID, owner: owner.processID, label: "\(owner.applicationName) · \(detail)")
        }.sorted { $0.label.localizedStandardCompare($1.label) == .orderedAscending }
    }
    static func allowMicrophone() async throws {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: return
        case .notDetermined:
            if await AVCaptureDevice.requestAccess(for: .audio) { return }
            throw MeetingAccess.microphone
        default: throw MeetingAccess.microphone
        }
    }
}

protocol MeetingEngine: AnyObject {
    var droppedFrames: Int? { get }
    func start(_ options: MeetingOptions, url: URL) async throws
    func pause(_ paused: Bool)
    func microphone(_ enabled: Bool) async throws
    func stop() async throws -> Data
}
extension MeetingEngine { var droppedFrames: Int? { nil } }

/// Only the user's current, unmuted route may authorize a replacement.
/// A second notification from the same device, or an old retry after a
/// mute/unmute cycle, must not reopen an input.
enum MeetingMicrophoneRoute: Equatable {
    case muted
    case active(UUID)
    case switching(UUID, String)

    mutating func lost(_ token: UUID, device: String) -> Bool {
        guard self == .active(token) else { return false }
        self = .switching(token, device)
        return true
    }

    func allows(_ token: UUID, replacement: String) -> Bool {
        guard case .switching(let current, let lost) = self else { return false }
        return current == token && replacement != lost
    }
}

/// ScreenCaptureKit and AVCaptureSession use different clocks. Both outputs
/// are delivered on `media`, converted to the host clock, and mixed there.
/// Synchronous device setup runs on `devices`, never on the UI thread.
final class MeetingSession: NSObject, MeetingEngine, SCStreamOutput, SCStreamDelegate,
    AVCaptureAudioDataOutputSampleBufferDelegate, @unchecked Sendable
{
    private let media = DispatchQueue(label: "ru.zvukopis.meeting.media", qos: .userInitiated)
    private let devices = DispatchQueue(label: "ru.zvukopis.meeting.devices", qos: .userInitiated)
    private let input = AVCaptureSession()
    private var stream: SCStream?
    private var inputObservers: [NSObjectProtocol] = []
    private var route = MeetingMicrophoneRoute.muted
    private var hasOtherSource = false
    private var timer: DispatchSourceTimer?
    private var writer: MeetingWriter?
    private(set) var droppedFrames: Int?
    private var micSince: Double?
    private var micOutput: AVCaptureAudioDataOutput?
    private var interrupted = false
    private let report: @Sendable (Double, Float) -> Void
    private let inputChanged: @Sendable (Bool) -> Void
    private let failure: @Sendable (String) -> Void
    init(
        report: @escaping @Sendable (Double, Float) -> Void, inputChanged: @escaping @Sendable (Bool) -> Void,
        failure: @escaping @Sendable (String) -> Void
    ) {
        self.report = report
        self.inputChanged = inputChanged
        self.failure = failure
    }
    private static var now: Double { CMClockGetTime(CMClockGetHostTimeClock()).seconds }
    private static func time(_ sample: CMSampleBuffer, clock: CMClock?) -> Double {
        guard let clock else { return sample.presentationTimeStamp.seconds }
        let converted = CMSyncConvertTime(sample.presentationTimeStamp, from: clock, to: CMClockGetHostTimeClock())
        return converted.isNumeric ? converted.seconds : sample.presentationTimeStamp.seconds
    }

    // Use the same exclusions and recheck the owner of a selected window
    // both in the preview and when starting the actual recording.
    static func filter(for options: MeetingOptions, in content: SCShareableContent) throws -> SCContentFilter {
        let filter: SCContentFilter
        if options.source == .window {
            guard let selected = options.window,
                let window = content.windows.first(where: {
                    $0.windowID == selected.id && $0.owningApplication?.processID == selected.owner
                }), selected.owner != getpid()
            else {
                throw Issue(localized("Окно закрыто или свёрнуто. Обновите список и выберите окно встречи."))
            }
            filter = SCContentFilter(desktopIndependentWindow: window)
        } else {
            let id = options.source == .audio ? CGMainDisplayID() : options.displayID
            guard let display = content.displays.first(where: { $0.displayID == id }) else {
                throw Issue(localized("Выбранный монитор недоступен. Подключите его или выберите другой экран."))
            }
            let own = content.applications.filter { $0.processID == getpid() }
            guard !own.isEmpty || options.source == .audio else {
                throw Issue(
                    localized("Не удалось исключить окна «Звукописи» из видео. Покажите главное окно и повторите.")
                )
            }
            filter = SCContentFilter(display: display, excludingApplications: own, exceptingWindows: [])
            if #available(macOS 14.2, *) { filter.includeMenuBar = false }
        }
        return filter
    }
    private func configureScreen(_ options: MeetingOptions) async throws -> MeetingSize? {
        guard options.needsScreen else { return nil }
        let content = try await MeetingAccess.content(request: true)
        let filter = try Self.filter(for: options, in: content)
        let config = SCStreamConfiguration()
        let rect = filter.contentRect
        let scale = Double(filter.pointPixelScale)
        let video = options.source != .audio
        let size = MeetingSize(width: rect.width * scale, height: rect.height * scale)
        config.width = video ? size.width : 16
        config.height = video ? size.height : 16
        config.scalesToFit = true
        config.preservesAspectRatio = true
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.showsCursor = video
        config.minimumFrameInterval = CMTime(value: 1, timescale: video ? 30 : 1)
        config.queueDepth = 5
        config.capturesAudio = options.systemSound
        config.excludesCurrentProcessAudio = true
        config.channelCount = 2
        config.sampleRate = 48000
        let source = SCStream(filter: filter, configuration: config, delegate: self)
        if video { try source.addStreamOutput(self, type: .screen, sampleHandlerQueue: media) }
        if options.systemSound { try source.addStreamOutput(self, type: .audio, sampleHandlerQueue: media) }
        stream = source
        return video ? size : nil
    }
    func start(_ options: MeetingOptions, url: URL) async throws {
        guard options.valid else { throw Issue(localized("Проверьте источник записи и звук.")) }
        if options.microphone { try await MeetingAccess.allowMicrophone() }
        let size = try await configureScreen(options)
        try Task.checkCancellation()
        hasOtherSource = options.source != .audio || options.systemSound
        do {
            if options.microphone { try await setInput(true) }
            try media.sync {
                writer = try MeetingWriter(url: url, size: size, start: Self.now)
            }
            try await stream?.startCapture()
            let timer = DispatchSource.makeTimerSource(queue: media)
            timer.schedule(deadline: .now(), repeating: .milliseconds(100))
            timer.setEventHandler { [weak self] in self?.tick() }
            self.timer = timer
            timer.resume()
        } catch {
            await disconnect()
            media.sync {
                writer?.cancel()
                writer = nil
            }
            throw error
        }
    }
    private func tick() {
        guard let writer, !interrupted else { return }
        do {
            let tick = try writer.tick(at: Self.now)
            report(tick.elapsed, tick.level)
        } catch { fail(error) }
    }
    func pause(_ paused: Bool) {
        let date = Self.now
        media.sync { writer?.setPaused(paused, at: date) }
    }
    func microphone(_ enabled: Bool) async throws {
        if enabled { try await MeetingAccess.allowMicrophone() }
        try Task.checkCancellation()
        try await setInput(enabled)
    }
    private func setInput(_ enabled: Bool) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            devices.async { [self] in
                route = .muted
                releaseInput()
                do {
                    if enabled { try configureInput(AVCaptureDevice.default(for: .audio)) }
                    continuation.resume()
                } catch { continuation.resume(throwing: error) }
            }
        }
    }
    @discardableResult static func connectMicrophone(
        _ input: AVCaptureSession, to delegate: AVCaptureAudioDataOutputSampleBufferDelegate, queue: DispatchQueue,
        device mic: AVCaptureDevice? = AVCaptureDevice.default(for: .audio)
    ) throws -> AVCaptureAudioDataOutput {
        let issue = Issue(
            localized("Микрофон недоступен. Выберите устройство ввода в настройках звука или отключите микрофон."))
        guard let mic, mic.isConnected,
            let device = try? AVCaptureDeviceInput(device: mic), input.canAddInput(device)
        else { throw issue }
        input.addInput(device)
        let output = AVCaptureAudioDataOutput()
        guard input.canAddOutput(output) else {
            input.removeInput(device)
            throw issue
        }
        output.setSampleBufferDelegate(delegate, queue: queue)
        input.addOutput(output)
        return output
    }

    // All session configuration and replacement attempts run on devices.
    private func releaseInput() {
        media.sync {
            micSince = nil
            micOutput = nil
        }
        inputObservers.forEach { NotificationCenter.default.removeObserver($0) }
        inputObservers.removeAll()
        if input.isRunning { input.stopRunning() }
        for output in input.outputs {
            (output as? AVCaptureAudioDataOutput)?.setSampleBufferDelegate(nil, queue: nil)
            input.removeOutput(output)
        }
        for device in input.inputs { input.removeInput(device) }
    }

    private func configureInput(_ device: AVCaptureDevice?) throws {
        guard let device else {
            throw Issue(localized("Микрофон недоступен. Проверьте устройство ввода в настройках звука."))
        }
        let output = try Self.connectMicrophone(input, to: self, queue: media, device: device)
        let token = UUID()
        let oldID = device.uniqueID
        let lost: @Sendable (Notification) -> Void = { [weak self] _ in
            self?.devices.async { [weak self] in
                guard let self, self.route.lost(token, device: oldID) else { return }
                self.releaseInput()
                self.replaceInput(token, attempt: 0)
            }
        }
        let center = NotificationCenter.default
        inputObservers = [
            center.addObserver(
                forName: AVCaptureSession.runtimeErrorNotification, object: input, queue: nil, using: lost),
            center.addObserver(
                forName: AVCaptureDevice.wasDisconnectedNotification, object: device, queue: nil, using: lost),
        ]
        input.startRunning()
        guard input.isRunning && device.isConnected else {
            releaseInput()
            throw Issue(localized("Микрофон недоступен. Проверьте устройство ввода в настройках звука."))
        }
        route = .active(token)
        media.sync {
            micSince = Self.now
            micOutput = output
        }
    }

    private func replaceInput(_ token: UUID, attempt: Int) {
        // macOS may take a moment to promote the new default after unplugging
        // a headset. Never choose an arbitrary camera or request permission.
        let delays = [100, 300, 700, 1400]
        guard attempt < delays.count else {
            route = .muted
            if hasOtherSource {
                inputChanged(false)
            } else {
                media.async { [weak self] in
                    self?.fail(Issue(localized("Связь с микрофоном прервалась. Проверьте устройство ввода.")))
                }
            }
            return
        }
        devices.asyncAfter(deadline: .now() + .milliseconds(delays[attempt])) { [weak self] in
            guard let self, case .switching(let active, _) = self.route, active == token else { return }
            if AVCaptureDevice.authorizationStatus(for: .audio) == .authorized,
                let replacement = AVCaptureDevice.default(for: .audio),
                self.route.allows(token, replacement: replacement.uniqueID),
                (try? self.configureInput(replacement)) != nil
            {
                self.inputChanged(true)
            } else {
                self.replaceInput(token, attempt: attempt + 1)
            }
        }
    }
    private func disconnect() async {
        timer?.cancel()
        timer = nil
        try? await setInput(false)
        try? await stream?.stopCapture()
        stream = nil
    }
    func stop() async throws -> Data {
        let date = Self.now
        let output = media.sync { () -> MeetingWriter? in
            defer { writer = nil }
            return writer
        }
        await disconnect()
        guard let output else { throw Issue(localized("Запись уже завершена.")) }
        droppedFrames = output.droppedFrames
        return try await output.finish(at: date)
    }
    private func fail(_ error: Error) {
        guard writer != nil, !interrupted else { return }
        interrupted = true
        failure(
            (error as? Issue)?.message ?? localized("Запись прервалась. Проверьте источник и свободное место."))
    }
    func stream(_ stream: SCStream, didStopWithError error: Error) {
        media.async { [weak self] in
            self?.fail(
                Issue(localized("Захват остановлен системой. Проверьте, открыто ли окно и подключён ли монитор.")))
        }
    }
    func stream(
        _ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType
    ) {
        guard let writer, !interrupted, sampleBuffer.isValid, sampleBuffer.dataReadiness == .ready else { return }
        let timestamp = Self.time(sampleBuffer, clock: stream.synchronizationClock)
        do {
            if type == .audio {
                try writer.audio(sampleBuffer, microphone: false, at: timestamp)
            } else if type == .screen, let image = sampleBuffer.imageBuffer {
                if let attachments = CMSampleBufferGetSampleAttachmentsArray(
                    sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
                    let raw = attachments.first?[.status] as? Int,
                    let status = SCFrameStatus(rawValue: raw), status != .complete && status != .started
                {
                    return
                }
                try writer.video(image, at: timestamp)
            }
        } catch { fail(error) }
    }
    func captureOutput(
        _ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection
    ) {
        guard let writer, !interrupted, output === micOutput, let micSince, sampleBuffer.isValid else { return }
        let timestamp = Self.time(sampleBuffer, clock: input.synchronizationClock)
        guard timestamp >= micSince else { return }
        do { try writer.audio(sampleBuffer, microphone: true, at: timestamp) } catch { fail(error) }
    }
}
