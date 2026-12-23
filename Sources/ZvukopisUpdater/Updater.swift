import AppKit
import UpdateKit

@main enum Updater {
    @MainActor private static func launch(_ url: URL) async -> Bool {
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        configuration.createsNewApplicationInstance = true
        do {
            let app = try await NSWorkspace.shared.openApplication(at: url, configuration: configuration)
            guard app.bundleURL?.standardizedFileURL.path == url.standardizedFileURL.path else { return false }
            let deadline = ContinuousClock.now + .seconds(15)
            while !app.isFinishedLaunching && !app.isTerminated && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(100))
            }
            return !app.isTerminated
        } catch { return false }
    }
    @MainActor static func main() async {
        let args = CommandLine.arguments
        guard args.count == 3, let pid = Int32(args[1]), pid > 1, args[2].utf8.count == 64 else { return }
        let exe = URL(fileURLWithPath: args[0]).resolvingSymlinksInPath()
        let live = exe.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        guard live.appending(path: Installation.helper).path == exe.path,
            let info = try? AppIdentity(app: live)
        else { return }
        // Only applicationWillTerminate supplies this confirmation. A cancelled
        // quit or a broken pipe must leave the running app untouched.
        guard (try? FileHandle.standardInput.read(upToCount: 1)) == Data([1]) else { return }
        let deadline = ContinuousClock.now + .seconds(30)
        while getppid() == pid, ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(80)) }
        guard getppid() != pid,
            !NSRunningApplication.runningApplications(withBundleIdentifier: "ru.zvukopis.mac")
                .contains(where: {
                    $0.processIdentifier != pid && $0.processIdentifier != getpid()
                        && $0.bundleURL?.standardizedFileURL.path == live.path && !$0.isTerminated
                })
        else { return }
        let store = UpdateStore(app: info)
        do {
            try await Installation.install(at: live, store: store, digest: args[2]) { url in await launch(url) }
        } catch {
            let issue = error as? UpdateError ?? .install
            try? Data(issue.rawValue.utf8).write(to: store.failure, options: .atomic)
            _ = await launch(live)
        }
    }
}
