import CTranscribe
import FluidAudio
import Foundation

struct Turn {
    let start, end: Int
    let person: String
}

// Give FluidAudio the existing memory-mapped PCM. An extra [Float] for a
// two-hour meeting would otherwise allocate another 460 MB.
struct MappedPCM: AudioSampleSource {
    let data: Data
    var sampleCount: Int { data.count / MemoryLayout<Float>.stride }
    func copySamples(into destination: UnsafeMutablePointer<Float>, offset: Int, count: Int) throws {
        try Task.checkCancellation()
        guard count > 0, offset >= 0, offset < sampleCount else { return }
        data.withUnsafeBytes { raw in
            if let base = raw.bindMemory(to: Float.self).baseAddress {
                destination.update(from: base.advanced(by: offset), count: min(sampleCount - offset, count))
            }
        }
    }
}

private final class Recognizer {
    private let session: OpaquePointer
    private let language: String
    private static let initialized: Bool = {
        transcribe_log_set({ _, _, _ in }, nil)
        return transcribe_init_backends_default() == TRANSCRIBE_OK
    }()

    static func initialize() throws {
        guard initialized else { throw Issue(localized("Не удалось запустить движок распознавания.")) }
    }

    init(model: URL, language: String) throws {
        try Self.initialize()
        self.language = language
        var load = transcribe_model_load_params()
        var options = transcribe_session_params()
        transcribe_model_load_params_init(&load)
        transcribe_session_params_init(&options)
        var pointer: OpaquePointer?
        guard transcribe_open(model.path, &load, &options, &pointer) == TRANSCRIBE_OK, let pointer else {
            throw Issue(localized("Не удалось загрузить модель речи. Проверьте модель и доступную память."))
        }
        session = pointer
        transcribe_set_abort_callback(pointer, { _ in Task.isCancelled }, nil)
    }
    deinit { transcribe_close(session) }

    func run(
        _ data: Data, _ range: Range<Int>, aligned: Bool, turns: ArraySlice<Turn>,
        diarize: Bool, people: inout [String]
    ) throws -> [Phrase] {
        var params = transcribe_run_params()
        transcribe_run_params_init(&params)
        params.timestamps = aligned ? TRANSCRIBE_TIMESTAMPS_TOKEN : TRANSCRIBE_TIMESTAMPS_AUTO
        let result = language.withCString { key in
            params.language = language.isEmpty ? nil : key
            return data.withUnsafeBytes { raw in
                transcribe_run(
                    session, raw.bindMemory(to: Float.self).baseAddress! + range.lowerBound, Int32(range.count),
                    &params)
            }
        }
        try Task.checkCancellation()
        guard result == TRANSCRIBE_OK else {
            throw Issue(
                localized(
                    "Сбой распознавания на \(clock(Double(range.lowerBound)/16000)). Проверьте звук в этом месте и выберите другую модель. Код \(String(result.rawValue))."
                )
            )
        }
        var phrases = [Phrase]()
        let start = Double(range.lowerBound) / 16000
        let end = Double(range.upperBound) / 16000
        if aligned, let full = transcribe_full_text(session) {
            let tokens = (0..<transcribe_n_tokens(session)).compactMap { index -> SpeechTiming.Token? in
                var token = transcribe_token()
                transcribe_token_init(&token)
                guard transcribe_get_token(session, index, &token) == TRANSCRIBE_OK, let value = token.text else {
                    return nil
                }
                return SpeechTiming.Token(
                    text: String(cString: value), startMS: Int(token.t0_ms), endMS: Int(token.t1_ms))
            }
            let words = SpeechTiming.words(tokens: tokens, text: String(cString: full), window: range)
            var labels = people
            let timed = SpeechTiming.phrases(
                words: words, window: range, turns: turns, diarize: diarize, people: &labels)
            if !timed.isEmpty {
                people = labels
                return timed
            }
        }
        for index in 0..<transcribe_n_segments(session) {
            var info = transcribe_segment()
            transcribe_segment_init(&info)
            guard transcribe_get_segment(session, index, &info) == TRANSCRIBE_OK, let string = info.text else {
                continue
            }
            let text = String(cString: string).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            let t0 = max(phrases.last?.end ?? start, start + Double(info.t0_ms) / 1000)
            let t1 = min(end, start + Double(info.t1_ms) / 1000)
            if t1 > t0 { phrases.append(Phrase(start: t0, end: t1, text: text)) }
        }
        if phrases.isEmpty, let value = transcribe_full_text(session) {
            let text = String(cString: value).trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty { phrases.append(Phrase(start: start, end: end, text: text)) }
        }
        if diarize, !phrases.isEmpty {
            let person = SpeechTiming.person(for: range, in: turns)
            let speaker = SpeechTiming.speakerIndex(for: person, people: &people)
            for i in phrases.indices { phrases[i].speaker = speaker }
        }
        return phrases
    }
}

package enum Recognition {
    package static func process(
        _ r: Recording, storage: Storage,
        progress: @escaping ProgressUpdate
    ) async throws -> (MediaInfo, Transcript) {
        guard r.model.isSpeech, r.model.exists(in: storage) else {
            throw Issue(localized("В разделе «Модели» установите \(r.model.title)."))
        }
        if r.diarize && !SpeechModel.voices.exists(in: storage) {
            throw Issue(localized("Установите модель разделения по спикерам."))
        }
        let fm = FileManager.default
        let dir = storage.folder(r.id)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let staging = dir.appending(path: "Processing")
        if fm.fileExists(atPath: staging.path) { try fm.removeItem(at: staging) }
        try fm.createDirectory(at: staging, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: staging) }
        let raw = staging.appending(path: "signal.f32le")
        progress(.preparing, 0.01)
        let media: MediaInfo
        if r.capture != nil {
            guard let saved = r.media, let file = storage.copy(r), try FileIdentity(file) == saved.copy,
                try checksum(file) == saved.copyDigest
            else {
                throw Issue(
                    localized("Файл встречи изменился. Проверьте MP4 в медиатеке и импортируйте его заново."))
            }
            media = saved
            try await Media.extract(file, into: raw)
        } else {
            media = try await Media.prepare(r.source, destination: staging, raw: raw, progress: progress)
        }
        let data = try Data(contentsOf: raw, options: .alwaysMapped)
        guard data.count >= 640 else {
            throw Issue(localized("В записи нет звука. Выберите файл, в котором слышна речь."))
        }
        let wave = try peaks(data)
        let transcript = try await recognize(data, wave: wave, recording: r, storage: storage, progress: progress)
        try Task.checkCancellation()
        try wave.write(to: storage.wave(r.id), options: .atomic)
        if r.capture == nil {
            let copy = dir.appending(path: media.filename)
            if fm.fileExists(atPath: copy.path) { try fm.removeItem(at: copy) }
            try fm.moveItem(at: staging.appending(path: media.filename), to: copy)
        }
        return (media, transcript)
    }

    // Run on decoded PCM without writing a recording, media or transcript to the library.
    static func recognize(
        _ data: Data, wave: Data, recording r: Recording, storage: Storage, progress: @escaping ProgressUpdate
    ) async throws -> Transcript {
        let count = data.count / 4
        let aligned = r.model.isGigaAM
        var windows = [Range<Int>]()
        if let detector = SpeechModel.detector(in: storage) {
            try Recognizer.initialize()
            windows = try detect(data, model: detector.path(in: storage), aligned: aligned)
        } else {
            windows = energyWindows(wave, count: count, aligned: aligned)
        }
        if aligned { windows = SpeechTiming.windows(speech: windows, count: count, wave: wave) }
        guard !windows.isEmpty else { throw Issue(localized("Речь не обнаружена. Проверьте звуковую дорожку.")) }
        try Task.checkCancellation()
        let turns =
            r.diarize
            ? try await diarize(data, storage: storage, speakerCount: r.speakerCount, progress: progress) : []
        try Task.checkCancellation()
        progress(.transcribing, 0.5)
        let load = Measurements.shared.begin(.modelLoad, model: r.model)
        let engine: Recognizer
        do {
            engine = try Recognizer(model: r.model.path(in: storage), language: aligned ? "" : r.language)
            load.end()
        } catch {
            load.fail(error, fallback: .model)
            throw error
        }
        let inference = Measurements.shared.begin(.recognition, model: r.model)
        var finished = false
        defer {
            inference.end(
                finished ? .success : Task.isCancelled ? .cancelled : .failed,
                failure: .engine, mediaSeconds: Double(count) / 16000)
        }
        var people = [String]()
        var phrases = [Phrase]()
        var cursor = 0
        for w in windows {
            try Task.checkCancellation()
            while cursor < turns.count && turns[cursor].end <= w.lowerBound { cursor += 1 }
            let overlapping = turns[cursor...].prefix(while: { $0.start < w.upperBound })
            if aligned {
                let result = try engine.run(
                    data, w, aligned: true, turns: overlapping, diarize: r.diarize, people: &people)
                phrases.append(contentsOf: result)
                progress(.transcribing, 0.5 + 0.49 * Double(w.upperBound) / Double(count))
                continue
            }
            let changes = overlapping.dropFirst().map(\.start)
            var a = w.lowerBound
            while a < w.upperBound {
                var b = min(w.upperBound, a + 22 * 16000)
                if let split = changes.first(where: { $0 > a + 4800 && $0 < b - 4800 }) {
                    b = split
                } else if b < w.upperBound,
                    let quiet = ((b - 4 * 16000) / 320..<b / 320).min(by: { wave[$0] < wave[$1] })
                {
                    b = quiet * 320
                }
                let result = try engine.run(
                    data, a..<b, aligned: false, turns: overlapping, diarize: r.diarize, people: &people)
                phrases.append(contentsOf: result)
                a = b
                progress(.transcribing, 0.5 + 0.49 * Double(a) / Double(count))
            }
        }
        guard !phrases.isEmpty else {
            throw Issue(localized("Не удалось найти речь. Проверьте звук или выберите другую модель."))
        }
        let result = SpeechTiming.transcript(&phrases, people: people, turns: turns)
        finished = true
        return result
    }

    // One peak per 20 ms, retained for random access in the timeline.
    static func peaks(_ data: Data) throws -> Data {
        try data.withUnsafeBytes { raw in
            let values = raw.bindMemory(to: Float.self)
            var output = Data(capacity: (values.count + 319) / 320)
            for start in stride(from: 0, to: values.count, by: 320) {
                if start % 160000 == 0 { try Task.checkCancellation() }
                var peak: Float = 0
                for i in start..<min(start + 320, values.count) { peak = max(peak, abs(values[i])) }
                output.append(UInt8((sqrt(min(1, peak)) * 255).rounded()))
            }
            return output
        }
    }

    // Always available, including the very first offline run without a Silero download.
    static func energyWindows(_ wave: Data, count: Int, aligned: Bool = false) -> [Range<Int>] {
        let threshold = max(3, min(28, Int(wave.max() ?? 0) / 8))
        var start: Int?
        var last = 0
        var result = [Range<Int>]()
        for (i, p) in wave.enumerated() {
            if p > threshold {
                if start == nil { start = max(0, i - (aligned ? 0 : 6)) }
                last = i
            }
            if let s = start, i - last >= (aligned ? 6 : 17) || i == wave.count - 1 {
                let end = min(count, (last + (aligned ? 1 : 8)) * 320)
                if end - s * 320 >= (aligned ? 1600 : 3200) { result.append(s * 320..<end) }
                start = nil
            }
        }
        return result
    }

    private static func detect(_ data: Data, model: URL, aligned: Bool) throws -> [Range<Int>] {
        let error = Issue(
            localized("Не удалось разметить речь. Переустановите Silero VAD или отключите его удалением модели."))
        var load = transcribe_model_load_params()
        var ptr: OpaquePointer?
        transcribe_model_load_params_init(&load)
        guard transcribe_model_load_file(model.path, &load, &ptr) == TRANSCRIBE_OK, let ptr else { throw error }
        defer { transcribe_model_free(ptr) }
        var config = transcribe_vad_session_params()
        var session: OpaquePointer?
        transcribe_vad_session_params_init(&config)
        guard transcribe_vad_session_init(ptr, &config, &session) == TRANSCRIBE_OK, let session else {
            throw error
        }
        defer { transcribe_vad_session_free(session) }
        var params = transcribe_vad_params()
        transcribe_vad_params_init(&params)
        if aligned {
            // The packer pads once after merging neighbouring VAD regions.
            params.min_speech_ms = 100
            params.min_silence_ms = 100
            params.speech_pad_ms = 0
            params.max_speech_ms = 0
        } else {
            params.max_speech_ms = 21000
            params.speech_pad_ms = 90
            params.min_silence_ms = 350
        }
        transcribe_vad_set_abort_callback(session, { _ in Task.isCancelled }, nil)
        guard data.count / 4 <= Int(Int32.max) else {
            throw Issue(localized("Запись слишком длинная для Silero VAD. Разделите её на несколько файлов."))
        }
        let code = data.withUnsafeBytes { raw in
            transcribe_vad_run(session, raw.bindMemory(to: Float.self).baseAddress, Int32(data.count / 4), &params)
        }
        var result = transcribe_vad_result()
        transcribe_vad_result_init(&result)
        guard code == TRANSCRIBE_OK, transcribe_vad_get_result(session, &result) == TRANSCRIBE_OK else {
            throw error
        }
        var ranges = [Range<Int>]()
        for i in 0..<result.n_segments {
            var part = transcribe_vad_segment()
            transcribe_vad_segment_init(&part)
            guard transcribe_vad_get_segment(session, i, &part) == TRANSCRIBE_OK else { throw error }
            let a = max(ranges.last?.upperBound ?? 0, Int(part.start_sample))
            let b = min(data.count / 4, Int(part.end_sample))
            if b > a { ranges.append(a..<b) }
        }
        return ranges
    }

    static func diarizerConfig(speakerCount: Int?) throws -> OfflineDiarizerConfig {
        if let speakerCount, !Recording.speakerCounts.contains(speakerCount) {
            throw Issue(localized("Проверьте число спикеров в параметрах записи."))
        }
        // FluidAudio also filters reconstructed turns by this threshold. Its
        // one-second default drops short answers, even between long pauses.
        var config = OfflineDiarizerConfig.default
        config.embedding.minSegmentDurationSeconds = 0.15
        config.clustering.numSpeakers = speakerCount
        return config
    }

    static func speakerModel(storage: Storage, speakerCount: Int? = nil) async throws -> OfflineDiarizerManager {
        guard SpeechModel.voices.exists(in: storage) else {
            throw Issue(localized("Установите «Разделение по спикерам» в разделе «Модели»."))
        }
        try Task.checkCancellation()
        ModelHub.offlineMode = true
        let config = try diarizerConfig(speakerCount: speakerCount)
        let manager = OfflineDiarizerManager(config: config)
        let models = try await OfflineDiarizerModels.load(from: SpeechModel.voices.path(in: storage))
        try Task.checkCancellation()
        manager.initialize(models: models)
        return manager
    }

    static func diarize(
        _ data: Data, storage: Storage, speakerCount: Int?, progress: @escaping ProgressUpdate
    ) async throws -> [Turn] {
        progress(.voices, 0.38)
        if speakerCount == 1 {
            return [Turn(start: 0, end: data.count / 4, person: "S1")]
        }
        let measure = Measurements.shared.begin(.speakers, model: .voices)
        var finished = false
        defer {
            measure.end(
                finished ? .success : Task.isCancelled ? .cancelled : .failed,
                failure: .engine, mediaSeconds: Double(data.count) / 64000)
        }
        let manager = try await speakerModel(storage: storage, speakerCount: speakerCount)
        let result = try await manager.process(audioSource: MappedPCM(data: data), audioLoadingSeconds: 0) {
            i, n in
            progress(.voices, 0.38 + 0.12 * Double(i) / Double(max(n, 1)))
        }
        finished = true
        return result.segments.map {
            Turn(
                start: Int($0.startTimeSeconds * 16000), end: Int($0.endTimeSeconds * 16000), person: $0.speakerId)
        }
        .sorted { $0.start < $1.start }
    }
}
