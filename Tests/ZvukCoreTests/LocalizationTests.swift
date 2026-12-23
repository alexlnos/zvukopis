import XCTest

@testable import ZvukCore
@testable import Zvukopis

final class LocalizationTests: XCTestCase {
    func testEnglishCatalogAndStableRawValues() throws {
        let en = InterfaceLanguage.en
        let ru = InterfaceLanguage.ru
        XCTAssertEqual(en.text("Обновления"), "Updates")
        XCTAssertEqual(ru.text("Обновления"), "Обновления")
        XCTAssertEqual(en.text("Файл создан "), "File created ")
        let i = 7
        let file = "Встреча 100% @ 12:00"
        XCTAssertEqual(en.text("Спикер \(i)"), "Speaker 7")
        XCTAssertEqual(en.text("Изменить имя: \(file)"), "Rename: \(file)")
        XCTAssertEqual(ru.text("Имя спикера \(i)"), "Имя спикера 7")
        XCTAssertEqual(en.label(Stage.transcribing.rawValue), "Transcribing")
        XCTAssertEqual(en.label(MeetingSource.window.rawValue), "Window")
        XCTAssertEqual(en.label(LibraryOrder.date.rawValue), "By date")
        XCTAssertEqual(String(decoding: try JSONEncoder().encode(MeetingSource.window), as: UTF8.self), "\"Окно\"")
        XCTAssertEqual(try JSONDecoder().decode(Stage.self, from: Data("\"Готово\"".utf8)), .ready)
    }

    func testEnglishLabelsNeverTranslateUserNamesOrTheRecording() throws {
        let content = "Запись на русском. Keep this sentence as is."
        let r = Transcript(
            [Phrase(start: 1, end: 3, speaker: 0, text: content)],
            names: ["Настройки", "Спикер 2", Transcript.unassignedLabel])
        XCTAssertEqual(r.label(0, language: .en), "Настройки")
        XCTAssertEqual(r.label(0, masked: true, language: .en), "Speaker 1")
        XCTAssertEqual(r.label(1, language: .en), "Speaker 2")
        XCTAssertEqual(r.label(2, language: .en), "Unassigned")
        XCTAssertEqual(r.label(2, language: .ru), Transcript.unassignedLabel)
        var item = Recording(source: URL(fileURLWithPath: "/demo.m4a"))
        item.transcript = r
        let question = "Where?"
        let en = MinutesRequest(item, provider: .openAI, masked: true, question: question, language: .en)
        let ru = MinutesRequest(item, provider: .openAI, masked: true, question: question, language: .ru)
        XCTAssertEqual(en.preview, "User question: Where?\n\nTranscript:\n#1 [00:01] Speaker 1: \(content)")
        XCTAssertEqual(ru.preview, "Вопрос пользователя: Where?\n\nРасшифровка:\n#1 [00:01] Спикер 1: \(content)")
        XCTAssertNotEqual(en, ru)
        XCTAssertEqual(item.transcript, r)
        XCTAssertEqual(item.language, "ru")
    }

    func testCatalogFormatArgumentsMatchKeys() throws {
        let base = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
        let data = try Data(contentsOf: base.appending(path: "Resources/en.lproj/Localizable.strings"))
        let entries = try XCTUnwrap(
            PropertyListSerialization.propertyList(from: data, format: nil) as? [String: String])
        let arguments = try NSRegularExpression(pattern: #"%(?:lld|lf|d|u|@|%)"#)
        func placeholders(_ text: String) -> [String] {
            arguments.matches(in: text, range: NSRange(text.startIndex..., in: text)).map {
                (text as NSString).substring(with: $0.range)
            }
        }
        for (key, translation) in entries {
            XCTAssertFalse(translation.isEmpty)
            XCTAssertEqual(placeholders(key), placeholders(translation), key)
        }
    }
}
