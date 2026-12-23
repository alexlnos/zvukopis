import XCTest

@testable import ZvukCore
@testable import Zvukopis

final class TimelineTests: XCTestCase {
    func testPinchKeepsTheTimeUnderThePointer() {
        var view = TimelineViewport(duration: 2200, at: 320.16)
        XCTAssertEqual(view.span, 60, accuracy: 0.0001)
        XCTAssertTrue(view.contains(320.16))
        let anchor = 0.73
        let time = view.start + view.span * anchor
        view.magnify(by: 0.5, around: anchor, playhead: 320.16)
        XCTAssertEqual(view.span, 40, accuracy: 0.0001)
        XCTAssertEqual(view.start + view.span * anchor, time, accuracy: 0.0001)
        view.magnify(by: -1.0 / 3, around: anchor, playhead: 320.16)
        XCTAssertEqual(view.span, 60, accuracy: 0.0001)
        XCTAssertEqual(view.start + view.span * anchor, time, accuracy: 0.0001)
    }

    func testManualPanIsIndependentOfPlaybackAndExplicitSeekRevealsTheCursor() {
        var view = TimelineViewport(duration: 1200, at: 15)
        view.pan(points: -500, width: 1000, playhead: 15)
        XCTAssertEqual(view.start, 30, accuracy: 0.0001)
        XCTAssertFalse(view.following)
        view.playbackMoved(to: 16)
        XCTAssertEqual(view.start, 30, accuracy: 0.0001)
        view.reveal(17)
        XCTAssertTrue(view.contains(17))
        XCTAssertTrue(view.following)
        view.playbackMoved(to: 80)
        XCTAssertTrue(view.contains(80))
        view.pan(points: -1e6, width: 400, playhead: 80)
        XCTAssertEqual(view.end, 1200, accuracy: 0.0001)
        view.pan(points: 1e6, width: 400, playhead: 80)
        XCTAssertEqual(view.start, 0)
    }

    func testOverviewKeepsGrabOffsetOrCentersOnNewLocation() {
        var view = TimelineViewport(duration: 600, at: 0)
        view.move(to: 120, playhead: 0)
        XCTAssertEqual(view.overviewStart(from: 220, to: 320, width: 1000), 180, accuracy: 0.0001)
        let newStart = view.overviewStart(from: 700, to: 700, width: 1000)
        XCTAssertEqual(newStart, 390, accuracy: 0.0001)
        view.move(to: view.overviewStart(from: 995, to: 995, width: 1000), playhead: 0)
        XCTAssertEqual(view.end, 600, accuracy: 0.0001)
        view.move(to: view.overviewStart(from: 0, to: 0, width: 1000), playhead: 0)
        XCTAssertEqual(view.start, 0)
    }

    func testShortMediaZoomLimitsAndInvalidGestures() {
        var view = TimelineViewport(duration: 2)
        view.magnify(by: 10, around: 0.5, playhead: 1)
        XCTAssertEqual(view.span, 2)
        XCTAssertFalse(view.canScroll)
        view = TimelineViewport(duration: 2400, at: 2399)
        view.magnify(by: 1e10, around: 1, playhead: 2399)
        XCTAssertEqual(view.span, 3, accuracy: 0.0001)
        XCTAssertEqual(view.end, 2400, accuracy: 0.0001)
        let old = view
        view.pan(points: 10, width: 0, playhead: 1)
        view.magnify(by: .nan, around: 0.1, playhead: 1)
        view.move(to: .infinity, playhead: 1)
        XCTAssertEqual(view, old)
        view.magnify(by: -1, around: 0.5, playhead: 2399)
        XCTAssertEqual(view.span, 2400, accuracy: 0.0001)
        XCTAssertEqual(view.start, 0)
        XCTAssertTrue(view.following)
    }

    func testInlineNameAffectsOnlyItsSpeakerAndKeepsReservedLabelsSafe() throws {
        let rows = [
            Phrase(start: 0, end: 2, speaker: 0, text: "Один"), Phrase(start: 2, end: 3, speaker: 1, text: "Два"),
        ]
        var transcript = Transcript(rows, names: ["", Transcript.unassignedLabel])
        try transcript.renameSpeaker(0, to: "  Семён  ")
        XCTAssertEqual(transcript.label(0), "Семён")
        XCTAssertEqual(transcript.label(0, masked: true), "Спикер 1")
        XCTAssertThrowsError(try transcript.renameSpeaker(0, to: " Без подписи "))
        XCTAssertThrowsError(try transcript.renameSpeaker(3, to: "Другой"))
        XCTAssertEqual(transcript.label(0), "Семён")
        try transcript.renameSpeaker(1, to: "")
        XCTAssertTrue(transcript.isUnassigned(1))
        try transcript.renameSpeaker(1, to: "Мария")
        try transcript.renameSpeaker(0, to: "")
        XCTAssertEqual(transcript.label(0), "Спикер 1")
        XCTAssertEqual(transcript.label(1), "Мария")
        XCTAssertEqual(transcript.phrases, rows)
    }
}
