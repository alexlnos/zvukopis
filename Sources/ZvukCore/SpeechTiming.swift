import Foundation

// Input coordinates are 16 kHz PCM samples. SentencePiece emission times are
// local to one recognition window, not relative to the full recording.
enum SpeechTiming {
    static let rate = 16_000
    static let limit = 24 * rate
    static let padding = rate / 5
    static let mergeGap = 7 * rate / 10

    /// Pack short pauses and cut at the largest usable gap, keeping both
    /// neighbours. For continuous speech choose a quiet 100 ms region.
    static func windows(speech: [Range<Int>], count: Int, wave: Data) -> [Range<Int>] {
        guard count > 0, !speech.isEmpty else { return [] }
        var result: [Range<Int>] = []
        var i = 0
        while i < speech.count {
            let first = i
            var start = max(0, speech[i].lowerBound - padding)
            while i + 1 < speech.count && speech[i + 1].lowerBound - speech[i].upperBound <= mergeGap {
                i += 1
            }
            let end = min(count, speech[i].upperBound + padding)
            var next = first
            while end - start > limit {
                let upper = min(start + limit, end - 2 * rate)
                let lower = max(start + 2 * rate, upper - 8 * rate)
                var bestGap = 0
                var cut = upper
                while next < i {
                    let left = speech[next].upperBound
                    let right = speech[next + 1].lowerBound
                    let mid = (left + right) / 2
                    if mid > upper { break }
                    if mid >= lower, right - left >= bestGap {
                        bestGap = right - left
                        cut = mid
                    }
                    next += 1
                }
                if bestGap == 0 {
                    var best = Int.max
                    let begin = max(2, (lower + 319) / 320)
                    let finish = min(wave.count - 3, upper / 320)
                    if begin <= finish {
                        for frame in begin...finish {
                            var energy = 0
                            for j in (frame - 2)...(frame + 2) { energy += Int(wave[j]) }
                            if energy <= best {
                                best = energy
                                cut = frame * 320
                            }
                        }
                    }
                }
                result.append(start..<cut)
                start = cut
            }
            if end > start { result.append(start..<end) }
            i += 1
        }
        return result
    }

    struct Token {
        let text: String
        let startMS, endMS: Int
    }

    struct Word {
        var text: String
        var start, end: Int
    }

    // Preserve the model's formatted text (numbers, punctuation, case). If a
    // tokenizer changes the mapping, use the full segment instead of losing words.
    static func words(tokens: [Token], text: String, window: Range<Int>) -> [Word] {
        var words: [Word] = []
        var pending: Word?
        for token in tokens {
            let piece = token.text
            guard !piece.isEmpty else { continue }
            let startsWord = piece.hasPrefix("▁") || piece.hasPrefix(" ")
            if startsWord, let word = pending, !word.text.isEmpty {
                words.append(word)
                pending = nil
            }
            let part = startsWord ? String(piece.dropFirst()) : piece
            let a = window.lowerBound + token.startMS * 16
            let b = min(window.upperBound, window.lowerBound + token.endMS * 16)
            guard a >= window.lowerBound, b >= a else { return [] }
            if pending == nil { pending = Word(text: "", start: a, end: b) }
            pending?.text += part
            pending?.end = b
        }
        if let word = pending, !word.text.isEmpty { words.append(word) }
        let formatted = text.split(whereSeparator: \.isWhitespace)
        guard words.count == formatted.count else { return [] }
        for i in words.indices {
            if i > 0 && words[i].start < words[i - 1].start { return [] }
            words[i].text = String(formatted[i])
        }
        return words
    }

    static func person(for range: Range<Int>, in turns: ArraySlice<Turn>) -> String? {
        var best = 0
        var person: String?
        for turn in turns {
            let overlap = min(range.upperBound, turn.end) - max(range.lowerBound, turn.start)
            if overlap > best {
                person = turn.person
                best = overlap
            }
        }
        return person
    }

    // -1 is transient. A missing match must never consume a speaker number.
    static func speakerIndex(for person: String?, people: inout [String]) -> Int {
        guard let person else { return -1 }
        if let index = people.firstIndex(of: person) { return index }
        people.append(person)
        return people.count - 1
    }

    /// Recheck only unmatched phrases against the full timeline. An emission
    /// can fall just beyond a turn or its recognition window. Require a single
    /// nearby voice: don't guess across a pause or between two people.
    static func transcript(_ phrases: inout [Phrase], people: [String], turns: [Turn]) -> Transcript {
        var ids = people
        var unmatched = [Int]()
        var cursor = 0
        let margin = rate * 15 / 100
        for i in phrases.indices where phrases[i].speaker < 0 {
            let start = Int((phrases[i].start * Double(rate)).rounded()) - margin
            let end = Int((phrases[i].end * Double(rate)).rounded()) + margin
            while cursor < turns.count && turns[cursor].end <= start { cursor += 1 }
            let nearby = turns[cursor...].prefix(while: { $0.start < end }).filter { $0.end > start }
            if let voice = nearby.first?.person, nearby.allSatisfy({ $0.person == voice }) {
                phrases[i].speaker = speakerIndex(for: voice, people: &ids)
            } else {
                unmatched.append(i)
            }
        }
        var names = ids.indices.map { "Спикер \($0+1)" }
        if !unmatched.isEmpty {
            for i in unmatched { phrases[i].speaker = names.count }
            names.append(Transcript.unassignedLabel)
        }
        return Transcript(phrases, names: names)
    }

    static func phrases(
        words: [Word], window: Range<Int>, turns: ArraySlice<Turn>,
        diarize: Bool, people: inout [String]
    ) -> [Phrase] {
        guard !words.isEmpty else { return [] }
        var groups = [(first: Int, person: String?)]()
        var assignments = [String?]()
        for (i, word) in words.enumerated() {
            let next = i + 1 < words.count ? words[i + 1].start : window.upperBound
            let start = max(window.lowerBound, word.start - 1600)
            let end = min(window.upperBound, max(word.end, min(next, word.start + 4000)))
            assignments.append(diarize ? person(for: start..<max(start, end), in: turns) : nil)
        }
        for i in words.indices {
            let word = words[i]
            let closeBefore = i > 0 && word.start - words[i - 1].end <= rate / 3
            let closeAfter = i + 1 < words.count && words[i + 1].start - word.end <= rate / 3
            let assigned =
                assignments[i] ?? (closeBefore ? assignments[i - 1] : nil)
                ?? (closeAfter ? assignments[i + 1] : nil)
            guard let current = groups.last else {
                groups.append((i, assigned))
                continue
            }
            let previous = words[i - 1]
            let elapsed = word.start - words[current.first].start
            let change = assigned != nil && current.person != assigned
            let pause = word.start - previous.end
            let punctuation = previous.text.last.map { ".?!…".contains($0) } ?? false
            let breakHere =
                change || pause > rate * 8 / 10 || (punctuation && elapsed >= rate * 2)
                || elapsed >= rate * 9 || (elapsed >= rate * 5 && pause > rate / 3)
            if breakHere, elapsed >= rate / 8, word.start > previous.start {
                groups.append((i, assigned))
            }
        }
        var result = [Phrase]()
        for i in groups.indices {
            let group = groups[i]
            let first = group.first
            let next = i + 1 < groups.count ? groups[i + 1].first : words.count
            let slice = words[first..<next]
            // Token times are emission frames. Seek just before the first frame,
            // and share the gap between neighbouring phrases without overlap.
            let left = first == 0 ? window.lowerBound : seam(words[first - 1], words[first])
            let right = next == words.count ? window.upperBound : seam(words[next - 1], words[next])
            let start = max(left, words[first].start - 3200)
            let end = min(right, words[next - 1].end + 3840)
            guard end > start else { return [] }
            var p = Phrase(
                start: Double(start) / Double(rate), end: Double(end) / Double(rate),
                speaker: diarize ? speakerIndex(for: group.person, people: &people) : 0,
                text: slice.map(\.text).joined(separator: " "))
            p.wordStarts = slice.map { Double($0.start) / Double(rate) }
            result.append(p)
        }
        return result
    }

    private static func seam(_ left: Word, _ right: Word) -> Int {
        let center = (left.end + right.start) / 2
        return min(right.start, max(left.start + 1, min(center, right.start - 1280)))
    }
}
