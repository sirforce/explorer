import ExplorerCore
import ExplorerSystem
import Foundation

/// A run of Suggest Places that a person started. It belongs to the app, not to the page it was started on:
/// the Filing page is made anew each time it is shown and a run takes minutes, so the page that started one is
/// often gone before it ends. Whatever becomes of the page, what the run brings is kept (its suggestions, its
/// record, what it cost) and the gate is given back. A page shown meanwhile sees the run under way and can stop
/// it, and the first page to look after it ended says what it did.
@MainActor
public final class FilingRunner {
    /// Posted, with the runner as its object, whenever what a page shows of the run changes: its start, its
    /// line, its progress, its end.
    public nonisolated static let changed = Notification.Name("ExplorerFilingRunChanged")

    /// What a page shows of a run under way.
    public struct Progress: Equatable, Sendable {
        public var line: String
        public var done = 0
        public var total = 0
        /// False until the first count is in: until then the bar runs without a measure.
        public var counted = false
    }

    /// How a run ended: with a run to tell of (and where its record was kept), or with nothing asked. The page
    /// that tells it finds the words.
    public enum Ending: Sendable {
        case ran(FilingRun, record: URL?)
        case nothing
    }

    nonisolated static let reading = "Reading your folders…"
    nonisolated static let waiting = "Waiting for your go-ahead…"
    nonisolated static let stopping = "Stopping…"

    /// The run under way; nil when there is none.
    public private(set) var progress: Progress?
    /// Ends once the run under way has been kept and the gate given back; nil when there is none.
    public private(set) var finishing: Task<Void, Never>?
    private var work: Task<FilingRun?, Never>?
    private var ending: Ending?
    private var stopped = false

    public nonisolated init() {}

    public var isRunning: Bool { finishing != nil }

    /// Starts a run about `files` (dropped on the page, or asked another place for: those in `elsewhere`, by their
    /// paths from the home, each with the folders turned down for it) or, with none, about everything loose. False when a run
    /// is under way already, this one or the one Explorer started by itself. `confirm` is asked before a run that
    /// would cost more than a little (how many requests, about how much, with which model): false from it ends
    /// the run with nothing read and nothing asked.
    @discardableResult
    public func start(filing: FilingRecords, asking: FilingAsking, service: FilingService, files: [URL] = [],
                      elsewhere: [String: [String]] = [:],
                      confirm: @escaping @MainActor @Sendable (_ requests: Int, _ estimate: Double, _ model: String) async -> Bool) -> Bool {
        guard finishing == nil, asking.gate.take() else { return false }
        let model = asking.model(service)
        let money = asking.money
        let store = filing.proposals
        ending = nil
        stopped = false
        progress = Progress(line: Self.reading)
        let work = Task.detached { [weak self] () -> FilingRun? in
            // Dropped on the page: only those are read and asked about.
            let only = files.isEmpty ? nil : Set(files.map { HomeSurvey.path(of: $0, home: asking.home) })
            // A run that would cost more than a little is the person's to confirm, with what it would cost. That
            // is told from the counts, before anything is read (reading a large folder of pictures takes a while).
            let paths = only ?? Set(FilingAutopilot.looseItems(home: asking.home).map(\.path))
            let items = FilingAutopilot.itemCounts(home: asking.home, paths: paths).values.reduce(0, +)
            let requests = FilingAssistant.requests(forItems: items, model: model.name)
            let estimate = money.estimate(items: items, model: model.name)
            if estimate > FilingMoney.confirmAbove {
                await self?.say(Self.waiting)
                guard await confirm(requests, estimate, model.name) else { return nil }
                await self?.say(Self.reading)
            }
            let survey = HomeSurvey.make(home: asking.home, extra: files, only: only, reading: asking.reading, excluded: FilingExclusions.current())
            if Task.isCancelled { return nil }
            // What was never suggested before is asked about first. Read before the run: its own suggestions do not
            // count.
            let before = await store.suggestedBefore(survey.loose.map(survey.url(of:)) + survey.looseFolders.map { survey.url(of: $0.top) })
            // What the run has for the user is kept as it comes, so that the first suggestions can be looked at
            // (and filed) while the rest are asked about.
            return await FilingAssistant.run(survey: survey, model: model, only: only, suggestedBefore: before, elsewhere: elsewhere, progress: { [weak self] progress in
                Task { @MainActor in self?.progressed(progress, model: model.name) }
            }, deliver: { delivery in
                await store.take(delivery)
                // On the main actor, where every other news of the store is given and its listeners expect it.
                await MainActor.run { NotificationCenter.default.post(name: FilingAutopilot.proposalsChanged, object: store) }
            })
        }
        self.work = work
        // The runner itself waits for the run and keeps what it brings: no page has to live that long.
        finishing = Task {
            let run = await work.value
            var ending = Ending.nothing
            if let run {
                // Its suggestions are in the store already: each was kept as it came.
                let record = await asking.runs.keep(run)
                money.record(run, automatic: false)
                ending = .ran(run, record: record)
            }
            // Given back only now: what this run asked about is known before the next one looks.
            asking.gate.release()
            self.work = nil
            self.finishing = nil
            self.progress = nil
            self.ending = ending
            NotificationCenter.default.post(name: FilingAutopilot.proposalsChanged, object: filing.proposals)
            NotificationCenter.default.post(name: Self.changed, object: self)
        }
        NotificationCenter.default.post(name: Self.changed, object: self)
        return true
    }

    /// Stops the run under way: the request it is waiting for is given up, and what was answered until then
    /// is kept.
    public func stop() {
        guard finishing != nil else { return }
        stopped = true
        work?.cancel()
        say(Self.stopping)
    }

    /// What the last run came to, told once: the first page that asks says it.
    public func takeEnding() -> Ending? {
        defer { ending = nil }
        return ending
    }

    private func say(_ line: String) {
        guard finishing != nil, var progress, progress.line != line else { return }
        progress.line = line
        self.progress = progress
        NotificationCenter.default.post(name: Self.changed, object: self)
    }

    private func progressed(_ made: FilingProgress, model: String) {
        guard finishing != nil else { return }
        let line = stopped ? Self.stopping
            : (made.total == 0 ? "No loose files to look at." : "Asking \(model): \(made.done) of \(made.total) files done…")
        progress = Progress(line: line, done: made.done, total: made.total, counted: true)
        NotificationCenter.default.post(name: Self.changed, object: self)
    }
}
