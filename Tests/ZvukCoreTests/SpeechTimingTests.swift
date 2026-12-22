import XCTest

@testable import ZvukCore

final class SpeechTimingTests: XCTestCase {
    private let rate = SpeechTiming.rate

    func testShortTurnsSurviveAndSpeakerHintIsOptional() throws {
        let defaults = try Recognition.diarizerConfig(speakerCount: nil)
        XCTAssertNil(defaults.clustering.numSpeakers)
        XCTAssertEqual(defaults.embedding.minSegmentDurationSeconds, 0.15)
        XCTAssertEqual(try Recognition.diarizerConfig(speakerCount: 2).clustering.numSpeakers, 2)
        XCTAssertThrowsError(try Recognition.diarizerConfig(speakerCount: 0))
        XCTAssertThrowsError(try Recognition.diarizerConfig(speakerCount: Int.max))
    }

    func testAttributionToleratesSmallOffsetsAndDoesNotGuessBetweenVoices() {
        let turns = [
            Turn(start: rate, end: rate * 2, person: "A"),
            Turn(start: rate * 3, end: rate * 4, person: "B"),
            Turn(start: rate * 4 + 4000, end: rate * 5, person: "A"),
        ]
        var phrases = [
            Phrase(start: 0.1, end: 0.2, speaker: -1, text: "Эй."),
            Phrase(start: 0.6, end: 0.95, speaker: -1, text: "Да?"),
            Phrase(start: 2.02, end: 2.22, speaker: -1, text: "Ага."),
            Phrase(start: 3.2, end: 3.9, speaker: 1, text: "Нет."),
            Phrase(start: 4.03, end: 4.21, speaker: -1, text: "Да."),
        ]
        let t = SpeechTiming.transcript(&phrases, people: ["A", "B"], turns: turns)
        XCTAssertEqual(t.names, ["Спикер 1", "Спикер 2", "Без подписи"])
        XCTAssertEqual(t.phrases.map(\.speaker), [2, 0, 0, 1, 2])
        XCTAssertTrue(t.phrases.allSatisfy { t.names.indices.contains($0.speaker) })
    }

    func testUnknownAtBeginningDoesNotConsumeSpeakerNumberOrCrossLongPause() {
        var people = [String]()
        let turns = [Turn(start: rate * 2, end: rate * 3, person: "X")]
        let words = [
            SpeechTiming.Word(text: "Алло?", start: 3000, end: 6000),
            SpeechTiming.Word(text: "Слушаю.", start: rate * 2 + 4000, end: rate * 2 + 8000),
        ]
        var rows = SpeechTiming.phrases(
            words: words, window: 0..<rate * 3, turns: turns[...], diarize: true, people: &people)
        let t = SpeechTiming.transcript(&rows, people: people, turns: turns)
        XCTAssertEqual(t.names, ["Спикер 1", "Без подписи"])
        XCTAssertEqual(t.phrases.map(\.speaker), [1, 0])
        XCTAssertEqual(t.phrases.map(\.text), words.map(\.text))
    }

    func testSilencePaddingAndPausePacking() {
        XCTAssertTrue(SpeechTiming.windows(speech: [], count: rate, wave: Data()).isEmpty)
        let segments = [500..<16000, 21000..<32000, 55000..<63200]
        let packed = SpeechTiming.windows(speech: segments, count: 64000, wave: Data())
        XCTAssertEqual(packed, [0..<35200, 51800..<64000])
        let long = [0..<300000, 308000..<360000, 362000..<450000]
        let split = SpeechTiming.windows(speech: long, count: 450000, wave: Data())
        XCTAssertEqual(split, [0..<304000, 304000..<450000])
    }

    func testContinuousSpeechKeepsAllSamplesIncludingShortTail() {
        let limit = SpeechTiming.limit
        for count in [limit, limit + 1, limit * 2 - 1, limit * 4 + 900] {
            let result = SpeechTiming.windows(
                speech: [0..<count], count: count, wave: Data(repeating: 40, count: count / 320))
            XCTAssertEqual(result.first?.lowerBound, 0)
            XCTAssertEqual(result.last?.upperBound, count)
            XCTAssertEqual(result.reduce(0) { $0 + $1.count }, count)
            XCTAssertTrue(result.allSatisfy { $0.count <= limit && $0.count >= 2 * rate })
            XCTAssertTrue(zip(result, result.dropFirst()).allSatisfy { $0.upperBound == $1.lowerBound })
        }
    }

    func testWordAlignmentUsesAbsoluteTimeAndPreservesFormattedText() {
        let tokens = [
            SpeechTiming.Token(text: "▁Нач", startMS: 200, endMS: 240),
            SpeechTiming.Token(text: "нём", startMS: 560, endMS: 600),
            SpeechTiming.Token(text: "▁в", startMS: 680, endMS: 720),
            SpeechTiming.Token(text: "▁", startMS: 800, endMS: 840),
            SpeechTiming.Token(text: "6", startMS: 850, endMS: 890),
            SpeechTiming.Token(text: ".", startMS: 980, endMS: 1020),
            SpeechTiming.Token(text: "▁OK", startMS: 1600, endMS: 1640),
            SpeechTiming.Token(text: "!", startMS: 1800, endMS: 1840),
        ]
        let window = rate..<(rate * 3)
        let text = "Начнём в 6. OK!"
        let words = SpeechTiming.words(tokens: tokens, text: text, window: window)
        XCTAssertEqual(words.map(\.text), ["Начнём", "в", "6.", "OK!"])
        XCTAssertEqual(words.first?.start, rate + 3200)
        XCTAssertTrue(SpeechTiming.words(tokens: tokens, text: "Только часть", window: window).isEmpty)
        let turns = [
            Turn(start: rate, end: rate * 2, person: "one"), Turn(start: rate * 2, end: rate * 3, person: "two"),
        ]
        var people = [String]()
        let lines = SpeechTiming.phrases(
            words: words, window: window, turns: turns[...], diarize: true, people: &people)
        XCTAssertEqual(lines.map(\.text), ["Начнём в 6.", "OK!"])
        XCTAssertEqual(lines.map(\.speaker), [0, 1])
        XCTAssertEqual(people, ["one", "two"])
        XCTAssertLessThanOrEqual(lines.first?.end ?? 10, lines.last?.start ?? 0)
    }

    func testEditorSplitsOnWordStartsAndDropsStaleAlignment() throws {
        var p = Phrase(start: 0, end: 6, text: "Очень длинное первое предложение.")
        p.wordStarts = [0.1, 0.35, 0.8, 1.5]
        var t = Transcript([p])
        try t.split(at: 1.4)
        XCTAssertEqual(t.phrases.map(\.text), ["Очень длинное первое", "предложение."])
        t.merge(0)
        XCTAssertEqual(t.phrases, [p])
        t.phrases[0].text = "Исправленный текст."
        XCTAssertNil(t.phrases[0].wordStarts)
    }

    func testMappedPCMReadsOnlyRequestedFrames() throws {
        let source = MappedPCM(data: [Float(0.1), 0.25, 0.4, 0.5].withUnsafeBytes { Data($0) })
        var dest = [Float](repeating: 0, count: 4)
        try dest.withUnsafeMutableBufferPointer { b in
            try source.copySamples(into: XCTUnwrap(b.baseAddress), offset: 2, count: 4)
        }
        XCTAssertEqual(dest, [0.4, 0.5, 0, 0])
    }
}
