import SwiftUI
import ZvukCore

@MainActor final class AppDelegate: NSObject, NSApplicationDelegate {
    weak var studio: Studio?
    var reopen: (() -> Void)?
    private var menu: MeetingMenuController?
    func attach(_ studio: Studio) {
        self.studio = studio
        #if DEBUG
            if Capture.target != nil { return }
        #endif
        if menu == nil {
            menu = MeetingMenuController(studio: studio) { [weak self] in self?.reopen?() }
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        let main = sender.windows.contains { $0.isVisible && $0.canBecomeMain && !($0 is NSPanel) }
        guard !main, let reopen else { return true }
        reopen()
        return false
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if let recorder = studio?.recorder, recorder.state != .idle {
            let alert = NSAlert()
            if !recorder.state.live {
                alert.messageText = recorder.state.label
                alert.informativeText = "Дождитесь завершения операции перед выходом."
                alert.runModal()
                return .terminateCancel
            }
            alert.messageText = "Сохранить встречу и выйти?"
            alert.informativeText =
                studio?.hasAssistantJobs == true
                ? "Сохраним встречу и остановим незавершённые запросы. Расшифровка продолжится при следующем запуске."
                : "Сохраним запись в медиатеке. Если вы включили расшифровку, она продолжится при следующем запуске."
            alert.addButton(withTitle: "Остаться")
            alert.addButton(withTitle: "Сохранить и выйти")
            guard alert.runModal() == .alertSecondButtonReturn, let stop = recorder.stop() else {
                return .terminateCancel
            }
            Task { sender.reply(toApplicationShouldTerminate: await stop.value) }
            return .terminateLater
        }
        guard studio?.hasAssistantJobs == true else { return .terminateNow }
        #if DEBUG
            if Capture.target != nil {
                print("UI fixture failure: Closing the last window requested app termination.")
                exit(1)
            }
        #endif
        let alert = NSAlert()
        alert.messageText = "Остановить запросы и выйти?"
        alert.informativeText =
            "Запросы ещё выполняются. Чтобы дождаться результатов в фоне, закройте только окно Звукописи."
        alert.addButton(withTitle: "Продолжить работу")
        alert.addButton(withTitle: "Остановить и выйти")
        return alert.runModal() == .alertSecondButtonReturn ? .terminateNow : .terminateCancel
    }
    func applicationWillTerminate(_ notification: Notification) { studio?.finish() }
}

@main
struct ZvukopisApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @StateObject private var studio = Studio(storage: Self.appStorage)
    private static var appStorage: Storage {
        #if DEBUG
            if let capture = Capture.target { return Storage(root: capture.appending(path: "Library")) }
        #endif
        return Storage()
    }
    var body: some Scene {
        Window("Звукопись", id: "main") {
            Workspace { action in
                delegate.reopen = { action(id: "main") }
            }.environmentObject(studio)
                .frame(minWidth: 940, minHeight: 635)
                .onAppear {
                    delegate.attach(studio)
                    studio.start()
                    #if !DEBUG
                        if !studio.loadFailed { studio.updates.start() }
                    #endif
                    #if DEBUG
                        if let target = Capture.target { Capture.start(studio, dir: target) }
                    #endif
                }
        }
        .defaultSize(width: 1320, height: 830)
        .commands {
            CommandGroup(after: .appInfo) {
                Button("Проверить обновления…") {
                    bringForward()
                    studio.showUpdates(check: true)
                }.disabled(studio.sheet != nil || studio.loadFailed)
            }
            CommandGroup(replacing: .newItem) {
                Button("Записать встречу…") {
                    bringForward()
                    if studio.sheet == nil, !studio.loadFailed,
                        studio.recorder.state == .idle || studio.recorder.state.live
                    {
                        studio.sheet = studio.recorder.state.live ? .meetingControls : .meeting
                    }
                }.keyboardShortcut("r", modifiers: [.command, .shift])
                Button("Импортировать…") {
                    bringForward()
                    studio.pickFiles()
                }.keyboardShortcut("o")
                Button("Все записи") {
                    bringForward()
                    studio.show(.all)
                }.keyboardShortcut("1")
                Button("Модели") {
                    bringForward()
                    studio.show(.models)
                }.keyboardShortcut("2")
                Button("Новый проект…") {
                    bringForward()
                    studio.sheet = .project(nil)
                }.keyboardShortcut("n")
            }
            CommandGroup(replacing: .appSettings) {
                Button("Настройки…") {
                    bringForward()
                    studio.sheet = .settings
                }.keyboardShortcut(",")
            }
        }
    }
    private func bringForward() {
        if !NSApp.windows.contains(where: { $0.isVisible && $0.canBecomeMain }) { delegate.reopen?() }
    }
}
