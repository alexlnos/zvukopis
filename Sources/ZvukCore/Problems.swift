import Foundation

/// Only app-authored messages and numeric status codes can cross the provider
/// boundary. Rejected requests may contain private text in stderr or HTTP bodies.
package struct MinutesFailure: LocalizedError, Equatable {
    package enum Action { case login, key, retry, connection, provider }
    package let title: String
    package let nextStep: String
    package let action: Action
    package var code: String?
    package var part: String?
    package var errorDescription: String? { "\(title). \(nextStep)" }
    package var recoverySuggestion: String? { nextStep }

    package init(_ title: String, _ nextStep: String, _ action: Action = .retry, code: String? = nil) {
        self.title = title
        self.nextStep = nextStep
        self.action = action
        self.code = code
    }
    package static var expired: Self {
        MinutesFailure(
            localized("Сессия Codex завершена"),
            localized(
                "Нажмите «Войти в Codex», завершите вход в браузере и отправьте текст ещё раз. Если уже вошли, обновите статус входа."
            ),
            .login)
    }
    static var invalidResponse: Self {
        MinutesFailure(
            localized("Не удалось прочитать ответ сервиса"),
            localized("Повторите отправку. Если ошибка повторится, выберите другой сервис вверху."))
    }
    static func key(_ provider: Provider, missing: Bool = false) -> Self {
        Self(
            missing
                ? localized("Нужен API-ключ \(provider.company)")
                : localized("\(provider.company) отклонил API-ключ"),
            localized(
                "Введите действующий ключ \(provider.company) в поле выше, нажмите «Сохранить ключ» и повторите отправку."
            ),
            .key)
    }
    static func inaccessibleKey(_ provider: Provider) -> Self {
        Self(
            localized("Нет доступа к ключу \(provider.company)"),
            localized(
                "Разблокируйте Связку ключей macOS и разрешите доступ приложению. Если ключ удалён, сохраните его заново."
            ),
            .key)
    }
    static func command(_ provider: Provider, result: CommandResult) -> Self {
        let name = provider.rawValue
        var failure: Self
        switch result.failure {
        case .authorization: failure = provider == .codex ? .expired : .key(provider)
        case .denied: failure = .denied(provider)
        case .quota: failure = .limit(provider)
        case .connection: failure = .offline(provider.company)
        case .model: failure = .model(provider)
        case .effort: failure = .effort
        case .service: failure = .unavailable(provider)
        case .timeout:
            failure = Self(
                localized("\(name) не ответил за 5 минут"),
                localized("Проверьте интернет. Повторите отправку позже или выберите другой сервис."))
        case .arguments:
            failure = Self(
                localized("Эта версия \(name) не поддерживает отправку"),
                localized("Обновите \(name) и откройте протокол заново. Можно выбрать другой сервис вверху."),
                .provider)
        case nil:
            let tool = provider.executable ?? name
            failure = Self(
                localized("Не удалось запустить запрос через \(name)"),
                localized(
                    "В Терминале выполните \(tool) --version. Если команда не работает, переустановите \(name). Либо выберите другой сервис."
                ),
                .provider)
        }
        if result.failure == nil { failure.code = localized("\(name) · код \(result.code)") }
        return failure
    }
    static func http(_ provider: Provider, status: Int, body: Data, retryAfter: String? = nil) -> Self {
        let name = provider.company
        let obj = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any]
        let info = obj?["error"] as? [String: Any]
        let errorCode = info?["code"] as? String ?? ""
        let kind = info?["type"] as? String ?? ""
        let message = (info?["message"] as? String ?? "").lowercased()
        var failure: Self
        switch status {
        case 401: failure = .key(provider)
        case 403: failure = .denied(provider)
        case 402: failure = .billing(provider)
        case 400, 404, 413, 422:
            if (info?["param"] as? String)?.contains("effort") == true || message.contains("reasoning.effort") {
                failure = .effort
            } else if errorCode == "context_length_exceeded" || status == 413
                || message.contains("prompt is too long")
            {
                failure = Self(
                    localized("Текст слишком длинный для \(name)"),
                    localized(
                        "Выберите сервис с большим объёмом контекста или разделите запись на более короткие файлы."
                    ),
                    .provider)
            } else if errorCode == "model_not_found" || kind == "not_found_error" || status == 404 {
                failure = .model(provider)
            } else if message.contains("credit balance") {
                failure = .billing(provider)
            } else {
                failure = Self(
                    localized("\(name) отклонил формат запроса"),
                    localized(
                        "Проверьте обновления «Звукописи» или выберите другой сервис. Повтор без изменений может не помочь."
                    ),
                    .provider)
            }
        case 408, 504: failure = .timeout(provider)
        case 429:
            if ["insufficient_quota", "billing_hard_limit_reached"].contains(errorCode)
                || kind == "insufficient_quota"
            {
                failure = .billing(provider)
            } else if let retryAfter, let seconds = Int(retryAfter), (1...86400).contains(seconds) {
                failure = Self(
                    localized("Слишком много запросов к \(name)"),
                    localized("Подождите \(seconds) с и нажмите кнопку отправки ещё раз.")
                )
            } else {
                failure = .limit(provider)
            }
        case 500...599: failure = .unavailable(provider)
        default:
            failure = Self(
                localized("\(name) не принял запрос"),
                localized("Проверьте доступ к сервису и повторите позже. Можно выбрать другое подключение."),
                .provider)
        }
        failure.code = "HTTP \(status)"
        return failure
    }
    private static func denied(_ provider: Provider) -> Self {
        Self(
            localized("Нет доступа к \(provider.company)"),
            localized(
                "Проверьте права аккаунта и рабочей области. Если доступом управляет организация, обратитесь к администратору или выберите другой сервис."
            ),
            .provider)
    }
    private static func model(_ provider: Provider) -> Self {
        Self(
            localized("Модель недоступна для вашего аккаунта"),
            localized("Выберите другую модель или обновите список доступных моделей \(provider.company)."),
            .provider)
    }
    private static var effort: Self {
        MinutesFailure(
            localized("Модель не поддерживает этот уровень рассуждения"),
            localized("Выберите «Авто» в поле «Уровень рассуждения» или укажите другую модель."), .provider)
    }
    private static func limit(_ provider: Provider) -> Self {
        Self(
            localized("Достигнут лимит \(provider.rawValue)"),
            localized(
                "Проверьте лимиты в аккаунте \(provider.company). Повторите после их обновления или выберите другой сервис."
            ),
            .provider)
    }
    private static func billing(_ provider: Provider) -> Self {
        Self(
            localized("Недостаточно средств или исчерпана квота API"),
            localized(
                "Проверьте баланс и лимит расходов в кабинете \(provider.company). После пополнения повторите отправку."
            ),
            .provider)
    }
    private static func unavailable(_ provider: Provider) -> Self {
        Self(
            localized("\(provider.company) временно недоступен"),
            localized("Повторите через несколько минут или выберите другой сервис вверху."))
    }
    private static func timeout(_ provider: Provider) -> Self {
        Self(
            localized("\(provider.company) не ответил вовремя"),
            localized("Проверьте подключение и повторите позже. Сервис мог получить запрос."))
    }
    private static func offline(_ company: String) -> Self {
        Self(
            localized("Нет связи с \(company)"),
            localized("Проверьте подключение к интернету и повторите отправку."), .connection)
    }
    package static func describe(_ error: Error, provider: Provider) -> Self {
        if let failure = error as? Self { return failure }
        if let network = error as? URLError {
            switch network.code {
            case .timedOut: return .timeout(provider)
            case .secureConnectionFailed, .serverCertificateUntrusted, .serverCertificateHasBadDate,
                .serverCertificateNotYetValid, .serverCertificateHasUnknownRoot:
                return Self(
                    localized("Не удалось проверить защищённое соединение"),
                    localized("Проверьте дату и время на Mac. Попробуйте другую доверенную сеть."), .connection)
            case .networkConnectionLost:
                return Self(
                    localized("Соединение прервалось"),
                    localized(
                        "Проверьте интернет. Сервис мог получить часть текста. При повторе запрос начнётся сначала."
                    ),
                    .connection)
            default: return .offline(provider.company)
            }
        }
        if let cli = provider.executable, !provider.present {
            return Self(
                localized("\(provider.rawValue) не найден"),
                localized(
                    "Установите программу и проверьте команду \(cli) --version в Терминале или выберите другой сервис."
                ),
                .provider)
        }
        if (error as NSError).domain == NSCocoaErrorDomain {
            return Self(localized("Не удалось подготовить запрос"), AppFailure.message(error, during: .save))
        }
        return Self(
            localized("Не удалось составить протокол"),
            localized(
                "Проверьте подключение \(provider.rawValue) и отправьте текст снова. Если ошибка повторится, выберите другой сервис."
            )
        )
    }
}

package enum AppFailure {
    package enum Operation { case open, save, processing, model, export, copy, voices, delete }
    package static var changedSource: String {
        localized(
            "Файл изменился во время обработки. Дождитесь окончания записи или синхронизации и нажмите «Повторить»."
        )
    }
    package static func savedMessage(_ value: String) -> String {
        if value == "Исходник изменился во время обработки. Сохраните файл и повторите попытку." {
            return changedSource
        }
        return InterfaceLanguage.current.label(value)
    }
    package static func message(_ error: Error, during operation: Operation) -> String {
        if let issue = error as? Issue { return savedMessage(issue.message) }
        if let failure = error as? MinutesFailure { return failure.localizedDescription }
        if let network = error as? URLError {
            switch network.code {
            case .timedOut: return localized("Сервер не ответил вовремя. Проверьте интернет и повторите загрузку.")
            case .cannotWriteToFile, .cannotCreateFile:
                return localized("Не удалось записать файл. Проверьте свободное место и права на папку.")
            case .secureConnectionFailed, .serverCertificateUntrusted:
                return
                    localized(
                        "Не удалось подтвердить подлинность сервера. Проверьте дату и время на Mac или смените сеть."
                    )
            default: return localized("Нет связи с сервером. Проверьте интернет и повторите загрузку.")
            }
        }
        let ns = error as NSError
        if ns.domain == NSCocoaErrorDomain {
            switch CocoaError.Code(rawValue: ns.code) {
            case .fileReadNoSuchFile, .fileNoSuchFile:
                return operation == .processing
                    ? localized("Исходный файл не найден. Верните его в прежнюю папку или выберите файл заново.")
                    : localized("Файл не найден. Проверьте, подключён ли диск и доступна ли папка.")
            case .fileReadNoPermission, .fileWriteNoPermission:
                return
                    localized(
                        "Нет доступа к файлу. В Finder проверьте права на папку и разрешите доступ «Звукописи» в настройках конфиденциальности macOS."
                    )
            case .fileWriteOutOfSpace:
                return localized("На диске не хватает места. Освободите место и повторите действие.")
            case .fileWriteVolumeReadOnly:
                return localized("На этот диск нельзя записать файл. Выберите доступную для записи папку.")
            case .fileReadCorruptFile: return localized("Файл повреждён. Восстановите его из резервной копии.")
            default: break
            }
        }
        switch operation {
        case .open:
            return
                localized(
                    "Не удалось прочитать индекс. Проверьте резервную копию Library.json. До восстановления не удаляйте файлы медиатеки."
                )
        case .save: return localized("Проверьте место на диске и доступ к папке медиатеки. Повторите сохранение.")
        case .processing:
            return
                localized(
                    "Не удалось обработать запись. Проверьте воспроизведение исходника и повторите с другой моделью или без разделения голосов."
                )
        case .model:
            return localized(
                "Не удалось установить модель. Проверьте интернет и свободное место, затем повторите загрузку.")
        case .export: return localized("Экспорт не завершён. Выберите другую папку для сохранения.")
        case .copy:
            return localized(
                "Проверьте наличие и доступность оригинала и копии в Finder. Повторите действие после проверки.")
        case .voices:
            return
                localized(
                    "Не удалось обработать голоса. Проверьте копию записи и установку модели «Разделение по спикерам»."
                )
        case .delete: return localized("Не удалось удалить файл. Проверьте права на папку и повторите действие.")
        }
    }
}
