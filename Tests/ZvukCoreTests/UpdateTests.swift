import Combine
import CryptoKit
import XCTest

@testable import UpdateKit
@testable import ZvukCore
@testable import Zvukopis

private final class ChunkedRelease: URLProtocol {
    private var transfer: Task<Void, Never>?
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let response = HTTPURLResponse(
            url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        // URLSession may coalesce all synchronous URLProtocol writes into one
        // callback. Model a server that sends separate bursts of data.
        transfer = Task {
            for value in 1...4 {
                guard !Task.isCancelled else { return }
                client?.urlProtocol(self, didLoad: Data(repeating: UInt8(value), count: 65536))
                try? await Task.sleep(for: .milliseconds(80))
            }
            if !Task.isCancelled { client?.urlProtocolDidFinishLoading(self) }
        }
    }
    override func stopLoading() { transfer?.cancel() }
}

// Keep the transport alive until the test cancels it, even on a busy test runner.
private final class PendingRelease: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {}
    override func stopLoading() {}
}

private actor DemoFeed: UpdateSource {
    let item: UpdateOffer?
    let saved: UpdateOffer?
    let hold: AsyncStream<Void>?
    let failure: UpdateError?
    private(set) var checks = 0
    private(set) var downloads = 0
    init(
        item: UpdateOffer?, saved: UpdateOffer? = nil, hold: AsyncStream<Void>? = nil, failure: UpdateError? = nil
    ) {
        self.item = item
        self.saved = saved
        self.hold = hold
        self.failure = failure
    }
    func restore() async throws -> UpdateOffer? { saved }
    func latest() async throws -> UpdateOffer? {
        checks += 1
        if let failure { throw failure }
        return item
    }
    func download(_ offer: UpdateOffer, transfer: UpdateTransfer, progress: @escaping UpdateProgress) async throws
    {
        downloads += 1
        progress(60)
        progress(30)
        if let hold { for await _ in hold {} }
        progress(offer.release.size)
    }
}

final class UpdateTests: XCTestCase {
    private let key = Curve25519.Signing.PrivateKey()
    private let sample = Data(repeating: 1, count: 100)
    private func directory() throws -> URL {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appending(
            path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }
    private func defaults() throws -> UserDefaults {
        let name = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        addTeardownBlock { defaults.removePersistentDomain(forName: name) }
        return defaults
    }
    private func installed(_ app: URL, publicKey: Data? = nil) throws -> AppIdentity {
        let contents = app.appending(path: "Contents")
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        let values = [
            "CFBundleIdentifier": "ru.zvukopis.mac", "CFBundleExecutable": "Zvukopis", "CFBundleVersion": "10",
            "CFBundleShortVersionString": "0.2.0", "LSMinimumSystemVersion": "14.0",
            "ZvukopisUpdatePublicKey": (publicKey ?? key.publicKey.rawRepresentation).base64EncodedString(),
        ]
        try PropertyListSerialization.data(fromPropertyList: values, format: .xml, options: 0)
            .write(to: contents.appending(path: "Info.plist"))
        return try AppIdentity(app: app)
    }
    private func release(_ version: String = "0.2.1", build: Int = 11, minimum: String = "14.0") -> Release {
        Release(
            version: version, build: build, minimumSystem: minimum, size: Int64(sample.count),
            sha256: SHA256.hash(data: sample).map { String(format: "%02x", $0) }.joined())
    }
    private func envelope(_ item: Release) throws -> Data {
        let payload = try JSONEncoder().encode(item)
        return try JSONEncoder().encode(["payload": payload, "signature": try key.signature(for: payload)])
    }
    private func demo() throws -> UpdateOffer {
        UpdateOffer(release: release(), envelope: try envelope(release()))
    }
    func testCanonicalStableVersionAndBuildMustBothAdvance() throws {
        XCTAssertTrue(try release("0.10.0").isNewer(than: "0.9.99", build: 9))
        XCTAssertTrue(try release("1.0.0").isNewer(than: "0.99.99", build: 9))
        XCTAssertFalse(try release("0.2.0").isNewer(than: "0.2.0", build: 9))
        XCTAssertFalse(try release("0.2.0").isNewer(than: "0.3.1", build: 9))
        XCTAssertFalse(try release("0.2.1", build: 9).isNewer(than: "0.2.0", build: 9))
        for value in ["0.2", "00.2.0", "v0.2.0", "1.0.0-beta", "1.0.1/other", "2..0", "1.2.0.1", "-1.5.1"] {
            XCTAssertThrowsError(try release(value).isNewer(than: "0.2.0", build: 9))
        }
        XCTAssertThrowsError(try release(minimum: "999.0").requireCompatibleSystem())
        XCTAssertEqual(
            release().archive.absoluteString,
            "https://github.com/alexlnos/zvukopis/releases/download/v0.2.1/Zvukopis-0.2.1-arm64.zip")
    }
    func testRedirectsOnlyUseGitHubHTTPS() {
        XCTAssertTrue(UpdateStore.allowed(Release.feed))
        XCTAssertTrue(UpdateStore.allowed(release().archive))
        XCTAssertTrue(UpdateStore.allowed(URL(string: "https://release-assets.githubusercontent.com/a?b=1")!))
        for link in [
            "https://github.com.invalid/path", "file:///example", "http://github.com", "https://github.com:1234/",
            "https://other@github.com/", "https://github.com@example.org/file",
        ] {
            XCTAssertFalse(UpdateStore.allowed(URL(string: link)!))
        }
    }
    func testSignedMetadataAndCorruptedArchiveAreRejectedBeforeUnpacking() async throws {
        let root = try directory()
        let app = try installed(root.appending(path: "Local.app"))
        let store = UpdateStore(app: app, directory: root)
        let candidate = try demo()
        XCTAssertEqual(try store.offer(candidate.envelope), candidate)
        XCTAssertNil(try store.offer(envelope(release("0.2.0", build: 10))))
        XCTAssertThrowsError(try store.offer(envelope(release("0.2.1-rc1"))))
        XCTAssertThrowsError(try store.offer(Data(count: 16385)))
        XCTAssertThrowsError(
            try Release.verified(
                candidate.envelope, key: Curve25519.Signing.PrivateKey().publicKey.rawRepresentation))
        var changed = try JSONDecoder().decode([String: Data].self, from: candidate.envelope)
        changed["payload"] = try JSONEncoder().encode(release("1.2.3"))
        XCTAssertThrowsError(try store.offer(JSONEncoder().encode(changed)))
        XCTAssertThrowsError(try store.save(candidate, data: Data(repeating: 2, count: sample.count)))
        try store.save(candidate, data: sample)
        let restored = try await store.restore()
        XCTAssertEqual(restored, candidate)
        XCTAssertThrowsError(try store.verifiedArchive(digest: "different"))
        try Data(repeating: 3, count: sample.count).write(to: root.appending(path: "Update.zip"))
        do {
            _ = try await store.restore()
            XCTFail("Changed archive accepted")
        } catch { XCTAssertEqual(error as? UpdateError, .checksum) }
        let empty = try await store.restore()
        XCTAssertNil(empty)
    }
    @MainActor func testAutomaticDownloadProgressAndDecision() async throws {
        let (wait, gate) = AsyncStream<Void>.makeStream()
        defer { gate.finish() }
        let prefs = try defaults()
        let item = try demo()
        let feed = DemoFeed(item: item, hold: wait)
        let updates = AppUpdates(source: feed, defaults: prefs)
        let running = expectation(description: "progress")
        let token = updates.$received.first { $0 == 60 }.sink { _ in running.fulfill() }
        defer { token.cancel() }
        let task = try XCTUnwrap(updates.check(automatically: true))
        XCTAssertNil(updates.check())
        await fulfillment(of: [running], timeout: 3)
        XCTAssertEqual(updates.progress, 0.6, accuracy: 0.001)
        XCTAssertEqual(updates.state, .downloading)
        XCTAssertFalse(updates.prompt)
        updates.togglePause()
        XCTAssertTrue(updates.paused)
        XCTAssertNil(updates.check())
        updates.togglePause()
        XCTAssertFalse(updates.paused)
        gate.finish()
        await task.value
        XCTAssertEqual(updates.state, .ready)
        XCTAssertTrue(updates.prompt)
        XCTAssertEqual(updates.progress, 1)
        updates.later()
        XCTAssertFalse(updates.prompt)
        XCTAssertEqual(updates.state, .ready)
        let reopened = AppUpdates(source: DemoFeed(item: item, saved: item, failure: .network), defaults: prefs)
        await reopened.check(automatically: true, restore: true)?.value
        XCTAssertEqual(reopened.state, .ready)
        XCTAssertFalse(reopened.prompt)
        XCTAssertNotNil(reopened.lastCheck)
    }
    @MainActor func testOptOutCancellationRetryAndCurrentBuild() async throws {
        let (wait, gate) = AsyncStream<Void>.makeStream()
        defer { gate.finish() }
        let prefs = try defaults()
        let feed = DemoFeed(item: try demo(), hold: wait)
        let updates = AppUpdates(source: feed, defaults: prefs)
        let running = expectation(description: "downloading")
        let token = updates.$received.first { $0 == 60 }.sink { _ in running.fulfill() }
        defer { token.cancel() }
        let task = try XCTUnwrap(updates.check(automatically: true))
        await fulfillment(of: [running], timeout: 3)
        updates.togglePause()
        updates.setAutomatic(false)
        XCTAssertFalse(updates.paused)
        await task.value
        XCTAssertTrue(task.isCancelled)
        XCTAssertEqual(updates.state, .stopped)
        XCTAssertFalse(updates.prompt)
        let other = DemoFeed(item: nil)
        let reopened = AppUpdates(source: other, defaults: prefs)
        await reopened.check(automatically: true, restore: true)?.value
        XCTAssertEqual(reopened.state, .idle)
        XCTAssertNil(reopened.check(automatically: true))
        let checks = await other.checks
        XCTAssertEqual(checks, 0)
        await reopened.check()?.value
        XCTAssertEqual(reopened.state, .current)
        let downloads = await other.downloads
        XCTAssertEqual(downloads, 0)
        gate.finish()
        await updates.check()?.value
        XCTAssertEqual(updates.state, .ready)
    }
    @MainActor func testUpdateBlockersAndFeedError() async throws {
        let studio = Studio(storage: Storage(root: try directory()))
        studio.start()
        XCTAssertNil(studio.updateBlocker)
        studio.working = UUID()
        XCTAssertNotNil(studio.updateBlocker)
        studio.working = nil
        var recording = Recording(source: studio.storage.root)
        recording.status = .queued
        studio.library.recordings = [recording]
        XCTAssertNotNil(studio.updateBlocker)
        studio.library.recordings = []
        let approved = MinutesRequest(recording, provider: .codex, masked: true)
        studio.assistantStates[.minutes(recording.id)] = .running(AssistantJob(approved))
        XCTAssertNotNil(studio.updateBlocker)
        studio.assistantStates.removeAll()
        let updates = AppUpdates(source: DemoFeed(item: nil, failure: .signature), defaults: try defaults())
        await updates.check()?.value
        XCTAssertEqual(updates.state, .failed)
        XCTAssertFalse(updates.prompt)
        XCTAssertEqual(updates.error, UpdateError.signature.rawValue)
        studio.finish()
        XCTAssertNotNil(studio.updateBlocker)
    }
    func testTransportReportsIntermediateBytesAndBoundsResponses() async throws {
        let root = try directory()
        let info = try installed(root.appending(path: "Old.app"))
        let store = UpdateStore(app: info, directory: root)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ChunkedRelease.self]
        let (events, sink) = AsyncStream<Int64>.makeStream()
        let result = try await store.fetch(release().archive, limit: 262144, configuration: config) {
            sink.yield($0)
        }
        sink.finish()
        var values: [Int64] = []
        for await event in events { values.append(event) }
        XCTAssertEqual(result.count, 262144)
        XCTAssertGreaterThan(values.count, 1)
        XCTAssertEqual(values.last, 262144)
        XCTAssertTrue(zip(values, values.dropFirst()).allSatisfy { $0 < $1 })
        do {
            _ = try await store.fetch(release().archive, limit: 200000, configuration: config)
            XCTFail("Oversized download accepted")
        } catch { XCTAssertEqual(error as? UpdateError, .checksum) }
    }
    @MainActor func testPauseBeforeTransferRegistrationAndResume() async {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [PendingRelease.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let task = session.dataTask(with: release().archive)
        let control = UpdateTransfer()
        // URLSession publishes the transport state asynchronously on macOS.
        func expectState(_ expected: URLSessionTask.State) async {
            let transition = expectation(description: "URLSession state \(expected.rawValue)")
            let token = task.publisher(for: \.state, options: [.initial, .new])
                .first { $0 == expected }.sink { _ in transition.fulfill() }
            defer { token.cancel() }
            await fulfillment(of: [transition], timeout: 3)
        }
        control.setPaused(true)
        control.start(task)
        XCTAssertEqual(task.state, .suspended)
        control.setPaused(false)
        await expectState(.running)
        control.setPaused(true)
        control.setPaused(true)
        await expectState(.suspended)
        control.setPaused(false)
        await expectState(.running)
    }
    func testSignedReleaseAtomicInstallAndRollbackInIsolatedFolder() async throws {
        guard let path = ProcessInfo.processInfo.environment["ZV_TEST_SIGNED_RELEASE"] else {
            throw XCTSkip("Set ZV_TEST_SIGNED_RELEASE to a packaged, signed release directory")
        }
        let dist = URL(fileURLWithPath: path)
        let current = try AppIdentity(app: dist.appending(path: "Звукопись.app"))
        let envelope = try Data(contentsOf: dist.appending(path: "Zvukopis-update.json"))
        let root = try directory()
        let live = root.appending(path: "Звукопись.app")
        let old = try installed(live, publicKey: current.key)
        let store = UpdateStore(app: old, directory: root.appending(path: "updates"))
        let item = try XCTUnwrap(store.offer(envelope))
        XCTAssertNil(try UpdateStore(app: current, directory: root).offer(envelope))
        let archive = try Data(contentsOf: dist.appending(path: item.release.archive.lastPathComponent))
        try store.save(item, data: archive)
        XCTAssertThrowsError(try Installation.preflight(live))
        let digest = item.release.sha256
        do {
            try await Installation.replace(at: live, store: store, digest: digest) { url in
                XCTAssertEqual((try? AppIdentity(app: url))?.version, current.version)
                return false
            }
            XCTFail("Missing rollback")
        } catch { XCTAssertEqual(error as? UpdateError, .relaunch) }
        XCTAssertEqual(try AppIdentity(app: live).version, old.version)
        try await Installation.replace(at: live, store: store, digest: digest) { _ in true }
        XCTAssertEqual(try AppIdentity(app: live).version, current.version)
        let cached = try await store.restore()
        XCTAssertNil(cached)
        XCTAssertFalse(
            try FileManager.default.contentsOfDirectory(atPath: root.path).contains(where: {
                $0.hasPrefix(".Zvukopis-")
            }))
    }
}
