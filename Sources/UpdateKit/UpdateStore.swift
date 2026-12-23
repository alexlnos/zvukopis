import Foundation

package struct UpdateOffer: Equatable, Sendable {
    package let release: Release
    let envelope: Data
    package init(release: Release, envelope: Data) {
        self.release = release
        self.envelope = envelope
    }
}

package typealias UpdateProgress = @Sendable (Int64) -> Void
package protocol UpdateSource: Sendable {
    func restore() async throws -> UpdateOffer?
    func latest() async throws -> UpdateOffer?
    func download(_ offer: UpdateOffer, progress: @escaping UpdateProgress) async throws
}

/// No update URL is supplied by the manifest. Only follow HTTPS redirects
/// between the public repository and GitHub's release file hosts.
private final class Transfer: NSObject, URLSessionDownloadDelegate {
    let limit: Int64
    let progress: UpdateProgress
    init(limit: Int64, progress: @escaping UpdateProgress) {
        self.limit = limit
        self.progress = progress
    }
    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(request.url.map(UpdateStore.allowed) == true ? request : nil)
    }
    func urlSession(
        _ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL
    ) {}
    func urlSession(
        _ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64
    ) {
        guard totalBytesWritten <= limit, totalBytesExpectedToWrite <= limit else {
            downloadTask.cancel()
            return
        }
        progress(totalBytesWritten)
    }
}

package struct UpdateStore: UpdateSource {
    package static let cache = URL.cachesDirectory.appending(path: "ru.zvukopis.mac/Updates")
    let directory: URL
    let app: AppIdentity
    private var archive: URL { directory.appending(path: "Update.zip") }
    private var manifest: URL { directory.appending(path: "Ready.json") }
    package var failure: URL { directory.appending(path: "InstallError.txt") }
    package init(app: AppIdentity, directory: URL = Self.cache) {
        self.app = app
        self.directory = directory
    }
    static func allowed(_ url: URL) -> Bool {
        let hosts = ["github.com", "release-assets.githubusercontent.com", "objects.githubusercontent.com"]
        return url.scheme == "https" && url.user == nil && url.password == nil
            && (url.port == nil || url.port == 443) && hosts.contains(url.host?.lowercased() ?? "")
    }
    private func fetch(_ url: URL, limit: Int64, progress: @escaping UpdateProgress = { _ in }) async throws
        -> Data
    {
        guard Self.allowed(url) else { throw UpdateError.network }
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 600
        config.httpAdditionalHeaders = ["User-Agent": "Zvukopis-macOS-Updater", "Cache-Control": "no-cache"]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let downloader = Transfer(limit: limit, progress: progress)
        let file: URL
        let response: URLResponse
        do {
            (file, response) = try await session.download(for: URLRequest(url: url), delegate: downloader)
        } catch {
            try Task.checkCancellation()
            if (error as? URLError)?.code == .cancelled { throw UpdateError.checksum }
            throw UpdateError.network
        }
        defer { try? FileManager.default.removeItem(at: file) }
        try Task.checkCancellation()
        guard let http = response as? HTTPURLResponse, let final = http.url, Self.allowed(final) else {
            throw UpdateError.network
        }
        switch http.statusCode {
        case 200: return try Self.read(file, limit: limit)
        case 403, 429: throw UpdateError.limit
        case 404: throw UpdateError.missing
        default: throw UpdateError.network
        }
    }
    static func read(_ file: URL, limit: Int64) throws -> Data {
        let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
        guard attributes[.type] as? FileAttributeType == .typeRegular,
            let length = attributes[.size] as? NSNumber, length.int64Value <= limit
        else { throw UpdateError.checksum }
        return try Data(contentsOf: file)
    }
    func offer(_ envelope: Data) throws -> UpdateOffer? {
        let release = try Release.verified(envelope, key: app.key)
        guard try release.isNewer(than: app.version, build: app.build) else { return nil }
        try release.requireCompatibleSystem()
        return UpdateOffer(release: release, envelope: envelope)
    }
    package func latest() async throws -> UpdateOffer? {
        let result = try offer(try await fetch(Release.feed, limit: 16_384))
        try Task.checkCancellation()
        if result == nil { discard() }
        return result
    }
    package func restore() async throws -> UpdateOffer? {
        guard FileManager.default.fileExists(atPath: manifest.path) else { return nil }
        do {
            guard let result = try offer(Self.read(manifest, limit: 16_384)) else {
                discard()
                return nil
            }
            try result.release.verify(Self.read(archive, limit: result.release.size))
            return result
        } catch {
            discard()
            throw error
        }
    }
    func verifiedArchive(digest: String) throws -> (Release, Data) {
        guard let ready = try offer(Self.read(manifest, limit: 16_384)), ready.release.sha256 == digest else {
            throw UpdateError.signature
        }
        let data = try Self.read(archive, limit: ready.release.size)
        try ready.release.verify(data)
        return (ready.release, data)
    }
    package func download(_ offer: UpdateOffer, progress: @escaping UpdateProgress) async throws {
        guard try self.offer(offer.envelope) == offer else { throw UpdateError.signature }
        let data = try await fetch(offer.release.archive, limit: offer.release.size, progress: progress)
        try Task.checkCancellation()
        try save(offer, data: data)
    }
    func save(_ offer: UpdateOffer, data: Data) throws {
        guard try self.offer(offer.envelope) == offer else { throw UpdateError.signature }
        try offer.release.verify(data)
        try Task.checkCancellation()
        do {
            try FileManager.default.createDirectory(
                at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try data.write(to: archive, options: .atomic)
            try offer.envelope.write(to: manifest, options: .atomic)
        } catch { throw UpdateError.storage }
    }
    package func discard() {
        try? FileManager.default.removeItem(at: manifest)
        try? FileManager.default.removeItem(at: archive)
    }
}
