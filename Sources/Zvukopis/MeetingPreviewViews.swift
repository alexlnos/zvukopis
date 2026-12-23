import ScreenCaptureKit
import SwiftUI
import ZvukCore

struct MeetingSwitchStyle: ToggleStyle {
    @Environment(\.isEnabled) private var enabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        Button {
            configuration.isOn.toggle()
        } label: {
            Capsule()
                .fill(
                    configuration.isOn
                        ? Color.adaptiveInk(0x275FDB, 0x467BFA) : Color.adaptiveInk(0xADB5C1, 0x5C6270)
                )
                .frame(width: 36, height: 22)
                .overlay(alignment: configuration.isOn ? .trailing : .leading) {
                    Circle().fill(.white).frame(width: 18, height: 18).shadow(
                        color: .black.opacity(0.2), radius: 1, y: 1
                    ).padding(2)
                }
                .opacity(enabled ? 1 : 0.5)
                .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: configuration.isOn)
                .frame(width: 38, height: 36).contentShape(Rectangle())
        }.buttonStyle(.plain)
            .accessibilityRepresentation {
                Toggle(isOn: configuration.$isOn) { configuration.label }.toggleStyle(.switch)
            }
    }
}

struct MeetingModes: View {
    @Binding var source: MeetingSource
    private func symbol(_ choice: MeetingSource) -> String {
        switch choice {
        case .display: "display"
        case .window: "macwindow"
        case .audio: "waveform"
        }
    }
    var body: some View {
        HStack(spacing: 2) {
            ForEach(MeetingSource.allCases, id: \.self) { choice in
                let active = choice == source
                Button {
                    source = choice
                } label: {
                    Label(InterfaceLanguage.current.label(choice.rawValue), systemImage: symbol(choice))
                        .font(.system(size: 13.5, weight: active ? .semibold : .medium))
                        .foregroundStyle(active ? Color.primary : Color.detailInk)
                        .frame(maxWidth: .infinity, minHeight: 31)
                        .background {
                            if active {
                                RoundedRectangle(cornerRadius: 8)
                                    .fill(Color.adaptiveInk(0xFFFFFF, 0x393F49))
                                    .shadow(color: .black.opacity(0.13), radius: 2, y: 1)
                            }
                        }.contentShape(Rectangle())
                }.buttonStyle(.plain).accessibilityAddTraits(active ? .isSelected : [])
            }
        }.padding(3).background(Color.adaptiveInk(0xECEDF2, 0x111419), in: RoundedRectangle(cornerRadius: 11))
            .accessibilityElement(children: .contain).accessibilityLabel(localized("Источник"))
    }
}

struct InputMeter: View {
    let channel: PreviewChannel
    let enabled: Bool
    var body: some View {
        let lit = enabled ? Int((channel.level * 12).rounded(.up)) : 0
        HStack(spacing: 2) {
            ForEach(0..<12, id: \.self) { i in
                RoundedRectangle(cornerRadius: 1.5)
                    .fill(i < lit ? Color.adaptiveInk(0x20936D, 0x54CEA1) : Color.adaptiveInk(0xD6DBE3, 0x4E5561))
                    .frame(width: 3, height: 11)
            }
        }.accessibilityHidden(true)
    }
}

struct MeetingFrame: View {
    @Binding var plan: MeetingOptions
    let screen: PreviewChannel
    let microphone: PreviewChannel
    let windows: [MeetingWindow]
    let content: SCShareableContent?
    let loading: Bool
    let windowIssue: String?
    let screenAccess: Bool
    let screenDenied: Bool
    let permission: () -> Void
    let refresh: () -> Void

    var body: some View {
        Color.rail.overlay {
            if plan.source == .audio {
                sound
            } else if !screenAccess {
                notice(
                    localized("Для предпросмотра нужен доступ к экрану"), "lock",
                    screenDenied ? localized("Открыть настройки доступа…") : localized("Разрешить доступ…"),
                    permission)
            } else if plan.source == .window && plan.window == nil {
                if loading {
                    ProgressView(localized("Ищем окна…"))
                } else if let issue = windowIssue {
                    notice(issue, "macwindow", localized("Обновить"), refresh)
                } else {
                    choices.id(content.map(ObjectIdentifier.init))
                }
            } else if let error = screen.error {
                notice(error, "exclamationmark.triangle", localized("Обновить"), refresh)
            } else if let image = screen.image {
                Color.black.overlay {
                    Image(decorative: image, scale: 1).resizable().scaledToFit()
                }.accessibilityElement().accessibilityLabel(localized("Предпросмотр записи"))
            } else {
                ProgressView(localized("Подготовка…"))
            }
        }
    }

    private func notice(_ title: String, _ icon: String, _ action: String, _ perform: @escaping () -> Void)
        -> some View
    {
        VStack(spacing: 11) {
            Image(systemName: icon).font(.title2)
            Text(title).multilineTextAlignment(.center)
            Button(action, action: perform).buttonStyle(.link)
        }.padding(24)
    }

    private var choices: some View {
        ScrollView(.horizontal) {
            LazyHStack(spacing: 14) {
                ForEach(windows) { window in
                    Button {
                        plan.window = window
                    } label: {
                        VStack(spacing: 9) {
                            WindowTile(window: window, content: content)
                                .frame(width: 194, height: 116)
                                .clipShape(RoundedRectangle(cornerRadius: 9))
                            Text(window.label).font(.system(size: 13, weight: .medium)).lineLimit(1)
                                .truncationMode(.middle).frame(width: 194)
                        }.contentShape(Rectangle())
                    }.buttonStyle(.plain).help(window.label)
                }
            }.padding(.horizontal, 17)
        }.defaultScrollAnchor(windows.count == 1 ? .center : .leading)
    }

    private var sound: some View {
        let samples = zip(microphone.history, screen.history).map { max($0, $1) }
        return Color.indigo.overlay {
            if let image = NSImage(named: "Cover-0") {
                Image(nsImage: image).resizable().scaledToFill()
            }
        }
        .overlay(Color.black.opacity(0.33))
        .overlay {
            Canvas { context, size in
                let step = size.width / CGFloat(samples.count)
                for (i, value) in samples.enumerated() {
                    let h = max(2, size.height * CGFloat(value))
                    let rect = CGRect(
                        x: step * CGFloat(i), y: (size.height - h) / 2, width: step * 0.63, height: h)
                    context.fill(Path(roundedRect: rect, cornerRadius: 2), with: .color(.white))
                }
            }.frame(height: 104).padding(.horizontal, 26)
        }
        .overlay(alignment: .bottom) {
            Text(plan.hasSound ? localized("Без видео") : localized("Источники звука выключены"))
                .foregroundStyle(.white).font(.system(size: 13, weight: .medium)).padding(.bottom, 21)
        }
    }
}

private struct WindowTile: View {
    let window: MeetingWindow
    let content: SCShareableContent?
    @State private var image: CGImage?
    var body: some View {
        Color.rollover.overlay {
            if let image {
                Image(decorative: image, scale: 1).resizable().scaledToFit()
            } else {
                Image(systemName: "macwindow").font(.largeTitle).foregroundStyle(Color.detailInk)
            }
        }
        .task(id: window) {
            image = nil
            #if DEBUG
                if Capture.target != nil {
                    image =
                        window.id == 1
                        ? Capture.meetingImage
                        : NSImage(named: "Cover-2")?.cgImage(forProposedRect: nil, context: nil, hints: nil)
                    return
                }
            #endif
            guard let content, CGPreflightScreenCaptureAccess(),
                let filter = try? MeetingSession.filter(
                    for: MeetingOptions(source: .window, window: window), in: content)
            else { return }
            let config = SCStreamConfiguration()
            config.width = 388
            config.height = 232
            config.preservesAspectRatio = true
            config.scalesToFit = true
            config.showsCursor = false
            let frame = try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
            if !Task.isCancelled { image = frame }
        }
    }
}
