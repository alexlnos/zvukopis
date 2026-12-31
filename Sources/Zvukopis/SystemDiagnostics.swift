import Foundation
import MetricKit
import ZvukCore

extension MeasurementSample.Operation {
    var systemDiagnostic: Bool {
        switch self {
        case .crash, .hang, .cpuException, .diskException: true
        default: false
        }
    }
}

struct DiagnosticFrame: Encodable, Equatable, Sendable {
    enum Module: String, Encodable, Sendable {
        case app = "Zvukopis"
        case runtime = "CTranscribe"
    }
    let module: Module
    let uuid: UUID
    let offset: Int

    // Keep one attributed call chain, never the whole MetricKit payload.
    // File paths, function strings, messages, register contents and absolute
    // addresses cannot enter this representation.
    static func extract(_ data: Data) -> [Self] {
        typealias Object = [String: Any]
        guard data.count <= 8 * 1024 * 1024,
            let root = try? JSONSerialization.jsonObject(with: data) as? Object,
            let stacks = ((root["callStackTree"] as? Object) ?? root)["callStacks"] as? [Object],
            let stack = stacks.first(where: { $0["threadAttributed"] as? Bool == true }) ?? stacks.first
        else { return [] }
        var result = [Self]()
        var nodes = stack["callStackRootFrames"] as? [Object] ?? []
        while result.count < 64,
            let node = nodes.max(by: {
                ($0["sampleCount"] as? Int ?? 0) < ($1["sampleCount"] as? Int ?? 0)
            })
        {
            if let name = node["binaryName"] as? String,
                let module = Module(rawValue: (name as NSString).lastPathComponent),
                let value = node["binaryUUID"] as? String, let uuid = UUID(uuidString: value),
                let offset = node["offsetIntoBinaryTextSegment"] as? Int, (0...0xFFFF_FFFF).contains(offset)
            {
                result.append(Self(module: module, uuid: uuid, offset: offset))
            }
            nodes = node["subFrames"] as? [Object] ?? []
        }
        return result
    }
}

final class SystemDiagnostics: NSObject, MXMetricManagerSubscriber {
    typealias Receive = @Sendable (MeasurementSample, Int?, [DiagnosticFrame]) -> Void
    private let environment: MetricEnvironment
    private let receive: Receive

    init(environment: MetricEnvironment, receive: @escaping Receive) {
        self.environment = environment
        self.receive = receive
    }
    func start() { MXMetricManager.shared.add(self) }
    func stop() { MXMetricManager.shared.remove(self) }

    func didReceive(_ payloads: [MXDiagnosticPayload]) {
        for payload in payloads {
            for item in payload.crashDiagnostics ?? [] {
                record(item, .crash, item.callStackTree, signal: item.signal?.intValue)
            }
            for item in payload.hangDiagnostics ?? [] {
                record(
                    item, .hang, item.callStackTree, duration: item.hangDuration.converted(to: .milliseconds).value
                )
            }
            for item in payload.cpuExceptionDiagnostics ?? [] {
                record(
                    item, .cpuException, item.callStackTree,
                    duration: item.totalCPUTime.converted(to: .milliseconds).value)
            }
            for item in payload.diskWriteExceptionDiagnostics ?? [] {
                record(item, .diskException, item.callStackTree)
            }
        }
    }
    private func record(
        _ item: MXDiagnostic, _ operation: MeasurementSample.Operation, _ tree: MXCallStackTree,
        duration: Double = 0, signal: Int? = nil
    ) {
        guard item.applicationVersion == environment.version,
            Int(item.metaData.applicationBuildVersion) == environment.build,
            duration.isFinite, (0...2_592_000_000).contains(duration)
        else { return }
        let sample = MeasurementSample(
            operation, outcome: .failed, failure: .interrupted, elapsedMS: Int(duration))
        let safeSignal = signal.flatMap { (1...128).contains($0) ? $0 : nil }
        receive(sample, safeSignal, DiagnosticFrame.extract(tree.jsonRepresentation()))
    }
}
