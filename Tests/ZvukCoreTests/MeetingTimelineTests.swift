import AVFoundation
import Accelerate
import XCTest

@testable import ZvukCore

/// Uses the native MP4 writer and decoder, without requesting capture access.
/// Set ZV_TEST_MEETING_SECONDS=7202 to check two hours on the encoded timeline.
final class MeetingTimelineTests: XCTestCase {
    private func image(_ size: MeetingSize, white: Bool) throws -> CVPixelBuffer {
        var pb: CVPixelBuffer?
        let status = CVPixelBufferCreate(kCFAllocatorDefault, size.width, size.height,
            kCVPixelFormatType_32BGRA, [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &pb)
        XCTAssertEqual(status, kCVReturnSuccess)
        let image = try XCTUnwrap(pb)
        CVPixelBufferLockBaseAddress(image, [])
        defer { CVPixelBufferUnlockBaseAddress(image, []) }
        let base = try XCTUnwrap(CVPixelBufferGetBaseAddress(image))
        let stride = CVPixelBufferGetBytesPerRow(image)
        for row in 0..<size.height {
            let words = base.advanced(by: stride * row).assumingMemoryBound(to: UInt32.self)
            words.initialize(repeating: white ? 0xffffffff : 0xff000000, count: size.width)
        }
        return image
    }

    private func tone(_ rate: Int) throws -> CMSampleBuffer {
        let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: Double(rate),
                                               channels: 1, interleaved: true))
        let pulse = (0..<(rate / 5)).map { Float(0.4 * sin(2 * .pi * 800 * Double($0) / Double(rate))) }
        return try MeetingWriter.sampleBuffer(pulse, offset: 0, description: format.formatDescription)
    }

    private func onsets(_ asset: AVAsset, video: Bool) async throws -> [Double] {
        let reader = try AVAssetReader(asset: asset)
        let tracks = try await asset.loadTracks(withMediaType: video ? .video : .audio)
        let settings: [String: Any] = video
            ? [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
            : [AVFormatIDKey: kAudioFormatLinearPCM, AVLinearPCMBitDepthKey: 32,
               AVLinearPCMIsFloatKey: true, AVLinearPCMIsNonInterleaved: false]
        let output = AVAssetReaderTrackOutput(track: try XCTUnwrap(tracks.first), outputSettings: settings)
        output.alwaysCopiesSampleData = false
        reader.add(output)
        guard reader.startReading() else { throw reader.error ?? CocoaError(.fileReadUnknown) }
        var times: [Double] = []
        var on = false
        while let sample = output.copyNextSampleBuffer() {
            try autoreleasepool {
                var time = sample.presentationTimeStamp.seconds
                let active: Bool
                if video {
                    let frame = try XCTUnwrap(sample.imageBuffer)
                    CVPixelBufferLockBaseAddress(frame, .readOnly)
                    defer { CVPixelBufferUnlockBaseAddress(frame, .readOnly) }
                    let base = try XCTUnwrap(CVPixelBufferGetBaseAddress(frame))
                    active = base.load(as: UInt8.self) > 128
                } else {
                    let data = try XCTUnwrap(sample.dataBuffer)
                    var bytes: UnsafeMutablePointer<Int8>?
                    var length = 0
                    guard CMBlockBufferGetDataPointer(data, atOffset: 0, lengthAtOffsetOut: &length,
                        totalLengthOut: nil, dataPointerOut: &bytes) == noErr, length == sample.numSamples * 4
                    else { throw CocoaError(.fileReadCorruptFile) }
                    let values = UnsafeRawPointer(try XCTUnwrap(bytes)).assumingMemoryBound(to: Float.self)
                    var peak: Float = 0
                    vDSP_maxmgv(values, 1, &peak, vDSP_Length(sample.numSamples))
                    active = peak > 0.1
                    if active && !on {
                        let first = try XCTUnwrap((0..<sample.numSamples).first { abs(values[$0]) > 0.1 })
                        time += Double(first) / 48_000
                    }
                }
                if active && !on { times.append(time) }
                on = active
            }
        }
        guard reader.status == .completed else { throw reader.error ?? CocoaError(.fileReadUnknown) }
        return times
    }

    func testNativeMP4WithLateMicRateChangesAndPausedCallbacks() async throws {
        let requested = ProcessInfo.processInfo.environment["ZV_TEST_MEETING_SECONDS"].flatMap(Int.init)
        let seconds = min(14_402, max(18, requested ?? 18))
        let spacing = seconds < 120 ? 4 : 60
        let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appending(path: "test.mp4")
        let size = MeetingSize(width: 160, height: 90)
        let anchor = 2_000_000.125
        let writer = try MeetingWriter(url: url, size: size, start: anchor)
        defer { writer.cancel() }
        let dark = try image(size, white: false)
        let light = try image(size, white: true)
        let desktop = try tone(48_000), headset = try tone(16_000), fallback = try tone(44_100)
        var expected: [Double] = []
        var shift: Double = 0
        for quarter in 0..<(4 * seconds) {
            let at = Double(quarter) / 4
            var host = anchor + shift + at
            if quarter > 0 && quarter % (4 * spacing) == 0 {
                writer.setPaused(true, at: host)
                try writer.audio(desktop, microphone: false, at: host + 3)
                try writer.video(light, at: host + 3)
                shift += 31
                host += 31
                writer.setPaused(false, at: host)
                try writer.audio(headset, microphone: true, at: host - 1)
                try writer.video(light, at: host - 1)
            }
            let phase = quarter % (4 * spacing)
            if phase == 4 {
                expected.append(at)
                try writer.video(light, at: host)
            } else if phase == 5 {
                // Deliver the audio 250 ms late with its original host timestamp.
                let turn = (expected.count - 1) % 3
                try writer.audio(turn == 0 ? desktop : turn == 1 ? headset : fallback,
                                 microphone: turn != 0, at: host - 0.25)
                try writer.video(dark, at: host)
            } else if quarter == 0 {
                try writer.video(dark, at: host)
            }
            let tick = try writer.tick(at: host)
            XCTAssertEqual(tick.elapsed, at, accuracy: 1.0 / 48_000)
            // Pace the accelerated input so the real-time writer can drain its queues.
            try await Task.sleep(for: .milliseconds(4))
        }
        let wave = try await writer.finish(at: anchor + shift + Double(seconds))
        XCTAssertEqual(wave.count, seconds * 50)
        let asset = AVURLAsset(url: url)
        let duration = try await asset.load(.duration)
        XCTAssertEqual(duration.seconds, Double(seconds), accuracy: 0.06)
        let video = try await onsets(asset, video: true)
        let audio = try await onsets(asset, video: false)
        XCTAssertEqual(expected.count, video.count)
        XCTAssertEqual(expected.count, audio.count)
        let errors = zip(video, audio).map { abs($0 - $1) }
        let maxError = try XCTUnwrap(errors.max())
        for (mark, timestamp) in zip(expected, video) {
            XCTAssertEqual(mark, timestamp, accuracy: 0.04)
        }
        XCTAssertLessThan(maxError, 0.04)
        print("Native MP4, seconds \(duration.seconds), A/V marks \(errors.count), max delta \(maxError * 1000) ms, dropped frames \(writer.droppedFrames)")
    }
}
