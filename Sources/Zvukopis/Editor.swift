import AVKit
import SwiftUI
import ZvukCore

final class Playback: ObservableObject {
    let player: AVPlayer
    let duration: Double
    @Published var at: Double
    @Published var playing = false
    @Published var speed: Float = 1
    @Published var muted = false
    @Published var follows = true
    private var observer: Any?
    init(url: URL, duration: Double, at: Double) {
        player = AVPlayer(url: url)
        self.duration = duration
        self.at = at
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
        if at >= duration - 0.05 { seek(0) }
        playing = true
        player.playImmediately(atRate: speed)
    }
    func seek(_ time: Double) {
        at = min(duration, max(0, time))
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
private struct MovieMonitor: View {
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

private enum SectionTab: String, CaseIterable {
    case text = "Текст"
    case speakers = "Спикеры"
    case minutes = "Протокол"
    case chat = "Чат"
}
private struct SpeakerMerge: Identifiable {
    let id: Int
}
struct Editor: View {
    @EnvironmentObject var studio: Studio
    let record: Recording
    let delete: () -> Void
    @StateObject private var playback: Playback
    @State private var tab: SectionTab
    @State private var selected: Int?
    @State private var wave = Data()
    @State private var previous = [Recording]()
    @State private var reanalyzing = false
    @State private var showVoices = false
    @State private var editPhrase: Phrase?
    @State private var rename: Int?
    @State private var name = ""
    @State private var search = ""
    @State private var reviewingMinutes = false
    @State private var notice = ""
    @State private var searchOpen = false
    @State private var confirmMerge = false
    @State private var speakerMerge: SpeakerMerge?
    @State private var expanded = false
    @FocusState private var focusSearch: Bool
    init(record: Recording, url: URL, at: Double, assistant: AssistantTarget?, delete: @escaping () -> Void) {
        self.record = record
        self.delete = delete
        let initial: SectionTab = record.wantsMinutes && record.minutes == nil ? .minutes : .text
        _tab = State(initialValue: at > 0 ? .text : assistant.map { $0.isChat ? .chat : .minutes } ?? initial)
        _selected = State(initialValue: record.transcript.index(at: at) ?? 0)
        _playback = StateObject(wrappedValue: Playback(url: url, duration: record.media?.duration ?? 1, at: at))
    }
    private var transcript: Transcript { record.transcript }
    private var lines: [Phrase] { transcript.phrases }
    private var matches: [Int] { lines.indices.filter { lines[$0].text.localizedCaseInsensitiveContains(search) } }
    var body: some View {
        VStack(spacing: 0) {
            HSplitView {
                preview.frame(minWidth: 340, idealWidth: 520, maxWidth: expanded ? .infinity : 720)
                if !expanded {
                    Group {
                        switch tab {
                        case .text: text
                        case .speakers: speakers
                        case .minutes: minutes
                        case .chat: RecordingChat(record: record, jump: jumpToSource)
                        }
                    }.frame(minWidth: 405, maxWidth: .infinity, maxHeight: .infinity)
                }
            }.frame(maxHeight: .infinity)
            Divider()
            TimelinePanel(
                player: playback, wave: wave, transcript: transcript, selected: selected,
                canUndo: !previous.isEmpty,
                select: select, commit: commit, split: split, merge: merge, undo: undo,
                renameSpeaker: renameSpeaker, mergeSpeaker: beginSpeakerMerge)
        }
        .navigationTitle(record.title)
        .navigationSubtitle(
            studio.library.projects.first(where: { $0.id == record.projectID })?.name ?? "Без проекта"
        )
        .toolbar {
            ToolbarItem(placement: .navigation) {
                Button {
                    studio.show(.all)
                } label: {
                    Image(systemName: "chevron.left")
                }.help("Все записи")
            }
            ToolbarItem(placement: .principal) {
                Picker("Раздел", selection: $tab) {
                    ForEach(SectionTab.allCases, id: \.self) { item in Text(item.rawValue).tag(item) }
                }.pickerStyle(.segmented).labelsHidden().frame(width: 326)
            }
            ToolbarItemGroup(placement: .primaryAction) {
                Button {
                    tab = .text
                    expanded = false
                    searchOpen.toggle()
                    focusSearch = searchOpen
                } label: {
                    Label("Найти", systemImage: "magnifyingglass")
                }.keyboardShortcut("f")
                Menu {
                    Button("Название и проект…") { studio.sheet = .rename(record.id) }
                    Button(record.capture == nil ? "Оригинал и копия…" : "Файл встречи…") {
                        studio.sheet = .source(record.id)
                    }
                    Divider()
                    Button("Удалить запись…", role: .destructive, action: delete)
                        .disabled(record.status == .queued || record.status.working)
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                Button {
                    studio.sheet = .export(record.id)
                } label: {
                    Label("Экспорт", systemImage: "square.and.arrow.up").labelStyle(.titleAndIcon)
                }.keyboardShortcut("e").disabled(lines.isEmpty)
            }
        }
        .onChange(of: tab) { _, _ in expanded = false }
        #if DEBUG
            .onReceive(Capture.editorAction) { action in
                guard Capture.target != nil else { return }
                switch action {
                case .speakers: tab = .speakers
                case .merge: beginSpeakerMerge(1)
                case .undo: undo()
                case .reanalyze: reanalyzing = true
                case .voices: showVoices = true
                case .dismissVoices: showVoices = false
                case .chat: tab = .chat
                case .minutes: tab = .minutes
                }
            }
        #endif
        .onChange(of: studio.sheet?.id) { _, id in if id != nil { playback.pause() } }
        .onChange(of: record.media?.filename) { _, _ in
            guard let file = studio.storage.copy(record) else { return }
            let time = playback.at
            playback.pause()
            playback.player.replaceCurrentItem(with: AVPlayerItem(url: file))
            playback.seek(time)
        }
        .onChange(of: playback.at) { _, time in
            if let i = transcript.index(at: time), i != selected { selected = i }
        }
        .onDisappear {
            playback.pause()
            studio.persist()
        }
        .task(id: record.id) {
            let url = studio.storage.wave(record.id)
            wave = await Task.detached { (try? Data(contentsOf: url, options: .mappedIfSafe)) ?? Data() }.value
        }
        .sheet(item: $editPhrase) { phrase in
            PhraseEditor(phrase: phrase, transcript: transcript) { value in
                if let i = lines.firstIndex(where: { $0.id == value.id }) {
                    var copy = transcript
                    copy.phrases[i] = value
                    if value.speaker != lines[i].speaker { copy.phrases[i].manualSpeaker = true }
                    commit(copy)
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
        .alert("Имя спикера", isPresented: Binding(get: { rename != nil }, set: { if !$0 { rename = nil } })) {
            TextField("Имя", text: $name)
            Button("Сохранить") {
                guard let i = rename else { return }
                var copy = transcript
                let value = name.trimmingCharacters(in: .whitespacesAndNewlines)
                guard value != Transcript.unassignedLabel || copy.isUnassigned(i) else {
                    notice = "«Без подписи» обозначает реплики, где голос не определён. Введите другое имя."
                    return
                }
                copy.names[i] = value
                commit(copy)
            }
            Button("Отмена", role: .cancel) {}
        } message: {
            Text("Имя изменится во всех репликах этой записи.")
        }
        .confirmationDialog(
            "Объединить реплики разных спикеров?", isPresented: $confirmMerge, titleVisibility: .visible
        ) {
            Button("Оставить первого спикера") { mergeConfirmed() }
            Button("Отмена", role: .cancel) {}
        }
        .alert("Редактор", isPresented: Binding(get: { !notice.isEmpty }, set: { if !$0 { notice = "" } })) {
            Button("OK") { notice = "" }
        } message: {
            Text(notice)
        }
    }

    private var preview: some View {
        VStack(spacing: 16) {
            Spacer(minLength: 0)
            Group {
                if record.media?.video == true {
                    MovieMonitor(playback: playback).id(record.media?.filename)
                } else {
                    AudioPreview(wave: wave, progress: playback.at / playback.duration)
                }
            }.clipShape(RoundedRectangle(cornerRadius: 10))
                .contentShape(Rectangle()).onTapGesture { toggle() }
                .overlay(alignment: .bottomTrailing) {
                    Button {
                        expanded.toggle()
                    } label: {
                        Image(
                            systemName: expanded
                                ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right"
                        )
                        .foregroundStyle(.white).frame(width: 30, height: 30).background(
                            .black.opacity(0.5), in: RoundedRectangle(cornerRadius: 7))
                    }.buttonStyle(.plain).padding(10).help("Изменить размер плеера")
                }.frame(maxWidth: .infinity)
            HStack(spacing: 9) {
                Button {
                    playback.seek(playback.at - 5)
                } label: {
                    Image(systemName: "gobackward.5")
                }.help("Назад на 5 секунд")
                Button {
                    toggle()
                } label: {
                    Image(systemName: playback.playing ? "pause.fill" : "play.fill").frame(width: 23)
                }.keyboardShortcut(.space, modifiers: [])
                Button {
                    playback.seek(playback.at + 5)
                } label: {
                    Image(systemName: "goforward.5")
                }.help("Вперёд на 5 секунд")
                HStack(spacing: 5) {
                    Text(clock(playback.at)).font(.body.bold()).monospacedDigit()
                    Text("/  " + clock(playback.duration)).foregroundStyle(Color.detailInk).font(.body)
                        .monospacedDigit()
                }.lineLimit(1).minimumScaleFactor(0.82)
                Spacer(minLength: 4)
                Menu {
                    ForEach([0.5, 0.75, 1, 1.25, 1.5, 2] as [Float], id: \.self) { speed in
                        Button("\(speed.formatted())×") {
                            playback.speed = speed
                            if playback.playing { playback.play() }
                        }
                    }
                } label: {
                    Text("\(playback.speed.formatted())×")
                }.menuStyle(.borderlessButton).fixedSize().font(.body)
                Button {
                    playback.muted.toggle()
                    playback.player.isMuted = playback.muted
                } label: {
                    Image(systemName: playback.muted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                }.help("Звук")
            }.font(.system(size: 18)).buttonStyle(.plain)
            Divider()
            HStack {
                Button {
                    playback.follows.toggle()
                } label: {
                    Label(
                        playback.follows ? "Следить за текстом" : "К текущей реплике",
                        systemImage: "arrow.up.and.down.text.horizontal")
                }.foregroundStyle(Color.actionInk)
                Spacer()
                Button(record.capture == nil ? "Оригинал и копия" : "Файл встречи") {
                    studio.sheet = .source(record.id)
                }.foregroundStyle(Color.detailInk)
            }.buttonStyle(.plain)
            Spacer(minLength: 0)
        }.padding(20).background(Color(nsColor: .windowBackgroundColor))
    }
    @ViewBuilder private var text: some View {
        if record.capture != nil && lines.isEmpty {
            ContentUnavailableView {
                Label(
                    record.status.working || record.status == .queued
                        ? record.status.rawValue : "Встреча сохранена",
                    systemImage: record.media?.video == true ? "video" : "waveform")
            } description: {
                Text(
                    record.failure
                        ?? (record.canTranscribeCapture
                            ? "Можно посмотреть запись, сохранить MP4 или получить текст на этом Mac."
                            : "Запись можно воспроизвести, пока готовится текст."))
            } actions: {
                if record.canTranscribeCapture {
                    Button("Расшифровать…") { studio.transcribeCapture(record) }.buttonStyle(.borderedProminent)
                } else if record.status.working || record.status == .queued {
                    if studio.working == record.id { ProgressView(value: studio.fraction).frame(width: 160) }
                    Button("Остановить расшифровку") { studio.cancel(record.id) }
                }
                Button("Файл встречи…") { studio.sheet = .source(record.id) }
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
                        TextField("Найти в расшифровке", text: $search).focused($focusSearch).onSubmit { find(1) }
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
                            Divider().padding(.horizontal, 15)
                        }
                    }.padding(9)
                }
                .onReceive(NotificationCenter.default.publisher(for: NSScrollView.willStartLiveScrollNotification))
                { _ in
                    if playback.playing { playback.follows = false }
                }
                .onChange(of: selected, initial: true) { _, i in
                    if playback.follows, let i { reader.scrollTo(i, anchor: UnitPoint(x: 0.5, y: 0.35)) }
                }
                .onChange(of: playback.follows) { _, enabled in
                    if enabled, let i = selected { reader.scrollTo(i, anchor: .center) }
                }
            }
        }
    }
    private func phraseView(_ p: Phrase, _ index: Int) -> some View {
        HStack(alignment: .top, spacing: 16) {
            Button {
                listen(index)
            } label: {
                VStack(spacing: 8) {
                    Text(clock(p.start)).font(.system(size: 13, weight: .medium)).monospacedDigit()
                    if selected == index { Image(systemName: "waveform") }
                }.frame(width: 60, alignment: .leading).fixedSize()
            }.buttonStyle(.plain).foregroundStyle(selected == index ? Color.actionInk : .detailInk)
            VStack(alignment: .leading, spacing: 6) {
                if !transcript.names.isEmpty {
                    ViewThatFits(in: .horizontal) {
                        speakerMenu(p, index).fixedSize()
                        speakerMenu(p, index)
                    }
                    .lineLimit(1).truncationMode(.tail)
                }
                Text(p.text).font(.system(size: 16)).lineSpacing(4).frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle()).onTapGesture { listen(index) }.help("Воспроизвести с этой реплики")
            }.frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
            Button {
                playback.pause()
                select(index)
                editPhrase = p
            } label: {
                Image(systemName: "pencil")
            }
            .buttonStyle(.plain).foregroundStyle(Color.detailInk).fixedSize().help("Исправить реплику")
        }.padding(.vertical, 16).padding(.horizontal, 12)
            .background(
                selected == index
                    ? Color.accentColor.opacity(0.12)
                    : !search.isEmpty && p.text.localizedCaseInsensitiveContains(search)
                        ? Color.yellow.opacity(0.15) : Color.clear, in: RoundedRectangle(cornerRadius: 9)
            )
            .contextMenu {
                Button("Скопировать") { copyToClipboard(p.text) }
                Button("Изменить…") {
                    playback.pause()
                    editPhrase = p
                }
            }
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
                Button("Разрешить автоматическую разметку") {
                    var copy = transcript
                    copy.phrases[index].manualSpeaker = nil
                    commit(copy)
                }
            }
            Button("Изменить имя…") { renameSpeaker(p.speaker) }
            if transcript.names.count > 1 {
                Button("Объединить спикеров…") { beginSpeakerMerge(p.speaker) }
            }
        } label: {
            // AppKit preserves the attributed title when the menu label is a Text.
            Text(name).font(.headline).foregroundStyle(
                transcript.isUnassigned(p.speaker) ? Color.detailInk : .speakerInk(p.speaker))
        }
        .menuStyle(.borderlessButton)
        .help(name)
        .accessibilityLabel("Спикер: \(name)")
    }
    private var speakers: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Button(transcript.names.isEmpty ? "Определить спикеров…" : "Разметить заново…") {
                    playback.pause()
                    reanalyzing = true
                }.disabled(lines.isEmpty)
                Spacer(minLength: 0)
                Button("Знакомые голоса…") {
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
                "Спикеры не разделены", systemImage: "person.2",
                description: Text("Определите голоса по сохранённой копии. Текст и время реплик сохранятся."))
        } else {
            let people = transcript.names.indices.filter { !transcript.isUnassigned($0) }
            List {
                if !people.isEmpty {
                    Section("Спикеров: \(people.count)") {
                        ForEach(people, id: \.self) { i in speakerRow(i) }
                    }
                }
                if let index = transcript.names.firstIndex(of: Transcript.unassignedLabel) {
                    Section("Голос не определён") {
                        speakerRow(index)
                        Text(
                            "Проверьте автора каждой реплики в тексте. Если все реплики принадлежат одному человеку, объедините дорожки."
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
                Text("\(clock(rows.reduce(0){$0+$1.end-$1.start})) · Реплик: \(rows.count)")
                    .foregroundStyle(Color.detailInk).monospacedDigit().font(.callout)
            }
            Spacer(minLength: 2)
            Button {
                if let n = lines.firstIndex(where: { $0.speaker == i }) {
                    tab = .text
                    listen(n)
                }
            } label: {
                Label("Прослушать: \(title)", systemImage: "play.circle").labelStyle(.iconOnly)
            }.disabled(rows.isEmpty).help("Слушать с первой реплики")
            Button {
                renameSpeaker(i)
            } label: {
                Label("Изменить имя: \(title)", systemImage: "pencil").labelStyle(.iconOnly)
            }.help("Изменить имя")
            if transcript.names.count > 1 {
                Button("Объединить…") { beginSpeakerMerge(i) }.fixedSize()
                    .help("Объединить все реплики этой дорожки с другой")
                    .accessibilityLabel("Объединить с другим спикером: \(title)")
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
                    Text("Предыдущий протокол").font(.headline)
                } else {
                    Button("Собрать заново…") { reviewingMinutes = true }
                }
                Spacer(minLength: 6)
                Button("Скопировать") { copyToClipboard(data.text) }
            }
            let source = [data.provider?.rawValue, data.settings?.label].compactMap { $0 }.joined(separator: " · ")
            if !source.isEmpty {
                Text(source).font(.callout).foregroundStyle(Color.detailInk)
            }
            if record.minutesStale {
                Label(
                    "Текст изменён после составления протокола.", systemImage: "exclamationmark.triangle"
                ).foregroundStyle(.orange)
            }
            Text("Кратко").font(.title2.bold())
            Text(data.summary).textSelection(.enabled)
            if !data.decisions.isEmpty {
                Text("Решения").font(.title2.bold())
                ForEach(data.decisions.indices, id: \.self) { i in
                    Text("• " + data.decisions[i]).textSelection(.enabled)
                    evidence(data, kind: "decision", index: i)
                }
            }
            if !data.tasks.isEmpty {
                Text("Задачи").font(.title2.bold())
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
            playback.follows = true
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
    private func renameSpeaker(_ i: Int) {
        guard transcript.names.indices.contains(i) else { return }
        rename = i
        name = transcript.isUnassigned(i) ? "" : transcript.names[i]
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
        previous.append(original)
        if previous.count > 30 { previous.removeFirst() }
        selected =
            next.transcript.index(at: playback.at) ?? min(selected ?? 0, max(0, next.transcript.phrases.count - 1))
        return true
    }
    private func undo() {
        guard let copy = previous.last, studio.edit(record, revision: copy, immediate: true) else { return }
        previous.removeLast()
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
        playback.pause()
        guard let i = selected, i + 1 < lines.count else {
            notice = "Следующей реплики нет."
            return
        }
        if lines[i].speaker != lines[i + 1].speaker { confirmMerge = true } else { mergeConfirmed() }
    }
    private func mergeConfirmed() {
        guard let i = selected else { return }
        var copy = transcript
        copy.merge(i)
        commit(copy)
    }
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
                    Text("Дорожка")
                    Text(transcript.label(source)).font(.headline).lineLimit(2).help(transcript.label(source))
                }
                GridRow {
                    Text("Объединить с")
                    Picker("Объединить с", selection: $target) {
                        Text("Выберите дорожку").tag(nil as Int?)
                        ForEach(transcript.names.indices.filter { $0 != source }, id: \.self) { i in
                            Text(
                                "\(transcript.label(i)) · Реплик: \(transcript.phrases.filter { $0.speaker == i }.count)"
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
                    "Останется «\(merged.result.label(i))». Реплик: \(merged.result.phrases.filter { $0.speaker == i }.count)."
                )
                .font(.headline).fixedSize(horizontal: false, vertical: true)
            }
            Text(
                "Текст и таймкоды всех реплик сохранятся. Отменить объединение можно с помощью ⌘Z, пока запись открыта."
            )
            .foregroundStyle(Color.detailInk).fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button("Отмена") { dismiss() }
                Button("Объединить") {
                    if let merged {
                        commit(merged.result)
                        dismiss()
                    }
                }.keyboardShortcut(.defaultAction).disabled(merged == nil)
            }
        }.padding(22).panelTitle("Объединить спикеров") { dismiss() }
    }
}

private struct PhraseEditor: View {
    @Environment(\.dismiss) var dismiss
    @State var phrase: Phrase
    let transcript: Transcript
    let save: (Phrase) -> Void
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("\(clock(phrase.start,milliseconds:true)) – \(clock(phrase.end,milliseconds:true))")
                .monospacedDigit().foregroundStyle(.secondary)
            TextEditor(text: $phrase.text).font(.system(size: 16)).padding(6).frame(height: 140).background(
                .background, in: RoundedRectangle(cornerRadius: 8))
            if !transcript.names.isEmpty {
                Picker("Спикер", selection: $phrase.speaker) {
                    ForEach(transcript.names.indices, id: \.self) { i in Text(transcript.label(i)).tag(i) }
                }
            }
            HStack {
                Spacer()
                Button("Сохранить") { save(phrase) }.keyboardShortcut(.defaultAction).disabled(
                    phrase.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }.padding(22).panelTitle("Правка реплики") { dismiss() }
    }
}
