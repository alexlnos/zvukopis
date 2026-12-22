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
            let rect = CGRect(origin: .zero, size: size).insetBy(dx: 20, dy: size.height * 0.17)
            drawSignal(
                &ctx, wave, rect: rect, start: 0, end: Double(wave.count) / 50, color: .secondary.opacity(0.52),
                strideSize: 4)
            ctx.clip(to: Path(CGRect(x: 0, y: 0, width: rect.minX + rect.width * progress, height: size.height)))
            drawSignal(
                &ctx, wave, rect: rect, start: 0, end: Double(wave.count) / 50, color: .accentColor, strideSize: 4)
        }.aspectRatio(16 / 8, contentMode: .fit).background(Color.accentColor.opacity(0.07))
    }
}

struct TimelinePanel: View {
    @ObservedObject var player: Playback
    let wave: Data
    let transcript: Transcript
    let selected: Int?
    let canUndo: Bool
    let select: (Int) -> Void
    let commit: (Transcript) -> Void
    let split, merge, undo: () -> Void
    let renameSpeaker, mergeSpeaker: (Int) -> Void
    @State private var zoom: Double = 0
    @State private var offset: Double = 0
    @State private var draft: Transcript?
    @State private var gesture: DragMode?
    @State private var resume = false
    @FocusState private var focus: FocusTarget?
    private enum FocusTarget: Hashable { case cursor, start, end }
    private let row: CGFloat = 55
    private let header: CGFloat = 33
    private enum DragMode {
        case seek
        case edge(Int, Bool)
    }
    private var lanes: Int { max(1, transcript.names.count) }
    private var visible: Double { max(0.01, min(player.duration, player.duration / pow(2, zoom))) }
    private var maxZoom: Double { max(0.1, log2(max(1, player.duration / 3))) }
    private var rangeEnd: Double { max(0, player.duration - visible) }
    private var origin: Double { min(offset, rangeEnd) }
    private var content: Transcript { draft ?? transcript }
    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 16) {
                Text("Таймлайн").font(.headline)
                Divider().frame(height: 18)
                Button(action: split) { Label("Разделить", systemImage: "scissors") }
                    .disabled(transcript.phrases.isEmpty)
                Button(action: merge) {
                    Label("Объединить реплики", systemImage: "arrow.right.and.line.vertical.and.arrow.left")
                }
                .disabled(selected == nil || (selected ?? 0) + 1 >= transcript.phrases.count)
                Button(action: undo) { Image(systemName: "arrow.uturn.backward") }.disabled(!canUndo)
                    .keyboardShortcut("z").help("Отменить правку")
                if draft != nil || focus == .start || focus == .end {
                    Text(clock(boundaryTime, milliseconds: true)).monospacedDigit().foregroundStyle(
                        Color.actionInk)
                }
                Spacer()
                Button {
                    zoom = max(0, zoom - 0.5)
                } label: {
                    Image(systemName: "minus.magnifyingglass")
                }
                Slider(value: $zoom, in: 0...maxZoom).frame(width: 117).accessibilityLabel("Масштаб")
                Button {
                    zoom = min(maxZoom, zoom + 0.5)
                } label: {
                    Image(systemName: "plus.magnifyingglass")
                }
            }.buttonStyle(.plain).padding(.horizontal, 22).frame(height: 47)
            Divider()
            ScrollView(.vertical) {
                HStack(spacing: 0) {
                    VStack(spacing: 0) {
                        Color.clear.frame(height: header)
                        ForEach(0..<lanes, id: \.self) { i in
                            HStack(spacing: 9) {
                                Circle().fill(transcript.isUnassigned(i) ? Color.secondary : palette(i)).frame(
                                    width: 9, height: 9)
                                Text(transcript.names.isEmpty ? "Речь" : transcript.label(i)).lineLimit(1)
                                Spacer()
                            }.padding(.horizontal, 15).frame(height: row).overlay(alignment: .top) { Divider() }
                                .contentShape(Rectangle())
                                .contextMenu {
                                    if !transcript.names.isEmpty {
                                        Button("Изменить имя…") { renameSpeaker(i) }
                                        if transcript.names.count > 1 {
                                            Button("Объединить спикеров…") { mergeSpeaker(i) }
                                        }
                                    }
                                }
                        }
                    }.frame(width: 145)
                    Divider()
                    GeometryReader { geo in
                        Canvas { context, size in draw(&context, size: size) }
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
                            .accessibilityLabel("Позиция воспроизведения")
                            .accessibilityValue(clock(player.at))
                            .accessibilityAdjustableAction { direction in
                                seekBy(direction == .increment ? 5 : -5)
                            }
                            .help(
                                "Стрелки ← и → перематывают запись на 5 секунд. Tab переводит фокус на границы реплики."
                            )
                            .overlay {
                                if let i = selected, content.phrases.indices.contains(i) {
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
            if rangeEnd > 0.001 {
                Slider(value: Binding(get: { origin }, set: { offset = $0 }), in: 0...rangeEnd)
                    .padding(.horizontal, 20).controlSize(.mini).accessibilityLabel("Начало видимой части записи")
            }
        }.padding(.bottom, 8).background(Color(nsColor: .windowBackgroundColor))
            .onChange(of: zoom) { _, _ in offset = max(0, min(rangeEnd, player.at - visible * 0.4)) }
            .onChange(of: player.at) { _, t in
                if gesture == nil && (t > origin + visible || t < origin) {
                    offset = max(0, min(rangeEnd, t - visible * 0.25))
                }
            }
            .onAppear {
                if player.duration > 90 { zoom = log2(player.duration / 60) }
            }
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
                .accessibilityLabel(start ? "Начало реплики" : "Конец реплики")
                .accessibilityValue(clock(time, milliseconds: true))
                .accessibilityAdjustableAction { direction in
                    nudge(i, start: start, by: direction == .increment ? 0.05 : -0.05)
                }
                .help("Перетащите или сдвиньте стрелками с шагом 50 мс")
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
            ctx.fill(path, with: .color(color.opacity(i == selected ? 0.24 : 0.13)))
            drawSignal(&ctx, wave, rect: rect, start: a, end: b, color: color)
            if i == selected {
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
