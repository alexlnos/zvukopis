import Foundation

package enum MeetingSource: String, Codable, CaseIterable {
    case display = "Экран"
    case window = "Окно"
    case audio = "Только звук"
}

extension Storage {
    /// The marker is committed before AVAssetWriter starts. Remove it only
    /// after the library has been saved so a failed save is recoverable.
    private func marker(_ id: UUID) -> URL { folder(id).appending(path: "Meeting.json") }
    package func beginMeeting(_ item: Recording) throws -> Recording {
        guard item.capture != nil, item.media == nil else { throw Issue(localized("Выберите источник записи.")) }
        let fm = FileManager.default
        let dir = folder(item.id)
        guard !fm.fileExists(atPath: dir.path) else { throw Issue(localized("Папка записи уже существует.")) }
        try fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var draft = item
        draft.source = dir.appending(path: "media.mp4")
        try JSONEncoder().encode(draft).write(to: marker(item.id), options: .atomic)
        return draft
    }
    package func inspectMeeting(_ draft: Recording) async throws -> Recording {
        let file = folder(draft.id).appending(path: "media.mp4")
        guard let type = draft.capture, file == draft.source else {
            throw Issue(localized("Не удалось найти файл встречи в медиатеке."))
        }
        var record = draft
        record.media = try await Media.inspectCapture(file, video: type != .audio)
        record.status = .ready
        return record
    }
    package func forgetMeetingMarker(_ id: UUID) {
        try? FileManager.default.removeItem(at: marker(id))
    }
    package func pendingMeetings() -> [Recording] {
        let fm = FileManager.default
        guard
            let dirs = try? fm.contentsOfDirectory(
                at: root.appending(path: "Media"), includingPropertiesForKeys: nil)
        else { return [] }
        return dirs.compactMap { dir in
            guard let id = UUID(uuidString: dir.lastPathComponent),
                (try? dir.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == false,
                let size = try? FileIdentity(marker(id)).size, size < 256_000,
                let data = try? Data(contentsOf: marker(id)),
                var item = try? JSONDecoder().decode(Recording.self, from: data),
                item.id == id, item.capture != nil, item.media == nil
            else { return nil }
            item.source = folder(id).appending(path: "media.mp4")
            return item
        }
    }
}
