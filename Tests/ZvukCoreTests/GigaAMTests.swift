import XCTest

@testable import ZvukCore
@testable import Zvukopis

final class GigaAMTests: XCTestCase {
    private var sample: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appending(path: "Fixtures/meeting.mp3")
    }

    func testGigaAM4WithInstalledSilero() async throws {
        let source = Storage()
        try XCTSkipUnless(SpeechModel.gigaAM4.exists(in: source) && SpeechModel.silero.exists(in: source))
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let storage = Storage(root: root)
        _ = try storage.load()
        for m in [SpeechModel.gigaAM4, .silero] {
            try await m.install(in: storage, from: m.path(in: source)) { _ in }
        }
        let r = Recording(source: sample, model: .gigaAM4, language: "")
        let (media, transcript) = try await Recognition.process(r, storage: storage) { _, _ in }
        XCTAssertTrue(transcript.phrases.map(\.text).joined(separator: " ").lowercased().contains("вторник"))
        XCTAssertTrue(transcript.phrases.contains { ($0.wordStarts?.count ?? 0) > 2 })
        XCTAssertTrue(
            transcript.phrases.allSatisfy { $0.end > $0.start && $0.start >= 0 && $0.end <= media.duration + 0.05 }
        )
        XCTAssertTrue(zip(transcript.phrases, transcript.phrases.dropFirst()).allSatisfy { $0.end <= $1.start })
        // Optional differential-test artifact for the shared Rust ASR adapter.
        // It is written only on explicit request and only for this public fixture.
        if let output = ProcessInfo.processInfo.environment["ZV_TEST_TRANSCRIPT"] {
            try JSONEncoder().encode(transcript).write(to: URL(fileURLWithPath: output))
        }
    }

    func testNewSileroRejectsUnexpectedArchive() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let storage = Storage(root: root)
        _ = try storage.load()
        let archive = root.appending(path: "incorrect.jit")
        try Data(count: Int(Silero63.downloadSize)).write(to: archive)
        do {
            try await SpeechModel.silero63.install(in: storage, from: archive) { _ in }
            XCTFail("Неверный архив принят")
        } catch is Issue {}
        XCTAssertNil(SpeechModel.detector(in: storage))
        XCTAssertFalse(SpeechModel.silero63.isSpeech)
        XCTAssertEqual(SpeechModel.silero63.file, "silero-vad-v6.3-F32.gguf")
        XCTAssertEqual(SpeechModel.allCases.filter { !$0.isSpeech }, [.voices, .silero63, .silero])
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: storage.models.path).isEmpty)
    }

    func testSilero63PinnedConversionAndFallback() async throws {
        let fm = FileManager.default
        guard let path = ProcessInfo.processInfo.environment["ZV_TEST_SILERO63"] else {
            throw XCTSkip("Укажите путь к локальному архиву Silero 6.3.")
        }
        let archive = URL(fileURLWithPath: path)
        let root = fm.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let storage = Storage(root: root)
        _ = try storage.load()
        for m in [SpeechModel.gigaAM4, .silero] {
            try XCTSkipUnless(m.exists(in: Storage()))
            try await m.install(in: storage, from: m.path(in: Storage())) { _ in }
        }
        XCTAssertEqual(SpeechModel.detector(in: storage), .silero)
        try await SpeechModel.silero63.install(in: storage, from: archive) { _ in }
        XCTAssertEqual(try checksum(archive), Silero63.sourceHash)
        XCTAssertEqual(SpeechModel.detector(in: storage), .silero63)
        let r = Recording(source: sample, model: .gigaAM4, language: "")
        let (_, transcript) = try await Recognition.process(r, storage: storage) { _, _ in }
        XCTAssertTrue(transcript.phrases.map(\.text).joined(separator: " ").lowercased().contains("вторник"))
        try fm.removeItem(at: SpeechModel.silero63.path(in: storage))
        XCTAssertEqual(SpeechModel.detector(in: storage), .silero)
    }

    @MainActor
    func testExistingLibraryOpensAndExplicitV3SelectionSurvivesRelaunch() throws {
        let source = Storage()
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let storage = Storage(root: root)
        var old = try storage.load()
        for model in [SpeechModel.gigaAM, .gigaAM4] {
            try XCTSkipUnless(model.exists(in: source))
            try FileManager.default.copyItem(at: model.path(in: source), to: model.path(in: storage))
        }
        let project = Project(name: "Тест", color: 0)
        old.projects = [project]
        var r = Recording(source: sample, projectID: project.id, model: .gigaAM)
        r.transcript = Transcript([Phrase(start: 0, end: 2, text: "Сохранить старую правку.")])
        old.recordings = [r]
        old.selectedModel = .gigaAM
        try storage.save(old)
        let first = Studio(storage: storage)
        first.start()
        XCTAssertEqual(first.library.selectedModel, .gigaAM4)
        XCTAssertEqual(first.library.recordings.first?.model, .gigaAM)
        XCTAssertEqual(first.library.recordings.first?.transcript, r.transcript)
        first.selectModel(.gigaAM)
        first.finish()
        let second = Studio(storage: storage)
        second.start()
        XCTAssertEqual(second.library.selectedModel, .gigaAM)
        XCTAssertEqual(second.library.projects, [project])
        second.finish()
    }

    func testTwoVoicesOnLocalFixture() async throws {
        guard let base = ProcessInfo.processInfo.environment["ZV_COMPARE_DIR"] else {
            throw XCTSkip("Укажите каталог контрольной записи.")
        }
        let fm = FileManager.default
        let source = Storage()
        let dir = URL(fileURLWithPath: base)
        let root = fm.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let storage = Storage(root: root)
        _ = try storage.load()
        for model in [SpeechModel.gigaAM4, .silero, .voices] {
            try XCTSkipUnless(model.exists(in: source))
            try fm.copyItem(at: model.path(in: source), to: model.path(in: storage))
        }
        var r = Recording(
            source: dir.appending(path: "dialogue.wav"), model: .gigaAM4, language: "", diarize: true)
        let (_, result) = try await Recognition.process(r, storage: storage) { _, _ in }
        let blocks = try JSONDecoder().decode(
            [[Double]].self, from: Data(contentsOf: dir.appending(path: "dialogue-intervals.json")))
        let voices = blocks.compactMap { interval -> Int? in
            guard let i = result.index(at: (interval[0] + interval[1]) / 2) else { return nil }
            return result.phrases[i].speaker
        }
        print("Bilingual dialogue: \(result.names.count) voices, midpoints: \(voices)")
        XCTAssertEqual(voices.count, blocks.count)
        XCTAssertEqual(Set(voices).count, 2)
        XCTAssertTrue(zip(voices, voices.dropFirst()).allSatisfy { $0 != $1 })
        XCTAssertEqual(result.names, ["Спикер 1", "Спикер 2"])
        r.speakerCount = 2
        let (_, withHint) = try await Recognition.process(r, storage: storage) { _, _ in }
        XCTAssertEqual(withHint.names, result.names)
        XCTAssertEqual(withHint.phrases.map(\.speaker), result.phrases.map(\.speaker))
        r.speakerCount = 1
        let (_, mono) = try await Recognition.process(r, storage: storage) { _, _ in }
        XCTAssertEqual(mono.names, ["Спикер 1"])
        XCTAssertTrue(mono.phrases.allSatisfy { $0.speaker == 0 })
    }

    // Optional local comparison: only explicit, named public fixtures, no user recordings.
    func testComparePublicFixtures() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let base = env["ZV_COMPARE_DIR"], let run = env["ZV_COMPARE_RUN"] else {
            throw XCTSkip("Набор для сравнения не указан.")
        }
        let fm = FileManager.default
        let dir = URL(fileURLWithPath: base)
        let source = Storage()
        let root = fm.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let storage = Storage(root: root)
        _ = try storage.load()
        for m in [SpeechModel.gigaAM, .gigaAM4, .silero, .voices] where m.exists(in: source) {
            try fm.copyItem(at: m.path(in: source), to: m.path(in: storage))
        }
        if let file = env["ZV_TEST_SILERO63"] {
            try await SpeechModel.silero63.install(in: storage, from: URL(fileURLWithPath: file)) { _ in }
        }
        let variants = env["ZV_COMPARE_ONLY"] == "v4" ? [SpeechModel.gigaAM4] : [.gigaAM, .gigaAM4]
        for model in variants {
            for set in ["ru", "podcast", "en", "meeting"] {
                if set == "en" && model == .gigaAM { continue }
                let audio = set == "meeting" ? sample : dir.appending(path: set + ".wav")
                let r = Recording(
                    source: audio, model: model, language: "",
                    diarize: set == "meeting" && SpeechModel.voices.exists(in: storage))
                let start = Date()
                let (media, t) = try await Recognition.process(r, storage: storage) { _, _ in }
                let seconds = Date().timeIntervalSince(start)
                let file = "\(run)-\(model == .gigaAM ? "v3":"v4")-\(set)"
                try JSONEncoder().encode(t).write(to: dir.appending(path: file + ".json"))
                print(
                    "ASR \(file) · \(clock(media.duration)) · \(String(format:"%.2f",seconds)) s · \(t.phrases.count) phrases · \(t.names.count) speakers"
                )
                XCTAssertTrue(
                    t.phrases.allSatisfy { $0.start < $0.end && $0.start >= 0 && $0.end <= media.duration + 0.15 })
                XCTAssertTrue(zip(t.phrases, t.phrases.dropFirst()).allSatisfy { $0.end <= $1.start })
            }
        }
    }
}
