import XCTest

@testable import ZvukCore
@testable import Zvukopis

final class SpeakerAnalysisTests: XCTestCase {
    private var root: URL!
    private var storage: Storage!
    private let fm = FileManager.default
    func testSelectChangesOnlyForStableRoster() throws {
        let base = Transcript(
            [
                Phrase(start: 0, end: 4, speaker: 0, text: "Раз."),
                Phrase(start: 4, end: 5, speaker: 1, text: "Два."),
                Phrase(start: 5, end: 6, speaker: 0, text: "Три."),
                Phrase(start: 6, end: 10, speaker: 1, text: "Четыре."),
            ], names: ["Аня", "Борис"])
        let t = [Turn(start: 0, end: 80000, person: "A"), Turn(start: 80000, end: 160000, person: "B")]
        let p = try SpeakerAnalysis.propose(base, turns: t, keepManual: true)
        XCTAssertTrue(p.allowsSelection)
        XCTAssertEqual(p.changed, [1, 2])
        XCTAssertEqual(p.accepting([2]).phrases.map(\.speaker), [0, 1, 1, 1])
        XCTAssertEqual(p.accepting([]), base)
        XCTAssertEqual(p.accepting([1, 2]), p.result)
        let one = try SpeakerAnalysis.propose(
            base, turns: [Turn(start: 0, end: 160000, person: "A")], keepManual: true)
        XCTAssertFalse(one.allowsSelection)
        XCTAssertEqual(one.accepting([1]), one.result)
    }
    override func setUpWithError() throws {
        root = fm.temporaryDirectory.appending(path: UUID().uuidString)
        storage = Storage(root: root)
        _ = try storage.load()
    }
    override func tearDownWithError() throws { try fm.removeItem(at: root) }

    func testProposalPreservesEditsAndMapsNewIDsToKnownNames() throws {
        var t = Transcript(
            [
                Phrase(start: 0, end: 4, speaker: 1, text: "Проверенный текст."),
                Phrase(start: 4.5, end: 7, speaker: 0, text: "Вторая реплика."),
                Phrase(start: 8, end: 9, speaker: 1, text: "Уточнение?"),
                Phrase(start: 10, end: 11, speaker: 0, text: "Позже."),
            ], names: ["Алёна", "Михаил"])
        t.phrases[0].wordStarts = [0.8, 2.5]
        t.phrases[2].manualSpeaker = true
        let turns = [
            Turn(start: 0, end: 64000, person: "first"), Turn(start: 72000, end: 144000, person: "second"),
        ]
        let kept = try SpeakerAnalysis.propose(t, turns: turns, keepManual: true)
        XCTAssertEqual(kept.original, t)
        XCTAssertEqual(kept.protectedCount, 1)
        XCTAssertEqual(kept.result.names, ["Алёна", "Михаил", "Без подписи"])
        XCTAssertEqual(kept.result.phrases.map(\.speaker), [1, 0, 1, 2])
        XCTAssertEqual(kept.changed, [3])
        let next = try SpeakerAnalysis.propose(t, turns: turns, keepManual: false)
        XCTAssertEqual(next.speakerCount, 2)
        XCTAssertEqual(next.result.phrases.map(\.speaker), [1, 0, 0, 2])
        XCTAssertNil(next.result.phrases[2].manualSpeaker)
        XCTAssertEqual(next.changed, [2, 3])
        for (before, after) in zip(t.phrases, next.result.phrases) {
            XCTAssertEqual(before.id, after.id)
            XCTAssertEqual(before.start, after.start)
            XCTAssertEqual(before.end, after.end)
            XCTAssertEqual(before.text, after.text)
            XCTAssertEqual(before.wordStarts, after.wordStarts)
        }
        XCTAssertThrowsError(try SpeakerAnalysis.propose(t, turns: [], keepManual: true))
    }

    func testWordVotesTakePrecedenceAndLongSilencesStayUnassigned() throws {
        var t = Transcript([
            Phrase(start: 0, end: 5, text: "Раз два три"), Phrase(start: 6, end: 8, text: "Другая фраза"),
            Phrase(start: 10, end: 11, text: "Ещё."),
        ])
        t.phrases[0].wordStarts = [0.1, 0.5, 3.6]
        let turns = [Turn(start: 0, end: 16000, person: "B"), Turn(start: 16000, end: 128000, person: "A")]
        let preview = try SpeakerAnalysis.propose(t, turns: turns, keepManual: true)
        XCTAssertEqual(preview.result.names, ["Спикер 1", "Спикер 2", "Без подписи"])
        XCTAssertTrue(t.names.isEmpty)
        XCTAssertEqual(preview.result.phrases.map(\.speaker), [0, 1, 2])
        XCTAssertEqual(preview.changed, [0, 1, 2])
    }

    func testManualSpeakerSurvivesSplitMergeAndRoundTrip() throws {
        var t = Transcript(
            [Phrase(start: 0, end: 5, text: "Два слова."), Phrase(start: 6, end: 8, speaker: 1, text: "Да.")],
            names: ["А", "Б"])
        t.mergeSpeaker(1, into: 0, manual: true)
        try t.split(at: 2)
        XCTAssertTrue(t.phrases.allSatisfy { $0.manualSpeaker == true })
        t.merge(0)
        let restored = try JSONDecoder().decode(Transcript.self, from: JSONEncoder().encode(t))
        XCTAssertEqual(restored, t)
    }

    @MainActor
    func testApplyAndUndoPreserveMetadataAndRejectStalePreview() throws {
        var r = Recording(source: URL(fileURLWithPath: "/unavailable.wav"))
        r.status = .ready
        r.transcript = Transcript([Phrase(start: 0, end: 1, text: "Верно.")])
        r.minutes = Minutes(summary: "Итог", decisions: [], tasks: [])
        var l = Library()
        l.recordings = [r]
        try storage.save(l)
        let studio = Studio(storage: storage)
        studio.start()
        var next = r
        next.diarize = true
        next.speakerCount = 1
        next.transcript.names = ["Ирина"]
        next.minutesStale = true
        XCTAssertTrue(studio.edit(r, revision: next, immediate: true))
        let confirmed = try XCTUnwrap(storage.load().recordings.first)
        XCTAssertTrue(confirmed.minutesStale)
        XCTAssertEqual(confirmed.speakerCount, 1)
        XCTAssertEqual(confirmed.transcript, next.transcript)
        XCTAssertFalse(studio.edit(r, revision: r, immediate: true))
        studio.change(r.id) { $0.title = "Изменённое название" }
        XCTAssertTrue(studio.edit(next, revision: r, immediate: true))
        let undo = try XCTUnwrap(storage.load().recordings.first)
        XCTAssertEqual(undo.title, "Изменённое название")
        XCTAssertEqual(undo.transcript, r.transcript)
        XCTAssertNil(undo.speakerCount)
        XCTAssertFalse(undo.diarize)
        XCTAssertFalse(undo.minutesStale)
        studio.finish()
    }

    @MainActor
    func testCancelAnalysisReleasesExclusiveSlot() async throws {
        let studio = Studio(storage: storage)
        studio.start()
        let (stream, gate) = AsyncStream<Void>.makeStream()
        defer { gate.finish() }
        let task = try XCTUnwrap(studio.runLocalJob { for await _ in stream {} })
        XCTAssertFalse(studio.canAnalyze)
        XCTAssertNil(studio.runLocalJob { XCTFail() })
        studio.startDownload(.voices) { _ in XCTFail() }
        XCTAssertTrue(studio.downloads.isEmpty)
        task.cancel()
        await task.value
        XCTAssertTrue(studio.canAnalyze)
        studio.finish()
    }

    func testProfileStoreLifecycleAndAmbiguousMatches() throws {
        var a = [Float](repeating: 0, count: 256)
        var b = a
        XCTAssertThrowsError(try VoiceProfile(name: "Тест", samples: [a]))
        a[0] = 1
        b[1] = 1
        let ann = try VoiceProfile(name: "  Анна ", samples: [a])
        let sam = try VoiceProfile(name: "Саша", samples: [b])
        var book = VoiceLibrary()
        try book.add(ann)
        try book.add(sam)
        XCTAssertThrowsError(try book.rename(sam.id, to: "АННА"))
        XCTAssertThrowsError(try book.rename(sam.id, to: " \n "))
        try book.save(in: storage)
        let file = root.appending(path: "KnownVoices/Profiles.json")
        XCTAssertEqual(
            (try fm.attributesOfItem(atPath: file.path)[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        let restored = try VoiceLibrary.load(in: storage)
        XCTAssertEqual(restored, book)
        XCTAssertFalse(fm.fileExists(atPath: root.appending(path: "Library.json").path))
        let line = Phrase(start: 0, end: 3, text: "Тестовая фраза")
        let matches = restored.suggestions([0: sam, 1: ann], samples: [0: line, 1: line])
        XCTAssertEqual(matches.map(\.name), ["Саша", "Анна"])
        XCTAssertTrue(restored.suggestions([0: ann, 1: ann], samples: [0: line, 1: line]).isEmpty)
        let unclear = try VoiceProfile(name: "?", samples: [a, b])
        XCTAssertTrue(restored.suggestions([0: unclear], samples: [0: line]).isEmpty)
        try book.rename(ann.id, to: "Анна К.")
        try book.save(in: storage)
        XCTAssertEqual(try VoiceLibrary.load(in: storage).profiles.first?.name, "Анна К.")
        book.remove(ann.id)
        book.remove(sam.id)
        try book.save(in: storage)
        XCTAssertFalse(fm.fileExists(atPath: file.path))
        XCTAssertTrue(try VoiceLibrary.load(in: storage).profiles.isEmpty)
    }

    func testSavedCopyOnlyAndMatchingOnDifferentUtterances() async throws {
        let base = try dialogueDirectory()
        let sample = base.appending(path: "dialogue.wav")
        let blocks = try JSONDecoder().decode(
            [[Double]].self, from: Data(contentsOf: base.appending(path: "dialogue-intervals.json")))
        try XCTSkipUnless(SpeechModel.voices.exists(in: Storage()))
        try fm.copyItem(at: SpeechModel.voices.path(in: Storage()), to: SpeechModel.voices.path(in: storage))
        var r = Recording(source: root.appending(path: "original-no-longer-here.wav"))
        let folder = storage.folder(r.id)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        r.media = try await Media.prepare(sample, destination: folder, raw: root.appending(path: "initial.raw")) {
            _, _ in
        }
        try fm.removeItem(at: root.appending(path: "initial.raw"))
        r.status = .ready
        r.originalMoved = true
        r.transcript = Transcript(
            blocks.enumerated().map { i, span in
                Phrase(start: span[0], end: span[1], text: "Сохранённая правка \(i)")
            })
        var l = Library()
        l.recordings = [r]
        try storage.save(l)
        let copy = try XCTUnwrap(storage.copy(r))
        let media = try FileIdentity(copy)
        let original = try Data(contentsOf: root.appending(path: "Library.json"))
        XCTAssertFalse(fm.fileExists(atPath: r.source.path))
        XCTAssertFalse(SpeechModel.allCases.contains { $0.isSpeech && $0.exists(in: storage) })
        let proposal = try await SpeakerAnalysis.reanalyze(r, storage: storage, speakerCount: 2, keepManual: true)
        { _ in }
        XCTAssertEqual(proposal.speakerCount, 2)
        XCTAssertEqual(proposal.result.phrases.map(\.speaker), [0, 1, 0, 1, 0, 1])
        XCTAssertEqual(proposal.result.phrases.map(\.text), r.transcript.phrases.map(\.text))
        r.transcript = proposal.result
        let profile = try await SpeakerAnalysis.enroll(
            r, storage: storage, speaker: 0, name: "Первый", selected: [r.transcript.phrases[0].id])
        var library = VoiceLibrary()
        try library.add(profile)
        r.transcript.phrases.removeFirst(2)
        let matches = try await SpeakerAnalysis.match(r, storage: storage, library: library)
        XCTAssertEqual(matches.map(\.name), ["Первый"])
        XCTAssertEqual(matches.map(\.id), [0])
        XCTAssertTrue(try VoiceLibrary.load(in: storage).profiles.isEmpty)
        XCTAssertEqual(try FileIdentity(copy), media)
        XCTAssertEqual(try Data(contentsOf: root.appending(path: "Library.json")), original)
        let cancel = Task {
            try await SpeakerAnalysis.reanalyze(r, storage: storage, speakerCount: 2, keepManual: true) { _ in }
        }
        cancel.cancel()
        do {
            _ = try await cancel.value
            XCTFail("Отмена не сработала")
        } catch is CancellationError {}
        try Data("broken".utf8).write(to: copy)
        do {
            _ = try await SpeakerAnalysis.reanalyze(r, storage: storage, speakerCount: 1, keepManual: true) { _ in
            }
            XCTFail("Повреждённая копия принята")
        } catch is Issue {}
    }

    private func dialogueDirectory() throws -> URL {
        guard let dir = ProcessInfo.processInfo.environment["ZV_COMPARE_DIR"] else {
            throw XCTSkip("Укажите папку с контрольным диалогом.")
        }
        return URL(fileURLWithPath: dir)
    }
}
