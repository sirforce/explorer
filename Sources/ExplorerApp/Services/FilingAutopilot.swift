import ExplorerCore
import ExplorerSystem
import Foundation

/// Suggest Places without pressing it: once the user has given a key or bought credit and left "Suggest
/// automatically for new files" ticked, Explorer looks at the top of Downloads and the Desktop once a minute for
/// files and folders it has not asked about before. Their suggestions wait in To Review, and nothing moves until
/// the user files them. Without a key or credit, or with the box unticked, nothing is ever sent.
///
/// What keeps this from costing more than it should (one request is 3 to 10 cents with the larger model):
/// - **New items are gathered.** They are asked about together once nothing new has shown up for ten minutes,
///   or once the first of them has waited half an hour. An item still being written (changed in the last two
///   minutes, or with a download's ending) waits.
/// - **Nothing is asked about twice.** What was asked about is written down beside the record of changes
///   ("Filing Asked.json"), so a restart does not ask again.
/// - **The month's limit** (`FilingMoney.limit`) stops the asking when this month's runs have cost that much,
///   the ones the user started included (one limit for every run); and a single run that would cost more than
///   `FilingMoney.mostForOneRun` (a large folder) is left for the user to start.
/// - **A run that fails** (a refused key, no credit left, no network) pauses the asking for half an hour, so a
///   fault never turns into a request a minute.
///
/// Each run is kept in Filing Runs like any other.
@MainActor public final class FilingAutopilot {
    public nonisolated static let checkEvery: Duration = .seconds(60)
    /// How long an item must be left unchanged before it is asked about.
    public nonisolated static let settled: TimeInterval = 120
    /// New items are asked about once nothing new has been noticed for this long...
    public nonisolated static let quiet: TimeInterval = 10 * 60
    /// ...or once the first of them has waited this long.
    public nonisolated static let longestWait: TimeInterval = 30 * 60
    /// At most this many loose files and folders a run; the rest wait for the next look.
    public nonisolated static let mostPerRun = 200
    /// A loose folder holding more items than this is one item, shown by a summary (`HomeSurvey.mostListed`).
    /// Tests about what a large folder costs raise it.
    var mostListed = HomeSurvey.mostListed
    public nonisolated static let pauseAfterFailure: TimeInterval = 30 * 60
    /// What is remembered as asked about is forgotten after this long (the file would grow for ever otherwise).
    nonisolated static let remembered: TimeInterval = 400 * 24 * 3600
    /// Posted when suggestions were added or there is something new to say on the page. Its object is the
    /// `ProposalStore` of the records concerned.
    public nonisolated static let proposalsChanged = Notification.Name("ExplorerFilingProposalsChanged")
    /// In `proposalsChanged`'s user info after an undo: the ids of the suggestions waiting again because of it.
    public nonisolated static let reopenedKey = "reopened"

    /// Endings of files that are still being downloaded or written.
    nonisolated static let unfinished: Set<String> = ["crdownload", "download", "part", "partial", "tmp", "opdownload"]

    let filing: FilingRecords
    let asking: FilingAsking
    private var loop: Task<Void, Never>?
    private(set) var running: Task<Outcome, Never>?
    /// Items asked about (their path from the home and when they last changed), with when: never asked again.
    private(set) var asked: [String: Date] = [:]
    private let askedFile: URL?
    /// When each item not asked about yet was first noticed.
    private var noticed: [String: Date] = [:]
    /// Items left for the user because looking at them would cost more than Explorer spends by itself, and the
    /// limit that was in force then.
    private var heldBack: (items: Set<String>, most: Double, limit: Double)?
    private(set) var pausedUntil: Date?
    /// What went wrong with the last run, for the Filing page.
    public private(set) var lastFailure: String?

    /// What a look came to off the main thread: the run, when anything was asked, and what was left for the user
    /// because looking at it would cost more than Explorer spends by itself (a large folder).
    struct Outcome: Sendable {
        var run: FilingRun?
        /// The loose files and folders left for the user (paths from the home).
        var held: [String] = []
        /// How many items they would show a model, and about what that would cost.
        var heldItems = 0
        var heldEstimate = 0.0
    }

    /// `askedFile`: where what was asked about is kept; beside the runs' folder unless given, nowhere in tests.
    public init(filing: FilingRecords, asking: FilingAsking, askedFile: URL? = nil) {
        self.filing = filing
        self.asking = asking
        self.askedFile = askedFile ?? asking.runs.folder?.deletingLastPathComponent().appendingPathComponent("Filing Asked.json")
        if let file = self.askedFile, let data = try? Data(contentsOf: file), let kept = try? JSONDecoder().decode([String: Date].self, from: data) {
            asked = kept
        }
    }

    /// Starts looking, first a minute from now (not while the app is starting).
    public func start() {
        guard loop == nil else { return }
        loop = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: Self.checkEvery)
                // Stopped while it waited: no look after that.
                guard !Task.isCancelled, let self else { return }
                await self.check()
            }
        }
    }

    public func stop() {
        loop?.cancel()
        loop = nil
        running?.cancel()
    }

    /// One look: notices what is new, and asks about the new items once they are gathered. Nil when nothing was
    /// asked.
    @discardableResult
    public func check(now: Date = Date()) async -> FilingRun? {
        guard running == nil, asking.setup.automatic() else { return nil }
        // Nobody asked for this look, so the key is taken only where the Keychain gives it without asking: its
        // dialog must never come up out of nowhere.
        guard let service = asking.setup.service(quietly: true) else {
            // A key that is kept and cannot be had quietly (after an update the Keychain treats Explorer as another
            // app until the person lets it in once): the Filing page says what brings the suggestions back.
            let setup = asking.setup
            let key: FilingKeychain.Item = setup.choice().provider == .credit ? .creditKey : .ownKey
            if setup.has(key), setup.quietSecret(key) == nil {
                say(Self.waitingForTheKey)
            } else if asking.money.note == Self.waitingForTheKey {
                say(nil)
            }
            return nil
        }
        if asking.money.note == Self.waitingForTheKey { say(nil) }
        if let pausedUntil, now < pausedUntil { return nil }
        let home = asking.home, reading = asking.reading, money = asking.money
        // Under the limit again (a new month, or a higher limit): the pause is over, also when nothing new waits
        // (the note stayed into the next month when the waiting items had been filed by hand).
        if money.note?.hasPrefix(Self.paused) == true, !money.isReached(inMonthOf: now) {
            say(nil)
            // What was held back before the pause is looked at afresh: its note went when the pause was said, and
            // would not be said again while what waits and what may be spent are as they were.
            heldBack = nil
        }
        let known = await filing.proposals.all()
        let seen = Set(asked.keys).union(known.map { Self.mark(HomeSurvey.path(of: $0.proposal.itemURL, home: home), $0.proposal.modified) })
        let unseen = await Task.detached { Self.looseItems(home: home) }.value.filter { !seen.contains(Self.mark($0.path, $0.changed)) }

        // When each was first noticed; what is gone or asked about is forgotten.
        let marks = Set(unseen.map { Self.mark($0.path, $0.changed) })
        noticed = noticed.filter { marks.contains($0.key) }
        for mark in marks where noticed[mark] == nil { noticed[mark] = now }
        let fresh = unseen.filter { !$0.unfinished && now.timeIntervalSince($0.changed) >= Self.settled }
        guard !fresh.isEmpty else {
            if heldBack != nil { say(nil) }
            heldBack = nil
            return nil
        }
        // Gathered: nothing new for a while, or the first has waited long enough.
        let lastNoticed = marks.compactMap { noticed[$0] }.max() ?? now
        let firstNoticed = fresh.compactMap { noticed[Self.mark($0.path, $0.changed)] }.min() ?? now
        guard now.timeIntervalSince(lastNoticed) >= Self.quiet || now.timeIntervalSince(firstNoticed) >= Self.longestWait else { return nil }

        // The month's limit, and what was left for the user before (asked again only when something changed).
        let limit = money.limit
        let spent = money.spent(inMonthOf: now)
        if limit > 0, spent >= limit {
            say(Self.paused + FilingMoney.reached(limit) + ".")
            return nil
        }
        let chosen = Array(fresh.prefix(Self.mostPerRun))
        // The most this run may cost: what Explorer spends by itself on one run, or what is left of the month.
        let most = min(FilingMoney.mostForOneRun, limit > 0 ? limit - spent : .infinity)
        // What was left for the user is looked at again only when what is waiting has changed, or what may be
        // spent has: more is left in a new month, and what did not fit under the old one may fit.
        // (The limit too: changing it takes the note away, and the note has to be said again if the items still
        // wait, though what one run may cost is the same under the new limit.)
        if let heldBack, heldBack.most == most, heldBack.limit == limit, heldBack.items == Set(chosen.map({ Self.mark($0.path, $0.changed) })) { return nil }

        guard asking.gate.take() else { return nil }
        defer { asking.gate.release() }
        let model = asking.model(service)
        let only = Set(chosen.map(\.path))
        let mostListed = self.mostListed
        let perItem = money.perItem(model: model.name)
        let work = Task.detached { () -> Outcome in
            // What it would cost is told from the counts, before anything is read. The smallest first: what fits
            // is asked about, and what would take Explorer past what it spends by itself is left for the user.
            func cost(_ items: Int) -> Double { Double(items) * perItem }
            var outcome = Outcome()
            var affordable: Set<String> = [], items = 0
            for (path, count) in Self.itemCounts(home: home, paths: only, mostListed: mostListed).sorted(by: { $0.value == $1.value ? $0.key < $1.key : $0.value < $1.value }) {
                if cost(items + count) <= most {
                    affordable.insert(path)
                    items += count
                } else if cost(count) > most {
                    // Too much by itself: left for the user.
                    outcome.held.append(path)
                    outcome.heldItems += count
                }
                // (What would fit by itself but not beside the rest is neither: the next look asks about it. Held
                // back with a note that it costs more than Explorer spends by itself, it was never looked at again.)
            }
            outcome.heldEstimate = cost(outcome.heldItems)
            guard !affordable.isEmpty else { return outcome }
            let survey = HomeSurvey.make(home: home, only: affordable, reading: reading, excluded: FilingExclusions.current(), mostListed: mostListed)
            var run = await FilingAssistant.run(survey: survey, model: model, only: affordable)
            run.automatic = true
            outcome.run = run
            return outcome
        }
        running = work
        let outcome = await work.value
        running = nil
        if outcome.held.isEmpty {
            heldBack = nil
        } else {
            // Asked about again only when what is waiting, or what may be spent, has changed.
            let held = Set(outcome.held)
            heldBack = (Set(chosen.filter { held.contains($0.path) }.map { Self.mark($0.path, $0.changed) }), most, limit)
        }
        let waiting = outcome.held.isEmpty ? nil : "\(outcome.held.count == 1 ? "A new folder is" : "\(outcome.held.count) new items are") waiting: "
            + "looking at \(outcome.held.count == 1 ? "it" : "them") costs about \(FilingMoney.said(outcome.heldEstimate)), "
            // (Which of the two bounds held it back: what Explorer spends by itself, or what the month has left.)
            + (most < FilingMoney.mostForOneRun ? "more than is left of this month’s limit." : "more than Explorer spends by itself.")
            + " Suggest Places asks about \(outcome.held.count == 1 ? "it" : "them")."
        guard let run = outcome.run else {
            say(waiting)
            return nil
        }

        // What a request answered for is asked about only once, whatever became of the answer; what a failed
        // request asked about is asked about again after the pause.
        let answered = Set(run.calls.flatMap(\.answered))
        for item in chosen where answered.contains(item.path) { asked[Self.mark(item.path, item.changed)] = now }
        saveAsked(now: now)
        // A large request that failed and whose items were then asked about in smaller ones left nothing unasked:
        // that is no reason to pause.
        if !run.filesNotAsked.isEmpty {
            pausedUntil = now.addingTimeInterval(Self.pauseAfterFailure)
            lastFailure = run.calls.compactMap(\.error).first { $0 != "stopped" }
        } else {
            lastFailure = nil
        }
        money.record(run, automatic: true, at: now)
        money.note = waiting
        _ = await filing.proposals.add(run.proposals, insideAsked: Set(run.askedFolders ?? []))
        await asking.runs.keep(run)
        NotificationCenter.default.post(name: Self.proposalsChanged, object: filing.proposals)
        return run
    }

    /// What the Filing page says while the key is kept and the Keychain will not give it without asking.
    /// How the note of a pause at the month's limit begins.
    static let paused = "Automatic suggestions are paused: "
    static let waitingForTheKey = "Automatic suggestions are waiting: press Suggest Places once to let Explorer read its key."

    /// Something for the Filing page to say (nil: nothing), shown at once where a page is open.
    private func say(_ note: String?) {
        guard asking.money.note != note else { return }
        asking.money.note = note
        NotificationCenter.default.post(name: Self.proposalsChanged, object: filing.proposals)
    }

    /// Writes down what was asked about, without what was asked about long ago.
    private func saveAsked(now: Date) {
        asked = asked.filter { now.timeIntervalSince($0.value) < Self.remembered }
        guard let askedFile, let data = try? JSONEncoder().encode(asked) else { return }
        try? FileManager.default.createDirectory(at: askedFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: askedFile, options: .atomic)
    }

    /// A loose file or folder as a look finds it.
    struct LooseItem: Sendable, Equatable {
        /// Its path from the home.
        var path: String
        var changed: Date
        /// Still being downloaded or written, going by its name.
        var unfinished: Bool
    }

    /// The files, packages and folders at the top of the loose folders, in order of name. Only the top of each
    /// loose folder is listed: this is cheap enough for once a minute.
    /// `excluded`: what the user left out of filing (`FilingExclusions`), never listed.
    nonisolated static func looseItems(home: URL, excluded: Set<String> = FilingExclusions.current()) -> [LooseItem] {
        var found: [LooseItem] = []
        let keys: [URLResourceKey] = [.isRegularFileKey, .isDirectoryKey, .isPackageKey, .isSymbolicLinkKey, .contentModificationDateKey]
        for folder in HomeSurvey.looseFolders {
            let urls = (try? FileManager.default.contentsOfDirectory(at: home.appendingPathComponent(folder, isDirectory: true),
                                                                     includingPropertiesForKeys: keys, options: [.skipsHiddenFiles])) ?? []
            for url in urls {
                let name = url.lastPathComponent
                guard let values = try? url.resourceValues(forKeys: Set(keys)), values.isSymbolicLink != true,
                      values.isRegularFile == true || values.isDirectory == true, name != "Icon\r",
                      !excluded.contains(folder + "/" + name),
                      values.isDirectory == true && values.isPackage != true ? !HomeSurvey.holdsOnlyLeftOut(url) : !HomeSurvey.isLeftOut(name),
                      let changed = values.contentModificationDate else { continue }
                found.append(LooseItem(path: folder + "/" + name, changed: changed,
                                       unfinished: unfinished.contains(url.pathExtension.lowercased()) || name.hasPrefix("~$")))
            }
        }
        return found.sorted { $0.path.lowercased() < $1.path.lowercased() }
    }

    /// How many items asking about each of `paths` would show a model: 1 for a file, and for a folder itself and
    /// everything in it at every depth (as `HomeSurvey` lists it), counted without reading anything.
    nonisolated static func itemCounts(home: URL, paths: Set<String>, mostListed: Int = HomeSurvey.mostListed) -> [String: Int] {
        var counts: [String: Int] = [:]
        for path in paths {
            counts[path] = 1
            let url = HomeSurvey.url(of: path, home: home)
            // (A repository lying loose is one item, as a package is: nothing in it is listed.)
            guard FilingViewController.isFolder(url), !HomeSurvey.isRepository(url) else { continue }
            let walker = FileManager.default.enumerator(at: url, includingPropertiesForKeys: [.isDirectoryKey],
                                                        options: [.skipsHiddenFiles, .skipsPackageDescendants])
            var inside = 0
            while inside <= mostListed, let next = walker?.nextObject() as? URL {
                if (try? next.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true {
                    if HomeSurvey.isProgramFolder(next.lastPathComponent) {
                        walker?.skipDescendants()
                        continue
                    }
                    // A repository inside the folder: one item, and nothing of what is in it.
                    if HomeSurvey.isRepository(next) { walker?.skipDescendants() }
                } else if HomeSurvey.isLeftOut(next.lastPathComponent) {
                    // Not shown to the model (`HomeSurvey.isLeftOut`), so not paid for.
                    continue
                }
                inside += 1
            }
            // A folder too large to list (`HomeSurvey.mostListed`) is shown by a summary: one item.
            if inside <= mostListed { counts[path] = 1 + inside }
        }
        return counts
    }

    /// An item as it was when asked about: its path from the home and the second it last changed (an item
    /// changed since is new). The path from the home, because a folder can be named two ways (/var and
    /// /private/var).
    nonisolated static func mark(_ path: String, _ modified: Date?) -> String {
        path + "|" + String(Int((modified?.timeIntervalSince1970 ?? 0).rounded(.down)))
    }
}
