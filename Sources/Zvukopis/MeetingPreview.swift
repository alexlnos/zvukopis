import AVFoundation
import CoreImage
import Observation
import ScreenCaptureKit
import ZvukCore

/// Only capture choices affect the preview. Typing a title or moving a meeting
/// to another project must not restart a device.
struct PreviewInputs: Equatable {
    var screen: MeetingOptions?
    var microphone: MeetingOptions?

    init(_ plan: MeetingOptions, compact: Bool, screenAccess: Bool, microphoneAccess: Bool) {
        guard !compact else { return }
        if plan.microphone && microphoneAccess {
            microphone = MeetingOptions(source: .audio, systemSound: false)
        }
        if plan.needsScreen && screenAccess && plan.valid {
            screen = MeetingOptions(
                source: plan.source, displayID: plan.displayID, window: plan.source == .window ? plan.window : nil,
                systemSound: plan.systemSound, microphone: false)
        }
    }
}

enum PreviewSample: Sendable {
    case image(CGImage)
    case peak(Float)
    case failed(String)
}

protocol PreviewFeed: AnyObject {
    func start(_ input: MeetingOptions, receive: @escaping @Sendable (PreviewSample) -> Void) async throws
    func stop() async
}

/// A device belongs to a single sheet. A replacement waits for the previous
/// device to close, even if its asynchronous start was still in flight.
@MainActor @Observable final class PreviewChannel {
    private(set) var image: CGImage?
    private(set) var level: Float = 0
    private(set) var history = Array(repeating: Float(0), count: 104)
    private(set) var error: String?
    @ObservationIgnored private var revision = 0
    @ObservationIgnored private var current: MeetingOptions?
    @ObservationIgnored private var feed: PreviewFeed?
    @ObservationIgnored private var transition: Task<Void, Never>?
    @ObservationIgnored private var firstFrameTimeout: Task<Void, Never>?
    private let makeFeed: () -> PreviewFeed

    init(makeFeed: @escaping () -> PreviewFeed = { DevicePreview() }) {
        self.makeFeed = makeFeed
    }

    @discardableResult
    func select(_ input: MeetingOptions?, retry: Bool = false) -> Task<Void, Never>? {
        guard input != current || retry else {
            if input == nil { error = nil }
            return transition
        }
        let previous = transition
        previous?.cancel()
        firstFrameTimeout?.cancel()
        firstFrameTimeout = nil
        let old = feed
        current = input
        revision += 1
        let token = revision
        feed = nil
        image = nil
        level = 0
        history = Array(repeating: 0, count: history.count)
        error = nil
        let operation = Task { [weak self] in
            await previous?.value
            await old?.stop()
            guard !Task.isCancelled, let self, let input else { return }
            let next = makeFeed()
            feed = next
            do {
                try await next.start(input) { [weak self] value in
                    Task { @MainActor [weak self] in self?.accept(value, token: token) }
                }
                if revision == token, input.source != .audio, image == nil {
                    firstFrameTimeout = Task { [weak self] in
                        do { try await Task.sleep(for: .seconds(6)) } catch { return }
                        guard let self, image == nil else { return }
                        accept(
                            .failed(
                                localized(
                                    "Нет изображения. Проверьте доступ к записи экрана и откройте выбранное окно.")
                            ), token: token)
                    }
                }
            } catch {
                let message = (error as? Issue)?.message ?? (error as? MeetingAccess)?.errorDescription
                accept(.failed(message ?? localized("Предпросмотр недоступен. Проверьте источник.")), token: token)
            }
        }
        transition = operation
        return operation
    }

    private func accept(_ value: PreviewSample, token: Int) {
        guard revision == token, current != nil, error == nil else { return }
        switch value {
        case .image(let frame):
            firstFrameTimeout?.cancel()
            firstFrameTimeout = nil
            image = frame
        case .peak(let peak):
            level = peak.isFinite ? sqrt(min(1, max(0, peak))) : 0
            if current?.source == .audio {
                history.removeFirst()
                history.append(level)
            }
        case .failed(let message):
            // Release a partially opened device while keeping the retry action available.
            select(nil)
            error = message
        }
    }

    #if DEBUG
        func demonstrate(image: CGImage?, level: Float) {
            guard Capture.target != nil else { return }
            self.image = image
            self.level = level
            history = history.indices.map { i in
                let envelope = abs(sin(Float(i) * 0.109)) * abs(cos(Float(i) * 0.054))
                return level * (0.05 + (0.8 + 0.3 * sin(Float(i) * 1.82)) * envelope)
            }
        }
    #endif
}

/// A preview has no writer, destination URL or library access. All sample
/// callbacks run on one serial queue; only reduced frames and peaks escape it.
private final class DevicePreview: NSObject, PreviewFeed, SCStreamOutput, SCStreamDelegate,
    AVCaptureAudioDataOutputSampleBufferDelegate, @unchecked Sendable
{
    private let queue = DispatchQueue(label: "ru.zvukopis.preview", qos: .userInitiated)
    private var stream: SCStream?
    private var microphone: AVCaptureSession?
    private var observer: NSObjectProtocol?
    private var timer: DispatchSourceTimer?
    private var receive: (@Sendable (PreviewSample) -> Void)?
    private let pcm = MeetingPCM()
    private var peak: Float = 0
    private lazy var context = CIContext(options: [.cacheIntermediates: false])

    @concurrent func start(_ input: MeetingOptions, receive: @escaping @Sendable (PreviewSample) -> Void)
        async throws
    {
        #if DEBUG
            guard await Capture.target == nil else { throw CancellationError() }
        #endif
        self.receive = receive
        if input.microphone {
            guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else {
                throw MeetingAccess.microphone
            }
            let mic = AVCaptureSession()
            microphone = mic
            try MeetingSession.connectMicrophone(mic, to: self, queue: queue)
            observer = NotificationCenter.default.addObserver(
                forName: AVCaptureSession.runtimeErrorNotification, object: mic, queue: nil
            ) { _ in
                receive(.failed(localized("Микрофон недоступен. Проверьте устройство ввода в настройках звука.")))
            }
            try Task.checkCancellation()
            mic.startRunning()
            guard mic.isRunning else {
                throw Issue(localized("Микрофон недоступен. Проверьте устройство ввода в настройках звука."))
            }
        } else {
            let content = try await MeetingAccess.content(request: false)
            try Task.checkCancellation()
            let filter = try MeetingSession.filter(for: input, in: content)
            let config = Self.configuration(for: filter, reference: input)
            let source = SCStream(filter: filter, configuration: config, delegate: self)
            stream = source
            if input.source != .audio {
                try source.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
            }
            if input.systemSound {
                try source.addStreamOutput(self, type: .audio, sampleHandlerQueue: queue)
            }
            try await source.startCapture()
        }
        if input.hasSound {
            let meter = DispatchSource.makeTimerSource(queue: queue)
            meter.schedule(deadline: .now(), repeating: .milliseconds(90))
            meter.setEventHandler { [weak self] in
                guard let self else { return }
                receive(.peak(peak))
                peak = 0
            }
            timer = meter
            meter.resume()
        }
    }

    private static func configuration(for filter: SCContentFilter, reference input: MeetingOptions)
        -> SCStreamConfiguration
    {
        let rect = filter.contentRect
        let size = MeetingSize(
            width: rect.width * Double(filter.pointPixelScale),
            height: rect.height * Double(filter.pointPixelScale))
        let video = input.source != .audio
        let config = SCStreamConfiguration()
        config.width = video ? max(2, size.width / 2) : 16
        config.height = video ? max(2, size.height / 2) : 16
        config.queueDepth = 3
        config.scalesToFit = true
        config.preservesAspectRatio = true
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.minimumFrameInterval = CMTime(value: 1, timescale: video ? 6 : 1)
        config.showsCursor = video
        config.capturesAudio = input.systemSound
        config.excludesCurrentProcessAudio = true
        config.sampleRate = 48000
        config.channelCount = 2
        return config
    }

    @concurrent func stop() async {
        timer?.cancel()
        timer = nil
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
        if let microphone, microphone.isRunning { microphone.stopRunning() }
        microphone = nil
        try? await stream?.stopCapture()
        stream = nil
        queue.sync { receive = nil }
    }

    private func measure(_ buffer: CMSampleBuffer) {
        if let value = try? pcm.peak(buffer) { peak = max(peak, value) }
    }
    func captureOutput(
        _ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection
    ) {
        if sampleBuffer.isValid { measure(sampleBuffer) }
    }
    func stream(_ stream: SCStream, didStopWithError error: Error) {
        queue.async { [weak self] in
            self?.receive?(.failed(localized("Предпросмотр недоступен. Проверьте источник.")))
        }
    }
    func stream(
        _ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType
    ) {
        guard sampleBuffer.isValid, sampleBuffer.dataReadiness == .ready else { return }
        if type == .audio {
            measure(sampleBuffer)
            return
        }
        guard type == .screen, let pixel = sampleBuffer.imageBuffer else { return }
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(
            sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
            let raw = attachments.first?[.status] as? Int, let status = SCFrameStatus(rawValue: raw),
            status != .complete && status != .started
        {
            return
        }
        let image = CIImage(cvPixelBuffer: pixel)
        if let cg = context.createCGImage(image, from: image.extent) { receive?(.image(cg)) }
    }
}
