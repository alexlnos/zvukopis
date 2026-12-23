import Foundation

/// A profile contains no playable audio, transcript, path or recording identifier.
package struct VoiceProfile: Codable, Identifiable, Equatable {
    package let id: UUID
    package var name: String
    fileprivate let vector: [Float]

    init(name: String, samples: [[Float]]) throws {
        guard !samples.isEmpty else { throw Issue(localized("Нужна реплика длиной хотя бы 2 секунды.")) }
        var sum = [Float](repeating: 0, count: 256)
        for sample in samples {
            let unit = try Self.normalized(sample)
            for i in unit.indices { sum[i] += unit[i] }
        }
        self.id = UUID()
        self.name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        vector = try Self.normalized(sum)
    }

    private static func normalized(_ input: [Float]) throws -> [Float] {
        let scale = sqrt(input.reduce(Float(0)) { $0 + $1 * $1 })
        guard input.count == 256, scale.isFinite, scale > 0.000001 else {
            throw Issue(localized("Голос неразборчив. Выберите другую реплику."))
        }
        return input.map { $0 / scale }
    }

    fileprivate func similarity(_ other: VoiceProfile) -> Float {
        zip(vector, other.vector).reduce(Float(0)) { $0 + $1.0 * $1.1 }
    }
}

package struct VoiceMatch: Identifiable, Equatable {
    package let id: Int
    package let name: String
    package let sample: Phrase
}

package struct VoiceLibrary: Codable, Equatable {
    private let format: String
    package private(set) var profiles: [VoiceProfile]
    package init() {
        format = "community-1-wespeaker-256-v1"
        profiles = []
    }

    private static func key(_ name: String) -> String {
        name.folding(options: [.caseInsensitive, .widthInsensitive], locale: Locale(identifier: "ru_RU"))
    }

    private func validate() throws {
        guard format == VoiceLibrary().format, Set(profiles.map(\.id)).count == profiles.count,
            profiles.allSatisfy({ profile in
                profile.vector.count == 256 && abs(profile.similarity(profile) - 1) < 0.001
            })
        else { throw Issue(localized("Формат библиотеки голосов не поддерживается. Файл не изменён.")) }
        guard
            profiles.allSatisfy({ p in
                !p.name.isEmpty && p.name.count <= 100 && p.name.rangeOfCharacter(from: .controlCharacters) == nil
                    && p.name != Transcript.unassignedLabel
            })
        else { throw Issue(localized("Введите имя длиной от 1 до 100 символов.")) }
        guard Set(profiles.map { Self.key($0.name) }).count == profiles.count else {
            throw Issue(localized("Такое имя уже есть. Уточните имя или фамилию."))
        }
    }

    package mutating func add(_ profile: VoiceProfile) throws {
        var next = self
        next.profiles.append(profile)
        try next.validate()
        self = next
    }
    package mutating func rename(_ id: UUID, to name: String) throws {
        guard let index = profiles.firstIndex(where: { $0.id == id }) else {
            throw Issue(localized("Голос уже удалён."))
        }
        var next = self
        next.profiles[index].name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        try next.validate()
        self = next
    }
    package mutating func remove(_ id: UUID) { profiles.removeAll { $0.id == id } }

    // Voice profiles are intentionally separate from Library.json, exports and
    // cloud requests. Only explicit enrollment writes this private local file.
    private static func location(_ storage: Storage) -> URL {
        storage.root.appending(path: "KnownVoices/Profiles.json")
    }
    package static func load(in storage: Storage) throws -> VoiceLibrary {
        let file = location(storage)
        guard FileManager.default.fileExists(atPath: file.path) else { return VoiceLibrary() }
        guard let book = try? JSONDecoder().decode(VoiceLibrary.self, from: Data(contentsOf: file)) else {
            throw Issue(localized("Не удалось открыть библиотеку голосов. Файл не изменён."))
        }
        try book.validate()
        return book
    }
    package func save(in storage: Storage) throws {
        try validate()
        let fm = FileManager.default
        let file = Self.location(storage)
        if profiles.isEmpty {
            if fm.fileExists(atPath: file.path) { try fm.removeItem(at: file) }
            return
        }
        var dir = file.deletingLastPathComponent()
        try fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var flags = URLResourceValues()
        flags.isExcludedFromBackup = true
        try dir.setResourceValues(flags)
        let tmp = dir.appending(path: UUID().uuidString)
        defer { try? fm.removeItem(at: tmp) }
        guard
            fm.createFile(
                atPath: tmp.path, contents: try JSONEncoder().encode(self), attributes: [.posixPermissions: 0o600])
        else { throw Issue(localized("Не удалось сохранить библиотеку голосов.")) }
        guard renameFile(tmp.path, file.path) else {
            throw Issue(localized("Не удалось заменить библиотеку голосов."))
        }
    }
    private func renameFile(_ source: String, _ target: String) -> Bool {
        Darwin.rename(source, target) == 0
    }

    /// Low scores, close runners-up and two tracks claiming the same profile
    /// require human judgment. Matching returns suggestions only.
    func suggestions(_ candidates: [Int: VoiceProfile], samples: [Int: Phrase]) -> [VoiceMatch] {
        var matches = [VoiceMatch]()
        for (speaker, query) in candidates {
            let scores = profiles.map { ($0.name, $0.similarity(query)) }.sorted { $0.1 > $1.1 }
            guard let first = scores.first, first.1 >= 0.65,
                scores.count == 1 || first.1 - scores[1].1 >= 0.1, let sample = samples[speaker]
            else { continue }
            matches.append(VoiceMatch(id: speaker, name: first.0, sample: sample))
        }
        let groups = Dictionary(grouping: matches, by: \.name)
        return matches.filter { groups[$0.name]?.count == 1 }.sorted { $0.id < $1.id }
    }
}

extension SpeakerAnalysis {
    package static func examples(for speaker: Int, in transcript: Transcript) -> [Phrase] {
        guard transcript.names.indices.contains(speaker), !transcript.isUnassigned(speaker) else { return [] }
        return Array(
            transcript.phrases.filter {
                $0.speaker == speaker && $0.start >= 0 && $0.end.isFinite && $0.end - $0.start >= 2
            }.sorted { a, b in
                let d1 = a.end - a.start
                let d2 = b.end - b.start
                return d1 == d2 ? a.start < b.start : d1 > d2
            }.prefix(3))
    }
    package static func sampleEnd(_ phrase: Phrase) -> Double {
        min(phrase.end, phrase.start + 8)
    }

    private static func profiles(
        _ record: Recording, storage: Storage, selections: [Int: [Phrase]]
    ) async throws -> [Int: VoiceProfile] {
        let keys = selections.keys.sorted()
        let spans = keys.flatMap { speaker in
            (selections[speaker] ?? []).map { $0.start..<sampleEnd($0) }
        }
        guard !spans.isEmpty else { throw Issue(localized("Нет подходящих реплик длиной от 2 секунд.")) }
        return try await withAudio(record, storage: storage) { data in
            let model = try await Recognition.speakerModel(storage: storage)
            let vectors = try await model.embedSpans(audioSource: MappedPCM(data: data), spans: spans)
            guard vectors.count == spans.count else {
                throw Issue(localized("Не удалось сравнить образцы голосов."))
            }
            var profiles = [Int: VoiceProfile]()
            var offset = 0
            for speaker in keys {
                guard let phrases = selections[speaker], !phrases.isEmpty else { continue }
                let end = offset + phrases.count
                profiles[speaker] = try VoiceProfile(name: "", samples: Array(vectors[offset..<end]))
                offset = end
            }
            return profiles
        }
    }

    package static func enroll(
        _ record: Recording, storage: Storage, speaker: Int, name: String, selected: Set<UUID>
    ) async throws -> VoiceProfile {
        let examples = examples(for: speaker, in: record.transcript).filter { selected.contains($0.id) }
        guard !examples.isEmpty, examples.count == selected.count else {
            throw Issue(localized("Выберите образцы одного спикера."))
        }
        let extracted = try await profiles(record, storage: storage, selections: [speaker: examples])
        guard var profile = extracted[speaker] else { throw Issue(localized("Не удалось обработать голос.")) }
        profile.name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return profile
    }

    package static func match(
        _ record: Recording, storage: Storage, library: VoiceLibrary
    ) async throws -> [VoiceMatch] {
        guard !library.profiles.isEmpty else { return [] }
        var selections = [Int: [Phrase]]()
        for i in record.transcript.names.indices {
            let samples = examples(for: i, in: record.transcript)
            if !samples.isEmpty { selections[i] = samples }
        }
        let extracted = try await profiles(record, storage: storage, selections: selections)
        let candidates = library.suggestions(extracted, samples: selections.compactMapValues(\.first))
        return candidates.filter { !record.transcript.names.contains($0.name) }
    }
}
