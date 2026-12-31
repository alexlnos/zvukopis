import XCTest

@testable import ZvukCore
@testable import Zvukopis

final class MonitoringTests: XCTestCase {
    @MainActor private final class Stub: MetricTransport {
        var requests = [URLRequest]()
        var cancelled = false
        var sent: XCTestExpectation?
        var complete: (@MainActor @Sendable (Bool) -> Void)?
        func send(_ request: URLRequest, completion: @escaping @MainActor @Sendable (Bool) -> Void) {
            requests.append(request)
            complete = completion
            sent?.fulfill()
        }
        func cancel() { cancelled = true }
    }
    private func defaults() throws -> UserDefaults {
        let suite = "zv.test.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        return defaults
    }
    private func body(_ request: URLRequest) throws -> [String: Any] {
        let data = try XCTUnwrap(request.httpBody)
        XCTAssertEqual(request.url?.absoluteString, "https://api.zvukopis.ru/v1/mac/events")
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.allHTTPHeaderFields, ["Content-Type": "application/json"])
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    @MainActor func testEnabledByDefaultAndIndependentChoices() async throws {
        let prefs = try defaults()
        let bus = Measurements()
        let diagnostics = Stub()
        let usage = Stub()
        let monitor = Monitoring(defaults: prefs, metrics: bus) { channel in
            channel == .diagnostics ? diagnostics : usage
        }
        diagnostics.sent = expectation(description: "Diagnostics on by default")
        usage.sent = expectation(description: "Usage on by default")
        monitor.start()
        monitor.ready(failed: false)
        await fulfillment(of: [diagnostics.sent!, usage.sent!], timeout: 2)
        XCTAssertEqual(monitor.active, Set(MetricChannel.allCases))
        let first = try body(diagnostics.requests[0])
        XCTAssertNil(first["installation"])
        XCTAssertEqual(first["operation"] as? String, "startup")
        let earlier = bus.begin(.chat)
        monitor.set(.usage, enabled: false)
        monitor.set(.diagnostics, enabled: false)
        earlier.end()
        diagnostics.complete?(true)
        XCTAssertNil(monitor.delivery[.diagnostics])
        XCTAssertTrue(diagnostics.cancelled)
        XCTAssertTrue(usage.cancelled)
        bus.begin(.transcription, model: .gigaAM4).end(mediaSeconds: 121)
        XCTAssertEqual(diagnostics.requests.count, 1)
        XCTAssertEqual(usage.requests.count, 1)
        monitor.stop()
        monitor.start()
        monitor.ready(failed: false)
        XCTAssertTrue(monitor.active.isEmpty)
        XCTAssertNil(prefs.string(forKey: "monitoring.usage.installation.v1"))
        monitor.stop()
    }
    @MainActor func testPersistenceRotationAndRevocationWhileRunning() async throws {
        let prefs = try defaults()
        let bus = Measurements()
        let first = Stub()
        let second = Stub()
        let third = Stub()
        var feeds: [MetricChannel: Stub] = [.diagnostics: Stub(), .usage: first]
        let monitor = Monitoring(defaults: prefs, metrics: bus) { channel in feeds[channel] }
        first.sent = expectation(description: "Usage enabled by default")
        monitor.start()
        monitor.ready(failed: false)
        await fulfillment(of: [first.sent!], timeout: 2)
        monitor.set(.diagnostics, enabled: false)
        let before = try XCTUnwrap(prefs.string(forKey: "monitoring.usage.installation.v1"))
        XCTAssertNotNil(try body(first.requests[0])["installation"] as? String)
        monitor.stop()
        feeds = [.diagnostics: Stub(), .usage: second]
        monitor.start()
        monitor.ready(failed: false)
        XCTAssertEqual(prefs.string(forKey: "monitoring.usage.installation.v1"), before)
        XCTAssertEqual(monitor.active, [.usage])
        let inProgress = bus.begin(.recording)
        monitor.set(.usage, enabled: false)
        inProgress.end()
        XCTAssertTrue(second.requests.isEmpty)
        feeds[.usage] = third
        third.sent = expectation(description: "New installation after revocation")
        third.sent?.expectedFulfillmentCount = 2
        monitor.set(.usage, enabled: true)
        bus.begin(.transcription, model: .gigaAM4).end(mediaSeconds: 121)
        bus.begin(.export, format: .vtt).end()
        await fulfillment(of: [third.sent!], timeout: 2)
        XCTAssertEqual(third.requests.count, 2)
        let minuteEvent = try XCTUnwrap(third.requests.first)
        let formatEvent = try XCTUnwrap(third.requests.last)
        XCTAssertEqual(try body(minuteEvent)["audioMinutes"] as? Int, 2)
        let next = try body(formatEvent)
        XCTAssertNotEqual(next["installation"] as? String, before)
        XCTAssertEqual(next["format"] as? String, "vtt")
        for key in ["mediaSeconds", "elapsedMS", "macOS", "chip", "memoryGB", "peakMB", "frames", "failure"] {
            XCTAssertNil(next[key])
        }
        monitor.set(.usage, enabled: false)
        monitor.stop()
        monitor.start()
        XCTAssertTrue(monitor.active.isEmpty)
        monitor.stop()
    }
    @MainActor func testErrorsCannotLeakTextCredentialsOrFiles() async throws {
        let recorder = Stub()
        let bus = Measurements()
        let monitor = Monitoring(defaults: try defaults(), metrics: bus) { _ in recorder }
        monitor.start()
        monitor.set(.usage, enabled: false)
        let safeEvents = expectation(description: "Safe failures")
        safeEvents.expectedFulfillmentCount = 3
        recorder.sent = safeEvents
        let secret = "private meeting name /Users/fictional/sample.mp4 Bearer SAMPLE_SECRET"
        bus.begin(.minutes).fail(MinutesFailure(secret, secret, .key, code: secret))
        bus.begin(.recording, source: .window).fail(Issue(secret))
        bus.begin(.modelInstall, model: .voices).fail(CancellationError())
        await fulfillment(of: [safeEvents], timeout: 2)
        let events = try recorder.requests.map(body)
        XCTAssertEqual(Set(events.compactMap { $0["failure"] as? String }), ["authentication", "other"])
        XCTAssertEqual(events.filter { $0["outcome"] as? String == "cancelled" }.count, 1)
        for request in recorder.requests {
            let text = String(decoding: try XCTUnwrap(request.httpBody), as: UTF8.self)
            for marker in ["private meeting", "SAMPLE_SECRET", "fictional", "sample.mp4", "Bearer"] {
                XCTAssertFalse(text.contains(marker))
            }
        }
        monitor.stop()
    }

    func testMetricKitDropsUnrelatedImagesAndAbsoluteAddresses() throws {
        let uuid = UUID()
        let leaf: [String: Any] = [
            "binaryName": "/Users/hidden/Zvukopis", "offsetIntoBinaryTextSegment": 18432,
            "address": 999999, "binaryUUID": uuid.uuidString, "message": "sensitive",
        ]
        let root: [String: Any] = [
            "binaryName": "system", "offsetIntoBinaryTextSegment": 32, "binaryUUID": UUID().uuidString,
            "subFrames": [leaf],
        ]
        let json: [String: Any] = ["callStacks": [["threadAttributed": true, "callStackRootFrames": [root]]]]
        let frames = DiagnosticFrame.extract(try JSONSerialization.data(withJSONObject: json))
        XCTAssertEqual(frames, [DiagnosticFrame(module: .app, uuid: uuid, offset: 18432)])
        XCTAssertEqual(DiagnosticFrame.extract(Data("invalid".utf8)), [])
        let sample = MeasurementSample(.crash, outcome: .failed, failure: .interrupted)
        let packet = try XCTUnwrap(
            MetricPacket(
                sample, channel: .diagnostics, environment: MetricEnvironment(), installation: UUID(), signal: 11,
                frames: frames))
        let text = String(decoding: try JSONEncoder().encode(packet), as: UTF8.self)
        for key in ["sensitive", "hidden", "999999", "address", "installation", "/Users/"] {
            XCTAssertFalse(text.contains(key))
        }
        XCTAssertEqual(packet.signal, 11)
        XCTAssertNil(
            MetricPacket(
                sample, channel: .usage, environment: MetricEnvironment(), installation: UUID(), frames: frames))
    }
    func testTimingAndOptInFieldBounds() {
        XCTAssertEqual(MeasurementSample(.recognition, elapsedMS: 3000, mediaSeconds: 30).speed, 10)
        XCTAssertNil(MeasurementSample(.recognition, mediaSeconds: .infinity).mediaSeconds)
        XCTAssertNil(MeasurementSample(.recognition, elapsedMS: 0, mediaSeconds: 3).speed)
        XCTAssertNil(MeasurementSample(.recognition, outcome: .failed, elapsedMS: 1, mediaSeconds: 3).speed)
        XCTAssertNil(
            MetricPacket(MeasurementSample(.editor), channel: .diagnostics, environment: MetricEnvironment()))
        XCTAssertNil(MetricPacket(MeasurementSample(.editor), channel: .usage, environment: MetricEnvironment()))
    }
}
