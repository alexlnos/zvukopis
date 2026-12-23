import XCTest

@testable import ZvukCore
@testable import Zvukopis

final class PhraseSelectionTests: XCTestCase {
    private var sample: Transcript {
        Transcript(
            (0..<6).map { i in
                var phrase = Phrase(start: Double(i), end: Double(i) + 0.75, speaker: i == 3 ? 1 : 0, text: "\(i)")
                phrase.wordStarts = [phrase.start + 0.05]
                return phrase
            }, names: ["Анна", "Олег"])
    }

    func testPicksAreExplicitAndGapsNeverMergeSilently() throws {
        var picks: PhraseSelection?
        func choose(_ change: PhraseSelection.Change) {
            picks = PhraseSelection.changing(picks, by: change, current: 4, count: 6)
        }
        choose(.begin)
        XCTAssertEqual(picks?.indices.count, 0)
        choose(.toggle(3))
        XCTAssertNil(picks?.mergeRange)
        choose(.click(1, modifiers: .command))
        XCTAssertEqual(picks?.indices, IndexSet([1, 3]))
        XCTAssertNil(picks?.mergeRange)
        XCTAssertNil(PhraseMerge(try XCTUnwrap(picks), in: sample))
        choose(.toggle(2))
        XCTAssertEqual(picks?.mergeRange, 1..<4)
        choose(.toggle(2))
        XCTAssertNil(picks?.mergeRange)
        choose(.drag(3, 1))
        XCTAssertEqual(picks?.mergeRange, 1..<4)
        choose(.begin)
        XCTAssertTrue(try XCTUnwrap(picks).indices.isEmpty)
        choose(.cancel)
        XCTAssertNil(picks)
    }

    func testShiftUsesStableAnchorReversesAndIncludesLastPhrase() {
        var picks = PhraseSelection.changing(nil, by: .click(1, modifiers: .shift), current: 4, count: 5)
        XCTAssertEqual(picks?.mergeRange, 1..<5)
        picks = PhraseSelection.changing(picks, by: .extend(3), current: 0, count: 5)
        XCTAssertEqual(picks?.mergeRange, 3..<5)
        picks = PhraseSelection.changing(picks, by: .extend(7), current: 0, count: 5)
        XCTAssertEqual(picks?.mergeRange, 3..<5)
        picks = PhraseSelection.changing(picks, by: .drag(2, 0), current: 1, count: 5)
        picks = PhraseSelection.changing(picks, by: .extend(4), current: 1, count: 5)
        XCTAssertEqual(picks?.mergeRange, 2..<5)
        XCTAssertNil(PhraseSelection.changing(nil, by: .begin, current: 0, count: 1))
    }

    func testMixedSpeakerRequestIsBoundToExactTranscript() throws {
        let transcript = sample
        let picks = try XCTUnwrap(PhraseSelection.changing(nil, by: .drag(4, 0), current: 2, count: 6))
        let request = try XCTUnwrap(PhraseMerge(picks, in: transcript))
        XCTAssertTrue(request.requiresConfirmation)
        XCTAssertEqual(request.first.id, transcript.phrases[0].id)
        XCTAssertEqual(request.result(for: transcript)?.phrases.first?.text, "0 1 2 3 4")
        var changed = transcript
        changed.phrases[1].text = "Другое"
        XCTAssertNil(request.result(for: changed))
        changed = transcript
        changed.names[0] = "Анастасия"
        XCTAssertNil(request.result(for: changed))
        changed.phrases.removeLast(2)
        XCTAssertNil(PhraseMerge(picks, in: changed))
        let pair = try XCTUnwrap(PhraseSelection.changing(nil, by: .drag(0, 1), current: nil, count: 6))
        XCTAssertEqual(PhraseMerge(pair, in: transcript)?.requiresConfirmation, false)
    }

    func testMergeManyPreservesOuterEdgesIdentityAndWordTimings() {
        var transcript = sample
        let before = transcript
        XCTAssertTrue(transcript.merge(1..<5))
        XCTAssertEqual(transcript.phrases.count, 3)
        XCTAssertEqual(transcript.phrases.first, before.phrases.first)
        XCTAssertEqual(transcript.phrases.last, before.phrases.last)
        let joined = transcript.phrases[1]
        XCTAssertEqual(joined.id, before.phrases[1].id)
        XCTAssertEqual(joined.start, 1)
        XCTAssertEqual(joined.end, 4.75)
        XCTAssertEqual(joined.speaker, 0)
        XCTAssertEqual(joined.manualSpeaker, true)
        XCTAssertEqual(joined.text, "1 2 3 4")
        XCTAssertEqual(joined.wordStarts, [1.05, 2.05, 3.05, 4.05])
        XCTAssertEqual(transcript.names, before.names)
    }

    func testMergeManyKeepsManualAssignmentButDropsPartialAlignment() {
        var t = sample
        t.phrases[1].manualSpeaker = true
        t.phrases[1].wordStarts = nil
        let before = t
        for invalid in [-1..<2, 1..<1, 1..<2, 0..<7] {
            XCTAssertFalse(t.merge(invalid))
            XCTAssertEqual(t, before)
        }
        XCTAssertTrue(t.merge(0..<3))
        XCTAssertNil(t.phrases[0].wordStarts)
        XCTAssertEqual(t.phrases[0].manualSpeaker, true)
        XCTAssertEqual(t.phrases[0].text, "0 1 2")
    }
}
