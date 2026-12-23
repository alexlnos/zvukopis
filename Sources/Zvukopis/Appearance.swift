import AVFoundation
import SwiftUI
import ZvukCore

enum Preference {
    static let appearance = "interface.appearance"
    static let sidebar = "interface.sidebar"
    static let layout = "interface.layout"
    static let sort = "interface.sort"
    static let rate = "player.rate"
    static let follow = "player.follow"
    static let captions = "player.captions"
}

enum Appearance: String, CaseIterable {
    case system = "Системное"
    case light = "Светлое"
    case dark = "Тёмное"
    var scheme: ColorScheme? {
        switch self {
        case .system: nil
        case .light: .light
        case .dark: .dark
        }
    }
}

enum LibraryLayout: String, CaseIterable {
    case gallery = "Обложки"
    case list = "Список"
    var symbol: String { self == .gallery ? "square.grid.2x2" : "list.bullet" }
}

enum LibraryOrder: String, CaseIterable {
    case date = "По дате"
    case name = "По названию"
    case duration = "По длительности"
    func sorted(_ recordings: [Recording]) -> [Recording] {
        recordings.sorted { a, b in
            switch self {
            case .date: return a.displayDate > b.displayDate
            case .name: return a.title.localizedStandardCompare(b.title) == .orderedAscending
            case .duration: return (a.media?.duration ?? 0) > (b.media?.duration ?? 0)
            }
        }
    }
}

extension Recording {
    var dayLabel: String {
        let calendar = Calendar.current
        if calendar.isDateInToday(displayDate) { return localized("Сегодня") }
        if calendar.isDateInYesterday(displayDate) { return localized("Вчера") }
        let day = Date.FormatStyle.dateTime.day().month(.wide).locale(InterfaceLanguage.current.locale)
        return displayDate.formatted(
            calendar.isDate(displayDate, equalTo: Date(), toGranularity: .year) ? day : day.year())
    }
    var timeLabel: String {
        displayDate.formatted(.dateTime.hour().minute().locale(InterfaceLanguage.current.locale))
    }
    var dateLabel: String { "\(dayLabel), \(timeLabel)" }
    var creationLabel: String {
        if capture != nil { return dateLabel }
        return (fileCreated == nil ? localized("Добавлено ") : localized("Файл создан "))
            + (InterfaceLanguage.current == .ru ? dateLabel.lowercased() : dateLabel)
    }
}

extension Color {
    static let paper = adaptiveInk(0xFFFFFF, 0x17191E)
    static let shelf = adaptiveInk(0xF8F9FB, 0x111317)
    static let rail = adaptiveInk(0xF4F5F8, 0x1D2027)
    static let hairline = adaptiveInk(0xE4E7ED, 0x31353F)
    static let highlight = adaptiveInk(0xE6EEFF, 0x283957)
    static let focusInk = adaptiveInk(0x2454D0, 0x99B7FF)
    static let buttonInk = adaptiveInk(0x191B21, 0xF5F6FB)
    static let rollover = adaptiveInk(0xE9EBF1, 0x313743)
}

struct IconButton: View {
    let title: String
    let symbol: String
    var tint: Color = .detailInk
    var action: () -> Void
    @State private var hovering = false
    init(_ title: String, _ symbol: String, tint: Color = .detailInk, action: @escaping () -> Void) {
        self.title = title
        self.symbol = symbol
        self.tint = tint
        self.action = action
    }
    var body: some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 15, weight: .medium))
                .frame(width: 32, height: 32).contentShape(Rectangle())
                .background(tint.opacity(hovering ? 0.11 : 0), in: RoundedRectangle(cornerRadius: 8))
        }
        .buttonStyle(.plain).foregroundStyle(tint)
        .accessibilityLabel(title).help(title).onHover { hovering = $0 }
    }
}

struct LibraryLayoutPicker: View {
    @AppStorage(Preference.layout) private var layout = LibraryLayout.gallery
    var labels = false
    var body: some View {
        HStack(spacing: 3) {
            ForEach(LibraryLayout.allCases, id: \.self) { choice in
                Button {
                    layout = choice
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: choice.symbol)
                        if labels { Text(InterfaceLanguage.current.label(choice.rawValue)) }
                    }.font(.system(size: 13, weight: .medium)).padding(.horizontal, 10).frame(height: 28)
                        .foregroundStyle(layout == choice ? Color.primary : .detailInk)
                        .background {
                            if layout == choice {
                                RoundedRectangle(cornerRadius: 7).fill(Color.paper).shadow(
                                    color: .black.opacity(0.09), radius: 2, y: 1)
                            }
                        }.contentShape(Rectangle())
                }.buttonStyle(.plain).help(InterfaceLanguage.current.label(choice.rawValue)).accessibilityLabel(
                    InterfaceLanguage.current.label(choice.rawValue)
                )
                .accessibilityAddTraits(layout == choice ? .isSelected : [])
            }
        }.padding(3).background(Color.rail, in: RoundedRectangle(cornerRadius: 10))
    }
}

// Keep AppKit's real traffic lights and the system's drag/double-click behaviour.
struct WindowBar: NSViewRepresentable {
    // Both headers occupy the same top strip, including during a cross-fade.
    static let height: CGFloat = 64

    final class Surface: NSView {
        private weak var observedTitlebar: NSView?
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            NotificationCenter.default.removeObserver(self)
            observedTitlebar = nil
            guard let window else { return }
            for name in [
                NSWindow.didResizeNotification, NSWindow.didBecomeKeyNotification,
                NSWindow.didEndLiveResizeNotification, NSWindow.didExitFullScreenNotification,
                NSWindow.didEndSheetNotification,
            ] {
                NotificationCenter.default.addObserver(
                    self, selector: #selector(scheduleAlignment), name: name, object: window)
            }
            scheduleAlignment()
        }
        // AppKit can restore the system titlebar's original frame after the
        // resize notification, without laying out the SwiftUI header again.
        private func observeTitlebar(_ titlebar: NSView) {
            guard observedTitlebar !== titlebar else { return }
            let center = NotificationCenter.default
            if let previous = observedTitlebar {
                center.removeObserver(self, name: NSView.frameDidChangeNotification, object: previous)
            }
            observedTitlebar = titlebar
            titlebar.postsFrameChangedNotifications = true
            center.addObserver(
                self, selector: #selector(scheduleAlignment), name: NSView.frameDidChangeNotification,
                object: titlebar
            )
        }
        override func layout() {
            super.layout()
            scheduleAlignment()
        }
        private var pending = false
        @objc private func scheduleAlignment() {
            guard !pending else { return }
            pending = true
            DispatchQueue.main.async { [weak self] in
                self?.alignWindowButtons()
                self?.pending = false
            }
        }
        private func alignWindowButtons() {
            guard let window, !window.styleMask.contains(.fullScreen), bounds.height > 0,
                !isHiddenOrHasHiddenAncestor, let content = window.contentView,
                let close = window.standardWindowButton(.closeButton),
                let bar = close.superview, let carrier = bar.superview, let parent = carrier.superview,
                carrier.frame.height <= WindowBar.height, carrier !== content,
                window.standardWindowButton(.miniaturizeButton)?.superview === bar,
                window.standardWindowButton(.zoomButton)?.superview === bar
            else { return }
            observeTitlebar(carrier)
            // Move the real titlebar as one unit so AppKit keeps the buttons' hit regions.
            let current = close.convert(NSPoint(x: close.bounds.midX, y: close.bounds.midY), to: parent)
            // SwiftUI may still be animating the outgoing header. The top of the
            // full-size content view is stable across navigation and resizing.
            let inset = WindowBar.height / 2
            let y = content.isFlipped ? content.bounds.minY + inset : content.bounds.maxY - inset
            let target = content.convert(NSPoint(x: content.bounds.midX, y: y), to: parent)
            let delta = target.y - current.y
            guard abs(delta) > 0.5, abs(delta) < WindowBar.height else { return }
            var origin = carrier.frame.origin
            origin.y += delta
            carrier.setFrameOrigin(origin)
        }
        override var mouseDownCanMoveWindow: Bool { true }
        override func mouseDown(with event: NSEvent) {
            if event.clickCount == 2 { window?.performZoom(nil) } else { window?.performDrag(with: event) }
        }
    }
    func makeNSView(context: Context) -> Surface { Surface() }
    func updateNSView(_ view: Surface, context: Context) {}
}

final class WindowHandle {
    weak var window: NSWindow?
}

struct WindowReference: NSViewRepresentable {
    let attach: (NSWindow) -> Void
    final class Anchor: NSView {
        var attach: ((NSWindow) -> Void)?
        override func viewDidMoveToWindow() {
            if let window { DispatchQueue.main.async { [weak self] in self?.attach?(window) } }
        }
    }
    func makeNSView(context: Context) -> Anchor {
        let view = Anchor()
        view.attach = attach
        return view
    }
    func updateNSView(_ view: Anchor, context: Context) { view.attach = attach }
}

struct RecordingCover: View {
    let record: Recording
    var videoFrame = true
    @EnvironmentObject private var studio: Studio
    @State private var poster: CGImage?
    private static let cache: NSCache<NSString, CGImage> = {
        let cache = NSCache<NSString, CGImage>()
        cache.totalCostLimit = 40 * 1024 * 1024
        return cache
    }()
    private var posterKey: String? {
        guard videoFrame, let media = record.media, media.video else { return nil }
        return media.copyDigest
    }
    var body: some View {
        let key = posterKey
        let color = Int(record.id.uuid.0) % 3
        Rectangle().fill(Color.indigo).overlay {
            if let poster, key != nil {
                Image(decorative: poster, scale: 1).resizable().scaledToFill()
            } else if let art = NSImage(named: "Cover-\(color)") {
                Image(nsImage: art).resizable().scaledToFill()
            }
        }.clipped().accessibilityHidden(true)
            .task(id: key) {
                poster = nil
                guard let key, let url = studio.storage.copy(record), let media = record.media else { return }
                if let hit = Self.cache.object(forKey: key as NSString) {
                    poster = hit
                    return
                }
                let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
                generator.appliesPreferredTrackTransform = true
                generator.maximumSize = CGSize(width: 800, height: 500)
                let time = CMTime(seconds: min(2, media.duration * 0.1), preferredTimescale: 600)
                guard let frame = try? await generator.image(at: time).image, !Task.isCancelled else { return }
                Self.cache.setObject(frame, forKey: key as NSString, cost: frame.bytesPerRow * frame.height)
                poster = frame
            }
    }
}
