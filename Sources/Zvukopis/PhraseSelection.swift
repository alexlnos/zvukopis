import AppKit
import ZvukCore

/// Separate from the playhead. Playback and scrolling never add phrases.
struct PhraseSelection: Equatable {
    enum Change {
        case begin, cancel
        case toggle(Int)
        case extend(Int)
        case drag(Int, Int)

        static func click(_ index: Int, modifiers: NSEvent.ModifierFlags) -> Self {
            modifiers.contains(.shift) ? .extend(index) : .toggle(index)
        }
    }

    private(set) var indices = IndexSet()
    private(set) var head: Int?
    private var anchor: Int?

    var mergeRange: Range<Int>? {
        guard indices.count >= 2, indices.rangeView.count == 1 else { return nil }
        return indices.rangeView.first
    }

    static func changing(_ previous: Self?, by change: Change, current: Int?, count: Int) -> Self? {
        guard count >= 2 else { return nil }
        let valid = 0..<count
        var result = previous ?? Self()
        switch change {
        case .begin: return Self()
        case .cancel: return nil
        case .toggle(let index):
            guard valid.contains(index) else { return previous }
            if result.indices.contains(index) {
                result.indices.remove(index)
                if result.anchor == index { result.anchor = result.indices.last }
                result.head = result.anchor
            } else {
                result.indices.insert(index)
                result.anchor = index
                result.head = index
            }
        case .extend(let index):
            let start = result.anchor ?? (previous == nil ? current : nil) ?? index
            guard valid.contains(start), valid.contains(index) else { return previous }
            result.setRange(start, index)
        case .drag(let start, let end):
            guard valid.contains(start), valid.contains(end) else { return previous }
            result.setRange(start, end)
        }
        return result
    }

    private mutating func setRange(_ start: Int, _ end: Int) {
        anchor = start
        head = end
        indices = IndexSet(integersIn: min(start, end)...max(start, end))
    }
}

/// Confirmation must refer to the same phrases, names and speaker assignments
/// even if another window updated the recording while the dialog was open.
struct PhraseMerge {
    let original: Transcript
    let range: Range<Int>
    init?(_ selection: PhraseSelection, in transcript: Transcript) {
        guard let range = selection.mergeRange, range.upperBound <= transcript.phrases.count else { return nil }
        original = transcript
        self.range = range
    }
    var first: Phrase { original.phrases[range.lowerBound] }
    var requiresConfirmation: Bool {
        original.phrases[range].contains { $0.speaker != first.speaker }
    }
    func result(for current: Transcript) -> Transcript? {
        guard current == original else { return nil }
        var copy = current
        guard copy.merge(range) else { return nil }
        return copy
    }
}
