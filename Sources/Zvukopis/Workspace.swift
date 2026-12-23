import SwiftUI
import ZvukCore

let inks: [Color] = [.teal, .blue, .orange, .purple, .pink, .green, .indigo, .brown]
func palette(_ i: Int) -> Color { inks[max(0, i) % inks.count] }

// Text needs stronger contrast than the waveform fill and project markers.
extension Color {
    static func adaptiveInk(_ light: Int, _ dark: Int) -> Color {
        Color(
            nsColor: NSColor(name: nil) { appearance in
                let hex = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light
                return NSColor(
                    srgbRed: CGFloat(hex >> 16) / 255, green: CGFloat((hex >> 8) & 255) / 255,
                    blue: CGFloat(hex & 255) / 255, alpha: 1)
            })
    }
    static let detailInk = adaptiveInk(0x515866, 0xC2C9D4)
    static let actionInk = adaptiveInk(0x163EB3, 0x9CC4FF)
    static let successInk = adaptiveInk(0x126639, 0x74E2A7)
    static let errorInk = adaptiveInk(0xA31B2D, 0xFFABAD)
    static let speakerInks: [Color] = [
        .adaptiveInk(0x005D52, 0x6CDCCF), .actionInk, .adaptiveInk(0x8A3B07, 0xFFBF80),
        .adaptiveInk(0x752890, 0xE3AEFF), .adaptiveInk(0x972557, 0xFFACC9), .successInk,
        .adaptiveInk(0x4930A0, 0xC2BAFF), .adaptiveInk(0x744329, 0xE8B790),
    ]
    static func speakerInk(_ index: Int) -> Color { speakerInks[max(0, index) % speakerInks.count] }
}
extension View {
    func panelTitle(_ title: String, dismiss: @escaping () -> Void) -> some View {
        VStack(spacing: 0) {
            HStack {
                Text(title).font(.title2.weight(.semibold))
                Spacer()
                Button(action: dismiss) {
                    Image(systemName: "xmark.circle.fill").font(.title2).foregroundStyle(.secondary)
                }
                .buttonStyle(.plain).keyboardShortcut(.cancelAction).help("Закрыть")
            }.padding(.horizontal, 22).padding(.top, 20)
            self
        }.frame(width: 560)
    }
}

struct Workspace: View {
    @EnvironmentObject var studio: Studio
    @Environment(\.openWindow) private var openWindow
    let configureWindow: (OpenWindowAction) -> Void
    @State private var removeProject: Project?
    @State private var dropActive = false
    @State private var trash: Recording?
    @State private var projectsExpanded = true
    private var selection: Binding<Destination?> {
        Binding(get: { studio.destination }, set: { if let value = $0 { studio.show(value) } })
    }
    var body: some View {
        NavigationSplitView(columnVisibility: $studio.visibility) {
            VStack(spacing: 12) {
                HStack {
                    Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 38, height: 38)
                    Text("Звукопись").font(.system(size: 19, weight: .semibold))
                    Spacer()
                }.padding(.horizontal, 18).padding(.top, 16)
                Button {
                    studio.pickFiles()
                } label: {
                    Label("Импорт", systemImage: "plus").frame(maxWidth: .infinity)
                }.controlSize(.large).buttonStyle(.borderedProminent).padding(.horizontal, 16)
                MeetingButton(recorder: studio.recorder).controlSize(.large).padding(.horizontal, 16)
                List(selection: selection) {
                    navRow("Все записи", "tray.full", .all, studio.library.recordings.count)
                    navRow("Очередь", "clock", .queue, studio.library.recordings.filter(studio.inQueue).count)
                    navRow(
                        "Без проекта", "rectangle.stack", .unassigned,
                        studio.library.recordings.filter { $0.projectID == nil }.count)
                    HStack(spacing: 4) {
                        Text("Проекты").font(.callout.weight(.semibold))
                        Spacer(minLength: 4)
                        Button {
                            studio.sheet = .project(nil)
                        } label: {
                            Image(systemName: "plus").frame(width: 22, height: 22).contentShape(Rectangle())
                        }.help("Новый проект").accessibilityLabel("Новый проект")
                        Button {
                            projectsExpanded.toggle()
                        } label: {
                            Image(systemName: projectsExpanded ? "chevron.down" : "chevron.right")
                                .frame(width: 22, height: 22).contentShape(Rectangle())
                        }
                        .help(projectsExpanded ? "Свернуть проекты" : "Показать проекты")
                        .accessibilityLabel(projectsExpanded ? "Свернуть проекты" : "Показать проекты")
                    }
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Color.detailInk).buttonStyle(.plain)
                    .padding(.top, 12).selectionDisabled()
                    if projectsExpanded {
                        ForEach(studio.library.projects) { project in
                            navRow(
                                project.name, "folder.fill", .project(project.id),
                                studio.library.recordings.filter { $0.projectID == project.id }.count,
                                palette(project.color)
                            )
                            .contextMenu {
                                Button("Изменить проект…") { studio.sheet = .project(project.id) }
                                Button("Удалить проект…", role: .destructive) { removeProject = project }
                            }
                        }
                    }
                }.listStyle(.sidebar).scrollContentBackground(.hidden)
                VStack(spacing: 4) {
                    Divider()
                    sideButton("Модели", "cpu") { studio.show(.models) }
                    UpdateButton(updates: studio.updates)
                    sideButton("Настройки", "gearshape") { studio.sheet = .settings }
                }.padding(.horizontal, 14).padding(.bottom, 14)
            }.navigationSplitViewColumnWidth(min: 190, ideal: 224, max: 295)
        } detail: {
            Group {
                if studio.loadFailed {
                    ContentUnavailableView(
                        "Не удалось открыть медиатеку", systemImage: "externaldrive.badge.exclamationmark",
                        description: Text(
                            "Файлы оставлены без изменений. Перезапустите приложение после проверки диска."))
                } else if case .recording(let id) = studio.destination, let r = studio.recording(id),
                    let url = studio.storage.copy(r)
                {
                    Editor(
                        record: r, url: url, at: studio.initialTime, assistant: studio.assistantTarget(for: id),
                        delete: { trash = r }
                    ).id(id)
                } else if studio.destination == .models {
                    ModelsView()
                } else {
                    LibraryView(trash: $trash, removeProject: $removeProject)
                }
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
                .safeAreaInset(edge: .top, spacing: 0) {
                    UpdateNotice(updates: studio.updates, recorder: studio.recorder)
                }
        }
        .navigationSplitViewStyle(.balanced)
        .onAppear { configureWindow(openWindow) }
        .toolbarBackground(studio.visibility == .detailOnly ? .visible : .hidden, for: .windowToolbar)
        .onChange(of: studio.selectedProject) { _, id in
            if id != nil { projectsExpanded = true }
        }
        .disabled(studio.loadFailed)
        .overlay {
            if dropActive {
                RoundedRectangle(cornerRadius: 16).stroke(.tint, style: StrokeStyle(lineWidth: 3, dash: [7, 6]))
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
                    .overlay(Label("Отпустите файлы для импорта", systemImage: "arrow.down.doc").font(.title))
                    .padding(14).allowsHitTesting(false)
            }
        }
        .dropDestination(for: URL.self) { urls, _ in
            guard studio.sheet == nil, !urls.isEmpty else { return false }
            studio.importFiles(urls)
            return true
        } isTargeted: {
            dropActive = $0
        }
        .sheet(item: $studio.sheet) { panel in
            Group {
                switch panel {
                case .updates: UpdateSheet(updates: studio.updates, recorder: studio.recorder)
                case .meeting: MeetingSetup(recorder: studio.recorder)
                case .meetingControls: MeetingControlSheet(recorder: studio.recorder)
                case .project(let id): ProjectSheet(project: studio.library.projects.first { $0.id == id })
                case .settings: SettingsSheet()
                case .importing(let urls, let id):
                    ImportSheet(urls: urls, existing: id.flatMap(studio.recording), studio: studio)
                case .rename(let id): if let r = studio.recording(id) { RenameSheet(record: r) }
                case .source(let id):
                    if let r = studio.recording(id) {
                        if r.capture != nil { MeetingFileSheet(record: r) } else { SourceSheet(record: r) }
                    }
                case .export(let id): if let r = studio.recording(id) { ExportSheet(record: r) }
                }
            }.environmentObject(studio)
        }
        .alert(
            "Звукопись", isPresented: Binding(get: { studio.error != nil }, set: { if !$0 { studio.error = nil } })
        ) {
            Button("OK") { studio.error = nil }
        } message: {
            Text(studio.error ?? "")
        }
        .confirmationDialog(
            "Удалить проект?",
            isPresented: Binding(get: { removeProject != nil }, set: { if !$0 { removeProject = nil } }),
            titleVisibility: .visible
        ) {
            Button("Удалить проект", role: .destructive) {
                if let p = removeProject {
                    studio.library.removeProject(p.id)
                    studio.persist()
                    studio.show(.all)
                }
            }
            Button("Отмена", role: .cancel) {}
        } message: {
            Text("Записи останутся в медиатеке в разделе «Без проекта».")
        }
        .confirmationDialog(
            "Удалить запись из медиатеки?",
            isPresented: Binding(get: { trash != nil }, set: { if !$0 { trash = nil } }), titleVisibility: .visible
        ) {
            Button("Удалить запись", role: .destructive) { if let r = trash { studio.delete(r) } }
            Button("Отмена", role: .cancel) {}
        } message: {
            if let id = trash?.id, let target = studio.assistantTarget(for: id),
                studio.assistantStates[target]?.job != nil
            {
                Text("Текущие запросы по этой записи остановятся.")
            }
            if trash?.capture != nil {
                Text(
                    "Файл встречи «\(trash?.title ?? "")», расшифровка, чат и протокол будут удалены. Это может быть единственный экземпляр записи."
                )
            } else {
                Text(
                    "Расшифровка, чат, протокол и копия «\(trash?.title ?? "")» будут удалены. Оригинал в Finder не изменится."
                )
            }
        }
    }
    func sideButton(_ title: String, _ symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: symbol).font(.system(size: 14)).frame(
                maxWidth: .infinity, alignment: .leading
            )
            .padding(9).contentShape(Rectangle())
        }.buttonStyle(.plain).background(
            studio.destination == .models && symbol == "cpu" ? Color.primary.opacity(0.08) : .clear,
            in: RoundedRectangle(cornerRadius: 7))
    }
    func navRow(
        _ title: String, _ symbol: String, _ dest: Destination, _ count: Int, _ color: Color = .accentColor
    ) -> some View {
        Label {
            Text(title).lineLimit(1).help(title)
        } icon: {
            Image(systemName: symbol).foregroundStyle(color)
        }
        .font(.system(size: 14)).padding(.vertical, 4).badge(count).tag(dest)
    }
}

private struct LibraryView: View {
    @EnvironmentObject var studio: Studio
    @Binding var trash: Recording?
    @Binding var removeProject: Project?
    private var project: Project? { studio.library.projects.first { $0.id == studio.selectedProject } }
    private var title: String {
        switch studio.destination {
        case .queue: "Очередь"
        case .unassigned: "Без проекта"
        default: project?.name ?? "Все записи"
        }
    }
    private var rows: [Recording] {
        studio.library.recordings.filter { r in
            guard r.matches(studio.query) else { return false }
            switch studio.destination {
            case .queue: return studio.inQueue(r)
            case .unassigned: return r.projectID == nil
            case .project(let id): return r.projectID == id
            default: return true
            }
        }
    }
    var body: some View {
        VStack(spacing: 0) {
            if rows.isEmpty {
                ContentUnavailableView {
                    Label(
                        studio.query.isEmpty
                            ? (studio.destination == .queue ? "Очередь пуста" : "Добавьте первую запись")
                            : "Ничего не найдено",
                        systemImage: studio.query.isEmpty ? "waveform.badge.plus" : "magnifyingglass")
                } description: {
                    Text(
                        studio.query.isEmpty
                            ? "Перетащите сюда аудио или видео из Finder."
                            : "Проверьте название или фразу из записи.")
                } actions: {
                    if studio.query.isEmpty {
                        Button("Выбрать файлы…") { studio.pickFiles() }.controlSize(.large).buttonStyle(
                            .borderedProminent)
                    } else {
                        Button("Сбросить поиск") { studio.query = "" }
                    }
                }
            } else {
                GeometryReader { geometry in
                    let compact = geometry.size.width < 815
                    VStack(spacing: 0) {
                        HStack(spacing: compact ? 10 : 14) {
                            Text("Название").frame(maxWidth: .infinity, alignment: .leading)
                            Text("Проект").frame(width: 105, alignment: .leading)
                            Text("Длина").frame(width: 66, alignment: .leading)
                            Text("Статус").frame(width: 142, alignment: .leading)
                            if !compact { Text("Дата").frame(width: 92, alignment: .leading) }
                            Color.clear.frame(width: 28)
                        }.font(.caption.weight(.medium)).foregroundStyle(Color.detailInk)
                            .padding(.horizontal, 22).frame(height: 34)
                        Divider()
                        ScrollView {
                            LazyVStack(spacing: 0) {
                                ForEach(rows) { r in
                                    row(r, compact: compact)
                                    Divider().padding(.leading, 20)
                                }
                            }
                        }
                    }
                }
            }
            Divider()
            HStack {
                Text("Записей: \(rows.count)")
                Spacer()
                if studio.working != nil {
                    ProgressView(value: studio.fraction).frame(width: 90)
                    Text("Обработка на Mac")
                } else {
                    Label("Медиатека на этом Mac", systemImage: "internaldrive")
                }
            }.font(.caption).foregroundStyle(Color.detailInk).padding(.horizontal, 20).frame(height: 36)
        }
        .navigationTitle(title)
        .searchable(text: $studio.query, placement: .toolbar, prompt: "Название или фраза")
        .toolbar {
            MeetingButton(recorder: studio.recorder, compact: true)
            if let project {
                Menu {
                    Button("Изменить проект…") { studio.sheet = .project(project.id) }
                    Button("Удалить проект…", role: .destructive) { removeProject = project }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
            }
            Button {
                studio.pickFiles()
            } label: {
                Label("Импорт", systemImage: "plus")
            }.help("Добавить файлы")
        }
    }
    @ViewBuilder func row(_ r: Recording, compact: Bool) -> some View {
        let p = studio.library.projects.first { $0.id == r.projectID }
        let assistant = studio.assistantTarget(for: r.id)
        let date = r.created.formatted(.dateTime.day().month(.abbreviated).hour().minute())
        let match =
            studio.query.isEmpty
            ? nil : r.transcript.phrases.first { $0.text.localizedCaseInsensitiveContains(studio.query) }
        HStack(spacing: compact ? 10 : 14) {
            HStack(spacing: compact ? 8 : 12) {
                Image(systemName: r.media?.video == true ? "video.fill" : "waveform")
                    .font(.title2).foregroundStyle(.tint).frame(width: compact ? 38 : 54, height: 39)
                    .background(Color.accentColor.opacity(0.1), in: RoundedRectangle(cornerRadius: 7))
                VStack(alignment: .leading, spacing: 4) {
                    Text(r.title).font(.system(size: 15, weight: .medium)).lineLimit(compact ? 2 : 1).help(r.title)
                    if let failure = r.failure {
                        let message = AppFailure.savedMessage(failure)
                        Text(message).font(.caption).foregroundStyle(Color.errorInk)
                            .fixedSize(horizontal: false, vertical: true).help(message)
                    } else if let match {
                        Text("\(clock(match.start)) · \(match.text)").font(.caption).foregroundStyle(
                            Color.detailInk
                        )
                        .lineLimit(1)
                    } else {
                        Text(
                            [
                                r.capture?.rawValue,
                                r.capture != nil && r.transcript.phrases.isEmpty && r.status == .ready
                                    ? "Без расшифровки" : r.model.title,
                                r.diarize && (r.capture == nil || !r.transcript.phrases.isEmpty) ? "Спикеры" : nil,
                                assistant != nil
                                    ? nil
                                    : r.minutes != nil
                                        ? "Протокол"
                                        : r.status == .ready && r.wantsMinutes ? "Ожидает отправки" : nil,
                            ].compactMap { $0 }.joined(separator: " · ")
                        ).font(.caption).foregroundStyle(Color.detailInk).lineLimit(1)
                    }
                }
            }.frame(maxWidth: .infinity, alignment: .leading)
            HStack(spacing: 6) {
                if let p { Circle().fill(palette(p.color)).frame(width: 8, height: 8) }
                Text(p?.name ?? "Без проекта").lineLimit(1).help(p?.name ?? "Без проекта")
            }.frame(width: 105, alignment: .leading)
            Text(r.media.map { clock($0.duration) } ?? "—").monospacedDigit().frame(width: 66, alignment: .leading)
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    if studio.working == r.id {
                        VStack(alignment: .leading, spacing: 5) {
                            Text(r.status.rawValue).font(.caption)
                            ProgressView(value: studio.fraction)
                        }
                    } else if let assistant, let state = studio.assistantStates[assistant] {
                        switch state {
                        case .running(let job):
                            AssistantQueueProgress(job: job)
                        case .failed(_, let issue):
                            Label(
                                assistant.isChat ? "Ошибка чата" : "Сбой протокола",
                                systemImage: "exclamationmark.triangle"
                            )
                            .foregroundStyle(Color.errorInk).font(.callout).help(issue.localizedDescription)
                        case .ready:
                            Label(
                                assistant.isChat ? "Ответ готов" : "Протокол готов",
                                systemImage: "checkmark.circle"
                            )
                            .foregroundStyle(Color.successInk).font(.callout)
                        }
                    } else {
                        Text(r.status.rawValue).foregroundStyle(
                            r.status == .failed ? Color.errorInk : Color.primary)
                    }
                    if r.status.working || r.status == .queued {
                        Button {
                            studio.cancel(r.id)
                        } label: {
                            Image(systemName: "xmark.circle")
                        }.buttonStyle(.plain).help("Отменить")
                    } else if r.canTranscribeCapture {
                        if r.status != .ready {
                            Button {
                                studio.transcribeCapture(r)
                            } label: {
                                Image(systemName: "arrow.clockwise")
                            }
                            .help("Повторить расшифровку").controlSize(.small)
                        }
                    } else if r.status == .failed {
                        Button("Повторить…") { studio.open(r) }.controlSize(.small).fixedSize()
                            .help("Проверить причину ошибки и параметры записи")
                    } else if [.draft, .cancelled].contains(r.status) {
                        Button {
                            studio.open(r)
                        } label: {
                            Image(systemName: "play.circle")
                        }.buttonStyle(.plain).help("Запустить")
                    }
                }
                if compact { Text(date).font(.caption).foregroundStyle(Color.detailInk).lineLimit(1) }
            }.frame(width: 142, alignment: .leading)
            if !compact {
                Text(date).font(.caption).lineLimit(1)
                    .foregroundStyle(Color.detailInk)
                    .frame(width: 92, alignment: .leading)
            }
            Menu {
                menu(r)
            } label: {
                Image(systemName: "ellipsis")
            }.menuStyle(.borderlessButton).menuIndicator(.hidden).frame(width: 28)
        }.padding(.horizontal, 22).padding(.vertical, 8).frame(minHeight: 73).contentShape(Rectangle())
            .onTapGesture { studio.open(r) }.contextMenu { menu(r) }
            .focusable()
            .onKeyPress(.return) {
                studio.open(r)
                return .handled
            }
            .accessibilityElement(children: .contain)
            .accessibilityAction(named: "Открыть запись") { studio.open(r) }
    }
    @ViewBuilder func menu(_ r: Recording) -> some View {
        Button("Название и проект…") { studio.sheet = .rename(r.id) }
        if r.canTranscribeCapture { Button("Расшифровать…") { studio.transcribeCapture(r) } }
        if r.status == .failed && r.capture == nil { Button("Проверить и повторить…") { studio.open(r) } }
        if r.capture != nil { Button("Файл встречи…") { studio.sheet = .source(r.id) } }
        if r.status == .ready {
            if studio.assistantStates[.minutes(r.id)]?.job != nil {
                Button("Остановить составление протокола") { studio.stopAssistant(.minutes(r.id)) }
            }
            if studio.assistantStates[.chat(r.id)]?.job != nil {
                Button("Остановить ответ в чате") { studio.stopAssistant(.chat(r.id)) }
            }
            if r.capture == nil { Button("Оригинал и копия…") { studio.sheet = .source(r.id) } }
            if !r.transcript.phrases.isEmpty { Button("Экспорт…") { studio.sheet = .export(r.id) } }
        }
        if r.status.working || r.status == .queued {
            Button("Отменить") { studio.cancel(r.id) }
        } else {
            Button("Удалить запись…", role: .destructive) { trash = r }
        }
    }
}
