import Foundation

package enum ExportFormat: String, CaseIterable, Identifiable, Codable, Sendable {
    case txt, srt, vtt, json
    package var id: String { rawValue }
    package var timed: Bool { self == .srt || self == .vtt }
}

package struct ExportOptions {
    package var format: ExportFormat = .txt
    package var speakers = true, timecodes = true, clean = false
    package init() {}
    private static let filler = try! NSRegularExpression(
        pattern: #"(?i)(?<![\p{L}\d])(?:ну|как\s+бы|э[э-]+|м[м-]{2,})(?![\p{L}\d])[, ]*"#)
    private func text(_ value: String) -> String {
        let plain = value.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard clean else { return plain }
        return Self.filler.stringByReplacingMatches(
            in: plain, range: NSRange(plain.startIndex..., in: plain),
            withTemplate: ""
        ).trimmingCharacters(in: .whitespaces)
    }
    package func render(_ r: Recording) throws -> String {
        var parts = [String]()
        var segments = [[String: Any]]()
        func time(_ t: Double) -> String {
            clock(t, milliseconds: true).replacingOccurrences(of: ".", with: format == .srt ? "," : ".")
        }
        for p in r.transcript.phrases {
            let body = text(p.text)
            guard !body.isEmpty else { continue }
            let name =
                speakers
                ? r.transcript.label(p.speaker).components(separatedBy: .newlines).joined(separator: " ") : ""
            let said = name.isEmpty ? body : name + ": " + body
            switch format {
            case .txt: parts.append((timecodes ? "[\(clock(p.start))] " : "") + said)
            case .srt, .vtt:
                let safe = said.replacingOccurrences(of: "&", with: "&amp;")
                    .replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;")
                let number = format == .srt ? "\(parts.count+1)\n" : ""
                parts.append("\(number)\(time(p.start)) --> \(time(p.end))\n\(safe)")
            case .json:
                var obj: [String: Any] = ["i": segments.count, "text": body]
                if timecodes {
                    obj["start_ms"] = Int((p.start * 1000).rounded())
                    obj["end_ms"] = Int((p.end * 1000).rounded())
                }
                if !name.isEmpty && !r.transcript.isUnassigned(p.speaker) {
                    obj["speaker"] = "S\(p.speaker+1)"
                    obj["speaker_name"] = name
                }
                segments.append(obj)
            }
        }
        if format == .json {
            let object: [String: Any] = [
                "version": 1, "duration_ms": Int(((r.media?.duration ?? 0) * 1000).rounded()),
                "language": r.language, "model": r.model.title, "segments": segments,
            ]
            return String(
                decoding: try JSONSerialization.data(
                    withJSONObject: object, options: [.prettyPrinted, .sortedKeys]), as: UTF8.self)
        }
        return (format == .vtt ? "WEBVTT\n\n" : "") + parts.joined(separator: format.timed ? "\n\n" : "\n") + "\n"
    }
}
