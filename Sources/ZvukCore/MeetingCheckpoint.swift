import Darwin
import Foundation

/// Keep disk barriers off the capture queue. A slow disk must not accumulate
/// pending writes or block microphone and screen callbacks.
final class MeetingCheckpoint: @unchecked Sendable {
    private let queue = DispatchQueue(label: "ru.zvukopis.meeting.checkpoint", qos: .utility)
    private let lock = NSLock()
    private var busy = false
    private var failure: Error?
    private var next = 2.0
    private var writtenPeaks = 0
    let file: URL

    init(_ file: URL) { self.file = file }

    /// F_FULLFSYNC asks the drive to flush its own write cache too. Some
    /// network and removable volumes implement only the ordinary fsync.
    static func flush(_ url: URL, includeDirectory: Bool = false) throws {
        let fd = open(url.path, O_WRONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw posixError() }
        defer { close(fd) }
        if includeDirectory {
            let dir = open(url.deletingLastPathComponent().path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
            guard dir >= 0 else { throw posixError() }
            defer { close(dir) }
            if fsync(dir) != 0 && errno != EINVAL && errno != ENOTSUP { throw posixError() }
        }
        if fcntl(fd, F_FULLFSYNC) < 0 {
            guard errno == EINVAL || errno == ENOTSUP || errno == ENOTTY else { throw posixError() }
            guard fsync(fd) == 0 else { throw posixError() }
        }
    }

    private static func posixError() -> POSIXError { POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }

    func update(elapsed: Double, waveform: Data) throws {
        if let error = lock.withLock({ failure }) { throw error }
        guard elapsed >= next,
            lock.withLock({
                guard !busy else { return false }
                busy = true
                return true
            })
        else { return }
        let first = writtenPeaks == 0
        let peaks = waveform.subdata(in: writtenPeaks..<waveform.count)
        writtenPeaks = waveform.count
        next = elapsed + 3
        queue.async { [self] in
            defer { lock.withLock { busy = false } }
            do {
                try Self.flush(file, includeDirectory: first)
            } catch {
                lock.withLock { failure = error }
                return
            }
            // Peaks are derived data. A failed preview write must never
            // interrupt the MP4, which is independently playable.
            let wave = file.deletingLastPathComponent().appending(path: "wave.bin")
            let fd = open(wave.path, O_WRONLY | O_APPEND | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard fd >= 0 else { return }
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            try? handle.write(contentsOf: peaks)
        }
    }

    func finish() async throws {
        try await withCheckedThrowingContinuation { (resume: CheckedContinuation<Void, Error>) in
            queue.async { [file] in
                do {
                    try Self.flush(file, includeDirectory: true)
                    resume.resume()
                } catch { resume.resume(throwing: error) }
            }
        }
    }
}
