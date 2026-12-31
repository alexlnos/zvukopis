import AVFoundation
import Combine
import XCTest

@testable import ZvukCore
@testable import Zvukopis

final class MeetingTests: XCTestCase {
    private final class DemoSession: MeetingEngine {
        var startCount = 0
        var stopped = 0
        var paused = false
        var mic = true
        var denied = false
        var silent = false
        func start(_ options: MeetingOptions, url: URL) async throws {
            startCount += 1
            guard !denied else { throw MeetingAccess.microphone }
            let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
                .deletingLastPathComponent().deletingLastPathComponent().appending(path: "Fixtures/meeting.mp3")
            let raw = url.deletingLastPathComponent().appending(path: "fixture.raw")
            defer { try? FileManager.default.removeItem(at: raw) }
            _ = try await Media.prepare(fixture, destination: url.deletingLastPathComponent(), raw: raw) { _, _ in
            }
        }
        func microphone(_ enabled: Bool) async throws { mic = enabled }
        func pause(_ paused: Bool) { self.paused = paused }
        func stop() async throws -> Data {
            stopped += 1
            return Data(repeating: silent ? 0 : 60, count: 200)
        }
    }

    func testRecordingChoicesAndPermissions() {
        var options = MeetingOptions()
        XCTAssertTrue(options.valid && options.hasSound && options.needsScreen)
        options.source = .window
        XCTAssertFalse(options.valid)
        options.source = .audio
        XCTAssertTrue(options.needsScreen)
        options.systemSound = false
        XCTAssertFalse(options.needsScreen)
        options.microphone = false
        XCTAssertFalse(options.valid)
    }

    func testLostMicrophoneNeverReopensMutedOrStaleInput() {
        let original = UUID()
        var route = MeetingMicrophoneRoute.active(original)
        XCTAssertTrue(route.lost(original, device: "headset"))
        XCTAssertFalse(route.lost(original, device: "headset"))
        XCTAssertFalse(route.allows(original, replacement: "headset"))
        XCTAssertTrue(route.allows(original, replacement: "built-in"))
        route = .muted
        XCTAssertFalse(route.allows(original, replacement: "built-in"))
        XCTAssertFalse(route.lost(original, device: "headset"))
        let next = UUID()
        route = .active(next)
        XCTAssertFalse(route.lost(original, device: "headset"))
        XCTAssertTrue(route.lost(next, device: "built-in"))
        XCTAssertFalse(route.allows(original, replacement: "headset"))
    }

    @MainActor func testDiskWarningAndCriticalStopWhilePaused() async throws {
        let storage = try store()
        let studio = Studio(storage: storage)
        studio.start()
        defer { studio.finish() }
        let engine = DemoSession()
        var free: Int64? = MeetingDiskSpace.reserve - 1
        let recorder = MeetingRecorder(studio: studio, capacity: { _ in free })
        let plan = MeetingOptions(source: .audio, transcribe: false)
        await recorder.start(plan, using: engine)
        XCTAssertEqual(engine.startCount, 0)
        XCTAssertTrue(storage.pendingMeetings().isEmpty)
        free = MeetingDiskSpace.warning
        await recorder.start(plan, using: engine)
        XCTAssertEqual(engine.startCount, 1)
        XCTAssertNil(recorder.diskWarning)
        free = MeetingDiskSpace.warning - 1
        recorder.checkDiskSpace()
        XCTAssertNotNil(recorder.diskWarning)
        free = nil
        recorder.checkDiskSpace()
        XCTAssertNotNil(recorder.diskWarning)
        free = MeetingDiskSpace.warning
        recorder.checkDiskSpace()
        XCTAssertNil(recorder.diskWarning)
        recorder.togglePause()
        free = MeetingDiskSpace.reserve
        recorder.checkDiskSpace()
        XCTAssertEqual(recorder.state, .paused)
        XCTAssertNotNil(recorder.diskWarning)
        free = MeetingDiskSpace.reserve - 1
        recorder.checkDiskSpace()
        XCTAssertEqual(recorder.state, .saving)
        let task = try XCTUnwrap(recorder.stop())
        let success = await task.value
        XCTAssertTrue(success)
        XCTAssertNil(recorder.diskWarning)
        XCTAssertEqual(engine.stopped, 1)
        XCTAssertEqual(try storage.load().recordings.count, 1)
        XCTAssertTrue(storage.pendingMeetings().isEmpty)
    }
    @MainActor func testPermissionsAndDoubleStartDoNotCreateExtraRecordings() async throws {
        let storage = try store()
        let studio = Studio(storage: storage)
        studio.start()
        let plan = MeetingOptions(source: .audio, systemSound: false)
        let denied = DemoSession()
        denied.denied = true
        await studio.recorder.start(plan, using: denied)
        XCTAssertEqual(studio.recorder.state, .idle)
        XCTAssertEqual(studio.recorder.access, .microphone)
        XCTAssertTrue(studio.library.recordings.isEmpty)
        XCTAssertTrue(storage.pendingMeetings().isEmpty)
        let engine = DemoSession()
        engine.silent = true
        await studio.recorder.start(plan, using: engine)
        await studio.recorder.start(plan, using: engine)
        XCTAssertEqual(engine.startCount, 1)
        let task = try XCTUnwrap(studio.recorder.stop())
        _ = studio.recorder.stop()
        let saved = await task.value
        XCTAssertTrue(saved)
        XCTAssertEqual(engine.stopped, 1)
        XCTAssertEqual(studio.library.recordings.count, 1)
        XCTAssertTrue(studio.recorder.problem?.contains("Звука нет") == true)
        XCTAssertEqual(studio.library.recordings.first?.status, .ready)
        studio.finish()
    }
    @MainActor func testControlsAndSavedMeetingWithASROff() async throws {
        let storage = try store()
        let studio = Studio(storage: storage)
        studio.start()
        let suite = UUID().uuidString
        let preferences = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { preferences.removePersistentDomain(forName: suite) }
        let recorder = MeetingRecorder(studio: studio, defaults: preferences)
        XCTAssertTrue(recorder.overlay)
        recorder.overlay = false
        XCTAssertFalse(MeetingRecorder(studio: studio, defaults: preferences).overlay)
        let project = Project(name: "Студия", color: 0)
        studio.library.projects.append(project)
        let engine = DemoSession()
        var options = MeetingOptions(source: .audio, title: " Демо ", projectID: project.id, transcribe: false)
        options.voices = false
        studio.sheet = .meeting
        await recorder.start(options, using: engine)
        XCTAssertNil(studio.sheet)
        XCTAssertEqual(recorder.state, .recording)
        recorder.togglePause()
        XCTAssertTrue(engine.paused)
        XCTAssertEqual(recorder.state, .paused)
        studio.show(.models)
        recorder.togglePause()
        XCTAssertFalse(engine.paused)
        let muted = expectation(description: "mic stopped")
        let sub = recorder.$microphone.first { !$0 }.sink { _ in muted.fulfill() }
        defer { sub.cancel() }
        recorder.toggleMic()
        await fulfillment(of: [muted], timeout: 3)
        XCTAssertFalse(engine.mic)
        let task = try XCTUnwrap(recorder.stop())
        let success = await task.value
        XCTAssertTrue(success)
        XCTAssertEqual(studio.destination, .models)
        XCTAssertEqual(recorder.state, .idle)
        XCTAssertTrue(storage.pendingMeetings().isEmpty)
        let file = try XCTUnwrap(storage.load().recordings.first)
        XCTAssertEqual(file.id, recorder.lastSaved)
        XCTAssertEqual(file.title, "Демо")
        XCTAssertEqual(file.projectID, project.id)
        XCTAssertTrue(file.canTranscribeCapture)
        XCTAssertTrue(file.transcript.phrases.isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.source.path))
        studio.open(file)
        XCTAssertEqual(studio.destination, .recording(file.id))
        studio.delete(file)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.source.path))
        studio.finish()
    }
    @MainActor func testUnindexedCaptureIsRecoveredExactlyOnce() async throws {
        let storage = try store()
        let item = try draft(storage, .audio)
        try await DemoSession().start(MeetingOptions(source: .audio), url: item.source)
        storage.acknowledgeMeeting(item.id)
        XCTAssertEqual(storage.pendingMeetings().map(\.id), [item.id])
        let backup = storage.folder(item.id).appending(path: "interrupted.mp4")
        try FileManager.default.moveItem(at: item.source, to: backup)
        let studio = Studio(storage: storage)
        studio.start()
        await studio.recoverMeetings()
        await studio.recoverMeetings()
        XCTAssertEqual(try storage.load().recordings.map(\.id), [item.id])
        XCTAssertTrue(storage.pendingMeetings().isEmpty)
        XCTAssertTrue(studio.recording(item.id)?.canTranscribeCapture == true)
        XCTAssertTrue(FileManager.default.fileExists(atPath: item.source.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: backup.path))
        XCTAssertNil(studio.error)
        studio.finish()
    }
    @MainActor func testQueuedCaptureUsesSingleFileForRecognition() async throws {
        let storage = try store()
        guard let model = SpeechModel.gigaAM.discovered() else { throw XCTSkip("GigaAM Q8 не установлена") }
        try await SpeechModel.gigaAM.install(in: storage, from: model) { _ in }
        let studio = Studio(storage: storage)
        studio.start()
        await studio.recorder.start(MeetingOptions(source: .audio), using: DemoSession())
        let task = try XCTUnwrap(studio.recorder.stop())
        let saved = await task.value
        XCTAssertTrue(saved)
        let initial = try XCTUnwrap(studio.library.recordings.first)
        let file = try XCTUnwrap(storage.copy(initial))
        let identity = try FileIdentity(file)
        XCTAssertEqual(initial.id, studio.working)
        let finished = expectation(description: "Локальная расшифровка завершена")
        let observation = studio.$working.first { $0 == nil }.sink { _ in finished.fulfill() }
        defer { observation.cancel() }
        await fulfillment(of: [finished], timeout: 90)
        let result = try XCTUnwrap(storage.load().recordings.first)
        XCTAssertEqual(result.status, .ready)
        XCTAssertFalse(result.transcript.phrases.isEmpty)
        XCTAssertFalse(result.canTranscribeCapture)
        XCTAssertNil(result.minutes)
        XCTAssertEqual(try FileIdentity(file), identity)
        XCTAssertEqual(try checksum(file), result.media?.copyDigest)
        XCTAssertEqual(
            try FileManager.default.contentsOfDirectory(atPath: storage.folder(result.id).path).sorted(),
            ["media.mp4", "wave.bin"])
        studio.finish()
    }
    func testStaticSlideAndSilentAudioKeepVideoDuration() async throws {
        let storage = try store()
        let item = try draft(storage, .display)
        let size = MeetingSize(width: 640, height: 360)
        let writer = try MeetingWriter(url: item.source, size: size, start: 0)
        try writer.video(image(size), at: 0)
        for i in 1...120 {
            _ = try writer.tick(at: Double(i) / 10)
            try await Task.sleep(for: .milliseconds(6))
        }
        let wave = try await writer.finish(at: 12)
        XCTAssertFalse(wave.contains { $0 != 0 })
        let saved = try await storage.inspectMeeting(item)
        XCTAssertEqual(saved.media?.duration ?? 0, 12, accuracy: 0.08)
        let video = try await AVURLAsset(url: item.source).loadTracks(withMediaType: .video)
        let track = try XCTUnwrap(video.first)
        let duration = try await track.load(.timeRange).duration.seconds
        XCTAssertEqual(duration, 12, accuracy: 0.12)
    }
    func testResamplingAudioDeviceToMono() throws {
        let format = try XCTUnwrap(
            AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 44100, channels: 1, interleaved: true))
        let input = try MeetingWriter.sampleBuffer(
            [Float](repeating: 0.2, count: 4410), offset: 0, description: format.formatDescription)
        let output = try MeetingPCM().read(input)
        XCTAssertEqual(output.format.sampleRate, 48000)
        XCTAssertEqual(output.format.channelCount, 1)
        XCTAssertEqual(Double(output.frameLength), 4800, accuracy: 42)
        XCTAssertEqual(output.floatChannelData?[0][500] ?? 0, 0.2, accuracy: 0.01)
    }
    func testSystemStereoBuffersAndBluetoothMic() throws {
        for (rate, channels, length) in [(48000.0, 2, 480), (16000.0, 1, 320), (44100.0, 2, 512)] {
            let format = try XCTUnwrap(
                AVAudioFormat(standardFormatWithSampleRate: rate, channels: AVAudioChannelCount(channels)))
            let input = try XCTUnwrap(
                AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(length)))
            input.frameLength = input.frameCapacity
            for channel in 0..<channels {
                for i in 0..<length { input.floatChannelData?[channel][i] = 0.25 }
            }
            let reader = MeetingPCM()
            var count = 0
            for _ in 0..<50 {
                var sample: CMSampleBuffer?
                var timing = CMSampleTimingInfo(
                    duration: CMTime(value: 1, timescale: Int32(rate)), presentationTimeStamp: .zero,
                    decodeTimeStamp: .invalid)
                XCTAssertEqual(
                    CMSampleBufferCreate(
                        allocator: kCFAllocatorDefault, dataBuffer: nil, dataReady: false,
                        makeDataReadyCallback: nil, refcon: nil, formatDescription: format.formatDescription,
                        sampleCount: length, sampleTimingEntryCount: 1, sampleTimingArray: &timing,
                        sampleSizeEntryCount: 0, sampleSizeArray: nil, sampleBufferOut: &sample), noErr)
                let buffer = try XCTUnwrap(sample)
                XCTAssertEqual(
                    CMSampleBufferSetDataBufferFromAudioBufferList(
                        buffer, blockBufferAllocator: kCFAllocatorDefault,
                        blockBufferMemoryAllocator: kCFAllocatorDefault, flags: 0,
                        bufferList: input.audioBufferList), noErr)
                XCTAssertEqual(CMSampleBufferSetDataReady(buffer), noErr)
                let output = try reader.read(buffer)
                count += Int(output.frameLength)
                XCTAssertEqual(output.format.channelCount, 1)
                XCTAssertEqual(output.floatChannelData?[0][200] ?? 0, 0.25, accuracy: 0.02)
            }
            XCTAssertEqual(Double(count), Double(50 * length) * 48000 / rate, accuracy: 60)
        }
    }
    private func store() throws -> Storage {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let storage = Storage(root: root)
        _ = try storage.load()
        return storage
    }
    private func draft(_ storage: Storage, _ kind: MeetingSource) throws -> Recording {
        var record = Recording(source: storage.root)
        record.title = "Обсуждение"
        record.capture = kind
        return try storage.beginMeeting(record)
    }
    private func image(_ size: MeetingSize) throws -> CVPixelBuffer {
        var buffer: CVPixelBuffer?
        XCTAssertEqual(
            CVPixelBufferCreate(
                kCFAllocatorDefault, size.width, size.height, kCVPixelFormatType_32BGRA,
                [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &buffer), kCVReturnSuccess)
        let frame = try XCTUnwrap(buffer)
        CVPixelBufferLockBaseAddress(frame, [])
        memset(CVPixelBufferGetBaseAddress(frame), 142, CVPixelBufferGetBytesPerRow(frame) * size.height)
        CVPixelBufferUnlockBaseAddress(frame, [])
        return frame
    }
    private func tone(_ hz: Double, _ offset: Int) throws -> CMSampleBuffer {
        let format = try XCTUnwrap(
            AVAudioFormat(
                commonFormat: .pcmFormatFloat32, sampleRate: 48_000,
                channels: 1, interleaved: true))
        let samples = (0..<960).map { Float(0.25 * sin(2 * .pi * hz * Double(offset + $0) / 48000)) }
        return try MeetingWriter.sampleBuffer(samples, offset: offset, description: format.formatDescription)
    }
    func testAudioClocksAndDelayedBuffers() {
        var time = MeetingClock(anchor: 20)
        time.setPaused(true, at: 21.5)
        XCTAssertNil(time.position(22))
        XCTAssertEqual(time.elapsed(120), 1.5)
        time.setPaused(false, at: 121.5)
        XCTAssertNil(time.position(121))
        XCTAssertEqual(time.position(122), 2)
        var mixer = MeetingMixer()
        [Float(0.2), 0.5, 0.5, 0.6].withUnsafeBufferPointer { mixer.add($0, at: 1) }
        [Float(0.25), 1].withUnsafeBufferPointer { mixer.add($0, at: 2) }
        mixer.truncate(at: 4)
        XCTAssertEqual(mixer.take(6), [0, 0.2, 0.75, 1, 0, 0])
        [Float(0.1), 0.3, 0.7].withUnsafeBufferPointer { mixer.add($0, at: 4) }
        XCTAssertEqual(mixer.take(2), [0.7, 0])
    }
    func testCaptureBounds() {
        let large = MeetingSize(width: 3840, height: 2160)
        XCTAssertEqual(large.width, 1920)
        XCTAssertEqual(large.height, 1080)
        let window = MeetingSize(width: 831, height: 603)
        XCTAssertEqual(window.width, 830)
        XCTAssertEqual(window.height, 602)
        let tall = MeetingSize(width: 1440, height: 2560)
        XCTAssertEqual(tall.height, 1080)
        XCTAssertEqual(tall.width % 2, 0)
    }
    func testVideoMixAndPauseAreOnePlayableFile() async throws {
        let storage = try store()
        let item = try draft(storage, .window)
        let size = MeetingSize(width: 360, height: 220)
        let writer = try MeetingWriter(url: item.source, size: size, start: 23)
        let pixel = try image(size)
        for block in 0..<150 {
            let host = 23 + Double(block) * 0.02
            if block == 50 { writer.setPaused(true, at: host) }
            if block == 100 { writer.setPaused(false, at: host) }
            if block % 5 == 0 { try writer.video(pixel, at: host) }
            try writer.audio(tone(440, block * 960), microphone: false, at: host)
            if block < 100 { try writer.audio(tone(880, block * 960), microphone: true, at: host) }
            _ = try writer.tick(at: host)
            if block % 10 == 0 { try await Task.sleep(for: .milliseconds(10)) }
        }
        let wave = try await writer.finish(at: 26)
        XCTAssertEqual(wave.count, 100)
        XCTAssertGreaterThan(wave[10], wave[75])
        let record = try await storage.inspectMeeting(item)
        let media = try XCTUnwrap(record.media)
        XCTAssertEqual(media.duration, 2, accuracy: 0.08)
        XCTAssertTrue(media.video)
        XCTAssertTrue(media.standardMP4 == true)
        XCTAssertEqual(record.source, storage.copy(record))
        XCTAssertThrowsError(try Media.validateForTrash(record, storage: storage))
        let raw = storage.root.appending(path: "sample.f32le")
        try await Media.extract(record.source, into: raw)
        let samples = try Data(contentsOf: raw).withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
        XCTAssertGreaterThan(samples.count, 30500)
        guard samples.count > 30500 else { return }
        func amplitude(_ hz: Double, start: Int) -> Double {
            var sine = 0.0
            var cosine = 0.0
            for i in start..<(start + 8000) {
                let f = Double(samples[i])
                let phase = Double(i) * 2 * Double.pi * hz / 16000
                sine += f * sin(phase)
                cosine += f * cos(phase)
            }
            return hypot(sine, cosine) / 4000
        }
        XCTAssertGreaterThan(amplitude(440, start: 4000), 0.15)
        XCTAssertGreaterThan(amplitude(880, start: 4000), 0.15)
        XCTAssertGreaterThan(amplitude(440, start: 20000), 0.15)
        XCTAssertLessThan(amplitude(880, start: 20000), 0.02)
    }
    func testAudioOnlyFileRecoveryAndNoDuplicate() async throws {
        let storage = try store()
        let item = try draft(storage, .audio)
        let writer = try MeetingWriter(url: item.source, size: nil, start: 0)
        for i in 0..<300 {
            let t = Double(i) * 0.02
            try writer.audio(tone(660, i * 960), microphone: true, at: t)
            _ = try writer.tick(at: t)
            if i % 12 == 0 { try await Task.sleep(for: .milliseconds(6)) }
        }
        _ = try await writer.finish(at: 6)
        let pending = try XCTUnwrap(storage.pendingMeetings().first)
        let record = try await storage.inspectMeeting(pending)
        XCTAssertTrue(record.canTranscribeCapture)
        XCTAssertEqual(record.media?.video, false)
        XCTAssertEqual(record.media?.duration ?? 0, 6, accuracy: 0.08)
        XCTAssertThrowsError(try storage.beginMeeting(item))
        storage.forgetMeetingMarker(record.id)
        XCTAssertTrue(storage.pendingMeetings().isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: item.source.path))
    }

    // Snapshot bytes available before finishWriting, as after an abrupt exit.
    @MainActor func testInterruptedMeetingRecoversWrittenFragments() async throws {
        let storage = try store()
        for source in [MeetingSource.audio, .display] {
            let item = try draft(storage, source)
            let size = MeetingSize(width: 320, height: 180)
            let pixel = try image(size)
            let original = storage.root.appending(path: "test-\(item.id)")
            try FileManager.default.createDirectory(at: original, withIntermediateDirectories: true)
            let url = original.appending(path: "media.mp4")
            let writer = try MeetingWriter(url: url, size: source == .audio ? nil : size, start: 0)
            defer { writer.cancel() }
            for i in 0..<140 {
                let t = Double(i) / 10
                if source != .audio { try writer.video(pixel, at: t) }
                try writer.audio(tone(440, i * 4800), microphone: false, at: t)
                _ = try writer.tick(at: t)
                try await Task.sleep(for: .milliseconds(6))
            }
            let wave = original.appending(path: "wave.bin")
            try FileManager.default.copyItem(at: wave, to: storage.wave(item.id))
            // Simulate a torn final fragment, leaving the previous ones intact.
            try Data(contentsOf: url).dropLast(5000).write(to: item.source)
            let recovered = try await storage.recoverMeeting(item)
            let media = try XCTUnwrap(recovered.media)
            XCTAssertEqual(media.video, source != .audio)
            XCTAssertGreaterThan(media.duration, 5)
            XCTAssertLessThanOrEqual(media.duration, 14)
            let peaks = try Data(contentsOf: storage.wave(item.id))
            XCTAssertTrue(peaks.contains { $0 > 0 })
            XCTAssertLessThanOrEqual(peaks.count, Int(ceil(media.duration * 50)))
            let raw = storage.root.appending(path: "test-\(item.id).pcm")
            try await Media.extract(item.source, into: raw)
            XCTAssertGreaterThan(try FileIdentity(raw).size, 5 * 16_000 * 4)
        }
        let studio = Studio(storage: storage)
        studio.start()
        await studio.recoverMeetings()
        XCTAssertEqual(studio.library.recordings.count, 2)
        XCTAssertTrue(storage.pendingMeetings().isEmpty)
        studio.finish()
    }
}
