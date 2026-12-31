import SwiftUI
import ZvukCore

@MainActor final class AppDelegate: NSObject, NSApplicationDelegate {
    weak var studio: Studio?
    var reopen: (() -> Void)?
    private var menu: MeetingMenuController?
    func applicationWillFinishLaunching(_ notification: Notification) {
        Monitoring.shared.start()
    }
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
                alert.informativeText = localized("Дождитесь завершения операции перед выходом.")
                alert.runModal()
                return .terminateCancel
            }
            alert.messageText = localized("Сохранить встречу и выйти?")
            alert.informativeText =
                studio?.hasAssistantJobs == true
                ? localized(
                    "Сохраним встречу и остановим незавершённые запросы. Расшифровка продолжится при следующем запуске."
                )
                : localized(
                    "Сохраним запись в медиатеке. Если вы включили расшифровку, она продолжится при следующем запуске."
                )
            alert.addButton(withTitle: localized("Остаться"))
            alert.addButton(withTitle: localized("Сохранить и выйти"))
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
        alert.messageText = localized("Остановить запросы и выйти?")
        alert.informativeText =
            localized(
                "Запросы ещё выполняются. Чтобы дождаться результатов в фоне, закройте только окно Звукописи.")
        alert.addButton(withTitle: localized("Продолжить работу"))
        alert.addButton(withTitle: localized("Остановить и выйти"))
        return alert.runModal() == .alertSecondButtonReturn ? .terminateNow : .terminateCancel
    }
    func applicationWillTerminate(_ notification: Notification) {
        Monitoring.shared.stop()
        studio?.finish()
    }
}

@main
struct ZvukopisApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @StateObject private var studio = Studio(storage: Self.appStorage)
    @AppStorage(Preference.appearance) private var appearance = Appearance.system
    private static var appStorage: Storage {
        #if DEBUG
            if let capture = Capture.target { return Storage(root: capture.appending(path: "Library")) }
        #endif
        return Storage()
    }
    var body: some Scene {
        Window(localized("Звукопись"), id: "main") {
            Workspace { action in
                delegate.reopen = { action(id: "main") }
            }.environmentObject(studio)
                .environment(\.locale, InterfaceLanguage.current.locale)
                .preferredColorScheme(appearance.scheme)
                .frame(minWidth: 940, minHeight: 635)
                .onAppear {
                    delegate.attach(studio)
                    studio.start()
                    Monitoring.shared.ready(failed: studio.loadFailed)
                    #if !DEBUG
                        if !studio.loadFailed { studio.updates.start() }
                    #endif
                    #if DEBUG
                        if let target = Capture.target { Capture.start(studio, dir: target) }
                    #endif
                }
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1320, height: 830)
        .commands {
            CommandGroup(after: .appInfo) {
                Button(localized("Проверить обновления…")) {
                    bringForward()
                    studio.showUpdates(check: true)
                }.disabled(studio.sheet != nil || studio.loadFailed)
            }
            CommandGroup(replacing: .newItem) {
                Button(localized("Записать встречу…")) {
                    bringForward()
                    if studio.sheet == nil, !studio.loadFailed,
                        studio.recorder.state == .idle || studio.recorder.state.live
                    {
                        studio.sheet = studio.recorder.state.live ? .meetingControls : .meeting
                    }
                }.keyboardShortcut("r", modifiers: [.command, .shift])
                Button(localized("Импортировать…")) {
                    bringForward()
                    studio.pickFiles()
                }.keyboardShortcut("o")
                Button(localized("Все записи")) {
                    bringForward()
                    studio.show(.all)
                }.keyboardShortcut("1")
                Button(localized("Модели")) {
                    bringForward()
                    if studio.sheet == nil { studio.sheet = .modelSettings }
                }.keyboardShortcut("2")
                Button(localized("Новый проект…")) {
                    bringForward()
                    studio.sheet = .project(nil)
                }.keyboardShortcut("n")
            }
            CommandGroup(replacing: .appSettings) {
                Button(localized("Настройки…")) {
                    bringForward()
                    if studio.sheet == nil { studio.sheet = .settings }
                }.keyboardShortcut(",")
            }
        }
        WindowGroup(localized("Редактор"), id: "editor", for: UUID.self) { $id in
            if let id {
                EditorWindow(id: id)
                    .environmentObject(studio)
                    .environment(\.locale, InterfaceLanguage.current.locale)
                    .preferredColorScheme(appearance.scheme)
                    .frame(minWidth: 900, minHeight: 620)
            }
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1240, height: 790)
        .commandsRemoved()
    }
    private func bringForward() {
        delegate.reopen?()
    }
}
