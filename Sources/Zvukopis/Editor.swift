import AVKit
import SwiftUI
import ZvukCore

final class Playback: ObservableObject {
    let player: AVPlayer
    let duration: Double
    @Published var at: Double
    @Published private(set) var seekRevision = 0
    @Published var playing = false
    @Published var speed: Float = 1
    @Published var muted = false
    @Published var follows = true
    // One editing history per open recording, including a handoff to another window.
    @Published var previous = [Recording]()
    @Published var future = [Recording]()
    var willPlay: (() -> Void)?
    private var observer: Any?
    init(url: URL, duration: Double, at: Double) {
        player = AVPlayer(url: url)
        self.duration = duration.isFinite && duration > 0 ? duration : 1
        self.at = 0
        observer = player.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: 0.08, preferredTimescale: 600), queue: .main
        ) { [weak self] stamp in
            guard let self, stamp.seconds.isFinite else { return }
            if self.player.rate != 0 || self.playing { self.at = stamp.seconds }
            self.playing = self.player.rate != 0
        }
        if at > 0 { seek(at) }
    }
    deinit { if let observer { player.removeTimeObserver(observer) } }
    func pause() {
        playing = false
        player.pause()
    }
    func play() {
        willPlay?()
        if at >= duration - 0.05 { seek(0) }
        playing = true
        player.playImmediately(atRate: speed)
    }
    func seek(_ time: Double) {
        guard time.isFinite else { return }
        at = min(duration, max(0, time))
        seekRevision &+= 1
        player.seek(
            to: CMTime(seconds: at, preferredTimescale: 16000), toleranceBefore: .zero, toleranceAfter: .zero)
    }
}

private struct MovieView: NSViewRepresentable {
    let player: AVPlayer
    func makeNSView(context: Context) -> AVPlayerView {
        let view = AVPlayerView()
        view.controlsStyle = .none
        view.player = player
        view.videoGravity = .resizeAspect
        return view
    }
    func updateNSView(_ view: AVPlayerView, context: Context) {}
}

// The player layer updates asynchronously while seeking. Keep the paused frame
// tied to the selected time, including after opening a search result.
struct MovieMonitor: View {
    @ObservedObject var playback: Playback
    @State private var image: CGImage?

    var body: some View {
        let time = playback.playing ? nil : playback.at
        MovieView(player: playback.player)
            .background(.black)
            .aspectRatio(16 / 9, contentMode: .fit)
            .overlay {
                if time != nil, let image {
                    Image(decorative: image, scale: 1).resizable().scaledToFit()
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(.black)
                }
            }
            .allowsHitTesting(false)
            .task(id: time) {
                guard let time, let asset = playback.player.currentItem?.asset else {
                    image = nil
                    return
                }
                let generator = AVAssetImageGenerator(asset: asset)
                generator.appliesPreferredTrackTransform = true
                generator.maximumSize = CGSize(width: 1920, height: 1080)
                generator.requestedTimeToleranceBefore = CMTime(seconds: 0.05, preferredTimescale: 600)
                generator.requestedTimeToleranceAfter = generator.requestedTimeToleranceBefore
                let result = try? await generator.image(at: CMTime(seconds: time, preferredTimescale: 600))
                if !Task.isCancelled { image = result?.image }
            }
    }
}

enum SectionTab: String, CaseIterable {
    case text = "Текст"
    case speakers = "Спикеры"
    case minutes = "Протокол"
    case chat = "Чат"

    @MainActor static func initial(for record: Recording, in studio: Studio) -> Self {
        // A saved playback position is independent of the tab being opened.
        if !studio.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return .text }
        if let target = studio.assistantTarget(for: record.id) { return target.isChat ? .chat : .minutes }
        return record.wantsMinutes && record.minutes == nil ? .minutes : .text
    }
}
private struct SpeakerMerge: Identifiable {
    let id: Int
}

struct EditorWindow: View {
    @EnvironmentObject private var studio: Studio
    @Environment(\.dismiss) private var dismiss
    let id: UUID
    @State private var panel: Panel?
    @State private var trash: Recording?
    @State private var selection: PhraseSelection?
    var body: some View {
        Group {
            if let record = studio.recording(id), let file = studio.storage.copy(record) {
                Editor(
                    record: record, url: file, studio: studio, detached: true, selection: $selection,
                    back: { dismiss() }, panel: $panel,
                    delete: { trash = record }
                )
                .navigationTitle(record.title)
            } else {
                ContentUnavailableView(localized("Запись недоступна"), systemImage: "waveform").onAppear {
                    dismiss()
                }
            }
        }.background(Color.paper).ignoresSafeArea(.container, edges: .top)
            .sheet(item: $panel) { RecordPanel(panel: $0).environmentObject(studio) }
            .modifier(ConfirmDelete(trash: $trash))
    }
}

struct Editor: View {
    @EnvironmentObject var studio: Studio
    @Environment(\.openWindow) private var openWindow
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let record: Recording
    let detached: Bool
    let position: Int?
    let count: Int
    let step: (Int) -> Void
    let back: () -> Void
    @Binding var panel: Panel?
    let delete: () -> Void
    @StateObject private var playback: Playback
    @State private var tab: SectionTab
    @State private var selected: Int?
    @State private var wave = Data()
    @State private var reanalyzing = false
    @State private var showVoices = false
    @State private var editPhrase: Phrase?
    @State private var rename: Int?
    @State private var name = ""
    @State private var search = ""
    @State private var reviewingMinutes = false
    @State private var notice = ""
    @State private var searchOpen = false
    @Binding private var selection: PhraseSelection?
    @State private var pendingMerge: PhraseMerge?
    @State private var speakerMerge: SpeakerMerge?
    @State private var detachedVideo = false
    @State private var movieFullScreen = false
    @State private var host = WindowHandle()
    @State private var transcriptScroll = ScrollHandle()
    @State private var attached = false
    private func releasePlayer() {
        guard attached else { return }
        attached = false
        if detached { studio.editorWindows.remove(record.id) }
        studio.players.detach(record.id)
        studio.persist()
    }
    private var expanded: Bool {
        get { detached ? detachedVideo : studio.videoOnly }
        nonmutating set { if detached { detachedVideo = newValue } else { studio.videoOnly = newValue } }
    }
    private var editing: Bool { detached || studio.isEditing }
    @FocusState private var focusSearch: Bool
    init(
        record: Recording, url: URL, studio: Studio, detached: Bool, selection: Binding<PhraseSelection?>,
        position: Int? = nil, count: Int = 1,
        step: @escaping (Int) -> Void = { _ in }, back: @escaping () -> Void,
        panel: Binding<Panel?>, delete: @escaping () -> Void
    ) {
        self.record = record
        self.detached = detached
        self._selection = selection
        self.position = position
        self.count = count
        self.step = step
        self.back = back
        self._panel = panel
        self.delete = delete
        let at = detached ? studio.players.position(record.id) : studio.initialTime
        _tab = State(initialValue: SectionTab.initial(for: record, in: studio))
        _selected = State(initialValue: record.transcript.index(at: at) ?? 0)
        _playback = StateObject(
            wrappedValue: studio.players.player(
                for: record.id, url: url, duration: record.media?.duration ?? 1, at: at))
    }
    private var transcript: Transcript { record.transcript }
    private var lines: [Phrase] { transcript.phrases }
    private var matches: [Int] { lines.indices.filter { lines[$0].text.localizedCaseInsensitiveContains(search) } }
    var body: some View {
        VStack(spacing: 0) {
            if expanded { player(compact: false) } else if editing { editor } else { lightView }
        }.background(Color.paper)
            .background(WindowReference { host.window = $0 })
            .onAppear {
                guard !attached else { return }
                attached = true
                if detached { studio.editorWindows.insert(record.id) }
                if editing { Measurements.shared.begin(.editor).end() }
                studio.players.attach(record.id, player: playback)
            }
            .onReceive(NotificationCenter.default.publisher(for: NSWindow.willCloseNotification)) { note in
                if let closing = note.object as? NSWindow, closing === host.window { releasePlayer() }
            }
            .onChange(of: editing) { _, value in
                if !value {
                    selection = nil
                    searchOpen = false
                    search = ""
                    tab = .text
                } else {
                    Measurements.shared.begin(.editor).end()
                    tab = SectionTab.initial(for: record, in: studio)
                }
            }
            .onChange(of: tab) { _, value in if value != .text { selection = nil } }
            .onChange(of: transcript) { _, _ in
                selection = nil
                pendingMerge = nil
            }
            .onChange(of: expanded) { _, showing in
                guard let window = host.window else { return }
                if showing && !window.styleMask.contains(.fullScreen) {
                    movieFullScreen = true
                    window.toggleFullScreen(nil)
                } else if !showing && movieFullScreen {
                    movieFullScreen = false
                    if window.styleMask.contains(.fullScreen) { window.toggleFullScreen(nil) }
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: NSWindow.didExitFullScreenNotification)) { note in
                if let window = note.object as? NSWindow, window === host.window, movieFullScreen {
                    movieFullScreen = false
                    expanded = false
                }
            }
            .onKeyPress(.escape) {
                if !focusSearch, host.window?.firstResponder is NSTextView { return .ignored }
                if expanded {
                    expanded = false
                    return .handled
                }
                if selection != nil {
                    pick(.cancel)
                    return .handled
                }
                if searchOpen {
                    searchOpen = false
                    search = ""
                    return .handled
                }
                return .ignored
            }
            .onKeyPress(keys: [.upArrow, .downArrow, "s", "m"]) { key in
                guard editing, !expanded, tab == .text, !focusSearch, panel == nil, !lines.isEmpty,
                    !(host.window?.firstResponder is NSTextView),
                    key.modifiers.intersection([.command, .control, .option]).isEmpty
                else { return .ignored }
                switch key.key {
                case .upArrow, .downArrow:
                    playback.pause()
                    let head = selection?.head ?? selected ?? 0
                    let next = min(lines.count - 1, max(0, head + (key.key == .upArrow ? -1 : 1)))
                    if key.modifiers.contains(.shift) {
                        pick(.extend(next))
                    } else if selection != nil {
                        pick(.drag(next, next))
                    } else {
                        select(next)
                    }
                case "s" where selection == nil: split()
                case "m": merge()
                default: return .ignored
                }
                return .handled
            }
            #if DEBUG
                .onChange(of: selection) { _, value in
                    if Capture.target != nil && editing { Capture.chosenPhrases = value }
                }
                .onReceive(Capture.editorAction) { action in
                    guard Capture.target != nil else { return }
                    switch action {
                    case .speakers: tab = .speakers
                    case .merge: beginSpeakerMerge(1)
                    case .pickPhrase(let change): if editing { pick(change) }
                    case .joinPhrases: if editing { merge() }
                    case .undo: undo()
                    case .redo: redo()
                    case .split: split()
                    case .edit: editPhrase = editPhrase == nil ? lines.first : nil
                    case .reanalyze: reanalyzing = true
                    case .voices: showVoices = true
                    case .dismissVoices: showVoices = false
                    case .chat: tab = .chat
                    case .minutes: tab = .minutes
                    }
                }
            #endif
            .onChange(of: panel?.id) { _, id in if id != nil { playback.pause() } }
            .onChange(of: record.media?.filename) { _, _ in
                guard let file = studio.storage.copy(record),
                    (playback.player.currentItem?.asset as? AVURLAsset)?.url != file
                else { return }
                let time = playback.at
                playback.pause()
                playback.player.replaceCurrentItem(with: AVPlayerItem(url: file))
                playback.seek(time)
            }
            .onChange(of: playback.at) { _, time in
                if let i = transcript.index(at: time), i != selected { selected = i }
            }
            .onChange(of: lines.count) { _, _ in
                selected = transcript.index(at: playback.at) ?? lines.indices.first
            }
            .onDisappear { releasePlayer() }
            .task(id: record.media?.filename) {
                let url = studio.storage.wave(record.id)
                wave = await Task.detached { (try? Data(contentsOf: url, options: .mappedIfSafe)) ?? Data() }.value
            }
            .sheet(item: $editPhrase) { phrase in
                PhraseEditor(phrase: phrase, transcript: transcript, duration: playback.duration) { value in
                    if let i = lines.firstIndex(where: { $0.id == value.id }) {
                        var copy = transcript
                        copy.phrases[i] = value
                        if value.speaker != lines[i].speaker { copy.phrases[i].manualSpeaker = true }
                        commit(copy)
                        if value.start != phrase.start || value.end != phrase.end { playback.seek(value.start) }
                    }
                    editPhrase = nil
                }
            }
            .sheet(item: $speakerMerge) { selection in
                SpeakerMergeSheet(source: selection.id, transcript: transcript, commit: commit)
            }
            .sheet(isPresented: $reanalyzing) {
                SpeakerAnalysisSheet(record: record) { original, result, count in
                    var revision = original
                    revision.diarize = true
                    revision.speakerCount = count
                    revision.transcript = result
                    return apply(original, revision: revision, immediate: true)
                }
            }
            .sheet(isPresented: $showVoices) {
                VoiceLibrarySheet(record: record) { original, result in
                    var revision = original
                    revision.transcript = result
                    return apply(original, revision: revision, immediate: true)
                }
            }
            .alert(
                localized("Имя спикера"),
                isPresented: Binding(get: { rename != nil }, set: { if !$0 { rename = nil } })
            ) {
                TextField(localized("Имя"), text: $name)
                Button(localized("Сохранить")) {
                    guard let i = rename else { return }
                    saveSpeakerName(i, name)
                }
                Button(localized("Отмена"), role: .cancel) {}
            } message: {
                Text(localized("Имя изменится во всех репликах этой записи."))
            }
            .confirmationDialog(
                localized("Объединить реплики разных спикеров?"),
                isPresented: Binding(get: { pendingMerge != nil }, set: { if !$0 { pendingMerge = nil } }),
                titleVisibility: .visible, presenting: pendingMerge
            ) { request in
                Button(localized("Объединить")) { mergeConfirmed(request) }
                Button(localized("Отмена"), role: .cancel) {}
            } message: { request in
                let speaker = request.original.label(request.first.speaker)
                Text(localized("Выбрано реплик: \(request.range.count). Автор объединённой реплики — \(speaker)."))
            }
            .alert(
                localized("Редактор"),
                isPresented: Binding(get: { !notice.isEmpty }, set: { if !$0 { notice = "" } })
            ) {
                Button("OK") { notice = "" }
            } message: {
                Text(notice)
            }
    }

    @ViewBuilder private var actions: some View {
        if !editing { Button(localized("Открыть редактор")) { studio.show(.recording(record.id)) } }
        Button(localized("Название и проект…")) { panel = .rename(record.id) }
        Button(record.capture == nil ? localized("Оригинал и копия…") : localized("Файл встречи…")) {
            panel = .source(record.id)
        }
        if !lines.isEmpty { Button(localized("Экспорт…")) { panel = .export(record.id) } }
        Divider()
        Button(localized("Удалить запись…"), role: .destructive, action: delete)
            .disabled(record.status == .queued || record.status.working)
    }
    private func player(compact: Bool) -> some View {
        MediaPlayer(
            record: record, playback: playback, wave: wave, compact: compact,
            expanded: Binding(get: { expanded }, set: { expanded = $0 })
        ) { actions }
    }
    private var newWindow: some View {
        Button {
            if editing { back() }
            openWindow(id: "editor", value: record.id)
        } label: {
            Label(localized("В новом окне"), systemImage: "macwindow")
                .fixedSize().padding(.vertical, 9).padding(.horizontal, 6).contentShape(Rectangle())
        }.help(localized("Открыть редактор в новом окне")).keyboardShortcut(.return, modifiers: [.shift])
    }
    private var lightView: some View {
        GeometryReader { geo in
            let video = record.media?.video == true
            let pad: CGFloat = geo.size.width < 590 ? 19 : 30
            let width = max(1, min(960, geo.size.width - pad * 2))
            VStack(spacing: 0) {
                HStack(spacing: 6) {
                    IconButton(localized("Предыдущая запись"), "chevron.up") { step(-1) }.disabled(count < 2)
                    IconButton(localized("Следующая запись"), "chevron.down") { step(1) }.disabled(count < 2)
                    if let position, width > 435 {
                        Text(localized("\(position+1) из \(count)")).monospacedDigit().foregroundStyle(
                            Color.detailInk)
                    }
                    Spacer(minLength: 0)
                    newWindow
                    IconButton(localized("Закрыть просмотр"), "xmark", action: back)
                }.font(.system(size: 13, weight: .medium)).buttonStyle(.plain).frame(height: 67)
                player(compact: true)
                    .frame(
                        height: video
                            ? min(width * 9 / 16, geo.size.height * 0.51) : min(211, geo.size.height * 0.32))
                HStack {
                    Text(localized("Расшифровка")).font(.system(size: 18, weight: .semibold))
                    Spacer()
                    if !playback.follows {
                        IconButton(
                            localized("К текущей реплике"), "text.line.first.and.arrowtriangle.forward",
                            tint: .focusInk
                        ) { playback.follows = true }
                    }
                    if !transcript.names.isEmpty {
                        Label(localized("Спикеров: \(transcript.names.count)"), systemImage: "person.2")
                            .font(.system(size: 13)).foregroundStyle(Color.detailInk)
                    }
                }.frame(height: 60)
                Divider()
                text.frame(maxWidth: .infinity, maxHeight: .infinity)
            }.frame(width: max(1, width)).frame(maxWidth: .infinity)
        }
    }
    private var editor: some View {
        VStack(spacing: 0) {
            editorHeader
            Divider()
            HSplitView {
                preview.frame(minWidth: 345, idealWidth: 520, maxWidth: 780)
                VStack(spacing: 0) {
                    HStack(spacing: 22) {
                        ForEach(SectionTab.allCases, id: \.self) { item in
                            Button {
                                tab = item
                            } label: {
                                Text(InterfaceLanguage.current.label(item.rawValue)).font(
                                    .system(size: 14, weight: tab == item ? .semibold : .medium)
                                )
                                .foregroundStyle(tab == item ? Color.focusInk : .detailInk)
                                .frame(height: 54).contentShape(Rectangle())
                                .overlay(alignment: .bottom) {
                                    if tab == item { Capsule().fill(Color.focusInk).frame(height: 2.5) }
                                }
                            }.buttonStyle(.plain).accessibilityAddTraits(tab == item ? .isSelected : [])
                        }
                        Spacer(minLength: 0)
                        IconButton(localized("Найти в расшифровке"), "magnifyingglass") {
                            tab = .text
                            searchOpen.toggle()
                            focusSearch = searchOpen
                            if !searchOpen { search = "" }
                        }.keyboardShortcut("f")
                    }.padding(.horizontal, 19).overlay(alignment: .bottom) { Divider() }
                    Group {
                        switch tab {
                        case .text: text
                        case .speakers: speakers
                        case .minutes: minutes
                        case .chat: RecordingChat(record: record, jump: jumpToSource)
                        }
                    }.frame(maxWidth: .infinity, maxHeight: .infinity)
                }.frame(minWidth: 405, maxWidth: .infinity, maxHeight: .infinity)
            }.frame(maxHeight: .infinity)
            Divider()
            TimelinePanel(
                player: playback, wave: wave, transcript: transcript, selected: selected,
                selection: selection, pick: pick,
                canUndo: !playback.previous.isEmpty, canRedo: !playback.future.isEmpty, select: select,
                commit: commit,
                split: split, merge: merge, undo: undo, redo: redo, renameSpeaker: saveSpeakerName,
                mergeSpeaker: beginSpeakerMerge)
        }
    }
    private var editorHeader: some View {
        HStack(spacing: 15) {
            Button(action: back) {
                Label(
                    detached ? localized("Закрыть окно") : localized("К просмотру"),
                    systemImage: detached ? "xmark" : "chevron.left"
                )
                .foregroundStyle(Color.detailInk)
            }.fixedSize()
            Divider().frame(height: 21)
            VStack(alignment: .leading, spacing: 2) {
                Text(record.title).font(.system(size: 15, weight: .semibold)).lineLimit(1).help(record.title)
                Text(record.creationLabel).font(.system(size: 12)).foregroundStyle(Color.detailInk).lineLimit(1)
            }
            Spacer(minLength: 5)
            if !detached { newWindow }
            Menu {
                actions
            } label: {
                Image(systemName: "ellipsis").frame(width: 25, height: 29)
            }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().help(localized("Действия с записью"))
            Button {
                panel = .export(record.id)
            } label: {
                Label(localized("Экспорт"), systemImage: "square.and.arrow.up").padding(.horizontal, 13).frame(
                    height: 36
                )
                .background(Color.rail, in: RoundedRectangle(cornerRadius: 10))
            }.disabled(lines.isEmpty).keyboardShortcut("e")
        }.buttonStyle(.plain).font(.system(size: 14, weight: .medium))
            .padding(.leading, 90).padding(.trailing, 22).frame(height: WindowBar.height).background(WindowBar())
    }
    private var preview: some View {
        VStack(spacing: 12) {
            Spacer(minLength: 0)
            if record.media?.video == true {
                player(compact: false).aspectRatio(16 / 9, contentMode: .fit)
            } else {
                player(compact: false).frame(minHeight: 145, maxHeight: 340)
                HStack(spacing: 9) {
                    Button {
                        playback.seek(playback.at - 5)
                    } label: {
                        Image(systemName: "gobackward.5")
                    }.help(localized("Назад на 5 секунд"))
                    Button {
                        toggle()
                    } label: {
                        Image(systemName: playback.playing ? "pause.fill" : "play.fill").frame(
                            width: 41, height: 41
                        )
                        .foregroundStyle(Color.paper).background(Color.buttonInk, in: Circle())
                    }.keyboardShortcut(.space, modifiers: [])
                    Button {
                        playback.seek(playback.at + 5)
                    } label: {
                        Image(systemName: "goforward.5")
                    }.help(localized("Вперёд на 5 секунд"))
                    Spacer(minLength: 4)
                    SpeedPicker()
                    Button {
                        playback.muted.toggle()
                        playback.player.isMuted = playback.muted
                    } label: {
                        Image(systemName: playback.muted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                    }.help(localized("Звук"))
                }.font(.system(size: 18)).buttonStyle(.plain)
                Divider()
            }
            HStack {
                Button {
                    playback.follows.toggle()
                } label: {
                    Label(
                        playback.follows ? localized("Следить за текстом") : localized("К текущей реплике"),
                        systemImage: "arrow.up.and.down.text.horizontal")
                }.foregroundStyle(Color.actionInk)
                Spacer()
                Button(record.capture == nil ? localized("Оригинал и копия") : localized("Файл встречи")) {
                    panel = .source(record.id)
                }.foregroundStyle(Color.detailInk)
            }.buttonStyle(.plain)
            Spacer(minLength: 0)
        }.padding(20).background(Color.shelf)
    }
    @ViewBuilder private var text: some View {
        if record.capture != nil && lines.isEmpty {
            ContentUnavailableView {
                Label(
                    record.status.working || record.status == .queued
                        ? InterfaceLanguage.current.label(record.status.rawValue) : localized("Встреча сохранена"),
                    systemImage: record.media?.video == true ? "video" : "waveform")
            } description: {
                Text(
                    record.failure
                        ?? (record.canTranscribeCapture
                            ? localized("Можно посмотреть запись, сохранить MP4 или получить текст на этом Mac.")
                            : localized("Запись можно воспроизвести, пока готовится текст.")))
            } actions: {
                if record.canTranscribeCapture {
                    Button(localized("Расшифровать…")) {
                        if detached { openWindow(id: "main") }
                        studio.transcribeCapture(record)
                    }.buttonStyle(.borderedProminent)
                } else if record.status.working || record.status == .queued {
                    if studio.working == record.id { ProgressView(value: studio.fraction).frame(width: 160) }
                    Button(localized("Остановить расшифровку")) { studio.cancel(record.id) }
                }
                Button(localized("Файл встречи…")) { panel = .source(record.id) }
            }
        } else {
            transcriptList
        }
    }
    private var transcriptList: some View {
        ScrollViewReader { reader in
            VStack(spacing: 0) {
                if searchOpen {
                    HStack {
                        TextField(localized("Найти в расшифровке"), text: $search).focused($focusSearch).onSubmit {
                            find(1)
                        }
                        if !search.isEmpty { Text("\(matches.count)").foregroundStyle(.secondary) }
                        Button {
                            find(-1)
                        } label: {
                            Image(systemName: "chevron.up")
                        }
                        Button {
                            find(1)
                        } label: {
                            Image(systemName: "chevron.down")
                        }
                        Button {
                            search = ""
                            searchOpen = false
                        } label: {
                            Image(systemName: "xmark")
                        }
                    }.padding(12)
                }
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(Array(lines.enumerated()), id: \.element.id) { i, p in
                            phraseView(p, i).id(i)
                        }
                    }.padding(9).background(ScrollAnchor(handle: transcriptScroll))
                }
                .onReceive(NotificationCenter.default.publisher(for: NSScrollView.willStartLiveScrollNotification))
                { note in
                    if playback.playing, let view = note.object as? NSScrollView,
                        view === transcriptScroll.view?.enclosingScrollView
                    {
                        playback.follows = false
                    }
                }
                .onChange(of: selected, initial: true) { _, i in
                    if selection == nil, playback.follows, let i {
                        reader.scrollTo(i, anchor: UnitPoint(x: 0.5, y: 0.35))
                    }
                }
                .onChange(of: selection?.head) { _, i in if let i { reader.scrollTo(i) } }
                .onChange(of: playback.follows) { _, enabled in
                    if enabled, let i = selected { reader.scrollTo(i, anchor: .center) }
                }
            }
        }
    }
    @ViewBuilder private func phraseView(_ p: Phrase, _ index: Int) -> some View {
        if editing, let selection {
            let marked = selection.indices.contains(index)
            Button {
                pick(.click(index, modifiers: NSApp.currentEvent?.modifierFlags ?? NSEvent.modifierFlags))
            } label: {
                HStack(alignment: .top, spacing: 12) {
                    Image(systemName: marked ? "checkmark.circle.fill" : "circle")
                        .font(.system(size: 21, weight: .medium))
                        .foregroundStyle(marked ? Color.focusInk : Color.detailInk)
                        .frame(width: 35, height: 35)
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 10) {
                            if !transcript.names.isEmpty {
                                Text(transcript.label(p.speaker)).lineLimit(1).font(
                                    .system(size: 14, weight: .semibold)
                                )
                                .foregroundStyle(
                                    transcript.isUnassigned(p.speaker)
                                        ? Color.detailInk : Color.speakerInk(p.speaker))
                            }
                            Text(clock(p.start, milliseconds: true)).font(.system(size: 12, weight: .medium))
                                .monospacedDigit().foregroundStyle(Color.detailInk).fixedSize()
                        }
                        Text(p.text).font(.system(size: 16)).lineSpacing(4).multilineTextAlignment(.leading)
                            .fixedSize(horizontal: false, vertical: true).frame(
                                maxWidth: .infinity, alignment: .leading)
                    }
                }.padding(.vertical, 14).padding(.horizontal, 12)
                    .background(marked ? Color.highlight : Color.clear, in: RoundedRectangle(cornerRadius: 9))
                    .contentShape(Rectangle())
            }.buttonStyle(.plain).accessibilityAddTraits(marked ? .isSelected : [])
                .help(
                    marked
                        ? localized("Убрать из выделения")
                        : localized("Выбрать реплику · Shift — выделить диапазон"))
        } else {
            playbackPhrase(p, index)
        }
    }
    private func playbackPhrase(_ p: Phrase, _ index: Int) -> some View {
        let speaker = transcript.label(p.speaker)
        let ink = transcript.isUnassigned(p.speaker) ? Color.detailInk : Color.speakerInk(p.speaker)
        return HStack(alignment: .top, spacing: 12) {
            if !speaker.isEmpty {
                Text(
                    speaker.hasPrefix(localized("Спикер "))
                        ? String(p.speaker + 1) : String(speaker.prefix(1)).uppercased()
                )
                .font(.system(size: 13, weight: .semibold)).foregroundStyle(ink)
                .frame(width: 35, height: 35).background(ink.opacity(0.10), in: Circle())
                .accessibilityHidden(true)
            }
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 10) {
                    if !speaker.isEmpty {
                        if editing {
                            ViewThatFits(in: .horizontal) {
                                speakerMenu(p, index).fixedSize()
                                speakerMenu(p, index)
                            }.lineLimit(1)
                        } else {
                            Text(speaker).font(.system(size: 14, weight: .semibold)).lineLimit(1)
                        }
                    }
                    Button {
                        clickPhrase(index)
                    } label: {
                        HStack(spacing: 7) {
                            Text(clock(p.start, milliseconds: editing)).font(.system(size: 12, weight: .medium))
                                .monospacedDigit()
                            if selected == index { Image(systemName: "waveform") }
                        }.fixedSize()
                    }.buttonStyle(.plain).foregroundStyle(selected == index ? Color.focusInk : .detailInk)
                }
                phraseText(p, active: selected == index)
                    .font(.system(size: 16)).lineSpacing(4).frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle()).onTapGesture { clickPhrase(index) }.help(
                        editing
                            ? localized("Нажмите, чтобы слушать. ⌘ — выбрать реплику, Shift — диапазон.")
                            : localized("Воспроизвести с этой реплики"))
            }.frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
            if editing {
                IconButton(localized("Исправить реплику"), "pencil") {
                    guard lines.indices.contains(index) else { return }
                    playback.pause()
                    select(index)
                    editPhrase = p
                }
            }
        }.padding(.vertical, 14).padding(.horizontal, editing ? 12 : 4)
            .background(
                selected == index && editing
                    ? Color.highlight
                    : !search.isEmpty && p.text.localizedCaseInsensitiveContains(search)
                        ? Color.yellow.opacity(0.15) : Color.clear, in: RoundedRectangle(cornerRadius: 9)
            )
            .contextMenu {
                Button(localized("Скопировать")) { copyToClipboard(p.text) }
                if editing {
                    if lines.count > 1 {
                        Button(localized("Выбрать для объединения")) { pick(.toggle(index)) }
                    }
                    Button(localized("Изменить…")) {
                        playback.pause()
                        editPhrase = p
                    }
                }
            }
    }
    private func phraseText(_ phrase: Phrase, active: Bool) -> Text {
        guard active, playback.at >= phrase.start, playback.at < phrase.end else { return Text(phrase.text) }
        let words = phrase.text.split(whereSeparator: \.isWhitespace)
        guard !words.isEmpty else { return Text(phrase.text) }
        let n: Int
        if let starts = phrase.wordStarts, starts.count == words.count {
            n = starts.prefix(while: { $0 <= playback.at }).count
        } else {
            n = Int(Double(words.count) * (playback.at - phrase.start) / max(0.01, phrase.end - phrase.start)) + 1
        }
        guard n > 0 else { return Text(phrase.text) }
        let end = words[min(n, words.count) - 1].endIndex
        var prefix = AttributedString(String(phrase.text[..<end]))
        prefix.foregroundColor = Color.focusInk
        if !editing { prefix.backgroundColor = Color.highlight }
        return Text(prefix + AttributedString(String(phrase.text[end...])))
    }
    private func speakerMenu(_ p: Phrase, _ index: Int) -> some View {
        let name = transcript.label(p.speaker)
        return Menu {
            ForEach(transcript.names.indices, id: \.self) { person in
                Button(transcript.label(person)) {
                    var copy = transcript
                    copy.phrases[index].speaker = person
                    copy.phrases[index].manualSpeaker = true
                    commit(copy)
                }
            }
            Divider()
            if p.manualSpeaker == true {
                Button(localized("Разрешить автоматическую разметку")) {
                    var copy = transcript
                    copy.phrases[index].manualSpeaker = nil
                    commit(copy)
                }
            }
            Button(localized("Изменить имя…")) { renameSpeaker(p.speaker) }
            if transcript.names.count > 1 {
                Button(localized("Объединить спикеров…")) { beginSpeakerMerge(p.speaker) }
            }
        } label: {
            // AppKit preserves the attributed title when the menu label is a Text.
            Text(name).font(.headline).foregroundStyle(
                transcript.isUnassigned(p.speaker) ? Color.detailInk : .speakerInk(p.speaker))
        }
        .menuStyle(.borderlessButton)
        .help(name)
        .accessibilityLabel(localized("Спикер: \(name)"))
    }
    private var speakers: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Button(
                    transcript.names.isEmpty ? localized("Определить спикеров…") : localized("Разметить заново…")
                ) {
                    playback.pause()
                    reanalyzing = true
                }.disabled(lines.isEmpty)
                Spacer(minLength: 0)
                Button(localized("Знакомые голоса…")) {
                    playback.pause()
                    showVoices = true
                }
            }.padding(.horizontal, 16).frame(height: 48)
            Divider()
            speakerList.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
    @ViewBuilder private var speakerList: some View {
        if transcript.names.isEmpty {
            ContentUnavailableView(
                localized("Спикеры не разделены"), systemImage: "person.2",
                description: Text(
                    localized("Определите голоса по сохранённой копии. Текст и время реплик сохранятся.")))
        } else {
            let people = transcript.names.indices.filter { !transcript.isUnassigned($0) }
            List {
                if !people.isEmpty {
                    Section(localized("Спикеров: \(people.count)")) {
                        ForEach(people, id: \.self) { i in speakerRow(i) }
                    }
                }
                if let index = transcript.names.firstIndex(of: Transcript.unassignedLabel) {
                    Section(localized("Голос не определён")) {
                        speakerRow(index)
                        Text(
                            localized(
                                "Проверьте автора каждой реплики в тексте. Если все реплики принадлежат одному человеку, объедините дорожки."
                            )
                        )
                        .font(.callout).foregroundStyle(Color.detailInk).fixedSize(
                            horizontal: false, vertical: true)
                    }
                }
            }
        }
    }
    private func speakerRow(_ i: Int) -> some View {
        let rows = lines.filter { $0.speaker == i }
        let title = transcript.label(i)
        let unassigned = transcript.isUnassigned(i)
        return HStack(spacing: 10) {
            Circle().fill(unassigned ? Color.secondary : palette(i)).frame(width: 10, height: 10)
            VStack(alignment: .leading, spacing: 5) {
                Button(title) { renameSpeaker(i) }.buttonStyle(.plain).font(.headline).lineLimit(1)
                    .foregroundStyle(unassigned ? Color.detailInk : .speakerInk(i)).help(title)
                Text(localized("\(clock(rows.reduce(0){$0+$1.end-$1.start})) · Реплик: \(rows.count)"))
                    .foregroundStyle(Color.detailInk).monospacedDigit().font(.callout)
            }
            Spacer(minLength: 2)
            Button {
                if let n = lines.firstIndex(where: { $0.speaker == i }) {
                    tab = .text
                    listen(n)
                }
            } label: {
                Label(localized("Прослушать: \(title)"), systemImage: "play.circle").labelStyle(.iconOnly)
            }.disabled(rows.isEmpty).help(localized("Слушать с первой реплики"))
            Button {
                renameSpeaker(i)
            } label: {
                Label(localized("Изменить имя: \(title)"), systemImage: "pencil").labelStyle(.iconOnly)
            }.help(localized("Изменить имя"))
            if transcript.names.count > 1 {
                Button(localized("Объединить…")) { beginSpeakerMerge(i) }.fixedSize()
                    .help(localized("Объединить все реплики этой дорожки с другой"))
                    .accessibilityLabel(localized("Объединить с другим спикером: \(title)"))
            }
        }.padding(.vertical, 9)
    }
    @ViewBuilder private var minutes: some View {
        let target = AssistantTarget.minutes(record.id)
        let state = studio.assistantStates[target]
        if let job = state?.job {
            ScrollView {
                GenerationProgress(job: job)
                if let data = record.minutes {
                    Divider()
                    minutesContent(data, previous: true)
                }
            }
        } else if reviewingMinutes || record.minutes == nil || state?.failure != nil {
            AssistantReview(record: record, target: target) { reviewingMinutes = false }
                .onAppear { if state?.failure != nil { reviewingMinutes = true } }
        } else if let data = record.minutes {
            ScrollView {
                minutesContent(data, previous: false)
            }.onAppear { studio.markAssistantRead(target) }
        }
    }
    private func minutesContent(_ data: Minutes, previous: Bool) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                if previous {
                    Text(localized("Предыдущий протокол")).font(.headline)
                } else {
                    Button(localized("Собрать заново…")) { reviewingMinutes = true }
                }
                Spacer(minLength: 6)
                Button(localized("Скопировать")) { copyToClipboard(data.text) }
            }
            let source = [data.provider?.rawValue, data.settings?.label].compactMap { $0 }.joined(separator: " · ")
            if !source.isEmpty {
                Text(source).font(.callout).foregroundStyle(Color.detailInk)
            }
            if record.minutesStale {
                Label(
                    localized("Текст изменён после составления протокола."),
                    systemImage: "exclamationmark.triangle"
                ).foregroundStyle(.orange)
            }
            Text(localized("Кратко")).font(.title2.bold())
            Text(data.summary).textSelection(.enabled)
            if !data.decisions.isEmpty {
                Text(localized("Решения")).font(.title2.bold())
                ForEach(data.decisions.indices, id: \.self) { i in
                    Text("• " + data.decisions[i]).textSelection(.enabled)
                    evidence(data, kind: "decision", index: i)
                }
            }
            if !data.tasks.isEmpty {
                Text(localized("Задачи")).font(.title2.bold())
                ForEach(data.tasks.indices, id: \.self) { i in
                    let entry = data.tasks[i]
                    VStack(alignment: .leading, spacing: 4) {
                        Text(entry.what).textSelection(.enabled)
                        Text([entry.who, entry.when].filter { !$0.isEmpty }.joined(separator: " · "))
                            .foregroundStyle(.secondary)
                    }
                    evidence(data, kind: "task", index: i)
                }
            }
        }.font(.system(size: 15)).lineSpacing(4).padding(18)
    }
    @ViewBuilder private func evidence(_ data: Minutes, kind: String, index: Int) -> some View {
        if let note = data.notes?.first(where: { $0.kind == kind && $0.index == index }) {
            VStack(alignment: .leading, spacing: 6) {
                if !note.explanation.isEmpty {
                    Text(note.explanation).font(.callout).foregroundStyle(Color.detailInk).textSelection(.enabled)
                }
                CitationLinks(ids: note.phraseIDs, transcript: transcript, jump: jumpToSource)
            }.padding(.leading, 14)
        }
    }
    private func jumpToSource(_ index: Int) {
        guard lines.indices.contains(index) else { return }
        expanded = false
        tab = .text
        listen(index)
    }
    private func toggle() {
        if playback.playing {
            playback.pause()
        } else {
            playback.play()
        }
    }
    private func select(_ i: Int) {
        guard lines.indices.contains(i) else { return }
        selected = i
        playback.follows = true
        playback.seek(lines[i].start)
    }
    private func listen(_ i: Int) {
        select(i)
        playback.play()
    }
    private func clickPhrase(_ index: Int) {
        let flags = NSApp.currentEvent?.modifierFlags ?? NSEvent.modifierFlags
        if editing, lines.count > 1, !flags.intersection([.shift, .command]).isEmpty {
            pick(.click(index, modifiers: flags))
        } else {
            listen(index)
        }
    }
    private func pick(_ change: PhraseSelection.Change) {
        guard editing else { return }
        if case .cancel = change {
            selection = nil
            return
        }
        guard lines.count > 1 else { return }
        playback.pause()
        focusSearch = false
        tab = .text
        selection = PhraseSelection.changing(selection, by: change, current: selected, count: lines.count)
    }
    private func renameSpeaker(_ i: Int) {
        guard transcript.names.indices.contains(i) else { return }
        rename = i
        name = transcript.editableName(i)
    }
    private func saveSpeakerName(_ index: Int, _ value: String) {
        var copy = transcript
        do {
            try copy.renameSpeaker(index, to: value)
            commit(copy)
        } catch { notice = error.localizedDescription }
    }
    private func beginSpeakerMerge(_ i: Int) {
        guard transcript.names.count > 1, transcript.names.indices.contains(i) else { return }
        playback.pause()
        speakerMerge = SpeakerMerge(id: i)
    }
    private func find(_ direction: Int) {
        let hits = matches
        guard !hits.isEmpty else { return }
        let here = selected ?? -1
        if let i = direction > 0
            ? hits.first(where: { $0 > here }) ?? hits.first : hits.last(where: { $0 < here }) ?? hits.last
        {
            playback.pause()
            select(i)
        }
    }
    private func commit(_ edited: Transcript) {
        var copy = edited
        copy.removeEmptyUnassignedTrack()
        guard copy != transcript else { return }
        var revision = record
        revision.transcript = copy
        _ = apply(record, revision: revision, immediate: false)
    }
    private func apply(_ original: Recording, revision: Recording, immediate: Bool) -> Bool {
        var next = revision
        next.minutesStale = original.minutes != nil
        guard studio.edit(original, revision: next, immediate: immediate) else { return false }
        playback.previous.append(original)
        playback.future.removeAll()
        if playback.previous.count > 30 { playback.previous.removeFirst() }
        selected =
            next.transcript.index(at: playback.at) ?? min(selected ?? 0, max(0, next.transcript.phrases.count - 1))
        return true
    }
    private func undo() {
        guard let copy = playback.previous.last, studio.edit(record, revision: copy, immediate: true) else {
            return
        }
        playback.future.append(record)
        playback.previous.removeLast()
        selected = copy.transcript.index(at: playback.at)
    }
    private func redo() {
        guard let copy = playback.future.last, studio.edit(record, revision: copy, immediate: true) else { return }
        playback.previous.append(record)
        playback.future.removeLast()
        selected = copy.transcript.index(at: playback.at)
    }
    private func split() {
        playback.pause()
        var copy = transcript
        do {
            try copy.split(at: playback.at)
            commit(copy)
        } catch { notice = error.localizedDescription }
    }
    private func merge() {
        guard let selection else {
            pick(.begin)
            return
        }
        guard let request = PhraseMerge(selection, in: transcript) else { return }
        playback.pause()
        if request.requiresConfirmation { pendingMerge = request } else { mergeConfirmed(request) }
    }
    private func mergeConfirmed(_ request: PhraseMerge) {
        guard var copy = request.result(for: transcript) else { return }
        copy.removeEmptyUnassignedTrack()
        var revision = record
        revision.transcript = copy
        guard apply(record, revision: revision, immediate: true) else { return }
        Measurements.shared.begin(.mergePhrases).end()
        selection = nil
        let merged = copy.phrases[request.range.lowerBound]
        if playback.at < merged.start || playback.at >= merged.end { playback.seek(merged.start) }
        selected = request.range.lowerBound
    }
}

private final class ScrollHandle {
    weak var view: NSView?
}
private struct ScrollAnchor: NSViewRepresentable {
    let handle: ScrollHandle
    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        handle.view = view
        return view
    }
    func updateNSView(_ view: NSView, context: Context) {}
}

private struct SpeakerMergeSheet: View {
    @Environment(\.dismiss) private var dismiss
    let source: Int
    let transcript: Transcript
    let commit: (Transcript) -> Void
    @State private var target: Int?

    init(source: Int, transcript: Transcript, commit: @escaping (Transcript) -> Void) {
        self.source = source
        self.transcript = transcript
        self.commit = commit
        let others = transcript.names.indices.filter { $0 != source }
        _target = State(initialValue: others.count == 1 ? others.first : nil)
    }

    private var preview: (result: Transcript, index: Int)? {
        var copy = transcript
        guard let target, let index = copy.mergeSpeaker(source, into: target, manual: true) else { return nil }
        return (copy, index)
    }

    var body: some View {
        let merged = preview
        VStack(alignment: .leading, spacing: 16) {
            Grid(alignment: .leading, horizontalSpacing: 18, verticalSpacing: 12) {
                GridRow {
                    Text(localized("Дорожка"))
                    Text(transcript.label(source)).font(.headline).lineLimit(2).help(transcript.label(source))
                }
                GridRow {
                    Text(localized("Объединить с"))
                    Picker(localized("Объединить с"), selection: $target) {
                        Text(localized("Выберите дорожку")).tag(nil as Int?)
                        ForEach(transcript.names.indices.filter { $0 != source }, id: \.self) { i in
                            Text(
                                localized(
                                    "\(transcript.label(i)) · Реплик: \(transcript.phrases.filter { $0.speaker == i }.count)"
                                )
                            )
                            .tag(Optional(i))
                        }
                    }.labelsHidden().frame(maxWidth: .infinity)
                }
            }
            Divider()
            if let merged {
                let i = merged.index
                Text(
                    localized(
                        "Останется «\(merged.result.label(i))». Реплик: \(merged.result.phrases.filter { $0.speaker == i }.count)."
                    )
                )
                .font(.headline).fixedSize(horizontal: false, vertical: true)
            }
            Text(
                localized(
                    "Текст и таймкоды всех реплик сохранятся. Отменить объединение можно с помощью ⌘Z, пока запись открыта."
                )
            )
            .foregroundStyle(Color.detailInk).fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button(localized("Отмена")) { dismiss() }
                Button(localized("Объединить")) {
                    if let merged {
                        commit(merged.result)
                        dismiss()
                    }
                }.keyboardShortcut(.defaultAction).disabled(merged == nil)
            }
        }.padding(22).panelTitle(localized("Объединить спикеров")) { dismiss() }
    }
}

private struct PhraseEditor: View {
    @Environment(\.dismiss) var dismiss
    @State var phrase: Phrase
    let transcript: Transcript
    let duration: Double
    let save: (Phrase) -> Void
    @State private var start: String
    @State private var end: String
    init(phrase: Phrase, transcript: Transcript, duration: Double, save: @escaping (Phrase) -> Void) {
        self.phrase = phrase
        self.transcript = transcript
        self.duration = duration
        self.save = save
        _start = State(initialValue: Self.seconds(phrase.start))
        _end = State(initialValue: Self.seconds(phrase.end))
    }
    private static func seconds(_ value: Double) -> String {
        String(format: "%.3f", locale: InterfaceLanguage.current.locale, value)
    }
    private var result: Phrase? {
        guard let i = transcript.phrases.firstIndex(where: { $0.id == phrase.id }),
            let a = Double(start.replacingOccurrences(of: ",", with: ".")),
            let b = Double(end.replacingOccurrences(of: ",", with: "."))
        else { return nil }
        if start == Self.seconds(phrase.start), end == Self.seconds(phrase.end) { return phrase }
        guard a.isFinite, b.isFinite, b - a >= 0.12 - 0.000001,
            a >= (i == 0 ? 0 : transcript.phrases[i - 1].end),
            b <= (i + 1 == transcript.phrases.count ? duration : transcript.phrases[i + 1].start)
        else { return nil }
        var edited = phrase
        edited.start = a
        edited.end = b
        edited.wordStarts = nil
        return edited
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 20) {
                VStack(alignment: .leading, spacing: 5) {
                    Text(localized("Начало, с")).foregroundStyle(Color.detailInk)
                    TextField(localized("Начало, с"), text: $start)
                }
                VStack(alignment: .leading, spacing: 5) {
                    Text(localized("Конец, с")).foregroundStyle(Color.detailInk)
                    TextField(localized("Конец, с"), text: $end)
                }
            }.monospacedDigit().textFieldStyle(.roundedBorder)
            if result == nil {
                Text(localized("Проверьте время: минимум 0,12 с, без пересечения с соседними репликами."))
                    .font(.callout).foregroundStyle(Color.errorInk)
            }
            TextEditor(text: $phrase.text).font(.system(size: 16)).padding(6).frame(height: 140).background(
                .background, in: RoundedRectangle(cornerRadius: 8))
            if !transcript.names.isEmpty {
                Picker(localized("Спикер"), selection: $phrase.speaker) {
                    ForEach(transcript.names.indices, id: \.self) { i in Text(transcript.label(i)).tag(i) }
                }
            }
            HStack {
                Spacer()
                Button(localized("Отмена")) { dismiss() }
                Button(localized("Сохранить")) { if let result { save(result) } }.keyboardShortcut(.defaultAction)
                    .disabled(
                        result == nil || phrase.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }.padding(22).panelTitle(localized("Правка реплики")) { dismiss() }
    }
}
