import Foundation

package enum Executables {
    package static func locate(_ name: String) -> URL? {
        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser
        let nvm = home.appending(path: ".nvm/versions/node")
        let nodes = ((try? fm.contentsOfDirectory(at: nvm, includingPropertiesForKeys: nil)) ?? [])
            .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedDescending }
        var paths = ["/opt/homebrew/bin", "/usr/local/bin"]
        if ["codex", "claude"].contains(name) {
            let nodeBins = nodes.map { $0.appending(path: "bin") }.filter {
                fm.isExecutableFile(atPath: $0.appending(path: "node").path)
            }.map(\.path)
            paths =
                (name == "codex" ? nodeBins : []) + [home.appending(path: ".local/bin").path] + paths
                + [home.appending(path: ".volta/bin").path, "/Applications/Codex.app/Contents/Resources"]
                + (name == "claude" ? nodeBins : [])
        } else if let dir = Bundle.main.executableURL?.deletingLastPathComponent() {
            paths.insert(dir.path, at: 0)
            #if DEBUG
                if let fixtures = ProcessInfo.processInfo.environment["ZV_TEST_TOOL_DIR"] {
                    paths.insert(fixtures, at: 0)
                }
            #endif
        }
        for dir in paths {
            let candidate = URL(fileURLWithPath: dir).appending(path: name)
            if fm.isExecutableFile(atPath: candidate.path) { return candidate }
        }
        return nil
    }
}

/// CLI stderr can include the entire stdin transcript. Return a fixed category
/// only; never forward subprocess output, credentials or URLs to the UI/logs.
enum CommandFailure: Equatable {
    case authorization, denied, quota, connection, arguments, model, effort, timeout, service

    static func classify(_ tail: Data) -> Self? {
        // Prefer the terminal error over transient warnings and any prompt echo.
        for line in String(decoding: tail, as: UTF8.self).split(whereSeparator: \.isNewline).reversed() {
            let value = line.lowercased().trimmingCharacters(in: .whitespaces)
            if value.hasPrefix("[") || value.hasPrefix("#") { continue }
            if let reason = classifyLine(value) { return reason }
        }
        return nil
    }

    private static func classifyLine(_ message: String) -> Self? {
        func has(_ fragments: String...) -> Bool { fragments.contains(where: message.contains) }
        if has(
            "refresh token was revoked", "refresh token has been revoked", "refresh token has already been used",
            "refresh token was already used",
            "refresh_token_reused", "refresh_token_revoked", "refresh_token_expired", "login required",
            "please log out and sign in again", "unauthorized", "status 401", "http error: 401", "token_expired",
            "invalid authentication credentials",
            "invalid api key", "invalid_api_key", "authentication_error", "not logged in")
        {
            return .authorization
        }
        if has(
            "429 too many requests", "rate_limit", "rate limit", "usage limit", "quota exceeded",
            "insufficient_quota", "status 429")
        {
            return .quota
        }
        if has("403 forbidden", "status 403", "access denied", "permission_error") { return .denied }
        if has(
            "unexpected argument", "unknown option", "unknown feature", "unrecognized option",
            "unrecognized subcommand", "invalid value for")
        {
            return .arguments
        }
        if has("reasoning_effort", "reasoning.effort", "reasoning effort", "model_reasoning_summary")
            && has("unsupported", "not supported", "invalid")
        {
            return .effort
        }
        if has(
            "model_not_found", "model is not supported", "unsupported model", "model is not available",
            "is not supported when using codex")
        {
            return .model
        }
        if has(
            "503 service unavailable", "502 bad gateway", "500 internal server error", "server_error",
            "overloaded_error")
        {
            return .service
        }
        if has(
            "connection refused", "connection reset", "failed to connect", "network is unreachable", "dns error",
            "error sending request", "timed out", "stream disconnected")
        {
            return .connection
        }
        return nil
    }
}

// Process is only ever started once. Cancellation and timeout share the same stop flag.
private final class Invocation: @unchecked Sendable {
    let process = Process()
    private let lock = NSLock()
    private var stopped = false
    private var failure: CommandFailure?
    var diagnostic: CommandFailure? { lock.withLock { failure } }
    func readDiagnostics(_ file: FileHandle) {
        var tail = Data()
        while let data = try? file.read(upToCount: 8192), !data.isEmpty {
            tail.append(data)
            if tail.count > 16384 { tail.removeFirst(tail.count - 16384) }
        }
        let result = CommandFailure.classify(tail)
        lock.withLock { if failure == nil { failure = result } }
    }
    func start() throws {
        lock.lock()
        defer { lock.unlock() }
        if stopped { throw CancellationError() }
        try process.run()
    }
    func stop(timeout: Bool = false) {
        lock.lock()
        defer { lock.unlock() }
        stopped = true
        guard process.isRunning else { return }
        if timeout { failure = .timeout }
        process.terminate()
        DispatchQueue.global().asyncAfter(deadline: .now() + 3) { [self] in
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
        }
    }
}

package struct CommandResult {
    package let data: Data
    package let code: Int32
    let failure: CommandFailure?
}

package enum Command {
    package static func run(
        _ name: String, _ args: [String], input: Data? = nil,
        in directory: URL? = nil, environment: [String: String] = [:],
        timeout: TimeInterval = 14400, diagnoseFailure: Bool = false,
        onLine: (@Sendable (Data) -> Void)? = nil
    ) async throws -> CommandResult {
        guard let url = Executables.locate(name) else { throw Issue(localized("Не найдена программа \(name).")) }
        return try await launch(
            url, args, input: input, in: directory, environment: environment, timeout: timeout,
            diagnoseFailure: diagnoseFailure, onLine: onLine)
    }
    static func launch(
        _ url: URL, _ args: [String], input: Data? = nil, in directory: URL? = nil,
        environment: [String: String] = [:], timeout: TimeInterval, diagnoseFailure: Bool,
        onLine: (@Sendable (Data) -> Void)? = nil
    ) async throws -> CommandResult {
        try Task.checkCancellation()
        let task = Invocation()
        let result: CommandResult = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    let process = task.process
                    let out = Pipe()
                    let pipe = Pipe()
                    let errors = diagnoseFailure ? Pipe() : nil
                    process.executableURL = url
                    process.arguments = args
                    process.currentDirectoryURL = directory
                    process.standardOutput = out
                    if let errors {
                        process.standardError = errors
                    } else {
                        process.standardError = FileHandle.nullDevice
                    }
                    if input != nil {
                        process.standardInput = pipe
                    } else {
                        process.standardInput = FileHandle.nullDevice
                    }
                    let home = FileManager.default.homeDirectoryForCurrentUser.path
                    var env = [
                        "HOME": home,
                        "PATH":
                            "\(url.deletingLastPathComponent().path):/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin",
                        "LANG": "en_US.UTF-8", "TMPDIR": FileManager.default.temporaryDirectory.path,
                        "USER": NSUserName(), "NO_COLOR": "1",
                    ]
                    env.merge(environment) { _, new in new }
                    process.environment = env
                    do { try task.start() } catch {
                        continuation.resume(throwing: error)
                        return
                    }
                    let timer = DispatchWorkItem { [weak invocation = task] in invocation?.stop(timeout: true) }
                    DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: timer)
                    let readers = DispatchGroup()
                    if let errors {
                        // Drain both pipes concurrently, even if a CLI writes more than a pipe buffer.
                        DispatchQueue.global(qos: .utility).async(group: readers) {
                            task.readDiagnostics(errors.fileHandleForReading)
                        }
                    }
                    if let input {
                        DispatchQueue.global().async {
                            let writer = pipe.fileHandleForWriting
                            _ = fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1)
                            try? writer.write(contentsOf: input)
                            try? writer.close()
                        }
                    }
                    let data: Data
                    if let onLine {
                        var buffer = Data()
                        var captured = Data()
                        while true {
                            let block = out.fileHandleForReading.availableData
                            guard !block.isEmpty else { break }
                            buffer.append(block)
                            captured.append(block)
                            while let index = buffer.firstIndex(of: 10) {
                                onLine(Data(buffer[..<index]))
                                buffer.removeSubrange(...index)
                            }
                        }
                        if !buffer.isEmpty { onLine(buffer) }
                        data = captured
                    } else {
                        data = out.fileHandleForReading.readDataToEndOfFile()
                    }
                    process.waitUntilExit()
                    timer.cancel()
                    readers.wait()
                    let code = process.terminationStatus
                    if code != 0 && diagnoseFailure {
                        // Some CLIs write an error instead of the requested text to stdout.
                        let failure = task.diagnostic ?? CommandFailure.classify(Data(data.suffix(16384)))
                        continuation.resume(returning: CommandResult(data: Data(), code: code, failure: failure))
                    } else {
                        continuation.resume(returning: CommandResult(data: data, code: code, failure: nil))
                    }
                }
            }
        } onCancel: {
            task.stop()
        }
        try Task.checkCancellation()
        return result
    }
}
