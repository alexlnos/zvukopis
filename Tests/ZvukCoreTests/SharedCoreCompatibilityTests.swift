import XCTest

@testable import ZvukCore

final class SharedCoreCompatibilityTests: XCTestCase {
    func testRustLibraryFixtureDecodesWithoutChangingDomainValues() throws {
        let base = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let data = try Data(contentsOf: base.appending(path: "core/fixtures/library-v1.json"))
        let library = try JSONDecoder().decode(Library.self, from: data)
        XCTAssertEqual(library.projects.map(\.name), ["Демо"])
        let recording = try XCTUnwrap(library.recordings.first)
        XCTAssertEqual(recording.created.timeIntervalSince1970, 1_772_388_051.25, accuracy: 0.000_001)
        XCTAssertEqual(recording.fileCreated?.timeIntervalSince1970 ?? 0, 1_772_388_000, accuracy: 0.000_001)
        XCTAssertEqual(recording.model, .gigaAM4)
        XCTAssertEqual(recording.capture, .display)
        XCTAssertEqual(recording.speakerCount, 2)
        XCTAssertEqual(recording.transcript.phrases.map(\.text), ["Когда покажем макеты?", "В пятницу."])
        XCTAssertEqual(recording.transcript.phrases[1].manualSpeaker, true)
        let again = try JSONDecoder().decode(Library.self, from: JSONEncoder().encode(library))
        XCTAssertEqual(again.recordings.map(\.id), library.recordings.map(\.id))
        XCTAssertEqual(again.recordings.map(\.transcript), library.recordings.map(\.transcript))
        XCTAssertEqual(again.recordings.map(\.created), library.recordings.map(\.created))
        XCTAssertEqual(again.projects, library.projects)
    }
}
