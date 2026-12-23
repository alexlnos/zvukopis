import SwiftUI
import ZvukCore

struct AssistantPicker: View {
    @EnvironmentObject private var studio: Studio
    let provider: Provider
    var compact = false
    var body: some View {
        let options = studio.availableModels(provider)
        let selection = studio.assistant(provider)
        let model = options.first { $0.id == selection.model }
        HStack(alignment: .bottom, spacing: compact ? 8 : 14) {
            VStack(alignment: .leading, spacing: 5) {
                Text(localized("Модель")).font(.callout).foregroundStyle(Color.detailInk)
                Picker(
                    localized("Модель"),
                    selection: Binding(
                        get: { selection.model },
                        set: { id in
                            studio.chooseAssistant(AssistantSettings(model: id), for: provider)
                        })
                ) {
                    ForEach(options) { value in Text(value.title).tag(value.id) }
                }.labelsHidden().help(model?.title ?? selection.model)
            }
            if provider == .codex {
                Button {
                    studio.loadCodexModels(refresh: true)
                } label: {
                    if studio.loadingModels {
                        ProgressView().controlSize(.small)
                    } else {
                        Image(systemName: "arrow.down.circle")
                    }
                }.disabled(studio.loadingModels)
                    .accessibilityLabel(localized("Обновить список моделей Codex"))
                    .help(localized("Получить список моделей Codex для вашего аккаунта"))
            }
            VStack(alignment: .leading, spacing: 5) {
                Text(localized("Уровень рассуждения")).font(.callout).foregroundStyle(Color.detailInk)
                Picker(
                    localized("Уровень рассуждения"),
                    selection: Binding(
                        get: { selection.effort },
                        set: { value in
                            studio.chooseAssistant(
                                AssistantSettings(model: selection.model, effort: value), for: provider)
                        })
                ) {
                    let automatic =
                        model?.defaultLevel.map { localized("Авто · ") + AssistantModel.label($0) }
                        ?? localized("Авто")
                    Text(automatic).tag("")
                    ForEach(model?.levels ?? [], id: \.self) { value in
                        Text(AssistantModel.label(value)).tag(value)
                    }
                }.labelsHidden().disabled(model?.levels.isEmpty ?? true)
                    .help(localized("Высокие уровни могут увеличить время и расход лимита."))
            }.frame(width: compact ? 155 : 193)
        }
        if provider == .codex, let warning = studio.modelWarning {
            Text(warning).font(.callout).foregroundStyle(Color.errorInk)
        }
    }
}

struct CitationLinks: View {
    let ids: [UUID]
    let transcript: Transcript
    let jump: (Int) -> Void
    var body: some View {
        let rows = ids.compactMap { id in transcript.phrases.firstIndex(where: { $0.id == id }) }
        if rows.isEmpty && !ids.isEmpty {
            Text(localized("Реплика изменена. Проверьте актуальный текст.")).font(.caption).foregroundStyle(
                Color.detailInk)
        } else {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 14) {
                    ForEach(rows, id: \.self) { index in
                        let phrase = transcript.phrases[index]
                        Button {
                            jump(index)
                        } label: {
                            Label(clock(phrase.start), systemImage: "play.circle").monospacedDigit()
                        }.buttonStyle(.plain).foregroundStyle(Color.actionInk)
                            .help(phrase.text).accessibilityLabel(localized("Слушать с \(clock(phrase.start))"))
                    }
                }
            }.frame(height: 23).font(.callout)
        }
    }
}

struct RecordingChat: View {
    @EnvironmentObject private var studio: Studio
    let record: Recording
    let jump: (Int) -> Void
    @State private var reviewing = false
    @State private var confirmClear = false
    @FocusState private var focused: Bool
    private var target: AssistantTarget { .chat(record.id) }
    private var question: String { studio.questions[record.id] ?? "" }
    private var messages: [ChatExchange] { record.chat ?? [] }
    private var trimmed: String { question.trimmingCharacters(in: .whitespacesAndNewlines) }
    var body: some View {
        let state = studio.assistantStates[target]
        Group {
            if let job = state?.job {
                ScrollView { GenerationProgress(job: job) }
            } else if reviewing || state?.failure != nil {
                AssistantReview(record: record, target: target) { reviewing = false }
                    .onAppear { if state?.failure != nil { reviewing = true } }
            } else {
                conversation.onAppear { studio.markAssistantRead(target) }
            }
        }
        #if DEBUG
            .onReceive(Capture.reviewQuestion) { question in
                guard Capture.target != nil else { return }
                studio.questions[record.id] = question
                reviewing = true
            }
        #endif
    }
    private var conversation: some View {
        VStack(spacing: 0) {
            HStack {
                Text(localized("Чат по записи")).font(.headline)
                Spacer()
                if !messages.isEmpty {
                    Button(localized("Очистить…")) { confirmClear = true }.controlSize(.small)
                }
            }.padding(.horizontal, 16).frame(height: 44)
            Divider()
            ScrollViewReader { reader in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 16) {
                        if messages.isEmpty {
                            Text(localized("Спросите о встрече. В ответе можно перейти к фрагментам записи."))
                                .foregroundStyle(Color.detailInk).fixedSize(horizontal: false, vertical: true)
                            ForEach(
                                [
                                    localized("О чём договорились?"),
                                    localized("Кто за что отвечает и какие сроки назвали?"),
                                    localized("Что осталось нерешённым?"),
                                ], id: \.self
                            ) { example in
                                Button(example) {
                                    studio.questions[record.id] = example
                                    focused = true
                                }
                                .buttonStyle(.link).multilineTextAlignment(.leading)
                            }
                        }
                        ForEach(messages) { item in
                            VStack(alignment: .leading, spacing: 9) {
                                Text(item.question).font(.headline).textSelection(.enabled)
                                Text(item.answer).font(.system(size: 15)).lineSpacing(3).textSelection(.enabled)
                                if !item.phraseIDs.isEmpty {
                                    CitationLinks(ids: item.phraseIDs, transcript: record.transcript, jump: jump)
                                }
                                HStack {
                                    Text("\(item.provider.rawValue) · \(item.settings.label)").font(.caption)
                                        .foregroundStyle(Color.detailInk).lineLimit(1)
                                    Spacer()
                                    Button {
                                        copyToClipboard(item.answer)
                                    } label: {
                                        Label(localized("Скопировать ответ"), systemImage: "doc.on.doc")
                                            .labelStyle(
                                                .iconOnly)
                                    }.buttonStyle(.plain).help(localized("Скопировать ответ"))
                                }
                                Divider()
                            }.id(item.id)
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading).padding(18)
                }.onChange(of: messages.last?.id, initial: true) { _, id in
                    if let id { reader.scrollTo(id, anchor: .bottom) }
                }
            }
            Divider()
            VStack(alignment: .leading, spacing: 8) {
                TextField(
                    localized("Задайте вопрос по расшифровке"),
                    text: Binding(get: { question }, set: { studio.questions[record.id] = $0 }),
                    axis: .vertical
                )
                .textFieldStyle(.roundedBorder).lineLimit(1...4).focused($focused)
                HStack {
                    if trimmed.count > 2000 {
                        Text(localized("Сократите вопрос до 2 000 символов.")).foregroundStyle(Color.errorInk)
                            .font(
                                .caption)
                    } else {
                        Text(localized("Сначала покажем текст для отправки.")).font(.caption).foregroundStyle(
                            Color.detailInk)
                    }
                    Spacer()
                    Button(localized("Проверить и отправить…")) { reviewing = true }
                        .keyboardShortcut(.return, modifiers: .command)
                        .disabled(trimmed.isEmpty || trimmed.count > 2000 || record.transcript.phrases.isEmpty)
                }
            }.padding(14)
        }.confirmationDialog(
            localized("Очистить чат этой записи?"), isPresented: $confirmClear, titleVisibility: .visible
        ) {
            Button(localized("Очистить чат"), role: .destructive) {
                studio.change(record.id, save: false) { $0.chat = nil }
                if !studio.persist() { studio.change(record.id, save: false) { $0.chat = messages } }
            }
            Button(localized("Отмена"), role: .cancel) {}
        } message: {
            Text(localized("Вопросы и ответы удалятся с этого Mac. Расшифровка и протокол сохранятся."))
        }
    }
}

struct AssistantQueueProgress: View {
    @ObservedObject var job: AssistantJob
    var body: some View {
        HStack(spacing: 6) {
            ProgressView().controlSize(.small)
            Text(job.request.question == nil ? localized("Протокол") : localized("Ответ в чате"))
            if job.total > 1 { Text("\(job.part)/\(job.total)").monospacedDigit() }
        }.font(.callout).help(job.stage)
    }
}

struct GenerationProgress: View {
    @EnvironmentObject private var studio: Studio
    @ObservedObject var job: AssistantJob
    var body: some View {
        let request = job.request
        let chat = request.question != nil
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text(chat ? localized("Ищем ответ в записи") : localized("Составляем протокол")).font(
                    .title2.weight(.semibold))
                Spacer(minLength: 8)
                Button(localized("Остановить")) {
                    studio.stopAssistant(chat ? .chat(request.recordingID) : .minutes(request.recordingID))
                }
            }
            if let question = request.question {
                Text(verbatim: question).font(.headline).textSelection(.enabled)
            }
            Text("\(request.provider.rawValue) · \(request.settings.label)").font(.callout)
                .foregroundStyle(Color.detailInk)
            Divider()
            HStack {
                ProgressView().controlSize(.small)
                Text(job.stage).font(.headline)
                Spacer()
                TimelineView(.periodic(from: job.started, by: 1)) { ctx in
                    Text(clock(ctx.date.timeIntervalSince(job.started))).monospacedDigit().foregroundStyle(
                        Color.detailInk)
                }
            }
            if job.total > 1 {
                ProgressView(value: Double(job.finished), total: Double(job.total))
                Text(localized("Часть \(job.part) из \(job.total) · Готово: \(job.finished)")).font(.callout)
                    .foregroundStyle(
                        Color.detailInk)
            }
            Text(localized("Можно закрыть окно или открыть другую запись. Результат сохранится здесь.")).font(
                .callout
            )
            .foregroundStyle(Color.detailInk).fixedSize(horizontal: false, vertical: true)
            if !job.summary.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text(localized("Сводка модели")).font(.headline)
                    Text(verbatim: job.summary).lineSpacing(3).textSelection(.enabled)
                }
            }
        }.frame(maxWidth: .infinity, alignment: .leading).padding(18)
    }
}
