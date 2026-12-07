import ExplorerCore
import ExplorerSystem
import Foundation
import Testing
@testable import ExplorerApp

/// Suggest Places without pressing it, and files dropped on the Filing page: a scratch home, a stand-in model,
/// records in memory.
@Suite struct FilingAutopilotTests {
    /// Answers "leave" for every loose file in each request, and keeps the requests; can be made to fail.
    nonisolated final class Model: FilingModel, @unchecked Sendable {
        let name = "stand-in"
        let price: (input: Double, cached: Double, output: Double)? = nil
        var asked: [String] = []
        var fails = false

        func answer(_ request: String, schema: Data) async throws -> FilingReply {
            asked.append(request)
            if fails { throw OpenAIFiling.Failure.refused(status: 401, detail: "Incorrect API key") }
            let files = Self.files(in: request).map { ["file": $0, "action": "leave", "to": "", "reason": "unclear"] }
            return FilingReply(text: String(decoding: try JSONSerialization.data(withJSONObject: ["files": files]), as: UTF8.self), model: name)
        }

        /// The loose files a request names.
        static func files(in request: String) -> [String] {
            guard let range = request.range(of: "LOOSE FILES\n") else { return [] }
            return request[range.upperBound...].split(separator: "\n").filter { !$0.hasPrefix(" ") }.map(String.init)
        }
    }

    final class Home {
        let url: URL
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        init() throws {
            url = FileManager.default.temporaryDirectory.appendingPathComponent("filing-autopilot-\(UUID().uuidString)", isDirectory: true)
            for folder in ["Downloads", "Desktop", "Documents/Bills", "Documents/Misc"] {
                try FileManager.default.createDirectory(at: url.appendingPathComponent(folder), withIntermediateDirectories: true)
            }
            try make("Documents/Bills/Gas.pdf", "gas bill", age: 900)
            try make("Downloads/Water.pdf", "water bill", age: 600)
            try make("Desktop/notes.txt", "notes", age: 600)
            try make("Downloads/new.pdf", "just arrived", age: 30)
            try make("Downloads/film.mov.crdownload", "half", age: 600)
            try FileManager.default.createDirectory(at: url.appendingPathComponent("Downloads/Trip photos"), withIntermediateDirectories: true)
            try make("Downloads/Trip photos/IMG_1.jpg", "photo", age: 900)
            try FileManager.default.setAttributes([.modificationDate: start.addingTimeInterval(-900)],
                                                  ofItemAtPath: url.appendingPathComponent("Downloads/Trip photos").path)
        }
        deinit { try? FileManager.default.removeItem(at: url) }

        @discardableResult
        func make(_ path: String, _ text: String, age: Double) throws -> URL {
            let file = url.appendingPathComponent(path)
            try Data(text.utf8).write(to: file)
            try FileManager.default.setAttributes([.modificationDate: start.addingTimeInterval(-age)], ofItemAtPath: file.path)
            return file
        }
    }

    private func setUp(_ home: Home, key: String? = "sk-test", automatic: Bool = true, limit: Double = 0, askedFile: URL? = nil,
                       model: Model = Model()) -> (FilingAutopilot, Model, FilingRecords) {
        var records = FilingRecords.inMemory()
        records.asking = FilingAsking(home: home.url, reading: .bytes, runs: FilingRunStore(), setup: .inMemory(key: key, automatic: automatic),
                                      model: { _ in model })
        records.asking!.money = .inMemory(limit: limit)
        return (FilingAutopilot(filing: records, asking: records.asking!, askedFile: askedFile), model, records)
    }

    private let minute: TimeInterval = 60

    /// What a run would cost is reckoned from how many items it would show a model. A repository is one item
    /// there, lying loose or inside a loose folder, and nothing in it is shown: so it counts as one. (Counted
    /// file by file, a clone on the Desktop priced a run at a dozen requests, and Explorer held it back for
    /// costing too much to look at by itself.)
    @Test func aRepositoryCountsAsOneItemForWhatARunWouldCost() throws {
        let home = try Home()
        func folder(_ path: String) throws {
            try FileManager.default.createDirectory(at: home.url.appendingPathComponent(path), withIntermediateDirectories: true)
        }
        // A clone lying loose, with files at several depths.
        try folder("Desktop/riverbank/.git")
        try folder("Desktop/riverbank/Sources/Parts")
        for number in 1...12 { try home.make("Desktop/riverbank/Sources/Parts/part\(number).txt", "a part", age: 600) }
        try home.make("Desktop/riverbank/README.md", "read me", age: 600)
        // A plain loose folder holding two files, a subfolder with one, and a clone.
        try folder("Downloads/Workshop/Handouts")
        try folder("Downloads/Workshop/sandpiper/.git")
        try home.make("Downloads/Workshop/Agenda.txt", "agenda", age: 600)
        try home.make("Downloads/Workshop/Speakers.txt", "speakers", age: 600)
        try home.make("Downloads/Workshop/Handouts/Sheet.txt", "a sheet", age: 600)
        for number in 1...9 { try home.make("Downloads/Workshop/sandpiper/file\(number).txt", "code", age: 600) }
        let counts = FilingAutopilot.itemCounts(home: home.url, paths: ["Desktop/riverbank", "Downloads/Workshop", "Downloads/Water.pdf"])
        #expect(counts["Desktop/riverbank"] == 1)
        // The folder itself, its two files, the subfolder and its file, and the clone as one.
        #expect(counts["Downloads/Workshop"] == 6)
        #expect(counts["Downloads/Water.pdf"] == 1)
    }

    /// A folder of nothing but songs (as a script that gathers each day's downloads of music makes) is no new
    /// item, however often a song lands in it and changes its date; a folder with anything else in it is one,
    /// and so is a folder with nothing in it.
    @Test func aFolderOfOnlySongsIsNoNewItem() throws {
        let home = try Home()
        for path in ["Downloads/M 2026-12-06", "Downloads/M 2026-12-07/Disc 1", "Downloads/Mixed", "Downloads/Empty"] {
            try FileManager.default.createDirectory(at: home.url.appendingPathComponent(path), withIntermediateDirectories: true)
        }
        try home.make("Downloads/M 2026-12-06/01 Song.mp3", "a song", age: 600)
        try home.make("Downloads/M 2026-12-06/02 Song.m4a", "a song", age: 600)
        try home.make("Downloads/M 2026-12-07/Disc 1/01 Song.flac", "a song", age: 600)
        try home.make("Downloads/Mixed/Song.mp3", "a song", age: 600)
        try home.make("Downloads/Mixed/Tickets.pdf", "tickets", age: 600)
        try home.make("Downloads/Song.mp3", "a song", age: 600)
        let paths = Set(FilingAutopilot.looseItems(home: home.url).map(\.path))
        #expect(!paths.contains("Downloads/M 2026-12-06") && !paths.contains("Downloads/M 2026-12-07") && !paths.contains("Downloads/Song.mp3"))
        #expect(paths.contains("Downloads/Mixed") && paths.contains("Downloads/Empty") && paths.contains("Downloads/Water.pdf"))
    }

    /// What the user left out of filing is never a new item; a folder too large to list costs one item.
    @Test func excludedItemsAreNoNewItemsAndALargeFolderCountsAsOne() throws {
        let home = try Home()
        try FileManager.default.createDirectory(at: home.url.appendingPathComponent("Downloads/zz3d"), withIntermediateDirectories: true)
        for number in 1...250 { try home.make("Downloads/zz3d/part\(number).stl", "solid", age: 600) }
        let all = Set(FilingAutopilot.looseItems(home: home.url, excluded: []).map(\.path))
        #expect(all.contains("Downloads/zz3d") && all.contains("Downloads/Water.pdf"))
        let left = Set(FilingAutopilot.looseItems(home: home.url, excluded: ["Downloads/zz3d", "Downloads/Water.pdf"]).map(\.path))
        #expect(!left.contains("Downloads/zz3d") && !left.contains("Downloads/Water.pdf") && left.contains("Desktop/notes.txt"))
        #expect(FilingAutopilot.itemCounts(home: home.url, paths: ["Downloads/zz3d"])["Downloads/zz3d"] == 1)
        // Kept by path from the home, for items at the top of Downloads or the Desktop only.
        #expect(FilingExclusions.path(of: home.url.appendingPathComponent("Downloads/zz3d"), home: home.url) == "Downloads/zz3d")
        #expect(FilingExclusions.path(of: home.url.appendingPathComponent("Downloads/zz3d/part1.stl"), home: home.url) == nil)
        #expect(FilingExclusions.path(of: home.url.appendingPathComponent("Documents/Bills"), home: home.url) == nil)
    }

    @Test func newItemsAreGatheredThenAskedAboutOnce() async throws {
        let home = try Home()
        let (autopilot, model, records) = setUp(home)
        // The first looks only notice what is there: nothing is asked while new things may still be coming.
        #expect(await autopilot.check(now: home.start) == nil)
        #expect(await autopilot.check(now: home.start + 5 * minute) == nil)
        #expect(model.asked.isEmpty)
        // Ten quiet minutes on, everything settled is asked about in one request: the files, and the folder with
        // what is in it. The download still arriving is not.
        let run = try #require(await autopilot.check(now: home.start + 10 * minute))
        #expect(model.asked.count == 1 && run.automatic == true)
        #expect(Model.files(in: model.asked[0]) == ["Downloads/new.pdf", "Desktop/notes.txt", "Downloads/Water.pdf",
                                                    "Downloads/Trip photos/", "Downloads/Trip photos/IMG_1.jpg"])
        #expect(run.proposals.count == 4)
        #expect(await records.proposals.pending().count == 4)
        // Nothing new: nothing is asked.
        #expect(await autopilot.check(now: home.start + 11 * minute) == nil)
        #expect(model.asked.count == 1)
        // A file that arrives later is noticed, waits out its ten minutes, and is asked about alone.
        try home.make("Downloads/late.pdf", "arrived later", age: -12 * minute)
        #expect(await autopilot.check(now: home.start + 13 * minute) == nil)
        #expect(await autopilot.check(now: home.start + 16 * minute) == nil)
        _ = await autopilot.check(now: home.start + 23.5 * minute)
        #expect(model.asked.count == 2)
        #expect(Model.files(in: model.asked[1]) == ["Downloads/late.pdf"])
        // A file changed since it was asked about is new again.
        try home.make("Downloads/Water.pdf", "water bill, corrected", age: -30 * minute)
        #expect(await autopilot.check(now: home.start + 33 * minute) == nil)
        _ = await autopilot.check(now: home.start + 44 * minute)
        #expect(model.asked.count == 3)
        #expect(Model.files(in: model.asked[2]) == ["Downloads/Water.pdf"])
    }

    @Test func aSteadyTrickleIsAskedAboutAfterHalfAnHour() async throws {
        let home = try Home()
        let (autopilot, model, _) = setUp(home)
        // Something new every eight minutes: never ten quiet ones.
        for step in 0..<4 {
            try home.make("Downloads/trickle \(step).pdf", "one of a trickle", age: -Double(step) * 8 * minute)
            #expect(await autopilot.check(now: home.start + (Double(step) * 8 + 1) * minute) == nil)
        }
        #expect(model.asked.isEmpty)
        // Half an hour after the first was noticed, what is settled is asked about all the same.
        _ = await autopilot.check(now: home.start + 31 * minute)
        #expect(model.asked.count == 1)
        #expect(Model.files(in: model.asked[0]).filter { $0.contains("trickle") }.count == 4)
    }

    @Test func nothingIsSentWithoutAKeyOrWithTheBoxUnticked() async throws {
        let home = try Home()
        let (noKey, model, _) = setUp(home, key: nil)
        let (unticked, other, _) = setUp(home, automatic: false)
        for minutes in [0.0, 10, 40] {
            #expect(await noKey.check(now: home.start + minutes * minute) == nil)
            #expect(await unticked.check(now: home.start + minutes * minute) == nil)
        }
        #expect(model.asked.isEmpty && other.asked.isEmpty)
    }

    /// What a test lets the Keychain give without asking, and how often it was asked the way that may show its dialog.
    nonisolated final class Keychain: @unchecked Sendable {
        private let lock = NSLock()
        private var quiet: String?
        private var loud = 0
        init(quiet: String?) { self.quiet = quiet }
        var givenQuietly: String? {
            get { lock.lock(); defer { lock.unlock() }; return quiet }
            set { lock.lock(); quiet = newValue; lock.unlock() }
        }
        var askedAloud: Int { lock.lock(); defer { lock.unlock() }; return loud }
        func askAloud() -> String? { lock.lock(); loud += 1; lock.unlock(); return "sk-test" }
    }

    @Test func aLookNobodyAskedForNeverBringsTheKeychainsDialogUp() async throws {
        let home = try Home()
        // The key is kept, and the Keychain would have to ask before giving it (another build saved it).
        let keychain = Keychain(quiet: nil)
        var setup = FilingSetup.inMemory(key: "sk-test", automatic: true)
        setup.secret = { _ in keychain.askAloud() }
        setup.quietSecret = { _ in keychain.givenQuietly }
        setup.has = { $0 == .ownKey }
        let model = Model()
        var records = FilingRecords.inMemory()
        records.asking = FilingAsking(home: home.url, reading: .bytes, runs: FilingRunStore(), setup: setup, model: { _ in model })
        let autopilot = FilingAutopilot(filing: records, asking: records.asking!, askedFile: nil)
        let money = records.asking!.money
        // Nothing is asked, of the model or of the Keychain, however long the new files wait; the page says why.
        #expect(await autopilot.check(now: home.start) == nil)
        #expect(await autopilot.check(now: home.start + 40 * minute) == nil)
        #expect(model.asked.isEmpty && keychain.askedAloud == 0)
        #expect(money.note == FilingAutopilot.waitingForTheKey)
        #expect(money.note == "Automatic suggestions are waiting: press Suggest Places once to let Explorer read its key.")
        // The person pressed Suggest Places and let Explorer in: from then on the key is had quietly, the note
        // goes, and what gathered is asked about.
        keychain.givenQuietly = "sk-test"
        #expect(await autopilot.check(now: home.start + 41 * minute) == nil)
        #expect(money.note == nil)
        let run = try #require(await autopilot.check(now: home.start + 52 * minute))
        #expect(model.asked.count == 1 && run.automatic == true && keychain.askedAloud == 0)

        // With no key kept at all there is nothing to wait for and nothing to say.
        var none = FilingSetup.inMemory(key: nil, automatic: true)
        none.secret = { _ in keychain.askAloud() }
        var others = FilingRecords.inMemory()
        others.asking = FilingAsking(home: home.url, reading: .bytes, runs: FilingRunStore(), setup: none, model: { _ in model })
        let idle = FilingAutopilot(filing: others, asking: others.asking!, askedFile: nil)
        #expect(await idle.check(now: home.start + 60 * minute) == nil)
        #expect(others.asking!.money.note == nil && keychain.askedAloud == 0)
    }

    @Test func aFailurePausesTheAskingForHalfAnHour() async throws {
        let home = try Home()
        let (autopilot, model, _) = setUp(home)
        model.fails = true
        #expect(await autopilot.check(now: home.start) == nil)
        let run = try #require(await autopilot.check(now: home.start + 10 * minute))
        #expect(run.failedCalls == 1)
        #expect(autopilot.lastFailure?.contains("401") == true)
        #expect(await autopilot.check(now: home.start + 11 * minute) == nil)
        #expect(model.asked.count == 1)
        // After the pause, what the failed request asked about is asked about again.
        model.fails = false
        _ = await autopilot.check(now: home.start + 41 * minute)
        #expect(model.asked.count == 2)
        #expect(autopilot.lastFailure == nil)
    }

    @Test func aRunOnThePageAndOneInTheBackgroundNeverAskAtOnce() async throws {
        let home = try Home()
        let (autopilot, model, records) = setUp(home)
        #expect(await autopilot.check(now: home.start) == nil)
        #expect(records.asking!.gate.take())
        #expect(await autopilot.check(now: home.start + 10 * minute) == nil)
        records.asking!.gate.release()
        #expect(await autopilot.check(now: home.start + 11 * minute) != nil)
        #expect(model.asked.count == 1)
    }

    /// Answers the first request as `Model` does. Every later one waits as a connection does, until its task is
    /// cancelled; `deaf`, every request waits, whatever happens to its task, until the test lets it go (`letGo`).
    nonisolated final class SlowModel: FilingModel, @unchecked Sendable {
        let name = "stand-in"
        let price: (input: Double, cached: Double, output: Double)? = nil
        let deaf: Bool
        // The lock guards the requests and, for a deaf model, what waits to be let go.
        private let lock = NSLock()
        private var requests: [String] = []
        private var held: [CheckedContinuation<Void, Never>] = []
        private var open = false
        init(deaf: Bool = false) { self.deaf = deaf }

        /// Lets a deaf model's requests go on: those waiting, and any to come.
        func letGo() {
            lock.lock()
            open = true
            let waiting = held
            held = []
            lock.unlock()
            waiting.forEach { $0.resume() }
        }

        /// True when the request may go on at once; otherwise it is kept until `letGo`.
        private func keep(_ continuation: CheckedContinuation<Void, Never>) -> Bool {
            lock.lock(); defer { lock.unlock() }
            if !open { held.append(continuation) }
            return open
        }

        var asked: [String] {
            lock.lock(); defer { lock.unlock() }
            return requests
        }

        private func note(_ request: String) -> Int {
            lock.lock(); defer { lock.unlock() }
            requests.append(request)
            return requests.count
        }

        func answer(_ request: String, schema: Data) async throws -> FilingReply {
            let count = note(request)
            if deaf {
                // No fixed time, and no ear for its task being cancelled: it goes on when the test says so.
                await withCheckedContinuation { continuation in
                    if keep(continuation) { continuation.resume() }
                }
            } else if count > 1 {
                try await Task.sleep(for: .seconds(60))
            }
            let files = Model.files(in: request).map { ["file": $0, "action": "leave", "to": "", "reason": "unclear"] }
            return FilingReply(text: String(decoding: try JSONSerialization.data(withJSONObject: ["files": files]), as: UTF8.self), model: name)
        }
    }

    /// A home with more loose files than one request holds, a model that answers only the first request, and
    /// where the runs are kept.
    private func slowHome(_ model: SlowModel) throws -> (Home, FilingRecords, FilingAsking, URL) {
        let home = try Home()
        // Plain files only: one suggestion for each that is answered for.
        try FileManager.default.removeItem(at: home.url.appendingPathComponent("Downloads/Trip photos"))
        for number in 1...FilingAssistant.batchSize { try home.make("Downloads/Scan \(number).pdf", "scan", age: 600) }
        let runs = home.url.appendingPathComponent("Library/Runs")
        var records = FilingRecords.inMemory()
        records.asking = FilingAsking(home: home.url, reading: .bytes, runs: FilingRunStore(folder: runs), setup: .inMemory(key: "sk-test", automatic: true),
                                      model: { _ in model })
        return (home, records, try #require(records.asking), runs)
    }

    /// Waits for what the page or the run does on its own time. The limit is only there so that a wait for
    /// something that never comes ends: beside the other tests, with every core taken, a reading of the records
    /// that takes a moment alone has taken more than five seconds.
    private func until(_ condition: () -> Bool) async -> Bool {
        let end = Date().addingTimeInterval(60)
        while !condition() && Date() < end { try? await Task.sleep(for: .milliseconds(10)) }
        return condition()
    }

    private func kept(in runs: URL) -> Int { ((try? FileManager.default.contentsOfDirectory(atPath: runs.path)) ?? []).count }

    @Test func aRunUnderWayIsStoppedAndKeptWhenExplorerQuits() async throws {
        let model = SlowModel()
        let (home, records, asking, runs) = try slowHome(model)
        defer { withExtendedLifetime(home) {} }
        #expect(!FilingQuit.isNeeded(asking))
        let service = try #require(asking.setup.service())
        let started = asking.runner.start(filing: records, asking: asking, service: service) { _, _, _ in true }
        #expect(started)
        // The first request is answered; the second is being waited for when Explorer quits.
        #expect(await until { model.asked.count == 2 })
        #expect(FilingQuit.isNeeded(asking))
        let clock = Date()
        await FilingQuit.keepRuns(asking: asking, autopilot: nil)
        // The request being waited for is given up, and what the first was answered is kept: its suggestions,
        // the record of the run, and no run left holding the gate. That is what this is about; the clock is held
        // only to less than the minute that request would have taken (beside other tests, "at once" can be
        // seconds).
        #expect(Date().timeIntervalSince(clock) < 30)
        #expect(!FilingQuit.isNeeded(asking) && !asking.runner.isRunning)
        let answered = Model.files(in: model.asked[0]).count
        #expect(answered == FilingAssistant.batchSize)
        #expect(await records.proposals.pending().count == answered)
        #expect(kept(in: runs) == 1)
    }

    @Test func suggestionsShowOnThePageWhileTheRestIsStillAskedAbout() async throws {
        let model = SlowModel()
        let (home, records, asking, _) = try slowHome(model)
        defer { withExtendedLifetime(home) {} }
        let world = TestWorld()
        world.services.useFiling(records)
        let page = FilingViewController(services: world.services)
        page.loadViewIfNeeded()
        page.show(.filing, selecting: [])
        await page.loading?.value
        #expect(page.proposals.isEmpty)
        page.startSuggesting()
        // The first request is answered and the second is being waited for: what the first brought is kept and is
        // on the page, to be looked at and filed, while the run goes on.
        #expect(await until { model.asked.count == 2 })
        let answered = Model.files(in: model.asked[0]).count
        #expect(await records.proposals.pending().count == answered)
        #expect(await until { page.proposals.count == answered })
        #expect(asking.runner.isRunning && !page.progressBar.isHidden && !page.stopButton.isHidden)
        // What is selected stays selected when more arrives and the rows are laid out again: here the one row,
        // the group of what is left where it is, which a new group pushes down.
        #expect(page.reviewRows.count == 1)
        let group = page.reviewRows[0]
        page.reviewTable.selectRowIndexes([0], byExtendingSelection: false)
        let more = Proposal(by: "m", item: home.url.appendingPathComponent("Documents/Bills/Gas.pdf"), action: .move,
                            to: home.url.appendingPathComponent("Documents/Misc"), reason: "")
        await records.proposals.add([more])
        NotificationCenter.default.post(name: FilingAutopilot.proposalsChanged, object: records.proposals)
        #expect(await until { page.proposals.count == answered + 1 })
        #expect(page.reviewRows.count == 3 && page.reviewTable.selectedRowIndexes == [2] && FilingViewController.isSameRow(page.reviewRows[2], group))
        // Stopped: nothing of it is lost or added twice, and the page says what the run came to.
        page.stopSuggesting(nil)
        await page.suggesting?.value
        #expect(!asking.runner.isRunning && page.proposals.count == answered + 1)
        #expect(await records.proposals.all().count == answered + 1)
        let said = page.bannerLabel.stringValue
        #expect(said.hasPrefix("Suggested places for 0 of ") && said.contains(" files; \(answered) best left where they are. "))
        #expect(said.hasSuffix(" · stopped after \(answered) files"))
    }

    /// A model behind a key that takes no request for more than 50 items, as when a large request holds more
    /// tokens than the key is allowed in a minute. What it takes it answers as `Model` does.
    nonisolated final class NarrowModel: FilingModel, @unchecked Sendable {
        let name = "gpt-6.2-sol"
        let price: (input: Double, cached: Double, output: Double)? = (2.0, 0.1, 10.0)
        // The lock guards the sizes.
        private let lock = NSLock()
        private var sizes: [Int] = []

        /// How many items each request asked about.
        var asked: [Int] {
            lock.lock(); defer { lock.unlock() }
            return sizes
        }

        private func note(_ size: Int) {
            lock.lock(); defer { lock.unlock() }
            sizes.append(size)
        }

        func answer(_ request: String, schema: Data) async throws -> FilingReply {
            let names = Model.files(in: request)
            note(names.count)
            if names.count > 50 { throw OpenAIFiling.Failure.refused(status: 429, detail: "Request too large for gpt-6.2-sol on tokens per min") }
            let files = names.map { ["file": $0, "action": "leave", "to": "", "reason": "unclear"] }
            return FilingReply(text: String(decoding: try JSONSerialization.data(withJSONObject: ["files": files]), as: UTF8.self), model: name,
                               inputTokens: 10_000, outputTokens: 1_000)
        }
    }

    @Test func aLargeRequestTheKeyWillNotTakeCostsTheRunNothing() async throws {
        let home = try Home()
        try FileManager.default.removeItem(at: home.url.appendingPathComponent("Downloads/Trip photos"))
        for number in 1...80 { try home.make("Downloads/Scan \(number).pdf", "scan", age: 600) }
        let model = NarrowModel()
        var records = FilingRecords.inMemory()
        records.asking = FilingAsking(home: home.url, reading: .bytes, runs: FilingRunStore(), setup: .inMemory(key: "sk-test", automatic: true),
                                      model: { _ in model })
        let asking = try #require(records.asking)

        // Started on the page: the one large request is refused, the same files are asked about 40 at a time, and
        // the page has every suggestion and no word of files that were not asked.
        let world = TestWorld()
        world.services.useFiling(records)
        let page = FilingViewController(services: world.services)
        page.loadViewIfNeeded()
        page.show(.filing, selecting: [])
        await page.loading?.value
        page.startSuggesting()
        await page.suggesting?.value
        let all = try #require(model.asked.first)
        #expect(all > 80 && model.asked == [all, 40, 40, all - 80])
        #expect(page.proposals.count == all)
        let said = page.bannerLabel.stringValue
        #expect(said.hasPrefix("Suggested places for 0 of \(all) files; \(all) best left where they are.") && !said.contains("not asked"))
        // What it cost is what the three answered requests cost: the refused one cost nothing.
        #expect(abs(asking.money.spent() - 3 * (10_000 * 2.0 + 1_000 * 10.0) / 1_000_000) < 0.0001)

        // Started by Explorer itself: nothing was left unasked, so that is no failure to pause for.
        let other = try Home()
        try FileManager.default.removeItem(at: other.url.appendingPathComponent("Downloads/Trip photos"))
        for number in 1...80 { try other.make("Downloads/Scan \(number).pdf", "scan", age: 600) }
        let narrow = NarrowModel()
        var own = FilingRecords.inMemory()
        own.asking = FilingAsking(home: other.url, reading: .bytes, runs: FilingRunStore(), setup: .inMemory(key: "sk-test", automatic: true),
                                  model: { _ in narrow })
        let autopilot = FilingAutopilot(filing: own, asking: try #require(own.asking), askedFile: nil)
        #expect(await autopilot.check(now: other.start) == nil)
        let run = try #require(await autopilot.check(now: other.start + 10 * minute))
        #expect(run.fellBackFrom == narrow.asked.first && run.failedCalls == 1 && run.filesNotAsked.isEmpty && autopilot.lastFailure == nil)
        #expect(await own.proposals.pending().count == run.proposals.count && run.proposals.count > 80)
        try other.make("Downloads/late.pdf", "arrived later", age: -12 * minute)
        _ = await autopilot.check(now: other.start + 13 * minute)
        #expect(await autopilot.check(now: other.start + 24 * minute) != nil)
    }

    @Test func aLookExplorerTookByItselfIsStoppedAndKeptWhenExplorerQuits() async throws {
        let model = SlowModel()
        let (home, records, asking, runs) = try slowHome(model)
        let autopilot = FilingAutopilot(filing: records, asking: asking)
        #expect(await autopilot.check(now: home.start) == nil)
        let look = Task { await autopilot.check(now: home.start + 10 * minute) }
        #expect(await until { model.asked.count == 2 })
        #expect(FilingQuit.isNeeded(asking))
        await FilingQuit.keepRuns(asking: asking, autopilot: autopilot)
        // Kept before the quitting goes on, not some time after.
        #expect(!FilingQuit.isNeeded(asking))
        let answered = Model.files(in: model.asked[0]).count
        #expect(answered == FilingAssistant.batchSize)
        #expect(await records.proposals.pending().count == answered)
        #expect(kept(in: runs) == 1)
        let run = try #require(await look.value)
        #expect(run.stopped && run.automatic == true)
    }

    @Test func quittingDoesNotWaitLongForARunThatWillNotStop() async throws {
        let model = SlowModel(deaf: true)
        // Whatever becomes of the test, no request is left waiting.
        defer { model.letGo() }
        let (home, records, asking, _) = try slowHome(model)
        defer { withExtendedLifetime(home) {} }
        let service = try #require(asking.setup.service())
        let started = asking.runner.start(filing: records, asking: asking, service: service) { _, _, _ in true }
        #expect(started)
        #expect(await until { model.asked.count == 1 })
        let clock = Date()
        await FilingQuit.keepRuns(asking: asking, autopilot: nil, patience: .milliseconds(200))
        // It is back while the run still holds the gate: that alone shows it did not wait for the run, whose
        // request ends only when this test lets it. (The clock is held to nothing tighter: with other tests
        // running beside this one, a fifth of a second can take many times that.)
        #expect(FilingQuit.isNeeded(asking) && asking.runner.isRunning)
        #expect(Date().timeIntervalSince(clock) < 30)
        // Left alone, the run ends after the request it could not give up, and is kept as any other.
        model.letGo()
        await asking.runner.finishing?.value
        #expect(!FilingQuit.isNeeded(asking) && !asking.runner.isRunning)
    }

    @Test func whatWasAskedAboutIsRememberedAcrossRestarts() async throws {
        let home = try Home()
        let file = home.url.appendingPathComponent("Library/Filing Asked.json")
        let model = Model()
        let (first, _, _) = setUp(home, askedFile: file, model: model)
        _ = await first.check(now: home.start)
        _ = await first.check(now: home.start + 10 * minute)
        #expect(model.asked.count == 1 && FileManager.default.fileExists(atPath: file.path))
        // Explorer starts again (new records in this test, so only the file remembers): nothing is asked twice.
        let (second, _, _) = setUp(home, askedFile: file, model: model)
        #expect(second.asked.count == 4)
        _ = await second.check(now: home.start + 12 * minute)
        _ = await second.check(now: home.start + 30 * minute)
        #expect(model.asked.count == 1)
        // Without the file it would be.
        let (forgetful, _, _) = setUp(home, model: model)
        _ = await forgetful.check(now: home.start + 12 * minute)
        _ = await forgetful.check(now: home.start + 30 * minute)
        #expect(model.asked.count == 2)
    }

    @Test func theMonthsLimitStopsWhatExplorerAsksByItself() async throws {
        let home = try Home()
        // The stand-in has no listed price: what it is asked about counts at the usual price for an item, a cent
        // for the three files and the folder with one file in it. The limit takes that one run.
        let one = 5 * FilingMoney.usual(for: "stand-in")
        let (autopilot, model, records) = setUp(home, limit: one)
        let money = records.asking!.money
        _ = await autopilot.check(now: home.start)
        _ = await autopilot.check(now: home.start + 10 * minute)
        #expect(model.asked.count == 1)
        #expect(abs(one - 0.01) < 0.000001)
        #expect(abs(money.spent(inMonthOf: home.start + 10 * minute, automaticOnly: true) - one) < 0.0001 && money.note == nil)
        // The limit is reached: the next new file is noticed and not asked about, and the page is told why.
        try home.make("Downloads/late.pdf", "arrived later", age: -12 * minute)
        _ = await autopilot.check(now: home.start + 13 * minute)
        #expect(await autopilot.check(now: home.start + 24 * minute) == nil)
        #expect(model.asked.count == 1)
        #expect(money.note == "Automatic suggestions are paused: this month’s limit of $0.01 is reached.")
        // A higher limit lets it go on.
        money.limit = 1
        _ = await autopilot.check(now: home.start + 25 * minute)
        #expect(model.asked.count == 2 && money.note == nil)
    }

    @Test func whatARunTheUserStartedCostCountsTowardTheSameLimit() async throws {
        let home = try Home()
        let (autopilot, model, records) = setUp(home, limit: 0.001)
        let money = records.asking!.money
        // A run the user started, written down as a press writes it.
        let run = await FilingAssistant.run(survey: HomeSurvey.make(home: home.url, reading: .bytes), model: model)
        money.record(run, automatic: false, at: home.start)
        #expect(money.spent(inMonthOf: home.start) >= 0.001 && money.spent(inMonthOf: home.start, automaticOnly: true) == 0)
        // One limit for every run: Explorer asks nothing by itself this month, and the page says why.
        _ = await autopilot.check(now: home.start)
        #expect(await autopilot.check(now: home.start + 10 * minute) == nil)
        #expect(model.asked.count == 1)
        #expect(money.note == "Automatic suggestions are paused: this month’s limit of \(FilingMoney.said(0.001)) is reached.")
    }

    /// What was left for the user because the month had too little left is looked at again in the next month,
    /// when it fits. (It waited until something else changed: what is left to spend was not what was compared.)
    /// The page is told which bound held it back, and a pause at the limit ends with the month.
    @Test func whatTheMonthHadNoRoomForIsAskedAboutInTheNext() async throws {
        let home = try Home()
        let (autopilot, model, records) = setUp(home, limit: 1)
        let money = records.asking!.money
        // A run the user started this month, and a limit that leaves a tenth of a cent after it: less than
        // asking about any one item costs.
        let run = await FilingAssistant.run(survey: HomeSurvey.make(home: home.url, reading: .bytes), model: model)
        money.record(run, automatic: false, at: home.start)
        let spent = money.spent(inMonthOf: home.start)
        #expect(model.asked.count == 1 && spent >= 0.002)
        money.limit = spent + 0.001
        _ = await autopilot.check(now: home.start)
        #expect(await autopilot.check(now: home.start + 10 * minute) == nil)
        #expect(model.asked.count == 1)
        #expect(money.note?.contains(", more than is left of this month’s limit. Suggest Places asks about ") == true, "\(money.note ?? "no note")")
        // Nothing has changed a minute later, and nothing is counted again.
        #expect(await autopilot.check(now: home.start + 11 * minute) == nil && model.asked.count == 1)
        // The next month: nothing is spent yet, and what waited fits.
        let later = home.start + 40 * 24 * 60 * minute
        _ = await autopilot.check(now: later)
        _ = await autopilot.check(now: later + 10 * minute)
        #expect(model.asked.count == 2 && money.note == nil, "\(money.note ?? "no note")")

        // A pause at the limit ends with the month too, also when nothing is waiting any more.
        let quiet = try Home()
        let (second, other, more) = setUp(quiet, limit: 1)
        let purse = more.asking!.money
        purse.record(await FilingAssistant.run(survey: HomeSurvey.make(home: quiet.url, reading: .bytes), model: other), automatic: false, at: quiet.start)
        purse.limit = purse.spent(inMonthOf: quiet.start)
        _ = await second.check(now: quiet.start)
        _ = await second.check(now: quiet.start + 10 * minute)
        #expect(purse.note?.hasPrefix("Automatic suggestions are paused: ") == true, "\(purse.note ?? "no note")")
        // The user files everything by hand in the meantime.
        for folder in ["Downloads", "Desktop"] {
            for name in (try? FileManager.default.contentsOfDirectory(atPath: quiet.url.appendingPathComponent(folder).path)) ?? [] {
                try FileManager.default.removeItem(at: quiet.url.appendingPathComponent(folder + "/" + name))
            }
        }
        _ = await second.check(now: quiet.start + 40 * 24 * 60 * minute)
        #expect(purse.note == nil, "\(purse.note ?? "no note")")
        #expect(other.asked.count == 1)
    }

    @Test func aFolderThatWouldCostTooMuchIsLeftForTheUserAndTheRestAskedAbout() async throws {
        let home = try Home()
        // 600 files in one folder: about $1.20 at what an item usually costs, more than the dollar Explorer spends
        // on one run by itself.
        let big = home.url.appendingPathComponent("Downloads/Camera roll")
        try FileManager.default.createDirectory(at: big, withIntermediateDirectories: true)
        for number in 0..<600 { try home.make("Downloads/Camera roll/IMG_\(number).jpg", "p", age: 900) }
        try FileManager.default.setAttributes([.modificationDate: home.start.addingTimeInterval(-900)], ofItemAtPath: big.path)
        let (autopilot, model, records) = setUp(home)
        // Folders this large are listed item by item here (above `HomeSurvey.mostListed` they cost one item).
        autopilot.mostListed = HomeSurvey.mostInside
        _ = await autopilot.check(now: home.start)
        let run = try #require(await autopilot.check(now: home.start + 10 * minute))
        // Everything else was asked about; the large folder waits, and the page says so.
        #expect(model.asked.count == 1 && !model.asked[0].contains("Camera roll") && model.asked[0].contains("Downloads/Water.pdf"))
        #expect(run.proposals.count == 4)
        #expect(records.asking!.money.note == "A new folder is waiting: looking at it costs about $1.20, more than Explorer spends by itself. Suggest Places asks about it.")
        // It is not counted again every minute, and never asked about by itself.
        #expect(await autopilot.check(now: home.start + 11 * minute) == nil)
        #expect(await autopilot.check(now: home.start + 45 * minute) == nil)
        #expect(model.asked.count == 1)
    }

    /// A folder of `count` pictures in Downloads, last changed a quarter of an hour before the home's start.
    private func album(_ name: String, of count: Int, in home: Home) throws {
        let folder = home.url.appendingPathComponent("Downloads/" + name)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for number in 0..<count { try home.make("Downloads/\(name)/IMG_\(number).jpg", "p", age: 900) }
        try FileManager.default.setAttributes([.modificationDate: home.start.addingTimeInterval(-900)], ofItemAtPath: folder.path)
    }

    /// Two new folders that each cost less than Explorer spends on one run by itself, and more together: one is
    /// asked about, the other at the next look, and nothing is said to be waiting. (The second was left for the
    /// user with a note that it costs more than Explorer spends by itself, and was never looked at again.)
    @Test func whatFitsByItselfButNotBesideTheRestIsAskedAboutAtTheNextLook() async throws {
        let home = try Home()
        // 300 files each: about $0.60 at what an item usually costs.
        try album("Album one", of: 300, in: home)
        try album("Album two", of: 300, in: home)
        let (autopilot, model, records) = setUp(home)
        // Folders this large are listed item by item here (above `HomeSurvey.mostListed` they cost one item).
        autopilot.mostListed = HomeSurvey.mostInside
        _ = await autopilot.check(now: home.start)
        _ = try #require(await autopilot.check(now: home.start + 10 * minute))
        let first = model.asked.joined()
        #expect(first.contains("Album one") && !first.contains("Album two"))
        #expect(records.asking!.money.note == nil, "\(records.asking!.money.note ?? "")")
        let before = model.asked.count
        _ = try #require(await autopilot.check(now: home.start + 11 * minute))
        #expect(model.asked[before...].joined().contains("Album two"))
        #expect(records.asking!.money.note == nil, "\(records.asking!.money.note ?? "")")
    }

    /// The note about a folder left for the user is taken away when the limit is changed, and said again at the
    /// next look while the folder still waits, though what one run may cost is the same under the new limit.
    /// Likewise after a pause at the limit: the pause's note took its place, and when the pause ends the folder
    /// still waits.
    @Test func theNoteAboutAWaitingFolderComesBackAfterTheLimitChangedAndAfterAPause() async throws {
        let home = try Home()
        try album("Camera roll", of: 600, in: home)
        let (autopilot, _, records) = setUp(home, limit: 10)
        // Folders this large are listed item by item here (above `HomeSurvey.mostListed` they cost one item).
        autopilot.mostListed = HomeSurvey.mostInside
        let money = records.asking!.money
        _ = await autopilot.check(now: home.start)
        _ = await autopilot.check(now: home.start + 10 * minute)
        let note = try #require(money.note)
        #expect(note.hasPrefix("A new folder is waiting: ") && note.contains("more than Explorer spends by itself"))
        // As the sheet does it: another limit, and the note goes.
        money.limit = 20
        money.note = nil
        #expect(await autopilot.check(now: home.start + 11 * minute) == nil)
        #expect(money.note == note)
        // With nothing changed it is not said (or counted) again at every look.
        money.note = nil
        #expect(await autopilot.check(now: home.start + 12 * minute) == nil && money.note == nil)
        money.note = note

        // The limit is reached: the pause is said in the note's place.
        money.limit = money.spent(inMonthOf: home.start)
        _ = await autopilot.check(now: home.start + 13 * minute)
        #expect(money.note?.hasPrefix("Automatic suggestions are paused: ") == true, "\(money.note ?? "no note")")
        // The next month, under the limit it had: the pause is over, and the folder still waits.
        money.limit = 20
        _ = await autopilot.check(now: home.start + 40 * 24 * 60 * minute)
        _ = await autopilot.check(now: home.start + 40 * 24 * 60 * minute + 10 * minute)
        #expect(money.note == note, "\(money.note ?? "no note")")
    }

    @Test func aFileDroppedOnThePageIsAskedAboutWhereverItIs() async throws {
        let home = try Home()
        let (_, model, records) = setUp(home, automatic: false)
        let dropped = try home.make("Documents/Misc/Electricity.pdf", "electricity bill", age: 5)
        let world = TestWorld()
        world.services.useFiling(records)
        let page = FilingViewController(services: world.services)
        page.loadViewIfNeeded()
        page.suggest(for: [dropped])
        await page.suggesting?.value
        #expect(model.asked.count == 1)
        #expect(Model.files(in: model.asked[0]) == ["Documents/Misc/Electricity.pdf"])
        #expect(page.proposals.map(\.itemURL.lastPathComponent) == ["Electricity.pdf"])
        #expect(page.bannerLabel.stringValue.hasPrefix("Suggested places for 0 of 1 file; 1 best left where it is."))
        // What a run the user started cost is written down too, apart from what Explorer spends by itself.
        #expect(abs(records.asking!.money.spent() - 0.002) < 0.0001 && records.asking!.money.spent(automaticOnly: true) == 0)

        // A folder is asked about with everything in it.
        page.suggest(for: [home.url.appendingPathComponent("Documents/Misc")])
        await page.suggesting?.value
        #expect(model.asked.count == 2)
        #expect(model.asked[1].contains(FilingPrompt.formatFolders))
        #expect(Model.files(in: model.asked[1]) == ["Documents/Misc/", "Documents/Misc/Electricity.pdf"])
        #expect(model.asked[1].contains("; a folder holding 1 file\nDocuments/Misc/Electricity.pdf\n"))
        #expect(page.bannerLabel.stringValue.hasPrefix("Suggested places for 0 of 1 item; 1 best left where it is."))
    }
}
