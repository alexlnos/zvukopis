import FluidAudio
import Foundation

package enum SpeechModel: String, Codable, CaseIterable, Identifiable, Sendable {
    case gigaAM4 = "gigaam-v4-e2e-rnnt"
    case gigaAM = "gigaam-v3-e2e-rnnt"
    case small = "whisper-small"
    case turbo = "whisper-large-v3-turbo"
    case voices = "pyannote-community-1"
    case silero63 = "silero-vad-v6.3"
    case silero = "silero-vad-v6.2"
    package var id: String { rawValue }
    private var isVAD: Bool { self == .silero || self == .silero63 }
    package var isSpeech: Bool { !isVAD && self != .voices }
    package var isGigaAM: Bool { self == .gigaAM4 || self == .gigaAM }
    package var automaticLanguage: String? {
        switch self {
        case .gigaAM4: localized("Русский и английский")
        case .gigaAM: localized("Русский")
        default: nil
        }
    }
    package var title: String {
        switch self {
        case .gigaAM4: "GigaAM v4"
        case .gigaAM: "GigaAM v3"
        case .small: "Whisper Small"
        case .turbo: "Whisper Large v3 Turbo"
        case .silero63: "Silero VAD 6.3"
        case .silero: "Silero VAD 6.2"
        case .voices: localized("Разделение по спикерам")
        }
    }
    package var subtitle: String {
        switch self {
        case .gigaAM4: localized("Русский и английский · RNNT Q8 · от 8 ГБ памяти")
        case .gigaAM: localized("Русский · RNNT Q8 · от 8 ГБ памяти")
        case .small: localized("Многоязычная · от 8 ГБ памяти")
        case .turbo: localized("Многоязычная · рекомендуется 16 ГБ памяти")
        case .silero63: localized("Поиск речи и коротких пауз · приоритет над 6.2")
        case .silero: localized("Поиск речи и пауз · используется без версии 6.3")
        case .voices: localized("Pyannote Community-1 · Core ML · от 8 ГБ памяти")
        }
    }
    package var file: String {
        rawValue + (isGigaAM ? "-Q8_0" : isVAD ? "-F32" : "-F16") + ".gguf"
    }
    package var size: Int64 {
        switch self {
        case .gigaAM4: 255_076_352
        case .gigaAM: 273_724_832
        case .small: 492_888_480
        case .turbo: 1_625_935_488
        case .silero, .silero63: 1_241_056
        case .voices: 25_000_000
        }
    }
    private var revision: String {
        switch self {
        case .gigaAM4: "442d9ac7b0e71f6db48ad8021600a51bf48509c8"
        case .gigaAM: "3efd5b39882ceadca5570a8fb9fa1a2c801d6d6d"
        case .small: "4afdc7942ecf1997f359deae48a63506b062eac4"
        case .turbo: "18ada752005f5fddef499256f9a458d0b37a203a"
        case .silero: "a9b2d61c20ae4ddf3644edb34969e8185a485448"
        case .voices, .silero63: ""
        }
    }
    private var digest: String {
        switch self {
        case .gigaAM4: "debd6179b9948beba5c60c0944285e577f732610dd50dee1233884e4b46e3e29"
        case .gigaAM: "78d63b47723b7f8d78c6113a6ef983b5a86e2a86f6c273e1f5cb6967b1c4467a"
        case .small: "bef65e1ac9d012269453243243aac0d0f67792693ba6c99b584a124e0ee326fc"
        case .turbo: "c8506ddfa3d4eb9279170d722a75422db00dbdbd7618531bbb81926e0598eb8f"
        case .silero: "0d871a800c420fdd5d1b17a3aea4296d1c39608f0ff4a9295eb76457eb1c88e6"
        case .silero63: "fdee313431edd90d805464aa54ebbdcea751b6ba0f161511f318bda17c6c535c"
        case .voices: ""
        }
    }
    package func path(in storage: Storage) -> URL {
        storage.models.appending(path: self == .voices ? "Voices" : file)
    }
    package var downloadSize: Int64 { self == .silero63 ? Silero63.downloadSize : size }
    static func detector(in storage: Storage) -> SpeechModel? {
        [SpeechModel.silero63, .silero].first { $0.exists(in: storage) }
    }
    package func exists(in storage: Storage) -> Bool {
        let url = path(in: storage)
        if self == .voices { return FileManager.default.fileExists(atPath: url.appending(path: ".ready").path) }
        return (try? FileIdentity(url).size) == size
    }
    package func discovered() -> URL? {
        guard self != .voices else { return nil }
        let fm = FileManager.default
        let env = ProcessInfo.processInfo.environment
        let hub =
            env["HF_HUB_CACHE"] ?? (env["HF_HOME"] ?? fm.homeDirectoryForCurrentUser.path + "/.cache/huggingface")
            + "/hub"
        let snapshots = URL(fileURLWithPath: hub).appending(
            path: "models--handy-computer--\(rawValue)-gguf/snapshots")
        let dirs = (try? fm.contentsOfDirectory(at: snapshots, includingPropertiesForKeys: nil)) ?? []
        return dirs.map { $0.appending(path: file).resolvingSymlinksInPath() }
            .first { (try? FileIdentity($0).size) == size }
    }
    package func install(
        in storage: Storage, from local: URL? = nil,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws {
        let fm = FileManager.default
        let destination = path(in: storage)
        let tmp = storage.models.appending(path: UUID().uuidString)
        defer { try? fm.removeItem(at: tmp) }
        if self == .voices {
            try fm.createDirectory(at: tmp, withIntermediateDirectories: true)
            ModelHub.offlineMode = false
            defer { ModelHub.offlineMode = true }
            _ = try await OfflineDiarizerModels.load(from: tmp) { update in
                progress(update.fractionCompleted)
            }
            try Task.checkCancellation()
            try Data().write(to: tmp.appending(path: ".ready"))
        } else {
            if let local {
                try fm.copyItem(at: local.resolvingSymlinksInPath(), to: tmp)
            } else {
                let location =
                    self == .silero63
                    ? Silero63.source
                    : "https://huggingface.co/handy-computer/\(rawValue)-gguf/resolve/\(revision)/\(file)"
                guard let remote = URL(string: location) else {
                    throw Issue(localized("Недоступен адрес модели."))
                }
                let downloader = ModelDownload(size: downloadSize, progress: progress)
                let (url, response) = try await URLSession.shared.download(
                    for: URLRequest(url: remote), delegate: downloader)
                let code = (response as? HTTPURLResponse)?.statusCode ?? 0
                switch code {
                case 200...299: break
                case 404:
                    throw Issue(
                        localized(
                            "Файл модели недоступен. Обновите приложение или выберите локальную копию через кнопку папки."
                        )
                    )
                case 429:
                    throw Issue(localized("Сервер ограничил число загрузок. Повторите через несколько минут."))
                case 500...599:
                    throw Issue(localized("Сервер моделей временно недоступен. Повторите загрузку позже."))
                default:
                    throw Issue(
                        localized(
                            "Не удалось скачать модель. Проверьте доступ к \(self == .silero63 ? "GitHub":"Hugging Face") и повторите загрузку."
                        )
                    )
                }
                try fm.moveItem(at: url, to: tmp)
            }
            if self == .silero63, try FileIdentity(tmp).size == Silero63.downloadSize {
                try Silero63.convert(tmp)
            }
            guard try FileIdentity(tmp).size == size, try checksum(tmp) == digest else {
                throw Issue(localized("Файл не прошёл проверку. Скачайте модель заново или выберите \(file)."))
            }
        }
        try Task.checkCancellation()
        if fm.fileExists(atPath: destination.path) { try fm.removeItem(at: destination) }
        try fm.moveItem(at: tmp, to: destination)
    }
}

private final class ModelDownload: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    let size: Int64
    let progress: @Sendable (Double) -> Void
    init(size: Int64, progress: @escaping @Sendable (Double) -> Void) {
        self.size = size
        self.progress = progress
    }
    func urlSession(
        _ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL
    ) {}
    func urlSession(
        _ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64
    ) {
        progress(min(1, Double(totalBytesWritten) / Double(size)))
    }
}
