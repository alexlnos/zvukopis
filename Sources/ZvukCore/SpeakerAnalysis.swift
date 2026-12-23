import Foundation

/// An analysis is a proposal. The editor owns confirmation, undo and persistence.
package struct SpeakerProposal {
    package let original: Transcript
    package let result: Transcript
    package let changed: [Int]
    package let protectedCount: Int
    package var speakerCount: Int { result.names.indices.filter { !result.isUnassigned($0) }.count }
    // Partial application is safe only when both results address the same
    // tracks. Splitting or compacting the roster changes the meaning of IDs.
    package var allowsSelection: Bool { !original.names.isEmpty && result.names == original.names }
    package func accepting(_ indices: Set<Int>) -> Transcript {
        guard allowsSelection else { return result }
        guard changed.contains(where: indices.contains) else { return original }
        var chosen = result
        for i in changed where !indices.contains(i) { chosen.phrases[i] = original.phrases[i] }
        return chosen
    }
}

package enum SpeakerAnalysis {
    package typealias Progress = @Sendable (Double) -> Void

    /// Only the managed copy is read. No ASR weights, source file, waveform generation
    /// or media transcoding are involved. The decoded signal is private and temporary.
    static func withAudio<Value>(
        _ record: Recording, storage: Storage, operation: (Data) async throws -> Value
    ) async throws -> Value {
        try Task.checkCancellation()
        guard record.status == .ready, let media = record.media, let url = storage.copy(record),
            let identity = try? FileIdentity(url), identity.size == media.copy.size,
            try checksum(url) == media.copyDigest
        else {
            throw Issue(localized("Копия записи недоступна или изменилась. Разметка сохранена без изменений."))
        }
        let fm = FileManager.default
        let work = fm.temporaryDirectory.appending(path: "Zvukopis-\(UUID().uuidString)")
        try fm.createDirectory(
            at: work, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: work) }
        let raw = work.appending(path: "audio.f32")
        try await Media.extract(url, into: raw)
        try Task.checkCancellation()
        guard try FileIdentity(url) == identity else {
            throw Issue(localized("Копия изменилась во время анализа."))
        }
        let samples = try Data(contentsOf: raw, options: .alwaysMapped)
        guard samples.count >= 640 else { throw Issue(localized("В копии записи нет звука.")) }
        // The mapping stays valid on macOS after unlinking the temporary file.
        try fm.removeItem(at: raw)
        let value = try await operation(samples)
        try Task.checkCancellation()
        return value
    }

    package static func reanalyze(
        _ record: Recording, storage: Storage, speakerCount: Int?, keepManual: Bool,
        progress: @escaping Progress
    ) async throws -> SpeakerProposal {
        guard !record.transcript.phrases.isEmpty else { throw Issue(localized("В записи нет реплик.")) }
        if speakerCount != 1 && !SpeechModel.voices.exists(in: storage) {
            throw Issue(localized("В разделе «Модели» установите «Разделение по спикерам»."))
        }
        progress(0.02)
        return try await withAudio(record, storage: storage) { samples in
            progress(0.12)
            let turns = try await Recognition.diarize(
                samples, storage: storage, speakerCount: speakerCount
            ) { _, value in
                progress(0.12 + 0.77 * min(1, max(0, (value - 0.38) / 0.12)))
            }
            try Task.checkCancellation()
            progress(0.94)
            let proposal = try propose(record.transcript, turns: turns, keepManual: keepManual)
            progress(1)
            return proposal
        }
    }

    // Reuse the original phrase boundaries, including hand-edited ones. Each
    // timestamp votes once; without word timings use overlap duration instead.
    private static func owner(_ phrase: Phrase, turns: ArraySlice<Turn>, range: Range<Int>) -> String? {
        let rate = Double(SpeechTiming.rate)
        var weights = [String: Int]()
        if let times = phrase.wordStarts {
            for time in times where time >= phrase.start && time < phrase.end {
                let frame = Int((time * rate).rounded())
                let probe = max(range.lowerBound, frame - 1600)..<min(range.upperBound, frame + 4000)
                if let who = SpeechTiming.person(for: probe, in: turns) {
                    weights[who, default: 0] += 1
                }
            }
        }
        if weights.isEmpty {
            for turn in turns {
                let overlap = min(turn.end, range.upperBound) - max(turn.start, range.lowerBound)
                if overlap > 0 { weights[turn.person, default: 0] += overlap }
            }
        }
        if let best = weights.values.max() {
            let winners = weights.filter { $0.value == best }
            return winners.count == 1 ? winners.first?.key : nil
        }
        let nearby = Set(turns.map(\.person))
        return nearby.count == 1 ? nearby.first : nil
    }

    static func propose(_ old: Transcript, turns: [Turn], keepManual: Bool) throws -> SpeakerProposal {
        let rate = Double(SpeechTiming.rate)
        let margin = SpeechTiming.rate * 15 / 100
        var cursor = 0
        var owners = [String?]()
        var voices = [String]()
        var support = [String: [Int: Double]]()
        for phrase in old.phrases {
            try Task.checkCancellation()
            guard phrase.start.isFinite, phrase.end.isFinite, phrase.start >= 0,
                phrase.end > phrase.start, phrase.end < Double(Int.max / 2) / rate,
                old.names.isEmpty || old.names.indices.contains(phrase.speaker)
            else { throw Issue(localized("Проверьте границы и авторов реплик.")) }
            let range = Int((phrase.start * rate).rounded())..<Int((phrase.end * rate).rounded())
            let lo = range.lowerBound - margin
            while cursor < turns.count && turns[cursor].end <= lo { cursor += 1 }
            let nearby = turns[cursor...].prefix { $0.start < range.upperBound + margin }.filter { $0.end > lo }
            let voice = owner(phrase, turns: nearby[...], range: range)
            owners.append(voice)
            guard let voice else { continue }
            if !voices.contains(voice) { voices.append(voice) }
            if !old.names.isEmpty, !old.isUnassigned(phrase.speaker) {
                support[voice, default: [:]][phrase.speaker, default: 0] += phrase.end - phrase.start
            }
        }
        guard !voices.isEmpty else {
            throw Issue(localized("Не удалось определить голоса. Прежняя разметка сохранена."))
        }

        // Model labels are local to the run. Carry over a previous name only on a
        // clear majority, and never give one name to two new clusters.
        var claims = [(voice: String, index: Int, seconds: Double)]()
        for voice in voices {
            guard let scores = support[voice], let best = scores.max(by: { $0.value < $1.value }),
                best.value >= scores.values.reduce(0, +) * 0.6
            else { continue }
            claims.append((voice, best.key, best.value))
        }
        var mapped = [String: Int]()
        var taken = Set<Int>()
        for claim in claims.sorted(by: { $0.seconds > $1.seconds }) where taken.insert(claim.index).inserted {
            mapped[claim.voice] = claim.index
        }
        var names = old.names
        var rows = old.phrases
        var kept = 0
        for i in rows.indices {
            if keepManual, rows[i].manualSpeaker == true, !old.names.isEmpty {
                kept += 1
                continue
            }
            rows[i].manualSpeaker = nil
            if let voice = owners[i] {
                if mapped[voice] == nil {
                    mapped[voice] = names.count
                    names.append("")
                }
                if let id = mapped[voice] { rows[i].speaker = id }
            } else {
                let id = names.firstIndex(of: Transcript.unassignedLabel) ?? names.count
                if id == names.count { names.append(Transcript.unassignedLabel) }
                rows[i].speaker = id
            }
        }
        let used = Set(rows.map(\.speaker))
        let order =
            names.indices.filter { used.contains($0) && names[$0] != Transcript.unassignedLabel }
            + names.indices.filter { used.contains($0) && names[$0] == Transcript.unassignedLabel }
        var remap = [Int: Int]()
        var compact = [String]()
        for index in order {
            remap[index] = compact.count
            let name = names[index]
            compact.append(name.isEmpty || name == "Спикер \(index+1)" ? "Спикер \(compact.count+1)" : name)
        }
        for i in rows.indices {
            guard let id = remap[rows[i].speaker] else {
                throw Issue(localized("Не удалось сопоставить спикеров."))
            }
            rows[i].speaker = id
        }
        let result = Transcript(rows, names: compact)
        let changed = rows.indices.filter { i in
            let before = old.phrases[i].speaker
            return rows[i].speaker != before || old.label(before) != result.label(rows[i].speaker)
        }
        return SpeakerProposal(original: old, result: result, changed: changed, protectedCount: kept)
    }
}
