import SwiftUI
import UpdateKit
import ZvukCore

enum DownloadIndicator: Equatable {
    case update, models
    static func visible(state: AppUpdates.State, known: Bool, modelDownload: Bool) -> Self? {
        switch state {
        case .downloading, .verifying, .ready, .installing: return .update
        case .failed, .stopped: if known { return .update }
        case .idle, .checking, .current: break
        }
        return modelDownload ? .models : nil
    }
}

struct UpdateButton: View {
    @EnvironmentObject private var studio: Studio
    @ObservedObject var updates: AppUpdates
    var body: some View {
        if let kind = DownloadIndicator.visible(
            state: updates.state, known: updates.release != nil || updates.prompt,
            modelDownload: !studio.downloads.isEmpty)
        {
            let models = kind == .models
            let percent =
                models
                ? studio.downloads.values.reduce(0.0) { $0 + $1.fraction } / Double(max(1, studio.downloads.count))
                : updates.progress
            let loading = models || updates.state == .downloading || updates.state == .verifying
            let label =
                models
                ? localized("Загрузка моделей")
                : updates.state == .ready
                    ? localized("Обновление готово к установке") : localized("Обновление Звукописи")
            let value =
                loading
                ? percent.formatted(
                    .percent.precision(.fractionLength(0)).locale(InterfaceLanguage.current.locale)) : ""
            Button {
                if models { studio.sheet = .modelSettings } else { studio.showUpdates() }
            } label: {
                ZStack {
                    Circle().fill(Color(red: 0.15, green: 0.38, blue: 0.84)).frame(width: 28, height: 28)
                    if loading {
                        Circle().stroke(.white.opacity(0.31), lineWidth: 2).frame(width: 22, height: 22)
                        Circle().trim(from: 0, to: min(1, max(0, percent)))
                            .stroke(.white, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                            .rotationEffect(.degrees(-90)).frame(width: 22, height: 22)
                    }
                    Image(systemName: !models && updates.state == .ready ? "checkmark" : "arrow.down.to.line")
                        .font(.system(size: loading ? 12 : 15, weight: .semibold)).foregroundStyle(.white)
                }
                .frame(width: 36, height: 36).contentShape(Rectangle())
            }.buttonStyle(.plain).help(loading ? "\(label) · \(value)" : label)
                .accessibilityLabel(label).accessibilityValue(value)
        }
    }
}

struct UpdateSheet: View {
    @EnvironmentObject private var studio: Studio
    @ObservedObject var updates: AppUpdates
    @ObservedObject var recorder: MeetingRecorder
    var embedded = false
    private var title: String {
        switch updates.state {
        case .idle: localized("Проверка обновлений")
        case .checking: localized("Проверяем релизы на GitHub…")
        case .current: localized("Установлена последняя версия")
        case .downloading:
            updates.paused
                ? localized("Загрузка приостановлена")
                : localized("Загружаем Звукопись \(updates.release?.version ?? "")")
        case .verifying: localized("Проверяем целостность загрузки…")
        case .ready: localized("Звукопись \(updates.release?.version ?? "") готова к установке")
        case .stopped: localized("Загрузка отменена")
        case .installing: localized("Готовим перезапуск…")
        case .failed: localized("Не удалось обновить приложение")
        }
    }
    private var busy: Bool { updates.state == .installing }
    private func close() {
        guard !busy else { return }
        updates.later()
        studio.sheet = nil
    }
    var body: some View {
        if embedded {
            content
        } else {
            content.padding(22).disabled(busy).panelTitle(localized("Обновления Звукописи"), dismiss: close)
                .interactiveDismissDisabled(busy)
        }
    }
    private var content: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 14) {
                Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 58, height: 58)
                VStack(alignment: .leading, spacing: 6) {
                    Text(title).font(.headline)
                    Text(localized("Установлена версия \(updates.current) · Apple Silicon"))
                        .foregroundStyle(Color.detailInk)
                }
            }
            if updates.state == .downloading, let release = updates.release {
                VStack(alignment: .leading, spacing: 8) {
                    ProgressView(value: updates.progress).accessibilityLabel(localized("Загрузка обновления"))
                    HStack {
                        Text(localized("\(bytes(updates.received)) из \(bytes(release.size))"))
                        Spacer()
                        Text(
                            updates.progress,
                            format: .percent.precision(.fractionLength(0)).locale(InterfaceLanguage.current.locale)
                        )
                    }.monospacedDigit().foregroundStyle(Color.detailInk)
                    Text(
                        updates.paused
                            ? localized("Нажмите «Продолжить», чтобы возобновить загрузку.")
                            : localized("Окно можно закрыть. Загрузка продолжится в фоне.")
                    ).font(.callout)
                }
            } else if updates.state.active || busy {
                ProgressView().progressViewStyle(.linear)
            } else if updates.state == .ready {
                Label(localized("Подпись и контрольная сумма проверены"), systemImage: "checkmark.shield")
                    .foregroundStyle(Color.successInk)
                Text(
                    localized(
                        "Приложение закроется и откроется снова. Записи, установленные модели и настройки сохранятся."
                    )
                )
                .fixedSize(horizontal: false, vertical: true)
                if let reason = studio.updateBlocker {
                    Label(reason, systemImage: "clock").foregroundStyle(Color.detailInk)
                }
            }
            if let error = updates.error {
                Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(Color.errorInk)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Divider()
            VStack(alignment: .leading, spacing: 7) {
                Toggle(
                    localized("Проверять и скачивать обновления автоматически"),
                    isOn:
                        Binding(get: { updates.automatic }, set: updates.setAutomatic))
                Text(
                    updates.automatic
                        ? localized("При запуске и каждые 6 часов. Установка — только по вашему подтверждению.")
                        : localized("Чтобы найти и скачать новую версию с GitHub, нажмите «Проверить сейчас».")
                )
                .font(.callout).foregroundStyle(Color.detailInk).fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Link(localized("Релизы на GitHub"), destination: updates.release?.page ?? Release.releases)
                Spacer()
                if let date = updates.lastCheck {
                    let checked = date.formatted(
                        .dateTime.day().month(.abbreviated).year().hour().minute().locale(
                            InterfaceLanguage.current.locale))
                    Text(localized("Проверено: \(checked)"))
                        .foregroundStyle(Color.detailInk)
                }
            }.font(.callout)
            HStack {
                if updates.state == .downloading {
                    Button(updates.paused ? localized("Продолжить") : localized("Пауза")) { updates.togglePause() }
                }
                if updates.state.active {
                    Button(localized("Отменить")) { updates.cancel() }
                }
                Spacer()
                if !embedded {
                    Button(updates.state == .ready ? localized("Позже") : localized("Закрыть")) { close() }
                }
                if updates.state == .ready {
                    Button(embedded ? localized("К установке…") : localized("Установить и перезапустить")) {
                        if embedded { studio.sheet = .updates } else { updates.install(studio) }
                    }
                    .buttonStyle(.borderedProminent).disabled(studio.updateBlocker != nil)
                } else if !updates.state.active && !busy {
                    Button(updates.state == .stopped ? localized("Скачать заново") : localized("Проверить сейчас"))
                    {
                        updates.check()
                    }
                    .buttonStyle(.borderedProminent)
                }
            }
        }
    }
}
