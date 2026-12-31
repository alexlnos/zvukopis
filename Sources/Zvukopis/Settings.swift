import SwiftUI
import UserNotifications
import ZvukCore

struct SpeedPicker: View {
    @AppStorage(Preference.rate) private var rate = 1.0
    var body: some View {
        Picker(localized("Скорость"), selection: $rate) {
            ForEach([0.5, 0.75, 1, 1.25, 1.5, 2], id: \.self) { v in
                Text(v.formatted(.number.locale(InterfaceLanguage.current.locale)) + "×").tag(v)
            }
        }.labelsHidden().fixedSize().help(localized("Скорость воспроизведения"))
    }
}

struct SettingsSheet: View {
    enum Page: String, CaseIterable {
        case general = "Основные"
        case player = "Плеер"
        case models = "Модели"
        case assistant = "Протокол и чат"
        case diagnostics = "Диагностика"
        case updates = "Обновления"
        var symbol: String {
            switch self {
            case .general: "slider.horizontal.3"
            case .player: "play.circle"
            case .models: "cpu"
            case .assistant: "bubble.left.and.bubble.right"
            case .diagnostics: "waveform.path.ecg"
            case .updates: "arrow.down.circle"
            }
        }
    }
    @EnvironmentObject private var studio: Studio
    @State private var page: Page
    @AppStorage(Preference.appearance) private var appearance = Appearance.system
    @AppStorage(Preference.sidebar) private var sidebar = true
    @AppStorage(Preference.follow) private var follow = true
    @AppStorage(Preference.captions) private var captions = false
    @AppStorage(AssistantReview.maskKey) private var mask = true
    @AppStorage("notify") private var notify = false
    @State private var message = ""
    @State private var voices = false
    init(initial: Page = .general) { _page = State(initialValue: initial) }
    var body: some View {
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 5) {
                Text(localized("Настройки")).font(.system(size: 19, weight: .semibold)).padding(.leading, 11)
                    .padding(
                        .bottom, 16)
                ForEach(Page.allCases, id: \.self) { item in
                    Button {
                        page = item
                    } label: {
                        HStack(spacing: 10) {
                            Image(systemName: item.symbol).frame(width: 19)
                            Text(InterfaceLanguage.current.label(item.rawValue))
                            Spacer(minLength: 0)
                            if item == .updates { UpdateDot(updates: studio.updates) }
                        }.font(.system(size: 14, weight: page == item ? .semibold : .regular))
                            .foregroundStyle(page == item ? Color.focusInk : .primary)
                            .padding(.horizontal, 12).frame(height: 42).contentShape(Rectangle())
                            .background(
                                page == item ? Color.highlight : .clear, in: RoundedRectangle(cornerRadius: 11))
                    }.buttonStyle(.plain).accessibilityAddTraits(page == item ? .isSelected : [])
                }
                Spacer()
                HStack(spacing: 10) {
                    Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 38, height: 38)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(localized("Звукопись")).font(.headline)
                        Text(localized("Версия \(studio.updates.current)")).foregroundStyle(Color.detailInk).font(
                            .callout)
                    }
                }.padding(.leading, 8)
            }.padding(.horizontal, 12).padding(.vertical, 24).frame(width: 208).background(Color.rail)
            Divider()
            VStack(spacing: 0) {
                HStack {
                    Text(InterfaceLanguage.current.label(page.rawValue)).font(.system(size: 22, weight: .semibold))
                    Spacer()
                    if page == .models {
                        IconButton(localized("Найти модели на Mac"), "arrow.clockwise") { studio.scan() }
                    }
                    IconButton(localized("Закрыть настройки"), "xmark", action: close).keyboardShortcut(
                        .cancelAction)
                }.padding(.horizontal, 25).frame(height: 68)
                if page == .models {
                    ModelsView(fromImport: true)
                } else {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 18) {
                            switch page {
                            case .general: general
                            case .player: player
                            case .assistant: assistant
                            case .diagnostics: DiagnosticsSettings()
                            case .updates:
                                UpdateSheet(updates: studio.updates, recorder: studio.recorder, embedded: true)
                            case .models: EmptyView()
                            }
                        }.frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 28).padding(
                            .vertical, 8)
                    }.id(page)
                }
                Divider()
                HStack(spacing: 12) {
                    if page == .general {
                        Button(localized("Медиатека в Finder")) { NSWorkspace.shared.open(studio.storage.root) }
                            .buttonStyle(
                                .link)
                    }
                    if page == .models { Button(localized("Знакомые голоса…")) { voices = true } }
                    if let error = studio.error {
                        Text(error).foregroundStyle(Color.errorInk).font(.callout).lineLimit(2)
                    }
                    Spacer()
                    Button(localized("Готово"), action: close).keyboardShortcut(.defaultAction).controlSize(.large)
                        .buttonStyle(.borderedProminent)
                }.padding(.horizontal, 25).frame(height: 62)
            }
        }.frame(width: 828, height: 580).background(Color.paper)
            .preferredColorScheme(appearance.scheme)
            .sheet(isPresented: $voices) { VoiceLibrarySheet() }
            .onDisappear { studio.persist() }
            #if DEBUG
                .onReceive(Capture.showDiagnostics) { _ in
                    if Capture.target != nil { page = .diagnostics }
                }
            #endif
    }
    private func close() {
        if page == .updates { studio.updates.later() }
        studio.sheet = nil
    }
    @ViewBuilder private var general: some View {
        HStack {
            Text(localized("Язык приложения")).font(.headline)
            Spacer()
            Picker(
                localized("Язык приложения"),
                selection: Binding(
                    get: { LanguagePreferences.shared.selection }, set: { LanguagePreferences.shared.choose($0) })
            ) {
                Text(localized("Как в macOS")).tag(InterfaceLanguage.system)
                Text(verbatim: "Русский").tag(InterfaceLanguage.ru)
                Text(verbatim: "English").tag(InterfaceLanguage.en)
            }.labelsHidden().pickerStyle(.segmented).frame(width: 324)
        }
        Text(localized("Оформление")).font(.headline)
        HStack(spacing: 19) {
            ForEach(Appearance.allCases, id: \.self) { style in
                Button {
                    appearance = style
                } label: {
                    VStack(spacing: 10) {
                        ThemeSample(style: style)
                            .overlay(
                                RoundedRectangle(cornerRadius: 11).inset(by: -3)
                                    .stroke(appearance == style ? Color.focusInk : .clear, lineWidth: 2))
                        Text(InterfaceLanguage.current.label(style.rawValue)).foregroundStyle(
                            appearance == style ? Color.focusInk : .detailInk)
                    }.frame(maxWidth: .infinity)
                }.buttonStyle(.plain).accessibilityAddTraits(appearance == style ? .isSelected : [])
            }
        }.padding(.horizontal, 3)
        Text(localized("Медиатека")).font(.headline).padding(.top, 4)
        VStack(spacing: 0) {
            HStack {
                Text(localized("Вид записей"))
                Spacer()
                LibraryLayoutPicker(labels: true)
            }.frame(height: 55)
            Divider()
            setting(localized("Показывать боковое меню"), isOn: $sidebar)
            Divider()
            setting(
                localized("Уведомления"), isOn: $notify,
                detail: localized("О готовой расшифровке, протоколе и ответах в чате")
            )
            .onChange(of: notify) { _, on in
                guard on else { return }
                message = ""
                Task {
                    if (try? await UNUserNotificationCenter.current().requestAuthorization(options: [
                        .alert, .sound,
                    ])) != true {
                        notify = false
                        message = localized("Разрешите уведомления в Системных настройках.")
                    }
                }
            }
        }.padding(.horizontal, 16).background(Color.shelf, in: RoundedRectangle(cornerRadius: 14))
            .toggleStyle(.switch).font(.system(size: 14))
        if !message.isEmpty { Text(message).foregroundStyle(Color.errorInk) }
    }
    @ViewBuilder private var player: some View {
        Text(localized("Воспроизведение")).font(.headline)
        VStack(spacing: 0) {
            HStack {
                Text(localized("Скорость"))
                Spacer()
                SpeedPicker()
            }.frame(height: 54)
            Divider()
            setting(localized("Следить за текстом"), isOn: $follow)
            Divider()
            setting(localized("Субтитры в видео"), isOn: $captions)
        }.padding(.horizontal, 16).toggleStyle(.switch).background(
            Color.shelf, in: RoundedRectangle(cornerRadius: 14))
        Text(localized("Управление с клавиатуры")).font(.headline)
        LabeledContent(localized("Воспроизведение и пауза"), value: localized("Пробел"))
        LabeledContent(localized("Переключение записей"), value: "↑  ↓")
    }
    @ViewBuilder private var assistant: some View {
        ConnectionView(provider: $studio.library.provider)
        Divider()
        setting(localized("Скрывать имена спикеров"), isOn: $mask)
        Label(
            localized(
                "Перед отправкой проверьте текст во вкладке «Протокол» или «Чат». Аудио и видео останутся на Mac."),
            systemImage: "lock"
        )
        .font(.callout).foregroundStyle(Color.detailInk).fixedSize(horizontal: false, vertical: true)
    }
    private func setting(_ title: String, isOn: Binding<Bool>, detail: String? = nil) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                if let detail { Text(detail).font(.callout).foregroundStyle(Color.detailInk) }
            }
            Spacer()
            Toggle(title, isOn: isOn).labelsHidden().toggleStyle(.switch)
        }.frame(minHeight: detail == nil ? 50 : 64)
    }
}

private struct DiagnosticsSettings: View {
    @ObservedObject private var monitoring = Monitoring.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text(localized("Передача включена по умолчанию. Оба параметра можно отключить в любое время."))
                .foregroundStyle(Color.detailInk)
            VStack(spacing: 0) {
                option(
                    .diagnostics, title: localized("Сбои и производительность"),
                    text: localized(
                        "Коды ошибок, время операций, длительность медиа, модель чипа, память и версия macOS. При сбое — адреса кода из отчёта macOS."
                    ))
                Divider()
                option(
                    .usage, title: localized("Статистика использования"),
                    text: localized(
                        "Запуски, функции, модели и минуты расшифровки. Для подсчёта активных установок используется случайный идентификатор. При отключении он удаляется с Mac."
                    ))
            }.padding(.horizontal, 16).background(Color.rail, in: RoundedRectangle(cornerRadius: 14))
            Label {
                Text(
                    localized(
                        "Записи, текст встреч и чатов, имена, пути к файлам и ключи доступа не отправляются."))
            } icon: {
                Image(systemName: "lock").foregroundStyle(Color.detailInk)
            }
            Text(
                localized(
                    "Получатель: api.zvukopis.ru · Хранение: 90 дней. После отключения новые события не отправляются."
                )
            )
            .font(.callout).foregroundStyle(Color.detailInk)
        }.font(.system(size: 14)).fixedSize(horizontal: false, vertical: true)
    }
    private func option(_ channel: MetricChannel, title: String, text: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Toggle(
                title,
                isOn: Binding(
                    get: { monitoring.active.contains(channel) },
                    set: { monitoring.set(channel, enabled: $0) }
                )
            ).toggleStyle(.switch).fontWeight(.semibold)
            Text(text).foregroundStyle(Color.detailInk).font(.system(size: 13))
            if let status = monitoring.delivery[channel] {
                Group {
                    switch status {
                    case .accepted:
                        Label(localized("Последнее событие доставлено"), systemImage: "checkmark.circle")
                    case .failed:
                        Label(localized("Последнее событие не доставлено"), systemImage: "exclamationmark.circle")
                    case .sending: Text(localized("Отправка…"))
                    }
                }.font(.caption).foregroundStyle(Color.detailInk)
            }
        }.padding(.vertical, 14).frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct UpdateDot: View {
    @ObservedObject var updates: AppUpdates
    var body: some View {
        if updates.state == .ready || updates.state == .downloading || updates.state == .verifying {
            Circle().fill(Color.focusInk).frame(width: 7, height: 7)
        }
    }
}

private struct ThemeSample: View {
    let style: Appearance
    var body: some View {
        Color.indigo.frame(height: 86).overlay {
            if let image = NSImage(named: "Cover-0") { Image(nsImage: image).resizable().scaledToFill() }
        }.clipped().overlay {
            ZStack {
                if style != .dark { miniature.environment(\.colorScheme, .light) }
                if style != .light {
                    miniature.environment(\.colorScheme, .dark).mask {
                        HStack(spacing: 0) {
                            if style == .system { Color.clear }
                            Color.black
                        }
                    }
                }
            }.padding(.horizontal, 17).offset(y: 15)
        }.clipShape(RoundedRectangle(cornerRadius: 9)).accessibilityHidden(true)
    }
    private var miniature: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 3) {
                ForEach([Color.red, .orange, .green], id: \.self) { Circle().fill($0).frame(width: 4, height: 4) }
            }.padding(7)
            Divider()
            HStack(spacing: 0) {
                VStack(spacing: 7) {
                    Capsule().fill(Color.focusInk.opacity(0.6)).frame(height: 5)
                    ForEach(0..<2, id: \.self) { _ in
                        Capsule().fill(Color.secondary.opacity(0.38)).frame(height: 3)
                    }
                    Spacer()
                }.padding(6).frame(width: 35).background(Color.rail)
                VStack(alignment: .leading, spacing: 8) {
                    ForEach([0.66, 1, 0.82, 0.94], id: \.self) { n in
                        Capsule().fill(Color.secondary.opacity(0.34)).frame(height: 4).scaleEffect(
                            x: n, anchor: .leading)
                    }
                    Spacer()
                }.padding(8)
            }
        }.background(Color.paper, in: RoundedRectangle(cornerRadius: 7))
    }
}
