import AVFoundation
import SwiftUI
import ZvukCore

@MainActor private final class SpeakerWork: ObservableObject {
    @Published var progress = 0.0
    @Published var error: String?
    @Published private(set) var busy = false
    @Published private(set) var cancelling = false
    private var task: Task<Void, Never>?
    private var runID = UUID()

    func run(
        _ studio: Studio, action: @escaping @MainActor (@escaping SpeakerAnalysis.Progress) async throws -> Void
    ) {
        guard !busy else { return }
        progress = 0
        error = nil
        let id = UUID()
        runID = id
        task = studio.runLocalJob {
            defer {
                self.task = nil
                self.cancelling = false
                self.busy = false
            }
            do {
                try Task.checkCancellation()
                try await action { fraction in
                    Task { @MainActor in
                        guard self.busy, self.runID == id else { return }
                        self.progress = max(self.progress, fraction)
                    }
                }
            } catch {
                if !Task.isCancelled && !(error is CancellationError) {
                    self.error = AppFailure.message(error, during: .voices)
                }
            }
        }
        busy = task != nil
        if !busy { error = localized("Дождитесь завершения обработки или загрузки моделей.") }
    }

    func cancel() {
        guard let task else { return }
        cancelling = true
        task.cancel()
    }
}

/// Short previews use a separate AVPlayer so the editor's position stays put.
@MainActor private final class VoicePreview: ObservableObject {
    @Published var active: UUID?
    private let player = AVPlayer()
    private var observer: NSObjectProtocol?

    func toggle(_ phrase: Phrase, url: URL) {
        let wasActive = active == phrase.id
        stop()
        if wasActive { return }
        let item = AVPlayerItem(url: url)
        item.forwardPlaybackEndTime = CMTime(seconds: SpeakerAnalysis.sampleEnd(phrase), preferredTimescale: 16000)
        active = phrase.id
        observer = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                if self?.active == phrase.id { self?.stop() }
            }
        }
        player.replaceCurrentItem(with: item)
        player.seek(
            to: CMTime(seconds: phrase.start, preferredTimescale: 16000), toleranceBefore: .zero,
            toleranceAfter: .zero)
        player.play()
    }
    func stop() {
        player.pause()
        player.replaceCurrentItem(with: nil)
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
        active = nil
    }
}

private struct SampleButton: View {
    @ObservedObject var preview: VoicePreview
    let phrase: Phrase
    let url: URL?
    var body: some View {
        let on = preview.active == phrase.id
        Button {
            if let url { preview.toggle(phrase, url: url) }
        } label: {
            Label(clock(phrase.start), systemImage: on ? "stop.circle.fill" : "play.circle")
                .monospacedDigit().foregroundStyle(Color.actionInk)
        }.buttonStyle(.plain).disabled(url == nil).fixedSize()
            .accessibilityLabel(on ? localized("Остановить") : localized("Прослушать с \(clock(phrase.start))"))
            .help(on ? localized("Остановить") : localized("Прослушать до 8 секунд"))
    }
}

struct SpeakerAnalysisSheet: View {
    @EnvironmentObject private var studio: Studio
    @Environment(\.dismiss) private var dismiss
    @StateObject private var work = SpeakerWork()
    @StateObject private var preview = VoicePreview()
    @State private var count: Int?
    @State private var preserve = true
    @State private var proposal: SpeakerProposal?
    @State private var selected = Set<Int>()
    let record: Recording
    let apply: (Recording, Transcript, Int?) -> Bool

    init(record: Recording, apply: @escaping (Recording, Transcript, Int?) -> Bool) {
        self.record = record
        self.apply = apply
        _count = State(initialValue: record.speakerCount)
    }
    private var title: String {
        record.transcript.names.isEmpty ? localized("Определить спикеров") : localized("Разметить спикеров заново")
    }
    private var needsModel: Bool { count != 1 && !studio.installed.contains(.voices) }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            if work.busy {
                Text(
                    work.cancelling
                        ? localized("Отменяем анализ…")
                        : work.progress < 0.12
                            ? localized("Извлекаем звук из копии…") : localized("Определяем голоса…"))
                ProgressView(value: work.progress).accessibilityLabel(localized("Анализ голосов"))
            } else if let proposal {
                review(proposal)
            } else {
                Text(
                    localized(
                        "Приложение проверит, кто говорит в каждой реплике, по копии на Mac. Текст, таймкоды и видео сохранятся."
                    )
                )
                .fixedSize(horizontal: false, vertical: true)
                HStack {
                    Text(localized("Число спикеров"))
                    Spacer()
                    Picker(localized("Число спикеров"), selection: $count) {
                        Text(localized("Автоматически")).tag(nil as Int?)
                        ForEach(Recording.speakerCounts, id: \.self) { n in Text("\(n)").tag(Optional(n)) }
                    }.labelsHidden().frame(width: 180)
                }
                if record.transcript.phrases.contains(where: { $0.manualSpeaker == true }) {
                    Toggle(localized("Сохранить назначенных вручную спикеров"), isOn: $preserve)
                    if !preserve {
                        Text(localized("Если применить результат, ручные назначения будут сброшены."))
                            .foregroundStyle(
                                Color.errorInk)
                    }
                }
                if needsModel {
                    Text(localized("Установите «Разделение по спикерам» в разделе «Модели».")).foregroundStyle(
                        Color.detailInk)
                } else if !studio.canAnalyze {
                    Text(localized("Дождитесь завершения обработки или загрузки моделей.")).foregroundStyle(
                        Color.detailInk)
                } else {
                    Text(localized("Перед сохранением можно прослушать изменённые реплики.")).foregroundStyle(
                        Color.detailInk)
                }
            }
            if let error = work.error {
                Text(error).foregroundStyle(Color.errorInk).fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                if work.busy {
                    Spacer()
                    Button(localized("Отменить анализ")) { work.cancel() }.disabled(work.cancelling)
                } else {
                    if proposal != nil {
                        Button(localized("К параметрам")) {
                            preview.stop()
                            proposal = nil
                            work.error = nil
                        }
                    }
                    Spacer()
                    Button(localized("Отмена")) { close() }
                    if let proposal {
                        Button(
                            proposal.allowsSelection
                                ? localized("Применить (\(selected.count))") : localized("Применить")
                        ) {
                            guard proposal.original == record.transcript,
                                apply(record, proposal.accepting(selected), count)
                            else {
                                work.error = localized(
                                    "Не удалось применить изменения. Проверьте запись и повторите анализ.")
                                return
                            }
                            close()
                        }.keyboardShortcut(.defaultAction).disabled(
                            proposal.result == proposal.original || (proposal.allowsSelection && selected.isEmpty))
                    } else {
                        Button(localized("Начать анализ")) { run() }.keyboardShortcut(.defaultAction)
                            .disabled(needsModel || !studio.canAnalyze)
                    }
                }
            }
        }.padding(22).panelTitle(title) { close() }
            .interactiveDismissDisabled(work.busy)
            .onDisappear {
                work.cancel()
                preview.stop()
            }
    }
    private func close() {
        if work.busy {
            work.cancel()
        } else {
            preview.stop()
            dismiss()
        }
    }
    private func run() {
        work.run(studio) { report in
            let output = try await SpeakerAnalysis.reanalyze(
                record, storage: studio.storage, speakerCount: count, keepManual: preserve, progress: report)
            try Task.checkCancellation()
            selected = Set(output.changed)
            proposal = output
        }
    }
    @ViewBuilder private func review(_ item: SpeakerProposal) -> some View {
        Text(
            localized(
                "Спикеров: \(item.speakerCount) · Изменения в репликах: \(item.changed.count) из \(item.result.phrases.count)"
            )
        )
        .font(.headline).monospacedDigit()
        if let count, count != item.speakerCount {
            Text(localized("Задано: \(count). По записи и сохранённым правкам получилось: \(item.speakerCount)."))
                .foregroundStyle(Color.detailInk).fixedSize(horizontal: false, vertical: true)
        }
        if item.protectedCount > 0 {
            Text(localized("Сохранено ручных назначений: \(item.protectedCount).")).foregroundStyle(
                Color.detailInk)
        }
        if item.changed.isEmpty {
            Text(localized("Авторы реплик совпадают с текущей разметкой.")).foregroundStyle(Color.detailInk)
        } else {
            if item.allowsSelection {
                HStack {
                    Text(localized("Отметьте, где изменить автора.")).foregroundStyle(Color.detailInk)
                    Spacer()
                    Button(
                        selected.count == item.changed.count ? localized("Снять все") : localized("Выбрать все")
                    ) {
                        selected = selected.count == item.changed.count ? [] : Set(item.changed)
                    }
                }
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 10) {
                    ForEach(item.changed, id: \.self) { index in
                        let p = item.original.phrases[index]
                        let old =
                            item.original.names.isEmpty ? localized("Без подписи") : item.original.label(p.speaker)
                        let next = item.result.phrases[index].speaker
                        HStack(alignment: .top, spacing: 14) {
                            if item.allowsSelection {
                                Toggle(
                                    localized("Изменить автора в \(clock(p.start))"),
                                    isOn: Binding(
                                        get: { selected.contains(index) },
                                        set: { enabled in
                                            if enabled { selected.insert(index) } else { selected.remove(index) }
                                        }
                                    )
                                ).labelsHidden()
                            }
                            SampleButton(preview: preview, phrase: p, url: studio.storage.copy(record))
                            VStack(alignment: .leading, spacing: 4) {
                                HStack {
                                    Text(old).foregroundStyle(Color.detailInk)
                                    Image(systemName: "arrow.right").accessibilityLabel(localized("Станет"))
                                    Text(item.result.label(next)).fontWeight(.semibold)
                                        .foregroundStyle(
                                            item.result.isUnassigned(next) ? Color.detailInk : .speakerInk(next))
                                }.lineLimit(2)
                                Text(p.text).lineLimit(2).help(p.text)
                            }
                        }
                        Divider()
                    }
                }.padding(.trailing, 10)
            }.frame(height: 240)
        }
        if record.minutes != nil {
            Text(localized("Протокол останется прежним и будет отмечен как устаревший.")).foregroundStyle(
                Color.detailInk)
        }
    }
}

struct VoiceLibrarySheet: View {
    @EnvironmentObject private var studio: Studio
    @Environment(\.dismiss) private var dismiss
    @StateObject private var work = SpeakerWork()
    @StateObject private var preview = VoicePreview()
    @State private var library = VoiceLibrary()
    @State private var loaded = false
    @State private var enrolling: Int?
    @State private var selected = Set<UUID>()
    @State private var name = ""
    @State private var consent = false
    @State private var rename: VoiceProfile?
    @State private var remove: VoiceProfile?
    @State private var matches: [VoiceMatch]?
    @State private var accepted = Set<Int>()
    let record: Recording?
    let apply: ((Recording, Transcript) -> Bool)?
    init(record: Recording? = nil, apply: ((Recording, Transcript) -> Bool)? = nil) {
        self.record = record
        self.apply = apply
    }
    private var candidates: [Int] {
        guard let t = record?.transcript else { return [] }
        return t.names.indices.filter { !t.isUnassigned($0) }
    }
    private var title: String {
        if enrolling != nil { return localized("Запомнить голос") }
        if matches != nil { return localized("Проверить совпадения") }
        return localized("Знакомые голоса")
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            if work.busy {
                HStack(spacing: 12) {
                    ProgressView().controlSize(.small)
                    Text(
                        work.cancelling
                            ? localized("Отменяем анализ…")
                            : enrolling == nil
                                ? localized("Сравниваем голоса на Mac…")
                                : localized("Обрабатываем образцы на Mac…")
                    )
                }
            } else if let record, let speaker = enrolling {
                enrollment(record, speaker)
            } else if let record, let matches {
                review(record, matches)
            } else if loaded {
                contents
            }
            if let error = work.error {
                Text(error).foregroundStyle(Color.errorInk).fixedSize(horizontal: false, vertical: true)
            }
            actions
        }.padding(22).panelTitle(title) { close() }
            .interactiveDismissDisabled(work.busy)
            .onAppear {
                do {
                    library = try VoiceLibrary.load(in: studio.storage)
                    loaded = true
                } catch { work.error = AppFailure.message(error, during: .voices) }
            }
            #if DEBUG
                .onReceive(Capture.voiceAction) { action in
                    guard Capture.target != nil, let record, let first = candidates.first else { return }
                    switch action {
                    case .enroll: select(first, in: record)
                    case .match: findMatches(record)
                    }
                }
            #endif
            .onDisappear {
                work.cancel()
                preview.stop()
            }
            .alert(
                localized("Имя в библиотеке"),
                isPresented: Binding(get: { rename != nil }, set: { if !$0 { rename = nil } })
            ) {
                TextField(localized("Имя"), text: $name)
                Button(localized("Сохранить")) {
                    if let profile = rename { update { try $0.rename(profile.id, to: name) } }
                }
                Button(localized("Отмена"), role: .cancel) {}
            } message: {
                Text(localized("Подписи в существующих записях сохранятся."))
            }
            .confirmationDialog(
                localized("Удалить голос «\(remove?.name ?? "")»?"),
                isPresented: Binding(get: { remove != nil }, set: { if !$0 { remove = nil } }),
                titleVisibility: .visible
            ) {
                Button(localized("Удалить"), role: .destructive) {
                    if let profile = remove { update { $0.remove(profile.id) } }
                }
                Button(localized("Отмена"), role: .cancel) {}
            } message: {
                Text(
                    localized("Имя и признаки голоса будут удалены из библиотеки. Записи останутся без изменений.")
                )
            }
    }

    @ViewBuilder private var contents: some View {
        Text(
            localized(
                "Здесь хранятся имена и числовые признаки голосов. Аудио в библиотеку не копируется. Имена в расшифровке меняются только после подтверждения."
            )
        )
        .fixedSize(horizontal: false, vertical: true).foregroundStyle(Color.detailInk)
        if library.profiles.isEmpty {
            ContentUnavailableView(
                localized("Нет сохранённых голосов"), systemImage: "person.2",
                description: Text(localized("Добавьте голос из записи с разделёнными спикерами."))
            )
            .frame(height: 118)
        } else {
            List(library.profiles) { p in
                HStack(spacing: 10) {
                    Text(p.name).font(.headline).lineLimit(1).help(p.name)
                    Spacer()
                    Button(localized("Изменить имя…")) {
                        name = p.name
                        rename = p
                    }
                    Button {
                        remove = p
                    } label: {
                        Label(localized("Удалить голос \(p.name)"), systemImage: "trash").labelStyle(.iconOnly)
                    }
                    .help(localized("Удалить из библиотеки"))
                }.padding(.vertical, 4)
            }.frame(height: min(216, CGFloat(library.profiles.count) * 44 + 16))
        }
        if record != nil {
            if candidates.isEmpty {
                Text(localized("Сначала определите спикеров в записи.")).foregroundStyle(Color.detailInk)
            } else if !studio.installed.contains(.voices) {
                Text(
                    localized("Для сравнения и добавления установите «Разделение по спикерам» в разделе «Модели».")
                )
                .foregroundStyle(Color.detailInk).fixedSize(horizontal: false, vertical: true)
            } else if !studio.canAnalyze {
                Text(localized("Дождитесь завершения обработки или загрузки моделей.")).foregroundStyle(
                    Color.detailInk)
            }
        }
    }

    @ViewBuilder private func enrollment(_ r: Recording, _ speaker: Int) -> some View {
        let examples = SpeakerAnalysis.examples(for: speaker, in: r.transcript)
        Picker(localized("Спикер"), selection: Binding(get: { speaker }, set: { select($0, in: r) })) {
            ForEach(candidates, id: \.self) { i in Text(r.transcript.label(i)).tag(i) }
        }
        TextField(localized("Имя в библиотеке"), text: $name).textFieldStyle(.roundedBorder)
        if examples.isEmpty {
            Text(localized("Нет реплик от 2 секунд. Выберите другую дорожку.")).foregroundStyle(Color.detailInk)
        } else {
            Text(localized("Оставьте фрагменты, где говорит только этот человек.")).font(.headline)
            ForEach(examples) { p in
                HStack(spacing: 12) {
                    Toggle(localized("Использовать \(clock(p.start))"), isOn: membership(p.id, in: $selected))
                        .labelsHidden()
                    SampleButton(preview: preview, phrase: p, url: studio.storage.copy(r))
                    Text(p.text).lineLimit(2).help(p.text)
                    Spacer(minLength: 0)
                }
            }
        }
        Divider()
        Text(
            localized(
                "Для сравнения с другими записями сохранятся имя и признаки голоса на этом Mac. Они останутся в библиотеке и после удаления записи."
            )
        )
        .font(.callout).foregroundStyle(Color.detailInk).fixedSize(horizontal: false, vertical: true)
        Toggle(localized("У меня есть согласие на сохранение этого голоса"), isOn: $consent)
    }
    @ViewBuilder private func review(_ r: Recording, _ results: [VoiceMatch]) -> some View {
        if results.isEmpty {
            Text(localized("Новых уверенных совпадений нет. Имена остались прежними.")).fixedSize(
                horizontal: false, vertical: true)
        } else {
            Text(
                localized("Прослушайте фрагменты и отметьте верные имена. Изменятся только подписи в этой записи.")
            )
            .fixedSize(horizontal: false, vertical: true)
            ScrollView {
                VStack(spacing: 14) {
                    ForEach(results) { item in
                        HStack(spacing: 12) {
                            Toggle(
                                localized("Применить имя \(item.name)"), isOn: membership(item.id, in: $accepted)
                            )
                            .labelsHidden()
                            SampleButton(preview: preview, phrase: item.sample, url: studio.storage.copy(r))
                            Text(r.transcript.label(item.id)).foregroundStyle(Color.detailInk)
                            Image(systemName: "arrow.right").accessibilityLabel(localized("Станет"))
                            Text(item.name).font(.headline).foregroundStyle(Color.speakerInk(item.id))
                            Spacer(minLength: 0)
                        }.lineLimit(2)
                    }
                }.padding(.trailing, 10)
            }.frame(height: min(230, CGFloat(results.count) * 51))
        }
    }
    private func membership<T: Hashable>(_ key: T, in set: Binding<Set<T>>) -> Binding<Bool> {
        Binding(
            get: { set.wrappedValue.contains(key) },
            set: { on in
                if on { set.wrappedValue.insert(key) } else { set.wrappedValue.remove(key) }
            })
    }
    private var actions: some View {
        HStack {
            if work.busy {
                Spacer()
                Button(localized("Отменить анализ")) { work.cancel() }.disabled(work.cancelling)
            } else if let r = record, let speaker = enrolling {
                Button(localized("Назад")) { reset() }
                Spacer()
                Button(localized("Сохранить голос")) { saveProfile(r, speaker) }
                    .keyboardShortcut(.defaultAction)
                    .disabled(
                        !consent || selected.isEmpty
                            || name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            } else if let r = record, let matches {
                Button(localized("Назад")) { reset() }
                Spacer()
                Button(localized("Применить имена")) {
                    var t = r.transcript
                    for match in matches where accepted.contains(match.id) && t.names.indices.contains(match.id) {
                        t.names[match.id] = match.name
                    }
                    if apply?(r, t) == true {
                        close()
                    } else {
                        work.error = localized("Не удалось применить имена. Проверьте запись.")
                    }
                }.keyboardShortcut(.defaultAction).disabled(accepted.isEmpty)
            } else {
                if loaded, let r = record, let first = candidates.first, studio.installed.contains(.voices) {
                    Button(localized("Запомнить голос…")) { select(first, in: r) }.disabled(!studio.canAnalyze)
                    Button(localized("Найти совпадения")) { findMatches(r) }.disabled(
                        !studio.canAnalyze || library.profiles.isEmpty)
                }
                Spacer()
                Button(localized("Готово")) { close() }.keyboardShortcut(.defaultAction)
            }
        }
    }
    private func close() {
        if work.busy {
            work.cancel()
        } else {
            preview.stop()
            dismiss()
        }
    }
    private func reset() {
        preview.stop()
        work.error = nil
        matches = nil
        accepted = []
        enrolling = nil
        selected = []
        consent = false
    }
    private func select(_ index: Int, in r: Recording) {
        reset()
        enrolling = index
        let label = r.transcript.label(index)
        name = label == localized("Спикер \(index+1)") ? "" : label
        selected = Set(SpeakerAnalysis.examples(for: index, in: r.transcript).map(\.id))
    }
    private func findMatches(_ r: Recording) {
        work.run(studio) { _ in
            let suggestions = try await SpeakerAnalysis.match(r, storage: studio.storage, library: library)
            try Task.checkCancellation()
            matches = suggestions
        }
    }
    private func saveProfile(_ r: Recording, _ speaker: Int) {
        guard consent else { return }
        preview.stop()
        work.run(studio) { _ in
            let profile = try await SpeakerAnalysis.enroll(
                r, storage: studio.storage, speaker: speaker, name: name, selected: selected)
            try Task.checkCancellation()
            try write { try $0.add(profile) }
            reset()
        }
    }
    private func write(_ operation: (inout VoiceLibrary) throws -> Void) throws {
        var copy = library
        try operation(&copy)
        try copy.save(in: studio.storage)
        library = copy
        work.error = nil
    }
    private func update(_ operation: (inout VoiceLibrary) throws -> Void) {
        do { try write(operation) } catch { work.error = AppFailure.message(error, during: .save) }
    }
}
