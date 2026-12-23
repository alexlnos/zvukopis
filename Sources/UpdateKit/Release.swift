import CryptoKit
import Foundation

package enum UpdateError: String, LocalizedError {
    case signature = "Подпись обновления не прошла проверку. Оставили текущую версию. Повторите проверку позже."
    case manifest = "Не удалось прочитать данные релиза. Проверьте обновления позже."
    case checksum = "Архив повреждён или загружен не полностью. Скачайте обновление заново."
    case location =
        "Переместите Звукопись в папку «Программы» вашего пользователя, откройте её оттуда и повторите установку."
    case disk = "Для обновления нужно больше места. Освободите не менее 500 МБ и повторите попытку."
    case archive =
        "Не удалось проверить приложение в архиве. Текущая версия сохранена. Скачайте обновление заново."
    case install =
        "Не удалось заменить приложение. Проверьте права на папку «Программы» или установите новую версию с GitHub вручную."
    case relaunch = "Новая версия не запустилась. Восстановлена предыдущая версия. Проверьте релиз на GitHub."
    case network = "GitHub недоступен. Проверьте подключение к интернету и повторите попытку."
    case missing = "Для последнего релиза ещё нет подписанного обновления. Повторите проверку позже."
    case limit = "GitHub временно ограничил загрузку. Повторите попытку позже."
    case storage = "Не удалось сохранить обновление. Проверьте свободное место и права доступа к папке кеша."
    case incompatible = "Для этой версии нужна более новая macOS. Посмотрите требования на странице релиза."
    package var errorDescription: String? { rawValue }
}

package struct Release: Codable, Equatable, Sendable {
    package static let releases = URL(string: "https://github.com/alexlnos/zvukopis/releases")!
    package static let feed = releases.appending(path: "latest/download/Zvukopis-update.json")
    package let version: String
    package let build: Int
    package let minimumSystem: String
    package let size: Int64
    package let sha256: String
    package var page: URL { Self.releases.appending(path: "tag/v\(version)") }
    package var archive: URL {
        Self.releases.appending(path: "download/v\(version)/Zvukopis-\(version)-arm64.zip")
    }

    package init(version: String, build: Int, minimumSystem: String, size: Int64, sha256: String) {
        self.version = version
        self.build = build
        self.minimumSystem = minimumSystem
        self.size = size
        self.sha256 = sha256
    }
    static func components(_ version: String, system: Bool = false) throws -> [Int] {
        let parts = version.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3 || (system && parts.count == 2) else { throw UpdateError.manifest }
        return try parts.map {
            guard let n = Int($0), (0...999999).contains(n), String(n) == $0 else { throw UpdateError.manifest }
            return n
        }
    }
    static func verified(_ data: Data, key: Data) throws -> Release {
        struct Signed: Decodable { let payload, signature: Data }
        guard data.count <= 16_384, let signed = try? JSONDecoder().decode(Signed.self, from: data),
            let verifier = try? Curve25519.Signing.PublicKey(rawRepresentation: key),
            verifier.isValidSignature(signed.signature, for: signed.payload)
        else { throw UpdateError.signature }
        guard let item = try? JSONDecoder().decode(Release.self, from: signed.payload),
            (1...134_217_728).contains(item.size), item.build > 0,
            item.sha256.utf8.count == 64,
            item.sha256.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) })
        else { throw UpdateError.manifest }
        _ = try components(item.version)
        _ = try components(item.minimumSystem, system: true)
        return item
    }
    package func isNewer(than version: String, build: Int) throws -> Bool {
        let current = try Self.components(version)
        let proposed = try Self.components(self.version)
        return self.build > build && current.lexicographicallyPrecedes(proposed)
    }
    func requireCompatibleSystem() throws {
        let minimum = try Self.components(minimumSystem, system: true)
        let system = OperatingSystemVersion(
            majorVersion: minimum[0], minorVersion: minimum[1],
            patchVersion: minimum.count == 3 ? minimum[2] : 0)
        guard ProcessInfo.processInfo.isOperatingSystemAtLeast(system) else { throw UpdateError.incompatible }
    }
    func verify(_ data: Data) throws {
        guard data.count == size,
            SHA256.hash(data: data).map({ String(format: "%02x", $0) }).joined() == sha256
        else { throw UpdateError.checksum }
    }
}

package struct AppIdentity: Sendable {
    package let version: String
    package let build: Int
    package let key: Data
    let minimumSystem: String
    package init(app: URL) throws {
        let path = app.appending(path: "Contents/Info.plist")
        guard let bytes = try? Data(contentsOf: path),
            let info = try? PropertyListSerialization.propertyList(from: bytes, format: nil) as? [String: Any],
            info["CFBundleIdentifier"] as? String == "ru.zvukopis.mac",
            info["CFBundleExecutable"] as? String == "Zvukopis",
            let version = info["CFBundleShortVersionString"] as? String,
            let build = Int(info["CFBundleVersion"] as? String ?? ""), build > 0,
            let minimum = info["LSMinimumSystemVersion"] as? String,
            let key = Data(base64Encoded: info["ZvukopisUpdatePublicKey"] as? String ?? ""), key.count == 32
        else { throw UpdateError.archive }
        _ = try Release.components(version)
        self.version = version
        self.build = build
        self.key = key
        minimumSystem = minimum
    }
}
