import SwiftUI
import ZvukCore

private func drawSignal(
    _ context: inout GraphicsContext, _ wave: Data, rect: CGRect,
    start: Double, end: Double, color: Color, strideSize: CGFloat = 2.3
) {
    guard !wave.isEmpty, rect.width > 1, end > start else { return }
    var path = Path()
    let first = start * 50
    let count = (end - start) * 50
    let samples = max(1, Int(count * strideSize / rect.width))
    for x in stride(from: CGFloat(0), to: rect.width, by: strideSize) {
        let index = max(0, Int(first + count * x / rect.width))
        guard index < wave.count else { break }
        let amplitude = CGFloat(wave[index..<min(index + samples, wave.count)].max() ?? 0) / 255
        let height = max(0.8, amplitude * rect.height * 0.5)
        path.move(to: CGPoint(x: rect.minX + x, y: rect.midY - height))
        path.addLine(to: CGPoint(x: rect.minX + x, y: rect.midY + height))
    }
    context.stroke(path, with: .color(color), style: StrokeStyle(lineWidth: strideSize * 0.65, lineCap: .round))
}

struct AudioPreview: View {
    let wave: Data
    let progress: Double
    var body: some View {
        Canvas { ctx, size in
            let rect = CGRect(origin: .zero, size: size).insetBy(dx: 0, dy: 2)
            let x = rect.width * progress
            ctx.fill(Path(CGRect(x: x - 1, y: 0, width: 2, height: size.height)), with: .color(.white))
            ctx.fill(Path(ellipseIn: CGRect(x: x - 3, y: 0, width: 6, height: 6)), with: .color(.white))
            drawSignal(
                &ctx, wave, rect: rect, start: 0, end: Double(wave.count) / 50, color: .white.opacity(0.59),
                strideSize: 4)
            ctx.clip(to: Path(CGRect(x: 0, y: 0, width: rect.minX + rect.width * progress, height: size.height)))
            drawSignal(
                &ctx, wave, rect: rect, start: 0, end: Double(wave.count) / 50, color: .cyan, strideSize: 4)
        }
    }
}

/// Handle Return and Escape in the field editor, before the window's own
/// Escape action can navigate away. Losing focus also finishes the edit.
private struct SpeakerNameField: NSViewRepresentable {
    let value: String
    let prompt: String
    let finish: (String?) -> Void
    final class Field: NSTextField {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard window != nil else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self, let window = self.window else { return }
                window.makeFirstResponder(self)
            }
        }
    }
    final class Coordinator: NSObject, NSTextFieldDelegate {
        var finish: ((String?) -> Void)?
        private func end(_ text: String?) {
            let completion = finish
            finish = nil
            completion?(text)
        }
        func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            if selector == #selector(NSResponder.cancelOperation(_:)) {
                end(nil)
                return true
            }
            if selector == #selector(NSResponder.insertNewline(_:)) {
                end(textView.string)
                return true
            }
            return false
        }
        func controlTextDidEndEditing(_ notification: Notification) {
            guard let field = notification.object as? NSTextField else { return }
            let movement = notification.userInfo?["NSTextMovement"] as? Int
            end(movement == NSTextMovement.cancel.rawValue ? nil : field.stringValue)
        }
    }
    func makeCoordinator() -> Coordinator { Coordinator() }
    func makeNSView(context: Context) -> Field {
        let field = Field()
        field.stringValue = value
        field.placeholderString = prompt
        field.setAccessibilityLabel(prompt)
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.usesSingleLineMode = true
        field.font = .systemFont(ofSize: 13)
        field.lineBreakMode = .byClipping
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        field.delegate = context.coordinator
        context.coordinator.finish = finish
        return field
    }
    func updateNSView(_ view: Field, context: Context) {
        if context.coordinator.finish != nil { context.coordinator.finish = finish }
    }
    static func dismantleNSView(_ view: Field, coordinator: Coordinator) {
        view.delegate = nil
        coordinator.finish = nil
    }
}

private struct SpeakerLaneName: View {
    let transcript: Transcript
    let index: Int
    let save: (String) -> Void
    let merge: () -> Void
    @State private var editing = false
    @State private var hovered = false
    private var editable: Bool { transcript.names.indices.contains(index) }
    private var label: String { editable ? transcript.label(index) : localized("Речь") }
    private func begin() {
        guard editable else { return }
        editing = true
    }
    private func finish(_ draft: String?) {
        guard editing else { return }
        editing = false
        if let draft, editable, draft != transcript.editableName(index) { save(draft) }
    }
    var body: some View {
        HStack(spacing: 8) {
            Circle().fill(transcript.isUnassigned(index) ? Color.secondary : palette(index))
                .frame(width: 9, height: 9)
            if editing && editable {
                SpeakerNameField(
                    value: transcript.editableName(index), prompt: localized("Спикер \(index+1)"), finish: finish
                )
                .frame(height: 18)
                .padding(.vertical, 5).padding(.horizontal, 6)
                .background(Color.paper, in: RoundedRectangle(cornerRadius: 6))
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.focusInk))
                .accessibilityLabel(localized("Имя спикера \(index+1)"))
                .help(localized("Return — сохранить, Esc — отменить"))
            } else if editable {
                Button(action: begin) {
                    HStack(spacing: 4) {
                        Text(label).lineLimit(1)
                        Spacer(minLength: 0)
                        if hovered { Image(systemName: "pencil").font(.caption).foregroundStyle(Color.detailInk) }
                    }.frame(maxHeight: .infinity).contentShape(Rectangle())
                }.buttonStyle(.plain)
                    .help(localized("\(label) · Нажмите, чтобы изменить имя"))
                    .accessibilityLabel(localized("Изменить имя: \(label)"))
            } else {
                Text(label)
                Spacer()
            }
        }.padding(.leading, 15).padding(.trailing, 10)
            .contentShape(Rectangle()).onHover { hovered = $0 }
            #if DEBUG
                .onReceive(Capture.editLane) { i in if Capture.target != nil && i == index { begin() } }
            #endif
            .contextMenu {
                if editable {
                    Button(localized("Изменить имя…"), action: begin)
                    if transcript.names.count > 1 { Button(localized("Объединить спикеров…"), action: merge) }
                }
            }
    }
}

private struct TimelineOverview: View {
    @Binding var viewport: TimelineViewport
    let wave: Data
    let playhead: Double
    let labelWidth: CGFloat
    @State private var initial: TimelineViewport?
    private var percentage: String {
        let fraction = viewport.span / viewport.duration
        if fraction < 0.001 { return InterfaceLanguage.current == .en ? "< 0.1%" : "< 0,1 %" }
        return fraction.formatted(
            .percent.precision(.fractionLength(0...1)).locale(InterfaceLanguage.current.locale))
    }
    private var range: String {
        localized("\(clock(viewport.start)) – \(clock(viewport.end)) из \(clock(viewport.duration))")
    }
    var body: some View {
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 1) {
                Text(viewport.canScroll ? localized("Видно · \(percentage)") : localized("Вся запись"))
                    .font(.system(size: 11, weight: .medium)).foregroundStyle(Color.detailInk)
                Text(
                    viewport.canScroll
                        ? localized("\(clock(viewport.span)) из \(clock(viewport.duration))")
                        : clock(viewport.duration)
                )
                .font(.system(size: 12, weight: .medium)).lineLimit(1).minimumScaleFactor(0.8)
            }.monospacedDigit().padding(.leading, 15).frame(width: labelWidth, alignment: .leading)
            Divider()
            GeometryReader { geo in
                let width = geo.size.width
                let points = width / viewport.duration
                let w = max(2, viewport.span * points)
                let left = max(0, min(width - w, viewport.start * points))
                ZStack(alignment: .leading) {
                    RoundedRectangle(cornerRadius: 6).fill(Color.rollover)
                    if !wave.isEmpty {
                        OverviewWave(wave: wave).equatable()
                    }
                    if viewport.canScroll {
                        RoundedRectangle(cornerRadius: min(5, w / 3)).fill(Color.focusInk.opacity(0.15))
                            .overlay(
                                RoundedRectangle(cornerRadius: min(5, w / 3)).strokeBorder(
                                    Color.focusInk, lineWidth: 1.5)
                            )
                            .frame(width: w).offset(x: left)
                    }
                    Rectangle().fill(Color.focusInk).frame(width: 1.5)
                        .offset(x: max(0, min(width - 1.5, playhead * points)))
                }.clipShape(RoundedRectangle(cornerRadius: 6))
                    .contentShape(Rectangle())
                    .gesture(
                        DragGesture(minimumDistance: 0)
                            .onChanged { value in
                                guard viewport.canScroll else { return }
                                if initial == nil { initial = viewport }
                                guard let initial else { return }
                                viewport.move(
                                    to: initial.overviewStart(
                                        from: value.startLocation.x, to: value.location.x, width: width),
                                    playhead: playhead)
                            }.onEnded { _ in initial = nil }
                    )
                    .accessibilityElement().accessibilityLabel(localized("Видимый фрагмент"))
                    .accessibilityValue(range + ", " + percentage)
                    .accessibilityAdjustableAction { direction in
                        let step = viewport.span * 0.5
                        viewport.move(
                            to: viewport.start + (direction == .increment ? step : -step), playhead: playhead)
                    }
                    .help(
                        viewport.canScroll
                            ? localized("\(range) · Перетащите рамку или нажмите на обзор")
                            : localized("Вся запись · Разведите два пальца на дорожках, чтобы увеличить масштаб"))
            }.frame(height: 28).padding(.horizontal, 20)
        }.frame(height: 45)
    }
}

// The full recording's waveform does not change as the playback cursor moves.
private struct OverviewWave: View, Equatable {
    let wave: Data
    var body: some View {
        Canvas { context, size in
            let area = CGRect(origin: .zero, size: size).insetBy(dx: 0, dy: 3)
            drawSignal(
                &context, wave, rect: area, start: 0, end: Double(wave.count) / 50,
                color: Color.detailInk.opacity(0.52), strideSize: 2.6)
        }
    }
}

struct TimelinePanel: View {
    @ObservedObject var player: Playback
    let wave: Data
    let transcript: Transcript
    let selected: Int?
    let selection: PhraseSelection?
    let pick: (PhraseSelection.Change) -> Void
    let canUndo, canRedo: Bool
    let select: (Int) -> Void
    let commit: (Transcript) -> Void
    let split, merge, undo, redo: () -> Void
    let renameSpeaker: (Int, String) -> Void
    let mergeSpeaker: (Int) -> Void
    @State private var viewport = TimelineViewport(duration: 1)
    @State private var draft: Transcript?
    @State private var gesture: DragMode?
    @State private var resume = false
    @FocusState private var focus: FocusTarget?
    private enum FocusTarget: Hashable { case cursor, start, end }
    private let row: CGFloat = 51
    private let header: CGFloat = 33
    private let labelWidth: CGFloat = 145
    private enum DragMode {
        case seek
        case edge(Int, Bool)
        case picking(Int?, last: Int?)
    }
    private var lanes: Int { max(1, transcript.names.count) }
    private var visible: Double { viewport.span }
    private var origin: Double { viewport.start }
    private var content: Transcript { draft ?? transcript }
    private func zoom(to value: Double) {
        viewport.setZoom(value, around: viewport.anchor(at: player.at), playhead: player.at)
    }
    private func trackpad(_ input: TimelineTrackpad.Input, width: CGFloat) -> Bool {
        guard gesture == nil, width > 0 else { return false }
        switch input {
        case .pan(let dx, let dy):
            // With more than three speakers, vertical movement scrolls the lane list.
            let vertical = abs(dy) > abs(dx)
            guard viewport.canScroll, !(vertical && lanes > 3) else { return false }
            viewport.pan(points: vertical ? dy : dx, width: width, playhead: player.at)
        case .magnify(let delta, let anchor):
            viewport.magnify(by: delta, around: anchor, playhead: player.at)
        }
        return true
    }

    private var pickHelp: String {
        localized("Выберите соседние реплики в тексте или на дорожках. Shift — диапазон, ⌘ — добавить или убрать.")
    }
    @ViewBuilder private var editingTools: some View {
        if let selection {
            let count = selection.indices.count
            let ready = selection.mergeRange != nil
            Button {
                pick(.cancel)
            } label: {
                Label(localized("Отмена"), systemImage: "xmark")
            }.keyboardShortcut(.cancelAction).help(localized("Снять выделение (Esc)"))
            Button(action: merge) {
                Label(
                    count < 2 ? localized("Объединить") : localized("Объединить (\(count))"),
                    systemImage: "arrow.right.and.line.vertical.and.arrow.left"
                )
                .fontWeight(.semibold).padding(.horizontal, 11).frame(height: 30)
                .foregroundStyle(ready ? Color.white : Color.detailInk)
                .background(
                    ready ? Color.adaptiveInk(0x2256D4, 0x315FD2) : Color.rollover,
                    in: RoundedRectangle(cornerRadius: 8))
            }.disabled(!ready).help(localized("Объединить выбранные реплики (M)"))
            Group {
                if let range = selection.mergeRange, range.upperBound <= transcript.phrases.count {
                    let first = transcript.phrases[range.lowerBound]
                    let last = transcript.phrases[range.upperBound - 1]
                    Text("\(clock(first.start)) – \(clock(last.end))").monospacedDigit()
                } else if count > 1 {
                    Button {
                        if let a = selection.indices.first, let b = selection.indices.last { pick(.drag(a, b)) }
                    } label: {
                        Label(localized("Выбрать пропущенные"), systemImage: "plus.circle")
                    }.foregroundStyle(Color.focusInk).help(
                        localized("Для объединения нужны реплики подряд. Добавить все реплики между выбранными."))
                } else {
                    Text(
                        count == 0 ? localized("Отметьте реплики подряд") : localized("Выберите соседнюю реплику"))
                }
            }.font(.system(size: 13)).foregroundStyle(Color.detailInk).lineLimit(1).minimumScaleFactor(0.85)
        } else {
            Button(action: split) { Label(localized("Разделить"), systemImage: "scissors") }
                .disabled(transcript.phrases.isEmpty)
            Button(action: merge) {
                Label(localized("Объединить…"), systemImage: "arrow.right.and.line.vertical.and.arrow.left")
            }
            .disabled(transcript.phrases.count < 2).help(pickHelp)
            Button(action: undo) { Image(systemName: "arrow.uturn.backward") }.disabled(!canUndo)
                .keyboardShortcut("z").help(localized("Отменить правку"))
            Button(action: redo) { Image(systemName: "arrow.uturn.forward") }.disabled(!canRedo)
                .keyboardShortcut("z", modifiers: [.command, .shift]).help(localized("Повторить правку"))
        }
    }
    @ViewBuilder private var choosePhrases: some View {
        if transcript.phrases.count > 1 {
            Button {
                pick(.begin)
            } label: {
                Label(
                    selection == nil ? localized("Выбрать") : localized("Сбросить"),
                    systemImage: selection == nil ? "checkmark.circle" : "arrow.counterclockwise"
                )
                .font(.system(size: 13, weight: .medium)).foregroundStyle(Color.focusInk)
                .padding(.leading, 14).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }.buttonStyle(.plain).disabled(selection?.indices.isEmpty == true)
                .help(selection == nil ? pickHelp : localized("Снять все отметки"))
        }
    }
    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: selection == nil ? 16 : 12) {
                Text(localized("Таймлайн")).font(.headline)
                Divider().frame(height: 18)
                editingTools
                Spacer(minLength: 0)
                Button {
                    viewport.reveal(player.at)
                } label: {
                    HStack(spacing: 5) {
                        if !viewport.contains(player.at) { Image(systemName: "scope") }
                        Text(clock(boundaryTime, milliseconds: true)).monospacedDigit().fontWeight(.semibold)
                    }.foregroundStyle(Color.focusInk)
                }.help(localized("Показать позицию воспроизведения на таймлайне"))
                Spacer(minLength: 0)
                Button {
                    zoom(to: viewport.zoom - 0.5)
                } label: {
                    Image(systemName: "minus.magnifyingglass")
                }.disabled(viewport.zoom <= 0).help(localized("Уменьшить масштаб"))
                Slider(value: Binding(get: { viewport.zoom }, set: zoom), in: 0...max(0.01, viewport.maximumZoom))
                    .frame(width: 107).disabled(viewport.maximumZoom == 0).accessibilityLabel(localized("Масштаб"))
                Button {
                    zoom(to: viewport.zoom + 0.5)
                } label: {
                    Image(systemName: "plus.magnifyingglass")
                }.disabled(viewport.zoom >= viewport.maximumZoom).help(localized("Увеличить масштаб"))
            }.buttonStyle(.plain).padding(.horizontal, 22).frame(height: 47)
            Divider()
            ScrollView(.vertical) {
                HStack(spacing: 0) {
                    VStack(spacing: 0) {
                        Color.clear.frame(height: header).overlay { choosePhrases }
                        ForEach(0..<lanes, id: \.self) { i in
                            SpeakerLaneName(
                                transcript: transcript, index: i,
                                save: { renameSpeaker(i, $0) }, merge: { mergeSpeaker(i) }
                            )
                            .frame(height: row).overlay(alignment: .top) { Divider() }.disabled(selection != nil)
                        }
                    }.frame(width: labelWidth)
                    Divider()
                    GeometryReader { geo in
                        Canvas { context, size in draw(&context, size: size) }
                            .background(TimelineTrackpad { trackpad($0, width: geo.size.width) })
                            .contentShape(Rectangle())
                            .focusable()
                            .focused($focus, equals: .cursor)
                            .onKeyPress(.leftArrow) {
                                seekBy(-5)
                                return .handled
                            }
                            .onKeyPress(.rightArrow) {
                                seekBy(5)
                                return .handled
                            }
                            .accessibilityLabel(localized("Позиция воспроизведения"))
                            .accessibilityValue(clock(player.at))
                            .accessibilityAdjustableAction { direction in
                                seekBy(direction == .increment ? 5 : -5)
                            }
                            .help(
                                selection != nil
                                    ? pickHelp
                                    : localized(
                                        "Два пальца — прокрутка, щипок — масштаб. ← и → — перемотка на 5 с. Tab — границы реплики."
                                    )
                            )
                            .overlay {
                                if selection == nil, let i = selected, content.phrases.indices.contains(i) {
                                    edgeControl(i, start: true, width: geo.size.width)
                                    edgeControl(i, start: false, width: geo.size.width)
                                }
                            }
                            .gesture(
                                DragGesture(minimumDistance: 0).onChanged { event in
                                    drag(event, width: geo.size.width)
                                }
                                .onEnded { _ in
                                    if let draft { commit(draft) } else if resume { player.play() }
                                    draft = nil
                                    gesture = nil
                                    resume = false
                                }
                            )
                    }.padding(.horizontal, 20)
                }.frame(height: header + row * CGFloat(lanes))
            }.frame(height: header + row * CGFloat(min(3, lanes)))
            Divider()
            TimelineOverview(viewport: $viewport, wave: wave, playhead: player.at, labelWidth: labelWidth)
        }.background(Color.shelf)
            .onChange(of: player.at) { _, time in
                if gesture == nil { viewport.playbackMoved(to: time) }
            }
            .onChange(of: player.seekRevision) { _, _ in
                if gesture == nil { viewport.reveal(player.at) }
            }
            .onChange(of: selection != nil) { _, choosing in if choosing { focus = .cursor } }
            .onChange(of: selection?.head) { _, i in
                guard gesture == nil, let i, transcript.phrases.indices.contains(i) else { return }
                let phrase = transcript.phrases[i]
                if phrase.end <= viewport.start || phrase.start >= viewport.end {
                    viewport.move(to: phrase.start - viewport.span * 0.15, playhead: player.at)
                }
            }
            .onAppear { viewport = TimelineViewport(duration: player.duration, at: player.at) }
            #if DEBUG
                .onChange(of: viewport, initial: true) { _, value in
                    if Capture.target != nil { Capture.timeline = value }
                }
            #endif
    }
    private var boundaryTime: Double {
        guard let i = selected, content.phrases.indices.contains(i) else { return player.at }
        if focus == .start { return content.phrases[i].start }
        if focus == .end { return content.phrases[i].end }
        return player.at
    }
    private func seekBy(_ delta: Double) {
        player.follows = true
        player.seek(player.at + delta)
    }
    @ViewBuilder private func edgeControl(_ i: Int, start: Bool, width: CGFloat) -> some View {
        let p = content.phrases[i]
        let time = start ? p.start : p.end
        let target: FocusTarget = start ? .start : .end
        if time >= origin && time <= origin + visible {
            RoundedRectangle(cornerRadius: 5)
                .stroke(focus == target ? Color.actionInk : .clear, lineWidth: 2)
                .frame(width: 15, height: row - 6)
                .contentShape(Rectangle())
                .focusable()
                .focused($focus, equals: target)
                .focusEffectDisabled()
                .onKeyPress(.leftArrow) {
                    nudge(i, start: start, by: -0.05)
                    return .handled
                }
                .onKeyPress(.rightArrow) {
                    nudge(i, start: start, by: 0.05)
                    return .handled
                }
                .accessibilityLabel(start ? localized("Начало реплики") : localized("Конец реплики"))
                .accessibilityValue(clock(time, milliseconds: true))
                .accessibilityAdjustableAction { direction in
                    nudge(i, start: start, by: direction == .increment ? 0.05 : -0.05)
                }
                .help(localized("Перетащите или сдвиньте стрелками с шагом 50 мс"))
                .position(x: x(time, width), y: header + row * (CGFloat(p.speaker) + 0.5))
        }
    }
    private func nudge(_ i: Int, start: Bool, by delta: Double) {
        guard transcript.phrases.indices.contains(i) else { return }
        player.pause()
        var copy = transcript
        let current = start ? copy.phrases[i].start : copy.phrases[i].end
        copy.move(i, start: start, to: current + delta, duration: player.duration)
        player.seek(start ? copy.phrases[i].start : max(0, copy.phrases[i].end - 0.005))
        commit(copy)
    }
    private func x(_ t: Double, _ width: CGFloat) -> CGFloat { (t - origin) / visible * width }
    private func draw(_ ctx: inout GraphicsContext, size: CGSize) {
        let width = size.width
        func line(_ from: CGPoint, _ to: CGPoint, _ color: Color, _ weight: CGFloat = 0.7) {
            var p = Path()
            p.move(to: from)
            p.addLine(to: to)
            ctx.stroke(p, with: .color(color), lineWidth: weight)
        }
        ctx.fill(
            Path(CGRect(x: 0, y: header, width: width, height: size.height - header)),
            with: .color(Color(nsColor: .textBackgroundColor)))
        for i in 0..<lanes {
            let y = header + row * CGFloat(i)
            line(.init(x: 0, y: y), .init(x: width, y: y), .secondary.opacity(0.28))
            line(.init(x: 0, y: y + row / 2), .init(x: width, y: y + row / 2), .secondary.opacity(0.18))
        }
        let step =
            [1.0, 2, 5, 10, 15, 30, 60, 120, 300, 600, 1800, 3600, 7200, 14400].first {
                $0 * width / visible >= 70
            } ?? 36000
        for i in Int(ceil(origin / step * 5))...Int(ceil((origin + visible) / step * 5)) {
            let time = Double(i) * step / 5
            let pos = x(time, width)
            guard pos <= width else { continue }
            if i % 5 == 0 {
                ctx.draw(
                    Text(clock(time)).font(.system(size: 11, weight: .medium)).monospacedDigit().foregroundColor(
                        .detailInk), at: CGPoint(x: max(25, min(width - 25, pos)), y: 12))
                line(.init(x: pos, y: header), .init(x: pos, y: size.height), .secondary.opacity(0.15))
            }
            line(
                .init(x: pos, y: header - (i % 5 == 0 ? 9 : 4)), .init(x: pos, y: header), .secondary.opacity(0.6))
        }
        if content.phrases.isEmpty {
            drawSignal(
                &ctx, wave, rect: CGRect(x: 0, y: header + 7, width: width, height: row - 14),
                start: origin, end: origin + visible, color: palette(0))
        }
        for (i, phrase) in content.phrases.enumerated() {
            if phrase.start > origin + visible { break }
            if phrase.end < origin { continue }
            let a = max(phrase.start, origin)
            let b = min(phrase.end, origin + visible)
            let rect = CGRect(
                x: x(a, width), y: header + row * CGFloat(phrase.speaker) + 7,
                width: max(1, x(b, width) - x(a, width)), height: row - 14)
            let color = transcript.isUnassigned(phrase.speaker) ? Color.secondary : palette(phrase.speaker)
            let path = Path(roundedRect: rect, cornerRadius: 5)
            let marked = selection?.indices.contains(i) ?? false
            let active = selection == nil && i == selected
            ctx.fill(path, with: .color(color.opacity(marked ? 0.32 : active ? 0.24 : 0.13)))
            drawSignal(&ctx, wave, rect: rect, start: a, end: b, color: color)
            if marked {
                ctx.stroke(path, with: .color(.focusInk), lineWidth: 2)
                if rect.width >= 24 {
                    let center = CGPoint(x: rect.minX + 12, y: rect.midY)
                    ctx.fill(
                        Path(ellipseIn: CGRect(x: center.x - 8, y: center.y - 8, width: 16, height: 16)),
                        with: .color(Color(red: 0.13, green: 0.33, blue: 0.83)))
                    ctx.draw(
                        Text(Image(systemName: "checkmark")).font(.system(size: 9, weight: .bold)).foregroundColor(
                            .white), at: center)
                }
            } else if active {
                ctx.stroke(path, with: .color(color), lineWidth: 1.5)
                for t in [phrase.start, phrase.end] where t >= origin && t <= origin + visible {
                    let pos = x(t, width)
                    ctx.fill(
                        Path(
                            roundedRect: CGRect(x: pos - 3.5, y: rect.minY - 1, width: 7, height: rect.height + 2),
                            cornerRadius: 3), with: .color(color))
                    line(.init(x: pos, y: rect.midY - 6), .init(x: pos, y: rect.midY + 6), .white, 1.4)
                }
            }
        }
        let cursor = x(player.at, width)
        if cursor >= 0 && cursor <= width {
            line(.init(x: cursor, y: 22), .init(x: cursor, y: size.height), .accentColor, 1.5)
            var p = Path()
            p.move(to: CGPoint(x: cursor - 6, y: 20))
            p.addLine(to: CGPoint(x: cursor + 6, y: 20))
            p.addLine(to: CGPoint(x: cursor, y: 31))
            p.closeSubpath()
            ctx.fill(p, with: .color(.accentColor))
        }
    }
    private func drag(_ event: DragGesture.Value, width: CGFloat) {
        guard width > 0 else { return }
        if gesture == nil {
            resume = player.playing
            player.pause()
            let first = event.startLocation
            let modifiers = NSApp.currentEvent?.modifierFlags ?? NSEvent.modifierFlags
            if first.y >= header, transcript.phrases.count > 1,
                selection != nil || !modifiers.intersection([.shift, .command]).isEmpty
            {
                resume = false
                focus = .cursor
                let startTime = origin + first.x / width * visible
                let lane = Int((first.y - header) / row)
                if let i = transcript.index(at: startTime), transcript.phrases[i].speaker == lane {
                    gesture = .picking(i, last: i)
                    pick(.click(i, modifiers: modifiers))
                } else {
                    gesture = .picking(nil, last: nil)
                }
                return
            }
            if let i = selected, transcript.phrases.indices.contains(i) {
                let p = transcript.phrases[i]
                let a = abs(x(p.start, width) - first.x)
                let b = abs(x(p.end, width) - first.x)
                if first.y >= header && Int((first.y - header) / row) == p.speaker && min(a, b) < 9 {
                    gesture = .edge(i, a <= b)
                    focus = a <= b ? .start : .end
                }
            }
            if gesture == nil {
                gesture = .seek
                focus = .cursor
            }
        }
        let time = max(0, min(player.duration, origin + event.location.x / width * visible))
        switch gesture {
        case .picking(let start, let last):
            if let start, let end = transcript.index(at: time), last != end {
                gesture = .picking(start, last: end)
                pick(.drag(start, end))
            }
        case .edge(let i, let start):
            var copy = transcript
            copy.move(i, start: start, to: time, duration: player.duration)
            draft = copy
            player.seek(start ? copy.phrases[i].start : max(0, copy.phrases[i].end - 0.005))
        case .seek:
            player.follows = true
            if let i = transcript.index(at: time), selected != i { select(i) }
            player.seek(time)
        case nil: break
        }
    }
}
