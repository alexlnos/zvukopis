import Foundation
import Observation

/// UI language is independent of the speech model and the language of recorded speech.
package enum InterfaceLanguage: String, CaseIterable, Sendable {
    case system, ru, en

    package static var current: Self { LanguagePreferences.shared.selection.resolved }
    private static let systemChoice: Self = {
        guard Bundle.main.bundleIdentifier?.hasPrefix("ru.zvukopis.mac") == true else { return .ru }
        return Bundle.main.preferredLocalizations.first?.hasPrefix("en") == true ? .en : .ru
    }()
    package var resolved: Self { self == .system ? Self.systemChoice : self }
    package var locale: Locale { Locale(identifier: resolved == .en ? "en_US" : "ru_RU") }
    private static func resources(_ code: String) -> Bundle {
        if let path = Bundle.main.resourceURL?.appending(path: code + ".lproj"), let bundle = Bundle(url: path) {
            return bundle
        }
        #if DEBUG
            // SwiftPM tests run in an XCTest bundle, outside the packaged Mac app.
            let source = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
                .deletingLastPathComponent().appending(path: "Resources/\(code).lproj")
            if let bundle = Bundle(url: source) { return bundle }
        #endif
        return .main
    }
    private static let english = resources("en")
    private static let russian = resources("ru")
    private var bundle: Bundle { resolved == .en ? Self.english : Self.russian }
    package func text(_ value: String.LocalizationValue) -> String {
        String(localized: value, bundle: bundle, locale: locale)
    }
    /// Only use with stable, app-authored values such as persisted enum raw values.
    package func label(_ key: String) -> String {
        bundle.localizedString(forKey: key, value: key, table: nil)
    }
}

/// Observation lets existing windows update without tearing down an editor or player.
/// Background tasks also read the setting when reporting progress and errors.
@Observable package final class LanguagePreferences: @unchecked Sendable {
    package static let shared = LanguagePreferences()
    package static let changed = Notification.Name("ZvukopisInterfaceLanguageChanged")
    private let lock = NSLock()
    private let key = "interface.language"
    @ObservationIgnored private var value: InterfaceLanguage
    private init() {
        value = InterfaceLanguage(rawValue: UserDefaults.standard.string(forKey: key) ?? "") ?? .system
    }
    package var selection: InterfaceLanguage {
        access(keyPath: \.selection)
        return lock.withLock { value }
    }
    @MainActor package func choose(_ language: InterfaceLanguage) {
        withMutation(keyPath: \.selection) {
            lock.withLock { value = language }
            UserDefaults.standard.set(language.rawValue, forKey: key)
        }
        NotificationCenter.default.post(name: Self.changed, object: nil)
    }
}

package func localized(_ value: String.LocalizationValue) -> String {
    InterfaceLanguage.current.text(value)
}
