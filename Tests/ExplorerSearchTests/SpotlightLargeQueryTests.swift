import CoreServices
import Darwin
import Foundation
import Synchronization
import Testing
@testable import ExplorerSearch

extension SpotlightTests {
    /// Queries with tens of thousands of results, over everything in /System/Library. (One at a time, like
    /// everything in `SpotlightTests`: each keeps Spotlight and this process busy for seconds, and two of
    /// them running together would disturb each other's timings.)
    @Suite struct SpotlightLargeQueryTests {
        static let everything = "* = *"

        /// Counts what a runner delivers without keeping it, so that the memory measured is the runner's own.
        final class Tally: Sendable {
            struct Counts: Sendable {
                var events = 0
                var batches = 0
                var results = 0
                var largestBatch = 0
                var withDate = 0
                var first: ContinuousClock.Instant?
                var finished: ContinuousClock.Instant?
            }

            private let counts = Mutex(Counts())
            var current: Counts { counts.withLock { $0 } }

            func record(_ event: SpotlightEvent, dateAttribute: String? = nil) {
                let now = ContinuousClock.now
                counts.withLock { counts in
                    counts.events += 1
                    switch event {
                    case .added(let results):
                        counts.batches += 1
                        counts.results += results.count
                        counts.largestBatch = max(counts.largestBatch, results.count)
                        if let dateAttribute {
                            counts.withDate += results.filter { $0.attributes[dateAttribute]?.dateValue != nil }.count
                        }
                        if counts.first == nil { counts.first = now }
                    case .finishedGathering:
                        counts.finished = now
                    case .changed, .removed, .failed:
                        break
                    }
                }
            }

            func waitUntilFinished(_ timeout: Duration) async -> Bool {
                let deadline = ContinuousClock.now + timeout
                while current.finished == nil {
                    if ContinuousClock.now >= deadline { return false }
                    try? await Task.sleep(for: .milliseconds(10))
                }
                return true
            }
        }

        /// The memory this process is charged for right now, in megabytes (what Activity Monitor shows).
        static func footprint() -> Double {
            var usage = rusage_info_v2()
            let status = withUnsafeMutablePointer(to: &usage) { pointer in
                pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(getpid(), RUSAGE_INFO_V2, $0) }
            }
            return status == 0 ? Double(usage.ri_phys_footprint) / 1_048_576 : -1
        }

        // MARK: Kind numbers

        @Test func kindNumbersFindWhatApplesKindWordsFind() async throws {
            // `mdfind -interpret kind:pdf` is Apple's own reading of the kind; the group number has to find
            // the same items. /System/Library holds some of every named kind but two: it has no mail and no
            // calendar events (those two are matched with sample files, in the live tests).
            let absent: Set<SpotlightQueries.KindGroup> = [.mailAndMessages, .eventsAndReminders]
            var present = 0
            for group in SpotlightQueries.KindGroup.allCases {
                guard let keyword = group.keyword else { continue }
                let byWord = try await Mdfind.count(interpreting: "kind:\(keyword)", in: SystemFolders.library)
                let byNumber = try await gather(rawRequest(SpotlightQueries.kind(group), in: SystemFolders.library)).added.count
                #expect(byNumber == byWord, "kind:\(keyword)")
                if absent.contains(group) {
                    #expect(byNumber == 0, "kind:\(keyword)")
                } else {
                    #expect(byNumber > 0, "kind:\(keyword)")
                    present += 1
                }
            }
            #expect(present == 12)
        }

        @Test func theKindGroupsHoldEveryItemExactlyOnce() async throws {
            let all = try await Mdfind.count(literal: Self.everything, in: SystemFolders.library)
            var sum = 0
            for group in SpotlightQueries.KindGroup.allCases {
                sum += try await Mdfind.count(literal: SpotlightQueries.kind(group), in: SystemFolders.library)
            }
            #expect(sum == all)
            // "Other" is what no named kind takes: the largest group there.
            #expect(try await Mdfind.count(literal: SpotlightQueries.kind(.other), in: SystemFolders.library) > all / 4)
        }

        // MARK: Stopping while results are still coming in

        @Test func stopWhileGatheringFromAnotherQueue() async throws {
            let total = try await Mdfind.count(literal: Self.everything, in: SystemFolders.library)
            let stopper = DispatchQueue(label: "com.ferree.explorer.tests.stopper")
            // Up to three goes: on a machine busy with other work the query could, just possibly, be done
            // before this test gets to stop it, and then there was nothing to see.
            for attempt in 1...3 {
                let runner = try SpotlightQueryRunner(rawRequest(Self.everything, in: SystemFolders.library))
                let log = EventLog()
                runner.start(log.handler)
                #expect(await log.wait(.seconds(60)) { $0.count >= 1 })
                let mark = ContinuousClock.now
                let countWhenStopReturned = await withCheckedContinuation { (continuation: CheckedContinuation<Int, Never>) in
                    stopper.async {
                        runner.stop()
                        continuation.resume(returning: log.count)
                    }
                }
                let stopTook = ContinuousClock.now - mark
                if log.hasFinished, attempt < 3 { continue }

                let delivered = log.added.count
                #expect(delivered > 0 && delivered < total)
                try await Task.sleep(for: .milliseconds(500))
                // Nothing arrived after stop() returned, and a query stopped early never reports itself finished.
                #expect(log.count == countWhenStopReturned)
                #expect(!log.hasFinished)
                let state = runner.snapshot()
                #expect(!state.isRunning && state.observers == 0 && !state.hasHandler && state.remembered == 0)
                print("ExplorerSearch performance: stop() from another queue while gathering returned after \(seconds(stopTook)) s with \(delivered) of \(total) results delivered")
                return
            }
        }

        @Test func theEnginesOwnStopWhileGatheringFromAnotherThread() async throws {
            // What MDQueryStop itself does when it is called from a thread that is not the query's queue,
            // with results still coming in. (The runner always stops on the query's queue; this is the
            // engine's side of the question.)
            let total = try await Mdfind.count(literal: Self.everything, in: SystemFolders.library)
            let finishedName = try #require(kMDQueryDidFinishNotification) as String
            // Up to three goes, as above: the query must still be gathering when it is stopped.
            for attempt in 1...3 {
                let query = Unchecked(try #require(MDQueryCreate(kCFAllocatorDefault, Self.everything as CFString, nil, nil)))
                MDQuerySetSearchScope(query.value, [SystemFolders.library] as CFArray, 0)
                let queue = DispatchQueue(label: "com.ferree.explorer.tests.raw-query")
                MDQuerySetDispatchQueue(query.value, queue)
                let seen = Locked<[String]>([])
                var observers: [any NSObjectProtocol] = []
                for name in [kMDQueryProgressNotification, kMDQueryDidFinishNotification, kMDQueryDidUpdateNotification] {
                    let name = try #require(name) as String
                    observers.append(NotificationCenter.default.addObserver(forName: Notification.Name(name), object: query.value, queue: nil) { _ in
                        seen.change { $0.append(name) }
                    })
                }
                defer { observers.forEach(NotificationCenter.default.removeObserver) }

                queue.async { _ = MDQueryExecute(query.value, CFOptionFlags(kMDQueryWantsUpdates.rawValue)) }
                let deadline = ContinuousClock.now + .seconds(60)
                while seen.value.isEmpty, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(1)) }
                try #require(!seen.value.isEmpty, "no progress notification arrived")

                MDQueryStop(query.value)
                let notificationsAtReturn = seen.value.count
                let resultsAtReturn = MDQueryGetResultCount(query.value)
                if seen.value.contains(finishedName), attempt < 3 { continue }
                try await Task.sleep(for: .milliseconds(500))

                // It returns, and from then on the query is still: no further notification, no further result.
                #expect(seen.value.count == notificationsAtReturn)
                #expect(MDQueryGetResultCount(query.value) == resultsAtReturn)
                #expect(resultsAtReturn > 0 && resultsAtReturn < total)
                // Stopped before the end, it never posts the finished notification.
                #expect(!seen.value.contains(finishedName))
                return
            }
        }

        // MARK: Time and memory

        @Test func everyItemInSystemLibrary() async throws {
            let expected = try await Mdfind.count(literal: Self.everything, in: SystemFolders.library)
            try #require(expected > 50_000, "expected tens of thousands of items in /System/Library")

            var runner: SpotlightQueryRunner? = try SpotlightQueryRunner(rawRequest(Self.everything, in: SystemFolders.library))
            let query = WeakReference<MDQuery>()
            runner?.withQuery { query.object = $0 }
            let tally = Tally()
            let before = Self.footprint()
            let started = ContinuousClock.now
            runner?.start { tally.record($0) }
            try #require(await tally.waitUntilFinished(.seconds(180)), "the query did not finish gathering")
            let counts = tally.current
            let holding = Self.footprint()
            let state = try #require(runner?.snapshot())
            runner?.stop()
            let stopped = Self.footprint()
            // Letting go of the runner lets go of the engine's query and of every result object with it.
            runner = nil
            #expect(await isReleased(query))
            let released = Self.footprint()

            #expect(counts.results == expected)
            #expect(state.remembered == expected)
            #expect(state.unresolved == 0)
            // Batches stay small enough to hand on, however many results one notification announced.
            #expect(counts.largestBatch <= 2_000)
            #expect(counts.events == counts.batches + 1)
            let first = try #require(counts.first), finished = try #require(counts.finished)
            print("""
                ExplorerSearch performance: \(expected) results (every item in /System/Library), paths only: \
                first batch after \(seconds(first - started)) s, all delivered after \(seconds(finished - started)) s, \
                in \(counts.batches) batches of at most \(counts.largestBatch); \
                results found only by the pass at the end: \(state.foundAtFinish); \
                process memory \(Int(before)) MB before, \(Int(holding)) MB while the runner holds them \
                (\(Int(holding - before)) MB more, \(Int((holding - before) * 1_048_576 / Double(expected))) bytes a result), \
                \(Int(stopped)) MB after stop(), \(Int(released)) MB once the runner is let go
                """)
        }

        @Test func everyItemInSystemLibraryWithAnAttribute() async throws {
            // The same query asking for one attribute with each result, as Recents does: the batch read.
            let expected = try await Mdfind.count(literal: Self.everything, in: SystemFolders.library)
            let attribute = kMDItemContentCreationDate as String
            let runner = try SpotlightQueryRunner(rawRequest(Self.everything, in: SystemFolders.library, attributes: [attribute]))
            let tally = Tally()
            let before = Self.footprint()
            let started = ContinuousClock.now
            runner.start { tally.record($0, dateAttribute: attribute) }
            try #require(await tally.waitUntilFinished(.seconds(300)), "the query did not finish gathering")
            let counts = tally.current
            let holding = Self.footprint()
            runner.stop()

            #expect(counts.results == expected)
            // Nearly every file has a creation date in the index; the attribute came with those results.
            #expect(counts.withDate > expected / 2)
            let first = try #require(counts.first), finished = try #require(counts.finished)
            // (The memory figures of this second large query show whether the first one's memory was given
            // back for reuse: the process should stand about where it stood while the first runner held its
            // results, not that much higher again.)
            print("""
                ExplorerSearch performance: \(expected) results with one attribute each: first batch after \
                \(seconds(first - started)) s, all delivered after \(seconds(finished - started)) s; \
                \(counts.withDate) carried the attribute; process memory \(Int(before)) MB before, \
                \(Int(holding)) MB while the runner holds them
                """)
        }

        @Test func attributeReadsItemByItemInBatchesAndFromTheQuery() throws {
            // Three ways to a result's attribute: asking the item, asking a batch of items, and reading what
            // the query itself carries (how the runner does it). Fresh result objects, none of them read
            // before: four groups of 20,000.
            let size = 20_000
            let path = kMDItemPath as String, lastUsed = kMDItemLastUsedDate as String, created = kMDItemContentCreationDate as String
            func timed<Value>(_ read: () throws -> Value) rethrows -> (value: Value, seconds: Double) {
                let started = ContinuousClock.now
                let value = try read()
                return (value, seconds(ContinuousClock.now - started))
            }
            // Run synchronously, with no result looked at: what the engine itself takes for this many
            // results, to hold the runner's time against. Once plain, once carrying one attribute.
            func gathered(carrying attributes: [String]) throws -> (query: MDQuery, seconds: Double) {
                let query = try #require(MDQueryCreate(kCFAllocatorDefault, Self.everything as CFString, attributes.isEmpty ? nil : attributes as CFArray, nil))
                MDQuerySetSearchScope(query, [SystemFolders.library] as CFArray, 0)
                let execution = timed { MDQueryExecute(query, CFOptionFlags(kMDQuerySynchronous.rawValue)) }
                #expect(execution.value)
                return (query, execution.seconds)
            }
            let plain = try gathered(carrying: [])
            let total = MDQueryGetResultCount(plain.query)
            MDQueryStop(plain.query)
            let (query, carryingSeconds) = try gathered(carrying: [created])
            defer { MDQueryStop(query) }
            try #require(MDQueryGetResultCount(query) >= 4 * size)
            #expect(MDQueryGetResultCount(query) == total)
            print("""
                ExplorerSearch performance: the engine alone (one synchronous query, no result read) gathered \(total) \
                results in \(plain.seconds) s, and in \(carryingSeconds) s when the query carries one attribute
                """)

            func group(_ number: Int) throws -> [MDItem] {
                try (number * size..<(number + 1) * size).map {
                    Unmanaged<MDItem>.fromOpaque(try #require(MDQueryGetResultAtIndex(query, $0))).takeUnretainedValue()
                }
            }
            /// The batch call, 2,000 results at a time.
            func together(_ items: [MDItem], _ attributes: [String]) throws -> [[String: PropertyListValue]] {
                var values: [[String: PropertyListValue]] = []
                for start in stride(from: 0, to: items.count, by: 2_000) {
                    values += try #require(MetadataAttributes.valuesTogether(of: Array(items[start..<min(start + 2_000, items.count)]), attributes: attributes))
                }
                return values
            }
            /// What the query carries for the results at the first indexes.
            func carried(_ count: Int) -> [[String: PropertyListValue]] {
                (0..<count).map { index in
                    guard let pointer = MDQueryGetAttributeValueOfResultAtIndex(query, created as CFString, index),
                          let value = PropertyListValue(Unmanaged<AnyObject>.fromOpaque(pointer).takeUnretainedValue()) else { return [:] }
                    return [created: value]
                }
            }
            let first = try group(0), second = try group(1), third = try group(2), fourth = try group(3)

            let pathAlone = timed { first.map { MetadataAttributes.path(of: $0) } }
            let pathTogether = try timed { try together(second, [path]) }
            let attributeAlone = timed { third.map { MetadataAttributes.valuesAlone(of: $0, attributes: [lastUsed]) } }
            let attributeTogether = try timed { try together(fourth, [lastUsed]) }
            let attributeCarried = timed { carried(size) }

            func each(_ seconds: Double) -> String { String(format: "%.2f", seconds / Double(size) * 1_000_000) }
            print("""
                ExplorerSearch performance: reading \(size) fresh results, microseconds per result: \
                the path, asked of each item \(each(pathAlone.seconds)), from the batch call \(each(pathTogether.seconds)); \
                one other attribute, asked of each item \(each(attributeAlone.seconds)), from the batch call \(each(attributeTogether.seconds)), \
                from the query itself \(each(attributeCarried.seconds))
                """)

            // Every result has a path, whichever call is asked.
            let ownPaths = pathAlone.value.compactMap { $0 }
            #expect(ownPaths.count == size)
            #expect(pathTogether.value.count == size)
            // The batch call names some files differently: those on the data volume come back through
            // /System/Volumes/Data, where the item itself gives the path Finder shows. That is why the
            // runner asks each item for its path.
            let batchPaths = try together(first, [path]).map { $0[path]?.stringValue }
            var same = 0, throughTheDataVolume = 0, otherwise = 0
            for (own, batch) in zip(ownPaths, batchPaths) {
                if batch == own {
                    same += 1
                } else if batch == "/System/Volumes/Data" + own {
                    throughTheDataVolume += 1
                } else {
                    otherwise += 1
                }
            }
            #expect(same + throughTheDataVolume == size)
            #expect(otherwise == 0)
            #expect(ownPaths.allSatisfy { $0.hasPrefix(SystemFolders.library + "/") || $0 == SystemFolders.library })
            print("ExplorerSearch performance: of \(size) paths the batch call gave \(throughTheDataVolume) through /System/Volumes/Data and \(same) as the item itself gives them")

            // The three ways agree on the value. (Compared on the creation date: the last-used date of an
            // application can change between two readings.)
            #expect(attributeTogether.value.count == size)
            #expect(attributeCarried.value.count == size)
            let sample = Array(first.prefix(2_000))
            let alone = sample.map { MetadataAttributes.valuesAlone(of: $0, attributes: [created]) }
            #expect(try together(sample, [created]) == alone)
            #expect(Array(attributeCarried.value.prefix(2_000)) == alone)
            #expect(MetadataAttributes.values(of: sample, attributes: [created]) == alone)
            let dated = alone.filter { $0[created]?.dateValue != nil }.count
            #expect(dated > sample.count / 2)
        }
    }
}

/// Asking result objects themselves for their path and attributes, without a query: what the runner falls
/// back on when the query does not hold a result's values.
@Suite struct MetadataAttributesTests {
    private let names = ["kMDItemDisplayName", "kMDItemLastUsedDate"]
    private let lonely: [String: PropertyListValue] = ["kMDItemDisplayName": .string("asked alone")]

    @Test func theFormMacOS27ReturnsIsRead() {
        // One dictionary per item, attribute name to value; an attribute the item lacks has no entry.
        // Anything not asked for is left out.
        let date = Date(timeIntervalSinceReferenceDate: 1_000)
        let answers: [Any] = [
            ["kMDItemDisplayName": "one", "kMDItemLastUsedDate": date] as NSDictionary,
            ["kMDItemDisplayName": "two", "kMDItemPath": "/not/asked/for"] as NSDictionary,
            [:] as NSDictionary,
        ]
        let values = MetadataAttributes.values(from: answers, count: 3, attributes: names) { _ in lonely }
        #expect(values == [
            ["kMDItemDisplayName": .string("one"), "kMDItemLastUsedDate": .date(date)],
            ["kMDItemDisplayName": .string("two")],
            [:],
        ])
    }

    @Test func theFormTheHeaderDescribesIsReadToo() {
        // MDItem.h: a list of values in the order asked, a null for a missing attribute, and a null
        // instead of the list for an item that cannot be reached, which is then asked on its own.
        let date = Date(timeIntervalSinceReferenceDate: 2_000)
        let answers: [Any] = [
            ["one", NSNull()] as NSArray,
            NSNull(),
            [NSNull(), date] as NSArray,
        ]
        let asked = Locked<[Int]>([])
        let values = MetadataAttributes.values(from: answers, count: 3, attributes: names) { index in
            asked.change { $0.append(index) }
            return lonely
        }
        #expect(values == [
            ["kMDItemDisplayName": .string("one")],
            lonely,
            ["kMDItemLastUsedDate": .date(date)],
        ])
        #expect(asked.value == [1])
    }

    @Test func anAnswerThatDoesNotFitIsNotGuessedAt() {
        // The wrong number of entries: the batch is not usable as a whole.
        #expect(MetadataAttributes.values(from: [["kMDItemDisplayName": "x"] as NSDictionary], count: 2, attributes: names) { _ in lonely } == nil)
        // An entry of the wrong shape (a list of the wrong length, something else entirely): that item
        // is asked on its own.
        let odd: [Any] = [["only one value"] as NSArray, "text"]
        #expect(MetadataAttributes.values(from: odd, count: 2, attributes: names) { _ in lonely } == [lonely, lonely])
    }

    @Test func whatTheBatchAnswerLeavesOutForAFewItemsIsAskedOfThem() {
        // Three items: the batch call came back without the second one's date (as it can for a file
        // indexed a moment ago). That item is asked itself, for that attribute only.
        let date = Date(timeIntervalSinceReferenceDate: 3_000), found = Date(timeIntervalSinceReferenceDate: 4_000)
        let batch: [[String: PropertyListValue]] = [
            ["kMDItemDisplayName": .string("one"), "kMDItemLastUsedDate": .date(date)],
            ["kMDItemDisplayName": .string("two")],
            ["kMDItemDisplayName": .string("three"), "kMDItemLastUsedDate": .date(date)],
        ]
        let asked = Locked<[String]>([])
        let filled = MetadataAttributes.fillingGaps(in: batch, attributes: names) { index, name in
            asked.change { $0.append("\(index) \(name)") }
            return .date(found)
        }
        #expect(asked.value == ["1 kMDItemLastUsedDate"])
        #expect(filled == [batch[0], ["kMDItemDisplayName": .string("two"), "kMDItemLastUsedDate": .date(found)], batch[2]])
        // An item that has no such attribute when asked stays without it; nothing else changes.
        #expect(MetadataAttributes.fillingGaps(in: batch, attributes: names) { _, _ in nil } == batch)
        // With nothing left out, nothing is asked.
        let complete = [batch[0], batch[2]]
        #expect(MetadataAttributes.fillingGaps(in: complete, attributes: names) { _, _ in .string("never asked") } == complete)
    }

    @Test func anAttributeManyItemsLackIsNotAskedForOneByOne() {
        // Up to the limit the items are asked; one more, and the attribute is taken to be one that many
        // files simply do not have: asking each would cost more than the whole batch call.
        #expect(MetadataAttributes.gapLimit == 64)
        let named: [String: PropertyListValue] = ["kMDItemDisplayName": .string("x")]
        for (count, questions) in [(64, 64), (65, 0), (2_000, 0)] {
            let asked = Locked(0)
            let filled = MetadataAttributes.fillingGaps(in: [[String: PropertyListValue]](repeating: named, count: count), attributes: names) { _, _ in
                asked.change { $0 += 1 }
                return nil
            }
            #expect(asked.value == questions, "\(count) items without the date")
            #expect(filled.count == count)
        }
        // The limit is per attribute: here every item lacks the date and only two lack the name.
        let asked = Locked<[String]>([])
        var mixed = [[String: PropertyListValue]](repeating: named, count: 100)
        mixed[3] = [:]
        mixed[70] = [:]
        _ = MetadataAttributes.fillingGaps(in: mixed, attributes: names) { index, name in
            asked.change { $0.append("\(index) \(name)") }
            return nil
        }
        #expect(asked.value == ["3 kMDItemDisplayName", "70 kMDItemDisplayName"])
    }

    @Test func nothingToReadGivesNothing() {
        #expect(MetadataAttributes.values(of: [], attributes: names).isEmpty)
        #expect(MetadataAttributes.values(of: [], attributes: []).isEmpty)
    }

    @Test func theSystemAnswersTheBatchCallWithOneDictionaryPerItem() throws {
        // What `MDItemsCopyAttributes` really returns on this system: for every item a dictionary from
        // attribute name to value, with no entry for an attribute the item lacks. (MDItem.h describes a
        // list of values with nulls; `values(from:…)` reads both.) Should a later macOS answer in a form
        // that is neither, every item would silently be asked on its own, at a hundred times the cost:
        // this is where that shows.
        let paths = ["/System/Applications/Calculator.app", "/System/Applications/TextEdit.app", "/System/Library/CoreServices/Finder.app"]
        let items = try paths.map { try #require(MDItemCreate(kCFAllocatorDefault, $0 as CFString)) }
        let name = kMDItemDisplayName as String, size = kMDItemFSSize as String
        let asked = [name, "kMDItemNoSuchAttributeAnywhere", size]
        let answers = try #require(MDItemsCopyAttributes(items as CFArray, asked as CFArray) as? [Any])
        #expect(answers.count == items.count)
        let tables = answers.compactMap { $0 as? [String: Any] }
        #expect(tables.count == items.count)
        #expect(tables.allSatisfy { Set($0.keys) == [name, size] })
        // And read through this module, no item had to be asked on its own.
        let alone = Locked(0)
        let values = MetadataAttributes.values(from: answers, count: items.count, attributes: asked) { _ in
            alone.change { $0 += 1 }
            return [:]
        }
        #expect(alone.value == 0)
        #expect(values?.count == items.count)
        #expect(values?.allSatisfy { $0[name]?.stringValue?.isEmpty == false && ($0[size]?.intValue ?? 0) > 0 && $0.count == 2 } == true)
    }

    @Test func realFilesAreReadTheSameEitherWay() throws {
        let paths = ["/System/Applications/Calculator.app", "/System/Applications/TextEdit.app", "/System/Library/CoreServices/Finder.app"]
        let items = try paths.map { try #require(MDItemCreate(kCFAllocatorDefault, $0 as CFString)) }
        let attributes = [kMDItemDisplayName as String, kMDItemContentTypeTree as String, kMDItemFSSize as String, "kMDItemNoSuchAttributeAnywhere"]
        let together = try #require(MetadataAttributes.valuesTogether(of: items, attributes: attributes))
        let alone = items.map { MetadataAttributes.valuesAlone(of: $0, attributes: attributes) }
        #expect(together == alone)

        #expect(items.map { MetadataAttributes.path(of: $0) } == paths)
        let values = MetadataAttributes.values(of: items, attributes: attributes)
        #expect(values == alone)
        let complete = values.filter { values in
            let name = values[kMDItemDisplayName as String]?.stringValue ?? ""
            let types = values[kMDItemContentTypeTree as String]?.flattenedStrings ?? []
            let size = values[kMDItemFSSize as String]?.intValue ?? 0
            return values.count == 3 && !name.isEmpty && types.contains("com.apple.application") && size > 0
        }
        #expect(complete.count == paths.count)
        // With no attributes asked for, an empty dictionary for each item.
        #expect(MetadataAttributes.values(of: items, attributes: []) == [[:], [:], [:]])
    }

    @Test func anItemsPathFollowsTheFileAtOnce() throws {
        // The path an item reports is where its file is now, with no wait for Spotlight to index the
        // change: renamed, the item gives the new path at once; deleted, it gives none. (The folder is
        // one Spotlight indexes, but nothing here waits for it to.) This is what lets the runner tell a
        // rename by comparing paths, and why it has to remember the path of a result that is removed.
        let scratch = try ScratchFolder()
        defer { scratch.remove() }
        let made = try scratch.create("\(scratch.word) made.txt")
        let item = try #require(MDItemCreate(kCFAllocatorDefault, made as CFString))
        #expect(MetadataAttributes.path(of: item) == made)
        let renamed = scratch.file("\(scratch.word) renamed.txt")
        try FileManager.default.moveItem(atPath: made, toPath: renamed)
        #expect(MetadataAttributes.path(of: item) == renamed)
        let moved = try scratch.createFolder("deeper") + "/\(scratch.word) renamed.txt"
        try FileManager.default.moveItem(atPath: renamed, toPath: moved)
        #expect(MetadataAttributes.path(of: item) == moved)
        try FileManager.default.removeItem(atPath: moved)
        #expect(MetadataAttributes.path(of: item) == nil)
    }

    @Test func aFileThatDoesNotExistHasNoItem() {
        // The fixtures above rely on this: an item can only be made for a file that is there.
        #expect(MDItemCreate(kCFAllocatorDefault, "/System/Applications/explorer-tests-no-such-app.app" as CFString) == nil)
    }
}
