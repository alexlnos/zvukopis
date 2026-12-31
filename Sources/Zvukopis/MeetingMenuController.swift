import AppKit
import Combine
import SwiftUI
import ZvukCore

private final class OverlayHost: NSHostingView<MeetingOverlay> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

/// App-owned controls stay available with no editor or main window open.
@MainActor final class MeetingMenuController: NSObject {
    private let studio: Studio
    private let recorder: MeetingRecorder
    private let reveal: () -> Void
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let popover = NSPopover()
    private var controls: NSPanel?
    private var observers = Set<AnyCancellable>()
    init(studio: Studio, reveal: @escaping () -> Void) {
        self.studio = studio
        self.recorder = studio.recorder
        self.reveal = reveal
        super.init()
        popover.behavior = .transient
        item.button?.target = self
        item.button?.action = #selector(toggleMenu)
        item.button?.imagePosition = .imageLeading
        item.button?.font = .monospacedDigitSystemFont(ofSize: 13, weight: .medium)
        recorder.$state.combineLatest(recorder.$overlay, recorder.$diskWarning, recorder.$microphoneNotice)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.updatePanel()
                self?.updateTitle()
            }.store(in: &observers)
        recorder.meter.$elapsed.removeDuplicates().receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.updateTitle() }.store(in: &observers)
        NotificationCenter.default.publisher(for: LanguagePreferences.changed)
            .sink { [weak self] _ in self?.updateTitle() }.store(in: &observers)
        updateTitle()
    }
    private func updateTitle() {
        guard let button = item.button else { return }
        let state = recorder.state
        let label = recorder.diskWarning ?? recorder.microphoneNotice ?? localized("Звукопись · \(state.label)")
        let symbol =
            state == .paused ? "pause.circle.fill" : (state.live ? "record.circle.fill" : "waveform.circle")
        let icon = NSImage(
            systemSymbolName: recorder.diskWarning != nil ? "exclamationmark.triangle.fill" : symbol,
            accessibilityDescription: label)
        icon?.isTemplate = true
        button.image = icon
        button.contentTintColor =
            state == .paused || recorder.diskWarning != nil ? .systemOrange : (state.live ? .systemRed : nil)
        button.title = state.live ? " " + clock(Double(recorder.meter.elapsed)) : ""
        button.toolTip = label
    }
    private func bringForward() {
        popover.performClose(nil)
        reveal()
        NSApp.activate(ignoringOtherApps: true)
    }
    @objc private func toggleMenu() {
        if popover.isShown {
            popover.performClose(nil)
            return
        }
        guard let button = item.button else { return }
        let canOpen = recorder.lastSaved.flatMap(studio.recording) != nil || recorder.state.live
        let view = MeetingMenu(
            recorder: recorder, show: { [weak self] in self?.bringForward() },
            start: { [weak self] in
                guard let self else { return }
                self.bringForward()
                if self.studio.sheet == nil && !self.studio.loadFailed { self.studio.sheet = .meeting }
            },
            openLast: canOpen
                ? { [weak self] in
                    guard let self else { return }
                    self.bringForward()
                    if let id = self.recorder.lastSaved, let item = self.studio.recording(id),
                        self.studio.sheet == nil
                    {
                        self.studio.show(.all)
                        self.studio.selectPreview(item)
                    }
                } : nil)
        popover.contentViewController = NSHostingController(rootView: view)
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
    }
    private func updatePanel() {
        guard recorder.overlay, recorder.state.live else {
            controls?.orderOut(nil)
            return
        }
        if let controls {
            if !NSScreen.screens.contains(where: { $0.visibleFrame.intersects(controls.frame) }) {
                position(controls)
            }
            controls.orderFrontRegardless()
            return
        }
        let view = OverlayHost(rootView: MeetingOverlay(recorder: recorder))
        let panel = NSPanel(
            contentRect: NSRect(origin: .zero, size: view.fittingSize),
            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.contentView = view
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.level = .floating
        panel.hidesOnDeactivate = false
        panel.isMovableByWindowBackground = true
        panel.isReleasedWhenClosed = false
        panel.sharingType = .none
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        position(panel)
        controls = panel
        panel.orderFrontRegardless()
    }
    private func position(_ panel: NSPanel) {
        guard let screen = NSScreen.main ?? NSScreen.screens.first else { return }
        let area = screen.visibleFrame
        panel.setFrameOrigin(NSPoint(x: area.midX - panel.frame.width / 2, y: area.minY + 24))
    }
}
