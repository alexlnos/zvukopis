import Combine
import XCTest
import ZvukCore

@testable import Zvukopis

final class DownloadTests: XCTestCase {
    @MainActor
    func testParallelDownloadsAndTargetedCancellation() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let studio = Studio(storage: Storage(root: root))
        studio.start()
        let (stream, gate) = AsyncStream<Void>.makeStream()
        let (secondStream, secondGate) = AsyncStream<Void>.makeStream()
        defer {
            gate.finish()
            secondGate.finish()
        }
        let running = expectation(description: "Both rows report progress")
        let observation = studio.$downloads.first {
            $0[.voices]?.fraction == 0.24 && $0[.small]?.fraction == 0.75
        }.sink { _ in running.fulfill() }
        defer { observation.cancel() }
        studio.startDownload(.voices) { progress in
            progress(0.24)
            for await _ in stream {}
        }
        studio.startDownload(.small) { progress in
            progress(0.75)
            for await _ in secondStream {}
        }
        let first = try XCTUnwrap(studio.downloads[.voices])
        let second = try XCTUnwrap(studio.downloads[.small])
        studio.startDownload(.voices) { _ in XCTFail("Duplicate installation") }
        XCTAssertEqual(studio.downloads[.voices]?.id, first.id)
        await fulfillment(of: [running], timeout: 3)
        XCTAssertEqual(studio.downloads[.voices]?.fraction, 0.24)
        XCTAssertEqual(studio.downloads[.small]?.fraction, 0.75)
        studio.stopDownload(.voices)
        await first.task.value
        XCTAssertNil(studio.downloads[.voices])
        XCTAssertNil(studio.downloadErrors[.voices])
        XCTAssertFalse(second.task.isCancelled)
        XCTAssertEqual(studio.downloads[.small]?.fraction, 0.75)
        secondGate.finish()
        await second.task.value
        XCTAssertTrue(studio.downloads.isEmpty)
    }

    @MainActor
    func testFailureStaysInOneRowAndShutdownCancelsAll() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let studio = Studio(storage: Storage(root: root))
        studio.start()
        let (stream, gate) = AsyncStream<Void>.makeStream()
        defer { gate.finish() }
        studio.startDownload(.small) { _ in for await _ in stream {} }
        studio.startDownload(.turbo) { _ in throw Issue("Ошибка загрузки") }
        let failure = try XCTUnwrap(studio.downloads[.turbo])
        await failure.task.value
        XCTAssertEqual(studio.downloadErrors[.turbo], "Ошибка загрузки")
        XCTAssertNil(studio.downloadErrors[.small])
        XCTAssertNil(studio.downloads[.turbo])
        let first = try XCTUnwrap(studio.downloads[.small])
        XCTAssertFalse(first.task.isCancelled)
        let (retryStream, retryGate) = AsyncStream<Void>.makeStream()
        defer { retryGate.finish() }
        studio.startDownload(.turbo) { _ in for await _ in retryStream {} }
        let retry = try XCTUnwrap(studio.downloads[.turbo])
        XCTAssertNil(studio.downloadErrors[.turbo])
        studio.finish()
        await first.task.value
        await retry.task.value
        XCTAssertTrue(first.task.isCancelled)
        XCTAssertTrue(retry.task.isCancelled)
        XCTAssertTrue(studio.downloads.isEmpty)
    }

    @MainActor
    func testLateProgressCannotChangeRetryOrReverseNewProgress() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let studio = Studio(storage: Storage(root: root))
        studio.start()
        let (callbacks, recorder) = AsyncStream<@Sendable (Double) -> Void>.makeStream()
        defer { recorder.finish() }
        studio.startDownload(.small) { progress in
            recorder.yield(progress)
            throw Issue("Interrupted")
        }
        let old = try XCTUnwrap(studio.downloads[.small])
        await old.task.value
        var iterator = callbacks.makeAsyncIterator()
        let previousCallback = await iterator.next()
        let (stream, gate) = AsyncStream<Void>.makeStream()
        defer { gate.finish() }
        let started = expectation(description: "Retry has progressed")
        let observation = studio.$downloads.first { $0[.small]?.fraction == 0.4 }.sink { _ in started.fulfill() }
        defer { observation.cancel() }
        studio.startDownload(.small) { progress in
            previousCallback?(0.9)
            progress(0.2)
            progress(0.1)
            progress(0.4)
            for await _ in stream {}
        }
        let retry = try XCTUnwrap(studio.downloads[.small])
        await fulfillment(of: [started], timeout: 3)
        XCTAssertEqual(studio.downloads[.small]?.fraction, 0.4)
        studio.stopDownload(.small)
        await retry.task.value
    }
}
