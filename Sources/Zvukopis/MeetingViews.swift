import AVFoundation
import ScreenCaptureKit
import SwiftUI
import UniformTypeIdentifiers
import ZvukCore

struct MeetingSetup: View {
    @EnvironmentObject private var studio: Studio
    @ObservedObject var recorder: MeetingRecorder
    @State private var plan = MeetingOptions()
    @State private var compact = false
    @State private var visible = false
    @State private var starting = false
    @State private var requesting = false
    @State private var screenAccess = false
    @State private var microphoneAccess = false
    @State private var screen = PreviewChannel()
    @State private var microphone = PreviewChannel()
    @State private var windows = [MeetingWindow]()
    @State private var content: SCShareableContent?
    @State private var reload = 0
    @State private var loading = false
    @State private var windowIssue: String?
    @State private var denied: MeetingAccess?
    @AppStorage("meeting.transcribe") private var transcribe = true
    @AppStorage("meeting.voices") private var voices = true
    private var busy: Bool { recorder.state != .idle || starting || requesting }
    private var inputs: PreviewInputs {
        PreviewInputs(
            plan, compact: compact || !visible || starting || recorder.state != .idle,
            screenAccess: screenAccess, microphoneAccess: microphoneAccess)
    }
    private var windowRequest: Int? {
        visible && !starting && plan.source == .window && screenAccess ? reload : nil
    }
    private var speech: SpeechModel? {
        if let selected = studio.library.selectedModel, studio.speech.contains(selected) { return selected }
        return studio.speech.first
    }
    private var blocked: Bool {
        !plan.valid || (plan.source == .window && loading) || (!compact && plan.source != .audio && !screenAccess)
    }
    private var testing: Bool {
        #if DEBUG
            if Capture.target != nil { return true }
        #endif
        return false
    }
    private var screens: [(id: CGDirectDisplayID, name: String)] {
        #if DEBUG
            if Capture.target != nil { return [(CGMainDisplayID(), localized("Встроенный дисплей"))] }
        #endif
        return NSScreen.screens.enumerated().compactMap { index, screen in
            guard let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID
            else { return nil }
            return (
                id, NSScreen.screens.count == 1 ? screen.localizedName : "\(index + 1). \(screen.localizedName)"
            )
        }
    }
    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 5) {
                Text(localized("Запись встречи")).font(.system(size: 22, weight: .semibold))
                Spacer()
                IconButton(
                    compact ? localized("Показать предпросмотр") : localized("Скрыть предпросмотр"),
                    compact ? "sidebar.left" : "rectangle.lefthalf.inset.filled"
                ) { compact.toggle() }
                IconButton(localized("Закрыть"), "xmark", action: close).keyboardShortcut(.cancelAction)
            }.padding(.leading, 28).padding(.trailing, 20).frame(height: 64)
            let layout =
                compact
                ? AnyLayout(VStackLayout(spacing: 15)) : AnyLayout(HStackLayout(alignment: .top, spacing: 30))
            layout {
                sourceColumn.frame(width: compact ? 502 : 437)
                settings.frame(width: compact ? 502 : 343)
            }.padding(.horizontal, 28).padding(.bottom, 20)
            Divider()
            footer
        }
        .frame(width: compact ? 558 : 866).background(Color.paper).font(.system(size: 14))
        .disabled(busy)
        .interactiveDismissDisabled(busy)
        .onAppear {
            visible = true
            plan.projectID = studio.selectedProject
            recorder.clearProblem()
            checkAccess()
        }
        .onDisappear {
            visible = false
            stopPreview()
            content = nil
            windows = []
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            if visible && !busy { checkAccess() }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didHideNotification)) { _ in
            stopPreview()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didUnhideNotification)) { _ in
            if visible && !busy {
                checkAccess()
                preview(inputs)
            }
        }
        .onChange(of: plan.source) { _, _ in
            recorder.clearProblem()
            windowIssue = nil
            if plan.source != .window {
                plan.window = nil
                content = nil
                windows = []
            }
        }
        .onChange(of: plan.microphone) { _, enabled in
            if !enabled && recorder.access == .microphone { recorder.clearProblem() }
        }
        .onChange(of: plan.systemSound) { _, _ in
            if !plan.needsScreen && recorder.access == .screen { recorder.clearProblem() }
        }
        .onChange(of: inputs, initial: true) { _, selection in preview(selection) }
        .task(id: windowRequest) { await loadWindows() }
        #if DEBUG
            .onReceive(Capture.setupMeeting) { value in
                guard Capture.target != nil else { return }
                windows = value.source == .window ? Capture.meetingWindows : []
                plan = value
            }
            .onReceive(Capture.compactMeeting) { if testing { compact = $0 } }
            .onReceive(Capture.accessMeeting) {
                if testing {
                    screenAccess = $0
                    microphoneAccess = $0
                }
            }
        #endif
    }
    private var sourceColumn: some View {
        VStack(alignment: .leading, spacing: 0) {
            MeetingModes(source: $plan.source)
            if !compact {
                MeetingFrame(
                    plan: $plan, screen: screen, microphone: microphone, windows: windows, content: content,
                    loading: loading, windowIssue: windowIssue, screenAccess: screenAccess,
                    screenDenied: denied == .screen,
                    permission: { request(.screen) }, refresh: refresh
                )
                .frame(width: 437, height: 246).clipShape(RoundedRectangle(cornerRadius: 13))
                .padding(.top, 14)
            }
            HStack(spacing: 5) {
                sourcePicker
                Spacer(minLength: 3)
                Text(plan.source == .audio ? "MP4 · AAC" : localized("MP4 · до 1080p"))
                    .font(.system(size: 12)).foregroundStyle(Color.detailInk).fixedSize()
            }.frame(height: 34).padding(.top, 8)
            Text(compact && plan.source == .window ? windowIssue ?? hint : hint)
                .font(.system(size: 13)).foregroundStyle(Color.detailInk)
                .frame(maxWidth: .infinity, minHeight: compact ? 18 : 36, alignment: .topLeading)
                .fixedSize(horizontal: false, vertical: true).padding(.bottom, 10)
            option(localized("Панель поверх окон"), "rectangle.on.rectangle", $recorder.overlay)
                .background(Color.rail, in: RoundedRectangle(cornerRadius: 12))
                .help(localized("Панель можно скрыть или вернуть через значок в строке меню."))
        }
    }

    private var settings: some View {
        VStack(alignment: .leading, spacing: compact ? 15 : 0) {
            let details = compact ? AnyLayout(HStackLayout(spacing: 14)) : AnyLayout(VStackLayout(spacing: 14))
            details {
                VStack(alignment: .leading, spacing: 6) {
                    Text(localized("Название")).fontWeight(.semibold)
                    TextField(
                        localized("Название"), text: $plan.title, prompt: Text(MeetingRecorder.defaultTitle())
                    )
                    .textFieldStyle(.plain).padding(.horizontal, 12).frame(height: 37)
                    .overlay(RoundedRectangle(cornerRadius: 9).stroke(Color.hairline))
                }
                VStack(alignment: .leading, spacing: 6) {
                    Text(localized("Проект")).fontWeight(.semibold)
                    project
                }.frame(width: compact ? 218 : 343)
            }
            if !compact { Spacer(minLength: 18) }
            VStack(alignment: .leading, spacing: 8) {
                Text(localized("Звук")).fontWeight(.semibold)
                pair {
                    option(
                        localized("Микрофон"), "mic", $plan.microphone, channel: microphone, access: .microphone)
                } second: {
                    option(
                        localized("Системный звук"), "speaker.wave.2", $plan.systemSound, channel: screen,
                        access: .screen)
                }
            }
            if !compact { Spacer(minLength: 18) }
            VStack(alignment: .leading, spacing: 8) {
                Text(localized("После записи")).fontWeight(.semibold)
                if let speech {
                    pair {
                        option(
                            localized("Расшифровать"), "captions.bubble", $transcribe, detail: speech.title,
                            enabled: plan.hasSound
                        )
                        .help(localized("Расшифровать после остановки · \(speech.title)"))
                    } second: {
                        option(
                            localized("Разделить по спикерам"), "person.2", $voices,
                            enabled: plan.hasSound && transcribe && studio.installed.contains(.voices)
                        )
                        .help(
                            studio.installed.contains(.voices)
                                ? localized("Разделить по спикерам")
                                : localized("В разделе «Модели» установите «Разделение по спикерам»."))
                    }
                } else {
                    Text(localized("Запись сохранится без расшифровки. Модель речи можно установить позже."))
                        .foregroundStyle(Color.detailInk).fixedSize(horizontal: false, vertical: true)
                        .padding(14).frame(maxWidth: .infinity, minHeight: compact ? 50 : 94, alignment: .leading)
                        .background(Color.rail, in: RoundedRectangle(cornerRadius: 12))
                }
            }
        }.frame(height: compact ? nil : 432)
    }
    private var project: some View {
        let selected = studio.library.projects.first { $0.id == plan.projectID }
        return Menu {
            Picker(localized("Проект"), selection: $plan.projectID) {
                Text(localized("Без проекта")).tag(UUID?.none)
                ForEach(studio.library.projects) { project in Text(project.name).tag(Optional(project.id)) }
            }.pickerStyle(.inline)
        } label: {
            HStack(spacing: 9) {
                Image(systemName: "folder").foregroundStyle(selected.map { palette($0.color) } ?? Color.detailInk)
                Text(selected?.name ?? localized("Без проекта")).lineLimit(1)
                Spacer(minLength: 0)
                Image(systemName: "chevron.up.chevron.down").font(.caption).foregroundStyle(Color.detailInk)
            }.padding(.horizontal, 12).frame(height: 37).contentShape(Rectangle())
        }.buttonStyle(.plain).menuIndicator(.hidden)
            .overlay(RoundedRectangle(cornerRadius: 9).stroke(Color.hairline))
            .accessibilityLabel(localized("Проект")).accessibilityValue(selected?.name ?? localized("Без проекта"))
    }
    private func pair<A: View, B: View>(@ViewBuilder first: () -> A, @ViewBuilder second: () -> B) -> some View {
        let layout = compact ? AnyLayout(HStackLayout(spacing: 0)) : AnyLayout(VStackLayout(spacing: 0))
        return layout {
            first()
            if compact { Divider().frame(height: 29) } else { Divider().padding(.leading, 41) }
            second()
        }.background(Color.rail, in: RoundedRectangle(cornerRadius: 12))
    }
    private func option(
        _ title: String, _ symbol: String, _ binding: Binding<Bool>, channel: PreviewChannel? = nil,
        access: MeetingAccess? = nil, detail: String? = nil, enabled: Bool = true
    ) -> some View {
        HStack(spacing: compact ? 7 : 10) {
            Image(systemName: symbol).frame(width: 18).foregroundStyle(Color.detailInk)
            Text(title).font(.system(size: compact ? 13 : 14)).lineLimit(1).minimumScaleFactor(0.92)
                .foregroundStyle(enabled ? Color.primary : Color.detailInk)
            Spacer(minLength: 0)
            if let detail, !compact {
                Text(detail).font(.system(size: 12)).foregroundStyle(Color.detailInk).lineLimit(1)
            }
            if let channel, let access, !compact {
                if binding.wrappedValue && !(access == .screen ? screenAccess : microphoneAccess) {
                    Button(denied == access ? localized("Настройки…") : localized("Доступ…")) {
                        request(access)
                    }.buttonStyle(.link).font(.callout)
                        .accessibilityLabel(localized("Настроить доступ: \(title)"))
                } else if let error = channel.error, binding.wrappedValue {
                    IconButton(localized("Повторить…"), "arrow.clockwise", action: refresh).help(error)
                } else {
                    InputMeter(channel: channel, enabled: binding.wrappedValue)
                }
            }
            Toggle(
                title, isOn: Binding(get: { enabled && binding.wrappedValue }, set: { binding.wrappedValue = $0 })
            )
            .toggleStyle(MeetingSwitchStyle()).disabled(!enabled)
        }.padding(.horizontal, compact ? 11 : 13).frame(maxWidth: .infinity, minHeight: 47)
    }
    private var footer: some View {
        HStack(spacing: 12) {
            Group {
                if let message = recorder.problem {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(message).foregroundStyle(Color.errorInk)
                        if let access = recorder.access {
                            Button(localized("Открыть настройки доступа…")) { access.openSettings() }.buttonStyle(
                                .link)
                        }
                    }
                } else if !plan.hasSound {
                    Label(
                        plan.source == .audio
                            ? localized("Включите микрофон или системный звук.")
                            : localized("Видео запишется без звука и расшифровки."), systemImage: "info.circle"
                    )
                    .foregroundStyle(Color.speakerInk(2))
                } else {
                    HStack(spacing: 10) {
                        if !compact {
                            Image(systemName: "checkmark.shield").font(.system(size: 18)).foregroundStyle(
                                Color.detailInk)
                        }
                        VStack(alignment: .leading, spacing: 2) {
                            Text(localized("Запись сохранится на этом Mac")).fontWeight(.medium)
                            Text(localized("Предупредите участников о записи.")).foregroundStyle(Color.detailInk)
                                .font(.system(size: 12))
                        }
                    }
                }
            }.font(.system(size: 13)).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            Button(localized("Отмена"), action: close).buttonStyle(HeaderButtonStyle(primary: false))
            Button(action: start) {
                HStack(spacing: 9) {
                    if starting {
                        ProgressView().controlSize(.small)
                    } else {
                        Circle().fill(Color.red).frame(width: 11, height: 11)
                    }
                    Text(starting ? localized("Подготовка…") : localized("Начать запись"))
                }
            }.buttonStyle(HeaderButtonStyle(primary: true)).disabled(blocked).opacity(blocked ? 0.45 : 1)
        }.padding(.horizontal, compact ? 22 : 28).padding(.vertical, 17)
    }
    private var hint: String {
        switch plan.source {
        case .display:
            localized("Весь экран, кроме окон Звукописи и панели управления.")
        case .window:
            if plan.window == nil {
                localized("Выберите окно, которое попадёт в запись.")
            } else if plan.systemSound {
                localized("В кадре только это окно. Может быть слышен звук из других вкладок приложения.")
            } else {
                localized("В кадре будет только выбранное окно.")
            }
        case .audio:
            if plan.systemSound && screenAccess {
                localized("Звук сохранится в медиатеке. Видео не записывается.")
            } else if plan.systemSound {
                localized("Для системного звука разрешите запись экрана и звука в настройках macOS.")
            } else if plan.microphone {
                localized("Запишется только звук с микрофона. Доступ к экрану не нужен.")
            } else {
                localized("Звуковая дорожка сохранится в медиатеке без видео.")
            }
        }
    }
    @ViewBuilder private var sourcePicker: some View {
        switch plan.source {
        case .display:
            Menu {
                Picker(localized("Монитор"), selection: $plan.displayID) {
                    ForEach(screens, id: \.id) { display in Text(display.name).tag(display.id) }
                }.pickerStyle(.inline)
            } label: {
                choice(screens.first(where: { $0.id == plan.displayID })?.name ?? localized("Монитор"), "display")
            }.menuIndicator(.hidden).buttonStyle(.plain)
        case .window:
            if !screenAccess {
                Button(localized("Показать доступные окна…")) { request(.screen) }.buttonStyle(.link)
            } else {
                Menu {
                    Button(localized("Выберите окно встречи")) { plan.window = nil }
                    ForEach(windows) { window in
                        Button(window.label) { plan.window = window }
                    }
                } label: {
                    choice(plan.window?.label ?? localized("Выберите окно встречи"), "macwindow")
                }.menuIndicator(.hidden).buttonStyle(.plain).disabled(windows.isEmpty)
                    .help(plan.window?.label ?? localized("Выберите окно встречи"))
                if loading {
                    ProgressView().controlSize(.small)
                } else {
                    IconButton(localized("Обновить список окон"), "arrow.clockwise", action: refresh)
                }
            }
        case .audio: Label(localized("Аудиозапись"), systemImage: "waveform").fontWeight(.semibold)
        }
    }
    private func choice(_ title: String, _ icon: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: icon).foregroundStyle(Color.detailInk)
            Text(title).fontWeight(.semibold).lineLimit(1)
            Image(systemName: "chevron.down").font(.caption)
        }.contentShape(Rectangle())
    }

    private func checkAccess() {
        if testing {
            screenAccess = true
            microphoneAccess = true
            return
        }
        screenAccess = CGPreflightScreenCaptureAccess()
        microphoneAccess = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
        if !screenAccess {
            content = nil
            windows = []
            plan.window = nil
        }
        if denied == .screen && screenAccess || denied == .microphone && microphoneAccess { denied = nil }
        if let access = recorder.access, access == .screen ? screenAccess : microphoneAccess {
            recorder.clearProblem()
        }
    }
    private func request(_ access: MeetingAccess) {
        guard !testing, !busy else { return }
        if denied == access || recorder.access == access {
            access.openSettings()
            return
        }
        requesting = true
        Task {
            defer { requesting = false }
            if access == .screen {
                if !CGRequestScreenCaptureAccess() { denied = .screen }
            } else {
                do { try await MeetingAccess.allowMicrophone() } catch { denied = .microphone }
            }
            guard visible else { return }
            checkAccess()
        }
    }
    private func preview(_ selection: PreviewInputs, retry: Bool = false) {
        #if DEBUG
            if testing {
                Capture.previewMeeting(plan, screen: screen, microphone: microphone)
                return
            }
        #endif
        screen.select(selection.screen, retry: retry)
        microphone.select(selection.microphone, retry: retry && microphone.error != nil)
    }
    private func refresh() {
        checkAccess()
        recorder.clearProblem()
        reload += 1
        preview(inputs, retry: true)
    }
    private func loadWindows() async {
        guard let key = windowRequest, !testing else {
            loading = false
            return
        }
        windowIssue = nil
        loading = true
        defer { if !Task.isCancelled { loading = false } }
        do {
            let snapshot = try await MeetingAccess.content(request: false)
            guard !Task.isCancelled, key == windowRequest else { return }
            let available = MeetingAccess.windows(in: snapshot)
            content = snapshot
            windows = available
            if let selected = plan.window {
                plan.window = available.first { $0.id == selected.id && $0.owner == selected.owner }
            }
            if windows.isEmpty {
                windowIssue = localized("Нет доступных окон. Откройте окно встречи и повторите.")
            }
        } catch {
            guard !Task.isCancelled, key == windowRequest else { return }
            content = nil
            windows = []
            plan.window = nil
            windowIssue = localized("Проверьте доступ к записи экрана.")
            checkAccess()
        }
    }
    @discardableResult private func stopPreview() -> Task<Void, Never> {
        let display = screen.select(nil)
        let mic = microphone.select(nil)
        return Task {
            await display?.value
            await mic?.value
        }
    }
    private func close() {
        guard !busy else { return }
        visible = false
        stopPreview()
        studio.sheet = nil
    }
    private func start() {
        guard !blocked, !busy, visible, !testing else { return }
        let options = plan.resolved(transcribe: transcribe, voices: voices, installed: studio.installed)
        starting = true
        let stopped = stopPreview()
        Task {
            defer { starting = false }
            await stopped.value
            guard visible, case .meeting = studio.sheet else { return }
            await recorder.start(options)
            if visible && recorder.state == .idle { checkAccess() }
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
                if let warning = recorder.diskWarning {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Color.orange)
                        .accessibilityLabel(warning)
                } else {
                    Image(systemName: recorder.state == .paused ? "pause.circle.fill" : "record.circle")
                        .foregroundStyle(recorder.state == .paused ? Color.orange : Color.red)
                }
                if recorder.state.live {
                    MeetingTime(meter: recorder.meter)
                } else {
                    Text(compact && recorder.state == .idle ? localized("Записать") : recorder.state.label)
                        .lineLimit(1)
                }
            }.frame(maxWidth: compact ? nil : .infinity)
        }.disabled(recorder.state == .starting || recorder.state == .saving)
            .help(
                recorder.diskWarning
                    ?? (recorder.state.live ? localized("Управление записью") : localized("Записать встречу…")))
    }
}

struct MeetingTime: View {
    @ObservedObject var meter: MeetingMeter
    var body: some View {
        Text(clock(Double(meter.elapsed))).monospacedDigit()
            .accessibilityLabel(localized("Прошло \(clock(Double(meter.elapsed)))"))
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
                Text(InterfaceLanguage.current.label(recorder.options.source.rawValue))
                Text("·")
                Text(recorder.options.systemSound ? localized("Звук системы") : localized("Без звука системы"))
                Spacer()
                MeetingLevels(meter: recorder.meter, paused: recorder.state == .paused)
                    .foregroundStyle(Color.actionInk).frame(width: 62, height: 20)
            }.font(.callout).foregroundStyle(Color.detailInk)
            if let warning = recorder.diskWarning {
                Label(warning, systemImage: "exclamationmark.triangle.fill")
                    .font(.callout).foregroundStyle(Color.errorInk).fixedSize(horizontal: false, vertical: true)
            }
            if let notice = recorder.microphoneNotice {
                Text(notice).font(.callout).foregroundStyle(Color.detailInk).fixedSize(
                    horizontal: false, vertical: true)
            }
            if recorder.state.live {
                HStack(spacing: 10) {
                    Button {
                        recorder.togglePause()
                    } label: {
                        Label(
                            recorder.state == .paused ? localized("Продолжить") : localized("Пауза"),
                            systemImage: recorder.state == .paused ? "play.fill" : "pause.fill"
                        ).frame(maxWidth: .infinity)
                    }
                    Button {
                        recorder.stop()
                    } label: {
                        Label(localized("Завершить"), systemImage: "stop.fill").frame(maxWidth: .infinity)
                    }.buttonStyle(.borderedProminent).tint(.red)
                }.controlSize(.large)
                Divider()
                Toggle(isOn: Binding(get: { recorder.microphone }, set: { _ in recorder.toggleMic() })) {
                    Label(localized("Микрофон"), systemImage: recorder.microphone ? "mic" : "mic.slash")
                        .frame(maxWidth: .infinity, alignment: .leading)
                }.toggleStyle(.switch).disabled(recorder.micBusy)
            } else {
                ProgressView().controlSize(.small)
            }
            Toggle(isOn: $recorder.overlay) {
                Label(localized("Панель поверх окон"), systemImage: "rectangle.on.rectangle")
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
                if let access = recorder.access {
                    Button(localized("Открыть настройки доступа…")) { access.openSettings() }
                }
                if let file = recorder.recoveryFile {
                    Button(localized("Показать файл в Finder")) {
                        NSWorkspace.shared.activateFileViewerSelecting([file])
                    }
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
            Text(localized("Управлять записью можно из строки меню macOS, даже если окно закрыто."))
                .font(.callout).foregroundStyle(Color.detailInk).fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button(localized("Скрыть")) { studio.sheet = nil }.keyboardShortcut(.defaultAction)
            }
        }.padding(22).panelTitle(localized("Запись встречи")) { studio.sheet = nil }
            .onChange(of: recorder.state) { _, value in
                if value == .idle, case .meetingControls = studio.sheet { studio.sheet = nil }
            }
    }
}

struct MeetingFileSheet: View {
    @EnvironmentObject private var studio: Studio
    @Environment(\.dismiss) private var dismiss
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
                    localized(
                        "Встреча записана в Звукописи. Чтобы сохранить отдельный экземпляр, скопируйте MP4 в другую папку."
                    )
                )
                .fixedSize(horizontal: false, vertical: true)
                if let message { Text(message).foregroundStyle(Color.errorInk) }
                HStack {
                    Button(localized("Показать в Finder")) {
                        NSWorkspace.shared.activateFileViewerSelecting([file])
                    }
                    Button(localized("Сохранить MP4…")) { save(file) }.disabled(copying)
                    if copying { ProgressView().controlSize(.small) }
                    Spacer()
                    Button(localized("Готово")) { dismiss() }.keyboardShortcut(.defaultAction).disabled(copying)
                }
            }
        }.padding(22).panelTitle(localized("Файл встречи")) { if !copying { dismiss() } }
            .interactiveDismissDisabled(copying)
    }
    private func save(_ file: URL) {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.mpeg4Movie]
        panel.nameFieldStringValue = record.title.replacingOccurrences(of: "/", with: "-") + ".mp4"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let root = studio.storage.root.resolvingSymlinksInPath().standardizedFileURL.path + "/"
        guard !url.resolvingSymlinksInPath().standardizedFileURL.path.hasPrefix(root) else {
            message = localized("Выберите папку вне медиатеки Звукописи.")
            return
        }
        guard studio.reserveFile(record.id) else {
            message = localized("Файл занят в другом окне или уже удалён.")
            return
        }
        copying = true
        message = nil
        Task {
            defer {
                studio.releaseFile(record.id)
                copying = false
            }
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
                Text(localized("Звукопись")).font(.title3.weight(.semibold))
                Button(action: start) {
                    Label(localized("Записать встречу…"), systemImage: "record.circle").frame(maxWidth: .infinity)
                }.controlSize(.large).buttonStyle(.borderedProminent)
                Toggle(isOn: $recorder.overlay) {
                    Text(localized("Панель поверх окон")).frame(maxWidth: .infinity, alignment: .leading)
                }.toggleStyle(.switch)
                if let openLast {
                    Button(localized("Открыть последнюю запись"), action: openLast).buttonStyle(.link)
                }
            } else {
                MeetingControls(recorder: recorder)
            }
            MeetingIssue(recorder: recorder)
            Divider()
            HStack {
                Button(localized("Открыть Звукопись"), action: show).buttonStyle(.plain)
                Spacer()
                Button(localized("Выйти")) { NSApp.terminate(nil) }.buttonStyle(.plain).foregroundStyle(
                    Color.detailInk)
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
                if let warning = recorder.diskWarning {
                    Text(localized("< 1 ГиБ")).font(.callout.bold()).foregroundStyle(Color.orange)
                        .frame(width: 54, height: 23).accessibilityLabel(warning)
                } else {
                    MeetingLevels(meter: recorder.meter, paused: paused).foregroundStyle(
                        paused ? Color.orange : Color.mint
                    ).frame(width: 54, height: 23)
                }
            }.padding(.horizontal, 6).frame(height: 36).overlay {
                DragSurface().help(
                    recorder.diskWarning ?? recorder.microphoneNotice ?? localized("Перетащить панель"))
            }
            Divider().frame(height: 23).overlay(Color.white.opacity(0.24)).padding(.horizontal, 3)
            command(
                recorder.microphone ? "mic.fill" : "mic.slash.fill",
                recorder.microphone ? localized("Выключить микрофон") : localized("Включить микрофон")
            ) {
                recorder.toggleMic()
            }.foregroundStyle(recorder.microphone ? .white : .orange).disabled(recorder.micBusy)
            command(
                paused ? "play.fill" : "pause.fill", paused ? localized("Продолжить запись") : localized("Пауза")
            ) {
                recorder.togglePause()
            }
            Button {
                recorder.stop()
            } label: {
                Image(systemName: "stop.fill").font(.system(size: 13, weight: .semibold))
                    .frame(width: 30, height: 30).background(
                        Color(red: 0.82, green: 0.16, blue: 0.20), in: Circle())
            }.help(localized("Завершить и сохранить")).accessibilityLabel(localized("Завершить и сохранить"))
            command("chevron.down", localized("Скрыть панель. Вернуть можно в строке меню")) {
                recorder.overlay = false
            }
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
