import CryptoKit
import Foundation

package struct Issue: LocalizedError {
    package let message: String
    package init(_ message: String) { self.message = message }
    package var errorDescription: String? { message }
}

package func clock(_ seconds: Double, milliseconds: Bool = false) -> String {
    let ms = max(0, Int((seconds * 1000).rounded()))
    let t = ms / 1000
    let prefix = milliseconds || t >= 3600 ? String(format: "%02d:", t / 3600) : ""
    return prefix + String(format: "%02d:%02d", t / 60 % 60, t % 60)
        + (milliseconds ? String(format: ".%03d", ms % 1000) : "")
}

package func bytes(_ count: Int64) -> String {
    ByteCountFormatter.string(fromByteCount: count, countStyle: .file)
}

package func checksum(_ url: URL) throws -> String {
    var hash = SHA256()
    let handle = try FileHandle(forReadingFrom: url)
    defer { try? handle.close() }
    while let data = try handle.read(upToCount: 1 << 20), !data.isEmpty {
        try Task.checkCancellation()
        hash.update(data: data)
    }
    return hash.finalize().map { String(format: "%02x", $0) }.joined()
}

package struct Project: Codable, Identifiable, Hashable {
    package let id: UUID
    package var name: String
    package var color: Int
    package init(name: String, color: Int) {
        self.id = UUID()
        self.name = name
        self.color = color
    }
}

package enum Stage: String, Codable {
    case draft = "Черновик"
    case queued = "В очереди"
    case preparing = "Подготовка звука"
    case encoding = "Сжатие"
    case verifying = "Проверка копии"
    case voices = "Спикеры"
    case transcribing = "Распознавание"
    case ready = "Готово"
    case failed = "Ошибка"
    case cancelled = "Отменено"
    package var working: Bool { [.preparing, .encoding, .verifying, .voices, .transcribing].contains(self) }
}

package struct Phrase: Codable, Identifiable, Equatable {
    package let id: UUID
    package var start, end: Double
    package var speaker: Int
    // Optional for recordings created before manual assignments were tracked.
    package var manualSpeaker: Bool?
    package var text: String {
        didSet { if text != oldValue { wordStarts = nil } }
    }
    // Optional so older recordings remain readable. Manual edits invalidate alignment.
    package var wordStarts: [Double]?
    package init(start: Double, end: Double, speaker: Int = 0, text: String) {
        self.id = UUID()
        self.start = start
        self.end = end
        self.speaker = speaker
        self.text = text
    }
}

package struct Transcript: Codable, Equatable {
    // Older libraries also use this reserved label for unattributed speech.
    package static let unassignedLabel = "Без подписи"
    package var phrases: [Phrase]
    package var names: [String]
    package init(_ phrases: [Phrase] = [], names: [String] = []) {
        self.phrases = phrases
        self.names = names
    }
    package func label(_ index: Int, masked: Bool = false) -> String {
        guard !names.isEmpty else { return "" }
        if isUnassigned(index) { return Self.unassignedLabel }
        return !masked && names.indices.contains(index) && !names[index].isEmpty
            ? names[index] : "Спикер \(index+1)"
    }

    package func isUnassigned(_ index: Int) -> Bool {
        names.indices.contains(index) && names[index] == Self.unassignedLabel
    }

    /// Reassign every phrase of a track without joining adjacent utterances.
    /// Keep the destination's custom name, or the source name when only it was edited.
    @discardableResult
    package mutating func mergeSpeaker(_ source: Int, into target: Int, manual: Bool = false) -> Int? {
        guard source != target, names.indices.contains(source), names.indices.contains(target),
            phrases.allSatisfy({ names.indices.contains($0.speaker) })
        else { return nil }
        func customName(_ i: Int) -> String? {
            let name = names[i]
            return name.isEmpty || isUnassigned(i) || name == "Спикер \(i+1)" ? nil : name
        }
        let name = customName(target) ?? customName(source)
        let destination = target > source ? target - 1 : target
        for i in phrases.indices {
            let old = phrases[i].speaker
            if manual && (old == source || old == target) { phrases[i].manualSpeaker = true }
            if old == source {
                phrases[i].speaker = destination
            } else if old > source {
                phrases[i].speaker = old - 1
            }
        }
        for i in names.indices where i > source && names[i] == "Спикер \(i+1)" {
            names[i] = "Спикер \(i)"
        }
        names.remove(at: source)
        names[destination] = name ?? "Спикер \(destination+1)"
        return destination
    }

    package mutating func removeEmptyUnassignedTrack() {
        guard let index = names.firstIndex(of: Self.unassignedLabel), names.count > 1,
            !phrases.contains(where: { $0.speaker == index })
        else { return }
        mergeSpeaker(index, into: index == 0 ? 1 : 0)
    }
    package func index(at time: Double) -> Int? {
        var lo = 0
        var hi = phrases.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if phrases[mid].end <= time { lo = mid + 1 } else { hi = mid }
        }
        return lo < phrases.count && phrases[lo].start <= time ? lo : nil
    }
    package mutating func move(_ index: Int, start: Bool, to time: Double, duration: Double) {
        guard phrases.indices.contains(index), time.isFinite else { return }
        let current = phrases[index]
        let minTime = index == 0 ? 0 : phrases[index - 1].end
        let maxTime = index + 1 < phrases.count ? phrases[index + 1].start : duration
        if start {
            phrases[index].start = max(minTime, min(time, current.end - 0.12))
        } else {
            phrases[index].end = min(maxTime, max(time, current.start + 0.12))
        }
    }
    package mutating func split(at time: Double) throws {
        guard let i = index(at: time), time - phrases[i].start >= 0.15, phrases[i].end - time >= 0.15
        else { throw Issue("Поставьте курсор внутри реплики.") }
        let p = phrases[i]
        let words = p.text.split(whereSeparator: \.isWhitespace)
        guard words.count >= 2 else { throw Issue("Для разделения нужны хотя бы два слова.") }
        let k: Int
        if let times = p.wordStarts, times.count == words.count {
            k = min(words.count - 1, max(1, times.prefix(while: { $0 < time }).count))
        } else {
            k = min(
                words.count - 1,
                max(1, Int((Double(words.count) * (time - p.start) / (p.end - p.start)).rounded())))
        }
        phrases[i].text = words[..<k].joined(separator: " ")
        phrases[i].end = time
        phrases.insert(
            Phrase(
                start: time, end: p.end, speaker: p.speaker,
                text: words[k...].joined(separator: " ")), at: i + 1)
        phrases[i + 1].manualSpeaker = p.manualSpeaker
        if let times = p.wordStarts, times.count == words.count {
            phrases[i].wordStarts = Array(times.prefix(k))
            phrases[i + 1].wordStarts = Array(times.dropFirst(k))
        }
    }
    package mutating func merge(_ index: Int) {
        guard phrases.indices.contains(index), phrases.indices.contains(index + 1) else { return }
        let next = phrases.remove(at: index + 1)
        if next.manualSpeaker == true || next.speaker != phrases[index].speaker {
            phrases[index].manualSpeaker = true
        }
        let starts = phrases[index].wordStarts
        phrases[index].end = next.end
        phrases[index].text += " " + next.text
        if let starts, let following = next.wordStarts { phrases[index].wordStarts = starts + following }
    }

    package func textForProtocol(masked: Bool) -> String {
        phrases.map { line in
            let prefix = names.isEmpty ? "" : label(line.speaker, masked: masked) + ": "
            return "[\(clock(line.start))] \(prefix)\(line.text)"
        }.joined(separator: "\n")
    }
}

package struct Recording: Identifiable, Codable {
    package static let speakerCounts = 1...12
    package let id: UUID
    package var title: String
    package let created: Date
    package var source: URL
    package var projectID: UUID?
    package var model: SpeechModel
    package var language: String
    package var diarize, wantsMinutes: Bool
    package var speakerCount: Int?
    package var status: Stage = .draft
    package var failure: String?
    package var media: MediaInfo?
    // Native recordings have a single managed file and no external original.
    package var capture: MeetingSource?
    package var transcript = Transcript()
    package var minutes: Minutes?
    package var chat: [ChatExchange]?
    package var minutesStale = false
    package var originalMoved = false
    package var canTranscribeCapture: Bool {
        capture != nil && media != nil && transcript.phrases.isEmpty
            && (status == .ready || status == .cancelled || status == .failed)
    }

    package init(
        source: URL, projectID: UUID? = nil, model: SpeechModel = .gigaAM, language: String = "ru",
        diarize: Bool = false, wantsMinutes: Bool = false
    ) {
        id = UUID()
        created = Date()
        self.source = source
        title = source.deletingPathExtension().lastPathComponent
        self.projectID = projectID
        self.model = model
        self.language = language
        self.diarize = diarize
        self.wantsMinutes = wantsMinutes
    }
    package func matches(_ q: String) -> Bool {
        q.isEmpty || title.localizedCaseInsensitiveContains(q)
            || transcript.phrases.contains { $0.text.localizedCaseInsensitiveContains(q) }
    }
}

package struct Library: Codable {
    package var projects: [Project] = []
    package var recordings: [Recording] = []
    package var selectedModel: SpeechModel?
    package var hasSeenGigaAM4: Bool?
    package var provider: Provider = .codex
    package var assistantSettings: [String: AssistantSettings]?
    package var initialized = false
    package init() {}
    package mutating func removeProject(_ id: UUID) {
        projects.removeAll { $0.id == id }
        for i in recordings.indices where recordings[i].projectID == id { recordings[i].projectID = nil }
    }
}

package struct Storage {
    package let root: URL
    package init(root: URL = URL.applicationSupportDirectory.appending(path: "ru.zvukopis.mac")) {
        self.root = root
    }
    package var models: URL { root.appending(path: "Models") }
    package func folder(_ id: UUID) -> URL { root.appending(path: "Media/\(id.uuidString)") }
    package func copy(_ recording: Recording) -> URL? {
        guard let media = recording.media, media.filename == (media.filename as NSString).lastPathComponent,
            media.filename.hasPrefix("media.")
        else { return nil }
        return folder(recording.id).appending(path: media.filename)
    }
    package func wave(_ id: UUID) -> URL { folder(id).appending(path: "wave.bin") }
    private var index: URL { root.appending(path: "Library.json") }
    package func load() throws -> Library {
        try FileManager.default.createDirectory(
            at: models, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        guard FileManager.default.fileExists(atPath: index.path) else { return Library() }
        var library = try JSONDecoder().decode(Library.self, from: Data(contentsOf: index))
        for i in library.recordings.indices where library.recordings[i].status.working {
            library.recordings[i].status = .queued
        }
        return library
    }
    package func save(_ library: Library) throws {
        try JSONEncoder().encode(library).write(to: index, options: .atomic)
    }
}
