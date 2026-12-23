import Foundation

/// Only display public summaries. Never render raw events, thinking blocks,
/// tool output, partial final JSON, or diagnostics in the activity view.
struct AssistantEvents {
    private(set) var text = ""
    private(set) var finished = false
    private var summary = ""
    private var showingAnswer = false

    static func codex(_ data: Data) -> (update: ProtocolService.Update?, result: String?) {
        guard let row = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return (nil, nil) }
        switch row["type"] as? String {
        case "turn.started": return (.stage(localized("Модель анализирует текст…")), nil)
        case "item.completed":
            guard let item = row["item"] as? [String: Any], let content = item["text"] as? String, !content.isEmpty
            else { return (nil, nil) }
            switch item["type"] as? String {
            // codex exec --json maps only ThreadItem::Reasoning.summary to this item.
            case "reasoning": return (.summary(String(content.prefix(1000))), nil)
            case "agent_message": return (nil, content)
            default: return (nil, nil)
            }
        default: return (nil, nil)
        }
    }

    mutating func openAI(_ data: Data) throws -> ProtocolService.Update? {
        guard let row = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        switch row["type"] as? String {
        case "response.in_progress": return .stage(localized("Модель анализирует текст…"))
        case "response.reasoning_summary_text.delta":
            summary += row["delta"] as? String ?? ""
            summary = String(summary.suffix(1000))
            return .summary(summary)
        case "response.reasoning_summary_text.done":
            let value = String((row["text"] as? String ?? summary).prefix(1000))
            summary = ""
            return value.isEmpty ? nil : .summary(value)
        case "response.output_text.delta":
            text += row["delta"] as? String ?? ""
            if !showingAnswer {
                showingAnswer = true
                return .stage(localized("Получаем ответ…"))
            }
        case "response.completed":
            if text.isEmpty, let response = row["response"] as? [String: Any],
                let items = response["output"] as? [[String: Any]]
            {
                text = items.filter { $0["type"] as? String == "message" }.flatMap {
                    $0["content"] as? [[String: Any]] ?? []
                }
                .filter { $0["type"] as? String == "output_text" }.compactMap { $0["text"] as? String }.joined()
            }
            finished = true
        case "response.incomplete", "response.failed", "error": throw MinutesFailure.invalidResponse
        default: break
        }
        return nil
    }
}
