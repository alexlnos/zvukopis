import Combine
import XCTest

@testable import ZvukCore
@testable import Zvukopis

final class WorkspaceTests: XCTestCase {
    private func store() throws -> Storage {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return Storage(root: root)
    }
    private func imported(_ root: Storage, name: String = "Тест", duration: Double = 15) throws -> Recording {
        let url = root.root.appending(path: name + ".mp4")
        try Data("fixture".utf8).write(to: url)
        let identity = try FileIdentity(url)
        var r = Recording(source: url)
        r.status = .ready
        r.media = MediaInfo(
            filename: "media.mp4", video: false, duration: duration, compressed: false, extraTracks: false,
            original: identity, copy: identity, originalDigest: "a", copyDigest: "b")
        r.transcript = Transcript([
            Phrase(start: 2, end: 6, text: "Ищем начало"), Phrase(start: 9, end: 11, text: "Ответ"),
        ])
        return r
    }
    @MainActor func testTenThousandRecordingsRoundTripSearchSortAndProjectCounts() throws {
        let storage = try store()
        var library = try storage.load()
        library.projects = (0..<100).map { Project(name: "Проект \($0)", color: $0 % 8) }
        let source = try imported(storage)
        for index in 0..<10_000 {
            var item = Recording(source: source.source)
            item.title = "Встреча \(index)"
            item.projectID = index < 9900 ? library.projects[index % 100].id : nil
            item.status = index % 1000 == 0 ? .failed : .ready
            item.media = source.media
            item.favorite = index % 4 == 0
            item.transcript = Transcript([Phrase(start: 0, end: 1, text: "Тема \(index)")])
            library.recordings.append(item)
        }
        try storage.save(library)
        let studio = Studio(storage: storage)
        studio.library = try storage.load()
        let records = studio.library.recordings
        XCTAssertEqual(records.map(\.id), library.recordings.map(\.id))
        let counts = LibraryCounts(records, inQueue: studio.inQueue)
        XCTAssertEqual(counts.queued, 10)
        XCTAssertEqual(counts.unassigned, 100)
        XCTAssertEqual(counts.favorites, 2500)
        XCTAssertEqual(counts.projects.count, 100)
        XCTAssertTrue(counts.projects.values.allSatisfy { $0 == 99 })
        studio.query = "тЕма 9876"
        XCTAssertEqual(records.filter(studio.includes).map(\.id), [records[9876].id])
        XCTAssertEqual(LibraryOrder.name.sorted(records.reversed()).map(\.id), records.map(\.id))
        studio.library.recordings[9876].title = "Обновлено"
        try storage.save(studio.library)
        let reloaded = try storage.load()
        XCTAssertEqual(reloaded.recordings.count, 10_000)
        XCTAssertEqual(reloaded.recordings[9876].title, "Обновлено")
        XCTAssertEqual(reloaded.recordings[9876].id, records[9876].id)
    }
    func testCreationUsesOriginalBirthTimeAndSurvivesFileRemoval() throws {
        let storage = try store()
        let source = storage.root.appending(path: "voice.m4a")
        try Data([1, 2, 3]).write(to: source)
        let birth = Date(timeIntervalSince1970: 1_715_678_400)
        try FileManager.default.setAttributes([.creationDate: birth], ofItemAtPath: source.path)
        var item = Recording(source: source)
        item.favorite = true
        XCTAssertEqual(item.displayDate.timeIntervalSince1970, birth.timeIntervalSince1970, accuracy: 1)
        XCTAssertTrue(item.creationLabel.hasPrefix("Файл создан"))
        var library = try storage.load()
        library.recordings = [item]
        try storage.save(library)
        try FileManager.default.removeItem(at: source)
        let saved = try XCTUnwrap(storage.load().recordings.first)
        XCTAssertEqual(saved.fileCreated, item.fileCreated)
        XCTAssertEqual(saved.favorite, true)
        item.capture = .audio
        XCTAssertEqual(item.displayDate, item.created)
        item.capture = nil
        let new = try imported(storage, name: "Новая")
        item.replaceSource(with: new.source)
        XCTAssertEqual(item.title, "Новая")
        XCTAssertEqual(item.fileCreated, new.fileCreated)
        item.replaceSource(with: source)
        XCTAssertNil(item.fileCreated)
        XCTAssertTrue(item.creationLabel.hasPrefix("Добавлено"))
    }
    func testOldLibraryAndSortOrders() throws {
        let storage = try store()
        var a = try imported(storage, name: "Январь", duration: 10)
        a.fileCreated = Date(timeIntervalSince1970: 100)
        var b = try imported(storage, name: "Апрель", duration: 20)
        b.fileCreated = Date(timeIntervalSince1970: 10)
        XCTAssertEqual(LibraryOrder.date.sorted([b, a]).first?.id, a.id)
        XCTAssertEqual(LibraryOrder.name.sorted([a, b]).first?.id, b.id)
        XCTAssertEqual(LibraryOrder.duration.sorted([a, b]).first?.id, b.id)
        a.fileCreated = nil
        let data = try JSONEncoder().encode(a)
        let old = try JSONDecoder().decode(Recording.self, from: data)
        XCTAssertNil(old.favorite)
        XCTAssertEqual(old.created, old.displayDate)
        XCTAssertTrue(old.playable)
    }
    @MainActor func testProjectSearchPreviewAndEditorReturn() async throws {
        let storage = try store()
        let studio = Studio(storage: storage)
        studio.start()
        let project = Project(name: "Проект", color: 2)
        var r = try imported(storage)
        r.projectID = project.id
        studio.library.projects = [project]
        studio.library.recordings = [r]
        studio.show(.project(project.id))
        studio.query = "ответ"
        studio.selectPreview(r)
        XCTAssertEqual(studio.initialTime, 9)
        XCTAssertEqual(studio.previewID, r.id)
        XCTAssertEqual(studio.destination, .project(project.id))
        studio.show(.recording(r.id))
        XCTAssertTrue(studio.isEditing)
        XCTAssertEqual(studio.selectedProject, project.id)
        studio.closeEditor()
        XCTAssertEqual(studio.destination, .project(project.id))
        XCTAssertEqual(studio.query, "ответ")
        XCTAssertEqual(studio.previewID, r.id)
        studio.show(.favorites)
        XCTAssertNil(studio.previewID)
        XCTAssertFalse(studio.includes(r))
        studio.toggleFavorite(r.id)
        XCTAssertTrue(studio.includes(try XCTUnwrap(studio.recording(r.id))))
        XCTAssertEqual(try storage.load().recordings.first?.favorite, true)
        var focused: UUID?
        studio.focusEditor = { focused = $0 }
        studio.editorWindows.insert(r.id)
        studio.open(r)
        XCTAssertEqual(focused, r.id)
        XCTAssertFalse(studio.isEditing)
        studio.finish()
    }
    @MainActor func testRestoredPlayheadDoesNotHideAssistantResultsButSearchOpensText() throws {
        let storage = try store()
        let studio = Studio(storage: storage)
        studio.start()
        defer { studio.finish() }
        let record = try imported(storage)
        studio.library.recordings = [record]
        studio.players.seek(record.id, to: 4.5)
        studio.assistantStates[.minutes(record.id)] = .ready
        studio.open(record)
        XCTAssertEqual(studio.initialTime, 4.5)
        XCTAssertEqual(SectionTab.initial(for: record, in: studio), .minutes)
        studio.markAssistantRead(.minutes(record.id))
        studio.assistantStates[.chat(record.id)] = .ready
        XCTAssertEqual(SectionTab.initial(for: record, in: studio), .chat)
        studio.show(.all)
        studio.query = "ответ"
        studio.selectPreview(record)
        XCTAssertEqual(studio.initialTime, 9)
        XCTAssertEqual(SectionTab.initial(for: record, in: studio), .text)
        XCTAssertEqual(studio.assistantTarget(for: record.id), .chat(record.id))
    }
    @MainActor func testSharedPlayheadLifetime() async throws {
        let store = PlayerStore()
        let id = UUID()
        let url = try self.store().root.appending(path: "missing.mp4")
        let main = store.player(for: id, url: url, duration: 60, at: 12)
        store.attach(id, player: main)
        let window = store.player(for: id, url: url, duration: 60, at: 0)
        store.attach(id, player: window)
        XCTAssertTrue(window === main)
        window.seek(14)
        store.detach(id)
        XCTAssertEqual(main.at, 14)
        store.seek(id, to: 88)
        XCTAssertEqual(window.at, 60)
        store.detach(id)
        XCTAssertEqual(store.position(id), 60)
        store.remove(id)
        XCTAssertEqual(store.position(id), 0)
    }
    func testConditionalUpdateButton() {
        for stage in [AppUpdates.State.idle, .checking, .current, .failed, .stopped] {
            XCTAssertNil(DownloadIndicator.visible(state: stage, known: false, modelDownload: false))
            XCTAssertEqual(DownloadIndicator.visible(state: stage, known: false, modelDownload: true), .models)
        }
        for stage in [AppUpdates.State.downloading, .verifying, .ready, .stopped] {
            XCTAssertEqual(DownloadIndicator.visible(state: stage, known: true, modelDownload: false), .update)
        }
    }
    @MainActor func testOtherWindowCannotRemoveCopyWhileOriginalIsBeingChecked() async throws {
        let storage = try store()
        let app = Studio(storage: storage)
        app.start()
        let r = try imported(storage)
        app.library.recordings = [r]
        XCTAssertTrue(app.reserveFile(r.id))
        XCTAssertFalse(app.reserveFile(r.id))
        app.delete(r)
        XCTAssertNotNil(app.recording(r.id))
        XCTAssertNotNil(app.updateBlocker)
        app.releaseFile(r.id)
        app.delete(r)
        XCTAssertNil(app.recording(r.id))
        XCTAssertFalse(app.reserveFile(r.id))
        app.finish()
    }
    @MainActor func testLegacyDatesRequireMatchingOriginal() async throws {
        let storage = try store()
        var ok = try imported(storage, name: "Same")
        var changed = try imported(storage, name: "Replaced")
        ok.fileCreated = nil
        changed.fileCreated = nil
        try Data("unrelated".utf8).write(to: changed.source)
        var library = try storage.load()
        library.recordings = [ok, changed]
        try storage.save(library)
        let studio = Studio(storage: storage)
        let ready = expectation(description: "Date backfill")
        let token = studio.$library.first { $0.recordings.first?.fileCreated != nil }.sink { _ in ready.fulfill() }
        defer {
            token.cancel()
            studio.finish()
        }
        studio.start()
        await fulfillment(of: [ready], timeout: 3)
        let updated = try storage.load().recordings
        XCTAssertEqual(updated.first?.fileCreated, Recording.creationDate(of: ok.source))
        XCTAssertNil(updated.last?.fileCreated)
    }
}
