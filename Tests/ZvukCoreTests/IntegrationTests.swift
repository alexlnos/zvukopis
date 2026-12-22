import XCTest

@testable import ZvukCore
@testable import Zvukopis

final class IntegrationTests: XCTestCase {
    private let fm = FileManager.default
    private var root: URL!
    private var storage: Storage!
    private var demo: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appending(path: "Fixtures/meeting.mp3")
    }
    override func setUpWithError() throws {
        root = fm.temporaryDirectory.appending(path: UUID().uuidString)
        storage = Storage(root: root.appending(path: "Library"))
        _ = try storage.load()
    }
    override func tearDownWithError() throws { try fm.removeItem(at: root) }
    func testPersistenceAndRecovery() throws {
        var data = Library()
        let project = Project(name: "Встречи", color: 1)
        data.projects.append(project)
        var r = Recording(source: demo, projectID: project.id)
        r.status = .transcribing
        data.recordings = [r]
        data.removeProject(project.id)
        try storage.save(data)
        let restored = try storage.load()
        XCTAssertEqual(restored.recordings.first?.status, .queued)
        XCTAssertNil(restored.recordings.first?.projectID)
        XCTAssertEqual(restored.recordings.first?.id, r.id)
    }
    func testConsentIsBoundToTextProviderAndMask() async throws {
        var r = Recording(source: demo)
        r.transcript = Transcript([Phrase(start: 2, end: 4, text: "В четверг.")], names: ["Елена"])
        let approval = MinutesRequest(r, provider: .codex, masked: true)
        let otherProvider = MinutesRequest(r, provider: .claude, masked: true)
        let otherMask = MinutesRequest(r, provider: .codex, masked: false)
        r.transcript.phrases[0].text = "В пятницу."
        let otherText = MinutesRequest(r, provider: .codex, masked: true)
        for request in [otherProvider, otherMask, otherText] {
            XCTAssertNotEqual(request, approval)
            do {
                _ = try await ProtocolService.generate(request, approved: approval) { _, _ in
                    XCTFail("Передача без согласия")
                }
                XCTFail("Требуется согласие")
            } catch let error as Issue { XCTAssertTrue(error.message.contains("Подтвердите")) }
        }
        let parsed = try ProtocolService.parse(
            #"{"summary":"Финал","decisions":["В пятницу"],"tasks":[{"what":"Позвонить","who":"","when":""}]}"#)
        XCTAssertEqual(parsed.tasks.count, 1)
        XCTAssertThrowsError(try ProtocolService.parse("ошибка"))
    }
    func testOriginalChangedOrCopyMissingProhibitsTrash() async throws {
        let source = root.appending(path: "проверка с пробелом.mp3")
        try fm.copyItem(at: demo, to: source)
        var r = Recording(source: source)
        let dir = storage.folder(r.id)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        r.media = try await Media.prepare(source, destination: dir, raw: root.appending(path: "audio.raw")) {
            _, _ in
        }
        XCTAssertThrowsError(try Media.validateForTrash(r, storage: storage))
        r.status = .ready
        XCTAssertNoThrow(try Media.validateForTrash(r, storage: storage))
        var library = Library()
        library.recordings.append(r)
        try storage.save(library)
        let reloaded = try XCTUnwrap(storage.load().recordings.first)
        XCTAssertNoThrow(try Media.validateForTrash(reloaded, storage: storage))
        let copy = try XCTUnwrap(storage.copy(r))
        let backup = root.appending(path: "backup.mp3")
        try fm.moveItem(at: copy, to: backup)
        XCTAssertThrowsError(try Media.validateForTrash(r, storage: storage))
        try fm.moveItem(at: backup, to: copy)
        XCTAssertNoThrow(try Media.validateForTrash(r, storage: storage))
        try Data("новый файл".utf8).write(to: source, options: .atomic)
        XCTAssertThrowsError(try Media.validateForTrash(r, storage: storage))
        XCTAssertTrue(fm.fileExists(atPath: source.path))
    }
    func testMissingAudioOrInvalidInputCannotPass() async throws {
        let source = root.appending(path: "bad.mp4")
        try Data([1, 2, 3]).write(to: source)
        do {
            _ = try await Media.prepare(source, destination: root, raw: root.appending(path: "signal.raw")) {
                _, _ in
            }
            XCTFail("Повреждённый файл принят")
        } catch { XCTAssertTrue(fm.fileExists(atPath: source.path)) }
    }
    func testCachedGigaAMEndToEnd() async throws {
        guard let file = SpeechModel.gigaAM.discovered() else {
            throw XCTSkip("GigaAM Q8 отсутствует в локальном кеше")
        }
        try await SpeechModel.gigaAM.install(in: storage, from: file) { _ in }
        var r = Recording(source: demo)
        let (media, t) = try await Recognition.process(r, storage: storage) { _, _ in }
        r.media = media
        r.transcript = t
        XCTAssertFalse(t.phrases.isEmpty)
        XCTAssertTrue(
            t.phrases.allSatisfy { $0.start < $0.end && $0.start >= 0 && $0.end <= media.duration + 0.1 })
        XCTAssertTrue(zip(t.phrases, t.phrases.dropFirst()).allSatisfy { $0.end <= $1.start })
        XCTAssertTrue(r.matches("макет") || r.matches("вторник"))
        XCTAssertGreaterThan(try Data(contentsOf: storage.wave(r.id)).count, 1800)
        print("GigaAM: \(t.phrases.count) реплик, \(clock(media.duration))")
    }
    func testGeneratedFormats() async throws {
        guard let path = ProcessInfo.processInfo.environment["ZV_TEST_MEDIA"] else {
            throw XCTSkip("Задайте ZV_TEST_MEDIA для конвертации контрольного набора.")
        }
        let files = try fm.contentsOfDirectory(at: URL(fileURLWithPath: path), includingPropertiesForKeys: nil)
        XCTAssertTrue(Media.extensions.isSubset(of: Set(files.map(\.pathExtension))))
        for file in files where Media.extensions.contains(file.pathExtension) {
            let dir = root.appending(path: UUID().uuidString)
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            do {
                let info = try await Media.prepare(file, destination: dir, raw: dir.appending(path: "sample.f32"))
                { _, _ in }
                XCTAssertGreaterThan(info.duration, 1)
                XCTAssertEqual(info.video, ["mp4", "mov", "avi", "mkv", "webm"].contains(file.pathExtension))
                XCTAssertEqual(info.filename, "media.mp4")
                XCTAssertEqual(info.standardMP4, true)
                let mp4 = dir.appending(path: info.filename)
                let metadata = try await Command.run(
                    "ffprobe",
                    [
                        "-v", "error", "-show_entries", "format_tags=major_brand:stream=codec_name,width,height",
                        "-of", "json", mp4.path,
                    ])
                let value = try XCTUnwrap(JSONSerialization.jsonObject(with: metadata.data) as? [String: Any])
                let tracks = try XCTUnwrap(value["streams"] as? [[String: Any]])
                let format = try XCTUnwrap(value["format"] as? [String: Any])
                let tags = try XCTUnwrap(format["tags"] as? [String: String])
                XCTAssertEqual(tags["major_brand"], "isom")
                XCTAssertEqual(
                    tracks.compactMap { $0["codec_name"] as? String }.sorted(),
                    info.video ? ["aac", "h264"] : ["aac"])
                for track in tracks {
                    XCTAssertLessThanOrEqual(track["width"] as? Int ?? 0, 1920)
                    XCTAssertLessThanOrEqual(track["height"] as? Int ?? 0, 1080)
                }
                if file.lastPathComponent == "source.mp4" {
                    XCTAssertEqual(info.copyDigest, info.originalDigest)
                    XCTAssertFalse(info.compressed)
                }
                if file.pathExtension == "mp3" || file.pathExtension == "webm" {
                    XCTAssertNotEqual(info.copyDigest, info.originalDigest)
                }
                if file.lastPathComponent == "two.mkv" {
                    XCTAssertTrue(info.extraTracks)
                }
                print("Импорт \(file.pathExtension) · \(info.compressed ? "сжатие":"копия")")
            } catch { XCTFail("Ошибка \(file.lastPathComponent): \(error.localizedDescription)") }
        }
    }

    func testAdaptiveVideoBudgetIncludesSoundAndContainer() {
        let call = Media.Rates(bytes: 5_626_960, seconds: 93.66, channels: 2, width: 1728, height: 1118)
        XCTAssertEqual(call.audio, 96)
        XCTAssertEqual(call.video, 337)
        let camera = Media.Rates(bytes: 500_000_000, seconds: 30, channels: 2, width: 3840, height: 2160)
        XCTAssertEqual(camera.video, 3000)
        let audio = Media.Rates(bytes: 12_000, seconds: 3, channels: 1, width: nil, height: nil)
        XCTAssertEqual(audio.video, 0)
        XCTAssertEqual(audio.audio, 32)
    }

    private func legacyRecording() async throws -> Recording {
        let source = root.appending(path: "input.mp3")
        try fm.copyItem(at: demo, to: source)
        var r = Recording(source: source)
        r.status = .ready
        r.transcript = Transcript([Phrase(start: 1, end: 3, text: "Исправленная реплика.")], names: ["Алёна"])
        let folder = storage.folder(r.id)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appending(path: "media.m4a")
        let encoded = try await Command.run(
            "ffmpeg", ["-v", "error", "-i", source.path, "-c:a", "aac", "-ar", "48000", "-b:a", "128k", file.path])
        XCTAssertEqual(encoded.code, 0)
        let sourceID = try FileIdentity(source)
        let previous = try FileIdentity(file)
        r.media = MediaInfo(
            filename: "media.m4a", video: false, duration: 38.3, compressed: true, extraTracks: false,
            original: sourceID, copy: previous, originalDigest: try checksum(source),
            copyDigest: try checksum(file))
        var library = Library()
        library.recordings = [r]
        try storage.save(library)
        return r
    }

    @MainActor
    func testUpdatingLegacyCopyPreservesSourceAndTranscript() async throws {
        let r = try await legacyRecording()
        let old = try XCTUnwrap(r.media)
        XCTAssertTrue(old.sizeComparison.contains("больше"))
        let file = try XCTUnwrap(storage.copy(r))
        let studio = Studio(storage: storage)
        studio.start()
        XCTAssertNil(studio.recording(r.id)?.media?.standardMP4)
        try await studio.reduceCopy(r)
        let after = try XCTUnwrap(storage.load().recordings.first)
        let next = try XCTUnwrap(after.media)
        XCTAssertEqual(after.transcript, r.transcript)
        XCTAssertEqual(after.status, .ready)
        XCTAssertEqual(after.originalMoved, false)
        XCTAssertEqual(next.original, old.original)
        XCTAssertEqual(next.originalDigest, old.originalDigest)
        XCTAssertEqual(try checksum(r.source), old.originalDigest)
        XCTAssertTrue(next.filename.hasSuffix(".mp4"))
        XCTAssertTrue(next.standardMP4 == true)
        XCTAssertLessThan(next.copy.size, old.copy.size)
        XCTAssertFalse(fm.fileExists(atPath: file.path))
        XCTAssertNoThrow(try Media.validateForTrash(after, storage: storage))
        do {
            try await studio.reduceCopy(after)
            XCTFail("Одинаковая по размеру копия заменила прежнюю")
        } catch is Issue {}
        XCTAssertEqual(try storage.load().recordings.first?.media?.copyDigest, next.copyDigest)
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: storage.folder(r.id).path), [next.filename])
        studio.finish()
    }

    @MainActor
    func testCopyReplacementCannotDiscardOldFileOnSaveFailure() async throws {
        let r = try await legacyRecording()
        let studio = Studio(storage: storage)
        studio.start()
        let index = storage.root.appending(path: "Library.json")
        try fm.moveItem(at: index, to: root.appending(path: "before.json"))
        try fm.createDirectory(at: index, withIntermediateDirectories: false)
        do {
            try await studio.reduceCopy(r)
            XCTFail("Замена без сохранения индекса")
        } catch { XCTAssertNotNil(studio.error) }
        XCTAssertEqual(studio.recording(r.id)?.media?.copyDigest, r.media?.copyDigest)
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: storage.folder(r.id).path), ["media.m4a"])
        try Data("changed".utf8).write(to: r.source)
        do {
            _ = try await Media.smallerCopy(r, storage: storage)
            XCTFail("Подменённый оригинал принят")
        } catch is Issue {}
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: storage.folder(r.id).path), ["media.m4a"])
    }
}
