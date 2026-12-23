import Darwin
import Foundation

/// The installer never runs with administrator privileges. It only exchanges
/// app bundles on the same volume and never opens the user's media library.
package enum Installation {
    package static let helper = "Contents/Helpers/ZvukopisUpdater"
    package static func preflight(_ live: URL) throws {
        let parent = live.deletingLastPathComponent().standardizedFileURL
        let home = FileManager.default.homeDirectoryForCurrentUser.appending(path: "Applications")
        guard getuid() != 0, live.pathExtension == "app",
            [home.path, "/Applications"].contains(parent.path),
            live.resolvingSymlinksInPath().path == live.standardizedFileURL.path,
            FileManager.default.isWritableFile(atPath: parent.path),
            FileManager.default.isExecutableFile(atPath: live.appending(path: helper).path)
        else { throw UpdateError.location }
        if let free = try? parent.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
            .volumeAvailableCapacityForImportantUsage, free < 500_000_000
        {
            throw UpdateError.disk
        }
    }
    private static func run(_ executable: String, _ args: [String]) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = args
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw UpdateError.archive }
    }
    static func unpack(_ data: Data, release: Release, key: Data, into directory: URL) throws -> URL {
        let file = directory.appending(path: "Release.zip")
        try data.write(to: file, options: .withoutOverwriting)
        try run("/usr/bin/ditto", ["-x", "-k", file.path, directory.path])
        let app = directory.appending(path: "Звукопись.app")
        let info = try AppIdentity(app: app)
        guard info.version == release.version, info.build == release.build, info.key == key,
            info.minimumSystem == release.minimumSystem,
            app.resolvingSymlinksInPath().path == app.standardizedFileURL.path,
            Bundle(url: app)?.executableArchitectures?.contains(NSNumber(value: CPU_TYPE_ARM64)) == true,
            FileManager.default.isExecutableFile(atPath: app.appending(path: helper).path)
        else { throw UpdateError.archive }
        try run("/usr/bin/codesign", ["--verify", "--deep", "--strict", app.path])
        return app
    }
    private static func exchange(_ a: URL, _ b: URL) throws {
        guard renamex_np(a.path, b.path, UInt32(RENAME_SWAP)) == 0 else { throw UpdateError.install }
    }
    package static func install(
        at live: URL, store: UpdateStore, digest: String,
        launch: (URL) async -> Bool
    ) async throws {
        try preflight(live)
        try await replace(at: live, store: store, digest: digest, launch: launch)
    }
    static func replace(at live: URL, store: UpdateStore, digest: String, launch: (URL) async -> Bool) async throws
    {
        let info = try AppIdentity(app: live)
        guard info.key == store.app.key, info.build == store.app.build, info.version == store.app.version else {
            throw UpdateError.install
        }
        let (release, archive) = try store.verifiedArchive(digest: digest)
        let fm = FileManager.default
        let stage = live.deletingLastPathComponent().appending(path: ".Zvukopis-\(UUID())")
        try fm.createDirectory(
            at: stage, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        var cleanup = true
        defer { if cleanup { try? fm.removeItem(at: stage) } }
        let next = try unpack(archive, release: release, key: info.key, into: stage)
        try exchange(live, next)
        // Preserve the previous bundle even when rollback itself fails.
        cleanup = false
        guard await launch(live) else {
            try exchange(live, next)
            cleanup = true
            throw UpdateError.relaunch
        }
        cleanup = true
        store.discard()
    }
}
