import SwiftUI

/// Navigation changes the interval on screen, never the media time or a phrase boundary.
struct TimelineViewport: Equatable {
    let duration: Double
    private(set) var zoom: Double
    private(set) var start: Double
    private(set) var following = true

    init(duration: Double, at time: Double = 0) {
        self.duration = duration.isFinite && duration > 0 ? duration : 1
        zoom = self.duration > 90 ? log2(self.duration / 60) : 0
        start = 0
        reveal(time)
    }
    var maximumZoom: Double { max(0, log2(duration / 3)) }
    var span: Double { duration / pow(2, zoom) }
    var end: Double { min(duration, start + span) }
    var canScroll: Bool { duration - span > 0.0001 }
    func contains(_ time: Double) -> Bool { time >= start && time <= end }
    func anchor(at time: Double) -> Double { contains(time) ? (time - start) / span : 0.5 }

    mutating func move(to proposed: Double, playhead: Double) {
        guard proposed.isFinite else { return }
        start = min(max(0, proposed), max(0, duration - span))
        following = contains(playhead)
    }
    mutating func pan(points: Double, width: Double, playhead: Double) {
        guard width.isFinite, width > 0, canScroll else { return }
        move(to: start - points * span / width, playhead: playhead)
    }
    mutating func setZoom(_ value: Double, around fraction: Double, playhead: Double) {
        guard value.isFinite, fraction.isFinite else { return }
        let anchor = min(1, max(0, fraction))
        let fixed = start + span * anchor
        zoom = min(max(0, value), maximumZoom)
        move(to: fixed - span * anchor, playhead: playhead)
    }
    mutating func magnify(by delta: Double, around anchor: Double, playhead: Double) {
        guard delta.isFinite, delta != 0 else { return }
        setZoom(delta <= -1 ? 0 : zoom + log2(1 + delta), around: anchor, playhead: playhead)
    }
    mutating func reveal(_ time: Double) {
        guard time.isFinite else { return }
        if !contains(time) { move(to: time - span * 0.35, playhead: time) }
        following = true
    }
    mutating func playbackMoved(to time: Double) {
        if contains(time) { following = true } else if following { reveal(time) }
    }

    /// Preserve the grab point when dragging the selection. Clicking the
    /// overview elsewhere centres the displayed interval on that location.
    func overviewStart(from x: Double, to y: Double, width: Double) -> Double {
        guard width.isFinite, width > 0, x.isFinite, y.isFinite else { return start }
        let hit = x / width * duration
        let grab = contains(hit) ? hit - start : span / 2
        return y / width * duration - grab
    }
}

/// The canvas still owns mouse drags, keyboard focus and accessibility.
/// Only consume events inside the visible waveform in this specific window.
struct TimelineTrackpad: NSViewRepresentable {
    enum Input {
        case pan(Double, Double)
        case magnify(Double, Double)
    }
    let handle: (Input) -> Bool

    final class Region: NSView {
        var handle: ((Input) -> Bool)?
        private var monitor: Any?
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            stop()
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.scrollWheel, .magnify]) { [weak self] event in
                guard let self, let window = self.window, event.window === window, window.attachedSheet == nil,
                    self.bounds.width > 0, !self.isHiddenOrHasHiddenAncestor
                else { return event }
                let point = self.convert(event.locationInWindow, from: nil)
                guard self.visibleRect.contains(point) else { return event }
                switch event.type {
                case .magnify:
                    if self.handle?(.magnify(event.magnification, point.x / self.bounds.width)) == true {
                        return nil
                    }
                case .scrollWheel:
                    guard !event.modifierFlags.contains(.control) else { return event }
                    let factor: CGFloat = event.hasPreciseScrollingDeltas ? 1 : 24
                    if self.handle?(.pan(event.scrollingDeltaX * factor, event.scrollingDeltaY * factor)) == true {
                        return nil
                    }
                default: break
                }
                return event
            }
        }
        func stop() {
            if let monitor {
                NSEvent.removeMonitor(monitor)
                self.monitor = nil
            }
        }
    }
    func makeNSView(context: Context) -> Region { Region() }
    func updateNSView(_ view: Region, context: Context) { view.handle = handle }
    static func dismantleNSView(_ view: Region, coordinator: ()) {
        view.stop()
        view.handle = nil
    }
}
