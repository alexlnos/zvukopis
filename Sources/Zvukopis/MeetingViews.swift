import SwiftUI
import UniformTypeIdentifiers
import ZvukCore

struct MeetingSetup: View {
    @EnvironmentObject private var studio: Studio
    @ObservedObject var recorder: MeetingRecorder
    @State private var plan = MeetingOptions()
    @State private var windows = [MeetingWindow]()
    @State private var loading = false
    @State private var windowIssue: String?
    @State private var needsAccess = false
    @AppStorage("meeting.transcribe") private var transcribe = true
    @AppStorage("meeting.voices") private var voices = true
    private var busy: Bool { recorder.state != .idle || loading }
    private var screens: [(id: CGDirectDisplayID, name: String)] {
        #if DEBUG
            if Capture.target != nil { return [(CGMainDisplayID(), "Встроенный дисплей")] }
        #endif
        return NSScreen.screens.enumerated().compactMap { index, screen in
            guard let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID
            else { return nil }
            return (id, "\(index + 1). \(screen.localizedName)")
        }
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 13) {
            Picker("Источник", selection: $plan.source) {
                ForEach(MeetingSource.allCases, id: \.self) { type in
                    Text(type.rawValue).tag(type)
                }
            }.labelsHidden().pickerStyle(.segmented)
            sourcePicker
            Text(hint).font(.callout).foregroundStyle(Color.detailInk).fixedSize(horizontal: false, vertical: true)
            Divider()
            HStack(spacing: 26) {
                Toggle(isOn: $plan.systemSound) { Label("Системный звук", systemImage: "speaker.wave.2") }
                Toggle(isOn: $plan.microphone) { Label("Микрофон", systemImage: "mic") }
            }.toggleStyle(.switch)
            if !plan.hasSound {
                Text(
                    plan.source == .audio
                        ? "Включите хотя бы один источник звука."
                        : "Видео сохранится без звука. Для расшифровки включите микрофон или системный звук."
                )
                .font(.callout).foregroundStyle(Color.errorInk).fixedSize(horizontal: false, vertical: true)
            }
            Divider()
            Grid(alignment: .leading, horizontalSpacing: 18, verticalSpacing: 12) {
                GridRow {
                    Text("Название")
                    TextField(MeetingRecorder.defaultTitle(), text: $plan.title).textFieldStyle(.roundedBorder)
                }
                GridRow {
                    Text("Проект")
                    ProjectPicker(selection: $plan.projectID).labelsHidden()
                }
            }
            Toggle("Показывать панель поверх окон", isOn: $recorder.overlay)
                .help("Панель можно скрыть или вернуть через значок в строке меню.")
            if let model = studio.library.selectedModel, studio.speech.contains(model) {
                Toggle("Расшифровать после остановки · \(model.title)", isOn: $transcribe)
                    .disabled(!plan.hasSound)
                if transcribe && studio.installed.contains(.voices) && plan.hasSound {
                    Toggle("Разделить по спикерам", isOn: $voices).padding(.leading, 20)
                }
            } else {
                Text("Запись сохранится без расшифровки. Модель речи можно установить позже.")
                    .font(.callout).foregroundStyle(Color.detailInk)
            }
            if let message = windowIssue ?? recorder.problem {
                Label(message, systemImage: "exclamationmark.triangle").foregroundStyle(Color.errorInk)
                    .fixedSize(horizontal: false, vertical: true)
                if let access = needsAccess ? MeetingAccess.screen : recorder.access {
                    Button("Открыть настройки доступа…") { access.openSettings() }.buttonStyle(.link)
                }
            }
            Divider()
            Text("Предупредите участников о записи. Встреча сохранится в медиатеке на этом Mac.")
                .font(.callout).foregroundStyle(Color.detailInk).fixedSize(horizontal: false, vertical: true)
            HStack {
                if busy {
                    ProgressView().controlSize(.small)
                    Text(loading ? "Ищем окна…" : "Подготовка…")
                }
                Spacer()
                Button("Отмена") { studio.sheet = nil }
                Button {
                    var options = plan
                    if options.source != .window { options.window = nil }
                    options.transcribe = transcribe && !studio.speech.isEmpty && options.hasSound
                    options.voices = options.transcribe && voices && studio.installed.contains(.voices)
                    Task { await recorder.start(options) }
                } label: {
                    Label("Начать запись", systemImage: "record.circle")
                }.buttonStyle(.borderedProminent).disabled(!plan.valid)
            }
        }.disabled(busy).padding(22)
            .panelTitle("Записать встречу") { if !busy { studio.sheet = nil } }
            .interactiveDismissDisabled(busy)
            .onAppear {
                plan.projectID = studio.selectedProject
                recorder.clearProblem()
            }
            .onChange(of: plan.source) { _, _ in
                recorder.clearProblem()
                windowIssue = nil
                needsAccess = false
            }
            #if DEBUG
                .onReceive(Capture.setupMeeting) { value in
                    guard Capture.target != nil else { return }
                    windows = value.window.map { [$0] } ?? []
                    plan = value
                }
            #endif
    }
    private var hint: String {
        switch plan.source {
        case .display:
            "Весь выбранный экран, до 1080p и 30 кадров/с. Окна Звукописи и панель управления в видео не попадут."
        case .window:
            "В видео попадёт только выбранное окно. Звук может включать другие вкладки того же приложения."
        case .audio:
            plan.systemSound
                ? "Сохраним звук без видео. Для системного звука понадобится разрешение macOS на захват экрана и звука."
                : "Сохраним голос с микрофона. Доступ к экрану не требуется."
        }
    }
    @ViewBuilder private var sourcePicker: some View {
        switch plan.source {
        case .display:
            Picker("Монитор", selection: $plan.displayID) {
                ForEach(screens, id: \.id) { display in Text(display.name).tag(display.id) }
            }
        case .window:
            HStack {
                if !windows.isEmpty {
                    Picker(
                        "Окно",
                        selection: Binding(
                            get: { plan.window?.id },
                            set: { id in
                                plan.window = windows.first { $0.id == id }
                            })
                    ) {
                        Text("Выберите окно встречи").tag(CGWindowID?.none)
                        ForEach(windows) { window in Text(window.label).lineLimit(1).tag(Optional(window.id)) }
                    }.help(plan.window?.label ?? "")
                }
                Button(windows.isEmpty ? "Показать доступные окна…" : "Обновить") { loadWindows() }
            }
        case .audio: EmptyView()
        }
    }
    private func loadWindows() {
        guard !loading else { return }
        #if DEBUG
            if Capture.target != nil { return }
        #endif
        loading = true
        recorder.clearProblem()
        windowIssue = nil
        needsAccess = false
        plan.window = nil
        Task {
            defer { loading = false }
            do {
                windows = try await MeetingAccess.windows()
                if windows.isEmpty { windowIssue = "Нет доступных окон. Откройте окно встречи и повторите." }
            } catch {
                windows = []
                needsAccess = error is MeetingAccess
                windowIssue = (error as? MeetingAccess)?.errorDescription ?? "Проверьте доступ к записи экрана."
            }
        }
    }
}

struct MeetingButton: View {
    @EnvironmentObject private var studio: Studio
    @ObservedObject var recorder: MeetingRecorder
    var compact = false
    var body: some View {
        Button {
            if recorder.state == .idle { studio.sheet = .meeting } else { studio.sheet = .meetingControls }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: recorder.state == .paused ? "pause.circle.fill" : "record.circle")
                    .foregroundStyle(recorder.state == .paused ? Color.orange : Color.red)
                if recorder.state.live {
                    MeetingTime(meter: recorder.meter)
                } else {
                    Text(compact && recorder.state == .idle ? "Записать" : recorder.state.label).lineLimit(1)
                }
            }.frame(maxWidth: compact ? nil : .infinity)
        }.disabled(recorder.state == .starting || recorder.state == .saving)
            .help(recorder.state.live ? "Управление записью" : "Записать встречу…")
    }
}

struct MeetingTime: View {
    @ObservedObject var meter: MeetingMeter
    var body: some View {
        Text(clock(Double(meter.elapsed))).monospacedDigit()
            .accessibilityLabel("Прошло \(clock(Double(meter.elapsed)))")
    }
}

struct MeetingLevels: View {
    @ObservedObject var meter: MeetingMeter
    let paused: Bool
    var body: some View {
        Canvas { context, size in
            let space = size.width / CGFloat(meter.peaks.count)
            for (i, peak) in meter.peaks.enumerated() {
                let height = paused ? 2 : max(2, CGFloat(peak) * size.height)
                let rect = CGRect(
                    x: CGFloat(i) * space, y: (size.height - height) / 2,
                    width: max(1, space * 0.62), height: height)
                context.fill(Path(roundedRect: rect, cornerRadius: 1), with: .foreground)
            }
        }.accessibilityHidden(true)
    }
}

struct MeetingControls: View {
    @ObservedObject var recorder: MeetingRecorder
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 8) {
                Image(systemName: recorder.state == .paused ? "pause.fill" : "circle.fill")
                    .font(.caption).foregroundStyle(recorder.state == .paused ? Color.orange : Color.red)
                Text(recorder.state.label).font(.headline)
                Spacer()
                MeetingTime(meter: recorder.meter).font(.title3.weight(.medium))
            }
            HStack {
                Text(recorder.options.source.rawValue)
                Text("·")
                Text(recorder.options.systemSound ? "Звук системы" : "Без звука системы")
                Spacer()
                MeetingLevels(meter: recorder.meter, paused: recorder.state == .paused)
                    .foregroundStyle(Color.actionInk).frame(width: 62, height: 20)
            }.font(.callout).foregroundStyle(Color.detailInk)
            if recorder.state.live {
                HStack(spacing: 10) {
                    Button {
                        recorder.togglePause()
                    } label: {
                        Label(
                            recorder.state == .paused ? "Продолжить" : "Пауза",
                            systemImage: recorder.state == .paused ? "play.fill" : "pause.fill"
                        ).frame(maxWidth: .infinity)
                    }
                    Button {
                        recorder.stop()
                    } label: {
                        Label("Завершить", systemImage: "stop.fill").frame(maxWidth: .infinity)
                    }.buttonStyle(.borderedProminent).tint(.red)
                }.controlSize(.large)
                Divider()
                Toggle(isOn: Binding(get: { recorder.microphone }, set: { _ in recorder.toggleMic() })) {
                    Label("Микрофон", systemImage: recorder.microphone ? "mic" : "mic.slash")
                        .frame(maxWidth: .infinity, alignment: .leading)
                }.toggleStyle(.switch).disabled(recorder.micBusy)
            } else {
                ProgressView().controlSize(.small)
            }
            Toggle(isOn: $recorder.overlay) {
                Label("Панель поверх окон", systemImage: "rectangle.on.rectangle")
                    .frame(maxWidth: .infinity, alignment: .leading)
            }.toggleStyle(.switch)
        }
    }
}

struct MeetingIssue: View {
    @ObservedObject var recorder: MeetingRecorder
    var body: some View {
        if let message = recorder.problem {
            VStack(alignment: .leading, spacing: 8) {
                Text(message).font(.callout).fixedSize(horizontal: false, vertical: true).foregroundStyle(
                    Color.errorInk)
                if let access = recorder.access { Button("Открыть настройки доступа…") { access.openSettings() } }
                if let file = recorder.recoveryFile {
                    Button("Показать файл в Finder") { NSWorkspace.shared.activateFileViewerSelecting([file]) }
                }
            }
        }
    }
}

struct MeetingControlSheet: View {
    @EnvironmentObject private var studio: Studio
    @ObservedObject var recorder: MeetingRecorder
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            MeetingControls(recorder: recorder)
            MeetingIssue(recorder: recorder)
            Divider()
            Text("Управлять записью можно из строки меню macOS, даже если окно закрыто.")
                .font(.callout).foregroundStyle(Color.detailInk).fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button("Скрыть") { studio.sheet = nil }.keyboardShortcut(.defaultAction)
            }
        }.padding(22).panelTitle("Запись встречи") { studio.sheet = nil }
            .onChange(of: recorder.state) { _, value in
                if value == .idle, case .meetingControls = studio.sheet { studio.sheet = nil }
            }
    }
}

struct MeetingFileSheet: View {
    @EnvironmentObject private var studio: Studio
    let record: Recording
    @State private var copying = false
    @State private var message: String?
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if let file = studio.storage.copy(record), let item = record.media {
                Text(record.title).font(.headline).lineLimit(2)
                if item.video {
                    CopyPlayer(url: file).frame(height: 236).clipShape(RoundedRectangle(cornerRadius: 8))
                } else {
                    CopyPlayer(url: file).frame(height: 72)
                }
                Text([item.formatLabel, clock(item.duration), bytes(item.copy.size)].joined(separator: " · "))
                    .monospacedDigit().foregroundStyle(Color.detailInk)
                Text(
                    "Встреча записана в Звукописи. Чтобы сохранить отдельный экземпляр, скопируйте MP4 в другую папку."
                )
                .fixedSize(horizontal: false, vertical: true)
                if let message { Text(message).foregroundStyle(Color.errorInk) }
                HStack {
                    Button("Показать в Finder") { NSWorkspace.shared.activateFileViewerSelecting([file]) }
                    Button("Сохранить MP4…") { save(file) }.disabled(copying)
                    if copying { ProgressView().controlSize(.small) }
                    Spacer()
                    Button("Готово") { studio.sheet = nil }.keyboardShortcut(.defaultAction).disabled(copying)
                }
            }
        }.padding(22).panelTitle("Файл встречи") { if !copying { studio.sheet = nil } }
            .interactiveDismissDisabled(copying)
    }
    private func save(_ file: URL) {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.mpeg4Movie]
        panel.nameFieldStringValue = record.title.replacingOccurrences(of: "/", with: "-") + ".mp4"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let root = studio.storage.root.resolvingSymlinksInPath().standardizedFileURL.path + "/"
        guard !url.resolvingSymlinksInPath().standardizedFileURL.path.hasPrefix(root) else {
            message = "Выберите папку вне медиатеки Звукописи."
            return
        }
        copying = true
        message = nil
        Task {
            defer { copying = false }
            do {
                try await Task.detached {
                    let fm = FileManager.default
                    let temp = url.deletingLastPathComponent().appending(path: ".\(UUID().uuidString).mp4")
                    try fm.copyItem(at: file, to: temp)
                    defer { try? fm.removeItem(at: temp) }
                    if fm.fileExists(atPath: url.path) {
                        _ = try fm.replaceItemAt(url, withItemAt: temp)
                    } else {
                        try fm.moveItem(at: temp, to: url)
                    }
                }.value
                NSWorkspace.shared.activateFileViewerSelecting([url])
            } catch { message = AppFailure.message(error, during: .export) }
        }
    }
}

struct MeetingMenu: View {
    @ObservedObject var recorder: MeetingRecorder
    let show: () -> Void
    let start: () -> Void
    let openLast: (() -> Void)?
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if recorder.state == .idle {
                Text("Звукопись").font(.title3.weight(.semibold))
                Button(action: start) {
                    Label("Записать встречу…", systemImage: "record.circle").frame(maxWidth: .infinity)
                }.controlSize(.large).buttonStyle(.borderedProminent)
                Toggle(isOn: $recorder.overlay) {
                    Text("Панель поверх окон").frame(maxWidth: .infinity, alignment: .leading)
                }.toggleStyle(.switch)
                if let openLast {
                    Button("Открыть последнюю запись", action: openLast).buttonStyle(.link)
                }
            } else {
                MeetingControls(recorder: recorder)
            }
            MeetingIssue(recorder: recorder)
            Divider()
            HStack {
                Button("Открыть Звукопись", action: show).buttonStyle(.plain)
                Spacer()
                Button("Выйти") { NSApp.terminate(nil) }.buttonStyle(.plain).foregroundStyle(Color.detailInk)
            }
        }.padding(18).frame(width: 336).fixedSize(horizontal: false, vertical: true)
    }
}

private struct DragSurface: NSViewRepresentable {
    final class Handle: NSView {
        override var acceptsFirstResponder: Bool { false }
        override func mouseDown(with event: NSEvent) { window?.performDrag(with: event) }
        override func resetCursorRects() { addCursorRect(bounds, cursor: .openHand) }
    }
    func makeNSView(context: Context) -> Handle { Handle() }
    func updateNSView(_ nsView: Handle, context: Context) {}
}

struct MeetingOverlay: View {
    @ObservedObject var recorder: MeetingRecorder
    private var paused: Bool { recorder.state == .paused }
    var body: some View {
        HStack(spacing: 6) {
            HStack(spacing: 10) {
                Image(systemName: paused ? "pause.fill" : "circle.fill")
                    .font(.system(size: 11)).foregroundStyle(paused ? Color.orange : Color.red)
                MeetingTime(meter: recorder.meter).font(.system(size: 15, weight: .semibold))
                    .frame(width: 76).lineLimit(1).minimumScaleFactor(0.8)
                MeetingLevels(meter: recorder.meter, paused: paused).foregroundStyle(
                    paused ? Color.orange : Color.mint
                )
                .frame(width: 54, height: 23)
            }.padding(.horizontal, 6).frame(height: 36).overlay { DragSurface().help("Перетащить панель") }
            Divider().frame(height: 23).overlay(Color.white.opacity(0.24)).padding(.horizontal, 3)
            command(
                recorder.microphone ? "mic.fill" : "mic.slash.fill",
                recorder.microphone ? "Выключить микрофон" : "Включить микрофон"
            ) {
                recorder.toggleMic()
            }.foregroundStyle(recorder.microphone ? .white : .orange).disabled(recorder.micBusy)
            command(paused ? "play.fill" : "pause.fill", paused ? "Продолжить запись" : "Пауза") {
                recorder.togglePause()
            }
            Button {
                recorder.stop()
            } label: {
                Image(systemName: "stop.fill").font(.system(size: 13, weight: .semibold))
                    .frame(width: 30, height: 30).background(
                        Color(red: 0.82, green: 0.16, blue: 0.20), in: Circle())
            }.help("Завершить и сохранить").accessibilityLabel("Завершить и сохранить")
            command("chevron.down", "Скрыть панель. Вернуть можно в строке меню") { recorder.overlay = false }
                .foregroundStyle(.white.opacity(0.82))
        }.buttonStyle(.plain).foregroundStyle(.white)
            .padding(.horizontal, 10).frame(height: 52).background(
                Color(red: 0.105, green: 0.12, blue: 0.15), in: RoundedRectangle(cornerRadius: 15))
    }
    private func command(_ symbol: String, _ label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 15, weight: .medium)).frame(width: 30, height: 34)
                .contentShape(Rectangle())
        }.help(label).accessibilityLabel(label)
    }
}
