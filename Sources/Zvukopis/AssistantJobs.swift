import Combine
import Foundation
import ZvukCore

enum AssistantTarget: Hashable {
    case minutes(UUID)
    case chat(UUID)

    var isChat: Bool {
        if case .chat = self { return true }
        return false
    }
    var recordingID: UUID {
        switch self {
        case .minutes(let id), .chat(let id): return id
        }
    }
}

enum AssistantState {
    case running(AssistantJob)
    case failed(Provider, MinutesFailure)
    case ready

    var job: AssistantJob? {
        if case .running(let job) = self { return job }
        return nil
    }
    var failure: MinutesFailure? {
        if case .failed(_, let failure) = self { return failure }
        return nil
    }
}

// Only the progress view observes streaming updates. A job belongs to the
// application and can outlive the editor, its tab and the main window.
@MainActor final class AssistantJob: ObservableObject {
    let request: MinutesRequest
    let started = Date()
    var task: Task<Void, Never>?
    @Published var stage = localized("Подготовка запроса…")
    @Published var summary = ""
    @Published var part = 1
    @Published var total: Int
    @Published var finished = 0

    init(_ request: MinutesRequest) {
        self.request = request
        total = request.chunks.count
    }

    enum Output {
        case minutes(Minutes)
        case answer(ChatExchange)
    }
    typealias Operation =
        @Sendable (
            MinutesRequest, MinutesRequest, @escaping ProtocolService.Activity,
            @escaping @Sendable (Int, Int) -> Void
        ) async throws -> Output

    nonisolated static let generate: Operation = { request, approved, activity, progress in
        if request.question != nil {
            return .answer(
                try await ProtocolService.ask(request, approved: approved, activity: activity, progress: progress))
        }
        return .minutes(
            try await ProtocolService.generate(request, approved: approved, activity: activity, progress: progress)
        )
    }

    func run(approved: MinutesRequest, operation: Operation) async throws -> Output {
        try Task.checkCancellation()
        let activity = ProcessInfo.processInfo.beginActivity(
            options: .userInitiatedAllowingIdleSystemSleep, reason: localized("Обработка запроса по записи"))
        defer { ProcessInfo.processInfo.endActivity(activity) }
        return try await operation(
            request, approved,
            { [weak self] event in
                Task { @MainActor [weak self] in
                    guard let self, self.task?.isCancelled == false else { return }
                    switch event {
                    case .stage(let value): self.stage = value
                    case .summary(let value): self.summary = value
                    case .completed(let count, _): self.finished = count
                    }
                }
            },
            { [weak self] index, total in
                Task { @MainActor [weak self] in
                    guard let self, self.task?.isCancelled == false else { return }
                    self.part = index
                    self.total = total
                    self.summary = ""
                }
            })
    }
}

extension Studio {
    var hasAssistantJobs: Bool { assistantStates.values.contains { $0.job != nil } }

    func assistantTarget(for id: UUID) -> AssistantTarget? {
        let targets: [AssistantTarget] = [.minutes(id), .chat(id)]
        return targets.first { assistantStates[$0]?.job != nil }
            ?? targets.first { assistantStates[$0]?.failure != nil }
            ?? targets.first { assistantStates[$0] != nil }
    }
    func inQueue(_ record: Recording) -> Bool {
        if record.status != .ready { return true }
        if assistantStates.isEmpty { return false }
        guard let target = assistantTarget(for: record.id), let state = assistantStates[target] else {
            return false
        }
        return state.job != nil || state.failure != nil
    }
    func markAssistantRead(_ target: AssistantTarget) {
        if case .ready = assistantStates[target] { assistantStates[target] = nil }
    }
    func stopAssistant(_ target: AssistantTarget) {
        assistantStates[target]?.job?.task?.cancel()
        assistantStates[target] = nil
    }

    func preview(_ record: Recording, target: AssistantTarget, masked: Bool) -> MinutesRequest {
        MinutesRequest(
            record, provider: library.provider, masked: masked, settings: assistant(library.provider),
            question: target.isChat ? questions[record.id] ?? "" : nil)
    }

    // Rebuild the preview at the explicit send action. No observer, navigation
    // event or retry can grant permission for a different request.
    @discardableResult
    func startAssistant(
        _ target: AssistantTarget, approved: MinutesRequest, masked: Bool,
        operation: @escaping AssistantJob.Operation = AssistantJob.generate
    ) -> Task<Void, Never>? {
        guard !finishing, !loadFailed, assistantStates[target]?.job == nil,
            let record = recording(target.recordingID), record.status == .ready
        else { return nil }
        let snapshot = preview(record, target: target, masked: masked)
        guard snapshot == approved, !snapshot.text.isEmpty,
            !target.isChat || (1...2000).contains(snapshot.question?.count ?? 0)
        else {
            assistantStates[target] = .failed(
                snapshot.provider,
                MinutesFailure(
                    localized("Текст или подключение изменились"),
                    localized("Проверьте данные и нажмите «Отправить» ещё раз.")))
            return nil
        }
        let job = AssistantJob(snapshot)
        assistantStates[target] = .running(job)
        let task = Task {
            defer { job.task = nil }
            let measure = Measurements.shared.begin(target.isChat ? .chat : .minutes)
            do {
                let output = try await job.run(approved: approved, operation: operation)
                try Task.checkCancellation()
                guard assistantStates[target]?.job === job else {
                    measure.end(.cancelled)
                    return
                }
                try saveAssistant(output, for: snapshot)
                measure.end()
                if snapshot.provider == .codex { reportCodexSuccess() }
                assistantStates[target] = .ready
                notify(target.isChat ? localized("Ответ в чате готов.") : localized("Протокол готов."))
            } catch {
                measure.fail(error, fallback: .service)
                guard assistantStates[target]?.job === job else { return }
                if Task.isCancelled || error is CancellationError {
                    assistantStates[target] = nil
                    return
                }
                let problem = MinutesFailure.describe(error, provider: snapshot.provider)
                if problem.action == .login { reportCodexFailure() }
                assistantStates[target] = .failed(snapshot.provider, problem)
                notify(
                    target.isChat
                        ? localized("Не удалось получить ответ. Откройте чат записи.")
                        : localized("Не удалось составить протокол. Подробности в очереди."))
            }
        }
        job.task = task
        return task
    }

    private func saveAssistant(_ output: AssistantJob.Output, for snapshot: MinutesRequest) throws {
        let id = snapshot.recordingID
        // Preferences can already belong to a different open recording. Only
        // the source and context of this request must still match.
        guard let live = recording(id), live.status == .ready,
            MinutesRequest(
                live, provider: snapshot.provider, masked: snapshot.masked,
                settings: snapshot.settings, question: snapshot.question, language: snapshot.language) == snapshot
        else {
            throw MinutesFailure(
                localized("Расшифровка или история чата изменилась"),
                localized(
                    "Ответ относится к предыдущему тексту. Проверьте новые данные и отправьте запрос ещё раз."))
        }
        change(id, save: false) {
            switch output {
            case .minutes(let minutes):
                $0.minutes = minutes
                $0.minutesStale = false
                $0.wantsMinutes = false
            case .answer(let reply):
                $0.chat = ($0.chat ?? []) + [reply]
            }
        }
        guard persist() else {
            change(id, save: false) { $0 = live }
            throw MinutesFailure(
                localized("Не удалось сохранить ответ"),
                localized(
                    "Освободите место на Mac и проверьте права на папку медиатеки. При повторе текст будет отправлен заново."
                )
            )
        }
        if let question = snapshot.question,
            questions[id]?.trimmingCharacters(in: .whitespacesAndNewlines) == question
        {
            questions[id] = nil
        }
    }
}
