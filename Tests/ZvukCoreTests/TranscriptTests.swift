import XCTest

@testable import ZvukCore

final class TranscriptTests: XCTestCase {
    var sample: Transcript {
        Transcript(
            [
                Phrase(start: 0, end: 4, text: "Ну, давайте проверим текст."),
                Phrase(start: 4.5, end: 8, speaker: 1, text: "Хорошо."),
            ], names: ["Анна", "Олег"])
    }
    func testEditing() throws {
        var t = sample
        let original = t
        XCTAssertNil(t.index(at: 4))
        try t.split(at: 2)
        XCTAssertEqual(t.index(at: 2), 1)
        t.merge(0)
        XCTAssertEqual(t, original)
        XCTAssertEqual(t.phrases[0].text, "Ну, давайте проверим текст.")
        t.move(1, start: true, to: 0, duration: 8)
        XCTAssertEqual(t.phrases[1].start, 4)
        XCTAssertThrowsError(try t.split(at: 0))
    }
    func testFineAdjustmentStopsAtNeighbours() {
        var t = sample
        t.move(0, start: false, to: t.phrases[0].end + 0.05, duration: 8)
        t.move(1, start: true, to: t.phrases[1].start - 0.05, duration: 8)
        XCTAssertEqual(clock(t.phrases[0].end, milliseconds: true), "00:00:04.050")
        XCTAssertEqual(clock(t.phrases[1].start, milliseconds: true), "00:00:04.450")
        t.move(0, start: false, to: 6, duration: 8)
        XCTAssertEqual(t.phrases[0].end, t.phrases[1].start)
        XCTAssertEqual(t.index(at: t.phrases[0].end), 1)
    }
    func testMergeSpeakerKeepsEditsTimesAndOtherPeople() throws {
        var t = Transcript(
            [
                Phrase(start: 0, end: 1, speaker: 0, text: "Добрый день."),
                Phrase(start: 1.4, end: 2, speaker: 1, text: "Да."),
                Phrase(start: 3, end: 4, speaker: 2, text: "Привет!"),
                Phrase(start: 5, end: 7, speaker: 1, text: "Слушаю."),
            ],
            names: ["Марина", "Спикер 2", "Олег"])
        t.phrases[0].wordStarts = [0.1, 0.6]
        t.phrases[1].wordStarts = [1.5]
        let original = t
        XCTAssertEqual(t.mergeSpeaker(1, into: 0), 0)
        XCTAssertEqual(t.names, ["Марина", "Олег"])
        XCTAssertEqual(t.phrases.map(\.speaker), [0, 0, 1, 0])
        for (before, after) in zip(original.phrases, t.phrases) {
            var expected = before
            expected.speaker = after.speaker
            XCTAssertEqual(after, expected)
        }
        XCTAssertEqual(t, try JSONDecoder().decode(Transcript.self, from: JSONEncoder().encode(t)))
        var r = Recording(source: URL(fileURLWithPath: "/sample.mp4"))
        r.transcript = t
        var options = ExportOptions()
        options.format = .json
        let json = try JSONSerialization.jsonObject(with: Data(options.render(r).utf8)) as? [String: Any]
        let segments = try XCTUnwrap(json?["segments"] as? [[String: Any]])
        XCTAssertEqual(segments.compactMap { $0["speaker"] as? String }, ["S1", "S1", "S2", "S1"])
        XCTAssertEqual(
            segments.compactMap { $0["speaker_name"] as? String }, ["Марина", "Марина", "Олег", "Марина"])
        XCTAssertFalse(t.textForProtocol(masked: true).contains("Спикер 3"))
    }

    func testMergeEarlierSpeakerIntoLaterAndRenumberDefaults() {
        var t = Transcript(
            [0, 1, 2, 3].map { Phrase(start: Double($0), end: Double($0 + 1), speaker: $0, text: "Да.") },
            names: ["Без подписи", "Спикер 2", "Елена", "Спикер 4"])
        XCTAssertEqual(t.mergeSpeaker(0, into: 1), 0)
        XCTAssertEqual(t.names, ["Спикер 1", "Елена", "Спикер 3"])
        XCTAssertEqual(t.phrases.map(\.speaker), [0, 0, 1, 2])
        XCTAssertEqual(t.mergeSpeaker(1, into: 2), 1)
        XCTAssertEqual(t.names, ["Спикер 1", "Елена"])
        XCTAssertEqual(t.phrases.map(\.speaker), [0, 0, 1, 1])
        XCTAssertEqual(t.mergeSpeaker(1, into: 0), 0)
        XCTAssertEqual(t.names, ["Елена"])
        XCTAssertTrue(t.phrases.allSatisfy { $0.speaker == 0 })
    }

    func testMergeChoosesDestinationNameAndIgnoresInvalidSelections() {
        var t = sample
        let before = t
        XCTAssertNil(t.mergeSpeaker(0, into: 0))
        XCTAssertNil(t.mergeSpeaker(0, into: 2))
        XCTAssertNil(t.mergeSpeaker(-1, into: 0))
        XCTAssertEqual(t, before)
        XCTAssertEqual(t.mergeSpeaker(0, into: 1), 0)
        XCTAssertEqual(t.names, ["Олег"])
        XCTAssertEqual(t.phrases.map(\.speaker), [0, 0])
        XCTAssertNil(t.mergeSpeaker(0, into: 1))
    }
    func testUnknownIsNotAnotherParticipant() throws {
        var r = Recording(source: URL(fileURLWithPath: "/sample.mp4"))
        r.transcript = sample
        r.transcript.names.append(Transcript.unassignedLabel)
        r.transcript.phrases[0].speaker = 2
        XCTAssertTrue(r.transcript.textForProtocol(masked: true).contains("Без подписи:"))
        var opts = ExportOptions()
        opts.format = .json
        XCTAssertFalse(try opts.render(r).contains("S3"))
        r.transcript.removeEmptyUnassignedTrack()
        XCTAssertEqual(r.transcript.names.count, 3)
        r.transcript.phrases[0].speaker = 0
        r.transcript.removeEmptyUnassignedTrack()
        XCTAssertEqual(r.transcript.names, ["Анна", "Олег"])
    }
    func testExports() throws {
        var r = Recording(source: URL(fileURLWithPath: "/demo.m4a"))
        r.transcript = sample
        var opts = ExportOptions()
        opts.clean = true
        opts.timecodes = false
        XCTAssertEqual(try opts.render(r), "Анна: давайте проверим текст.\nОлег: Хорошо.\n")
        opts.format = .srt
        XCTAssertTrue(try opts.render(r).contains("00:00:04,500 --> 00:00:08,000"))
        opts.format = .vtt
        XCTAssertTrue(try opts.render(r).hasPrefix("WEBVTT\n\n00:00:00.000"))
        opts.format = .json
        opts.speakers = false
        let json = try opts.render(r)
        XCTAssertFalse(json.contains("Анна"))
        XCTAssertFalse(json.contains("start_ms"))
        XCTAssertFalse(r.transcript.textForProtocol(masked: true).contains("Анна"))
    }
}
