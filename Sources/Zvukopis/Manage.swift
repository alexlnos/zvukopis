import SwiftUI
import UniformTypeIdentifiers
import UserNotifications
import ZvukCore

struct ModelsView: View {
    @EnvironmentObject var studio: Studio
    var fromImport = false
    @State private var remove: SpeechModel?
    private var memory: Int { Int(ProcessInfo.processInfo.physicalMemory / 1_073_741_824) }
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                HStack {
                    Text(
                        studio.speech.isEmpty
                            ? localized("Выберите модель распознавания") : localized("Распознавание речи")
                    )
                    .font(.title2.weight(.semibold))
                    Spacer()
                    Label(localized("\(memory) ГБ"), systemImage: "memorychip").foregroundStyle(Color.detailInk)
                    if !fromImport {
                        IconButton(localized("Найти модели на Mac"), "arrow.clockwise") { studio.scan() }
                    }
                }
                Text(
                    studio.speech.isEmpty
                        ? localized(
                            "Для начала нужна одна модель речи. Можно использовать найденную копию или скачать модель с Hugging Face."
                        )
                        : localized("Установленные модели доступны без интернета. Их можно менять при импорте.")
                )
                .foregroundStyle(Color.detailInk).fixedSize(horizontal: false, vertical: true)
                group(SpeechModel.allCases.filter(\.isSpeech))
                Text(localized("Дополнительно")).font(.title2.weight(.semibold)).padding(.top, 8)
                group(SpeechModel.allCases.filter { !$0.isSpeech })
                if !fromImport {
                    Text(localized("Облачный протокол")).font(.title2.weight(.semibold)).padding(.top, 8)
                    HStack(spacing: 14) {
                        Image(systemName: "doc.text").font(.title2).foregroundStyle(.tint)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(studio.library.provider.rawValue).font(.headline)
                            let names = Provider.allCases.filter { $0.executable != nil && $0.present }.map(
                                \.rawValue)
                            Text(
                                names.isEmpty
                                    ? localized("CLI не найдены. Можно подключить API-ключ.")
                                    : localized("Найдены на Mac: \(names.joined(separator:", "))")
                            ).foregroundStyle(Color.detailInk)
                        }
                        Spacer()
                        Button(localized("Настроить…")) { studio.sheet = .settings }
                    }.padding(18).background(.background, in: RoundedRectangle(cornerRadius: 12))
                    Label(
                        localized(
                            "В облако можно передать текст только после подтверждения. Аудио и видео останутся на Mac."
                        ),
                        systemImage: "lock"
                    )
                    .font(.callout).foregroundStyle(Color.detailInk).fixedSize(horizontal: false, vertical: true)
                }
            }.frame(maxWidth: 760).padding(32).frame(maxWidth: .infinity)
        }.background(Color(nsColor: .windowBackgroundColor)).navigationTitle(localized("Модели"))
            .confirmationDialog(
                localized("Удалить модель из Звукописи?"),
                isPresented: Binding(get: { remove != nil }, set: { if !$0 { remove = nil } }),
                titleVisibility: .visible
            ) {
                Button(localized("Удалить модель"), role: .destructive) {
                    if let m = remove { studio.uninstall(m) }
                }
            } message: {
                Text(localized("Существующие расшифровки и файлы вне приложения останутся на месте."))
            }
    }
    func group(_ models: [SpeechModel]) -> some View {
        VStack(spacing: 0) {
            ForEach(models) { model in
                if model != models.first { Divider() }
                HStack(spacing: 14) {
                    Image(
                        systemName: model.isSpeech ? "waveform" : model == .voices ? "person.2" : "waveform.path"
                    )
                    .font(.title2).foregroundStyle(.tint).frame(width: 28)
                    VStack(alignment: .leading, spacing: 5) {
                        Text(model.title).font(.system(size: 15, weight: .semibold))
                        Text(model.subtitle).font(.callout).foregroundStyle(Color.detailInk)
                        if studio.discovered[model] != nil && !studio.installed.contains(model) {
                            Text(localized("Найдена совместимая копия на Mac")).font(.caption).foregroundStyle(
                                Color.successInk)
                        }
                        if let message = studio.downloadErrors[model] {
                            Text(message).font(.callout).foregroundStyle(Color.errorInk)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    Spacer()
                    Text(
                        (model == .voices ? "≈ " : "")
                            + bytes(studio.installed.contains(model) ? model.size : model.downloadSize)
                    )
                    .monospacedDigit().foregroundStyle(Color.detailInk).fixedSize()
                    if let download = studio.downloads[model] {
                        HStack(spacing: 8) {
                            if download.fraction > 0 && download.fraction < 1 {
                                ProgressView(value: download.fraction).frame(width: 69)
                                    .accessibilityLabel(localized("Загрузка: \(model.title)"))
                                Text(
                                    download.fraction.formatted(
                                        .percent.precision(.fractionLength(0)).locale(
                                            InterfaceLanguage.current.locale))
                                )
                                .font(.caption.monospacedDigit()).foregroundStyle(Color.detailInk)
                                .frame(width: 34, alignment: .trailing)
                            } else {
                                ProgressView().controlSize(.small)
                                    .accessibilityLabel(localized("Установка: \(model.title)"))
                            }
                            Button {
                                studio.stopDownload(model)
                            } label: {
                                Image(systemName: "xmark.circle").frame(width: 20, height: 22).contentShape(
                                    Rectangle())
                            }.buttonStyle(.plain).help(localized("Отменить загрузку: \(model.title)"))
                                .accessibilityLabel(localized("Отменить загрузку: \(model.title)"))
                        }.frame(width: 139, alignment: .trailing)
                    } else {
                        HStack {
                            if studio.installed.contains(model) {
                                if model.isSpeech && studio.library.selectedModel != model {
                                    Button(localized("Выбрать")) {
                                        studio.selectModel(model)
                                    }
                                } else {
                                    Label(
                                        model.isSpeech
                                            ? localized("Выбрана")
                                            : model == .silero && studio.installed.contains(.silero63)
                                                ? localized("Резерв") : localized("Готово"),
                                        systemImage: "checkmark"
                                    )
                                    .foregroundStyle(Color.successInk)
                                }
                                Button {
                                    remove = model
                                } label: {
                                    Image(systemName: "trash")
                                }.buttonStyle(.plain).help(localized("Удалить модель"))
                                    .disabled(!studio.downloads.isEmpty)
                            } else if let local = studio.discovered[model] {
                                Button(localized("Использовать")) { studio.install(model, from: local) }
                                    .buttonStyle(
                                        .borderedProminent
                                    )
                                    .help(localized("Скопировать в медиатеку и проверить файл"))
                            } else {
                                Button {
                                    studio.install(model)
                                } label: {
                                    Label(localized("Скачать"), systemImage: "arrow.down.circle")
                                }
                                if model != .voices {
                                    Button {
                                        let panel = NSOpenPanel()
                                        panel.message = localized("Выберите \(model.file)")
                                        if panel.runModal() == .OK, let url = panel.url {
                                            studio.install(model, from: url)
                                        }
                                    } label: {
                                        Image(systemName: "folder")
                                    }.buttonStyle(.plain).help(localized("Выбрать локальный файл \(model.file)"))
                                }
                            }
                        }.frame(width: 139, alignment: .trailing).disabled(studio.working != nil)
                    }
                }.padding(.vertical, 16)
            }
        }.padding(.horizontal, 18).background(.background, in: RoundedRectangle(cornerRadius: 12))
    }
}

struct ProjectSheet: View {
    @EnvironmentObject var studio: Studio
    @State var project: Project
    var isNew: Bool { !studio.library.projects.contains { $0.id == project.id } }
    init(project: Project?) { _project = State(initialValue: project ?? Project(name: "", color: 1)) }
    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            TextField(localized("Название проекта"), text: $project.name).controlSize(.large)
            HStack(spacing: 15) {
                ForEach(inks.indices, id: \.self) { i in
                    Button {
                        project.color = i
                    } label: {
                        Circle().fill(palette(i)).frame(width: 26, height: 26)
                            .overlay {
                                if i == project.color { Image(systemName: "checkmark").foregroundStyle(.white) }
                            }
                    }.buttonStyle(.plain).accessibilityLabel(localized("Цвет \(i+1)"))
                }
            }
            HStack {
                Spacer()
                Button(isNew ? localized("Создать") : localized("Сохранить")) {
                    project.name = project.name.trimmingCharacters(in: .whitespacesAndNewlines)
                    if let i = studio.library.projects.firstIndex(where: { $0.id == project.id }) {
                        studio.library.projects[i] = project
                    } else {
                        studio.library.projects.append(project)
                        studio.show(.project(project.id))
                    }
                    studio.persist()
                    studio.sheet = nil
                }.keyboardShortcut(.defaultAction)
                    .disabled(
                        project.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                            || studio.library.projects.contains {
                                $0.id != project.id
                                    && $0.name.caseInsensitiveCompare(
                                        project.name.trimmingCharacters(in: .whitespacesAndNewlines))
                                        == .orderedSame
                            })
            }
        }.padding(24).panelTitle(isNew ? localized("Новый проект") : localized("Изменить проект")) {
            studio.sheet = nil
        }
    }
}

struct ProjectPicker: View {
    @EnvironmentObject var studio: Studio
    @Binding var selection: UUID?
    var body: some View {
        Picker(localized("Проект"), selection: $selection) {
            Text(localized("Без проекта")).tag(UUID?.none)
            ForEach(studio.library.projects) { p in Text(p.name).tag(Optional(p.id)) }
        }
    }
}

struct RenameSheet: View {
    @EnvironmentObject var studio: Studio
    @Environment(\.dismiss) private var dismiss
    @State var record: Recording
    var body: some View {
        VStack(spacing: 20) {
            TextField(localized("Название"), text: $record.title).controlSize(.large)
            ProjectPicker(selection: $record.projectID)
            HStack {
                Spacer()
                Button(localized("Сохранить")) {
                    studio.change(record.id) {
                        $0.title = record.title.trimmingCharacters(in: .whitespacesAndNewlines)
                        $0.projectID = record.projectID
                    }
                    dismiss()
                }.keyboardShortcut(.defaultAction).disabled(
                    record.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }.padding(24).panelTitle(localized("Название и проект")) { dismiss() }
    }
}

private struct ImportFileRow: View {
    let url: URL
    let existing: Recording?
    @State private var creation: Date?
    var body: some View {
        HStack {
            Label(url.lastPathComponent, systemImage: "doc").lineLimit(1).truncationMode(.middle).help(url.path)
            Spacer(minLength: 8)
            if let existing, existing.source == url, existing.capture != nil || existing.fileCreated != nil {
                Text(existing.creationLabel).foregroundStyle(Color.detailInk).font(.callout).fixedSize()
            } else if let creation {
                Text(
                    creation.formatted(
                        .dateTime.day().month().year().hour().minute().locale(InterfaceLanguage.current.locale))
                )
                .monospacedDigit().font(.callout).foregroundStyle(Color.detailInk).fixedSize()
                .help(localized("Время создания исходного файла"))
            }
        }.task(id: url) {
            creation = nil
            let result = await Task.detached(priority: .utility) { Recording.creationDate(of: url) }.value
            if !Task.isCancelled { creation = result }
        }
    }
}

struct ImportSheet: View {
    @ObservedObject var studio: Studio
    let urls: [URL]
    let existing: Recording?
    @State private var projectID: UUID?
    @State private var model: SpeechModel
    @State private var language: String
    @State private var voices: Bool
    @State private var speakerCount: Int?
    @State private var minutes: Bool
    @State private var showingCatalog = false
    @State private var replacement: URL?
    private var files: [URL] { replacement.map { [$0] } ?? urls }
    @MainActor init(urls: [URL], existing: Recording?, studio: Studio) {
        self.urls = urls
        self.existing = existing
        self.studio = studio
        _projectID = State(initialValue: existing?.projectID ?? studio.selectedProject)
        let chosen = existing?.model ?? studio.library.selectedModel ?? .gigaAM4
        _model = State(initialValue: studio.speech.contains(chosen) ? chosen : studio.speech.first ?? .gigaAM4)
        _language = State(initialValue: existing?.language ?? "ru")
        _voices = State(initialValue: studio.installed.contains(.voices) && (existing?.diarize ?? false))
        _speakerCount = State(initialValue: existing?.speakerCount)
        _minutes = State(initialValue: existing?.wantsMinutes ?? false)
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(Array(files.enumerated()), id: \.offset) { _, url in
                        ImportFileRow(url: url, existing: existing)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }.frame(height: min(90, CGFloat(urls.count) * 24))
            if let failed = existing, let failure = failed.failure {
                VStack(alignment: .leading, spacing: 6) {
                    if replacement == nil {
                        Label(localized("Обработка прервана"), systemImage: "exclamationmark.triangle.fill")
                            .font(.headline).foregroundStyle(Color.errorInk)
                        Text(AppFailure.savedMessage(failure)).fixedSize(horizontal: false, vertical: true)
                    }
                    if failed.media == nil && failed.transcript.phrases.isEmpty {
                        HStack {
                            Button(localized("Выбрать файл…")) {
                                let panel = NSOpenPanel()
                                panel.canChooseDirectories = false
                                panel.allowsMultipleSelection = false
                                panel.allowedContentTypes = Media.extensions.compactMap {
                                    UTType(filenameExtension: $0)
                                }
                                if panel.runModal() == .OK, let url = panel.url, url.isFileURL,
                                    Media.extensions.contains(url.pathExtension.lowercased())
                                {
                                    replacement = url
                                }
                            }
                            if replacement != nil { Button(localized("Вернуть прежний")) { replacement = nil } }
                        }
                    }
                }
            }
            Grid(alignment: .leading, horizontalSpacing: 18, verticalSpacing: 15) {
                GridRow {
                    Text(localized("Проект"))
                    ProjectPicker(selection: $projectID).labelsHidden()
                }
                GridRow {
                    Text(localized("Модель речи"))
                    if studio.speech.isEmpty {
                        Button(localized("Выбрать в каталоге…")) { showingCatalog = true }
                    } else {
                        HStack {
                            Picker(localized("Модель"), selection: $model) {
                                ForEach(studio.speech) { m in Text(m.title).tag(m) }
                            }.labelsHidden()
                            Button(localized("Каталог…")) { showingCatalog = true }
                        }
                    }
                }
                GridRow {
                    Text(localized("Язык"))
                    if let label = model.automaticLanguage {
                        Text(label).foregroundStyle(Color.detailInk)
                    } else {
                        Picker(localized("Язык записи"), selection: $language) {
                            Text(localized("Определить автоматически")).tag("")
                            ForEach(
                                [
                                    "ru", "en", "fr", "de", "es", "it", "pt", "uk", "pl", "zh", "ja", "ko", "tr",
                                    "ar",
                                ], id: \.self
                            ) { lang in
                                Text(
                                    InterfaceLanguage.current.locale.localizedString(forLanguageCode: lang)?
                                        .capitalized
                                        ?? lang
                                ).tag(lang)
                            }
                        }.labelsHidden()
                    }
                }
            }
            Divider()
            if studio.installed.contains(.voices) {
                option(localized("Разделить по спикерам"), selection: $voices)
                if voices {
                    HStack {
                        Text(localized("Число спикеров"))
                        Spacer()
                        Picker(localized("Число спикеров"), selection: $speakerCount) {
                            Text(localized("Автоматически")).tag(nil as Int?)
                            ForEach(Recording.speakerCounts, id: \.self) { n in
                                Text("\(n)").tag(Optional(n))
                            }
                        }.labelsHidden().frame(width: 175).help(
                            localized(
                                "Укажите число участников, если оно известно. Модель может различить меньше голосов."
                            ))
                    }
                }
            } else {
                HStack {
                    Text(localized("Разделение по спикерам"))
                    Spacer()
                    Button(localized("Выбрать в каталоге…")) { showingCatalog = true }
                }
            }
            option(localized("Облачный протокол"), selection: $minutes)
            if minutes {
                Text(
                    localized("После расшифровки откроется протокол. Вы сможете проверить текст и выбрать сервис.")
                ).font(
                    .callout
                ).foregroundStyle(
                    .secondary)
            }
            Label(
                existing?.capture == nil
                    ? localized(
                        "Звук для распознавания берём из оригинала. Копии сохраняем в MP4: видео H.264 до 1080p, звук AAC. У аудиозаписей только звуковая дорожка."
                    )
                    : localized(
                        "Для расшифровки используем MP4 из медиатеки. Файл встречи останется без изменений."),
                systemImage: "internaldrive"
            )
            .font(.callout).foregroundStyle(Color.detailInk).fixedSize(horizontal: false, vertical: true).padding(
                .vertical, 7)
            HStack {
                if existing?.capture == nil { Button(localized("В черновики")) { commit(false) } }
                Spacer()
                Button(localized("Отмена")) { studio.sheet = nil }
                Button(existing?.status == .failed ? localized("Повторить") : localized("Расшифровать")) {
                    commit(true)
                }
                .keyboardShortcut(.defaultAction).disabled(
                    !studio.speech.contains(model))
            }
        }.padding(22).panelTitle(existing == nil ? localized("Импорт записей") : localized("Параметры записи")) {
            studio.sheet = nil
        }
        .sheet(isPresented: $showingCatalog) {
            VStack(spacing: 0) {
                ModelsView(fromImport: true)
                Divider()
                HStack {
                    if let error = studio.error { Text(error).foregroundStyle(Color.errorInk) }
                    Button(localized("Обновить список")) { studio.scan() }
                    Spacer()
                    Button(localized("Вернуться к импорту")) { showingCatalog = false }.keyboardShortcut(
                        .cancelAction)
                }.padding(16)
            }.frame(width: 754, height: 560)
        }
        .onChange(of: studio.library.selectedModel) { _, selected in
            if let selected, showingCatalog || !studio.speech.contains(model) {
                model = selected
                showingCatalog = false
            }
        }
        .onChange(of: studio.installed) { old, new in
            if !new.contains(.voices) {
                voices = false
            } else if !old.contains(.voices) && showingCatalog {
                voices = true
                showingCatalog = false
            }
        }
    }
    private func option(_ label: String, selection: Binding<Bool>) -> some View {
        HStack {
            Text(label)
            Spacer()
            Toggle(label, isOn: selection).labelsHidden().toggleStyle(.switch)
        }.contentShape(Rectangle())
    }
    func commit(_ start: Bool) {
        let rows = files.map { url in
            var item = existing ?? Recording(source: url)
            if replacement != nil { item.replaceSource(with: url) }
            item.projectID = projectID
            item.diarize = voices
            item.speakerCount = voices ? speakerCount : nil
            item.wantsMinutes = minutes
            item.model = model
            item.language = model == .gigaAM4 ? "" : model == .gigaAM ? "ru" : language
            return item
        }
        studio.enqueue(rows, start: start)
    }
}
