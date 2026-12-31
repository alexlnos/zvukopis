import AVKit
import SwiftUI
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
    @Environment(\.dismiss) private var dismiss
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
                        Text(localized("Оригинал")).foregroundStyle(.secondary)
                        Text(bytes(info.original.size)).font(.title2.bold())
                        Text(localized("Копия в Звукописи")).foregroundStyle(.secondary).padding(.top, 10)
                        Text(bytes(info.copy.size)).font(.title2.bold())
                        Text(info.formatLabel).font(.caption).foregroundStyle(Color.detailInk)
                        Text(clock(info.duration)).monospacedDigit().foregroundStyle(Color.detailInk)
                            .accessibilityLabel(localized("Длительность: \(clock(info.duration))"))
                    }
                }
                VStack(alignment: .leading, spacing: 5) {
                    Text(info.sizeComparison).font(.headline)
                        .foregroundStyle(info.copy.size < info.original.size ? Color.successInk : Color.primary)
                    if let saved { Text(saved).foregroundStyle(Color.successInk) }
                    if info.compressed && sourcePresent {
                        Text(
                            localized(
                                "После преобразования качество может отличаться. Для монтажа сохраните оригинал.")
                        )
                        .font(.callout).foregroundStyle(Color.detailInk).fixedSize(
                            horizontal: false, vertical: true)
                    }
                }
                HStack {
                    Button(localized("Показать копию в Finder")) {
                        NSWorkspace.shared.activateFileViewerSelecting([file])
                    }
                    if sourcePresent && info.standardMP4 != true {
                        Spacer()
                        Button(localized("Уменьшить копию…")) { confirmReduction = true }
                            .disabled(busy || !studio.canAnalyze)
                            .help(localized("Создать MP4 из оригинала без повторной расшифровки"))
                    }
                }
                Divider()
                if info.extraTracks {
                    Text(
                        localized(
                            "В оригинале есть дополнительные дорожки. В копии сохранены только основные звук и видео. Оригинал оставлен на месте."
                        )
                    ).fixedSize(horizontal: false, vertical: true)
                } else if !sourcePresent {
                    Text(
                        record.originalMoved
                            ? localized("Оригинал перемещён в Корзину.")
                            : localized("Оригинал отсутствует по прежнему пути.")
                    ).foregroundStyle(.secondary)
                } else {
                    Text(originalPath).lineLimit(2).truncationMode(.middle).font(.caption).textSelection(
                        .enabled)
                    Text(
                        localized(
                            "Перед перемещением проверим оба файла. Место освободится после очистки Корзины.")
                    )
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                if let failure { Text(failure).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true) }
                let removable = !info.extraTracks && sourcePresent
                HStack {
                    if let reducing {
                        ProgressView().controlSize(.small)
                        Text(localized("Подготовка MP4…"))
                        Spacer()
                        Button(localized("Отменить")) { reducing.cancel() }.disabled(reducing.isCancelled)
                    } else if checking {
                        ProgressView().controlSize(.small)
                        Text(localized("Проверка файлов…"))
                    } else if removable {
                        Button(localized("Переместить оригинал в Корзину…"), role: .destructive) { confirm = true }
                            .disabled(failure != nil)
                    }
                    if reducing == nil {
                        Spacer()
                        Button(removable ? localized("Оставить оригинал") : localized("Готово")) { dismiss() }
                            .keyboardShortcut(.defaultAction).disabled(checking)
                    }
                }
            }
        }.padding(22).panelTitle(localized("Копия в медиатеке")) { if !busy { dismiss() } }
            .interactiveDismissDisabled(busy)
            .onDisappear { reducing?.cancel() }
            .confirmationDialog(
                localized("Пересоздать копию из оригинала?"), isPresented: $confirmReduction,
                titleVisibility: .visible
            ) {
                Button(localized("Уменьшить копию")) { reduce() }
                Button(localized("Отмена"), role: .cancel) {}
            } message: {
                Text(
                    localized(
                        "Заменим копию только после проверки и только если новый MP4 меньше. Качество может измениться. Оригинал, текст и таймкоды сохранятся."
                    )
                )
            }
            .confirmationDialog(
                localized("Переместить исходный файл в Корзину?"), isPresented: $confirm, titleVisibility: .visible
            ) {
                Button(localized("В Корзину"), role: .destructive) { trash() }
                Button(localized("Отмена"), role: .cancel) {}
            } message: {
                Text(record.source.path)
            }
    }
    private func reduce() {
        guard !busy, studio.canAnalyze, let old = record.media, studio.persist() else { return }
        guard studio.reserveFile(record.id) else {
            failure = localized("Файл занят в другом окне или уже удалён.")
            return
        }
        failure = nil
        reducing = studio.runLocalJob {
            defer {
                studio.releaseFile(record.id)
                reducing = nil
            }
            do {
                try await studio.reduceCopy(record)
                if let new = studio.recording(record.id)?.media {
                    saved = localized("Копия обновлена. Освобождено \(bytes(old.copy.size-new.copy.size)).")
                }
            } catch {
                if !Task.isCancelled { failure = AppFailure.message(error, during: .copy) }
            }
        }
    }
    func trash() {
        guard !busy, studio.persist() else { return }
        guard studio.reserveFile(record.id) else {
            failure = localized("Файл занят в другом окне или уже удалён.")
            return
        }
        checking = true
        let storage = studio.storage
        let r = record
        Task {
            defer { studio.releaseFile(r.id) }
            do {
                try await Task.detached(priority: .userInitiated) {
                    try Media.trashConfirmedOriginal(r, storage: storage)
                }.value
                studio.change(r.id) { $0.originalMoved = true }
                dismiss()
            } catch { failure = AppFailure.message(error, during: .copy) }
            checking = false
        }
    }
}

struct ExportSheet: View {
    @EnvironmentObject var studio: Studio
    @Environment(\.dismiss) private var dismiss
    let record: Recording
    @State var options = ExportOptions()
    @State var failure: String?
    @State var copied = false
    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            Text(record.title).font(.headline).lineLimit(1)
            Picker(localized("Формат"), selection: $options.format) {
                ForEach(ExportFormat.allCases) { f in Text(f.rawValue.uppercased()).tag(f) }
            }.pickerStyle(.segmented).labelsHidden()
            Toggle(localized("Таймкоды"), isOn: options.format.timed ? .constant(true) : $options.timecodes)
                .disabled(
                    options.format.timed)
            Toggle(localized("Имена спикеров"), isOn: record.diarize ? $options.speakers : .constant(false))
                .disabled(
                    !record.diarize)
            Toggle(localized("Убрать слова-паразиты"), isOn: $options.clean)
            let content = (try? options.render(record)) ?? ""
            ScrollView {
                Text(String(content.prefix(12000))).font(.system(.callout, design: .monospaced))
                    .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading).padding(10)
            }.frame(height: 170).background(.background, in: RoundedRectangle(cornerRadius: 8))
            if let failure { Text(failure).foregroundStyle(.red) }
            HStack {
                Button(copied ? localized("Скопировано") : localized("Скопировать")) {
                    copyToClipboard(content)
                    copied = true
                }
                Spacer()
                Button(localized("Сохранить…")) {
                    let panel = NSSavePanel()
                    panel.nameFieldStringValue =
                        record.title.replacingOccurrences(of: "/", with: "-") + "." + options.format.rawValue
                    guard panel.runModal() == .OK, let url = panel.url else { return }
                    let measure = Measurements.shared.begin(.export, format: options.format)
                    do {
                        try content.write(to: url, atomically: true, encoding: .utf8)
                        measure.end()
                        dismiss()
                    } catch {
                        measure.fail(error, fallback: .storage)
                        failure = AppFailure.message(error, during: .export)
                    }
                }.keyboardShortcut(.defaultAction)
            }.disabled(content.isEmpty)
        }.padding(22).panelTitle(localized("Экспорт расшифровки")) { dismiss() }
    }
}

func copyToClipboard(_ value: String) {
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(value, forType: .string)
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
                        Text(
                            cli + " · "
                                + (provider.present ? localized("найден на Mac") : localized("команда не найдена"))
                        )
                    }
                    if provider == .codex && provider.present {
                        Text(studio.codexAccess.status)
                            .foregroundStyle(studio.codexAccess == .rejected ? Color.errorInk : Color.detailInk)
                        Spacer()
                        if studio.codexAccess == .signingIn {
                            Button(localized("Отменить вход")) { studio.cancelCodexLogin() }
                        } else {
                            if studio.codexAccess == .rejected || studio.codexAccess == .missing {
                                Button(localized("Войти в Codex…")) { studio.signInCodex() }
                                    .help(localized("Открыть вход в Codex в браузере"))
                            }
                            Button {
                                studio.checkCLI(refresh: true)
                            } label: {
                                Image(systemName: "arrow.clockwise")
                            }.disabled(studio.codexAccess == .checking)
                                .help(localized("Проверить сохранённый вход в Codex")).accessibilityLabel(
                                    localized("Обновить статус входа"))
                        }
                    }
                }.font(.callout)
            }
            AssistantPicker(provider: provider, compact: compact)
            if let cli = provider.executable, !provider.present {
                Text(
                    localized(
                        "Установите \(provider.rawValue), проверьте команду \(cli) --version в Терминале и выберите подключение заново."
                    )
                )
                .font(.callout).foregroundStyle(Color.errorInk).fixedSize(horizontal: false, vertical: true)
            }
            if provider.requiresKey {
                HStack {
                    SecureField(
                        saved
                            ? localized("Ключ сохранён · можно заменить")
                            : localized("API-ключ \(provider.company)"), text: $key
                    )
                    .textFieldStyle(.roundedBorder)
                    .focused($editingKey)
                    .onChange(of: focusKey) { _, _ in editingKey = true }
                    Button(localized("Сохранить ключ")) {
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
                        }.help(localized("Удалить ключ из Связки ключей"))
                    }
                }
                Text(
                    localized(
                        "Ключ хранится в Связке ключей macOS. Запросы оплачиваются по тарифу \(provider.company) API."
                    )
                )
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            } else if provider.present {
                if studio.codexAccess == .signingIn || !inline {
                    Text(
                        studio.codexAccess == .signingIn
                            ? localized("Завершите вход в браузере. Текст автоматически не отправится.")
                            : localized(
                                "Используются модель и лимиты Codex CLI. Доступ к сервису проверяется при отправке."
                            )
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
        Picker(localized("Подключение"), selection: $provider) {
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
                            Text(localized("Текст для \(provider.company)")).font(.headline)
                            Spacer()
                            Text(
                                count > 1
                                    ? localized("Частей: \(count)")
                                    : localized("Реплик: \(record.transcript.phrases.count)")
                            )
                            .font(.callout).foregroundStyle(Color.detailInk)
                        }
                        if !record.transcript.names.isEmpty {
                            Toggle(localized("Заменить подписи на «Спикер 1», «Спикер 2»"), isOn: $masked)
                        }
                        if preview.text.isEmpty {
                            Text(localized("В расшифровке нет реплик для отправки.")).foregroundStyle(
                                Color.detailInk)
                        } else {
                            Text(verbatim: preview.preview).textSelection(.enabled)
                                .font(.system(size: 14)).lineSpacing(4).monospacedDigit()
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading).padding(16)
                }
                Divider()
                VStack(alignment: .leading, spacing: 9) {
                    Text(
                        localized(
                            "Проверьте личные данные. Отправим текст и инструкцию. Аудио и видео останутся на Mac."
                        )
                    )
                    .foregroundStyle(Color.detailInk).font(.callout).fixedSize(
                        horizontal: false, vertical: true)
                    HStack {
                        if canReturn {
                            Button(target.isChat ? localized("К чату") : localized("К протоколу")) {
                                dismissError()
                                close()
                            }
                        }
                        Spacer()
                        Button(localized("Отправить в \(provider.company)")) {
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
                    Label(localized("Скрыть ошибку"), systemImage: "xmark").labelStyle(.iconOnly)
                }.buttonStyle(.plain).help(localized("Скрыть ошибку"))
            }
            if service == provider {
                Text(failure.nextStep)
                if failure.action == .key {
                    Button(localized("Ввести ключ")) { focusKey += 1 }.buttonStyle(.link)
                }
            } else {
                Text(
                    localized(
                        "Не удалось отправить запрос через \(service.rawValue). Сейчас выбрано другое подключение."
                    ))
            }
            if let part = failure.part { Text(part).font(.callout).foregroundStyle(Color.detailInk) }
            if record.minutes != nil && !target.isChat {
                Text(localized("Предыдущий протокол сохранён.")).font(.callout).foregroundStyle(Color.detailInk)
            }
        }.fixedSize(horizontal: false, vertical: true)
    }
}
