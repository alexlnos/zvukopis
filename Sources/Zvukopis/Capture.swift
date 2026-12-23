#if DEBUG
    import AppKit
    import Combine
    import SwiftUI
    import ZvukCore

    // Local QA only: a fresh data store, public example media, no API requests.
    @MainActor enum Capture {
        enum EditorAction { case speakers, merge, undo, reanalyze, voices, dismissVoices, chat, minutes }
        enum VoiceAction { case enroll, match }
        enum MinutesAction { case toggle, rejected, offline }
        static let reviewQuestion = PassthroughSubject<String, Never>()
        static let setupMeeting = PassthroughSubject<MeetingOptions, Never>()
        static let minutesAction = PassthroughSubject<MinutesAction, Never>()
        static let editorAction = PassthroughSubject<EditorAction, Never>()
        static let voiceAction = PassthroughSubject<VoiceAction, Never>()
        static let target: URL? = {
            guard CommandLine.arguments.contains("--capture-fixtures"),
                let root = ProcessInfo.processInfo.environment["ZV_CAPTURE_PATH"]
            else { return nil }
            return URL(fileURLWithPath: root).appending(path: UUID().uuidString)
        }()
        private static var started = false
        static func start(_ studio: Studio, dir: URL) {
            guard !started else { return }
            started = true
            Task { await run(studio, dir: dir) }
        }
        private static func run(_ studio: Studio, dir: URL) async {
            do {
                let sourceStorage = Storage()
                let chosen: SpeechModel = SpeechModel.gigaAM4.exists(in: sourceStorage) ? .gigaAM4 : .gigaAM
                let model = chosen.exists(in: sourceStorage) ? chosen.path(in: sourceStorage) : chosen.discovered()
                guard let file = ProcessInfo.processInfo.environment["ZV_AUDIO_FIXTURE"], let model else {
                    throw Issue("Missing local dependencies")
                }
                let source = URL(fileURLWithPath: file)
                defer { try? FileManager.default.removeItem(at: dir.appending(path: "Library/Models")) }
                NSApp.appearance = NSAppearance(named: .aqua)
                NSApp.setActivationPolicy(.regular)
                let layoutQA = ProcessInfo.processInfo.environment["ZV_LAYOUT_QA"] == "1"
                if !layoutQA { NSApp.activate(ignoringOtherApps: true) }
                let project = Project(name: "Студия", color: 1)
                studio.library.projects = [
                    project, Project(name: "Интервью", color: 0), Project(name: "Лекции", color: 2),
                ]
                try await chosen.install(in: studio.storage, from: model) { _ in }
                studio.scan()
                try await snapshot("models", dir)
                var r = Recording(
                    source: source, projectID: project.id, model: chosen, language: chosen == .gigaAM4 ? "" : "ru")
                r.title = "Планёрка 26 августа"
                let (media, transcript) = try await Recognition.process(r, storage: studio.storage) { _, _ in }
                r.transcript = transcript
                r.media = media
                r.status = .ready
                // Use fixed speaker assignments to review the lanes without downloading the optional model.
                let people = [1, 0, 1, 2, 0, 1, 2, 0, 2, 1]
                for i in r.transcript.phrases.indices {
                    r.transcript.phrases[i].speaker = people[i % people.count]
                }
                r.transcript.names = ["Марина", "Алексей", "Дмитрий"]
                r.diarize = true
                studio.library.recordings = [r]
                studio.show(.all)
                try await snapshot("library", dir)
                studio.initialTime = r.transcript.phrases.dropFirst(2).first?.start ?? 0
                studio.show(.recording(r.id))
                try await snapshot("editor", dir)
                NSApp.appearance = NSAppearance(named: .darkAqua)
                try await snapshot("editor-dark", dir)
                if layoutQA { try await checkLayout(studio, recording: r, dir: dir) }
                print("Saved native captures in \(dir.path)")
                DispatchQueue.main.async { NSApp.terminate(nil) }
            } catch {
                print("UI fixture failure: \(error.localizedDescription)")
                exit(1)
            }
        }
        private static func checkLayout(_ studio: Studio, recording: Recording, dir: URL) async throws {
            guard let window = NSApp.windows.first(where: { $0.isVisible && $0.canBecomeMain }) else {
                throw Issue("Нет окна приложения.")
            }
            window.setContentSize(NSSize(width: 940, height: 635))
            var long = recording
            long.title =
                "Совещание рабочей группы по планированию следующего квартала и согласованию графика съёмок 26 августа"
            long.transcript.names[0] = "Марина Александровна Воронцова — руководитель проектов"
            studio.library.projects[0].name = "Студия и производственный отдел"
            studio.library.recordings[0] = long
            try await snapshot("editor-compact", dir)
            long.transcript.names[2] = Transcript.unassignedLabel
            studio.library.recordings[0] = long
            editorAction.send(.speakers)
            try await snapshot("speakers-compact", dir)
            NSApp.appearance = NSAppearance(named: .aqua)
            var pair = recording
            pair.transcript.mergeSpeaker(2, into: 0)
            studio.library.recordings[0] = pair
            try await snapshot("speakers", dir)
            editorAction.send(.merge)
            try await snapshot("merge-speakers", dir, dialog: true)
            guard let panel = window.attachedSheet, let button = panel.defaultButtonCell else {
                throw Issue("Не найдена кнопка подтверждения.")
            }
            button.performClick(nil)
            try await snapshot("speakers-after", dir)
            guard studio.library.recordings[0].transcript.names.count == 1 else {
                throw Issue("Спикеры не объединились.")
            }
            editorAction.send(.undo)
            try await snapshot("speakers-undo", dir)
            guard studio.library.recordings[0].transcript == pair.transcript else {
                throw Issue("Отмена не восстановила спикеров.")
            }
            if SpeechModel.voices.exists(in: Storage()) {
                try await checkSpeakers(studio, record: pair, window: window, dir: dir)
            }
            try await checkMinutes(studio, record: pair, window: window, dir: dir)
            studio.show(.all)
            try await snapshot("library-compact", dir)
            studio.updates.demo(.downloading)
            studio.sheet = .updates
            try await snapshot("updates-download", dir, dialog: true)
            studio.updates.demo(.ready)
            try await snapshot("updates-ready", dir, dialog: true)
            studio.sheet = nil
            try await snapshot("updates-notice", dir)
            studio.updates.demo(.current)
            studio.query = "макеты"
            try await snapshot("library-search", dir)
            studio.query = ""
            studio.sheet = .rename(recording.id)
            try await snapshot("record-project", dir, dialog: true)
            studio.sheet = nil
            try await Task.sleep(for: .milliseconds(400))
            studio.sheet = .export(recording.id)
            try await snapshot("export", dir, dialog: true)
            studio.sheet = nil
            try await Task.sleep(for: .milliseconds(400))
            var failed = Recording(source: recording.source, model: recording.model)
            failed.title = "Планёрка — проверка импорта"
            failed.status = .failed
            failed.failure = AppFailure.changedSource
            studio.library.recordings.append(failed)
            try await snapshot("library-failed", dir)
            studio.sheet = .importing([failed.source], failed.id)
            try await snapshot("import-failed", dir, dialog: true)
            studio.sheet = nil
            studio.library.recordings.removeAll { $0.id == failed.id }
            try await Task.sleep(for: .milliseconds(450))
            studio.sheet = .source(recording.id)
            try await snapshot("copy", dir, dialog: true)
            studio.library.recordings[0].media?.standardMP4 = nil
            try await snapshot("copy-legacy", dir, dialog: true)
            studio.library.recordings[0].media = recording.media
            studio.sheet = nil
            try await Task.sleep(for: .milliseconds(400))
            studio.sheet = .importing([recording.source], nil)
            try await snapshot("import-sheet", dir, dialog: true)
            studio.sheet = nil
            if SpeechModel.voices.exists(in: Storage()) {
                studio.installed.insert(.voices)
                studio.library.recordings[0].speakerCount = 2
                try await Task.sleep(for: .milliseconds(380))
                studio.sheet = .importing([recording.source], recording.id)
                try await snapshot("import-speakers", dir, dialog: true)
                studio.sheet = nil
                studio.installed.remove(.voices)
            }
            studio.show(.models)
            let (first, gate1) = AsyncStream<Void>.makeStream()
            let (second, gate2) = AsyncStream<Void>.makeStream()
            defer {
                gate1.finish()
                gate2.finish()
            }
            studio.startDownload(.voices) { report in
                report(0.42)
                for await _ in first {}
            }
            studio.startDownload(.small) { report in
                report(0.68)
                for await _ in second {}
            }
            try await snapshot("downloads-compact", dir)
            window.setContentSize(NSSize(width: 1320, height: 830))
            NSApp.appearance = NSAppearance(named: .darkAqua)
            try await snapshot("downloads-dark", dir)
            studio.stopDownload(.small)
            NSApp.appearance = NSAppearance(named: .aqua)
            try await snapshot("downloads-cancel", dir)
            let remaining = studio.downloads[.voices]?.task
            studio.stopDownload(.voices)
            await remaining?.value
            try await checkRecorder(studio, record: recording, dir: dir)
            try await checkClosedWindow(studio, record: recording, window: window)
        }
        private static func checkRecorder(_ studio: Studio, record: Recording, dir: URL) async throws {
            guard Bundle.main.bundleIdentifier == "ru.zvukopis.mac.debug" else {
                throw Issue("Нужна тестовая сборка.")
            }
            let recorder = studio.recorder
            let wasVisible = recorder.overlay
            let hadVoices = studio.installed.contains(.voices)
            let defaults = UserDefaults.standard
            let keys = ["meeting.transcribe", "meeting.voices", "meeting.overlay"]
            let previous = keys.map { defaults.object(forKey: $0) }
            defer {
                recorder.demo(MeetingOptions(), state: .idle)
                recorder.overlay = wasVisible
                if !hadVoices { studio.installed.remove(.voices) }
                for (key, value) in zip(keys, previous) { defaults.set(value, forKey: key) }
            }
            for key in keys { defaults.set(true, forKey: key) }
            studio.installed.insert(.voices)
            studio.library.projects[0].name = "Студия"
            studio.show(.all)
            recorder.overlay = true
            try await viewImage(
                MeetingMenu(recorder: recorder, show: {}, start: {}, openLast: nil)
                    .background(Color(nsColor: .windowBackgroundColor)), name: "record-menu-idle", dir: dir)
            var options = MeetingOptions()
            options.projectID = record.projectID
            options.title = record.title
            studio.sheet = .meeting
            try await Task.sleep(for: .milliseconds(400))
            setupMeeting.send(options)
            try await snapshot("record-display", dir, dialog: true)
            options.source = .window
            options.window = MeetingWindow(id: 1, owner: 1, label: "Видеовстреча · Планёрка команды")
            NSApp.appearance = NSAppearance(named: .darkAqua)
            setupMeeting.send(options)
            try await snapshot("record-window", dir, dialog: true)
            NSApp.appearance = NSAppearance(named: .aqua)
            options.source = .audio
            options.window = nil
            options.systemSound = false
            setupMeeting.send(options)
            try await snapshot("record-audio", dir, dialog: true)
            studio.sheet = nil
            options.source = .display
            options.systemSound = true
            recorder.demo(options, state: .recording)
            try await snapshot("record-library", dir)
            try await viewImage(
                MeetingMenu(recorder: recorder, show: {}, start: {}, openLast: nil)
                    .background(Color(nsColor: .windowBackgroundColor)), name: "record-menu", dir: dir)
            try await viewImage(MeetingOverlay(recorder: recorder), name: "record-overlay", dir: dir)
            recorder.togglePause()
            guard recorder.state == .paused else { throw Issue("Пауза не сработала.") }
            recorder.overlay = false
            NSApp.appearance = NSAppearance(named: .darkAqua)
            try await viewImage(
                MeetingMenu(recorder: recorder, show: {}, start: {}, openLast: nil)
                    .background(Color(nsColor: .windowBackgroundColor)), name: "record-menu-paused", dir: dir)
            recorder.overlay = true
            try await viewImage(MeetingOverlay(recorder: recorder), name: "record-overlay-paused", dir: dir)
            recorder.togglePause()
            guard recorder.state == .recording else { throw Issue("Запись не возобновилась.") }
            recorder.demo(options, state: .idle)
            NSApp.appearance = NSAppearance(named: .aqua)
            var sample = record
            sample.capture = .display
            sample.source = studio.storage.copy(record) ?? record.source
            sample.transcript = Transcript()
            studio.library.recordings[0] = sample
            studio.open(sample)
            try await Task.sleep(for: .milliseconds(450))
            try await snapshot("record-saved", dir)
            studio.sheet = .source(record.id)
            try await snapshot("record-file", dir, dialog: true)
            studio.sheet = nil
            try await Task.sleep(for: .milliseconds(400))
            studio.library.recordings[0] = record
            studio.show(.all)
            studio.persist()
        }
        // Off-screen hosting uses only the view under test. No desktop pixels,
        // user windows, audio input, screen recording access, or real status item.
        private static func viewImage<Content: View>(_ content: Content, name: String, dir: URL) async throws {
            let host = NSHostingView(rootView: content.fixedSize())
            let panel = NSPanel(
                contentRect: NSRect(origin: .zero, size: host.fittingSize), styleMask: [.borderless],
                backing: .buffered, defer: false)
            panel.isOpaque = false
            panel.backgroundColor = .clear
            panel.contentView = host
            panel.appearance = NSApp.appearance
            try await Task.sleep(for: .milliseconds(150))
            host.layoutSubtreeIfNeeded()
            guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else {
                throw Issue("Нет содержимого панели.")
            }
            host.cacheDisplay(in: host.bounds, to: rep)
            guard let image = rep.representation(using: .png, properties: [:]) else {
                throw Issue("Нет изображения панели.")
            }
            try image.write(to: dir.appending(path: name + ".png"))
            panel.contentView = nil
        }
        private static func checkClosedWindow(_ studio: Studio, record: Recording, window: NSWindow) async throws {
            let target = AssistantTarget.minutes(record.id)
            let current = try studio.storage.load().recordings[0]
            studio.open(current)
            try await Task.sleep(for: .milliseconds(400))
            editorAction.send(.minutes)
            let preview = studio.preview(current, target: target, masked: true)
            let (gate, signal) = AsyncStream<Void>.makeStream()
            guard
                let task = studio.startAssistant(
                    target, approved: preview, masked: true,
                    operation: {
                        _, _, _, _ in
                        for await _ in gate {}
                        let value = try JSONDecoder().decode(
                            Minutes.self,
                            from: Data(
                                #"{"summary":"Проверка закрытого окна","decisions":[],"tasks":[]}"#.utf8))
                        return .minutes(value)
                    })
            else { throw Issue("Не удалось начать фоновую проверку.") }
            try await Task.sleep(for: .milliseconds(450))
            window.performClose(nil)
            try await Task.sleep(for: .milliseconds(600))
            guard !window.isVisible, studio.hasAssistantJobs else {
                throw Issue("Окно не закрылось или прервало запрос.")
            }
            signal.finish()
            await task.value
            guard try studio.storage.load().recordings[0].minutes?.summary == "Проверка закрытого окна" else {
                throw Issue("Результат не сохранился при закрытом окне.")
            }
            print("Background result persisted after closing the last window.")
            _ = NSApp.delegate?.applicationShouldHandleReopen?(NSApp, hasVisibleWindows: false)
            try await Task.sleep(for: .milliseconds(950))
            guard NSApp.windows.contains(where: { $0.isVisible && $0.canBecomeMain }), !studio.hasAssistantJobs,
                studio.recording(record.id)?.minutes?.summary == "Проверка закрытого окна"
            else {
                throw Issue("Главное окно не восстановилось после закрытия.")
            }
            print("Main window reopened with the saved result.")
            studio.change(record.id) { $0.minutes = nil }
        }
        private static func checkMinutes(_ studio: Studio, record: Recording, window: NSWindow, dir: URL)
            async throws
        {
            guard Bundle.main.bundleIdentifier == "ru.zvukopis.mac.debug" else {
                throw Issue("Снимки допустимы только в отладочной сборке.")
            }
            let defaults = UserDefaults.standard
            let key = AssistantReview.maskKey
            let previous = defaults.object(forKey: key)
            defer { defaults.set(previous, forKey: key) }
            defaults.removeObject(forKey: key)
            studio.library.provider = .codex
            let target = AssistantTarget.minutes(record.id)
            editorAction.send(.minutes)
            try await snapshot("minutes-compact", dir)
            guard window.attachedSheet == nil else { throw Issue("Протокол открылся в отдельном окне.") }
            if let choice = studio.codexModels.first(where: { $0.id == "gpt-6.2-sol" }) {
                studio.chooseAssistant(AssistantSettings(model: choice.id, effort: "low"), for: .codex)
            }
            window.setContentSize(NSSize(width: 1320, height: 830))
            try await snapshot("minutes-masked", dir)
            minutesAction.send(.toggle)
            try await snapshot("minutes-names", dir)
            guard defaults.object(forKey: key) as? Bool == false else {
                throw Issue("Выбор подписей не сохранён.")
            }
            editorAction.send(.speakers)
            try await Task.sleep(for: .milliseconds(450))
            NSApp.appearance = NSAppearance(named: .darkAqua)
            editorAction.send(.minutes)
            try await snapshot("minutes-reopened", dir)
            minutesAction.send(.offline)
            try await snapshot("minutes-offline", dir)
            minutesAction.send(.rejected)
            try await snapshot("minutes-rejected", dir)
            window.setContentSize(NSSize(width: 940, height: 635))
            try await snapshot("minutes-rejected-compact", dir)
            minutesAction.send(.toggle)
            try await Task.sleep(for: .milliseconds(300))
            guard defaults.bool(forKey: key), studio.recording(record.id)?.minutes == nil else {
                throw Issue("Не удалось восстановить маскировку подписей.")
            }
            studio.stopAssistant(target)
            NSApp.appearance = NSAppearance(named: .aqua)
            try await Task.sleep(for: .milliseconds(400))
            studio.checkCLI(refresh: true)
            let options = studio.assistant(.codex)
            let question = "Когда покажут макеты?"
            let request = MinutesRequest(
                record, provider: .codex, masked: true, settings: options, question: question)
            let references = Array(record.transcript.phrases.dropFirst().prefix(2).map(\.id))
            let answer = ChatExchange(
                request: request, answer: "Показ перенесли с пятницы на вторник. Время встречи пока не уточнили.",
                phraseIDs: references)
            var minutes = try JSONDecoder().decode(
                Minutes.self,
                from: Data(
                    #"{"summary":"Встречу по макетам решили перенести.","decisions":["Показать макеты во вторник."],"tasks":[]}"#
                        .utf8))
            minutes.provider = .codex
            minutes.settings = options
            minutes.notes = [
                SourceNote(
                    kind: "decision", index: 0,
                    explanation: "Команда не успевает к пятнице. На встрече согласовали вторник.",
                    phraseIDs: references)
            ]
            let result = minutes
            let approved = studio.preview(record, target: target, masked: true)
            let (gate, signal) = AsyncStream<Void>.makeStream()
            guard
                let task = studio.startAssistant(
                    target, approved: approved, masked: true,
                    operation: {
                        _, _, activity, progress in
                        progress(2, 3)
                        activity(.stage("Модель анализирует текст…"))
                        activity(.completed(1, 3))
                        activity(.summary("В начале обсуждения участники согласовали новую дату показа макетов."))
                        for await _ in gate {}
                        return .minutes(result)
                    })
            else { throw Issue("Не удалось запустить проверку протокола.") }
            try await Task.sleep(for: .milliseconds(450))
            try await snapshot("assistant-progress", dir)
            editorAction.send(.chat)
            try await snapshot("assistant-away", dir)
            studio.show(.queue)
            try await snapshot("assistant-queue", dir)
            guard studio.hasAssistantJobs, studio.inQueue(record), let live = studio.recording(record.id) else {
                throw Issue("Фоновый протокол пропал из очереди.")
            }
            NSApp.appearance = NSAppearance(named: .darkAqua)
            studio.open(live)
            try await Task.sleep(for: .milliseconds(520))
            try await snapshot("assistant-resumed", dir)
            studio.show(.all)
            try await Task.sleep(for: .milliseconds(450))
            signal.finish()
            await task.value
            guard studio.destination == .all, let finished = studio.recording(record.id),
                finished.minutes == minutes,
                try studio.storage.load().recordings.first?.minutes == minutes
            else {
                throw Issue("Протокол не сохранился в фоне.")
            }
            NSApp.appearance = NSAppearance(named: .aqua)
            try await snapshot("assistant-ready", dir)
            studio.open(finished)
            try await snapshot("minutes-evidence", dir)
            editorAction.send(.chat)
            try await snapshot("chat-empty", dir)
            studio.change(record.id) { $0.chat = [answer] }
            try await snapshot("chat", dir)
            window.setContentSize(NSSize(width: 1320, height: 830))
            reviewQuestion.send("Кто сообщит о переносе?")
            try await snapshot("chat-preview", dir)
            editorAction.send(.minutes)
            window.setContentSize(NSSize(width: 940, height: 635))
            studio.change(record.id) {
                $0.chat = nil
                $0.minutes = nil
            }
            studio.questions[record.id] = nil
        }

        private static func checkSpeakers(_ studio: Studio, record: Recording, window: NSWindow, dir: URL)
            async throws
        {
            let model = SpeechModel.voices
            let file = model.path(in: studio.storage)
            try FileManager.default.copyItem(at: model.path(in: Storage()), to: file)
            defer {
                try? FileManager.default.removeItem(at: file)
                try? FileManager.default.removeItem(at: studio.storage.root.appending(path: "KnownVoices"))
                studio.scan()
            }
            studio.scan()
            var pair = record
            pair.speakerCount = 1
            studio.library.recordings[0] = pair
            try await Task.sleep(for: .milliseconds(300))
            editorAction.send(.reanalyze)
            try await snapshot("reanalyze", dir, dialog: true)
            guard let run = window.attachedSheet?.defaultButtonCell else { throw Issue("Нет кнопки анализа.") }
            run.performClick(nil)
            await studio.localJob?.value
            try await snapshot("speaker-preview", dir, dialog: true)
            guard let apply = window.attachedSheet?.defaultButtonCell,
                studio.library.recordings[0].transcript == pair.transcript
            else { throw Issue("Предпросмотр изменил запись.") }
            apply.performClick(nil)
            try await Task.sleep(for: .milliseconds(450))
            let single = studio.library.recordings[0]
            guard single.transcript.names.count == 1,
                single.transcript.phrases.map(\.id) == pair.transcript.phrases.map(\.id)
            else {
                throw Issue("Изменились границы или не применилась разметка.")
            }
            editorAction.send(.voices)
            try await snapshot("voices-empty", dir, dialog: true)
            voiceAction.send(.enroll)
            try await snapshot("voice-enrollment", dir, dialog: true)
            editorAction.send(.dismissVoices)
            try await Task.sleep(for: .milliseconds(450))
            let ids = Set(SpeakerAnalysis.examples(for: 0, in: single.transcript).map(\.id))
            let demo = try await SpeakerAnalysis.enroll(
                single, storage: studio.storage, speaker: 0, name: "Милена", selected: ids)
            var book = VoiceLibrary()
            try book.add(demo)
            try book.save(in: studio.storage)
            editorAction.send(.voices)
            try await snapshot("voices", dir, dialog: true)
            voiceAction.send(.match)
            await studio.localJob?.value
            try await snapshot("voice-matches", dir, dialog: true)
            editorAction.send(.dismissVoices)
            try await Task.sleep(for: .milliseconds(450))
            guard studio.library.recordings[0].transcript == single.transcript else {
                throw Issue("Имя применено без согласия.")
            }
            editorAction.send(.undo)
            try await Task.sleep(for: .milliseconds(350))
            guard studio.library.recordings[0].transcript == pair.transcript else {
                throw Issue("Не удалось отменить разметку.")
            }
        }
        private static func snapshot(_ name: String, _ dir: URL, dialog: Bool = false) async throws {
            try await Task.sleep(for: .milliseconds(850))
            guard let main = NSApp.windows.first(where: { $0.isVisible && $0.canBecomeMain }),
                let window = dialog ? main.attachedSheet : main,
                let view = window.contentView?.superview,
                let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds)
            else { throw Issue("Нет окна приложения.") }
            view.layoutSubtreeIfNeeded()
            view.cacheDisplay(in: view.bounds, to: rep)
            guard let png = rep.representation(using: .png, properties: [:]) else { throw Issue("Пустое окно.") }
            try png.write(to: dir.appending(path: name + ".png"))
        }
    }
#endif
