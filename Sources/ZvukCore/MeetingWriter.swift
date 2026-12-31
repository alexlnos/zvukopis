import AVFoundation
import Foundation

package struct MeetingSize: Equatable {
    package let width, height: Int
    package init(width: Double, height: Double) {
        let scale = min(1, 1920 / max(1, width), 1080 / max(1, height))
        self.width = max(2, Int(width * scale) / 2 * 2)
        self.height = max(2, Int(height * scale) / 2 * 2)
    }
}

/// One timeline for video and both audio sources. Drop late callbacks from
/// before a resume, including samples timestamped inside the pause.
struct MeetingClock {
    var anchor: Double
    var accumulated = 0.0
    var paused = false
    func elapsed(_ host: Double) -> Double {
        accumulated + (paused ? 0 : max(0, host - anchor))
    }
    func position(_ host: Double) -> Double? {
        guard !paused, host >= anchor, host.isFinite else { return nil }
        return elapsed(host)
    }
    mutating func setPaused(_ value: Bool, at host: Double) {
        guard paused != value else { return }
        accumulated = elapsed(host)
        anchor = host
        paused = value
    }
}

/// Six seconds of headroom for an encoder stall. The output clock never
/// waits for the quieter input; silence is represented by empty slots.
struct MeetingMixer {
    static let rate = 48_000
    private var ring = [Float](repeating: 0, count: 6 * rate)
    private(set) var position = 0
    mutating func add(_ samples: UnsafeBufferPointer<Float>, at start: Int) {
        let first = max(0, position - start)
        let last = min(samples.count, position + ring.count - start)
        guard first < last else { return }
        for i in first..<last { ring[(start + i) % ring.count] += samples[i] }
    }
    mutating func take(_ count: Int) -> [Float] {
        var block = [Float](repeating: 0, count: count)
        for index in block.indices {
            let slot = (position + index) % ring.count
            block[index] = min(1, max(-1, ring[slot]))
            ring[slot] = 0
        }
        position += count
        return block
    }
    mutating func truncate(at end: Int) {
        let start = max(position, end)
        guard start < position + ring.count else { return }
        for i in start..<(position + ring.count) { ring[i % ring.count] = 0 }
    }
}

/// The audio device can change sample rate (notably with Bluetooth headsets).
/// Use a separate stateful converter per input and normalize to 48 kHz mono.
package final class MeetingPCM {
    private static let format = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 1)!
    private var converter: AVAudioConverter?
    package init() {}
    /// Measure the same mono signal as the writer without retaining any samples.
    package func peak(_ buffer: CMSampleBuffer) throws -> Float {
        let samples = try read(buffer)
        guard let channel = samples.floatChannelData?[0] else { return 0 }
        var level: Float = 0
        for index in 0..<Int(samples.frameLength) where channel[index].isFinite {
            level = max(level, abs(channel[index]))
        }
        return min(1, level)
    }
    func read(_ buffer: CMSampleBuffer) throws -> AVAudioPCMBuffer {
        let error = Issue(localized("Не удалось прочитать звук. Проверьте выбранное аудиоустройство."))
        let count = buffer.numSamples
        guard let description = buffer.formatDescription, count > 0, count < 1_000_000 else { throw error }
        let format = AVAudioFormat(cmAudioFormatDescription: description)
        guard format.sampleRate >= 8000, format.channelCount > 0,
            let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count))
        else { throw error }
        pcm.frameLength = pcm.frameCapacity
        guard
            CMSampleBufferCopyPCMDataIntoAudioBufferList(
                buffer, at: 0, frameCount: Int32(count),
                into: pcm.mutableAudioBufferList) == noErr
        else { throw error }
        if format.sampleRate == 48_000, format.channelCount == 1, pcm.floatChannelData != nil { return pcm }
        if converter?.inputFormat != format {
            converter = AVAudioConverter(from: format, to: Self.format)
            converter?.primeMethod = .none
        }
        let size = AVAudioFrameCount(ceil(Double(count) * 48000 / format.sampleRate)) + 32
        guard let converter, let result = AVAudioPCMBuffer(pcmFormat: Self.format, frameCapacity: size) else {
            throw error
        }
        var offset: AVAudioFrameCount = 0
        var issue: NSError?
        let status = converter.convert(to: result, error: &issue) { requested, flag in
            if offset >= pcm.frameLength || requested == 0 {
                flag.pointee = .noDataNow
                return nil
            }
            // Core Audio can request fewer packets than the capture callback
            // delivered. Returning the full buffer here loses its tail.
            let length = min(requested, pcm.frameLength - offset)
            defer { offset += length }
            flag.pointee = .haveData
            if length == pcm.frameLength { return pcm }
            guard let part = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: length) else {
                flag.pointee = .noDataNow
                return nil
            }
            part.frameLength = length
            let stride = Int(format.streamDescription.pointee.mBytesPerFrame)
            let src = UnsafeMutableAudioBufferListPointer(pcm.mutableAudioBufferList)
            let dst = UnsafeMutableAudioBufferListPointer(part.mutableAudioBufferList)
            for i in src.indices {
                if let to = dst[i].mData, let from = src[i].mData {
                    memcpy(to, from.advanced(by: Int(offset) * stride), Int(length) * stride)
                }
            }
            return part
        }
        guard status != .error, issue == nil, offset == pcm.frameLength else { throw error }
        return result
    }
}

/// All append/tick operations run on a single media queue. finish() takes
/// exclusive ownership after the two producers have been disconnected.
package final class MeetingWriter {
    private let writer: AVAssetWriter
    private let checkpoint: MeetingCheckpoint
    private let sound: AVAssetWriterInput
    private let pictures: AVAssetWriterInputPixelBufferAdaptor?
    private let pcmDescription: CMAudioFormatDescription
    private let mic = MeetingPCM()
    private let system = MeetingPCM()
    private var clock: MeetingClock
    private var mixer = MeetingMixer()
    private var lastImage: CVPixelBuffer?
    private var lastVideo = -1.0
    package private(set) var droppedFrames = 0
    private var level: Float = 0
    private var waveform = Data()
    private var wavePeak: Float = 0
    private var waveSamples = 0
    private static let writeError = Issue(
        localized("Не удалось записать MP4. Проверьте свободное место и права на медиатеку."))
    private static func time(_ seconds: Double) -> CMTime {
        CMTime(seconds: seconds, preferredTimescale: 48_000)
    }
    package init(url: URL, size: MeetingSize?, start: Double) throws {
        clock = MeetingClock(anchor: start)
        checkpoint = MeetingCheckpoint(url)
        writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        writer.initialMovieFragmentInterval = CMTime(seconds: 1, preferredTimescale: 600)
        writer.movieFragmentInterval = CMTime(seconds: 3, preferredTimescale: 600)
        let pcm = AVAudioFormat(
            commonFormat: .pcmFormatFloat32, sampleRate: 48000, channels: 1, interleaved: true)!
        pcmDescription = pcm.formatDescription
        sound = AVAssetWriterInput(
            mediaType: .audio,
            outputSettings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC, AVNumberOfChannelsKey: 1, AVSampleRateKey: 48000,
                AVEncoderBitRateKey: 80_000,
            ], sourceFormatHint: pcmDescription)
        sound.expectsMediaDataInRealTime = true
        guard writer.canAdd(sound) else { throw Self.writeError }
        writer.add(sound)
        if let size {
            let bitrate = min(3_000_000, max(350_000, size.width * size.height * 4 / 3))
            let video = AVAssetWriterInput(
                mediaType: .video,
                outputSettings: [
                    AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: size.width,
                    AVVideoHeightKey: size.height,
                    AVVideoCompressionPropertiesKey: [
                        AVVideoAverageBitRateKey: bitrate, AVVideoExpectedSourceFrameRateKey: 30,
                        AVVideoMaxKeyFrameIntervalKey: 60, AVVideoMaxKeyFrameIntervalDurationKey: 2,
                        AVVideoAllowFrameReorderingKey: false,
                        AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
                    ] as [String: Any],
                ])
            video.expectsMediaDataInRealTime = true
            pictures = AVAssetWriterInputPixelBufferAdaptor(
                assetWriterInput: video,
                sourcePixelBufferAttributes: [
                    kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                    kCVPixelBufferWidthKey as String: size.width, kCVPixelBufferHeightKey as String: size.height,
                ])
            guard writer.canAdd(video) else { throw Self.writeError }
            writer.add(video)
        } else {
            pictures = nil
        }
        guard writer.startWriting() else { throw Self.writeError }
        writer.startSession(atSourceTime: .zero)
    }
    package func setPaused(_ value: Bool, at host: Double) {
        clock.setPaused(value, at: host)
        if value {
            mixer.truncate(at: frames(host))
            level = 0
        }
    }
    private func frames(_ host: Double) -> Int { Int(clock.elapsed(host) * 48000) }

    package func video(_ pixel: CVPixelBuffer, at host: Double) throws {
        guard let pictures, let seconds = clock.position(host) else { return }
        let time = lastImage == nil ? 0 : seconds
        guard time - lastVideo >= 1 / 30.0 - 0.0005 else { return }
        guard pictures.assetWriterInput.isReadyForMoreMediaData else {
            droppedFrames += 1
            return
        }
        guard pictures.append(pixel, withPresentationTime: Self.time(time)) else { throw Self.writeError }
        lastVideo = time
        lastImage = pixel
    }

    package func audio(_ input: CMSampleBuffer, microphone: Bool, at host: Double) throws {
        guard let time = clock.position(host) else { return }
        let pcm = try (microphone ? mic : system).read(input)
        guard let channel = pcm.floatChannelData?[0], pcm.frameLength > 0 else { return }
        let start = Int((time * 48000).rounded())
        guard start < mixer.position + 6 * 48000 else { throw Self.writeError }
        mixer.add(UnsafeBufferPointer(start: channel, count: Int(pcm.frameLength)), at: start)
    }

    /// Keep a short mixing delay for callbacks with different delivery latency.
    package func tick(at host: Double) throws -> (elapsed: Double, level: Float) {
        let time = clock.elapsed(host)
        guard writer.status == .writing, frames(host) - mixer.position < 6 * 48000 else { throw Self.writeError }
        if pictures != nil, lastImage == nil, time > 6 {
            throw Issue(localized("Нет изображения. Проверьте доступ к записи экрана и откройте выбранное окно."))
        }
        // ScreenCaptureKit may emit no complete frames while a slide is static.
        // Keep the muxer advancing without allocating a new surface.
        if let image = lastImage, let pictures, !clock.paused, time - lastVideo > 1.2,
            pictures.assetWriterInput.isReadyForMoreMediaData
        {
            let timestamp = time - 0.2
            guard pictures.append(image, withPresentationTime: Self.time(timestamp)) else { throw Self.writeError }
            lastVideo = timestamp
        }
        try drain(until: frames(host) - (clock.paused ? 0 : 24_000))
        do { try checkpoint.update(elapsed: time, waveform: waveform) } catch { throw Self.writeError }
        let peak = level
        level = 0
        return (time, clock.paused ? 0 : peak)
    }
    private func drain(until end: Int) throws {
        while mixer.position < end, sound.isReadyForMoreMediaData {
            let offset = mixer.position
            let block = mixer.take(min(2048, end - offset))
            for sample in block {
                wavePeak = max(wavePeak, abs(sample))
                waveSamples += 1
                if waveSamples == 960 {
                    level = max(level, wavePeak)
                    waveform.append(UInt8(min(255, Int(wavePeak * 255))))
                    waveSamples = 0
                    wavePeak = 0
                }
            }
            let sample = try Self.sampleBuffer(block, offset: offset, description: pcmDescription)
            guard sound.append(sample) else { throw Self.writeError }
        }
    }
    static func sampleBuffer(_ block: [Float], offset: Int, description: CMAudioFormatDescription) throws
        -> CMSampleBuffer
    {
        let bytes = block.count * MemoryLayout<Float>.stride
        var buffer: CMBlockBuffer?
        guard
            CMBlockBufferCreateWithMemoryBlock(
                allocator: kCFAllocatorDefault, memoryBlock: nil,
                blockLength: bytes, blockAllocator: kCFAllocatorDefault, customBlockSource: nil,
                offsetToData: 0, dataLength: bytes, flags: 0, blockBufferOut: &buffer) == noErr, let buffer
        else {
            throw Self.writeError
        }
        let status = block.withUnsafeBytes {
            CMBlockBufferReplaceDataBytes(
                with: $0.baseAddress!, blockBuffer: buffer, offsetIntoDestination: 0, dataLength: bytes)
        }
        var result: CMSampleBuffer?
        guard status == noErr,
            CMAudioSampleBufferCreateReadyWithPacketDescriptions(
                allocator: kCFAllocatorDefault, dataBuffer: buffer, formatDescription: description,
                sampleCount: block.count, presentationTimeStamp: CMTime(value: Int64(offset), timescale: 48000),
                packetDescriptions: nil, sampleBufferOut: &result) == noErr, let result
        else { throw Self.writeError }
        return result
    }
    package func cancel() {
        if writer.status == .writing { writer.cancelWriting() }
    }
    package func finish(at host: Double) async throws -> Data {
        let end = frames(host)
        guard end >= 4800, pictures == nil || lastImage != nil else {
            cancel()
            throw Issue(localized("Запись слишком короткая или окно не передало изображение. Повторите запись."))
        }
        defer {
            if writer.status == .writing {
                // cancelWriting unlinks its output. Keep the finished fragments
                // under a second name until the writer releases the original.
                let file = checkpoint.file
                let backup = file.deletingLastPathComponent().appending(path: "interrupted.mp4")
                let fm = FileManager.default
                let linked = (try? fm.linkItem(at: file, to: backup)) != nil
                cancel()
                if linked { try? fm.moveItem(at: backup, to: file) }
            }
        }
        let deadline = ContinuousClock.now + .seconds(6)
        while mixer.position < end {
            guard writer.status == .writing, ContinuousClock.now < deadline else { throw Self.writeError }
            try drain(until: end)
            if mixer.position < end { try await Task.sleep(for: .milliseconds(10)) }
        }
        let duration = Double(end) / 48000
        if let pixel = lastImage, let pictures, duration - lastVideo > 0.1,
            pictures.assetWriterInput.isReadyForMoreMediaData
        {
            guard pictures.append(pixel, withPresentationTime: Self.time(duration - 1 / 30.0)) else {
                throw Self.writeError
            }
        }
        writer.endSession(atSourceTime: Self.time(duration))
        pictures?.assetWriterInput.markAsFinished()
        sound.markAsFinished()
        await writer.finishWriting()
        guard writer.status == .completed else { throw Self.writeError }
        try await checkpoint.finish()
        return waveform
    }
}
