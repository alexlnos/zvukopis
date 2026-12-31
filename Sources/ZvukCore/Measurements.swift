import Foundation
import OSLog

/// The only input to monitoring. Do not accept arbitrary strings, paths,
/// recording IDs, error descriptions, provider responses or library objects.
package struct MeasurementSample: Codable, Equatable, Sendable {
    package enum Operation: String, Codable, Sendable {
        case startup, mediaPreparation, modelLoad, recognition, speakers, transcription
        case captureStart, captureSave, recording, modelInstall, updateCheck, updateDownload, updateInstall
        case librarySave, minutes, chat, export, editor, mergePhrases
        case crash, hang, cpuException, diskException

        package var usageEvent: Bool {
            switch self {
            case .startup, .mediaPreparation, .transcription, .speakers, .recording, .modelInstall, .minutes,
                .chat,
                .export, .editor, .mergePhrases:
                true
            default: false
            }
        }
    }
    package enum Outcome: String, Codable, Sendable {
        case success, cancelled, failed
    }
    package enum Failure: String, Codable, Sendable {
        case permission, offline, timeout, diskSpace, missingFile, integrity, invalidMedia, model, engine
        case interrupted, silent, service, authentication, storage, other

        package static func classify(_ error: Error, fallback: Self = .other) -> Self {
            if let network = error as? URLError { return network.code == .timedOut ? .timeout : .offline }
            if let system = error as? CocoaError {
                switch system.code {
                case .fileReadNoPermission, .fileWriteNoPermission: return .permission
                case .fileReadNoSuchFile, .fileNoSuchFile: return .missingFile
                case .fileWriteOutOfSpace: return .diskSpace
                default: break
                }
            }
            if let service = error as? MinutesFailure {
                switch service.action {
                case .key, .login: return .authentication
                case .connection: return .offline
                default: return .service
                }
            }
            return fallback
        }
    }
    package let operation: Operation
    package let outcome: Outcome
    package let failure: Failure?
    package let elapsedMS: Int
    package let mediaSeconds: Int?
    package let model: SpeechModel?
    package let source: MeetingSource?
    package let format: ExportFormat?
    package let sizePercent: Int?
    package let droppedFrames: Int?

    package var speed: Double? {
        guard outcome == .success, let mediaSeconds, mediaSeconds > 0, elapsedMS > 0 else { return nil }
        return Double(mediaSeconds) * 1000 / Double(elapsedMS)
    }

    package init(
        _ operation: Operation, outcome: Outcome = .success, failure: Failure? = nil, elapsedMS: Int = 0,
        mediaSeconds: Double? = nil, model: SpeechModel? = nil, source: MeetingSource? = nil,
        format: ExportFormat? = nil, sizePercent: Int? = nil, droppedFrames: Int? = nil
    ) {
        self.operation = operation
        self.outcome = outcome
        self.failure = outcome == .failed ? (failure ?? .other) : nil
        self.elapsedMS = max(0, elapsedMS)
        self.mediaSeconds = mediaSeconds.flatMap {
            guard $0.isFinite, $0 >= 0, $0 < 1_000_000_000 else { return nil }
            return Int($0.rounded())
        }
        self.model = model
        self.source = source
        self.format = format
        self.sizePercent = sizePercent
        self.droppedFrames = droppedFrames
    }
}

/// A measurement snapshots the consent handler at start. The app verifies
/// that its grant is still current before retaining or delivering a result.
package final class Measurements: @unchecked Sendable {
    package typealias Sink = @Sendable (MeasurementSample) -> Void
    package static let shared = Measurements()
    private let lock = NSLock()
    private var sink: Sink?
    private let signposter = OSSignposter(subsystem: "ru.zvukopis.mac", category: "Operations")
    package init() {}
    package func install(_ sink: Sink?) { lock.withLock { self.sink = sink } }

    package func begin(
        _ operation: MeasurementSample.Operation, model: SpeechModel? = nil, source: MeetingSource? = nil,
        format: ExportFormat? = nil
    ) -> Interval {
        let handler = lock.withLock { sink }
        let state =
            signposter.isEnabled
            ? signposter.beginInterval(
                "Operation", id: signposter.makeSignpostID(), "\(operation.rawValue, privacy: .public)")
            : nil
        return Interval(
            operation: operation, model: model, source: source, format: format, signposter: signposter,
            state: state, handler: handler)
    }
    package struct Interval: Sendable {
        fileprivate let operation: MeasurementSample.Operation
        fileprivate let model: SpeechModel?
        fileprivate let source: MeetingSource?
        fileprivate let format: ExportFormat?
        fileprivate let signposter: OSSignposter
        fileprivate let state: OSSignpostIntervalState?
        fileprivate let handler: Sink?
        private let start = DispatchTime.now().uptimeNanoseconds

        package func end(
            _ outcome: MeasurementSample.Outcome = .success, failure: MeasurementSample.Failure? = nil,
            mediaSeconds: Double? = nil, sizePercent: Int? = nil, droppedFrames: Int? = nil
        ) {
            if let state { signposter.endInterval("Operation", state, "\(outcome.rawValue, privacy: .public)") }
            guard let handler else { return }
            let elapsed = (DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
            handler(
                MeasurementSample(
                    operation, outcome: outcome, failure: failure, elapsedMS: Int(elapsed),
                    mediaSeconds: mediaSeconds, model: model, source: source, format: format,
                    sizePercent: sizePercent, droppedFrames: droppedFrames))
        }
        package func fail(_ error: Error, fallback: MeasurementSample.Failure = .other) {
            if error is CancellationError || Task.isCancelled || (error as? URLError)?.code == .cancelled {
                end(.cancelled)
            } else {
                end(.failed, failure: .classify(error, fallback: fallback))
            }
        }
    }
}
