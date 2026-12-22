import AVKit
import SwiftUI
import UserNotifications
import ZvukCore

struct CopyPlayer: View {
    let url: URL
    var body: some View {
        FilePlayback(url: url)
            #if DEBUG
                .overlay {
                    // AVPlayer's remote layer isn't included in a cached NSView bitmap.
                    if Capture.target != nil { DemoPoster(url: url) }
                }
            #endif
    }
}

#if DEBUG
    private struct DemoPoster: View {
        let url: URL
        @State private var frame: CGImage?
        var body: some View {
            Color.clear.overlay {
                if let frame { Image(decorative: frame, scale: 1).resizable().scaledToFit() }
            }.task(id: url) {
                frame = try? await AVAssetImageGenerator(asset: AVURLAsset(url: url)).image(at: .zero).image
            }
        }
    }
#endif

private struct FilePlayback: NSViewRepresentable {
    let url: URL
    func makeNSView(context: Context) -> AVPlayerView {
        let view = AVPlayerView()
        view.controlsStyle = .inline
        view.player = AVPlayer(url: url)
        view.showsFullScreenToggleButton = true
        return view
    }
    func updateNSView(_ nsView: AVPlayerView, context: Context) {}
    static func dismantleNSView(_ view: AVPlayerView, coordinator: ()) {
        view.player?.pause()
        view.player = nil
    }
}

struct SourceSheet: View {
    @EnvironmentObject var studio: Studio
    let record: Recording
    @State private var confirm = false
    @State private var checking = false
    @State private var failure: String?
    @State private var confirmReduction = false
    @State private var reducing: Task<Void, Never>?
    @State private var saved: String?
    private var busy: Bool { checking || reducing != nil }
    private var originalPath: String {
        #if DEBUG
            if Capture.target != nil { return "~/Movies/" + record.source.lastPathComponent }
        #endif
        return record.source.path
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if let info = record.media, let file = studio.storage.copy(record) {
                let sourcePresent =
                    !record.originalMoved && FileManager.default.fileExists(atPath: record.source.path)
                Label(record.source.lastPathComponent, systemImage: "checkmark.shield.fill")
                    .foregroundStyle(Color.successInk).lineLimit(1).truncationMode(.middle)
                    .help(record.source.lastPathComponent)
                HStack(spacing: 24) {
                    CopyPlayer(url: file).id(file).frame(width: 306, height: 172).clipShape(
                        RoundedRectangle(cornerRadius: 9))
                    VStack(alignment: .leading, spacing: 5) {
                        Text("Оригинал").foregroundStyle(.secondary)
                        Text(bytes(info.original.size)).font(.title2.bold())
                        Text("Копия в Звукописи").foregroundStyle(.secondary).padding(.top, 10)
                        Text(bytes(info.copy.size)).font(.title2.bold())
                        Text(info.formatLabel).font(.caption).foregroundStyle(Color.detailInk)
                        Text(clock(info.duration)).monospacedDigit().foregroundStyle(Color.detailInk)
                            .accessibilityLabel("Длительность: \(clock(info.duration))")
                    }
                }
                VStack(alignment: .leading, spacing: 5) {
                    Text(info.sizeComparison).font(.headline)
                        .foregroundStyle(info.copy.size < info.original.size ? Color.successInk : Color.primary)
                    if let saved { Text(saved).foregroundStyle(Color.successInk) }
                    if info.compressed && sourcePresent {
                        Text("После преобразования качество может отличаться. Для монтажа сохраните оригинал.")
                            .font(.callout).foregroundStyle(Color.detailInk).fixedSize(
                                horizontal: false, vertical: true)
                    }
                }
                HStack {
                    Button("Показать копию в Finder") { NSWorkspace.shared.activateFileViewerSelecting([file]) }
                    if sourcePresent && info.standardMP4 != true {
                        Spacer()
                        Button("Уменьшить копию…") { confirmReduction = true }
                            .disabled(busy || !studio.canAnalyze)
                            .help("Создать MP4 из оригинала без повторной расшифровки")
                    }
                }
                Divider()
                if info.extraTracks {
                    Text(
                        "В оригинале есть дополнительные дорожки. В копии сохранены только основные звук и видео. Оригинал оставлен на месте."
                    ).fixedSize(horizontal: false, vertical: true)
                } else if !sourcePresent {
                    Text(
                        record.originalMoved
                            ? "Оригинал перемещён в Корзину." : "Оригинал отсутствует по прежнему пути."
                    ).foregroundStyle(.secondary)
                } else {
                    Text(originalPath).lineLimit(2).truncationMode(.middle).font(.caption).textSelection(
                        .enabled)
                    Text("Перед перемещением проверим оба файла. Место освободится после очистки Корзины.")
                        .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                if let failure { Text(failure).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true) }
                let removable = !info.extraTracks && sourcePresent
                HStack {
                    if let reducing {
                        ProgressView().controlSize(.small)
                        Text("Подготовка MP4…")
                        Spacer()
                        Button("Отменить") { reducing.cancel() }.disabled(reducing.isCancelled)
                    } else if checking {
                        ProgressView().controlSize(.small)
                        Text("Проверка файлов…")
                    } else if removable {
                        Button("Переместить оригинал в Корзину…", role: .destructive) { confirm = true }
                            .disabled(failure != nil)
                    }
                    if reducing == nil {
                        Spacer()
                        Button(removable ? "Оставить оригинал" : "Готово") { studio.sheet = nil }
                            .keyboardShortcut(.defaultAction).disabled(checking)
                    }
                }
            }
        }.padding(22).panelTitle("Копия в медиатеке") { if !busy { studio.sheet = nil } }
            .interactiveDismissDisabled(busy)
            .onDisappear { reducing?.cancel() }
            .confirmationDialog(
                "Пересоздать копию из оригинала?", isPresented: $confirmReduction, titleVisibility: .visible
            ) {
                Button("Уменьшить копию") { reduce() }
                Button("Отмена", role: .cancel) {}
            } message: {
                Text(
                    "Заменим копию только после проверки и только если новый MP4 меньше. Качество может измениться. Оригинал, текст и таймкоды сохранятся."
                )
            }
            .confirmationDialog(
                "Переместить исходный файл в Корзину?", isPresented: $confirm, titleVisibility: .visible
            ) {
                Button("В Корзину", role: .destructive) { trash() }
                Button("Отмена", role: .cancel) {}
            } message: {
                Text(record.source.path)
            }
    }
    private func reduce() {
        guard !busy, let old = record.media, studio.persist() else { return }
        failure = nil
        reducing = studio.runLocalJob {
            defer { reducing = nil }
            do {
                try await studio.reduceCopy(record)
                if let new = studio.recording(record.id)?.media {
                    saved = "Копия обновлена. Освобождено \(bytes(old.copy.size-new.copy.size))."
                }
            } catch {
                if !Task.isCancelled { failure = AppFailure.message(error, during: .copy) }
            }
        }
    }
    func trash() {
        guard !busy, studio.persist() else { return }
        checking = true
        let storage = studio.storage
        let r = record
        Task {
            do {
                try await Task.detached(priority: .userInitiated) {
                    try Media.trashConfirmedOriginal(r, storage: storage)
                }.value
                studio.change(r.id) { $0.originalMoved = true }
                studio.sheet = nil
            } catch { failure = AppFailure.message(error, during: .copy) }
            checking = false
        }
    }
}

struct ExportSheet: View {
    @EnvironmentObject var studio: Studio
    let record: Recording
    @State var options = ExportOptions()
    @State var failure: String?
    @State var copied = false
    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            Text(record.title).font(.headline).lineLimit(1)
            Picker("Формат", selection: $options.format) {
                ForEach(ExportFormat.allCases) { f in Text(f.rawValue.uppercased()).tag(f) }
            }.pickerStyle(.segmented).labelsHidden()
            Toggle("Таймкоды", isOn: options.format.timed ? .constant(true) : $options.timecodes).disabled(
                options.format.timed)
            Toggle("Имена спикеров", isOn: record.diarize ? $options.speakers : .constant(false)).disabled(
                !record.diarize)
            Toggle("Убрать слова-паразиты", isOn: $options.clean)
            let content = (try? options.render(record)) ?? ""
            ScrollView {
                Text(String(content.prefix(12000))).font(.system(.callout, design: .monospaced))
                    .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading).padding(10)
            }.frame(height: 170).background(.background, in: RoundedRectangle(cornerRadius: 8))
            if let failure { Text(failure).foregroundStyle(.red) }
            HStack {
                Button(copied ? "Скопировано" : "Скопировать") {
                    copyToClipboard(content)
                    copied = true
                }
                Spacer()
                Button("Сохранить…") {
                    let panel = NSSavePanel()
                    panel.nameFieldStringValue =
                        record.title.replacingOccurrences(of: "/", with: "-") + "." + options.format.rawValue
                    guard panel.runModal() == .OK, let url = panel.url else { return }
                    do {
                        try content.write(to: url, atomically: true, encoding: .utf8)
                        studio.sheet = nil
                    } catch { failure = AppFailure.message(error, during: .export) }
                }.keyboardShortcut(.defaultAction)
            }.disabled(content.isEmpty)
        }.padding(22).panelTitle("Экспорт расшифровки") { studio.sheet = nil }
    }
}

func copyToClipboard(_ value: String) {
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(value, forType: .string)
}

struct SettingsSheet: View {
    @EnvironmentObject var studio: Studio
    @AppStorage("notify") var notify = false
    @State private var message = ""
    @State private var voices = false
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Toggle("Уведомлять о расшифровке, протоколе и ответах в чате", isOn: $notify).onChange(of: notify) {
                _, on in
                if on {
                    Task {
                        if (try? await UNUserNotificationCenter.current().requestAuthorization(options: [
                            .alert, .sound,
                        ])) != true {
                            notify = false
                            message = "Разрешите уведомления в Системных настройках."
                        }
                    }
                }
            }
            Button("Показать медиатеку в Finder") { NSWorkspace.shared.open(studio.storage.root) }
            Button("Знакомые голоса…") { voices = true }
                .sheet(isPresented: $voices) { VoiceLibrarySheet() }
            Divider()
            Text("Протокол и чат").font(.headline)
            ConnectionView(provider: $studio.library.provider)
            Text(
                "Проверить текст, заменить подписи и отправить запрос можно во вкладках «Протокол» и «Чат»."
            ).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if !message.isEmpty { Text(message).foregroundStyle(.red) }
            HStack {
                Spacer()
                Button("Готово") { studio.sheet = nil }.keyboardShortcut(.defaultAction)
            }
        }.padding(22).panelTitle("Настройки") { studio.sheet = nil }.onDisappear { studio.persist() }
    }
}

struct ConnectionView: View {
    @EnvironmentObject var studio: Studio
    @Binding var provider: Provider
    var inline = false
    var compact = false
    var focusKey = 0
    var onKeyChange: () -> Void = {}
    @FocusState private var editingKey: Bool
    @State private var key = ""
    @State private var saved = false
    @State private var problem: String?
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if compact {
                providerPicker.pickerStyle(.menu)
            } else {
                providerPicker.pickerStyle(.segmented).labelsHidden()
            }
            if let cli = provider.executable {
                HStack(spacing: 7) {
                    Image(systemName: "terminal")
                    if provider != .codex || !provider.present || !compact {
                        Text(cli + " · " + (provider.present ? "найден на Mac" : "команда не найдена"))
                    }
                    if provider == .codex && provider.present {
                        Text(studio.codexAccess.status)
                            .foregroundStyle(studio.codexAccess == .rejected ? Color.errorInk : Color.detailInk)
                        Spacer()
                        if studio.codexAccess == .signingIn {
                            Button("Отменить вход") { studio.cancelCodexLogin() }
                        } else {
                            if studio.codexAccess == .rejected || studio.codexAccess == .missing {
                                Button("Войти в Codex…") { studio.signInCodex() }
                                    .help("Открыть вход в Codex в браузере")
                            }
                            Button {
                                studio.checkCLI(refresh: true)
                            } label: {
                                Image(systemName: "arrow.clockwise")
                            }.disabled(studio.codexAccess == .checking)
                                .help("Проверить сохранённый вход в Codex").accessibilityLabel(
                                    "Обновить статус входа")
                        }
                    }
                }.font(.callout)
            }
            AssistantPicker(provider: provider, compact: compact)
            if let cli = provider.executable, !provider.present {
                Text(
                    "Установите \(provider.rawValue), проверьте команду \(cli) --version в Терминале и выберите подключение заново."
                )
                .font(.callout).foregroundStyle(Color.errorInk).fixedSize(horizontal: false, vertical: true)
            }
            if provider.requiresKey {
                HStack {
                    SecureField(
                        saved ? "Ключ сохранён · можно заменить" : "API-ключ \(provider.company)", text: $key
                    )
                    .textFieldStyle(.roundedBorder)
                    .focused($editingKey)
                    .onChange(of: focusKey) { _, _ in editingKey = true }
                    Button("Сохранить ключ") {
                        do {
                            try Credentials.store(key, for: provider)
                            key = ""
                            saved = true
                            problem = nil
                            onKeyChange()
                        } catch { problem = error.localizedDescription }
                    }.disabled(key.isEmpty)
                    if saved {
                        Button(role: .destructive) {
                            do {
                                try Credentials.delete(provider)
                                saved = false
                                onKeyChange()
                            } catch {
                                problem = error.localizedDescription
                            }
                        } label: {
                            Image(systemName: "trash")
                        }.help("Удалить ключ из Связки ключей")
                    }
                }
                Text(
                    "Ключ хранится в Связке ключей macOS. Запросы оплачиваются по тарифу \(provider.company) API."
                )
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            } else if provider.present {
                if studio.codexAccess == .signingIn || !inline {
                    Text(
                        studio.codexAccess == .signingIn
                            ? "Завершите вход в браузере. Текст автоматически не отправится."
                            : "Используются модель и лимиты Codex CLI. Доступ к сервису проверяется при отправке."
                    )
                    .font(.callout).foregroundStyle(Color.detailInk).fixedSize(horizontal: false, vertical: true)
                }
                if let error = studio.loginFailure { Text(error).foregroundStyle(Color.errorInk) }
            }
            if let problem { Text(problem).foregroundStyle(.red) }
        }.onChange(of: provider, initial: true) { _, p in
            problem = nil
            key = ""
            saved = p.requiresKey && Credentials.exists(p)
            if p == .codex {
                studio.checkCLI()
                studio.loadCodexModels()
            }
        }
    }
    private var providerPicker: some View {
        Picker("Подключение", selection: $provider) {
            ForEach(Provider.allCases) { p in Text(p.rawValue).tag(p) }
        }
    }
}

struct AssistantReview: View {
    @EnvironmentObject var studio: Studio
    let record: Recording
    let target: AssistantTarget
    let close: () -> Void
    static let maskKey = "minutes.maskSpeakerLabels"
    @AppStorage(AssistantReview.maskKey) private var masked = true
    @State private var focusKey = 0
    private var provider: Provider { studio.library.provider }
    private var canReturn: Bool { target.isChat || record.minutes != nil }
    private func dismissError() {
        if studio.assistantStates[target]?.failure != nil { studio.assistantStates[target] = nil }
    }
    var body: some View {
        let preview = studio.preview(record, target: target, masked: masked)
        let count = preview.chunks.count
        GeometryReader { geometry in
            VStack(spacing: 0) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        ConnectionView(
                            provider: $studio.library.provider, inline: true, compact: geometry.size.width < 490,
                            focusKey: focusKey, onKeyChange: dismissError)
                        if case .failed(let service, let problem) = studio.assistantStates[target] {
                            issue(problem, service: service)
                        }
                        Divider()
                        HStack {
                            Text("Текст для \(provider.company)").font(.headline)
                            Spacer()
                            Text(count > 1 ? "Частей: \(count)" : "Реплик: \(record.transcript.phrases.count)")
                                .font(.callout).foregroundStyle(Color.detailInk)
                        }
                        if !record.transcript.names.isEmpty {
                            Toggle("Заменить подписи на «Спикер 1», «Спикер 2»", isOn: $masked)
                        }
                        if preview.text.isEmpty {
                            Text("В расшифровке нет реплик для отправки.").foregroundStyle(Color.detailInk)
                        } else {
                            Text(verbatim: preview.preview).textSelection(.enabled)
                                .font(.system(size: 14)).lineSpacing(4).monospacedDigit()
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading).padding(16)
                }
                Divider()
                VStack(alignment: .leading, spacing: 9) {
                    Text("Проверьте личные данные. Отправим текст и инструкцию. Аудио и видео останутся на Mac.")
                        .foregroundStyle(Color.detailInk).font(.callout).fixedSize(
                            horizontal: false, vertical: true)
                    HStack {
                        if canReturn {
                            Button(target.isChat ? "К чату" : "К протоколу") {
                                dismissError()
                                close()
                            }
                        }
                        Spacer()
                        Button("Отправить в \(provider.company)") {
                            if studio.startAssistant(target, approved: preview, masked: masked) != nil { close() }
                        }.buttonStyle(.borderedProminent)
                            .disabled(
                                preview.text.isEmpty || !provider.present
                                    || (provider == .codex
                                        && (studio.loadingModels || !studio.codexAccess.canSend))
                            )
                    }
                }.padding(.horizontal, 16).padding(.vertical, 12)
            }
        }
        .onChange(of: provider) { _, _ in
            dismissError()
            studio.persist()
        }
        .onChange(of: studio.codexAccess) { _, value in
            if value == .saved, studio.assistantStates[target]?.failure?.action == .login { dismissError() }
        }
        #if DEBUG
            .onReceive(Capture.minutesAction) { action in
                guard Capture.target != nil else { return }
                switch action {
                case .toggle: masked.toggle()
                case .offline:
                    studio.assistantStates[target] = .failed(
                        .codex, .describe(URLError(.notConnectedToInternet), provider: .codex))
                case .rejected:
                    studio.reportCodexFailure()
                    studio.assistantStates[target] = .failed(.codex, .expired)
                }
            }
        #endif
    }
    private func issue(_ failure: MinutesFailure, service: Provider) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Label(failure.title, systemImage: "exclamationmark.triangle.fill").font(.headline)
                    .foregroundStyle(Color.errorInk)
                Spacer(minLength: 4)
                if let code = failure.code { Text(code).font(.caption).foregroundStyle(Color.detailInk) }
                Button {
                    dismissError()
                } label: {
                    Label("Скрыть ошибку", systemImage: "xmark").labelStyle(.iconOnly)
                }.buttonStyle(.plain).help("Скрыть ошибку")
            }
            if service == provider {
                Text(failure.nextStep)
                if failure.action == .key {
                    Button("Ввести ключ") { focusKey += 1 }.buttonStyle(.link)
                }
            } else {
                Text("Не удалось отправить запрос через \(service.rawValue). Сейчас выбрано другое подключение.")
            }
            if let part = failure.part { Text(part).font(.callout).foregroundStyle(Color.detailInk) }
            if record.minutes != nil && !target.isChat {
                Text("Предыдущий протокол сохранён.").font(.callout).foregroundStyle(Color.detailInk)
            }
        }.fixedSize(horizontal: false, vertical: true)
    }
}
