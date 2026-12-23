import AVKit
import SwiftUI
import ZvukCore

// Independent windows observe the same playhead. Only visible recordings
// retain an AVPlayer; switching records keeps a lightweight time bookmark.
@MainActor final class PlayerStore {
    private var live: [UUID: Playback] = [:]
    private var users: [UUID: Int] = [:]
    private var positions: [UUID: Double] = [:]
    private weak var audible: Playback?
    func position(_ id: UUID) -> Double { live[id]?.at ?? positions[id] ?? 0 }
    func seek(_ id: UUID, to time: Double) {
        live[id]?.seek(time)
        positions[id] = time
    }
    func player(for id: UUID, url: URL, duration: Double, at time: Double) -> Playback {
        if let existing = live[id] { return existing }
        let player = Playback(url: url, duration: duration, at: time)
        player.willPlay = { [weak self, weak player] in
            guard let self, let player else { return }
            if self.audible !== player {
                self.audible?.pause()
                self.audible = player
            }
        }
        live[id] = player
        return player
    }
    func attach(_ id: UUID, player: Playback) {
        live[id] = player
        users[id, default: 0] += 1
    }
    func detach(_ id: UUID) {
        guard let n = users[id], n > 0 else { return }
        if n > 1 {
            users[id] = n - 1
            return
        }
        users[id] = nil
        if let player = live.removeValue(forKey: id) {
            player.pause()
            positions[id] = player.at
        }
    }
    func remove(_ id: UUID) {
        users[id] = nil
        live.removeValue(forKey: id)?.pause()
        positions[id] = nil
    }
}

struct MediaPlayer<Actions: View>: View {
    let record: Recording
    @ObservedObject var playback: Playback
    let wave: Data
    let compact: Bool
    @Binding var expanded: Bool
    @ViewBuilder let more: () -> Actions
    @AppStorage(Preference.rate) private var rate = 1.0
    @AppStorage(Preference.follow) private var follow = true
    @AppStorage(Preference.captions) private var captions = false
    @EnvironmentObject private var studio: Studio
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var controls = true
    @State private var interaction = 0
    @State private var dragging = false
    @State private var resume = false
    private var progress: Double { min(1, max(0, playback.at / playback.duration)) }
    private var video: Bool { record.media?.video == true }
    private var title: some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(record.title).font(.system(size: compact ? 24 : 26, weight: .semibold)).tracking(-0.65)
                .lineLimit(2).truncationMode(.tail).help(record.title)
            HStack(spacing: 7) {
                Text(studio.library.projects.first { $0.id == record.projectID }?.name ?? localized("Без проекта"))
                    .lineLimit(
                        1)
                Text("·")
                Text(record.creationLabel).lineLimit(1).layoutPriority(1).monospacedDigit()
            }.font(.system(size: 13)).foregroundStyle(.white.opacity(0.92))
        }.frame(maxWidth: .infinity, alignment: .leading).foregroundStyle(.white)
    }
    private var actions: some View {
        HStack(spacing: 5) {
            FavoriteButton(record: record)
            Menu {
                more()
            } label: {
                Image(systemName: "ellipsis").font(.system(size: 17, weight: .bold))
                    .foregroundStyle(.white).frame(width: 28, height: 30)
            }.menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                .environment(\.colorScheme, .dark)
                .accessibilityLabel(localized("Действия с записью"))
        }
    }
    var body: some View {
        Group {
            if video { movie } else { audio }
        }
        .onChange(of: rate, initial: true) { _, value in
            playback.speed = Float(value)
            if playback.playing { playback.player.rate = Float(value) }
        }
        .onChange(of: follow, initial: true) { _, value in playback.follows = value }
    }
    private var audio: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .top, spacing: 8) {
                title
                actions
            }
            Spacer(minLength: 4)
            HStack(spacing: 16) {
                if compact { playButton }
                VStack(spacing: 4) {
                    AudioPreview(wave: wave, progress: progress).frame(height: compact ? 44 : 57)
                        .contentShape(Rectangle())
                        .overlay { seekArea }
                    HStack {
                        Text(clock(playback.at)).fontWeight(.semibold)
                        Spacer()
                        Text(clock(playback.duration))
                    }.font(.system(size: 13)).monospacedDigit()
                }
                if compact { speedMenu }
            }
        }.foregroundStyle(.white)
            .padding(.horizontal, compact ? 22 : 25).padding(.vertical, compact ? 19 : 16)
            .background {
                RecordingCover(record: record, videoFrame: false)
                    .overlay(
                        LinearGradient(
                            colors: [.black.opacity(0.62), .black.opacity(0.29)],
                            startPoint: .topLeading, endPoint: .bottomTrailing)
                    )
                    .overlay(
                        LinearGradient(
                            colors: [.clear, .black.opacity(0.34)], startPoint: .center, endPoint: .bottom))
            }.clipShape(RoundedRectangle(cornerRadius: 19, style: .continuous))
    }
    private var seekArea: some View {
        GeometryReader { geo in
            Rectangle().fill(.clear).contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { event in
                            if !dragging {
                                resume = playback.playing
                                dragging = true
                                playback.pause()
                            }
                            playback.seek(playback.duration * event.location.x / max(1, geo.size.width))
                        }
                        .onEnded { _ in
                            dragging = false
                            if resume { playback.play() }
                            resume = false
                        }
                )
                .accessibilityElement().accessibilityLabel(localized("Позиция воспроизведения"))
                .accessibilityValue(clock(playback.at))
                .accessibilityAdjustableAction { playback.seek(playback.at + ($0 == .increment ? 5 : -5)) }
        }
    }
    private var movie: some View {
        ZStack {
            Color.black
            MovieMonitor(playback: playback).id(record.media?.filename)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            Color.clear.contentShape(Rectangle()).onTapGesture { toggle() }
            VStack(spacing: 0) {
                if compact || expanded {
                    HStack(alignment: .top, spacing: 9) {
                        title
                        actions
                    }
                    .padding(18).padding(.bottom, 17)
                    .background(
                        LinearGradient(
                            colors: [.black.opacity(0.74), .clear], startPoint: .top, endPoint: .bottom))
                }
                Spacer(minLength: 0)
                videoBar
            }.opacity(controls || !playback.playing ? 1 : 0)
                .allowsHitTesting(controls || !playback.playing)
            if captions, let i = record.transcript.index(at: playback.at) {
                Text(record.transcript.phrases[i].text)
                    .font(.system(size: expanded ? 23 : 15, weight: .medium)).foregroundStyle(.white)
                    .lineLimit(expanded ? 4 : 3).multilineTextAlignment(.center).padding(.vertical, 5).padding(
                        .horizontal, 10
                    )
                    .background(.black.opacity(0.8), in: RoundedRectangle(cornerRadius: 7))
                    .padding(.horizontal, 15).padding(.bottom, controls || !playback.playing ? 72 : 16)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom).allowsHitTesting(false)
            }
        }.clipShape(RoundedRectangle(cornerRadius: expanded ? 0 : 15))
            .onContinuousHover { event in
                if case .active = event {
                    controls = true
                    interaction &+= 1
                }
            }
            .onChange(of: playback.playing) { _, _ in
                controls = true
                interaction &+= 1
            }
            .task(id: interaction) {
                guard playback.playing else { return }
                try? await Task.sleep(for: .seconds(2.5))
                guard !Task.isCancelled, !dragging else { return }
                withAnimation(reduceMotion ? nil : .easeOut(duration: 0.22)) { controls = false }
            }
    }
    private var videoBar: some View {
        VStack(spacing: 0) {
            GeometryReader { geo in
                let x = geo.size.width * progress
                ZStack(alignment: .leading) {
                    Capsule().fill(.white.opacity(0.36)).frame(height: 3)
                    Capsule().fill(.white).frame(width: x, height: 3)
                    Circle().fill(.white).frame(width: 10, height: 10).offset(x: x - 5)
                }.frame(height: 22).overlay { seekArea }
            }.frame(height: 22)
            HStack(spacing: 11) {
                playButton
                Text("\(clock(playback.at)) / \(clock(playback.duration))")
                    .monospacedDigit().font(.system(size: 13, weight: .medium)).minimumScaleFactor(0.79).lineLimit(
                        1)
                Spacer(minLength: 1)
                speedMenu
                Button {
                    captions.toggle()
                } label: {
                    Image(systemName: captions ? "captions.bubble.fill" : "captions.bubble")
                        .frame(width: 25, height: 29)
                }.help(localized("Субтитры")).disabled(record.transcript.phrases.isEmpty)
                muteButton
                Button {
                    expanded.toggle()
                    controls = true
                    interaction &+= 1
                } label: {
                    Image(
                        systemName: expanded
                            ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right"
                    )
                    .frame(width: 25, height: 29)
                }.help(expanded ? localized("Вернуться к тексту") : localized("Видео на весь экран"))
            }.font(.system(size: 16, weight: .medium)).buttonStyle(.plain)
        }.padding(.horizontal, 17).padding(.bottom, 8).padding(.top, 25)
            .foregroundStyle(.white)
            .background(
                LinearGradient(colors: [.clear, .black.opacity(0.8)], startPoint: .top, endPoint: .bottom))
    }
    private func toggle() {
        if playback.playing { playback.pause() } else { playback.play() }
    }
    private var playButton: some View {
        Button(action: toggle) {
            Image(systemName: playback.playing ? "pause.fill" : "play.fill")
                .font(.system(size: video ? 16 : 19, weight: .medium))
                .frame(width: video ? 24 : 46, height: video ? 29 : 46)
                .foregroundStyle(video ? Color.white : Color(red: 0.09, green: 0.14, blue: 0.33))
                .background(video ? Color.clear : Color.white, in: Circle())
        }.buttonStyle(.plain).help(playback.playing ? localized("Пауза") : localized("Воспроизвести"))
            .keyboardShortcut(.space, modifiers: [])
    }
    private var speedMenu: some View {
        Menu {
            Picker(localized("Скорость"), selection: $rate) {
                ForEach([0.5, 0.75, 1, 1.25, 1.5, 2], id: \.self) { v in
                    Text(v.formatted(.number.locale(InterfaceLanguage.current.locale)) + "×").tag(v)
                }
            }.pickerStyle(.inline)
        } label: {
            Text(rate.formatted(.number.locale(InterfaceLanguage.current.locale)) + "×").font(
                .system(size: 14, weight: .semibold)
            ).foregroundStyle(.white)
        }
        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().help(
            localized("Скорость воспроизведения"))
    }
    private var muteButton: some View {
        Button {
            playback.muted.toggle()
            playback.player.isMuted = playback.muted
        } label: {
            Image(systemName: playback.muted ? "speaker.slash.fill" : "speaker.wave.2.fill").frame(
                width: 25, height: 29)
        }
        .help(localized("Звук"))
    }
}
