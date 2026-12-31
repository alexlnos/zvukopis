import Foundation
import ZvukCore

enum MetricChannel: String, Codable, CaseIterable, Sendable {
    case diagnostics, usage
}

struct MetricEnvironment: Sendable {
    let version: String
    let build: Int
    let macOS: String
    let chip: String
    let memoryGB: Int

    init(bundle: Bundle = .main) {
        version = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.0.0"
        build = Int(bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "") ?? 0
        let system = ProcessInfo.processInfo.operatingSystemVersion
        macOS = "\(system.majorVersion).\(system.minorVersion)"
        memoryGB = Int(ProcessInfo.processInfo.physicalMemory >> 30)
        var name = [CChar](repeating: 0, count: 128)
        var count = name.count
        if sysctlbyname("machdep.cpu.brand_string", &name, &count, nil, 0) == 0,
            let processor = String(validatingCString: name),
            processor.range(of: #"^Apple M[0-9]{1,2}( Pro| Max| Ultra)?$"#, options: .regularExpression) != nil
        {
            chip = String(processor.dropFirst(6))
        } else {
            chip = "arm64"
        }
    }
    static func peakMB() -> Int {
        var stats = rusage()
        return getrusage(RUSAGE_SELF, &stats) == 0 ? Int(stats.ru_maxrss >> 20) : 0
    }
}

/// A deliberately closed wire format. Only one of the two consent scopes can
/// contribute its optional fields. No raw OS diagnostics, logs or errors.
struct MetricPacket: Encodable, Sendable {
    let schema = 1
    let kind: MetricChannel
    let version: String
    let build: Int
    let operation: MeasurementSample.Operation
    let outcome: MeasurementSample.Outcome
    let model: SpeechModel?
    let source: String?
    let format: ExportFormat?
    let installation: UUID?
    let audioMinutes: Int?
    let failure: MeasurementSample.Failure?
    let macOS: String?
    let chip: String?
    let memoryGB: Int?
    let peakMB: Int?
    let elapsedMS: Int?
    let mediaSeconds: Int?
    let sizePercent: Int?
    let droppedFrames: Int?
    let signal: Int?
    let frames: [DiagnosticFrame]?

    init?(
        _ sample: MeasurementSample, channel: MetricChannel, environment: MetricEnvironment,
        installation: UUID? = nil, signal: Int? = nil, frames: [DiagnosticFrame] = []
    ) {
        let diagnostic = channel == .diagnostics
        if !diagnostic && (!sample.operation.usageEvent || installation == nil) { return nil }
        if diagnostic && [.editor, .mergePhrases].contains(sample.operation) { return nil }
        kind = channel
        version = environment.version
        build = environment.build
        operation = sample.operation
        outcome = sample.outcome
        model = sample.model
        switch sample.source {
        case .display: source = "display"
        case .window: source = "window"
        case .audio: source = "audio"
        case nil: source = nil
        }
        format = sample.format
        self.installation = diagnostic ? nil : installation
        audioMinutes =
            !diagnostic && operation == .transcription && outcome == .success
            ? sample.mediaSeconds.map { ($0 + 30) / 60 } : nil
        failure = diagnostic ? sample.failure : nil
        macOS = diagnostic ? environment.macOS : nil
        chip = diagnostic ? environment.chip : nil
        memoryGB = diagnostic ? environment.memoryGB : nil
        peakMB = diagnostic && !operation.systemDiagnostic ? MetricEnvironment.peakMB() : nil
        elapsedMS = diagnostic ? sample.elapsedMS : nil
        mediaSeconds = diagnostic ? sample.mediaSeconds : nil
        sizePercent = diagnostic ? sample.sizePercent : nil
        droppedFrames = diagnostic ? sample.droppedFrames : nil
        self.signal = diagnostic && operation == .crash ? signal : nil
        self.frames = diagnostic && operation.systemDiagnostic && !frames.isEmpty ? Array(frames.prefix(64)) : nil
    }
    func request() throws -> URLRequest {
        var request = URLRequest(url: URL(string: "https://api.zvukopis.ru/v1/mac/events")!)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(self)
        return request
    }
}

@MainActor protocol MetricTransport: AnyObject {
    func send(_ request: URLRequest, completion: @escaping @MainActor @Sendable (Bool) -> Void)
    func cancel()
}

private final class MetricRedirects: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}

/// One ephemeral session per grant. No offline backlog can outlive consent.
@MainActor final class MetricHTTP: MetricTransport {
    private let session: URLSession
    private var pending = 0
    private var resumeAt = Date.distantPast
    init() {
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForRequest = 10
        config.timeoutIntervalForResource = 15
        config.httpMaximumConnectionsPerHost = 2
        config.httpAdditionalHeaders = ["User-Agent": "Zvukopis"]
        session = URLSession(configuration: config, delegate: MetricRedirects(), delegateQueue: nil)
    }
    func send(_ request: URLRequest, completion: @escaping @MainActor @Sendable (Bool) -> Void) {
        guard pending < 24, Date() >= resumeAt else {
            completion(false)
            return
        }
        pending += 1
        session.dataTask(with: request) { [weak self] _, response, _ in
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            Task { @MainActor [weak self] in
                guard let self else { return }
                pending -= 1
                if status == 429 { resumeAt = Date().addingTimeInterval(60) }
                completion(status == 204)
            }
        }.resume()
    }
    func cancel() { session.invalidateAndCancel() }
}
