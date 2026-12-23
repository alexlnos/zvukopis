import AVFoundation
import Observation
import XCTest

@testable import ZvukCore
@testable import Zvukopis

final class MeetingPreviewTests: XCTestCase {
    func testPreviewNeverUsesAnUnapprovedOrHiddenDevice() {
        var plan = MeetingOptions()
        func inputs(_ screen: Bool, _ mic: Bool, compact: Bool = false) -> PreviewInputs {
            PreviewInputs(plan, compact: compact, screenAccess: screen, microphoneAccess: mic)
        }
        XCTAssertNil(inputs(false, false).screen)
        XCTAssertNil(inputs(false, false).microphone)
        XCTAssertNil(inputs(true, true, compact: true).screen)
        XCTAssertNil(inputs(true, true, compact: true).microphone)
        XCTAssertNil(inputs(true, false).microphone)
        XCTAssertNil(inputs(false, true).screen)
        XCTAssertEqual(inputs(false, true).microphone?.needsScreen, false)
        let initial = inputs(true, true)
        plan.title = "Звонок"
        plan.projectID = UUID()
        plan.voices = true
        plan.transcribe = false
        XCTAssertEqual(inputs(true, true), initial)
        plan.microphone = false
        XCTAssertNil(inputs(true, true).microphone)
        XCTAssertEqual(inputs(true, true).screen, initial.screen)
        plan.source = .window
        XCTAssertNil(inputs(true, true).screen)
        plan.window = MeetingWindow(id: 32, owner: 119, label: "Окно")
        XCTAssertEqual(inputs(true, true).screen?.window, plan.window)
        plan.source = .audio
        XCTAssertNil(inputs(true, true).screen?.window)
        XCTAssertEqual(inputs(true, true).screen?.source, .audio)
        plan.systemSound = false
        plan.microphone = true
        XCTAssertNil(inputs(true, true).screen)
        XCTAssertNotNil(inputs(true, true).microphone)
    }

    func testPostProcessingRequiresSoundAndTheInstalledModels() {
        var options = MeetingOptions()
        options.window = MeetingWindow(id: 3, owner: 102, label: "Демо")
        func resolve(_ installed: Set<SpeechModel>, transcribe: Bool = true, voices: Bool = true) -> MeetingOptions
        {
            options.resolved(transcribe: transcribe, voices: voices, installed: installed)
        }
        let both: Set<SpeechModel> = [.gigaAM4, .voices]
        XCTAssertNil(resolve(both).window)
        XCTAssertTrue(resolve(both).voices)
        XCTAssertFalse(resolve(both, transcribe: false).voices)
        XCTAssertFalse(resolve(both, voices: false).voices)
        XCTAssertFalse(resolve([.voices, .silero63]).transcribe)
        XCTAssertTrue(resolve([.gigaAM4]).transcribe)
        XCTAssertFalse(resolve([.gigaAM4]).voices)
        options.source = .window
        options.microphone = false
        options.systemSound = false
        XCTAssertTrue(options.valid)
        XCTAssertEqual(resolve(both).window, options.window)
        XCTAssertFalse(resolve(both).transcribe)
        XCTAssertFalse(resolve(both).voices)
        options.source = .audio
        XCTAssertFalse(resolve(both).valid)
    }

    func testMeterReadsSilenceAndBoundsPeaksWithoutWritingMedia() throws {
        let format = try XCTUnwrap(
            AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48000, channels: 1, interleaved: true))
        let pcm = MeetingPCM()
        for (samples, expected) in [([Float(0), 0], Float(0)), ([0.12, -0.66], 0.66), ([-1.3, 0], 1)] {
            let buffer = try MeetingWriter.sampleBuffer(samples, offset: 0, description: format.formatDescription)
            XCTAssertEqual(try pcm.peak(buffer), expected, accuracy: 0.0001)
        }
    }

    private actor DemoFeed: PreviewFeed {
        private(set) var starts = 0
        private(set) var stops = 0
        var handler: (@Sendable (PreviewSample) -> Void)?
        let entered: XCTestExpectation?
        let wait: AsyncStream<Void>?
        let failure: Bool
        init(entered: XCTestExpectation? = nil, wait: AsyncStream<Void>? = nil, failure: Bool = false) {
            self.entered = entered
            self.wait = wait
            self.failure = failure
        }
        func start(_ input: MeetingOptions, receive: @escaping @Sendable (PreviewSample) -> Void) async throws {
            starts += 1
            handler = receive
            entered?.fulfill()
            if let wait { for await _ in wait {} }
            if failure { throw MeetingAccess.microphone }
        }
        func stop() async { stops += 1 }
        func send(_ level: Float) { handler?(.peak(level)) }
        func send(_ frame: CGImage) { handler?(.image(frame)) }
    }

    @MainActor func testFrameIsClearedImmediatelyOnChangingDisplay() async throws {
        let first = DemoFeed()
        let next = DemoFeed()
        var feeds = [first, next]
        let channel = PreviewChannel { feeds.removeFirst() }
        let image = try XCTUnwrap(
            CGContext(
                data: nil, width: 8, height: 8, bitsPerComponent: 8, bytesPerRow: 32,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)?
                .makeImage())
        await channel.select(MeetingOptions(displayID: 1, microphone: false))?.value
        let received = expectation(description: "First image")
        withObservationTracking {
            _ = channel.image
        } onChange: {
            received.fulfill()
        }
        await first.send(image)
        await fulfillment(of: [received], timeout: 2)
        XCTAssertNotNil(channel.image)
        let changed = channel.select(MeetingOptions(displayID: 2, microphone: false))
        XCTAssertNil(channel.image)
        await changed?.value
        await first.send(image)
        let signal = expectation(description: "New display sample")
        withObservationTracking {
            _ = channel.level
        } onChange: {
            signal.fulfill()
        }
        await next.send(0.16)
        await fulfillment(of: [signal], timeout: 2)
        XCTAssertNil(channel.image)
        await channel.select(nil)?.value
    }

    @MainActor func testLateCallbacksDiscardedAndSelectionsReleasedBeforeRecording() async {
        let first = DemoFeed()
        let next = DemoFeed()
        var feeds = [first, next]
        let channel = PreviewChannel { feeds.removeFirst() }
        let audio = MeetingOptions(source: .audio, systemSound: false)
        await channel.select(audio)?.value
        await channel.select(audio)?.value
        let changed = expectation(description: "Sample received")
        withObservationTracking {
            _ = channel.level
        } onChange: {
            changed.fulfill()
        }
        await first.send(0.25)
        await fulfillment(of: [changed], timeout: 2)
        XCTAssertEqual(channel.level, 0.5)
        XCTAssertEqual(channel.history.last, 0.5)
        await channel.select(MeetingOptions(microphone: false))?.value
        let stopped = await first.stops
        XCTAssertEqual(stopped, 1)
        XCTAssertEqual(channel.level, 0)
        XCTAssertTrue(channel.history.allSatisfy { $0 == 0 })
        await first.send(1)
        let received = expectation(description: "Replacement feed received")
        withObservationTracking {
            _ = channel.level
        } onChange: {
            received.fulfill()
        }
        await next.send(0.36)
        await fulfillment(of: [received], timeout: 2)
        XCTAssertEqual(channel.level, 0.6, accuracy: 0.0001)
        await channel.select(nil)?.value
        let closed = await next.stops
        XCTAssertEqual(closed, 1)
        XCTAssertEqual(channel.level, 0)
        XCTAssertNil(channel.image)
    }

    @MainActor func testCloseDuringStartAndRecoveryFromDeniedAccess() async {
        let (stream, continuation) = AsyncStream<Void>.makeStream()
        let starting = expectation(description: "Preview starting")
        let pending = DemoFeed(entered: starting, wait: stream)
        let denied = DemoFeed(failure: true)
        let retry = DemoFeed()
        var feeds = [pending, denied, retry]
        let channel = PreviewChannel { feeds.removeFirst() }
        let input = MeetingOptions(source: .audio, systemSound: false)
        channel.select(input)
        await fulfillment(of: [starting], timeout: 2)
        let closing = channel.select(nil)
        continuation.finish()
        await closing?.value
        let released = await pending.stops
        XCTAssertEqual(released, 1)
        await channel.select(input)?.value
        XCTAssertEqual(channel.error, MeetingAccess.microphone.errorDescription)
        await channel.select(input, retry: true)?.value
        let stopped = await denied.stops
        XCTAssertEqual(stopped, 1)
        XCTAssertNil(channel.error)
        await channel.select(nil)?.value
        let retries = await retry.starts
        XCTAssertEqual(retries, 1)
    }
}
