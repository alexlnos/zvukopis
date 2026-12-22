import Combine
import XCTest

@testable import ZvukCore
@testable import Zvukopis

final class AssistantJobTests: XCTestCase {
    private func recording(_ title: String) -> Recording {
        var item = Recording(source: URL(fileURLWithPath: "/\(title).mp4"), wantsMinutes: true)
        item.status = .ready
        item.transcript = Transcript([Phrase(start: 1, end: 4, text: "Встреча в пятницу.")], names: ["Имя"])
        return item
    }

    @MainActor private func studio(_ records: [Recording]) -> Studio {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let studio = Studio(storage: Storage(root: root))
        studio.start()
        studio.library.recordings = records
        studio.library.provider = .openAI
        XCTAssertTrue(studio.persist())
        return studio
    }

    @MainActor func testBackgroundResultSurvivesNavigationAndDoesNotChangeAnotherEditor() async throws {
        let a = recording("Встреча")
        let b = recording("Лекция")
        let studio = studio([a, b])
        let target = AssistantTarget.minutes(a.id)
        studio.open(a)
        let approved = studio.preview(a, target: target, masked: true)
        XCTAssertFalse(studio.hasAssistantJobs)
        XCTAssertFalse(studio.inQueue(a))
        let (wait, gate) = AsyncStream<Void>.makeStream()
        defer { gate.finish() }
        let task = try XCTUnwrap(
            studio.startAssistant(target, approved: approved, masked: true) {
                request, preview, activity, progress in
                XCTAssertEqual(request, preview)
                XCTAssertFalse(request.text.contains("Имя"))
                progress(2, 3)
                activity(.completed(1, 3))
                activity(.summary("Временная сводка"))
                for await _ in wait {}
                return .minutes(
                    Minutes(
                        summary: "В пятницу", decisions: [], tasks: [],
                        provider: request.provider, settings: request.settings))
            })
        XCTAssertNil(
            studio.startAssistant(target, approved: approved, masked: true) { _, _, _, _ in
                XCTFail("Повторный запрос")
                throw CancellationError()
            })
        let job = try XCTUnwrap(studio.assistantStates[target]?.job)
        let received = expectation(description: "Сводка пришла в фоне")
        let token = job.$summary.first { !$0.isEmpty }.sink { _ in received.fulfill() }
        defer { token.cancel() }
        studio.show(.queue)
        XCTAssertTrue(studio.inQueue(a))
        XCTAssertFalse(studio.inQueue(b))
        XCTAssertTrue(studio.canAnalyze)
        studio.open(b)
        studio.sheet = .rename(b.id)
        studio.library.provider = .anthropic
        studio.chooseAssistant(AssistantSettings(model: "gpt-6.2-sol", effort: "high"), for: .openAI)
        studio.change(a.id) { $0.title = "Новое название" }
        await fulfillment(of: [received], timeout: 3)
        XCTAssertEqual(job.part, 2)
        XCTAssertEqual(job.finished, 1)
        XCTAssertEqual(job.total, 3)
        gate.finish()
        await task.value
        XCTAssertEqual(studio.destination, .recording(b.id))
        XCTAssertEqual(studio.sheet?.id, Panel.rename(b.id).id)
        XCTAssertFalse(studio.hasAssistantJobs)
        XCTAssertFalse(studio.inQueue(a))
        XCTAssertEqual(studio.assistantTarget(for: a.id), target)
        studio.markAssistantRead(target)
        XCTAssertNil(studio.assistantTarget(for: a.id))
        let saved = try studio.storage.load()
        XCTAssertEqual(saved.provider, .anthropic)
        XCTAssertEqual(saved.recordings[0].minutes?.settings, approved.settings)
        XCTAssertEqual(saved.recordings[0].title, "Новое название")
        XCTAssertEqual(saved.recordings[0].minutes?.summary, "В пятницу")
        XCTAssertFalse(saved.recordings[0].wantsMinutes)
        XCTAssertNil(saved.recordings[1].minutes)
        XCTAssertFalse(
            String(decoding: try JSONEncoder().encode(saved), as: UTF8.self).contains("Временная сводка"))
    }

    @MainActor func testOnlyCurrentPreviewCanStartAJob() {
        let a = recording("А")
        let b = recording("Б")
        let studio = studio([a, b])
        let target = AssistantTarget.minutes(a.id)
        let preview = studio.preview(a, target: target, masked: true)
        let blocked: AssistantJob.Operation = { _, _, _, _ in
            XCTFail("Запрос без подтверждения")
            throw CancellationError()
        }
        XCTAssertNil(studio.startAssistant(.minutes(b.id), approved: preview, masked: true, operation: blocked))
        XCTAssertNil(studio.startAssistant(target, approved: preview, masked: false, operation: blocked))
        studio.library.provider = .codex
        XCTAssertNil(studio.startAssistant(target, approved: preview, masked: true, operation: blocked))
        studio.library.provider = .openAI
        studio.chooseAssistant(.init(model: "gpt-5-mini", effort: "low"), for: .openAI)
        XCTAssertNil(studio.startAssistant(target, approved: preview, masked: true, operation: blocked))
        studio.questions[a.id] = "Когда?"
        let question = studio.preview(a, target: .chat(a.id), masked: true)
        studio.questions[a.id] = "Кто?"
        XCTAssertNil(studio.startAssistant(.chat(a.id), approved: question, masked: true, operation: blocked))
        studio.questions[a.id] = "Когда?"
        studio.change(a.id) { $0.transcript.phrases[0].text = "Новая фраза" }
        XCTAssertNil(studio.startAssistant(.chat(a.id), approved: question, masked: true, operation: blocked))
        XCTAssertFalse(studio.hasAssistantJobs)
    }

    @MainActor func testParallelChatAndMinutesAreSavedIndependently() async throws {
        let a = recording("Разговор")
        let b = recording("Встреча")
        let studio = studio([a, b])
        studio.questions[a.id] = "Когда?"
        studio.questions[b.id] = "Черновик"
        let chat = AssistantTarget.chat(a.id)
        let minutes = AssistantTarget.minutes(a.id)
        let question = studio.preview(a, target: chat, masked: true)
        let preview = studio.preview(a, target: minutes, masked: false)
        let first = try XCTUnwrap(
            studio.startAssistant(chat, approved: question, masked: true) { input, _, _, _ in
                .answer(ChatExchange(request: input, answer: "В пятницу", phraseIDs: [a.transcript.phrases[0].id]))
            })
        let second = try XCTUnwrap(
            studio.startAssistant(minutes, approved: preview, masked: false) { _, _, _, _ in
                .minutes(Minutes(summary: "Решили", decisions: [], tasks: []))
            })
        studio.open(b)
        await first.value
        await second.value
        let saved = try studio.storage.load()
        XCTAssertEqual(saved.recordings[0].minutes?.summary, "Решили")
        XCTAssertEqual(saved.recordings[0].chat?.first?.answer, "В пятницу")
        XCTAssertEqual(studio.questions[b.id], "Черновик")
        XCTAssertNil(studio.questions[a.id])
        XCTAssertNil(saved.recordings[1].chat)
        XCTAssertFalse(studio.inQueue(a))
        XCTAssertEqual(studio.destination, .recording(b.id))
    }

    @MainActor func testFailureAndStaleResultKeepPreviousMinutesWithoutResending() async throws {
        var a = recording("Встреча")
        a.minutes = Minutes(summary: "Прошлый протокол", decisions: [], tasks: [])
        let studio = studio([a])
        let target = AssistantTarget.minutes(a.id)
        let preview = studio.preview(a, target: target, masked: true)
        let first = try XCTUnwrap(
            studio.startAssistant(target, approved: preview, masked: true) { _, _, _, _ in
                throw URLError(.notConnectedToInternet)
            })
        studio.show(.all)
        await first.value
        studio.open(a)
        XCTAssertEqual(studio.assistantStates[target]?.failure?.action, .connection)
        XCTAssertFalse(studio.hasAssistantJobs)
        XCTAssertTrue(studio.inQueue(a))
        XCTAssertEqual(studio.recording(a.id)?.minutes, a.minutes)
        let second = try XCTUnwrap(
            studio.startAssistant(target, approved: preview, masked: true) { _, _, _, _ in
                .minutes(Minutes(summary: "Устарело", decisions: [], tasks: []))
            })
        var revision = a
        revision.transcript.phrases[0].text = "Перенос на субботу."
        revision.minutesStale = true
        XCTAssertTrue(studio.edit(a, revision: revision, immediate: true))
        await second.value
        XCTAssertNotNil(studio.assistantStates[target]?.failure)
        let saved = try studio.storage.load().recordings[0]
        XCTAssertEqual(saved.minutes, a.minutes)
        XCTAssertEqual(saved.transcript, revision.transcript)
        XCTAssertTrue(saved.minutesStale)
    }

    @MainActor func testStopAndRetryIgnoreLateResultFromOriginalJob() async throws {
        let a = recording("А")
        let studio = studio([a])
        let target = AssistantTarget.minutes(a.id)
        let preview = studio.preview(a, target: target, masked: true)
        let (callbacks, channel) = AsyncStream<CheckedContinuation<Void, Never>>.makeStream()
        defer { channel.finish() }
        let first = try XCTUnwrap(
            studio.startAssistant(target, approved: preview, masked: true) { _, _, activity, _ in
                await withCheckedContinuation { channel.yield($0) }
                activity(.summary("Поздний ответ"))
                return .minutes(Minutes(summary: "Первый", decisions: [], tasks: []))
            })
        var iterator = callbacks.makeAsyncIterator()
        let resume = await iterator.next()
        studio.stopAssistant(target)
        XCTAssertTrue(first.isCancelled)
        let retry = try XCTUnwrap(
            studio.startAssistant(target, approved: preview, masked: true) { _, _, _, _ in
                .minutes(Minutes(summary: "Второй", decisions: [], tasks: []))
            })
        await retry.value
        resume?.resume()
        await first.value
        XCTAssertEqual(try studio.storage.load().recordings.first?.minutes?.summary, "Второй")
        XCTAssertNil(studio.assistantStates[target]?.failure)
    }

    @MainActor func testDeletionAndApplicationQuitCancelOnlyRelevantJobs() async throws {
        let a = recording("А")
        let b = recording("Б")
        let studio = studio([a, b])
        let (stream, gate) = AsyncStream<Void>.makeStream()
        defer { gate.finish() }
        let pending: AssistantJob.Operation = { _, _, _, _ in
            for await _ in stream {}
            return .minutes(Minutes(summary: "Не сохранять", decisions: [], tasks: []))
        }
        let first = try XCTUnwrap(
            studio.startAssistant(
                .minutes(a.id), approved: studio.preview(a, target: .minutes(a.id), masked: true), masked: true,
                operation: pending))
        let other = try XCTUnwrap(
            studio.startAssistant(
                .minutes(b.id), approved: studio.preview(b, target: .minutes(b.id), masked: true), masked: true,
                operation: pending))
        studio.questions[a.id] = "Тест"
        studio.delete(a)
        XCTAssertTrue(first.isCancelled)
        XCTAssertNil(studio.questions[a.id])
        XCTAssertFalse(other.isCancelled)
        XCTAssertTrue(studio.hasAssistantJobs)
        studio.finish()
        XCTAssertTrue(other.isCancelled)
        XCTAssertFalse(studio.hasAssistantJobs)
        gate.finish()
        await first.value
        await other.value
        let saved = try studio.storage.load()
        XCTAssertEqual(saved.recordings.map(\.id), [b.id])
        XCTAssertNil(saved.recordings.first?.minutes)
    }

    @MainActor func testSaveFailureRollsBackExistingProtocol() async throws {
        var a = recording("Встреча")
        a.minutes = Minutes(summary: "Предыдущая версия", decisions: [], tasks: [])
        let studio = studio([a])
        let index = studio.storage.root.appending(path: "Library.json")
        try FileManager.default.removeItem(at: index)
        try FileManager.default.createDirectory(at: index, withIntermediateDirectories: false)
        let target = AssistantTarget.minutes(a.id)
        let preview = studio.preview(a, target: target, masked: false)
        let task = try XCTUnwrap(
            studio.startAssistant(target, approved: preview, masked: false) { _, _, _, _ in
                .minutes(Minutes(summary: "Новая версия", decisions: [], tasks: []))
            })
        await task.value
        XCTAssertEqual(studio.recording(a.id)?.minutes, a.minutes)
        XCTAssertEqual(studio.assistantStates[target]?.failure?.title, "Не удалось сохранить ответ")
    }
}
