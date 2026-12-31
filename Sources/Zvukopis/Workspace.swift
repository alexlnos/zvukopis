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
                    srgbRed: CGFloat(hex >> 16) / 255, green: CGFloat(hex >> 8 & 255) / 255,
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
                .buttonStyle(.plain).keyboardShortcut(.cancelAction).help(localized("Закрыть"))
            }.padding(.horizontal, 22).padding(.top, 20)
            self
        }.frame(width: 560)
    }
}

/// Count all projects in a single pass instead of allocating and filtering
/// the entire library once per visible sidebar row.
struct LibraryCounts {
    private(set) var favorites = 0, queued = 0, unassigned = 0
    private(set) var projects: [UUID: Int] = [:]

    init(_ recordings: [Recording], inQueue: (Recording) -> Bool) {
        for item in recordings {
            if item.favorite == true { favorites += 1 }
            if inQueue(item) { queued += 1 }
            if let id = item.projectID { projects[id, default: 0] += 1 } else { unassigned += 1 }
        }
    }
}

struct Workspace: View {
    @EnvironmentObject var studio: Studio
    @Environment(\.openWindow) private var openWindow
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let configureWindow: (OpenWindowAction) -> Void
    @State private var removeProject: Project?
    @State private var dropActive = false
    @State private var trash: Recording?
    @State private var projectsExpanded = true
    @State private var host = WindowHandle()
    @State private var phraseSelection: PhraseSelection?
    @FocusState private var searching: Bool
    @FocusState private var libraryFocused: Bool
    @AppStorage(Preference.sidebar) private var sidebar = true
    @AppStorage(Preference.sort) private var sort = LibraryOrder.date

    private var immersive: Bool { studio.isEditing || studio.videoOnly }
    private var title: String {
        switch studio.libraryPage {
        case .favorites: localized("Избранное")
        case .queue: localized("Очередь")
        case .unassigned: localized("Без проекта")
        case .project(let id): studio.library.projects.first { $0.id == id }?.name ?? localized("Записи")
        default: localized("Все записи")
        }
    }
    private var visible: [Recording] { sort.sorted(studio.library.recordings.filter(studio.includes)) }
    var body: some View {
        let rows = visible
        GeometryReader { geo in
            let narrow = geo.size.width < 1120
            VStack(spacing: 0) {
                if !immersive {
                    titleBar
                    Divider()
                }
                HStack(spacing: 0) {
                    if sidebar && !immersive {
                        navigation.frame(width: narrow ? 188 : 228)
                            .transition(.move(edge: .leading).combined(with: .opacity))
                        Divider()
                    }
                    if studio.loadFailed {
                        ContentUnavailableView(
                            localized("Не удалось открыть медиатеку"),
                            systemImage: "externaldrive.badge.exclamationmark",
                            description: Text(
                                localized(
                                    "Файлы оставлены без изменений. Перезапустите приложение после проверки диска."
                                ))
                        )
                    } else if studio.destination == .models {
                        ModelsView()
                    } else if let id = studio.previewID, let r = studio.recording(id),
                        let url = studio.storage.copy(r)
                    {
                        if !immersive {
                            CollectionView(
                                rows: rows, title: title, selection: id, trash: $trash,
                                removeProject: $removeProject
                            )
                            .frame(width: narrow ? (InterfaceLanguage.current == .en ? 280 : 263) : 329)
                            .background(Color.shelf)
                            .transition(.move(edge: .leading).combined(with: .opacity))
                            Divider()
                        }
                        Editor(
                            record: r, url: url, studio: studio, detached: false,
                            selection: $phraseSelection,
                            position: rows.firstIndex(where: { $0.id == id }), count: rows.count,
                            step: { step($0, in: rows) }, back: back,
                            panel: $studio.sheet, delete: { trash = r }
                        )
                        .id(id).frame(maxWidth: .infinity, maxHeight: .infinity)
                        .transition(.opacity)
                    } else {
                        CollectionView(
                            rows: rows, title: title, selection: nil, trash: $trash, removeProject: $removeProject
                        )
                        .frame(maxWidth: .infinity, maxHeight: .infinity).transition(.opacity)
                    }
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .animation(reduceMotion ? nil : .smooth(duration: 0.24), value: sidebar)
            .animation(reduceMotion ? nil : .smooth(duration: 0.22), value: studio.previewID)
            .animation(reduceMotion ? nil : .smooth(duration: 0.26), value: immersive)
        }
        .background(Color.paper).ignoresSafeArea(.container, edges: .top)
        .focusable().focusEffectDisabled().focused($libraryFocused)
        .background(WindowReference { host.window = $0 })
        .onAppear {
            libraryFocused = true
            configureWindow(openWindow)
            let open = openWindow
            studio.focusEditor = { open(id: "editor", value: $0) }
        }
        .onChange(of: studio.selectedProject) { _, id in if id != nil { projectsExpanded = true } }
        .onChange(of: studio.previewID) { _, id in
            phraseSelection = nil
            if id != nil { libraryFocused = true }
        }
        .onChange(of: rows.map(\.id)) { _, ids in
            if !studio.isEditing, let id = studio.previewID, !ids.contains(id) {
                studio.previewID = nil
                studio.videoOnly = false
            }
        }
        .onKeyPress(keys: [.upArrow, .downArrow, .escape, .return]) { key in
            guard studio.sheet == nil else { return .ignored }
            if !searching, host.window?.firstResponder is NSTextView { return .ignored }
            if key.key == .escape {
                if searching {
                    searching = false
                    studio.query = ""
                } else if studio.videoOnly {
                    studio.videoOnly = false
                } else if phraseSelection != nil {
                    // The library can still own keyboard focus after a toolbar click.
                    phraseSelection = nil
                } else if studio.isEditing {
                    back()
                } else if studio.previewID != nil {
                    studio.previewID = nil
                } else {
                    return .ignored
                }
                return .handled
            }
            guard !immersive, studio.destination != .models else { return .ignored }
            if key.key == .return {
                if !searching, let id = studio.previewID, let r = studio.recording(id) {
                    studio.show(.recording(r.id))
                } else {
                    return .ignored
                }
            } else if !searching {
                step(key.key == .upArrow ? -1 : 1, in: rows)
            } else {
                return .ignored
            }
            return .handled
        }
        .disabled(studio.loadFailed)
        .overlay {
            if dropActive {
                RoundedRectangle(cornerRadius: 16).stroke(.tint, style: StrokeStyle(lineWidth: 3, dash: [7, 6]))
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
                    .overlay(
                        Label(localized("Отпустите файлы для импорта"), systemImage: "arrow.down.doc").font(.title)
                    )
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
        .modifier(WorkspacePanels(trash: $trash, removeProject: $removeProject))
    }

    private func step(_ delta: Int, in rows: [Recording]) {
        let playable = rows.filter(\.playable)
        guard !playable.isEmpty else { return }
        let i = playable.firstIndex(where: { $0.id == studio.previewID }) ?? (delta > 0 ? -1 : 0)
        studio.selectPreview(playable[(i + delta + playable.count) % playable.count])
    }
    private func back() {
        if studio.isEditing { studio.closeEditor() } else { studio.previewID = nil }
    }
    private var titleBar: some View {
        HStack(spacing: 12) {
            IconButton(
                sidebar ? localized("Скрыть боковое меню") : localized("Показать боковое меню"), "sidebar.left"
            ) {
                sidebar.toggle()
            }.keyboardShortcut("s", modifiers: [.command, .control])
            HStack(spacing: 7) {
                Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 36, height: 36)
                Text(localized("Звукопись")).font(.system(size: 17, weight: .semibold))
            }.fixedSize()
            Spacer(minLength: 0)
            HStack(spacing: 9) {
                Button {
                    searching = true
                } label: {
                    Image(systemName: "magnifyingglass")
                }
                .buttonStyle(.plain).keyboardShortcut("k").accessibilityLabel(localized("Найти запись"))
                TextField(localized("Найти запись или фразу"), text: $studio.query).textFieldStyle(.plain)
                    .focused($searching)
                    .onSubmit {
                        if let first = visible.first {
                            searching = false
                            studio.selectPreview(first)
                        }
                    }
                if studio.query.isEmpty {
                    if !searching { Text("⌘ K").font(.caption) }
                } else {
                    Button {
                        studio.query = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                    }
                    .buttonStyle(.plain).help(localized("Очистить поиск"))
                }
            }.font(.system(size: 14)).foregroundStyle(Color.detailInk)
                .padding(.horizontal, 13).frame(minWidth: 155, maxWidth: 420, minHeight: 37)
                .background(Color.rail, in: RoundedRectangle(cornerRadius: 12))
                .overlay(RoundedRectangle(cornerRadius: 12).stroke(searching ? Color.focusInk : .clear))
            Spacer(minLength: 0)
            Button {
                studio.pickFiles()
            } label: {
                Label(localized("Импорт"), systemImage: "arrow.down.to.line")
            }
            .buttonStyle(HeaderButtonStyle(primary: false))
            MeetingButton(recorder: studio.recorder, compact: true).buttonStyle(HeaderButtonStyle(primary: true))
            if !sidebar {
                Divider().frame(height: 22)
                utilities
            }
        }.padding(.leading, 83).padding(.trailing, 18).frame(height: WindowBar.height).background(WindowBar())
    }
    private var utilities: some View {
        HStack(spacing: 3) {
            UpdateButton(updates: studio.updates)
            IconButton(localized("Настройки"), "gearshape") { studio.sheet = .settings }
        }
    }
    private var navigation: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 4) {
                    Text(localized("Медиатека")).font(.system(size: 13, weight: .semibold)).foregroundStyle(
                        Color.detailInk
                    )
                    .padding(.leading, 12).padding(.bottom, 9)
                    let records = studio.library.recordings
                    let counts = LibraryCounts(records, inQueue: studio.inQueue)
                    row(localized("Все записи"), "waveform", .all, records.count)
                    row(localized("Избранное"), "star", .favorites, counts.favorites)
                    row(localized("Очередь"), "square.3.layers.3d", .queue, counts.queued)
                    row(localized("Без проекта"), "tray", .unassigned, counts.unassigned)
                    HStack(spacing: 5) {
                        Button {
                            projectsExpanded.toggle()
                        } label: {
                            HStack(spacing: 6) {
                                Text(localized("Проекты"))
                                Image(systemName: projectsExpanded ? "chevron.down" : "chevron.right").font(
                                    .caption2)
                            }
                        }.font(.system(size: 13, weight: .semibold)).buttonStyle(.plain)
                        Spacer()
                        IconButton(localized("Новый проект"), "plus") { studio.sheet = .project(nil) }
                    }.padding(.leading, 12).padding(.top, 20).foregroundStyle(Color.detailInk)
                    if projectsExpanded {
                        ForEach(studio.library.projects) { p in
                            row(
                                p.name, "folder", .project(p.id), counts.projects[p.id, default: 0],
                                palette(p.color)
                            )
                            .contextMenu {
                                Button(localized("Изменить проект…")) { studio.sheet = .project(p.id) }
                                Button(localized("Удалить проект…"), role: .destructive) { removeProject = p }
                            }
                        }
                    }
                }.padding(.horizontal, 11).padding(.vertical, 24)
            }
            utilities.frame(maxWidth: .infinity, alignment: .trailing).padding(14)
        }.background(Color.rail)
    }
    private func row(_ label: String, _ symbol: String, _ dest: Destination, _ count: Int, _ color: Color? = nil)
        -> some View
    {
        let current = dest == studio.libraryPage
        return Button {
            studio.show(dest)
            searching = false
        } label: {
            HStack(spacing: 8) {
                Image(systemName: symbol).font(.system(size: 16)).frame(width: 19)
                    .foregroundStyle(color ?? (current ? Color.focusInk : .detailInk))
                Text(label).font(.system(size: 14, weight: current ? .semibold : .regular)).lineLimit(1)
                    .minimumScaleFactor(0.9).frame(maxWidth: .infinity, alignment: .leading)
                if count > 0 { Text("\(count)").font(.callout).monospacedDigit().foregroundStyle(Color.detailInk) }
            }.padding(.horizontal, 12).frame(height: 42).contentShape(Rectangle())
                .background(current ? Color.rollover : .clear, in: RoundedRectangle(cornerRadius: 11))
        }.buttonStyle(.plain).help(label).accessibilityAddTraits(current ? .isSelected : [])
    }
}

struct HeaderButtonStyle: ButtonStyle {
    let primary: Bool
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.font(.system(size: 14, weight: .semibold)).fixedSize()
            .padding(.horizontal, 15).frame(height: 37)
            .foregroundStyle(primary ? Color.paper : .primary)
            .background(primary ? Color.buttonInk : Color.paper, in: RoundedRectangle(cornerRadius: 11))
            .overlay(RoundedRectangle(cornerRadius: 11).stroke(primary ? Color.clear : .hairline))
            .opacity(configuration.isPressed ? 0.72 : 1)
    }
}

private struct WorkspacePanels: ViewModifier {
    @EnvironmentObject private var studio: Studio
    @Binding var trash: Recording?
    @Binding var removeProject: Project?
    func body(content: Content) -> some View {
        content.sheet(item: $studio.sheet) { panel in
            Group {
                switch panel {
                case .updates: UpdateSheet(updates: studio.updates, recorder: studio.recorder)
                case .meeting: MeetingSetup(recorder: studio.recorder)
                case .meetingControls: MeetingControlSheet(recorder: studio.recorder)
                case .project(let id): ProjectSheet(project: studio.library.projects.first { $0.id == id })
                case .settings: SettingsSheet()
                case .modelSettings: SettingsSheet(initial: .models)
                case .importing(let urls, let id):
                    ImportSheet(urls: urls, existing: id.flatMap(studio.recording), studio: studio)
                default: RecordPanel(panel: panel)
                }
            }.environmentObject(studio)
        }
        .alert(
            localized("Звукопись"),
            isPresented: Binding(get: { studio.error != nil }, set: { if !$0 { studio.error = nil } })
        ) {
            Button("OK") { studio.error = nil }
        } message: {
            Text(studio.error ?? "")
        }
        .confirmationDialog(
            localized("Удалить проект?"),
            isPresented: Binding(get: { removeProject != nil }, set: { if !$0 { removeProject = nil } }),
            titleVisibility: .visible
        ) {
            Button(localized("Удалить проект"), role: .destructive) {
                if let p = removeProject {
                    studio.library.removeProject(p.id)
                    studio.persist()
                    studio.show(.all)
                }
            }
            Button(localized("Отмена"), role: .cancel) {}
        } message: {
            Text(localized("Записи останутся в медиатеке в разделе «Без проекта»."))
        }
        .modifier(ConfirmDelete(trash: $trash))
    }
}

struct RecordPanel: View {
    @EnvironmentObject private var studio: Studio
    let panel: Panel
    var body: some View {
        switch panel {
        case .rename(let id): if let r = studio.recording(id) { RenameSheet(record: r) }
        case .source(let id):
            if let r = studio.recording(id) {
                if r.capture != nil { MeetingFileSheet(record: r) } else { SourceSheet(record: r) }
            }
        case .export(let id): if let r = studio.recording(id) { ExportSheet(record: r) }
        default: EmptyView()
        }
    }
}

struct ConfirmDelete: ViewModifier {
    @EnvironmentObject private var studio: Studio
    @Binding var trash: Recording?
    func body(content: Content) -> some View {
        content.confirmationDialog(
            localized("Удалить запись из медиатеки?"),
            isPresented: Binding(get: { trash != nil }, set: { if !$0 { trash = nil } }),
            titleVisibility: .visible, presenting: trash
        ) { item in
            Button(localized("Удалить запись"), role: .destructive) { studio.delete(item) }
            Button(localized("Отмена"), role: .cancel) {}
        } message: { item in
            if let target = studio.assistantTarget(for: item.id), studio.assistantStates[target]?.job != nil {
                Text(localized("Текущие запросы по этой записи остановятся."))
            }
            if item.capture != nil {
                Text(
                    localized(
                        "Файл встречи «\(item.title)», расшифровка, чат и протокол будут удалены. Это может быть единственный экземпляр записи."
                    )
                )
            } else {
                Text(
                    localized(
                        "Расшифровка, чат, протокол и копия «\(item.title)» будут удалены. Оригинал в Finder не изменится."
                    )
                )
            }
        }
    }
}
