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

/// Owned by one update request. A pause before URLSession is ready must
/// leave the new task suspended, without an extra suspend count.
@MainActor package final class UpdateTransfer {
    private var task: URLSessionTask?
    package private(set) var paused = false
    package init() {}
    func start(_ task: URLSessionTask) {
        self.task = task
        if !paused { task.resume() }
    }
    package func setPaused(_ value: Bool) {
        guard value != paused else { return }
        paused = value
        if value { task?.suspend() } else { task?.resume() }
    }
}

package protocol UpdateSource: Sendable {
    func restore() async throws -> UpdateOffer?
    func latest() async throws -> UpdateOffer?
    func download(_ offer: UpdateOffer, transfer: UpdateTransfer, progress: @escaping UpdateProgress) async throws
}

/// No update URL is supplied by the manifest. Only follow HTTPS redirects
/// between the public repository and GitHub's release file hosts.
private final class Transfer: NSObject, URLSessionDataDelegate {
    let limit: Int64
    let chunks = AsyncThrowingStream<Data, Error>.makeStream()
    init(limit: Int64) { self.limit = limit }
    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(request.url.map(UpdateStore.allowed) == true ? request : nil)
    }
    func urlSession(
        _ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        guard let http = response as? HTTPURLResponse, let final = http.url, UpdateStore.allowed(final) else {
            chunks.continuation.finish(throwing: UpdateError.network)
            completionHandler(.cancel)
            return
        }
        let failure: UpdateError
        switch http.statusCode {
        case 200 where response.expectedContentLength <= limit:
            completionHandler(.allow)
            return
        case 200: failure = .checksum
        case 403, 429: failure = .limit
        case 404: failure = .missing
        default: failure = .network
        }
        chunks.continuation.finish(throwing: failure)
        completionHandler(.cancel)
    }
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        chunks.continuation.yield(data)
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        chunks.continuation.finish(throwing: error)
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
    func fetch(
        _ url: URL, limit: Int64, configuration config: URLSessionConfiguration = .ephemeral,
        control: UpdateTransfer? = nil,
        progress: @escaping UpdateProgress = { _ in }
    ) async throws
        -> Data
    {
        guard Self.allowed(url) else { throw UpdateError.network }
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 600
        config.httpAdditionalHeaders = ["User-Agent": "Zvukopis-macOS-Updater", "Cache-Control": "no-cache"]
        // Use the session's data delegate. The async download(for:delegate:)
        // overload can finish on macOS without reporting any intermediate bytes.
        let transfer = Transfer(limit: limit)
        let session = URLSession(configuration: config, delegate: transfer, delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        var data = Data()
        var reported = 0
        let task = session.dataTask(with: url)
        if let control { await control.start(task) } else { task.resume() }
        do {
            for try await chunk in transfer.chunks.stream {
                try Task.checkCancellation()
                guard chunk.count <= limit - Int64(data.count) else { throw UpdateError.checksum }
                data.append(chunk)
                if data.count - reported >= 64 * 1024 || Int64(data.count) == limit {
                    progress(Int64(data.count))
                    reported = data.count
                }
            }
        } catch let issue as UpdateError {
            throw issue
        } catch {
            try Task.checkCancellation()
            throw UpdateError.network
        }
        try Task.checkCancellation()
        return data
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
    package func download(_ offer: UpdateOffer, transfer: UpdateTransfer, progress: @escaping UpdateProgress)
        async throws
    {
        guard try self.offer(offer.envelope) == offer else { throw UpdateError.signature }
        let data = try await fetch(
            offer.release.archive, limit: offer.release.size, control: transfer, progress: progress)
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
