import SwiftUI
import UpdateKit
import ZvukCore

struct UpdateButton: View {
    @EnvironmentObject private var studio: Studio
    @ObservedObject var updates: AppUpdates
    var body: some View {
        Button {
            studio.showUpdates()
        } label: {
            HStack(spacing: 7) {
                Image(systemName: updates.state == .ready ? "arrow.up.circle.fill" : "arrow.down.circle")
                    .foregroundStyle(updates.state == .ready ? Color.accentColor : Color.primary)
                Text(updates.state == .ready ? "Обновить" : "Обновления")
                Spacer(minLength: 0)
                if updates.state == .downloading {
                    Text(updates.progress, format: .percent.precision(.fractionLength(0))).font(.caption)
                        .monospacedDigit()
                } else if updates.state.active {
                    ProgressView().controlSize(.mini)
                } else if updates.state == .ready {
                    Text(updates.release?.version ?? "").font(.caption.weight(.medium)).foregroundStyle(
                        Color.actionInk)
                } else if updates.state == .failed {
                    Image(systemName: "exclamationmark.triangle").accessibilityLabel("Ошибка обновления")
                }
            }.font(.system(size: 14)).lineLimit(1).padding(9).contentShape(Rectangle())
        }.buttonStyle(.plain).help("Обновления Звукописи")
    }
}

struct UpdateNotice: View {
    @EnvironmentObject private var studio: Studio
    @ObservedObject var updates: AppUpdates
    @ObservedObject var recorder: MeetingRecorder
    var body: some View {
        if updates.prompt && recorder.state == .idle && studio.sheet == nil {
            VStack(spacing: 0) {
                HStack {
                    if updates.state == .ready {
                        Label(
                            "Версия \(updates.release?.version ?? "") готова к установке",
                            systemImage: "arrow.up.circle.fill"
                        )
                        .foregroundStyle(Color.actionInk)
                    } else {
                        Label("Не удалось установить обновление", systemImage: "exclamationmark.triangle")
                            .foregroundStyle(Color.errorInk)
                    }
                    Spacer(minLength: 8)
                    Button("Позже") { updates.later() }
                    Button(updates.state == .ready ? "Установить…" : "Подробнее…") { studio.showUpdates() }
                        .buttonStyle(.borderedProminent)
                }.padding(.horizontal, 16).padding(.vertical, 10)
                Divider()
            }
        }
    }
}

struct UpdateSheet: View {
    @EnvironmentObject private var studio: Studio
    @ObservedObject var updates: AppUpdates
    @ObservedObject var recorder: MeetingRecorder
    private var title: String {
        switch updates.state {
        case .idle: "Проверка обновлений"
        case .checking: "Проверяем релизы на GitHub…"
        case .current: "Установлена последняя версия"
        case .downloading: "Загружаем Звукопись \(updates.release?.version ?? "")"
        case .verifying: "Проверяем целостность загрузки…"
        case .ready: "Звукопись \(updates.release?.version ?? "") готова к установке"
        case .stopped: "Загрузка отменена"
        case .installing: "Готовим перезапуск…"
        case .failed: "Не удалось обновить приложение"
        }
    }
    private var busy: Bool { updates.state == .installing }
    private func close() {
        guard !busy else { return }
        updates.later()
        studio.sheet = nil
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 14) {
                Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 58, height: 58)
                VStack(alignment: .leading, spacing: 6) {
                    Text(title).font(.headline)
                    Text("Установлена версия \(updates.current) · Apple Silicon")
                        .foregroundStyle(Color.detailInk)
                }
            }
            if updates.state == .downloading, let release = updates.release {
                VStack(alignment: .leading, spacing: 8) {
                    ProgressView(value: updates.progress).accessibilityLabel("Загрузка обновления")
                    HStack {
                        Text("\(bytes(updates.received)) из \(bytes(release.size))")
                        Spacer()
                        Text(updates.progress, format: .percent.precision(.fractionLength(0)))
                    }.monospacedDigit().foregroundStyle(Color.detailInk)
                    Text("Окно можно закрыть. Загрузка продолжится в фоне.").font(.callout)
                }
            } else if updates.state.active || busy {
                ProgressView().progressViewStyle(.linear)
            } else if updates.state == .ready {
                Label("Подпись и контрольная сумма проверены", systemImage: "checkmark.shield")
                    .foregroundStyle(Color.successInk)
                Text(
                    "Приложение закроется и откроется снова. Записи, установленные модели и настройки сохранятся."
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
                    "Проверять и скачивать обновления автоматически",
                    isOn:
                        Binding(get: { updates.automatic }, set: updates.setAutomatic))
                Text(
                    updates.automatic
                        ? "При запуске и каждые 6 часов. Установка — только по вашему подтверждению."
                        : "Чтобы найти и скачать новую версию с GitHub, нажмите «Проверить сейчас»."
                )
                .font(.callout).foregroundStyle(Color.detailInk).fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Link("Релизы на GitHub", destination: updates.release?.page ?? Release.releases)
                Spacer()
                if let date = updates.lastCheck {
                    Text("Проверено: \(date.formatted(date:.abbreviated,time:.shortened))")
                        .foregroundStyle(Color.detailInk)
                }
            }.font(.callout)
            HStack {
                if updates.state.active {
                    Button("Отменить") { updates.cancel() }
                }
                Spacer()
                Button(updates.state == .ready ? "Позже" : "Закрыть") { close() }
                if updates.state == .ready {
                    Button("Установить и перезапустить") { updates.install(studio) }
                        .buttonStyle(.borderedProminent).disabled(studio.updateBlocker != nil)
                } else if !updates.state.active && !busy {
                    Button(updates.state == .stopped ? "Скачать заново" : "Проверить сейчас") { updates.check() }
                        .buttonStyle(.borderedProminent)
                }
            }
        }.padding(22).disabled(busy).panelTitle("Обновления Звукописи", dismiss: close)
            .interactiveDismissDisabled(busy)
    }
}
