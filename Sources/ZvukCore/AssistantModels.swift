import Foundation

package struct AssistantModel: Identifiable, Equatable {
    package let id: String
    package let title: String
    package let levels: [String]
    package var defaultLevel: String?
    static let common = ["low", "medium", "high"]
    static let advanced = common + ["xhigh", "max"]
    static let known = ["none", "minimal"] + advanced + ["ultra", "persistent"]

    package static func label(_ level: String) -> String {
        switch level {
        case "none": localized("Без рассуждений")
        case "minimal": localized("Минимальный")
        case "low": localized("Низкий")
        case "medium": localized("Средний")
        case "high": localized("Высокий")
        case "xhigh": localized("Очень высокий")
        case "max": localized("Максимальный")
        case "ultra": localized("Ультра")
        case "persistent": localized("Длительный")
        default: localized("Авто")
        }
    }
    package static func choices(_ provider: Provider) -> [Self] {
        switch provider {
        case .codex:
            [Self(id: "", title: localized("Авто · Codex CLI"), levels: common)]
        case .claude:
            ["sonnet", "opus", "haiku"].map { Self(id: $0, title: "Claude \($0.capitalized)", levels: advanced) }
        case .anthropic:
            ["sonnet", "opus", "haiku"].map {
                Self(id: "claude-\($0)-5-5", title: "Claude \($0.capitalized) 5.5", levels: advanced)
            }
        case .openAI:
            [
                Self(id: "gpt-5-mini", title: "GPT-5 mini", levels: ["minimal"] + common),
                Self(id: "gpt-6.1-terra", title: "GPT-6.1 Terra", levels: common),
                Self(id: "gpt-6.2-sol", title: "GPT-6.2 Sol", levels: common + ["xhigh"]),
                Self(id: "gpt-6.3-astra", title: "GPT-6.3 Astra", levels: advanced),
            ]
        }
    }

    static func validID(_ text: String) -> Bool {
        text.range(of: #"^[A-Za-z0-9][A-Za-z0-9_.-]{0,99}$"#, options: .regularExpression) != nil
    }
    static func catalog(_ data: Data) -> [Self] {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let entries = obj["models"] as? [[String: Any]]
        else { return [] }
        var seen = Set<String>()
        return entries.compactMap { entry in
            guard let id = entry["slug"] as? String, validID(id), entry["visibility"] as? String == "list",
                seen.insert(id).inserted
            else { return nil }
            let values = (entry["supported_reasoning_levels"] as? [[String: Any]] ?? []).compactMap {
                $0["effort"] as? String
            }
            let levels = known.filter { values.contains($0) }
            let title = entry["display_name"] as? String ?? id
            return Self(
                id: id, title: String(title.prefix(80)), levels: levels,
                defaultLevel: entry["default_reasoning_level"] as? String)
        }
    }

    package static func codexCatalog(refresh: Bool) async -> [Self] {
        let args = ["debug", "models"] + (refresh ? [] : ["--bundled"])
        guard
            let value = try? await Command.run(
                "codex", args, in: FileManager.default.temporaryDirectory, timeout: 15), value.code == 0
        else { return [] }
        return catalog(value.data)
    }
}

package struct AssistantSettings: Codable, Equatable {
    package let model: String
    package let effort: String
    package init(model: String, effort: String = "") {
        self.model = model
        self.effort = effort
    }
    package static func defaults(_ provider: Provider) -> Self {
        Self(model: AssistantModel.choices(provider).first?.id ?? "")
    }
    package var label: String {
        let title = model.isEmpty ? localized("Авто") : model
        return effort.isEmpty ? title : "\(title) · \(AssistantModel.label(effort))"
    }
    func validate(for provider: Provider) throws {
        let catalog = AssistantModel.choices(provider)
        let allowed =
            provider == .codex ? AssistantModel.known : catalog.first(where: { $0.id == model })?.levels ?? []
        guard
            provider == .codex
                ? (model.isEmpty || AssistantModel.validID(model)) : catalog.contains(where: { $0.id == model }),
            effort.isEmpty || (model.isEmpty ? AssistantModel.common.contains(effort) : allowed.contains(effort))
        else {
            throw MinutesFailure(
                localized("Недоступная настройка модели"),
                localized("Выберите модель и уровень рассуждения заново."), .provider)
        }
    }
}
