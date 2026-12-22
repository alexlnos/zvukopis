import XCTest

@testable import ZvukCore
@testable import Zvukopis

final class AssistantTests: XCTestCase {
    func testLargeTranscriptKeepsSourceNumbersAcrossParts() throws {
        var r = recording()
        r.transcript.phrases[0].text = String(repeating: "Пример фразы. ", count: 8000)
        let request = MinutesRequest(r, provider: .codex, masked: true, question: "О чём речь?")
        XCTAssertGreaterThan(request.chunks.count, 1)
        XCTAssertTrue(request.chunks.allSatisfy { $0.utf8.count <= 72000 })
        for chunk in request.chunks where chunk.contains("#1 ") {
            XCTAssertEqual(request.references([1], in: chunk), [r.transcript.phrases[0].id])
            XCTAssertTrue(request.payload(chunk).contains("О чём речь?"))
        }
        XCTAssertEqual(request.references([2], in: request.chunks[0]), [])
    }

    func testUnusableEffortSuggestsAutomaticMode() {
        let message = CommandFailure.classify(Data("ERROR: unsupported value: reasoning.effort".utf8))
        XCTAssertEqual(message, .effort)
        let error = MinutesFailure.http(
            .openAI, status: 400, body: Data(#"{"error":{"param":"reasoning.effort"}}"#.utf8))
        XCTAssertTrue(error.nextStep.contains("Авто"))
    }
    private func recording() -> Recording {
        var r = Recording(source: URL(fileURLWithPath: "/example.mp4"), diarize: true)
        r.status = .ready
        r.transcript = Transcript(
            [
                Phrase(start: 1, end: 2, text: "Встреча в пятницу."),
                Phrase(start: 4, end: 6, speaker: 1, text: "Я отправлю приглашение."),
            ], names: ["Алёна", "Олег"])
        return r
    }
    func testCatalogAndEffortValidation() throws {
        let input = Data(
            #"{"models":[{"slug":"gpt-test","display_name":"Test","visibility":"list","supported_reasoning_levels":[{"effort":"low"},{"effort":"high"},{"effort":"invalid"}]},{"slug":"gpt-test","visibility":"list"},{"slug":"private","visibility":"hide"},{"slug":"--other","visibility":"list"}]}"#
                .utf8)
        let list = AssistantModel.catalog(input)
        XCTAssertEqual(list.map(\.id), ["gpt-test"])
        XCTAssertEqual(list.first?.levels, ["low", "high"])
        XCTAssertThrowsError(try AssistantSettings(model: "--other").validate(for: .codex))
        XCTAssertThrowsError(try AssistantSettings(model: "gpt-test", effort: "bad").validate(for: .codex))
        XCTAssertThrowsError(try AssistantSettings(model: "gpt-test").validate(for: .openAI))
        for provider in Provider.allCases {
            XCTAssertNoThrow(try AssistantSettings.defaults(provider).validate(for: provider))
        }
    }
    func testSettingsAreAppliedToAllTransports() throws {
        let settings = AssistantSettings(model: "gpt-6.2-sol", effort: "high")
        let cli = ProtocolService.cliArguments("codex", settings: settings)
        XCTAssertEqual(cli.last, "-")
        XCTAssertTrue(cli.contains("model_reasoning_effort=\"high\""))
        for item in [
            "--json", "--ephemeral", "--ignore-user-config", "read-only", "shell_tool", "--model", settings.model,
        ] {
            XCTAssertTrue(cli.contains(item))
        }
        let other = ProtocolService.cliArguments(
            "claude", settings: AssistantSettings(model: "haiku", effort: "low"))
        XCTAssertTrue(other.contains("haiku") && other.contains("--effort") && other.contains("low"))
        let open = ProtocolService.requestBody(.openAI, prompt: "test", chunk: "hi", settings: settings)
        XCTAssertEqual(open["model"] as? String, settings.model)
        XCTAssertEqual(open["store"] as? Bool, false)
        XCTAssertEqual(open["stream"] as? Bool, true)
        XCTAssertEqual((open["reasoning"] as? [String: String])?["effort"], "high")
        let anthropic = ProtocolService.requestBody(
            .anthropic, prompt: "test", chunk: "hi",
            settings: AssistantSettings(model: "claude-sonnet-5-5", effort: "medium"))
        XCTAssertEqual((anthropic["output_config"] as? [String: String])?["effort"], "medium")
    }
    func testChatIsBoundToPreviewAndPreviousMessages() async throws {
        var r = recording()
        let settings = AssistantSettings(model: "gpt-6.2-sol", effort: "low")
        let approved = MinutesRequest(r, provider: .codex, masked: true, settings: settings, question: "Когда?")
        XCTAssertTrue(approved.preview.contains("#1 [00:01] Спикер 1:"))
        XCTAssertFalse(approved.preview.contains("Алёна"))
        for attempted in [
            MinutesRequest(r, provider: .codex, masked: true, settings: settings, question: "Кто?"),
            MinutesRequest(
                r, provider: .codex, masked: true,
                settings: AssistantSettings(model: settings.model, effort: "high"), question: "Когда?"),
            MinutesRequest(
                r, provider: .codex, masked: true, settings: AssistantSettings(model: "gpt-6.1-sol"),
                question: "Когда?"),
        ] {
            do {
                _ = try await ProtocolService.ask(attempted, approved: approved) { _, _ in
                    XCTFail("Запрос без проверки")
                }
                XCTFail("Принято подтверждение другого запроса")
            } catch let error as Issue { XCTAssertTrue(error.message.contains("Подтвердите")) }
        }
        r.chat = [ChatExchange(request: approved, answer: "В пятницу.", phraseIDs: [r.transcript.phrases[0].id])]
        let followup = MinutesRequest(
            r, provider: .codex, masked: true, settings: settings, question: "Кто отправит приглашение?")
        XCTAssertTrue(followup.conversation.contains("Когда?"))
        XCTAssertFalse(
            MinutesRequest(r, provider: .openAI, masked: true, question: "А кто?").preview.contains("Когда?"))
        XCTAssertTrue(MinutesRequest(r, provider: .codex, masked: false, question: "А кто?").conversation.isEmpty)
        XCTAssertTrue(MinutesRequest(r, provider: .codex, masked: true).conversation.isEmpty)
        r.transcript.phrases[0].text = "Встреча в среду."
        XCTAssertTrue(MinutesRequest(r, provider: .codex, masked: true, question: "А кто?").conversation.isEmpty)
        let copy = try JSONDecoder().decode(Recording.self, from: JSONEncoder().encode(r))
        XCTAssertEqual(copy.chat, r.chat)
        XCTAssertFalse(try ExportOptions().render(copy).contains("Когда?"))
    }
    func testReferencesMustBelongToCurrentPart() throws {
        let r = recording()
        let req = MinutesRequest(r, provider: .codex, masked: true, question: "Что решили?")
        let first = String(try XCTUnwrap(req.text.split(separator: "\n").first))
        XCTAssertEqual(req.references([-1, 1, 2, 3, 1], in: first), [r.transcript.phrases[0].id])
        let answer = try ProtocolService.answer(
            #"{"answer":"В пятницу","lines":[1,999]}"#, request: req, chunk: first)
        XCTAssertEqual(answer?.1, [r.transcript.phrases[0].id])
        XCTAssertNil(
            try ProtocolService.answer(
                #"{"answer":"Непроверенное утверждение","lines":[2]}"#, request: req, chunk: first))
        var value = Minutes(summary: "", decisions: ["Другое"], tasks: [])
        let result =
            #"{"summary":"Новая дата","decisions":["Встреча в пятницу"],"tasks":[{"what":"Пригласить","who":"Спикер 2","when":""}],"evidence":[{"kind":"decision","index":1,"explanation":"Согласована дата","lines":[1,1]},{"kind":"task","index":1,"explanation":"Обещал отправить приглашение","lines":[2]},{"kind":"task","index":5,"explanation":"Лишнее","lines":[1]}]}"#
        try ProtocolService.merge(result, request: req, chunk: req.text, into: &value)
        XCTAssertEqual(value.notes?.map(\.index), [1, 0])
        XCTAssertEqual(value.notes?.flatMap(\.phraseIDs), r.transcript.phrases.map(\.id))
        XCTAssertEqual(value.decisions.count, 2)
        XCTAssertEqual(try JSONDecoder().decode(Minutes.self, from: JSONEncoder().encode(value)), value)
    }
    func testEventsOnlyPublishPublicSummaries() throws {
        let json = Data(
            #"{"type":"item.completed","item":{"type":"reasoning","text":"Сводка для пользователя"}}"#.utf8)
        XCTAssertEqual(AssistantEvents.codex(json).update, .summary("Сводка для пользователя"))
        let message = AssistantEvents.codex(
            Data(#"{"type":"item.completed","item":{"type":"agent_message","text":"response"}}"#.utf8))
        XCTAssertNil(message.update)
        XCTAssertEqual(message.result, "response")
        let unknown = AssistantEvents.codex(
            Data(#"{"type":"item.completed","item":{"type":"raw_reasoning","text":"secret"}}"#.utf8))
        XCTAssertNil(unknown.update)
        XCTAssertNil(unknown.result)
        var stream = AssistantEvents()
        XCTAssertNil(try stream.openAI(Data(#"{"type":"response.reasoning_text.delta","delta":"private"}"#.utf8)))
        XCTAssertEqual(
            try stream.openAI(Data(#"{"type":"response.reasoning_summary_text.delta","delta":"Сводка"}"#.utf8)),
            .summary("Сводка"))
        _ = try stream.openAI(Data(#"{"type":"response.output_text.delta","delta":"answer"}"#.utf8))
        XCTAssertFalse(stream.finished)
        _ = try stream.openAI(Data(#"{"type":"response.completed"}"#.utf8))
        XCTAssertTrue(stream.finished)
        XCTAssertEqual(stream.text, "answer")
    }
    @MainActor func testModelPreferenceRoundTripAndSeparation() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let studio = Studio(storage: Storage(root: root))
        studio.start()
        let choice = AssistantSettings(model: "gpt-6.2-sol", effort: "high")
        studio.chooseAssistant(choice, for: .openAI)
        studio.chooseAssistant(choice, for: .claude)
        studio.finish()
        let reopened = Studio(storage: Storage(root: root))
        reopened.start()
        XCTAssertEqual(reopened.assistant(.openAI), choice)
        XCTAssertEqual(reopened.assistant(.claude), .defaults(.claude))
        reopened.finish()
    }
}
