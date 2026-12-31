import Combine
import Foundation
import ZvukCore

/// Both channels default to enabled. A user's explicit disable survives
/// relaunch. Network grants and sessions remain separate, without a disk queue.
@MainActor final class Monitoring: ObservableObject {
    static let shared: Monitoring = {
        #if DEBUG
            return Monitoring(defaults: nil, metrics: .shared, systemReports: false, transport: { _ in nil })
        #else
            guard Bundle.main.bundleIdentifier == "ru.zvukopis.mac" else {
                return Monitoring(defaults: nil, metrics: .shared, systemReports: false, transport: { _ in nil })
            }
            return Monitoring(
                defaults: .standard, metrics: .shared, systemReports: true, transport: { _ in MetricHTTP() })
        #endif
    }()

    enum Delivery { case sending, accepted, failed }
    @Published private(set) var active = Set<MetricChannel>()
    @Published private(set) var delivery = [MetricChannel: Delivery]()

    private let defaults: UserDefaults?
    private let metrics: Measurements
    private let environment: MetricEnvironment
    private let makeTransport: (MetricChannel) -> MetricTransport?
    private let systemReports: Bool
    private var grants = [MetricChannel: UUID]()
    private var sessions = [MetricChannel: MetricTransport]()
    private var subscriber: SystemDiagnostics?
    private var installation: UUID?
    private var started = false
    private var startup: Measurements.Interval?
    private static let disabledKey = "monitoring.disabled.v1"
    private static let installationKey = "monitoring.usage.installation.v1"

    init(
        defaults: UserDefaults?, metrics: Measurements, environment: MetricEnvironment = MetricEnvironment(),
        systemReports: Bool = false, transport: @escaping (MetricChannel) -> MetricTransport?
    ) {
        self.defaults = defaults
        self.metrics = metrics
        self.environment = environment
        self.systemReports = systemReports
        self.makeTransport = transport
    }

    func start() {
        guard !started else { return }
        started = true
        let disabled = Set(
            (defaults?.stringArray(forKey: Self.disabledKey) ?? []).compactMap(MetricChannel.init(rawValue:)))
        for channel in MetricChannel.allCases where !disabled.contains(channel) { set(channel, enabled: true) }
        installSink()
        startup = metrics.begin(.startup)
    }
    func ready(failed: Bool) {
        startup?.end(failed ? .failed : .success, failure: .storage)
        startup = nil
    }
    func stop() {
        metrics.install(nil)
        grants.removeAll()
        subscriber?.stop()
        subscriber = nil
        for session in sessions.values { session.cancel() }
        sessions.removeAll()
        active.removeAll()
        delivery.removeAll()
        installation = nil
        started = false
    }
    func set(_ channel: MetricChannel, enabled: Bool) {
        guard enabled != active.contains(channel) else { return }
        if enabled {
            let grant = UUID()
            grants[channel] = grant
            sessions[channel] = makeTransport(channel)
            active.insert(channel)
            switch channel {
            case .usage:
                let id = UUID(uuidString: defaults?.string(forKey: Self.installationKey) ?? "") ?? UUID()
                defaults?.set(id.uuidString, forKey: Self.installationKey)
                installation = id
            case .diagnostics:
                if systemReports {
                    subscriber = SystemDiagnostics(environment: environment) {
                        [weak self] sample, signal, frames in
                        Task { @MainActor [weak self] in
                            self?.receive(
                                sample, channel: .diagnostics, grant: grant, signal: signal, frames: frames)
                        }
                    }
                    subscriber?.start()
                }
            }
        } else {
            grants[channel] = nil
            sessions.removeValue(forKey: channel)?.cancel()
            active.remove(channel)
            delivery[channel] = nil
            switch channel {
            case .diagnostics:
                subscriber?.stop()
                subscriber = nil
            case .usage:
                defaults?.removeObject(forKey: Self.installationKey)
                installation = nil
            }
        }
        var disabled = Set(
            (defaults?.stringArray(forKey: Self.disabledKey) ?? []).compactMap(MetricChannel.init(rawValue:)))
        if enabled { disabled.remove(channel) } else { disabled.insert(channel) }
        defaults?.set(disabled.map(\.rawValue).sorted(), forKey: Self.disabledKey)
        installSink()
    }
    private func installSink() {
        // Installation may follow enabling another channel. Read the complete
        // grant snapshot only after both default channels have been enabled.
        let permitted = grants
        if permitted.isEmpty {
            metrics.install(nil)
            return
        }
        metrics.install { [weak self] sample in
            Task { @MainActor [weak self] in
                for (scope, grant) in permitted {
                    self?.receive(sample, channel: scope, grant: grant)
                }
            }
        }
    }
    private func receive(
        _ sample: MeasurementSample, channel: MetricChannel, grant: UUID,
        signal: Int? = nil, frames: [DiagnosticFrame] = []
    ) {
        guard grants[channel] == grant,
            let packet = MetricPacket(
                sample, channel: channel, environment: environment, installation: installation,
                signal: signal, frames: frames)
        else { return }
        guard let session = sessions[channel], let request = try? packet.request() else { return }
        delivery[channel] = .sending
        session.send(request) { [weak self] success in
            guard let self, grants[channel] == grant else { return }
            delivery[channel] = success ? .accepted : .failed
        }
    }
}
