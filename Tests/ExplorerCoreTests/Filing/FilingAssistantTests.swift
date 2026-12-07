import Foundation
import Testing
@testable import ExplorerCore

/// The filing assistant on a made-up home in a scratch folder, with a stand-in model: what it is shown, and
/// what of its answers becomes proposals.
@Suite struct FilingAssistantTests {
    /// A small home: two clients' folders, a bills folder, and loose files in Downloads and on the Desktop.
    final class Home {
        let root: URL
        let home: URL
        /// When everything lying loose was last changed, unless a test says otherwise.
        let day = Date(timeIntervalSince1970: 1_790_000_000)
        init() throws {
            root = FileManager.default.temporaryDirectory.appendingPathComponent("filing-assistant-\(UUID().uuidString)", isDirectory: true)
            home = root.appendingPathComponent("alex", isDirectory: true)
            let day = day
            func make(_ path: String, _ text: String?, data: Data? = nil, age: Double = 0) throws {
                let url = home.appendingPathComponent(path)
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try (data ?? Data((text ?? "").utf8)).write(to: url)
                try FileManager.default.setAttributes([.modificationDate: day.addingTimeInterval(age)], ofItemAtPath: url.path)
            }
            try make("Clients/Birch Dental/Invoices/Invoice 101 Birch Dental.pdf", "Invoice 101 for Birch Dental, logo work", age: -300)
            try make("Clients/Birch Dental/Invoices/Invoice 102 Birch Dental.pdf", "Invoice 102 for Birch Dental, signage", age: -200)
            try make("Clients/Willow Press/Projects/mural/brief.pdf", "Willow Press mural brief", age: -100)
            try make("Home/Bills/Water bill 2026-09.pdf", "Water bill for September", age: -50)
            try make("Library/Caches/thing.txt", "not filing")
            try make(".hidden/secret.txt", "hidden")
            try make("Downloads/Invoice 103 Birch Dental.pdf", "Invoice 103 for Birch Dental, brochure")
            try make("Downloads/Water bill 2026-10.pdf", "Water bill for October")
            try make("Downloads/Water bill 2026-09 (1).pdf", "Water bill for September")
            try make("Downloads/empty.txt", "")
            try make("Downloads/scan0042.pdf", nil, data: Data([0, 1, 2, 3]))
            try make("Desktop/notes.txt", "  some\n\n  jottings  ")
            try make("Downloads/Subfolder/inside.txt", "a folder among the loose files")
            try sameDay()
        }
        deinit { try? FileManager.default.removeItem(at: root) }

        /// Gives everything lying loose, folders too, the one day: nothing is newer than anything else, and a run
        /// asks in the order by name. (What is made by a test lies there as of now, each a moment newer than the
        /// one before. A test about the order by date sets its dates after this.)
        func sameDay() throws {
            for inbox in ["Downloads", "Desktop"] {
                let folder = home.appendingPathComponent(inbox, isDirectory: true)
                guard let walk = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: nil) else { continue }
                for case let url as URL in walk {
                    try FileManager.default.setAttributes([.modificationDate: day], ofItemAtPath: url.path)
                }
            }
        }

        /// Says when something lying loose was last changed: so many seconds after the day everything else has.
        func change(_ path: String, after seconds: TimeInterval) throws {
            try FileManager.default.setAttributes([.modificationDate: day.addingTimeInterval(seconds)], ofItemAtPath: home.appendingPathComponent(path).path)
        }

        func survey() -> HomeSurvey { HomeSurvey.make(home: home, reading: .bytes) }
    }

    /// A model that answers from a list, one reply per request, and keeps what it was asked.
    final class StandIn: FilingModel, @unchecked Sendable {
        let name: String
        let price: (input: Double, cached: Double, output: Double)? = (2.0, 0.1, 10.0)
        var replies: [[[String: String]]]
        /// Replies given as their text, used before `replies` (for a reply that is no whole JSON).
        var texts: [String] = []
        var asked: [String] = []
        let pause: Duration
        init(_ replies: [[[String: String]]], pause: Duration = .zero, name: String = "stand-in") {
            self.replies = replies
            self.pause = pause
            self.name = name
        }

        func answer(_ request: String, schema: Data) async throws -> FilingReply {
            asked.append(request)
            if pause > .zero { try await Task.sleep(for: pause) }
            if !texts.isEmpty { return FilingReply(text: texts.removeFirst(), model: name) }
            let files = replies.isEmpty ? [] : replies.removeFirst()
            return FilingReply(text: Self.text(of: files), model: name, inputTokens: 1_000_000, cachedTokens: 0, outputTokens: 100_000)
        }

        static func text(of files: [[String: String]]) -> String {
            // One item after another, each with its keys in the order the schema gives them.
            let items = files.map { file in
                "{" + ["file", "action", "to", "reason"].map { key in
                    let value = String(decoding: (try? JSONSerialization.data(withJSONObject: file[key] ?? "", options: .fragmentsAllowed)) ?? Data(), as: UTF8.self)
                    return "\"\(key)\":\(value)"
                }.joined(separator: ",") + "}"
            }
            return "{\"files\":[" + items.joined(separator: ",") + "]}"
        }
    }

    /// A model that writes its answer piece by piece, as the app's askers do for the model that writes from the
    /// first second: one item of the reply a piece. `hangAfter`: after that many pieces it writes no more.
    final class Writer: FilingModel, @unchecked Sendable {
        let name = "openai/gpt-6.2-sol"
        let price: (input: Double, cached: Double, output: Double)? = (2.0, 0.1, 10.0)
        let files: [[String: String]]
        let hangAfter: Int?
        private let lock = NSLock()
        private var requests = 0
        init(_ files: [[String: String]], hangAfter: Int? = nil) {
            self.files = files
            self.hangAfter = hangAfter
        }

        var asked: Int {
            lock.lock(); defer { lock.unlock() }
            return requests
        }

        var pieces: [String] {
            ["{\"files\":["] + files.enumerated().map { index, file in
                let whole = StandIn.text(of: [file])
                return (index == 0 ? "" : ",") + String(whole.dropFirst("{\"files\":[".count).dropLast(2))
            } + ["]}"]
        }

        func answer(_ request: String, schema: Data) async throws -> FilingReply {
            lock.withLock { requests += 1 }
            return FilingReply(text: pieces.joined(), model: name, inputTokens: 1_000, outputTokens: 100)
        }

        func answering(_ request: String, schema: Data) -> AsyncThrowingStream<FilingPiece, Error> {
            lock.withLock { requests += 1 }
            let pieces = pieces, hangAfter = hangAfter, name = name
            return AsyncThrowingStream { continuation in
                let task = Task {
                    for (index, piece) in pieces.enumerated() {
                        if let hangAfter, index >= hangAfter {
                            try? await Task.sleep(for: .seconds(60))
                            continuation.finish()
                            return
                        }
                        continuation.yield(.text(piece))
                        try? await Task.sleep(for: .milliseconds(20))
                    }
                    continuation.yield(.reply(FilingReply(text: pieces.joined(), model: name, inputTokens: 1_000, outputTokens: 100)))
                    continuation.finish()
                }
                continuation.onTermination = { _ in task.cancel() }
            }
        }
    }

    /// What a run told while it was under way, in order.
    final class Kept<Value: Sendable>: @unchecked Sendable {
        private let lock = NSLock()
        private var kept: [Value] = []
        func add(_ value: Value) {
            lock.lock(); kept.append(value); lock.unlock()
        }

        var all: [Value] {
            lock.lock(); defer { lock.unlock() }
            return kept
        }
    }

    typealias Given = Kept<FilingDelivery>

    static func answer(_ file: String, _ action: String, _ to: String = "", _ reason: String = "why") -> [String: String] {
        ["file": file, "action": action, "to": to, "reason": reason]
    }

    @Test func wordsAreTheLabsWords() {
        #expect(FolderShortlist.words("Invoice 18946 Fallow-Outfitters.pdf, the NEW one") == ["invoice", "18946", "fallow", "outfitters", "one"])
        #expect(FolderShortlist.words("Ünïcode café ab") == ["code", "caf"])
    }

    @Test func theSurveyReadsKeptFoldersAndLooseFilesOnly() throws {
        let home = try Home()
        let survey = home.survey()
        #expect(survey.order == ["Clients", "Clients/Birch Dental", "Clients/Birch Dental/Invoices", "Clients/Willow Press",
                                 "Clients/Willow Press/Projects", "Clients/Willow Press/Projects/mural", "Home", "Home/Bills"])
        // The single files: Desktop before Downloads, then in order of name without regard to case.
        #expect(survey.loose.map(\.path) == ["Downloads/empty.txt", "Downloads/Invoice 103 Birch Dental.pdf", "Desktop/notes.txt",
                                            "Downloads/scan0042.pdf", "Downloads/Water bill 2026-09 (1).pdf", "Downloads/Water bill 2026-10.pdf"])
        // The folder in Downloads is loose too, with what is in it.
        #expect(survey.looseFolders.map(\.top.path) == ["Downloads/Subfolder"])
        #expect(survey.looseFolders[0].items.map(\.path) == ["Downloads/Subfolder/inside.txt"])
        #expect(survey.looseFolders[0].top.files == 1 && survey.looseFolders[0].items[0].inside == "Downloads/Subfolder")
        let byName = Dictionary(uniqueKeysWithValues: survey.loose.map { ($0.name, $0) })
        #expect(byName["Water bill 2026-09 (1).pdf"]?.identicalTo == "Home/Bills/Water bill 2026-09.pdf")
        #expect(byName["Water bill 2026-10.pdf"]?.identicalTo == nil)
        #expect(byName["scan0042.pdf"]?.unreadable == true)
        #expect(byName["empty.txt"]?.unreadable == false)
        #expect(byName["notes.txt"]?.text == "some jottings")
    }

    @Test func thePromptLeavesWhereFilesGoToTheModel() throws {
        let home = try Home()
        let survey = home.survey()
        let text = FilingPrompt.text(for: survey.loose, survey: survey, shortlist: FolderShortlist(survey), proposed: ["Clients/Oak Cafe"])
        #expect(text.hasPrefix(FilingPrompt.bare + "\n\n" + FilingPrompt.rules + "\n\n" + FilingPrompt.format + "\n\nTHE TOP OF THE HOME FOLDER"))
        // Only the two rules that hold whatever the files say: the Trash only for copies, never into a repository.
        // Where a file goes, an existing folder, a new one or none, is the model's to decide.
        #expect(FilingPrompt.rules.components(separatedBy: "\n").count == 3)
        #expect(!FilingPrompt.rules.contains("existing folder"))
        #expect(!FilingPrompt.rules.contains("leave it where it is"))
        #expect(FilingPrompt.rules.hasSuffix("\n- Never move a file into a folder marked as a git repository."))
        #expect(text.contains("\nClients/  (no files of its own, 2 folders in it)\n"))
        #expect(text.contains("\nHome/Bills/  (1 file, newest: Water bill 2026-09.pdf)\n"))
        #expect(text.contains("\nClients/Birch Dental/Invoices/  (2 files)\n    Invoice 102 Birch Dental.pdf\n    Invoice 101 Birch Dental.pdf\n"))
        #expect(text.contains("\n\nFOLDERS THAT MAY MATTER FOR THESE FILES (found by a word search; each with its file count, its newest three files "
                              + "and the folders in it)\n"))
        #expect(text.contains("\nNEW FOLDERS ALREADY PROPOSED FOR EARLIER FILES (use one of these when a file belongs in it)\nClients/Oak Cafe\n\nLOOSE FILES\n"))
        #expect(text.contains("\nDownloads/Water bill 2026-09 (1).pdf\n    changed "))
        #expect(text.contains("\n    identical to the filed file Home/Bills/Water bill 2026-09.pdf\n"))
        #expect(text.contains("; empty file\n"))
        #expect(text.contains("; nothing in it could be read (a scan or a picture)\n"))
        #expect(text.hasSuffix("    says: Water bill for October"))
        #expect(!text.contains("Library") && !text.contains("hidden") && !text.contains("Subfolder"))
    }

    @Test func answersBecomeProposalsAfterTheProgramsOwnChecks() async throws {
        let home = try Home()
        let survey = home.survey()
        let model = StandIn([
            [Self.answer("Downloads/empty.txt", "trash", "", "empty"),
             Self.answer("Downloads/Invoice 103 Birch Dental.pdf", "move", "clients/birch dental/invoices/", "invoice"),
             Self.answer("Downloads/notes.txt", "move", "Clients/Oak Cafe/Notes", "a new client")],
            [Self.answer("Downloads/scan0042.pdf", "move", "Downloads/Scans", "scans"),
             Self.answer("Downloads/Water bill 2026-09 (1).pdf", "trash", "", "a copy"),
             Self.answer("Downloads/Water bill 2026-10.pdf", "move", "../Bills", "bill"),
             Self.answer("Downloads/nothing.pdf", "leave", "", "?")],
        ])
        let run = await FilingAssistant.run(survey: survey, model: model, batchSize: 3)
        // Two requests for the six files, one for the folder; it got no answer, so it is asked about once more.
        #expect(model.asked.count == 4)
        #expect(run.secondLook == 1 && model.asked[3].contains("\nDownloads/Subfolder/\n") && !model.asked[3].contains("empty.txt"))
        // The new folder of the first batch is listed for the second.
        #expect(!model.asked[0].contains("NEW FOLDERS ALREADY PROPOSED"))
        #expect(model.asked[1].contains("NEW FOLDERS ALREADY PROPOSED FOR EARLIER FILES (use one of these when a file belongs in it)\nClients/Oak Cafe/Notes\n"))
        let byName = Dictionary(uniqueKeysWithValues: run.proposals.map { ($0.itemURL.lastPathComponent, $0) })
        // The Trash for a file that is no copy is shown flagged, for the user to tick; a kept folder written in
        // another case is that folder.
        #expect(byName["empty.txt"]?.action == .trash && byName["empty.txt"]?.flag == "Not a copy of anything you keep")
        #expect(byName["Water bill 2026-09 (1).pdf"]?.flag == nil)
        #expect(byName["Invoice 103 Birch Dental.pdf"]?.to == home.home.appendingPathComponent("Clients/Birch Dental/Invoices").standardized.path)
        // Desktop/notes.txt was answered as Downloads/notes.txt: the only loose file of that name.
        #expect(byName["notes.txt"]?.to == home.home.appendingPathComponent("Clients/Oak Cafe/Notes").standardized.path)
        #expect(byName["Water bill 2026-09 (1).pdf"]?.action == .trash)
        #expect(byName["scan0042.pdf"] == nil && byName["Water bill 2026-10.pdf"] == nil)
        #expect(run.proposals.allSatisfy { $0.by == "stand-in" && $0.batch == run.id })
        #expect(Set(run.setAside.map(\.why)) == ["Not a folder files can be filed in", "Nothing asked about has that name"])
        #expect(run.setAside.count == 3)
        #expect(run.looseFiles == 7 && run.insideItems == 1 && run.unanswered == [])
        // Four requests of a million tokens in and 100,000 out, at $2 and $10 a million.
        #expect(abs((run.cost ?? 0) - 12.0) < 0.0001)
        #expect(!run.stopped && run.failedCalls == 0)
    }

    @Test func droppedFilesAreLooseWhereverTheyAre() throws {
        let home = try Home()
        let outside = home.root.appendingPathComponent("Elsewhere/Invoice 104 Birch Dental.pdf")
        try FileManager.default.createDirectory(at: outside.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("Invoice 104 for Birch Dental".utf8).write(to: outside)
        let kept = home.home.appendingPathComponent("Home/Bills/Water bill 2026-09.pdf")
        let survey = HomeSurvey.make(home: home.home, extra: [kept, outside, home.home.appendingPathComponent("Home")], reading: .bytes)
        let byPath = Dictionary(uniqueKeysWithValues: survey.loose.map { ($0.path, $0) })
        // Inside the home: its path from the home, and not a copy of itself (its twin in Downloads still is one).
        #expect(byPath["Home/Bills/Water bill 2026-09.pdf"]?.identicalTo == nil)
        #expect(byPath["Downloads/Water bill 2026-09 (1).pdf"]?.identicalTo == "Home/Bills/Water bill 2026-09.pdf")
        // Outside it: its whole path.
        #expect(byPath[outside.standardized.path]?.text == "Invoice 104 for Birch Dental")
        #expect(survey.loose.count == 8)
        #expect(survey.url(of: byPath[outside.standardized.path]!) == outside.standardized)
        // A dropped folder is loose with what is in it, and no copy of itself.
        let dropped = try #require(survey.looseFolders.first { $0.top.path == "Home" })
        #expect(dropped.top.files == 1 && dropped.top.identicalTo == nil)
        #expect(dropped.items.map(\.path) == ["Home/Bills", "Home/Bills/Water bill 2026-09.pdf"])
        #expect(dropped.items[1].identicalTo == nil)
        // What was dropped is loose for this survey, not kept: the folder is not among the kept folders, nor is
        // anything in it, and the request does not show it as a folder that keeps those files.
        #expect(survey.folders["Home"] == nil && survey.folders["Home/Bills"] == nil && !survey.order.contains { $0 == "Home" || $0.hasPrefix("Home/") })
    }

    /// Sound, film, archives, installers and disk images lying loose are never shown to the model, nor named
    /// inside a loose folder; one dropped on the Filing page is asked about all the same.
    @Test func soundFilmArchivesAndInstallersAreLeftOut() throws {
        let home = try Home()
        for path in ["Downloads/Song.mp3", "Downloads/Track 02.FLAC", "Downloads/Clip.mov", "Downloads/Backup.zip", "Downloads/App.dmg",
                     "Downloads/Setup.pkg", "Downloads/Album/01 Intro.m4a", "Downloads/Album/liner notes.txt", "Desktop/talk.mp4"] {
            let url = home.home.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("x".utf8).write(to: url)
        }
        let survey = home.survey()
        let loose = Set(survey.loose.map(\.path))
        #expect(loose.isDisjoint(with: ["Downloads/Song.mp3", "Downloads/Track 02.FLAC", "Downloads/Clip.mov", "Downloads/Backup.zip",
                                        "Downloads/App.dmg", "Downloads/Setup.pkg", "Desktop/talk.mp4"]))
        #expect(loose.contains("Downloads/Invoice 103 Birch Dental.pdf") && loose.contains("Desktop/notes.txt"))
        // A loose folder is still one item, with only what may be shown in it: the song is neither listed nor named.
        let album = try #require(survey.looseFolders.first { $0.top.path == "Downloads/Album" })
        #expect(album.items.map(\.path) == ["Downloads/Album/liner notes.txt"] && album.top.files == 1)
        #expect(!album.top.text.contains("Intro"))
        // A folder holding nothing but songs, at any depth, is not shown at all, not even by its name; one with
        // nothing in it is shown as before.
        for path in ["Downloads/M 2026-12-06/01 Song.mp3", "Downloads/M 2026-12-06/02 Song.m4a", "Downloads/M 2026-12-07/Disc 1/01 Song.flac"] {
            let url = home.home.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("x".utf8).write(to: url)
        }
        try FileManager.default.createDirectory(at: home.home.appendingPathComponent("Downloads/Empty"), withIntermediateDirectories: true)
        let again = Set(home.survey().looseFolders.map(\.top.path))
        #expect(!again.contains("Downloads/M 2026-12-06") && !again.contains("Downloads/M 2026-12-07"))
        #expect(again.contains("Downloads/Album") && again.contains("Downloads/Empty") && again.contains("Downloads/Subfolder"))
        // A git repository of songs is one item, as any repository is.
        try FileManager.default.createDirectory(at: home.home.appendingPathComponent("Downloads/tunes/.git"), withIntermediateDirectories: true)
        try Data("x".utf8).write(to: home.home.appendingPathComponent("Downloads/tunes/a.mp3"))
        #expect(!HomeSurvey.holdsOnlyLeftOut(home.home.appendingPathComponent("Downloads/tunes")))
        // Dropped on the Filing page: asked about.
        let dropped = home.home.appendingPathComponent("Downloads/Song.mp3")
        #expect(HomeSurvey.make(home: home.home, extra: [dropped], only: ["Downloads/Song.mp3"], reading: .bytes).loose.map(\.path) == ["Downloads/Song.mp3"])
        // Told by name alone; a name with no ending, or a document's, is shown.
        #expect(HomeSurvey.isLeftOut("x.WAV") && HomeSurvey.isLeftOut("x.tar.gz") && HomeSurvey.isLeftOut("x.iso"))
        #expect(!HomeSurvey.isLeftOut("README") && !HomeSurvey.isLeftOut("x.pdf") && !HomeSurvey.isLeftOut("x.jpg") && !HomeSurvey.isLeftOut("x.docx"))
    }

    /// A loose folder holding more than `mostListed` items is shown by a summary with its real count and placed
    /// whole: one item, not hundreds. A folder at or under it is listed item by item as before.
    @Test func aLargeLooseFolderIsOneItemWithItsCount() throws {
        let home = try Home()
        func make(_ folder: String, _ count: Int) throws {
            let url = home.home.appendingPathComponent("Downloads/\(folder)")
            try FileManager.default.createDirectory(at: url.appendingPathComponent("Sources"), withIntermediateDirectories: true)
            for number in 1...count { try Data("let x = \(number)".utf8).write(to: url.appendingPathComponent("Sources/file\(number).swift")) }
        }
        try make("BuildLoop", 250)
        try make("Small", 150)
        let survey = home.survey()
        let big = try #require(survey.looseFolders.first { $0.top.path == "Downloads/BuildLoop" })
        #expect(big.summarized && big.items.isEmpty)
        // The folder Sources and its 250 files.
        #expect(big.top.files == 251)
        #expect(FilingPrompt.lines(forFolder: big.top, summary: true).contains { $0.hasSuffix("a folder holding 251 files") })
        let small = try #require(survey.looseFolders.first { $0.top.path == "Downloads/Small" })
        #expect(!small.summarized && small.items.count == 151)
    }

    /// What the user left out of filing is not read or shown; one dropped on the Filing page is asked about.
    @Test func excludedItemsAreLeftOut() throws {
        let home = try Home()
        let excluded: Set<String> = ["Downloads/Subfolder", "Downloads/Invoice 103 Birch Dental.pdf"]
        let survey = HomeSurvey.make(home: home.home, reading: .bytes, excluded: excluded)
        #expect(!survey.loose.contains { $0.path == "Downloads/Invoice 103 Birch Dental.pdf" })
        #expect(!survey.looseFolders.contains { $0.top.path == "Downloads/Subfolder" })
        #expect(survey.loose.contains { $0.path == "Downloads/Water bill 2026-10.pdf" })
        let dropped = home.home.appendingPathComponent("Downloads/Invoice 103 Birch Dental.pdf")
        #expect(HomeSurvey.make(home: home.home, extra: [dropped], only: ["Downloads/Invoice 103 Birch Dental.pdf"], reading: .bytes,
                                excluded: excluded).loose.map(\.path) == ["Downloads/Invoice 103 Birch Dental.pdf"])
    }

    /// Files dropped from a kept folder are not shown as files that folder already keeps: the folder is shown
    /// with what else it holds (its other files, its subfolders), so that where the dropped ones belong is
    /// asked afresh. (Shown both ways, each was answered "already where it belongs".)
    @Test func filesDroppedFromAKeptFolderAreNotAlsoShownAsKeptThere() throws {
        let home = try Home()
        let kitchen = home.home.appendingPathComponent("Documents/Kitchen")
        for (path, text) in [("Rye loaf.pdf", "Rye loaf, the recipe"), ("Sourdough starter.pdf", "Notes on the sourdough starter"), ("Oven manual.pdf", "Oven manual"),
                             ("Soups/Leek and potato.pdf", "Leek and potato soup"), ("Cakes/Lemon drizzle.pdf", "Lemon drizzle cake")] {
            let url = kitchen.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: url)
        }
        let dropped = ["Rye loaf.pdf", "Sourdough starter.pdf"].map { kitchen.appendingPathComponent($0) }
        let survey = HomeSurvey.make(home: home.home, extra: dropped, only: Set(dropped.map { HomeSurvey.path(of: $0, home: home.home) }), reading: .bytes)
        #expect(survey.loose.map(\.path) == ["Documents/Kitchen/Rye loaf.pdf", "Documents/Kitchen/Sourdough starter.pdf"])
        // The folder keeps what was not dropped, and its subfolders are kept folders as before.
        #expect(survey.folders["Documents/Kitchen"]?.map(\.name) == ["Oven manual.pdf"])
        #expect(survey.folders["Documents/Kitchen/Soups"]?.map(\.name) == ["Leek and potato.pdf"])
        #expect(survey.order.contains("Documents/Kitchen") && survey.order.contains("Documents/Kitchen/Cakes"))
        // The request: the two files are asked about, and the folder is not said to hold them.
        let text = FilingPrompt.folders(for: survey.loose, survey: survey, shortlist: FolderShortlist(survey))
        #expect(text.contains("Documents/Kitchen/  (1 file") && !text.contains("newest: Rye") && !text.contains("newest: Sourdough"))
        #expect(!text.components(separatedBy: "\n").contains { $0.hasPrefix("    Rye ") || $0.hasPrefix("    Sourdough ") })
    }

    /// A trip's folder in Downloads: two files, a folder with a file in it, a hidden file.
    private func addTrip(to home: Home) throws {
        let trip = home.home.appendingPathComponent("Downloads/Lisbon trip")
        try FileManager.default.createDirectory(at: trip.appendingPathComponent("Day 2"), withIntermediateDirectories: true)
        for (name, text) in [("Hotel booking.pdf", "Hotel booking, Lisbon"), ("Map.pdf", "Map of Lisbon"), ("Day 2/Tram.jpg", "Picture: a tram"),
                             (".hidden", "x")] {
            try Data(text.utf8).write(to: trip.appendingPathComponent(name))
        }
        try home.sameDay()
    }

    /// Suggest Another Place: the item asked about says that it is wanted elsewhere, and which folders were turned
    /// down for it; nothing else asked about with it says so. A loose folder says it under its heading, in every
    /// piece, and in pieces cut smaller later too.
    @Test func anItemAskedAnotherPlaceForSaysSoAndNamesWhatWasTurnedDown() throws {
        let home = try Home()
        try addTrip(to: home)
        let survey = home.survey()
        let file = try #require(survey.loose.first)
        let units = FilingAssistant.units(of: survey, only: nil, pieceSize: 40, elsewhere: [file.path: ["Clients/Oak Cafe", "Home/Bills"]])
        let mine = try #require(units.first { $0.asked[0].path == file.path })
        #expect(mine.lines.last == FilingPrompt.wantedMoved + ", and other than Clients/Oak Cafe; Home/Bills")
        #expect(!units.filter { $0.asked[0].path != file.path }.contains { $0.lines.contains { $0.hasPrefix(FilingPrompt.wantedMoved) } })
        #expect(FilingPrompt.wanted([]) == [FilingPrompt.wantedMoved] && FilingPrompt.wanted(nil).isEmpty)
        #expect(FilingPrompt.wantedMoved == "    they want this moved: suggest a folder other than where it is now")

        let pieces = FilingAssistant.units(of: survey, only: ["Downloads/Lisbon trip"], pieceSize: 3, elsewhere: ["Downloads/Lisbon trip": []])
        #expect(pieces.count == 2 && pieces.allSatisfy { $0.lines.filter { $0.hasPrefix(FilingPrompt.wantedMoved) }.count == 1 })
        #expect(pieces[0].lines[3] == FilingPrompt.wantedMoved)
        let whole = try #require(FilingAssistant.units(of: survey, only: ["Downloads/Lisbon trip"], pieceSize: 40,
                                                       elsewhere: ["Downloads/Lisbon trip": []]).first)
        let recut = FilingAssistant.recut(whole, pieceSize: 2, survey: survey)
        #expect(recut.count == 2 && recut.allSatisfy { $0.lines.filter { $0.hasPrefix(FilingPrompt.wantedMoved) }.count == 1 })
    }

    @Test func aLooseFolderIsListedWithEverythingInIt() throws {
        let home = try Home()
        try addTrip(to: home)
        let survey = home.survey()
        let folder = try #require(survey.looseFolders.first { $0.top.path == "Downloads/Lisbon trip" })
        // Its files in order of name, then each folder in it with what that holds; hidden files are not shown.
        #expect(folder.items.map(\.path) == ["Downloads/Lisbon trip/Hotel booking.pdf", "Downloads/Lisbon trip/Map.pdf",
                                            "Downloads/Lisbon trip/Day 2", "Downloads/Lisbon trip/Day 2/Tram.jpg"])
        #expect(folder.top.isFolder && folder.top.files == 3 && folder.top.text == "Day 2 Hotel booking.pdf Map.pdf")
        #expect(folder.items[2].isFolder && folder.items[2].files == 1 && folder.items[3].text == "Picture: a tram")
        #expect(folder.items.allSatisfy { $0.inside == "Downloads/Lisbon trip" })

        let units = FilingAssistant.units(of: survey, only: ["Downloads/Lisbon trip"], pieceSize: 40)
        #expect(units.count == 1 && units[0].asked.count == 5 && units[0].search.map(\.name) == ["Lisbon trip", "Hotel booking.pdf", "Map.pdf", "Tram.jpg"])
        let day = FilingPrompt.day(folder.top.modified)
        #expect(units[0].lines.prefix(4) == ["Downloads/Lisbon trip/", "    changed \(day); a folder holding 3 files",
                                             "Downloads/Lisbon trip/Hotel booking.pdf", "    changed \(day)"])
        #expect(units[0].lines.contains("Downloads/Lisbon trip/Day 2/") && units[0].lines.contains("    says: Picture: a tram"))
        // In pieces when it holds more than a request takes: each headed by the folder, saying how much follows.
        let pieces = FilingAssistant.units(of: survey, only: ["Downloads/Lisbon trip"], pieceSize: 3)
        #expect(pieces.map(\.asked.count) == [4, 2] && pieces.map(\.counted) == [4, 1])
        #expect(pieces[1].lines[2] == "    below: 1 of the 4 files and folders in it (the rest are asked about separately)")
        // A request with a folder in it says how a folder is answered for; one of single files does not.
        let shortlist = FolderShortlist(survey)
        let withFolder = FilingPrompt.text(lines: "LOOSE FILES", search: units[0].search, survey: survey, shortlist: shortlist, proposed: [], folderAnswers: true)
        #expect(withFolder.hasPrefix(FilingPrompt.bare + "\n\n" + FilingPrompt.rules + "\n\n" + FilingPrompt.formatFolders + "\n\nTHE TOP"))
        #expect(FilingPrompt.formatFolders.contains("An answer for a folder is for everything in it"))
    }

    @Test func aFolderAnswerMovesItJoinsItOrLeavesIt() async throws {
        let home = try Home()
        try addTrip(to: home)
        let survey = home.survey()
        func run(_ answers: [[String: String]]) async -> FilingRun {
            await FilingAssistant.run(survey: survey, model: StandIn([answers, answers]), only: ["Downloads/Lisbon trip"])
        }
        // To a path that is not there: the folder goes into the folder above it, under the name the path ends in.
        var result = await run([Self.answer("Downloads/Lisbon trip/", "move", "Travel/2026/Lisbon")])
        var proposal = try #require(result.proposals.first)
        #expect(result.proposals.count == 1 && proposal.action == .move && proposal.contents == nil && proposal.name == "Lisbon")
        #expect(proposal.to == home.home.appendingPathComponent("Travel/2026").standardized.path && proposal.inside == nil)
        // To a kept folder: what is in it joins that folder.
        result = await run([Self.answer("Downloads/Lisbon trip", "move", "home/bills")])
        proposal = try #require(result.proposals.first)
        #expect(proposal.contents == true && proposal.name == nil && proposal.to == home.home.appendingPathComponent("Home/Bills").standardized.path)
        // Something in it that goes elsewhere is a proposal of its own; what only repeats the folder's answer, or
        // stays in the folder, is none.
        result = await run([Self.answer("Downloads/Lisbon trip", "move", "Travel/Lisbon"),
                            Self.answer("Downloads/Lisbon trip/Map.pdf", "move", "Travel/Lisbon"),
                            Self.answer("Downloads/Lisbon trip/Day 2/Tram.jpg", "move", "Travel/Lisbon/Day 2"),
                            Self.answer("Downloads/Lisbon trip/Day 2", "leave"),
                            Self.answer("Downloads/Lisbon trip/Hotel booking.pdf", "move", "Home/Bills")])
        #expect(result.proposals.map(\.itemURL.lastPathComponent) == ["Lisbon trip", "Hotel booking.pdf"])
        #expect(result.proposals[1].inside == home.home.appendingPathComponent("Downloads/Lisbon trip").standardized.path)
        #expect(result.setAside.isEmpty)
        // A folder left where it is: a file in it can still go somewhere.
        result = await run([Self.answer("Downloads/Lisbon trip", "leave"), Self.answer("Downloads/Lisbon trip/Map.pdf", "move", "Home/Bills")])
        #expect(result.proposals.map(\.action) == [.leave, .move])
        // The Trash for a folder that is no copy is shown flagged; a folder never goes inside itself.
        result = await run([Self.answer("Downloads/Lisbon trip", "trash")])
        #expect(result.proposals.map(\.flag) == ["Not a copy of anything you keep"])
        result = await run([Self.answer("Downloads/Lisbon trip", "move", "Downloads/Lisbon trip/Day 2")])
        #expect(result.proposals.isEmpty && result.setAside.map(\.why) == ["Not a folder files can be filed in"])
    }

    @Test func anExactCopyOfAKeptFolderIsMarkedAndMayGoToTheTrash() async throws {
        let home = try Home()
        let copy = home.home.appendingPathComponent("Downloads/Invoices copy")
        try FileManager.default.createDirectory(at: copy, withIntermediateDirectories: true)
        for (name, text) in [("Invoice 101 Birch Dental.pdf", "Invoice 101 for Birch Dental, logo work"), ("Invoice 102 Birch Dental.pdf", "Invoice 102 for Birch Dental, signage")] {
            try Data(text.utf8).write(to: copy.appendingPathComponent(name))
        }
        // Nearly a copy: one file differs.
        let near = home.home.appendingPathComponent("Downloads/Invoices near")
        try FileManager.default.createDirectory(at: near, withIntermediateDirectories: true)
        for (name, text) in [("Invoice 101 Birch Dental.pdf", "Invoice 101 for Birch Dental, logo work"), ("Invoice 102 Birch Dental.pdf", "Invoice 102 for Birch Dental, SIGNAGE")] {
            try Data(text.utf8).write(to: near.appendingPathComponent(name))
        }
        let survey = home.survey()
        let tops = Dictionary(uniqueKeysWithValues: survey.looseFolders.map { ($0.top.name, $0.top) })
        #expect(tops["Invoices copy"]?.identicalTo == "Clients/Birch Dental/Invoices")
        #expect(tops["Invoices near"]?.identicalTo == nil && tops["Subfolder"]?.identicalTo == nil)
        #expect(FilingPrompt.lines(forFolder: tops["Invoices copy"]!)[2] == "    identical to the filed folder Clients/Birch Dental/Invoices")
        let answers = [Self.answer("Downloads/Invoices copy", "trash"), Self.answer("Downloads/Invoices copy/Invoice 101 Birch Dental.pdf", "trash")]
        let run = await FilingAssistant.run(survey: survey, model: StandIn([answers]), only: ["Downloads/Invoices copy"])
        // The folder goes whole; the file in it needs no line of its own.
        #expect(run.proposals.count == 1 && run.proposals[0].action == .trash && run.proposals[0].flag == nil)
    }

    @Test func aReplyThatLeavesFilesOutIsAskedAgainOnce() async throws {
        let home = try Home()
        let survey = home.survey()
        let only: Set<String> = ["Downloads/empty.txt", "Downloads/scan0042.pdf", "Downloads/Water bill 2026-10.pdf"]
        // The first reply answers one of three and stops; the second look answers one more.
        let model = StandIn([[Self.answer("Downloads/empty.txt", "leave")], [Self.answer("Downloads/Water bill 2026-10.pdf", "move", "Home/Bills")]])
        let run = await FilingAssistant.run(survey: survey, model: model, only: only)
        #expect(model.asked.count == 2 && run.secondLook == 1)
        #expect(!model.asked[1].contains("Downloads/empty.txt") && model.asked[1].contains("Downloads/scan0042.pdf") && model.asked[1].contains("Water bill 2026-10.pdf"))
        #expect(run.proposals.map(\.itemURL.lastPathComponent) == ["empty.txt", "Water bill 2026-10.pdf"])
        // What still has no answer is said, not passed over.
        #expect(run.unanswered == ["Downloads/scan0042.pdf"])
        #expect(run.setAside.map(\.why) == ["No answer from the model, though asked twice"])
        // A reply that is whole is not asked about again.
        let whole = StandIn([only.sorted().map { Self.answer($0, "leave") }])
        let second = await FilingAssistant.run(survey: survey, model: whole, only: only)
        #expect(whole.asked.count == 1 && second.secondLook == 0 && second.unanswered == [])
    }

    @Test func aPlaceThatLooksLikeAKeptFolderIsAskedAboutAgainWithThatFolderShown() async throws {
        let home = try Home()
        let kept = home.home.appendingPathComponent("Work/shop_signage")
        try FileManager.default.createDirectory(at: kept, withIntermediateDirectories: true)
        try Data("signage".utf8).write(to: kept.appendingPathComponent("Old sign.pdf"))
        let survey = home.survey()
        let only: Set<String> = ["Downloads/empty.txt"]
        #expect(FilingAssistant.alikeKey("Shop-Signage.2") == "shopsignage2")
        // The model writes the name its own way; shown the folder, it takes it.
        var model = StandIn([[Self.answer("Downloads/empty.txt", "move", "Work/Shop Signage")], [Self.answer("Downloads/empty.txt", "move", "Work/shop_signage")]])
        var run = await FilingAssistant.run(survey: survey, model: model, only: only)
        #expect(model.asked.count == 2 && model.asked[1].contains("\nWork/shop_signage/  (1 file)\n"))
        #expect(run.proposals.map(\.to) == [kept.standardized.path] && run.proposals[0].flag == nil)
        // It insists on a new folder: proposed as it said, flagged for the user.
        model = StandIn([[Self.answer("Downloads/empty.txt", "move", "Work/Shop Signage")], [Self.answer("Downloads/empty.txt", "move", "Work/Shop Signage")]])
        run = await FilingAssistant.run(survey: survey, model: model, only: only)
        #expect(run.proposals.map(\.to) == [home.home.appendingPathComponent("Work/Shop Signage").standardized.path])
        #expect(run.proposals[0].flag == "Looks like the folder “shop_signage” that is already there")
        // A name that differs only in capitals is that folder (it is the same folder to the Mac): nothing to ask.
        model = StandIn([[Self.answer("Downloads/empty.txt", "move", "work/SHOP_SIGNAGE")]])
        run = await FilingAssistant.run(survey: survey, model: model, only: only)
        #expect(model.asked.count == 1 && run.proposals.map(\.to) == [kept.standardized.path])
    }

    @Test func aNewAnswerForAFolderReplacesWhatWasWaitingForThingsInIt() async throws {
        let store = ProposalStore()
        let folder = URL(fileURLWithPath: "/tmp/filing-none/Downloads/Trip", isDirectory: true)
        var inside = Proposal(by: "m", item: folder.appendingPathComponent("a.pdf"), action: .move, to: URL(fileURLWithPath: "/tmp/filing-none/Bills"), reason: "")
        inside.inside = folder.standardized.path
        let single = Proposal(by: "m", item: URL(fileURLWithPath: "/tmp/filing-none/Downloads/b.pdf"), action: .leave, reason: "")
        await store.add([inside, single])
        // The folder is asked about again and now goes whole: the old line for the file in it is out of date.
        let whole = Proposal(by: "m", item: folder, action: .move, to: URL(fileURLWithPath: "/tmp/filing-none/Travel"), reason: "")
        await store.add([whole], insideAsked: [folder.standardized.path])
        #expect(await store.pending().map(\.id) == [single.id, whole.id])
        #expect(await store.all().first { $0.proposal.id == inside.id }?.decided?.decision == .outOfDate)
    }

    @Test func stoppingEndsTheRunBetweenRequests() async throws {
        let home = try Home()
        let survey = home.survey()
        let model = StandIn([], pause: .milliseconds(200))
        let task = Task { await FilingAssistant.run(survey: survey, model: model, batchSize: 1) }
        task.cancel()
        let run = await task.value
        #expect(run.stopped)
        #expect(run.calls.count < survey.loose.count)
    }

    @Test func aRunIsKeptWholeInAFileOfItsOwn() async throws {
        let home = try Home()
        let folder = home.root.appendingPathComponent("Filing Runs", isDirectory: true)
        let store = FilingRunStore(folder: folder)
        let run = await FilingAssistant.run(survey: home.survey(), model: StandIn([[Self.answer("Downloads/empty.txt", "leave")]]))
        let file = try #require(await store.keep(run))
        #expect(store.file(of: run) == file)
        let read = try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any]
        let calls = read?["calls"] as? [[String: Any]]
        #expect((calls?.first?["request"] as? String)?.hasPrefix(FilingPrompt.bare) == true)
        #expect(((calls?.first?["reply"] as? [String: Any])?["text"] as? String)?.contains("empty.txt") == true)
    }

    @Test func oldRunRecordsLoseTheTextOfTheirRequestsAndKeepTheRest() async throws {
        let home = try Home()
        let folder = home.root.appendingPathComponent("Filing Runs", isDirectory: true)
        let store = FilingRunStore(folder: folder)
        let run = await FilingAssistant.run(survey: home.survey(), model: StandIn([[Self.answer("Downloads/empty.txt", "leave")]]), only: ["Downloads/empty.txt"])
        let file = try #require(await store.keep(run))
        let whole = try Data(contentsOf: file).count
        // Not yet: it is new.
        #expect(await store.tidy() == 0)
        // Thirty days on, the requests' text goes; the answers, the proposals and the file's date stay.
        let later = Date().addingTimeInterval(31 * 24 * 3600)
        let changed = try #require(try file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)
        #expect(await store.tidy(now: later) == 1)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let slim = try decoder.decode(FilingRun.self, from: Data(contentsOf: file))
        #expect(slim.calls.map(\.request) == [""] && slim.requestsDropped != nil)
        #expect(slim.calls[0].reply?.text.contains("empty.txt") == true && slim.proposals.count == 1 && slim.calls[0].files == ["Downloads/empty.txt"])
        #expect(try Data(contentsOf: file).count < whole - run.calls[0].request.utf8.count / 2)
        #expect(try file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate == changed)
        // Once is enough.
        #expect(await store.tidy(now: later) == 0)
        // Records that together take too much room are slimmed early, the oldest first.
        let other = await FilingAssistant.run(survey: home.survey(), model: StandIn([[Self.answer("Downloads/empty.txt", "leave")]]), only: ["Downloads/empty.txt"])
        let second = try #require(await store.keep(other))
        #expect(await store.tidy(mostBytes: 1_000) == 1)
        #expect(try decoder.decode(FilingRun.self, from: Data(contentsOf: second)).requestsDropped != nil)
    }

    @Test func theFoldersBesideAFolderAreNamedOnce() throws {
        let home = try Home()
        let poster = home.home.appendingPathComponent("Clients/Willow Press/Projects/poster")
        try FileManager.default.createDirectory(at: poster, withIntermediateDirectories: true)
        try Data("Willow Press poster brief".utf8).write(to: poster.appendingPathComponent("brief.pdf"))
        let survey = home.survey()
        let shortlist = FolderShortlist(survey)
        // Shown with its parent: the parent's "folders in it" line names what is beside it, a line above.
        let together = FilingPrompt.folders(for: [], survey: survey, shortlist: shortlist,
                                            also: ["Clients/Willow Press/Projects", "Clients/Willow Press/Projects/mural"])
        #expect(together.hasSuffix("Clients/Willow Press/Projects/  (0 files)\n    folders in it: mural, poster\n"
                                   + "Clients/Willow Press/Projects/mural/  (1 file)\n    brief.pdf"))
        #expect(!together.contains("beside it"))
        // Shown without its parent, below the top two levels: nothing else names them, so its own line does.
        let alone = FilingPrompt.folders(for: [], survey: survey, shortlist: shortlist, also: ["Clients/Willow Press/Projects/mural"])
        #expect(alone.hasSuffix("Clients/Willow Press/Projects/mural/  (1 file)\n    brief.pdf\n    beside it: poster"))
        // One of the top two levels: the outline lists every folder of those.
        let top = FilingPrompt.folders(for: [], survey: survey, shortlist: shortlist, also: ["Clients/Birch Dental", "Home"])
        #expect(top.contains("\nClients/Birch Dental/  (0 files)\n    folders in it: Invoices\nHome/  (0 files)\n    folders in it: Bills"))
        #expect(!top.contains("beside it"))
    }

    @Test func requestsAreLargeOnlyForTheModelMeasuredWithLargeOnes() async throws {
        #expect(FilingAssistant.requestSize(for: "gpt-6.2-sol") == 200 && FilingAssistant.requestSize(for: "openai/gpt-6.2-sol") == 200)
        #expect(FilingAssistant.requestSize(for: "gpt-6-luna") == 40 && FilingAssistant.requestSize(for: "reflection/beam-1.0-501b-a23b") == 40)
        #expect(FilingAssistant.requestSize(for: "gpt-6.2-sol-mini") == 40 && FilingAssistant.requestSize(for: "") == 40)
        #expect(FilingAssistant.requests(forItems: 0, model: "gpt-6.2-sol") == 0 && FilingAssistant.requests(forItems: 200, model: "gpt-6.2-sol") == 1)
        #expect(FilingAssistant.requests(forItems: 201, model: "openai/gpt-6.2-sol") == 2 && FilingAssistant.requests(forItems: 201, model: "gpt-6-luna") == 6)

        // 45 loose files and a loose folder of 44: one request to the model measured with large ones, 40 items a
        // request (the folder in two pieces) to any other.
        let home = try Home()
        for number in 1...39 { try Data("scan \(number)".utf8).write(to: home.home.appendingPathComponent("Downloads/Scan \(number).pdf")) }
        let bag = home.home.appendingPathComponent("Downloads/Bag")
        try FileManager.default.createDirectory(at: bag, withIntermediateDirectories: true)
        for number in 1...44 { try Data("page \(number)".utf8).write(to: bag.appendingPathComponent("Page \(number).pdf")) }
        try home.sameDay()
        let survey = home.survey()
        let large = StandIn([], name: "gpt-6.2-sol")
        _ = await FilingAssistant.run(survey: survey, model: large)
        // The one request, and one second look for what its empty reply left out.
        #expect(large.asked.count == 2 && !large.asked[0].contains("below: "))
        #expect(large.asked[0].components(separatedBy: "\nDownloads/Scan ").count == 40 && large.asked[0].contains("\nDownloads/Bag/Page 44.pdf\n"))
        let small = StandIn([])
        _ = await FilingAssistant.run(survey: survey, model: small)
        // 45 single files in 40 and 5, the folder's pieces of 40 and 4 each with the folder at their head, the small
        // folder; then as many again for the second look.
        #expect(small.asked.count == 8)
        #expect(small.asked[2].contains("    below: 40 of the 44 files and folders in it (the rest are asked about separately)"))
    }

    @Test func answersAreReadAsTheyComeAndFromAReplyThatWasCutOff() async throws {
        let whole = #"{"files":[{"file":"Downloads/a {1}.pdf","action":"move","to":"Bills/\"2026\" }","reason":"a \\ b"},"#
            + #"{"file":"Downloads/b.pdf","action":"leave","to":"","reason":"é{"}]}"#
        let all = FilingAssistant.AnswerReader.answers(in: whole)
        #expect(all.map(\.file) == ["Downloads/a {1}.pdf", "Downloads/b.pdf"])
        #expect(all[0].to == "Bills/\"2026\" }" && all[0].reason == "a \\ b" && all[1].reason == "é{")
        // Character by character: each answer once, at the brace that closes it.
        var reader = FilingAssistant.AnswerReader()
        var seenAt: [Int] = []
        for (index, character) in whole.enumerated() where !reader.read(String(character)).isEmpty { seenAt.append(index) }
        let firstEnd = try #require(whole.range(of: "},{"))
        #expect(seenAt == [whole.distance(from: whole.startIndex, to: firstEnd.lowerBound), whole.count - 3] && reader.count == 2)
        // Cut off in the middle of the second answer: the first counts. No list at all: nothing.
        #expect(FilingAssistant.AnswerReader.answers(in: String(whole.dropLast(20))).map(\.file) == ["Downloads/a {1}.pdf"])
        #expect(FilingAssistant.AnswerReader.answers(in: "Sorry, I cannot help with that.").isEmpty && FilingAssistant.AnswerReader.answers(in: "").isEmpty)
        // An item that is no answer is passed over.
        #expect(FilingAssistant.AnswerReader.answers(in: #"{"files":[{"file":"x"},{"file":"y","action":"leave","to":"","reason":""}]}"#).map(\.file) == ["y"])

        // A reply cut off at the model's limit: what is whole in it is kept, and only the rest is asked about again.
        let home = try Home()
        let only: Set<String> = ["Downloads/empty.txt", "Downloads/scan0042.pdf", "Downloads/Water bill 2026-10.pdf"]
        let model = StandIn([[Self.answer("Downloads/Water bill 2026-10.pdf", "move", "Home/Bills")]])
        let first = StandIn.text(of: [Self.answer("Downloads/empty.txt", "leave"), Self.answer("Downloads/scan0042.pdf", "leave"),
                                      Self.answer("Downloads/Water bill 2026-10.pdf", "move", "Home/Bills")])
        model.texts = [String(first.dropLast(40))]
        let run = await FilingAssistant.run(survey: home.survey(), model: model, only: only)
        #expect(model.asked.count == 2 && run.secondLook == 1 && run.unanswered == [])
        #expect(!model.asked[1].contains("Downloads/empty.txt") && !model.asked[1].contains("scan0042") && model.asked[1].contains("Water bill 2026-10.pdf"))
        #expect(run.proposals.map(\.itemURL.lastPathComponent) == ["empty.txt", "scan0042.pdf", "Water bill 2026-10.pdf"])
    }

    @Test func aRunGivesItsProposalsAsEachRequestIsAnswered() async throws {
        let home = try Home()
        let survey = home.survey()
        let model = StandIn([
            // The third file of this request is left out, and asked about once more at the end.
            [Self.answer("Downloads/empty.txt", "leave"), Self.answer("Downloads/Invoice 103 Birch Dental.pdf", "move", "Clients/Birch Dental/Invoices")],
            [Self.answer("Downloads/scan0042.pdf", "leave"), Self.answer("Downloads/Water bill 2026-09 (1).pdf", "trash"),
             Self.answer("Downloads/Water bill 2026-10.pdf", "move", "Home/Bills")],
            [Self.answer("Downloads/Subfolder", "leave")],
            [Self.answer("Desktop/notes.txt", "move", "Home/Bills")],
        ])
        let given = Given()
        let store = ProposalStore()
        let run = await FilingAssistant.run(survey: survey, model: model, batchSize: 3, deliver: { delivery in
            given.add(delivery)
            await store.take(delivery)
        })
        let all = given.all
        #expect(all.map { $0.proposals.map(\.itemURL.lastPathComponent) } == [
            ["empty.txt", "Invoice 103 Birch Dental.pdf"], ["scan0042.pdf", "Water bill 2026-09 (1).pdf", "Water bill 2026-10.pdf"],
            ["Subfolder"], ["notes.txt"],
        ])
        // Everything the run holds was given, once, and is the very proposal the run holds: nothing is added after.
        #expect(all.flatMap(\.proposals).map(\.id).sorted() == run.proposals.map(\.id).sorted())
        #expect(all.allSatisfy { $0.withdrawn.isEmpty })
        #expect(all.map(\.askedFolders) == [[], [], [home.home.appendingPathComponent("Downloads/Subfolder").standardized.path], []])
        #expect(await store.pending().map(\.id).sorted() == run.proposals.map(\.id).sorted())
    }

    @Test func aSecondLookThatAnswersDifferentlyTakesThePlaceOfWhatWasGiven() async throws {
        let home = try Home()
        let kept = home.home.appendingPathComponent("Work/shop_signage")
        try FileManager.default.createDirectory(at: kept, withIntermediateDirectories: true)
        try Data("signage".utf8).write(to: kept.appendingPathComponent("Old sign.pdf"))
        let survey = home.survey()
        let only: Set<String> = ["Downloads/empty.txt"]
        // The first answer names a folder that looks like a kept one; asked again, the model takes the kept one.
        var given = Given()
        var store = ProposalStore()
        var run = await FilingAssistant.run(survey: survey, model: StandIn([[Self.answer("Downloads/empty.txt", "move", "Work/Shop Signage")],
                                                                           [Self.answer("Downloads/empty.txt", "move", "Work/shop_signage")]]),
                                            only: only, deliver: { [given, store] in given.add($0); await store.take($0) })
        #expect(given.all.count == 2 && given.all[0].proposals[0].flag != nil && given.all[1].proposals[0].to == kept.standardized.path)
        #expect(given.all[1].withdrawn.isEmpty && given.all[1].proposals.map(\.id) == run.proposals.map(\.id))
        // In the store the second took the first's place.
        #expect(await store.pending().map(\.id) == run.proposals.map(\.id))
        #expect(await store.all().first { $0.proposal.id == given.all[0].proposals[0].id }?.decided?.decision == .outOfDate)

        // Asked again, it names a place nothing can be filed in: what was given is taken back.
        given = Given()
        store = ProposalStore()
        run = await FilingAssistant.run(survey: survey, model: StandIn([[Self.answer("Downloads/empty.txt", "move", "Work/Shop Signage")],
                                                                       [Self.answer("Downloads/empty.txt", "move", "Downloads/Signs")]]),
                                        only: only, deliver: { [given, store] in given.add($0); await store.take($0) })
        #expect(run.proposals.isEmpty && given.all.count == 2)
        #expect(given.all[1].proposals.isEmpty && given.all[1].withdrawn == [given.all[0].proposals[0].id])
        #expect(await store.pending().isEmpty)
    }

    @Test func aSuggestionTurnedDownBeforeArrivesLeftWhereItIsAndASecondLookCanReplaceIt() async throws {
        let home = try Home()
        let kept = home.home.appendingPathComponent("Work/shop_signage")
        try FileManager.default.createDirectory(at: kept, withIntermediateDirectories: true)
        try Data("signage".utf8).write(to: kept.appendingPathComponent("Old sign.pdf"))
        let survey = home.survey()
        let item = home.home.appendingPathComponent("Downloads/empty.txt")
        let store = ProposalStore()
        // From an earlier run, unticked by the user and not filed: the file into a new "Shop Signage".
        let earlier = await store.add([Proposal(by: "m", item: item, action: .move, to: home.home.appendingPathComponent("Work/Shop Signage"), reason: "")])
        await store.mark(earlier.map(\.id), ticked: false)
        // The first answer says the same again: it is kept, as it comes, with what stays where it is.
        let first = Given()
        _ = await FilingAssistant.run(survey: survey, model: StandIn([[Self.answer("Downloads/empty.txt", "move", "Work/Shop Signage")],
                                                                     [Self.answer("Downloads/empty.txt", "move", "Work/Shop Signage")]]),
                                      only: ["Downloads/empty.txt"], deliver: { [first, store] in first.add($0); await store.take($0) })
        var waiting = await store.pending()
        #expect(first.all.count == 1 && waiting.map(\.action) == [.leave])
        #expect(waiting[0].declined == Proposal.Declined(action: .move, to: home.home.appendingPathComponent("Work/Shop Signage").standardized.path))

        // Asked again, the second look takes the kept folder: something not turned down, offered as any other.
        let second = Given()
        let run = await FilingAssistant.run(survey: survey, model: StandIn([[Self.answer("Downloads/empty.txt", "move", "Work/Shop Signage")],
                                                                           [Self.answer("Downloads/empty.txt", "move", "Work/shop_signage")]]),
                                            only: ["Downloads/empty.txt"], deliver: { [second, store] in second.add($0); await store.take($0) })
        waiting = await store.pending()
        #expect(second.all.count == 2 && waiting.map(\.id) == run.proposals.map(\.id))
        #expect(waiting.map(\.action) == [.move] && waiting[0].to == kept.standardized.path && waiting[0].declined == nil)
    }

    @Test func whatWasNeverSuggestedBeforeIsAskedAboutFirst() async throws {
        let home = try Home()
        try addTrip(to: home)
        let survey = home.survey()
        let units = FilingAssistant.units(of: survey, only: nil, pieceSize: 3)
        let plain = units.map { $0.folder ?? $0.asked[0].path }
        func whole(_ paths: [String]) -> Set<String> { Set(paths.map { home.home.appendingPathComponent($0).standardized.path }) }
        // Nothing suggested before: the order is the survey's.
        #expect(FilingAssistant.newFirst(units, suggestedBefore: [], home: survey.home).map { $0.folder ?? $0.asked[0].path } == plain)

        // Only the notes and the trip are new: they come first, the trip's two pieces together, and the rest after
        // them in the order they had.
        let fresh: Set<String> = ["Desktop/notes.txt", "Downloads/Lisbon trip"]
        let before = whole(plain.filter { !fresh.contains($0) })
        let ordered = FilingAssistant.newFirst(units, suggestedBefore: before, home: survey.home).map { $0.folder ?? $0.asked[0].path }
        #expect(ordered == plain.filter(fresh.contains) + plain.filter { !fresh.contains($0) })
        #expect(Array(ordered.prefix(3)) == ["Desktop/notes.txt", "Downloads/Lisbon trip", "Downloads/Lisbon trip"])

        // In a run, the first request asks about the new files, and asks about them first.
        let singles = plain.filter { path in units.contains { $0.folder == nil && $0.asked[0].path == path } }
        let newFiles: Set<String> = [singles[singles.count - 1], singles[singles.count - 3]]
        let run = await FilingAssistant.run(survey: survey, model: StandIn([]), only: Set(singles), batchSize: 3,
                                            suggestedBefore: whole(singles.filter { !newFiles.contains($0) }))
        #expect(run.calls[0].files == singles.filter(newFiles.contains) + [singles.first { !newFiles.contains($0) }!])
    }

    /// The most recently changed is asked about first, so that it is what shows first: a single file by when it
    /// was last changed, a loose folder by the newest of the folder itself and what is in it. What was never
    /// suggested before still comes ahead of what was. (The order was by name, the loose folders last.)
    @Test func theMostRecentlyChangedIsAskedAboutFirst() async throws {
        let home = try Home()
        try addTrip(to: home)
        // Everything of one day so far. Changed since, the newest first: a scan, a picture in the trip's folder,
        // the notes on the Desktop.
        try home.change("Downloads/scan0042.pdf", after: 300)
        try home.change("Downloads/Lisbon trip/Day 2/Tram.jpg", after: 200)
        try home.change("Desktop/notes.txt", after: 100)
        let survey = home.survey()
        let units = FilingAssistant.units(of: survey, only: nil, pieceSize: 2)
        let byName = units.map { $0.folder ?? $0.asked[0].path }
        let rest = byName.filter { !["Downloads/scan0042.pdf", "Downloads/Lisbon trip", "Desktop/notes.txt"].contains($0) }
        let ordered = FilingAssistant.newestFirst(units)
        // The trip's pieces together and in their order, where the newest thing in the folder puts them; then
        // what is of the one day, in the order it had.
        let trip = units.filter { $0.folder == "Downloads/Lisbon trip" }
        #expect(trip.count == 2)
        #expect(ordered.map { $0.folder ?? $0.asked[0].path } == ["Downloads/scan0042.pdf", "Downloads/Lisbon trip", "Downloads/Lisbon trip", "Desktop/notes.txt"] + rest)
        #expect(ordered.filter { $0.folder == "Downloads/Lisbon trip" }.map { $0.asked.map(\.path) } == trip.map { $0.asked.map(\.path) })
        // Nothing newer than anything else: the order stays.
        let plain = try Home()
        let same = FilingAssistant.units(of: plain.survey(), only: nil, pieceSize: 40)
        #expect(FilingAssistant.newestFirst(same).map { $0.folder ?? $0.asked[0].path } == same.map { $0.folder ?? $0.asked[0].path })

        // A run asks in that order: what its requests ask about, each loose file and loose folder once, in the
        // order it first comes.
        func asked(_ run: FilingRun) -> [String] {
            var once: [String] = []
            // (Without what lies inside a loose folder: that goes with its folder.)
            for path in run.calls.flatMap(\.files) where path.split(separator: "/").count == 2 && !once.contains(path) { once.append(path) }
            return once
        }
        let first = await FilingAssistant.run(survey: survey, model: StandIn([]), batchSize: 3)
        #expect(asked(first) == ["Downloads/scan0042.pdf", "Downloads/Lisbon trip", "Desktop/notes.txt"] + rest)
        // What was suggested before comes after everything that was not, the newest first on either side.
        func whole(_ paths: [String]) -> Set<String> { Set(paths.map { home.home.appendingPathComponent($0).standardized.path }) }
        let before = ["Downloads/scan0042.pdf", "Downloads/Lisbon trip", "Downloads/empty.txt"]
        let second = await FilingAssistant.run(survey: survey, model: StandIn([]), batchSize: 3, suggestedBefore: whole(before))
        #expect(asked(second) == ["Desktop/notes.txt"] + rest.filter { $0 != "Downloads/empty.txt" } + before)
    }

    @Test func aChosenPlaceGoesOverToWhatARunSuggestsForTheSameItem() async throws {
        let home = try Home()
        let survey = home.survey()
        let only: Set<String> = ["Downloads/empty.txt", "Downloads/Water bill 2026-10.pdf"]
        let empty = home.home.appendingPathComponent("Downloads/empty.txt")
        let bill = home.home.appendingPathComponent("Downloads/Water bill 2026-10.pdf")
        let bills = home.home.appendingPathComponent("Home/Bills", isDirectory: true)
        let store = ProposalStore()
        // From an earlier run: the user sent the empty file to the Trash and gave the bill the bills folder.
        let earlier = await store.add([Proposal(by: "m", item: empty, action: .leave, reason: ""),
                                       Proposal(by: "m", item: bill, action: .leave, reason: "")])
        await store.chooseTrash([earlier[0].id])
        await store.choose([earlier[1].id], folder: bills)
        // The run, its answers taken as they come: another place for the empty file, the bills folder for the bill.
        let given = Given()
        let run = await FilingAssistant.run(survey: survey, model: StandIn([[Self.answer("Downloads/empty.txt", "move", "Home/Bills"),
                                                                              Self.answer("Downloads/Water bill 2026-10.pdf", "move", "Home/Bills")]]),
                                            only: only, deliver: { [given, store] in given.add($0); await store.take($0) })
        #expect(!given.all.isEmpty && run.proposals.count == 2)
        let waiting = await store.pending()
        let choices = await store.choicesPending()
        let newEmpty = try #require(waiting.first { $0.item == empty.standardized.path })
        let newBill = try #require(waiting.first { $0.item == bill.standardized.path })
        // The empty file stays in the Trash group; the bill's suggestion now is what the user chose: no choice.
        #expect(choices[newEmpty.id]?.trash == true)
        #expect(choices[newBill.id] == nil && newBill.action == .move && newBill.to == bills.standardized.path)
        #expect(await store.untickedPending().isEmpty)
    }

    /// What is suggested for things inside a loose folder is given as it comes; the folder's own proposal once
    /// every request about the folder is answered. (All of it was held until then: for a large folder, asked about
    /// in several requests, nothing showed until the last was answered.)
    @Test func whatIsInsideALooseFolderIsGivenAsItComesAndTheFolderItselfOnceItIsAnsweredWhole() async throws {
        let home = try Home()
        try addTrip(to: home)
        let survey = home.survey()
        let trip = home.home.appendingPathComponent("Downloads/Lisbon trip").standardized.path
        // The folder in two pieces, a request each. The folder's own answer comes with the first; an answer for a
        // file in it that goes elsewhere comes with the second.
        let model = StandIn([
            [Self.answer("Downloads/Lisbon trip", "move", "Travel/Lisbon"), Self.answer("Downloads/Lisbon trip/Map.pdf", "move", "Home/Bills")],
            [Self.answer("Downloads/Lisbon trip/Day 2/Tram.jpg", "move", "Home/Bills")],
        ])
        let given = Given()
        let store = ProposalStore()
        let waitingAfter = Kept<[String]>()
        // Waiting from an earlier run: a place for a file in the folder.
        var old = Proposal(by: "m", item: URL(fileURLWithPath: trip + "/Hotel booking.pdf"), action: .move, to: home.home.appendingPathComponent("Home"), reason: "")
        old.inside = trip
        await store.add([old])
        let run = await FilingAssistant.run(survey: survey, model: model, only: ["Downloads/Lisbon trip"], batchSize: 4, pieceSize: 3,
                                            deliver: {
                                                given.add($0)
                                                await store.take($0)
                                                waitingAfter.add(await store.pending().map(\.itemURL.lastPathComponent).sorted())
                                            })
        #expect(model.asked.count == 2)
        // After the first request: the place for the map, which lies in the folder. Not the folder's own: moving
        // the folder then would take the tram's picture along. What waited from the earlier run still waits: the
        // folder is not answered whole yet.
        #expect(given.all.count == 2)
        #expect(given.all[0].proposals.map(\.itemURL.lastPathComponent) == ["Map.pdf"] && given.all[0].askedFolders == [] && given.all[0].run == run.id)
        #expect(waitingAfter.all.first == ["Hotel booking.pdf", "Map.pdf"])
        // After the second: the folder's own, and the tram's picture. The folder is answered whole: what waited
        // for things inside it from the earlier run is out of date, and what this run gave for the map stays.
        #expect(given.all[1].proposals.map(\.itemURL.lastPathComponent) == ["Lisbon trip", "Tram.jpg"] && given.all[1].askedFolders == [trip])
        #expect(waitingAfter.all.last == ["Lisbon trip", "Map.pdf", "Tram.jpg"])
        #expect(Set(given.all.flatMap(\.proposals).map(\.id)) == Set(run.proposals.map(\.id)) && run.proposals.count == 3)
        #expect(Set(await store.pending().map(\.id)) == Set(run.proposals.map(\.id)))
    }

    /// A run stopped before a loose folder was answered whole leaves what waited for things inside it from an
    /// earlier run, beside what it gave itself.
    @Test func whatWaitedInsideALooseFolderStaysWhenTheRunEndsBeforeTheFolderIsAnsweredWhole() async throws {
        let home = try Home()
        try addTrip(to: home)
        let survey = home.survey()
        let trip = home.home.appendingPathComponent("Downloads/Lisbon trip").standardized.path
        // The first piece is answered; every request after it fails.
        let model = AnswersOnce([Self.answer("Downloads/Lisbon trip", "move", "Travel/Lisbon"), Self.answer("Downloads/Lisbon trip/Map.pdf", "move", "Home/Bills")])
        let store = ProposalStore()
        var old = Proposal(by: "m", item: URL(fileURLWithPath: trip + "/Hotel booking.pdf"), action: .move, to: home.home.appendingPathComponent("Home"), reason: "")
        old.inside = trip
        await store.add([old])
        let run = await FilingAssistant.run(survey: survey, model: model, only: ["Downloads/Lisbon trip"], batchSize: 4, pieceSize: 3,
                                            deliver: { await store.take($0) })
        #expect(run.failedCalls >= 1 && (run.askedFolders ?? []).isEmpty)
        let waiting = await store.pending().map(\.itemURL.lastPathComponent).sorted()
        #expect(waiting.contains("Hotel booking.pdf") && waiting.contains("Map.pdf"))
    }

    /// Answers its first request with what it was given and fails every request after it.
    nonisolated final class AnswersOnce: FilingModel, @unchecked Sendable {
        let name = "stand-in"
        let price: (input: Double, cached: Double, output: Double)? = nil
        let first: [[String: String]]
        private let lock = NSLock()
        private var requests = 0
        init(_ first: [[String: String]]) { self.first = first }
        func answer(_ request: String, schema: Data) async throws -> FilingReply {
            let number = lock.withLock { () -> Int in
                requests += 1
                return requests
            }
            if number > 1 { throw URLError(.timedOut) }
            return FilingReply(text: StandIn.text(of: first), model: name)
        }
    }

    @Test func whatAModelWritesIsGivenWhileItWrites() async throws {
        let home = try Home()
        let survey = home.survey()
        let answers = [Self.answer("Downloads/empty.txt", "leave"), Self.answer("Downloads/Invoice 103 Birch Dental.pdf", "move", "Clients/Birch Dental/Invoices"),
                       Self.answer("Desktop/notes.txt", "leave"), Self.answer("Downloads/scan0042.pdf", "leave"),
                       Self.answer("Downloads/Water bill 2026-09 (1).pdf", "trash"), Self.answer("Downloads/Water bill 2026-10.pdf", "move", "Home/Bills"),
                       Self.answer("Downloads/Subfolder", "leave")]
        let model = Writer(answers)
        let given = Given()
        let progress = Kept<String>()
        let run = await FilingAssistant.run(survey: survey, model: model, progress: { progress.add("\($0.done) of \($0.total)") },
                                            deliverEvery: 0, deliver: { given.add($0) })
        // One request for everything, read as it was written: a file's proposal as soon as its answer is whole, the
        // loose folder's once the request is answered.
        #expect(model.asked == 1 && run.calls.count == 1 && run.secondLook == 0 && !run.stopped)
        #expect(given.all.map { $0.proposals.map(\.itemURL.lastPathComponent) } == [
            ["empty.txt"], ["Invoice 103 Birch Dental.pdf"], ["notes.txt"], ["scan0042.pdf"], ["Water bill 2026-09 (1).pdf"], ["Water bill 2026-10.pdf"], ["Subfolder"],
        ])
        #expect(given.all.flatMap(\.proposals).map(\.id) == run.proposals.map(\.id))
        #expect(run.calls[0].reply?.inputTokens == 1_000)
        // The count on the page goes up answer by answer.
        let said = progress.all
        #expect(said.first == "0 of 8" && said.last == "8 of 8" && said.contains("3 of 8"))

        // Without anyone to give to, it is asked for its reply whole.
        let whole = Writer(answers)
        let quiet = await FilingAssistant.run(survey: survey, model: whole)
        #expect(whole.asked == 1 && quiet.proposals.count == 7)
    }

    @Test func stoppingWhileAModelWritesKeepsWhatItHadWritten() async throws {
        let home = try Home()
        let survey = home.survey()
        // Two answers, then nothing more.
        let model = Writer([Self.answer("Downloads/empty.txt", "leave"), Self.answer("Downloads/Water bill 2026-10.pdf", "move", "Home/Bills"),
                            Self.answer("Downloads/scan0042.pdf", "leave")], hangAfter: 3)
        let given = Given()
        let task = Task { await FilingAssistant.run(survey: survey, model: model, deliverEvery: 0, deliver: { given.add($0) }) }
        while given.all.count < 2 { try await Task.sleep(for: .milliseconds(10)) }
        task.cancel()
        let run = await task.value
        #expect(run.stopped && run.calls.count == 1 && run.calls[0].error == "stopped" && run.calls[0].reply == nil)
        // The record keeps the text that had come.
        #expect(run.calls[0].partial == model.pieces.prefix(3).joined())
        #expect(run.proposals.map(\.itemURL.lastPathComponent) == ["empty.txt", "Water bill 2026-10.pdf"])
        #expect(given.all.flatMap(\.proposals).map(\.id) == run.proposals.map(\.id))
    }

    /// A model behind a key that takes no request above a number of items (as a key whose allowance of tokens a
    /// minute is below what a large request holds: no waiting cures that), or that fails its first request only.
    /// It answers "leave" for everything a request it takes names.
    final class Narrow: FilingModel, @unchecked Sendable {
        struct TooLarge: Error, CustomStringConvertible {
            var description: String { "The server answered 429: Request too large for gpt-6.2-sol on tokens per min" }
        }

        let name = "gpt-6.2-sol"
        let price: (input: Double, cached: Double, output: Double)? = (2.0, 0.1, 10.0)
        let most: Int?
        let failFirst: Bool
        let pause: Duration
        private let lock = NSLock()
        private var requests: [[String]] = []
        init(most: Int? = nil, failFirst: Bool = false, pause: Duration = .zero) {
            self.most = most
            self.failFirst = failFirst
            self.pause = pause
        }

        /// What each request asked about, in order.
        var asked: [[String]] { lock.withLock { requests } }

        func answer(_ request: String, schema: Data) async throws -> FilingReply {
            let names = request.components(separatedBy: "LOOSE FILES\n").last?.split(separator: "\n").filter { !$0.hasPrefix(" ") }.map(String.init) ?? []
            let number = lock.withLock { () -> Int in
                requests.append(names)
                return requests.count
            }
            if pause > .zero { try await Task.sleep(for: pause) }
            if let most, names.count > most { throw TooLarge() }
            if failFirst, number == 1 { throw TooLarge() }
            return FilingReply(text: StandIn.text(of: names.map { FilingAssistantTests.answer($0, "leave") }), model: name, inputTokens: 1_000, outputTokens: 100)
        }
    }

    /// A home with 86 loose files, a small loose folder and a loose folder of 90 files.
    private func crowded() throws -> Home {
        let home = try Home()
        for number in 1...80 { try Data("scan \(number)".utf8).write(to: home.home.appendingPathComponent("Downloads/Scan \(number).pdf")) }
        let bag = home.home.appendingPathComponent("Downloads/Bag")
        try FileManager.default.createDirectory(at: bag, withIntermediateDirectories: true)
        for number in 1...90 { try Data("page \(number)".utf8).write(to: bag.appendingPathComponent("Page \(number).pdf")) }
        try home.sameDay()
        return home
    }

    @Test func aLargeRequestThatFailsIsAskedAgainInSmallOnesAndTheRunStaysSmall() async throws {
        let home = try crowded()
        let survey = home.survey()
        // 179 items in all (the folders counted too): one request to the model asked 200 at a time. This key
        // takes none above 50.
        let model = Narrow(most: 50)
        let given = Given()
        let run = await FilingAssistant.run(survey: survey, model: model, deliver: { given.add($0) })
        // The large request, refused; then the same items 40 at a time: 86 files in 40, 40 and 6, the folder of 90
        // in pieces of 40, 40 and 10, each headed by the folder, and the small folder with the last.
        #expect(model.asked.map(\.count) == [179, 40, 40, 6, 41, 41, 13])
        #expect(run.fellBackFrom == 179 && run.calls.count == 7 && run.failedCalls == 1 && run.secondLook == 0 && !run.stopped)
        #expect(run.calls[0].error?.contains("429") == true && run.calls[0].reply == nil && run.calls.dropFirst().allSatisfy { $0.reply != nil })
        // Every item was answered for: nothing is left as not asked, and nothing was asked a third time.
        #expect(run.filesNotAsked.isEmpty && run.unanswered == [])
        #expect(run.proposals.count == 88 && run.proposals.allSatisfy { $0.action == .leave })
        #expect(run.looseFiles == 88 && run.insideItems == 91)
        #expect(given.all.flatMap(\.proposals).map(\.id) == run.proposals.map(\.id))
        // A piece says how much of its folder it holds.
        let bag = try #require(survey.looseFolders.first { $0.top.name == "Bag" })
        let large = FilingAssistant.units(of: survey, only: ["Downloads/Bag"], pieceSize: 200)
        let small = FilingAssistant.units(of: survey, only: ["Downloads/Bag"], pieceSize: 40)
        let recut = large.flatMap { FilingAssistant.recut($0, pieceSize: 40, survey: survey) }
        #expect(large.count == 1 && small.count == 3 && bag.items.count == 90)
        #expect(recut.map(\.lines) == small.map(\.lines) && recut.map(\.counted) == small.map(\.counted))
        #expect(recut.map { $0.asked.map(\.path) } == small.map { $0.asked.map(\.path) } && recut.map { $0.search.map(\.path) } == small.map { $0.search.map(\.path) })
        #expect(recut[2].lines[2] == "    below: 10 of the 90 files and folders in it (the rest are asked about separately)")

        // A key that takes everything: one request, and no word of falling back.
        let wide = Narrow()
        let whole = await FilingAssistant.run(survey: survey, model: wide)
        #expect(wide.asked.map(\.count) == [179] && whole.fellBackFrom == nil && whole.failedCalls == 0 && whole.proposals.count == 88)
    }

    @Test func afterOneLargeRequestFailedTheRestGoesSmallToo() async throws {
        let home = try crowded()
        // Three requests of 200 would do for these 599 items; the first fails for a reason of its own.
        for number in 1...420 { try Data("note \(number)".utf8).write(to: home.home.appendingPathComponent("Desktop/Note \(number).txt")) }
        let model = Narrow(failFirst: true)
        let run = await FilingAssistant.run(survey: home.survey(), model: model)
        #expect(model.asked[0].count == 200 && run.fellBackFrom == 200)
        // Not one large request after it: a key that refused one will refuse the next.
        #expect(model.asked.dropFirst().allSatisfy { $0.count <= 41 } && model.asked.count > 13)
        #expect(run.failedCalls == 1 && run.filesNotAsked.isEmpty && run.unanswered == [] && run.proposals.count == 508)

        // A small request that fails is only that: its items were not asked, and nothing is asked again.
        let few = try Home()
        let failing = Narrow(failFirst: true)
        let small = await FilingAssistant.run(survey: few.survey(), model: failing)
        #expect(failing.asked.count == 1 && small.fellBackFrom == nil && small.failedCalls == 1 && small.proposals.isEmpty)
        #expect(small.filesNotAsked.count == 8)
    }

    /// Writes its answers as they come and loses the connection in the middle of its first one, after `answered`
    /// of them; every later request is answered whole. Or refuses everything for a reason asking for less cannot
    /// cure.
    nonisolated final class Dropping: FilingModel, @unchecked Sendable {
        struct KeyRefused: FilingFailureForGood, CustomStringConvertible {
            var isForGood: Bool { true }
            var description: String { "The server answered 401: Incorrect API key" }
        }

        let name = "gpt-6.2-sol"
        let price: (input: Double, cached: Double, output: Double)? = (2.0, 0.1, 10.0)
        let answered: Int
        let refusesAll: Bool
        /// As a model answers when asked properly: for a loose folder one answer, and none for what is in it.
        let onlyTops: Bool
        private let lock = NSLock()
        private var requests: [[String]] = []
        init(answered: Int = 0, refusesAll: Bool = false, onlyTops: Bool = false) {
            self.answered = answered
            self.refusesAll = refusesAll
            self.onlyTops = onlyTops
        }
        var asked: [[String]] { lock.withLock { requests } }

        private func note(_ request: String) -> (names: [String], number: Int) {
            let names = request.components(separatedBy: "LOOSE FILES\n").last?.split(separator: "\n").filter { !$0.hasPrefix(" ") }.map(String.init) ?? []
            return lock.withLock {
                requests.append(names)
                return (names, requests.count)
            }
        }
        private func reply(_ names: [String]) -> FilingReply {
            FilingReply(text: StandIn.text(of: names.map { FilingAssistantTests.answer($0, "leave") }), model: name, inputTokens: 1_000, outputTokens: 100)
        }
        func answer(_ request: String, schema: Data) async throws -> FilingReply {
            let (names, _) = note(request)
            if refusesAll { throw KeyRefused() }
            return reply(names)
        }
        func answering(_ request: String, schema: Data) -> AsyncThrowingStream<FilingPiece, Error> {
            let (names, number) = note(request)
            return AsyncThrowingStream { continuation in
                if self.refusesAll {
                    continuation.finish(throwing: KeyRefused())
                } else if number == 1 {
                    // The first `answered` answers, whole, and then the line goes dead.
                    let answerable = self.onlyTops ? names.filter { $0.split(separator: "/").count <= 2 } : names
                    let written = StandIn.text(of: answerable.prefix(self.answered).map { FilingAssistantTests.answer($0, "leave") })
                    continuation.yield(.text(String(written.dropLast(2))))
                    continuation.finish(throwing: URLError(.networkConnectionLost))
                } else {
                    continuation.yield(.reply(self.reply(names)))
                    continuation.finish()
                }
            }
        }
    }

    /// A large request that failed after part of its answer had come was not refused for its size: what it
    /// answered is kept, and only what it left unanswered is asked about once more. (All of it was asked again in
    /// small requests, the answered items paid for twice, and the run kept to the dearer size.) What such a
    /// request cost is counted, from the lengths, though no reply said what it used.
    @Test func aRequestThatFailsPartWayIsAskedAgainOnlyForWhatItLeftUnanswered() async throws {
        let home = try crowded()
        let survey = home.survey()
        let model = Dropping(answered: 100)
        let given = Given()
        let run = await FilingAssistant.run(survey: survey, model: model, deliver: { given.add($0) })
        // One request for everything; it dies after 100 answers (the 86 single files are the first of them).
        #expect(model.asked.count == 2 && model.asked[0].count == 179)
        let first = Set(model.asked[0].prefix(100))
        #expect(first.contains("Downloads/Scan 1.pdf") && first.contains("Downloads/Scan 80.pdf"))
        // Asked again: only what has no answer yet, in one request, and no file that was answered.
        #expect(model.asked[1].count < 179 && !model.asked[1].contains { $0.hasPrefix("Downloads/Scan ") })
        #expect(run.fellBackFrom == nil && run.failedCalls == 1 && run.calls.count == 2 && !run.stopped)
        #expect(run.calls[0].reply == nil && run.calls[0].partial != nil && run.calls[1].reply != nil)
        // Every item has its answer, from one request or the other, and none is said not to have been asked: the
        // 86 single files were answered for by the request that died.
        #expect(run.proposals.count == 88 && run.unanswered == [] && run.filesNotAsked.isEmpty)
        #expect(run.calls[0].answered.count == 86 && run.calls[0].answered.allSatisfy { $0.split(separator: "/").count == 2 })
        #expect(given.all.flatMap(\.proposals).map(\.id) == run.proposals.map(\.id))
        // What the dead request cost is in the run's cost, told from what was sent and what had been written.
        let estimated = try #require(run.estimatedPart)
        let replied = (1_000 * 2.0 + 100 * 10.0) / 1_000_000
        #expect(estimated > 0 && abs((run.cost ?? 0) - (replied + estimated)) < 0.000001)

        // A model answers for a loose folder once, and for nothing in it that stays with it. A folder answered for
        // that way before the answer broke off is not asked about again; the one the answer broke off at is.
        // (Every loose folder was asked about again, having items with no answer of their own.)
        let asAModel = Dropping(answered: 88, onlyTops: true)
        let second = await FilingAssistant.run(survey: survey, model: asAModel, deliver: { _ in })
        #expect(asAModel.asked.count == 2 && !asAModel.asked[1].isEmpty && !asAModel.asked[1].contains { $0.hasPrefix("Downloads/Bag") })
        #expect(second.proposals.count == 88 && second.unanswered == [] && second.filesNotAsked.isEmpty)
        #expect(second.askedFolders?.contains(home.home.appendingPathComponent("Downloads/Bag").standardized.path) == true)
        // Broken off right after the Bag's own answer, the Bag is the one asked about again.
        let atTheBag = Dropping(answered: 87, onlyTops: true)
        _ = await FilingAssistant.run(survey: survey, model: atTheBag, deliver: { _ in })
        #expect(atTheBag.asked.count == 2 && atTheBag.asked[1].contains { $0.hasPrefix("Downloads/Bag") })

        // Refused for a reason asking for less cannot cure (the key): asked once, not five times more.
        let refused = Dropping(refusesAll: true)
        let nothing = await FilingAssistant.run(survey: survey, model: refused, deliver: { _ in })
        #expect(refused.asked.count == 1 && nothing.fellBackFrom == nil && nothing.failedCalls == 1 && nothing.proposals.isEmpty)
        #expect(nothing.cost == 0 && nothing.estimatedPart == nil)
    }

    /// A git repository lying loose in Downloads, or inside a loose folder, is one item, as a package is: nothing
    /// in it is listed or asked about, so nothing is suggested out of it.
    @Test func aRepositoryLyingLooseIsOneItemAndNothingInItIsAskedAbout() throws {
        let home = try Home()
        for (path, text) in [
            ("Downloads/tidewatch/.git/HEAD", "ref: refs/heads/main\n"), ("Downloads/tidewatch/README.md", "tidewatch: how to build it"),
            ("Downloads/tidewatch/src/parser.swift", "// tidewatch parser"),
            ("Downloads/Odds/notes.txt", "odds and ends"), ("Downloads/Odds/wrenbase/.git/HEAD", "ref: refs/heads/main\n"),
            ("Downloads/Odds/wrenbase/main.go", "// wrenbase"),
        ] {
            let url = home.home.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: url)
        }
        let survey = home.survey()
        let repository = try #require(survey.loose.first { $0.path == "Downloads/tidewatch" })
        #expect(repository.isPackage && !survey.looseFolders.contains { $0.top.path == "Downloads/tidewatch" })
        let odds = try #require(survey.looseFolders.first { $0.top.path == "Downloads/Odds" })
        #expect(odds.items.map(\.path).sorted() == ["Downloads/Odds/notes.txt", "Downloads/Odds/wrenbase"])
        #expect(odds.items.first { $0.path == "Downloads/Odds/wrenbase" }?.isPackage == true)
        #expect(survey.everyLooseItem.allSatisfy { !$0.path.hasSuffix("README.md") && !$0.path.hasSuffix("parser.swift") && !$0.path.hasSuffix("main.go") })
    }

    /// A look made before repositories were one item listed a loose repository like any loose folder, and may have
    /// left suggestions for things inside it. Once the repository is asked about anew, as one item, and answered,
    /// those are out of date: it is named among the loose folders answered whole.
    @Test func whatWaitedForThingsInsideALooseRepositoryIsOutOfDateOnceItIsAskedAboutAsOneItem() async throws {
        let home = try Home()
        for (path, text) in [("Downloads/moorhen/.git/HEAD", "ref: refs/heads/main\n"), ("Downloads/moorhen/README.md", "moorhen: notes on building it")] {
            let url = home.home.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: url)
        }
        let repository = home.home.appendingPathComponent("Downloads/moorhen").standardized.path
        let survey = HomeSurvey.make(home: home.home, only: ["Downloads/moorhen"], reading: .bytes)
        #expect(survey.loose.map(\.path) == ["Downloads/moorhen"])
        let model = StandIn([[["file": "Downloads/moorhen", "action": "leave", "to": "", "reason": "a repository"]]])
        let given = Given()
        let run = await FilingAssistant.run(survey: survey, model: model, deliver: { given.add($0) })
        #expect(run.askedFolders == [repository])
        #expect(given.all.flatMap(\.askedFolders) == [repository])
        // What an earlier look suggested for a file inside it goes when the new answer comes.
        let store = ProposalStore()
        var old = Proposal(by: "an earlier look", item: URL(fileURLWithPath: repository + "/README.md"), action: .move,
                           to: home.home.appendingPathComponent("Home/Bills"), reason: "taken for a paper")
        old.inside = repository
        await store.add([old])
        await store.add(run.proposals, insideAsked: Set(run.askedFolders ?? []))
        #expect(await store.pending().contains { $0.id == old.id } == false)
    }

    /// Answers with something that cannot be used, as a server does that cut the answer off: an error that says
    /// what the request used.
    nonisolated final class CutOff: FilingModel, @unchecked Sendable {
        struct Unusable: FilingFailurePaid, CustomStringConvertible {
            let used: FilingUsed?
            var description: String { "The answer could not be read: it was cut off" }
        }
        let name = "some/short-model"
        let price: (input: Double, cached: Double, output: Double)? = (2.0, 0.1, 10.0)
        func answer(_ request: String, schema: Data) async throws -> FilingReply {
            throw Unusable(used: FilingUsed(inputTokens: 3_000, cachedTokens: 1_000, outputTokens: 500))
        }
    }

    /// A request the server answered with something that could not be used was paid for: the run's cost counts
    /// what the server said it used, exactly, not as an estimate. (It cost nothing in the record, and the month's
    /// limit never saw it.)
    @Test func aRequestAnsweredWithSomethingUnusableIsCountedAtWhatItUsed() async throws {
        let home = try Home()
        let run = await FilingAssistant.run(survey: home.survey(), model: CutOff(), deliver: { _ in })
        #expect(run.failedCalls == run.calls.count && run.calls.allSatisfy { $0.reply == nil && $0.partial == nil && $0.used != nil })
        let each = (2_000 * 2.0 + 1_000 * 0.1 + 500 * 10.0) / 1_000_000
        #expect(abs((run.cost ?? 0) - each * Double(run.calls.count)) < 0.0000001 && run.estimatedPart == nil)
    }

    /// A server that cuts every answer off after `most` items: a request for more ends in an error with that many
    /// answered, one for no more is answered whole.
    nonisolated final class ShortAnswers: FilingModel, @unchecked Sendable {
        let name = "gpt-6.2-sol"
        let price: (input: Double, cached: Double, output: Double)? = (2.0, 0.1, 10.0)
        let most: Int
        private let lock = NSLock()
        private var requests: [[String]] = []
        init(most: Int) { self.most = most }
        var asked: [[String]] { lock.withLock { requests } }

        private func note(_ request: String) -> [String] {
            let names = request.components(separatedBy: "LOOSE FILES\n").last?.split(separator: "\n").filter { !$0.hasPrefix(" ") }.map(String.init) ?? []
            lock.withLock { requests.append(names) }
            return names
        }
        private func reply(_ names: [String]) -> FilingReply {
            FilingReply(text: StandIn.text(of: names.map { FilingAssistantTests.answer($0, "leave") }), model: name, inputTokens: 1_000, outputTokens: 100)
        }
        func answer(_ request: String, schema: Data) async throws -> FilingReply { reply(note(request)) }
        func answering(_ request: String, schema: Data) -> AsyncThrowingStream<FilingPiece, Error> {
            let names = note(request)
            return AsyncThrowingStream { continuation in
                if names.count > self.most {
                    let written = StandIn.text(of: names.prefix(self.most).map { FilingAssistantTests.answer($0, "leave") })
                    continuation.yield(.text(String(written.dropLast(2))))
                    continuation.finish(throwing: URLError(.networkConnectionLost))
                } else {
                    continuation.yield(.reply(self.reply(names)))
                    continuation.finish()
                }
            }
        }
    }

    /// Where the answers are cut off by their length, asking once more about what was left unanswered is cut off
    /// as well. The rest is then asked about in requests of the usual size, each small enough for its answer, and
    /// nothing is left unasked. (There was no third request: what two answers did not hold was never asked about.)
    @Test func whereAnswersAreCutShortTheRestIsAskedAboutInSmallRequests() async throws {
        let home = try crowded()
        let model = ShortAnswers(most: 60)
        let run = await FilingAssistant.run(survey: home.survey(), model: model, deliver: { _ in })
        // All 179 at once: 60 answered. The 119 left: 60 more (26 files, and the answer breaks off inside the folder
        // of 90). Then the two folders in requests of the usual size.
        #expect(model.asked.map(\.count) == [179, 119, 41, 41, 13], "\(model.asked.map(\.count))")
        #expect(run.fellBackFrom == 119 && run.failedCalls == 2 && !run.stopped)
        #expect(run.filesNotAsked.isEmpty && run.unanswered == [] && run.proposals.count == 88)
    }

    /// Answers every request but the second one that asks about the Bag folder.
    nonisolated final class FailsOnePiece: FilingModel, @unchecked Sendable {
        let name = "some/other-model"
        let price: (input: Double, cached: Double, output: Double)? = nil
        let fails: Bool
        private let lock = NSLock()
        private var aboutTheBag = 0
        init(fails: Bool) { self.fails = fails }
        func answer(_ request: String, schema: Data) async throws -> FilingReply {
            let names = request.components(separatedBy: "LOOSE FILES\n").last?.split(separator: "\n").filter { !$0.hasPrefix(" ") }.map(String.init) ?? []
            let piece = lock.withLock { () -> Int in
                if names.contains(where: { $0.hasPrefix("Downloads/Bag") }) { aboutTheBag += 1 }
                return names.contains(where: { $0.hasPrefix("Downloads/Bag") }) ? aboutTheBag : 0
            }
            if fails, piece == 2 { throw URLError(.timedOut) }
            return FilingReply(text: StandIn.text(of: names.map { FilingAssistantTests.answer($0, "leave") }), model: name)
        }
    }

    /// A loose folder asked about in several requests is said to be asked about anew only when every one of them
    /// was answered: then its new answer stands for all of it, and what waited for things inside it is out of
    /// date. With one request failed it is not said, and what waited stays.
    @Test func aLooseFolderIsAskedAboutAnewOnlyWhenAllOfItWasAnswered() async throws {
        let home = try crowded()
        let survey = home.survey()
        let bag = HomeSurvey.url(of: "Downloads/Bag", home: survey.home).standardized.path
        let whole = Given()
        let all = await FilingAssistant.run(survey: survey, model: FailsOnePiece(fails: false), deliver: { whole.add($0) })
        #expect(all.failedCalls == 0 && all.askedFolders?.contains(bag) == true)
        #expect(whole.all.flatMap(\.askedFolders).contains(bag))
        let part = Given()
        let some = await FilingAssistant.run(survey: survey, model: FailsOnePiece(fails: true), deliver: { part.add($0) })
        #expect(some.failedCalls == 1 && some.askedFolders?.contains(bag) == false)
        #expect(!part.all.flatMap(\.askedFolders).contains(bag))
        // The small folder, asked about in one answered request, is said as before.
        #expect(some.askedFolders?.isEmpty == false)
    }

    @Test func stoppingDuringALargeRequestDoesNotAskAgainInSmallOnes() async throws {
        let home = try crowded()
        let model = Narrow(pause: .seconds(30))
        let task = Task { await FilingAssistant.run(survey: home.survey(), model: model) }
        while model.asked.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        task.cancel()
        let run = await task.value
        #expect(run.stopped && run.calls.count == 1 && run.calls[0].error == "stopped" && run.fellBackFrom == nil)
        #expect(model.asked.count == 1 && run.filesNotAsked.isEmpty && run.proposals.isEmpty)
    }

    /// A developer's corner of the home: a repository, one whose ".git" is a file (a worktree), a plain project
    /// with a repository inside it (a submodule), and a repository four levels down.
    private func addCode(to home: Home) throws {
        for (path, text) in [
            ("Code/tidewatch/.git/HEAD", "ref: refs/heads/main\n"), ("Code/tidewatch/README.md", "tidewatch: how to build it"),
            ("Code/tidewatch/src/parser/table.swift", "// tidewatch parser"), ("Code/tidewatch/docs/screenshots/settings.png", "Picture: tidewatch settings"),
            ("Code/merlecast/.git", "gitdir: ../.worktrees/merlecast\n"), ("Code/merlecast/src/main.rs", "// merlecast"),
            ("Code/quillpad/README.md", "quillpad: notes"), ("Code/quillpad/src/pad.swift", "// quillpad"),
            ("Code/quillpad/vendor/libquill/.git", "gitdir: ../../.git/modules/libquill\n"), ("Code/quillpad/vendor/libquill/src/quill.c", "// libquill"),
            ("Work/Heron Labs/tools/deep/wrenbase/.git/HEAD", "ref: refs/heads/main\n"), ("Work/Heron Labs/tools/deep/wrenbase/main.go", "// wrenbase"),
        ] {
            let url = home.home.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: url)
        }
    }

    @Test func aGitRepositoryIsMarkedAndNotGoneInto() throws {
        let home = try Home()
        try addCode(to: home)
        let survey = home.survey()
        #expect(survey.repositories == ["Code/tidewatch", "Code/merlecast", "Code/quillpad/vendor/libquill", "Work/Heron Labs/tools/deep/wrenbase"])
        // Each is a kept folder with nothing read of it, and no folder inside one is a kept folder.
        #expect(survey.repositories.allSatisfy { survey.folders[$0] == [] })
        #expect(survey.order.filter { $0.hasPrefix("Code") } == ["Code", "Code/merlecast", "Code/quillpad", "Code/quillpad/src", "Code/quillpad/vendor",
                                                                 "Code/quillpad/vendor/libquill", "Code/tidewatch"])
        #expect(survey.order.last == "Work/Heron Labs/tools/deep/wrenbase")
        // A project that is no repository is folders like any others.
        #expect(survey.folders["Code/quillpad"]?.map(\.name) == ["README.md"] && survey.folders["Code/quillpad/src"]?.map(\.name) == ["pad.swift"])

        // The request says of each that it is one, at the top of the home and among the folders that may matter,
        // and shows nothing of what is in it.
        let shortlist = FolderShortlist(survey)
        let text = FilingPrompt.folders(for: [], survey: survey, shortlist: shortlist,
                                        also: ["Code/tidewatch", "Code/quillpad", "Work/Heron Labs/tools/deep/wrenbase"])
        #expect(text.hasPrefix("THE TOP OF THE HOME FOLDER, each folder with how many files are in it and its newest one (20 folders in all)\n"))
        #expect(text.contains("\nCode/  (no files of its own, 3 folders in it)\nCode/merlecast/  (a git repository)\n"
                              + "Code/quillpad/  (1 file, newest: README.md)\nCode/tidewatch/  (a git repository)\n"))
        #expect(text.hasSuffix("\nCode/quillpad/  (1 file)\n    README.md\n    folders in it: src, vendor\nCode/tidewatch/  (a git repository)\n"
                               + "Work/Heron Labs/tools/deep/wrenbase/  (a git repository)"))
        #expect(!text.contains("parser") && !text.contains("settings.png") && !text.contains("main.go") && !text.contains("quill.c"))
        // The word search still finds a repository by its name, so a download named for it is shown the mark.
        let readme = HomeSurvey.File(name: "tidewatch README.md", path: "Downloads/tidewatch README.md", modified: Date(), size: 26, text: "tidewatch: how to build it")
        let found = FilingPrompt.folders(for: [readme], survey: survey, shortlist: shortlist).components(separatedBy: "FOLDERS THAT MAY MATTER")
        #expect(found.count == 2 && found[1].contains("\nCode/  (0 files)\n    folders in it: merlecast, quillpad, tidewatch\n"))
        #expect(found[1].contains("\nCode/tidewatch/  (a git repository)"))
    }

    @Test func nothingIsFiledIntoAGitRepository() async throws {
        let home = try Home()
        try addCode(to: home)
        let survey = home.survey()
        let model = StandIn([[
            // The repository itself; a folder two levels inside one, written in another case; a folder that is not
            // there yet under one whose ".git" is a file; a repository inside a plain project; one far down.
            Self.answer("Downloads/empty.txt", "move", "Code/tidewatch", "its project"),
            Self.answer("Downloads/Invoice 103 Birch Dental.pdf", "move", "code/TIDEWATCH/docs/screenshots", "a picture of it"),
            Self.answer("Desktop/notes.txt", "move", "Code/merlecast/notes/new", "notes on it"),
            Self.answer("Downloads/scan0042.pdf", "move", "Code/quillpad/vendor/libquill", "the library"),
            Self.answer("Downloads/Water bill 2026-09 (1).pdf", "move", "Work/Heron Labs/tools/deep/wrenbase/docs/bills", "deep"),
            // A plain project's folder is a place like any other.
            Self.answer("Downloads/Water bill 2026-10.pdf", "move", "Code/quillpad/docs", "a plain project"),
            // A loose folder is no more welcome in a repository than a file.
            Self.answer("Downloads/Subfolder", "move", "Code/tidewatch/Subfolder", "the folder too"),
        ]])
        let run = await FilingAssistant.run(survey: survey, model: model)
        #expect(model.asked.count == 1)
        #expect(run.proposals.map(\.itemURL.lastPathComponent) == ["Water bill 2026-10.pdf"])
        #expect(run.proposals.first?.to == home.home.appendingPathComponent("Code/quillpad/docs").standardized.path)
        // Each of the others is set aside with the reason, and stays where it is.
        #expect(run.setAside.map(\.why) == Array(repeating: "A git repository: nothing is filed into one", count: 6))
        #expect(run.setAside.map(\.file) == ["Downloads/empty.txt", "Downloads/Invoice 103 Birch Dental.pdf", "Desktop/notes.txt", "Downloads/scan0042.pdf",
                                             "Downloads/Water bill 2026-09 (1).pdf", "Downloads/Subfolder"])
        #expect(FilingAssistant.repository(around: "Code/quillpad/vendor/libquill/src/deep", survey: survey) == "Code/quillpad/vendor/libquill")
        #expect(FilingAssistant.repository(around: "Code/quillpad/vendor", survey: survey) == nil && FilingAssistant.repository(around: "Home/Bills", survey: survey) == nil)

        // A repository the survey never met (made since the home was read) is found on the disk.
        try FileManager.default.createDirectory(at: home.home.appendingPathComponent("Home/Bills/.git"), withIntermediateDirectories: true)
        let later = await FilingAssistant.run(survey: survey, model: StandIn([[Self.answer("Downloads/Water bill 2026-10.pdf", "move", "Home/Bills/2026", "a bill")]]),
                                              only: ["Downloads/Water bill 2026-10.pdf"])
        #expect(later.proposals.isEmpty && later.setAside.map(\.why) == ["A git repository: nothing is filed into one"])
    }
}
