import SwiftUI
import ZvukCore

struct CollectionView: View {
    @EnvironmentObject private var studio: Studio
    let rows: [Recording]
    let title: String
    let selection: UUID?
    @Binding var trash: Recording?
    @Binding var removeProject: Project?
    @AppStorage(Preference.layout) private var layout = LibraryLayout.gallery
    @AppStorage(Preference.sort) private var sort = LibraryOrder.date
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private var compact: Bool { selection != nil }
    private var gallery: Bool { !compact && layout == .gallery && studio.destination != .queue }
    private var heading: String {
        if !studio.query.isEmpty { return localized("Найдено: \(rows.count)") }
        return compact && studio.destination == .all ? localized("Записи") : title
    }
    var body: some View {
        VStack(spacing: 0) {
            header
            if rows.isEmpty {
                empty.frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        if gallery {
                            LazyVGrid(
                                columns: [GridItem(.adaptive(minimum: 245), spacing: 21, alignment: .top)],
                                alignment: .leading,
                                spacing: 29
                            ) {
                                ForEach(rows) { r in item(r) }
                            }.padding(.horizontal, 31).padding(.top, 4).padding(.bottom, 29)
                        } else {
                            LazyVStack(alignment: .leading, spacing: 0) {
                                ForEach(Array(rows.enumerated()), id: \.element.id) { index, r in
                                    if compact && sort == .date
                                        && (index == 0
                                            || !Calendar.current.isDate(
                                                r.displayDate, inSameDayAs: rows[index - 1].displayDate))
                                    {
                                        Text(r.dayLabel).font(.system(size: 12, weight: .semibold))
                                            .foregroundStyle(Color.detailInk).padding(.horizontal, 12)
                                            .padding(.top, index == 0 ? 1 : 19).padding(.bottom, 7)
                                    }
                                    item(r).id(r.id)
                                    if !compact { Divider() }
                                }
                            }.padding(.horizontal, compact ? 11 : 31).padding(.bottom, 20)
                        }
                    }
                    .onChange(of: selection, initial: true) { _, id in
                        if let id { proxy.scrollTo(id) }
                    }
                }
            }
        }
        .animation(reduceMotion ? nil : .smooth(duration: 0.22), value: layout)
    }
    private var header: some View {
        HStack(spacing: compact ? 6 : 17) {
            Text(heading).font(.system(size: compact ? 21 : 29, weight: .semibold)).tracking(-0.5)
                .lineLimit(1).help(heading)
            Spacer(minLength: 0)
            if let project = studio.library.projects.first(where: { $0.id == studio.selectedProject }), !compact {
                Menu {
                    Button(localized("Изменить проект…")) { studio.sheet = .project(project.id) }
                    Button(localized("Удалить проект…"), role: .destructive) { removeProject = project }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().help(
                    localized("Действия с проектом"))
            }
            Menu {
                Picker(localized("Сортировка"), selection: $sort) {
                    ForEach(LibraryOrder.allCases, id: \.self) {
                        Text(InterfaceLanguage.current.label($0.rawValue)).tag($0)
                    }
                }.pickerStyle(.inline)
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "line.3.horizontal.decrease")
                    if !compact { Text(InterfaceLanguage.current.label(sort.rawValue)) }
                }.font(.system(size: 14)).foregroundStyle(Color.detailInk).padding(5)
            }.menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().help(localized("Сортировка"))
            if compact {
                IconButton(localized("Вернуться в медиатеку"), "square.grid.2x2") { studio.previewID = nil }
            } else if studio.destination != .queue {
                LibraryLayoutPicker()
            }
        }.padding(.horizontal, compact ? 19 : 31).frame(height: compact ? 67 : 93)
    }
    private var empty: some View {
        ContentUnavailableView {
            if !studio.query.isEmpty {
                Label(localized("Ничего не найдено"), systemImage: "magnifyingglass")
            } else if studio.destination == .queue {
                Label(localized("Очередь пуста"), systemImage: "checkmark.circle")
            } else if studio.destination == .favorites {
                Label(localized("В избранном пока пусто"), systemImage: "star")
            } else {
                Label(localized("Добавьте первую запись"), systemImage: "waveform.badge.plus")
            }
        } description: {
            if studio.destination == .favorites && studio.query.isEmpty {
                Text(localized("Поставьте звезду на обложке нужной записи."))
            } else if !studio.query.isEmpty {
                Text(localized("Проверьте название или фразу из записи."))
            } else {
                Text(localized("Перетащите сюда аудио или видео из Finder."))
            }
        } actions: {
            if !studio.query.isEmpty {
                Button(localized("Сбросить поиск")) { studio.query = "" }
            } else if studio.destination == .favorites {
                Button(localized("Все записи")) { studio.show(.all) }
            } else {
                HStack {
                    Button(localized("Выбрать файлы…")) { studio.pickFiles() }.buttonStyle(.borderedProminent)
                    MeetingButton(recorder: studio.recorder, compact: true)
                }.controlSize(.large)
            }
        }
    }
    private func item(_ record: Recording) -> some View {
        LibraryItem(
            record: record, compact: compact, gallery: gallery, selected: record.id == selection,
            grouped: sort == .date, delete: { trash = record })
    }
}

private struct LibraryItem: View {
    @EnvironmentObject private var studio: Studio
    @Environment(\.openWindow) private var openWindow
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let record: Recording
    let compact, gallery, selected, grouped: Bool
    let delete: () -> Void
    @State private var hovering = false
    private var project: Project? { studio.library.projects.first { $0.id == record.projectID } }
    private var duration: String { record.media.map { clock($0.duration) } ?? "—" }
    private var working: Bool { record.status.working || record.status == .queued }
    private var hit: Phrase? {
        guard !studio.query.isEmpty else { return nil }
        return record.transcript.phrases.first { $0.text.localizedCaseInsensitiveContains(studio.query) }
    }
    var body: some View {
        Group {
            if gallery { card } else { row }
        }
        .contentShape(Rectangle())
        .onTapGesture { studio.selectPreview(record) }
        .onHover { hovering = $0 }
        .focusable()
        .onKeyPress(.return) {
            if selected { return .ignored }
            studio.selectPreview(record)
            return .handled
        }
        .accessibilityElement(children: .contain)
        .accessibilityAction(named: localized("Открыть запись")) { studio.selectPreview(record) }
        .contextMenu { menu }
    }
    private var title: some View {
        Text(record.title).font(.system(size: gallery ? 16 : 14, weight: .semibold)).lineLimit(gallery ? 2 : 1)
            .foregroundStyle(selected ? Color.focusInk : .primary)
            .help(record.title + " · " + record.creationLabel)
    }
    private var projectName: some View {
        HStack(spacing: 6) {
            Circle().fill(project.map { palette($0.color) } ?? Color.secondary).frame(width: 8, height: 8)
            Text(project?.name ?? localized("Без проекта")).lineLimit(1)
        }.help(project?.name ?? localized("Без проекта"))
    }
    private var card: some View {
        VStack(alignment: .leading, spacing: 6) {
            Color.clear.aspectRatio(1.72, contentMode: .fit)
                .background {
                    RecordingCover(record: record)
                        .scaleEffect(hovering && !reduceMotion ? 1.045 : 1)
                        .animation(reduceMotion ? nil : .easeOut(duration: 0.36), value: hovering)
                }
                .overlay {
                    LinearGradient(
                        colors: [.black.opacity(0.14), .clear, .black.opacity(0.26)], startPoint: .top,
                        endPoint: .bottom)
                }
                .overlay(alignment: .topLeading) {
                    Image(systemName: record.media?.video == true ? "video" : "waveform")
                        .font(.system(size: 14, weight: .medium)).frame(width: 29, height: 29)
                        .background(.black.opacity(0.25), in: Circle()).padding(11)
                }
                .overlay(alignment: .topTrailing) {
                    FavoriteButton(record: record)
                        .shadow(color: .black.opacity(0.32), radius: 3, y: 1).padding(8)
                        .opacity(record.favorite == true || hovering ? 1 : 0)
                }
                .overlay(alignment: .bottomTrailing) {
                    if record.media != nil {
                        Text(duration).monospacedDigit().font(.system(size: 12, weight: .medium))
                            .padding(.horizontal, 8).padding(.vertical, 4).background(
                                .black.opacity(0.58), in: RoundedRectangle(cornerRadius: 7)
                            )
                            .padding(11)
                    }
                }
                .overlay(alignment: .bottomLeading) {
                    Menu {
                        menu
                    } label: {
                        Image(systemName: "ellipsis").frame(width: 29, height: 29)
                            .background(.black.opacity(0.4), in: Circle())
                    }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().padding(9)
                    .environment(\.colorScheme, .dark)
                    .opacity(hovering ? 1 : 0).help(localized("Действия с записью"))
                }
                .overlay(alignment: .bottom) {
                    if studio.working == record.id {
                        ProgressView(value: studio.fraction).progressViewStyle(.linear)
                    }
                }
                .foregroundStyle(.white)
                .clipShape(RoundedRectangle(cornerRadius: 15, style: .continuous))
                .padding(.bottom, 6)
            title
            HStack(spacing: 6) {
                projectName
                Text("·")
                Text(InterfaceLanguage.current == .en ? record.dateLabel : record.dateLabel.lowercased())
                    .monospacedDigit().lineLimit(1).layoutPriority(1)
            }.font(.system(size: 13)).foregroundStyle(Color.detailInk).help(record.creationLabel)
            if let hit { match(hit) }
            status
        }.frame(maxWidth: .infinity, alignment: .topLeading)
    }
    private var row: some View {
        HStack(spacing: compact ? 10 : 16) {
            RecordingCover(record: record)
                .frame(width: compact ? 44 : 74, height: compact ? 44 : 51)
                .overlay(alignment: .bottomTrailing) {
                    if record.media?.video == true {
                        Image(systemName: "video.fill").foregroundStyle(.white).font(.caption2).padding(4)
                            .background(.black.opacity(0.48), in: RoundedRectangle(cornerRadius: 5)).padding(3)
                    }
                }.clipShape(RoundedRectangle(cornerRadius: 10))
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 5) {
                    title
                    if record.favorite == true {
                        Image(systemName: "star.fill").foregroundStyle(Color.orange).font(.caption)
                    }
                }
                if compact {
                    HStack(spacing: 5) {
                        Text(grouped ? record.timeLabel : record.dateLabel).monospacedDigit().fixedSize()
                        if grouped {
                            Text("·")
                            Text(project?.name ?? localized("Без проекта")).lineLimit(1)
                        }
                        Spacer(minLength: 0)
                        if record.media != nil { Text(duration).monospacedDigit().fixedSize() }
                    }.font(.system(size: 12)).foregroundStyle(Color.detailInk).help(record.creationLabel)
                }
                if let hit { match(hit) }
                status
            }.frame(maxWidth: .infinity, alignment: .leading)
            if !compact {
                Group {
                    projectName.frame(width: 112, alignment: .leading)
                    Text(record.dateLabel).frame(width: 156, alignment: .leading).monospacedDigit().help(
                        record.creationLabel)
                    Text(duration).frame(width: 62, alignment: .trailing).monospacedDigit()
                }.foregroundStyle(Color.detailInk).font(.system(size: 13))
                Menu {
                    menu
                } label: {
                    Image(systemName: "ellipsis").frame(width: 26, height: 28)
                }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().help(
                    localized("Действия с записью"))
            }
        }.padding(.horizontal, compact ? 10 : 9).padding(.vertical, compact ? 13 : 14)
            .background(
                selected ? Color.highlight : hovering ? Color.rollover.opacity(0.6) : .clear,
                in: RoundedRectangle(cornerRadius: 12))
    }
    private func match(_ phrase: Phrase) -> some View {
        Text("\(clock(phrase.start)) · \(phrase.text)").foregroundStyle(Color.focusInk).font(.caption).lineLimit(1)
    }
    @ViewBuilder private var status: some View {
        if let failure = record.failure {
            let message = AppFailure.savedMessage(failure)
            Text(message).foregroundStyle(Color.errorInk).font(.callout)
                .lineLimit(compact ? 2 : 4).help(message)
        }
        if working {
            HStack(spacing: 6) {
                Text(InterfaceLanguage.current.label(record.status.rawValue)).lineLimit(1)
                if studio.working == record.id {
                    Text(studio.fraction, format: .percent.precision(.fractionLength(0))).monospacedDigit()
                }
                Button {
                    studio.cancel(record.id)
                } label: {
                    Image(systemName: "xmark.circle")
                }.buttonStyle(.plain).help(localized("Отменить"))
            }.font(.callout).foregroundStyle(Color.focusInk)
            if studio.working == record.id && !gallery {
                ProgressView(value: studio.fraction).frame(maxWidth: 190)
            }
        } else if record.status != .ready {
            Button(record.status == .draft ? localized("Запустить…") : localized("Повторить…")) {
                if record.canTranscribeCapture { studio.transcribeCapture(record) } else { studio.open(record) }
            }.controlSize(.small)
        } else if let target = studio.assistantTarget(for: record.id), let state = studio.assistantStates[target] {
            switch state {
            case .running(let job): AssistantQueueProgress(job: job)
            case .failed(_, let issue):
                Label(
                    target.isChat ? localized("Ошибка чата") : localized("Сбой протокола"),
                    systemImage: "exclamationmark.triangle"
                )
                .font(.callout).foregroundStyle(Color.errorInk).help(issue.localizedDescription)
            case .ready:
                Label(
                    target.isChat ? localized("Ответ готов") : localized("Протокол готов"),
                    systemImage: "checkmark.circle"
                )
                .font(.callout).foregroundStyle(Color.successInk)
            }
        } else if record.canTranscribeCapture {
            Text(localized("Без расшифровки")).font(.caption).foregroundStyle(Color.detailInk)
        }
    }
    @ViewBuilder private var menu: some View {
        if record.playable {
            Button(localized("Быстрый просмотр")) { studio.selectPreview(record) }
            Button(localized("Открыть редактор")) { studio.open(record) }
            Button(localized("В новом окне")) { openWindow(id: "editor", value: record.id) }
            Divider()
        }
        Button(record.favorite == true ? localized("Убрать из избранного") : localized("В избранное")) {
            studio.toggleFavorite(record.id)
        }
        Button(localized("Название и проект…")) { studio.sheet = .rename(record.id) }
        if record.canTranscribeCapture { Button(localized("Расшифровать…")) { studio.transcribeCapture(record) } }
        if record.status == .failed && record.capture == nil {
            Button(localized("Проверить и повторить…")) { studio.open(record) }
        }
        if record.capture != nil { Button(localized("Файл встречи…")) { studio.sheet = .source(record.id) } }
        if record.status == .ready {
            if studio.assistantStates[.minutes(record.id)]?.job != nil {
                Button(localized("Остановить составление протокола")) { studio.stopAssistant(.minutes(record.id)) }
            }
            if studio.assistantStates[.chat(record.id)]?.job != nil {
                Button(localized("Остановить ответ в чате")) { studio.stopAssistant(.chat(record.id)) }
            }
            if record.capture == nil {
                Button(localized("Оригинал и копия…")) { studio.sheet = .source(record.id) }
            }
            if !record.transcript.phrases.isEmpty {
                Button(localized("Экспорт…")) { studio.sheet = .export(record.id) }
            }
        }
        if working {
            Button(localized("Отменить")) { studio.cancel(record.id) }
        } else {
            Button(localized("Удалить запись…"), role: .destructive, action: delete)
        }
    }
}

struct FavoriteButton: View {
    @EnvironmentObject private var studio: Studio
    let record: Recording
    var body: some View {
        IconButton(
            record.favorite == true ? localized("Убрать из избранного") : localized("В избранное"),
            record.favorite == true ? "star.fill" : "star", tint: .white
        ) {
            studio.toggleFavorite(record.id)
        }
    }
}
