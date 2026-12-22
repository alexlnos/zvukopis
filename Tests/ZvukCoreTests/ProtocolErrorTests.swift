import XCTest

@testable import ZvukCore
@testable import Zvukopis

final class ProtocolErrorTests: XCTestCase {
    func testCLIRejectsRevokedLoginWithoutDisplayingDiagnostics() async throws {
        let script = """
            head -c 120000 /dev/zero >&2
            cat >&2
            printf '\\nERROR: Failed to refresh token: refresh token was revoked.\\n' >&2
            printf 'ERROR: workspace routing discovery unauthorized (401)\\n' >&2
            exit 1
            """
        let transcript = String(repeating: "[00:01] Частная реплика.\\n", count: 5000)
        let result = try await Command.launch(
            URL(fileURLWithPath: "/bin/sh"), ["-c", script], input: Data(transcript.utf8), timeout: 10,
            diagnoseFailure: true)
        XCTAssertEqual(result.code, 1)
        XCTAssertTrue(result.data.isEmpty)
        XCTAssertEqual(result.failure, .authorization)
        let problem = MinutesFailure.command(.codex, result: result)
        XCTAssertEqual(problem.action, .login)
        XCTAssertTrue(problem.nextStep.contains("Войти в Codex"))
        XCTAssertFalse(problem.localizedDescription.contains("Частная"))
        XCTAssertFalse(problem.localizedDescription.contains("token"))
        XCTAssertEqual(MinutesFailure.command(.claude, result: result).action, .key)
    }

    func testCLIErrorOnStandardOutputIsClassifiedAndDiscarded() async throws {
        let result = try await Command.launch(
            URL(fileURLWithPath: "/bin/sh"),
            ["-c", "printf 'invalid api key: sensitive-content'\nexit 1"], timeout: 5, diagnoseFailure: true)
        XCTAssertEqual(result.failure, .authorization)
        XCTAssertTrue(result.data.isEmpty)
        XCTAssertEqual(MinutesFailure.command(.claude, result: result).action, .key)
    }

    func testSuccessKeepsOnlyOutputAndIgnoresWarnings() async throws {
        let script = """
            printf 'WARNING: unauthorized (401)\\n' >&2
            cat
            """
        let json = Data(#"{"summary":"Готово","tasks":[],"decisions":[]}"#.utf8)
        let result = try await Command.launch(
            URL(fileURLWithPath: "/bin/sh"), ["-c", script], input: json, timeout: 4, diagnoseFailure: true)
        XCTAssertEqual(result.code, 0)
        XCTAssertNil(result.failure)
        XCTAssertEqual(result.data, json)
        XCTAssertEqual(try ProtocolService.parse(String(decoding: result.data, as: UTF8.self)).summary, "Готово")
    }

    func testTimeoutAndCancellationAreDistinct() async throws {
        let executable = URL(fileURLWithPath: "/bin/cat")
        let timeout = try await Command.launch(
            URL(fileURLWithPath: "/bin/sleep"), ["4"], timeout: 0.15, diagnoseFailure: true)
        XCTAssertEqual(timeout.failure, .timeout)
        let task = Task {
            try await Command.launch(
                executable, [], input: Data(count: 120000), timeout: 10, diagnoseFailure: true)
        }
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("Запрос не отменён")
        } catch is CancellationError {}
    }

    func testKnownErrorsHaveActionsAndNeverEchoPrivateValues() {
        let cases: [(String, CommandFailure)] = [
            ("ERROR: refresh_token_revoked", .authorization),
            ("ERROR: 403 Forbidden", .denied),
            ("[00:01] Спикер: unauthorized\nERROR: 429 Too Many Requests", .quota),
            ("error: unexpected argument --bad-option", .arguments),
            ("ERROR: failed to connect", .connection),
            ("ERROR: model_not_found", .model),
            ("ERROR: 503 Service Unavailable", .service),
        ]
        for (message, expected) in cases {
            let category = CommandFailure.classify(Data(message.utf8))
            XCTAssertEqual(category, expected)
            let issue = MinutesFailure.command(
                .codex, result: CommandResult(data: Data("private-data".utf8), code: 1, failure: category))
            XCTAssertFalse(issue.nextStep.isEmpty)
            XCTAssertFalse(issue.localizedDescription.contains("private-data"))
        }
        XCTAssertNil(CommandFailure.classify(Data("[01:02] Спикер 1: usage limit".utf8)))
        XCTAssertEqual(
            CommandFailure.classify(Data("WARN: model_not_found\nERROR: failed to connect".utf8)), .connection)
    }

    func testHTTPProblemsDifferentiateLoginLimitsBillingAndNetwork() {
        let secretBody = Data(#"{"error":{"message":"sensitive-content","code":"insufficient_quota"}}"#.utf8)
        for status in [400, 401, 402, 403, 404, 408, 413, 422, 429, 500, 503, 504, 529] {
            let problem = MinutesFailure.http(.openAI, status: status, body: secretBody)
            XCTAssertFalse(problem.localizedDescription.contains("sensitive-content"))
            XCTAssertFalse(problem.nextStep.isEmpty)
            XCTAssertEqual(problem.code, "HTTP \(status)")
        }
        XCTAssertEqual(MinutesFailure.http(.openAI, status: 401, body: secretBody).action, .key)
        XCTAssertEqual(MinutesFailure.http(.openAI, status: 403, body: secretBody).action, .provider)
        XCTAssertTrue(MinutesFailure.http(.openAI, status: 429, body: secretBody).nextStep.contains("баланс"))
        XCTAssertTrue(
            MinutesFailure.http(.anthropic, status: 429, body: Data(), retryAfter: "30").nextStep.contains("30 с"))
        XCTAssertEqual(
            MinutesFailure.describe(URLError(.notConnectedToInternet), provider: .openAI).action, .connection)
        XCTAssertTrue(MinutesFailure.describe(URLError(.timedOut), provider: .anthropic).title.contains("вовремя"))
        XCTAssertThrowsError(try ProtocolService.parse(#"{"summary":"","decisions":[],"tasks":[]}"#)) {
            XCTAssertEqual($0 as? MinutesFailure, .invalidResponse)
        }
    }

    func testReconfirmExactPreviewIncludingRecording() async throws {
        var a = Recording(source: URL(fileURLWithPath: "/a.wav"))
        a.transcript = Transcript([Phrase(start: 0, end: 1, text: "Привет.")], names: ["Лена"])
        var b = Recording(source: URL(fileURLWithPath: "/b.wav"))
        b.transcript = a.transcript
        let preview = MinutesRequest(a, provider: .codex, masked: true)
        let other = MinutesRequest(b, provider: .codex, masked: true)
        XCTAssertEqual(preview.text, other.text)
        XCTAssertNotEqual(preview, other)
        for approved in [nil, Optional(other)] {
            do {
                _ = try await ProtocolService.generate(preview, approved: approved) { _, _ in
                    XCTFail("Нет согласия на этот текст")
                }
                XCTFail("Нельзя отправить текст другой записи")
            } catch let error as Issue {
                XCTAssertTrue(error.message.contains("Подтвердите"))
            }
        }
    }

    @MainActor
    func testLoginStatusCannotSilentlyOverrideServerRejection() {
        let studio = Studio(
            storage: Storage(root: FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)))
        XCTAssertTrue(Studio.CodexAccess.saved.canSend)
        XCTAssertNotEqual(Studio.CodexAccess.saved.status, Studio.CodexAccess.verified.status)
        studio.reportCodexFailure()
        studio.checkCLI()
        XCTAssertEqual(studio.codexAccess, .rejected)
        XCTAssertFalse(studio.codexAccess.canSend)
        studio.reportCodexSuccess()
        XCTAssertTrue(studio.codexAccess.canSend)
    }

    func testLocalFileGuidanceAndLegacyMessage() {
        let legacy = "Исходник изменился во время обработки. Сохраните файл и повторите попытку."
        XCTAssertTrue(AppFailure.savedMessage(legacy).contains("Повторить"))
        XCTAssertTrue(
            AppFailure.message(CocoaError(.fileReadNoSuchFile), during: .processing).contains("выберите"))
        XCTAssertTrue(AppFailure.message(CocoaError(.fileWriteOutOfSpace), during: .save).contains("Освободите"))
        let error = NSError(domain: "com.example", code: 12, userInfo: [NSLocalizedDescriptionKey: "private-data"])
        XCTAssertFalse(AppFailure.message(error, during: .model).contains("private-data"))
    }
}
