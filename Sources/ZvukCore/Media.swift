import AVFoundation
import Foundation

package struct FileIdentity: Codable, Equatable {
    package var volume, inode: UInt64
    package var size: Int64
    package var modified: Date
    package init(_ url: URL) throws {
        guard url.isFileURL else { throw Issue(localized("Выберите локальный файл.")) }
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        guard attributes[.type] as? FileAttributeType == .typeRegular,
            let number = attributes[.systemFileNumber] as? NSNumber,
            let disk = attributes[.systemNumber] as? NSNumber,
            let length = attributes[.size] as? NSNumber,
            let date = attributes[.modificationDate] as? Date
        else {
            throw Issue(localized("Укажите сам файл, а не ссылку на него."))
        }
        volume = disk.uint64Value
        inode = number.uint64Value
        size = length.int64Value
        modified = date
    }
}

package struct MediaInfo: Codable {
    package let filename: String
    package let video: Bool
    package let duration: Double
    package let compressed: Bool
    package let extraTracks: Bool
    package let original, copy: FileIdentity
    package let originalDigest, copyDigest: String
    // Absent in earlier libraries, which could keep any playable source format.
    package var standardMP4: Bool?

    package var formatLabel: String {
        let container = (filename as NSString).pathExtension.uppercased()
        if standardMP4 == true || compressed {
            return video ? "\(container) · H.264 · AAC" : "\(container) · AAC"
        }
        return localized("\(container) · Без перекодирования")
    }
    package var sizeComparison: String {
        let delta = copy.size - original.size
        guard delta != 0, original.size > 0 else { return localized("Размер совпадает с оригиналом.") }
        let ratio = Double(abs(delta)) / Double(original.size)
        let percent =
            ratio < 0.001
            ? localized("менее 0,1 %")
            : ratio.formatted(.percent.precision(.fractionLength(0...1)).locale(InterfaceLanguage.current.locale))
        let direction = delta < 0 ? localized("меньше") : localized("больше")
        return localized("Копия \(direction) оригинала на \(bytes(abs(delta))) (\(percent)).")
    }
}

package typealias ProgressUpdate = @Sendable (Stage, Double) -> Void

package enum Media {
    package static let extensions = Set(
        "mp3 m4a wav aac flac ogg opus mp4 mov mkv webm avi".split(separator: " ").map(String.init))
    private static let fm = FileManager.default
    struct Rates {
        let audio, video, ceiling: Int

        // Budget the whole MP4, including AAC and some headroom for container
        // overhead and VideoToolbox's variable-rate output. Values are kbit/s.
        init(bytes: Int64, seconds: Double, channels: Int, width: Int?, height: Int?) {
            let input = Double(bytes) * 0.008 / seconds
            let stereo = channels > 1
            let hasVideo = width != nil
            let maximumAudio = hasVideo ? (stereo ? 96 : 64) : (stereo ? 128 : 80)
            let desiredAudio = hasVideo ? input * 0.24 : input * 0.9
            audio = Int(min(Double(maximumAudio), max(stereo ? 56 : 32, desiredAudio)).rounded())
            let pixels = min(1920, max(1, width ?? 1920)) * min(1080, max(1, height ?? 1080))
            ceiling = min(3000, max(250, pixels / 650))
            video = hasVideo ? Int(min(Double(ceiling), max(96, input * 0.90 - Double(audio))).rounded()) : 0
        }
    }
    private struct Probe: Decodable {
        struct Stream: Decodable {
            var index: Int
            var codecType: String
            var codecName, codecTagString, pixFmt, profile, bitRate: String?
            var width, height, channels: Int?
            var disposition: [String: Int]?
            var isAVC: Bool {
                guard let width, let height else { return false }
                return codecName == "h264" && codecTagString == "avc1"
                    && (pixFmt == "yuv420p" || pixFmt == "yuvj420p")
                    && (1...1920).contains(width) && (1...1080).contains(height)
            }
            var isAAC: Bool {
                codecName == "aac" && codecTagString == "mp4a" && profile == "LC"
                    && (1...2).contains(channels ?? 0)
            }
        }
        struct Format: Decodable {
            struct Tags: Decodable { var majorBrand: String? }
            var duration, formatName: String?
            var tags: Tags?
        }
        var format: Format
        var streams: [Stream]
        var seconds: Double { Double(format.duration ?? "") ?? 0 }
        var video: Stream? { streams.first { $0.codecType == "video" && $0.disposition?["attached_pic"] != 1 } }
        var audio: Stream? { streams.first { $0.codecType == "audio" } }
        var isMPEG4: Bool { format.formatName?.split(separator: ",").contains("mp4") == true }
        var isStandard: Bool {
            let brands = ["isom", "iso2", "iso4", "iso5", "iso6", "mp41", "mp42", "avc1"]
            return isMPEG4 && brands.contains(format.tags?.majorBrand ?? "") && !extraTracks
                && audio?.isAAC == true && (video?.isAVC ?? true)
                && !streams.contains { $0.disposition?["attached_pic"] == 1 }
        }
        var extraTracks: Bool {
            streams.filter { $0.codecType == "audio" }.count > 1
                || streams.filter { $0.codecType == "video" && $0.disposition?["attached_pic"] != 1 }.count > 1
                || streams.contains { $0.codecType == "subtitle" }
        }
    }
    private static let local = [
        "-protocol_whitelist", "file,pipe", "-format_whitelist",
        "mov,mp4,m4a,3gp,3g2,mj2,mp3,wav,aac,flac,ogg,matroska,webm,avi",
    ]
    private static func probe(_ url: URL) async throws -> Probe {
        let result = try await Command.run(
            "ffprobe",
            ["-v", "error"] + local + [
                "-show_entries",
                "format=duration,format_name:format_tags=major_brand:stream=index,codec_type,codec_name,codec_tag_string,profile,pix_fmt,width,height,channels,bit_rate:stream_disposition=attached_pic",
                "-of",
                "json", url.path,
            ], timeout: 60)
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        guard result.code == 0, let p = try? decoder.decode(Probe.self, from: result.data),
            p.seconds.isFinite, p.seconds > 0
        else {
            throw Issue(
                localized(
                    "Не удалось прочитать запись. Дождитесь завершения загрузки файла и проверьте, открывается ли он в плеере."
                )
            )
        }
        guard p.audio != nil else {
            throw Issue(localized("В записи нет звуковой дорожки. Выберите версию файла со звуком."))
        }
        return p
    }
    private static func ffmpeg(_ url: URL, _ args: [String], _ message: String) async throws {
        let result = try await Command.run(
            "ffmpeg", ["-v", "error", "-xerror", "-nostdin", "-y"] + local + ["-i", url.path] + args)
        guard result.code == 0 else { throw Issue(message) }
    }
    private static func playable(_ url: URL, video: Bool) async throws -> Bool {
        let asset = AVURLAsset(url: url)
        guard try await asset.load(.isPlayable), !(try await asset.loadTracks(withMediaType: .audio)).isEmpty
        else { return false }
        if video { return !(try await asset.loadTracks(withMediaType: .video)).isEmpty }
        return true
    }
    package static func extract(_ source: URL, into raw: URL) async throws {
        try await ffmpeg(
            source, ["-map", "0:a:0", "-ac", "1", "-ar", "16000", "-f", "f32le", raw.path],
            localized("Не удалось извлечь звук. Проверьте, слышна ли речь в плеере, и освободите место на диске."))
    }
    /// A native recording is already the canonical MP4. Validate it without
    /// re-encoding, allocating another full file or inventing an external source.
    static func inspectCapture(_ file: URL, video: Bool) async throws -> MediaInfo {
        let before = try FileIdentity(file)
        let result = try await probe(file)
        guard result.isStandard, (result.video != nil) == video, try await playable(file, video: video) else {
            throw Issue(localized("Не удалось проверить дорожки записи. Файл оставлен в медиатеке."))
        }
        let digest = try checksum(file)
        guard try FileIdentity(file) == before else { throw Issue(AppFailure.changedSource) }
        return MediaInfo(
            filename: file.lastPathComponent, video: video, duration: result.seconds, compressed: false,
            extraTracks: false, original: before, copy: before, originalDigest: digest, copyDigest: digest,
            standardMP4: true)
    }
    package static func prepare(
        _ source: URL, destination: URL, raw: URL,
        progress: ProgressUpdate
    ) async throws -> MediaInfo {
        let measure = Measurements.shared.begin(.mediaPreparation)
        do {
            let result = try await prepareCopy(
                source, destination: destination, raw: raw, filename: "media.mp4", progress: progress)
            let ratio = min(100000, 100 * Double(result.copy.size) / Double(max(1, result.original.size)))
            measure.end(mediaSeconds: result.duration, sizePercent: Int(ratio.rounded()))
            return result
        } catch {
            measure.fail(error, fallback: .invalidMedia)
            throw error
        }
    }

    private static func prepareCopy(
        _ source: URL, destination: URL, raw: URL?, filename: String, progress: ProgressUpdate
    ) async throws -> MediaInfo {
        guard extensions.contains(source.pathExtension.lowercased()) else {
            throw Issue(
                localized(
                    "Формат не поддерживается. Экспортируйте запись в MP4, M4A или WAV и выберите получившийся файл."
                ))
        }
        let original = try FileIdentity(source)
        let p = try await probe(source)
        let video = p.video != nil
        let channels = (p.audio?.channels ?? 2) == 1 ? 1 : 2
        let rates = Rates(
            bytes: original.size, seconds: p.seconds, channels: channels, width: p.video?.width,
            height: p.video?.height)
        let capacity = try destination.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        let estimate = p.seconds * ((raw == nil ? 0 : 64000) + (video ? 520000 : 18000))
        if let available = capacity.volumeAvailableCapacityForImportantUsage,
            estimate + 50_000_000 > Double(available)
        {
            throw Issue(localized("Недостаточно места для звука и копии. Освободите место на диске."))
        }
        let originalHash = try checksum(source)
        progress(.preparing, 0.05)
        if let raw { try await extract(source, into: raw) }
        try Task.checkCancellation()
        progress(.encoding, 0.13)
        let file = destination.appending(path: filename)
        guard file.standardizedFileURL != source.standardizedFileURL, !fm.fileExists(atPath: file.path) else {
            throw Issue(localized("Файл копии уже существует. Оригинал сохранён."))
        }
        let canKeepAudio =
            p.isMPEG4 && p.audio?.isAAC == true && (Int(p.audio?.bitRate ?? "") ?? Int.max) <= 128000
        let canKeepVideo =
            p.isMPEG4 && p.video?.isAVC == true && (Int(p.video?.bitRate ?? "") ?? Int.max) <= rates.ceiling * 1000
        let compatible = p.isStandard && source.pathExtension.lowercased() == "mp4"
        var verbatim = false
        if compatible, canKeepAudio, !video || canKeepVideo, (try? await playable(source, video: video)) == true {
            verbatim = true
        } else {
            var args = ["-map", "0:a:0", "-map_metadata", "-1", "-map_chapters", "-1"]
            args +=
                canKeepAudio
                ? ["-c:a", "copy"]
                : ["-c:a", "aac", "-b:a", "\(rates.audio)k", "-ac", "\(channels)", "-ar", "48000"]
            if let v = p.video {
                args += ["-map", "0:\(v.index)"]
                if canKeepVideo {
                    args += ["-c:v", "copy"]
                } else {
                    args += [
                        "-vf",
                        "scale=w='min(iw,1920)':h='min(ih,1080)':force_original_aspect_ratio=decrease:force_divisible_by=2",
                        "-c:v", "h264_videotoolbox", "-allow_sw", "1", "-b:v", "\(rates.video)k", "-pix_fmt",
                        "yuv420p",
                        "-fps_mode:v", "vfr",
                    ]
                }
            }
            try await ffmpeg(
                source, args + ["-f", "mp4", "-movflags", "+faststart", file.path],
                localized(
                    "Не удалось преобразовать запись в MP4. Оригинал сохранён. Проверьте свободное место и попробуйте экспортировать файл из исходной программы заново."
                )
            )
            // Never fall back to WebM, MOV, MP3, an oversized video or a different codec.
            if compatible, try FileIdentity(file).size >= original.size,
                (try? await playable(source, video: video)) == true
            {
                try fm.removeItem(at: file)
                verbatim = true
            }
        }
        try Task.checkCancellation()
        if verbatim {
            try fm.copyItem(at: source, to: file)
        }
        progress(.verifying, 0.32)
        let copy = try await probe(file)
        guard copy.isStandard, (copy.video != nil) == video, abs(p.seconds - copy.seconds) <= 0.35,
            try await playable(file, video: video)
        else {
            throw Issue(
                localized(
                    "У копии отличаются дорожки или длительность, либо она не воспроизводится. Оригинал сохранён. Завершите запись и повторите импорт из готового файла."
                )
            )
        }
        var verify = ["-map", "0:a:0"]
        if let v = copy.video { verify += ["-map", "0:\(v.index)"] }
        try await ffmpeg(
            file, verify + ["-f", "null", "-"], localized("При чтении копии обнаружена ошибка. Оригинал сохранён.")
        )
        let fingerprint = try FileIdentity(file)
        let hash = try checksum(file)
        guard try FileIdentity(source) == original, !verbatim || hash == originalHash,
            fingerprint.inode != original.inode || fingerprint.volume != original.volume
        else {
            throw Issue(AppFailure.changedSource)
        }
        return MediaInfo(
            filename: file.lastPathComponent, video: video, duration: p.seconds, compressed: !verbatim,
            extraTracks: p.extraTracks,
            original: original, copy: fingerprint, originalDigest: originalHash, copyDigest: hash,
            standardMP4: true)
    }

    /// Stage a smaller, verified replacement next to the current file. Leave
    /// the old media and index intact until the caller commits the new name.
    package static func smallerCopy(_ record: Recording, storage: Storage) async throws -> MediaInfo {
        try Task.checkCancellation()
        guard record.capture == nil, record.status == .ready, !record.originalMoved, let old = record.media,
            let current = storage.copy(record), let source = try? FileIdentity(record.source),
            source == old.original, try FileIdentity(current) == old.copy, try checksum(current) == old.copyDigest,
            source.inode != old.copy.inode || source.volume != old.copy.volume
        else {
            throw Issue(localized("Нужны неизменённый оригинал и сохранённая копия."))
        }
        let dir = storage.folder(record.id)
        let id = UUID().uuidString
        let temp = dir.appending(path: "Encode-\(id)")
        try fm.createDirectory(
            at: temp, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: temp) }
        let new = try await prepareCopy(record.source, destination: temp, raw: nil, filename: "media.\(id).mp4") {
            _, _ in
        }
        try Task.checkCancellation()
        guard new.originalDigest == old.originalDigest, new.original == old.original, new.video == old.video,
            abs(new.duration - old.duration) <= 0.35, try FileIdentity(current) == old.copy
        else {
            throw Issue(localized("Файлы изменились. Старая копия сохранена."))
        }
        guard new.copy.size < old.copy.size else {
            throw Issue(localized("Новая копия не стала меньше. Оставили прежнюю."))
        }
        try fm.moveItem(at: temp.appending(path: new.filename), to: dir.appending(path: new.filename))
        return new
    }
    package static func validateForTrash(_ r: Recording, storage: Storage) throws {
        guard r.capture == nil, r.status == .ready, !r.originalMoved, let media = r.media, !media.extraTracks,
            let url = storage.copy(r),
            !r.source.resolvingSymlinksInPath().path.hasPrefix(storage.root.resolvingSymlinksInPath().path + "/"),
            try FileIdentity(url) == media.copy, try FileIdentity(r.source) == media.original,
            try checksum(url) == media.copyDigest, try checksum(r.source) == media.originalDigest,
            try FileIdentity(url) == media.copy, try FileIdentity(r.source) == media.original
        else { throw Issue(localized("Копия или оригинал изменились. Перемещение в Корзину отменено.")) }
    }
    package static func trashConfirmedOriginal(_ r: Recording, storage: Storage) throws {
        try validateForTrash(r, storage: storage)
        try Task.checkCancellation()
        try fm.trashItem(at: r.source, resultingItemURL: nil)
    }
}
