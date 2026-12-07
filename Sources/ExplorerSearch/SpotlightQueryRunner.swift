import CoreServices
import Dispatch
import Foundation
import Synchronization

/// Why a query could not be run.
public enum SpotlightQueryError: Error, Sendable, Equatable {
    /// The engine would not take the query string: it is empty or not valid query syntax. Carries the
    /// string that was refused. Reachable from a hand-written raw query or a damaged smart folder.
    case malformedQuery(String)
    /// The engine took the query but did not start it.
    case notStarted
}

/// One file found by a query.
public struct SpotlightResult: Sendable, Hashable {
    /// The file's path, as Spotlight reports it.
    public let path: String
    /// The values of the attributes the request asked for, by attribute name. An attribute the file does
    /// not have is absent.
    public let attributes: [String: PropertyListValue]

    /// A result from its path and the attribute values read with it.
    public init(path: String, attributes: [String: PropertyListValue] = [:]) {
        self.path = path
        self.attributes = attributes
    }
}

/// A result that is still a match but whose file changed.
public struct SpotlightChange: Sendable, Hashable {
    /// The path this result was last reported under.
    public let previousPath: String
    /// The result as it is now.
    public let result: SpotlightResult

    /// A change from the path last reported to the result as it is now.
    public init(previousPath: String, result: SpotlightResult) {
        self.previousPath = previousPath
        self.result = result
    }

    /// True when the file was renamed or moved: it is now at another path.
    public var isMove: Bool { previousPath != result.path }
}

/// What a running query reports, in this order: `.added` batches while the first results are gathered,
/// `.finishedGathering` once, then `.added`, `.changed` and `.removed` as files start, continue or stop
/// matching. `.failed` ends the query.
public enum SpotlightEvent: Sendable, Equatable {
    /// More matches: the next batch of first results, or files that have just started to match.
    case added([SpotlightResult])
    /// Every file that matched when the query started has been delivered. Live updates follow.
    case finishedGathering
    /// Results whose files changed and still match. A change of path is a rename or a move.
    case changed([SpotlightChange])
    /// Results that no longer match (deleted, moved out of scope, or changed so they don't match), by the
    /// path each was last reported under.
    case removed([String])
    /// The query could not be run. No further event follows.
    case failed(SpotlightQueryError)
}

/// Runs one search live through `MDQuery`, the engine Finder's own search box uses.
///
/// Create it with a request, `start` it once with a handler, and `stop` (or `cancel`) it when the results
/// are no longer shown. A query runs once: new text, another scope or other criteria mean a new runner.
///
/// **Where events arrive.** The handler is called on the runner's own serial queue, never on the main
/// thread, one event at a time and in order. That is deliberate: whoever turns results into rows (reading
/// each file's attributes from disk) does that slow work right there, off the main thread and already in
/// order, and then hops to the main actor with finished rows. An `AsyncStream` would give the same order
/// but could not promise that nothing is delivered once `stop()` has returned.
///
/// **Ending.** `stop()` waits until a delivery in progress has ended; when it returns, the handler will
/// not be called again. It must not be called while the handler is blocked waiting for the calling
/// thread. `cancel()` never waits: the one delivery that may be under way at that moment still runs to
/// its end, and nothing is delivered after it; it is the one to use from the main thread. Both release
/// the handler. A runner that is simply let go cancels itself.
///
/// **Identity of results.** The engine hands out one object per result and names removed and changed
/// results by that object. A removed file usually has no path left to ask for, so the runner remembers
/// the path it last reported for every result object and reports removals and renames by that path.
///
/// **Paths and attributes.** Every result is asked for its path itself: that takes a few microseconds,
/// gives the path Finder shows, and follows the file at once when it is renamed or moved. The other
/// attributes a request asks for (`SpotlightRequest.attributes`) are carried by the query and read from
/// it, so each result arrives with the values the engine matched it on, and a changed result with its
/// new ones.
public final class SpotlightQueryRunner: Sendable {
    /// What a runner calls with each event, on the runner's queue.
    public typealias Handler = @Sendable (SpotlightEvent) -> Void

    /// The label of every runner's queue (each runner has a queue of its own with this label).
    public static let queueLabel = "com.ferree.explorer.spotlight-query"

    /// The search this runner was created for.
    public let request: SpotlightRequest

    private let queue: DispatchSerialQueue
    private let core: Core
    private let ended: EndFlag

    /// Marks each runner's queue, so `stop()` can tell it is being called from inside the handler.
    private static let queueKey = DispatchSpecificKey<ObjectIdentifier>()

    /// Prepares the query. Nothing runs until `start`.
    /// - Throws: `SpotlightQueryError.malformedQuery` when the engine refuses the query string.
    public init(_ request: SpotlightRequest) throws(SpotlightQueryError) {
        let queue = DispatchSerialQueue(label: Self.queueLabel, qos: .userInitiated)
        queue.setSpecific(key: Self.queueKey, value: ObjectIdentifier(queue))
        let ended = EndFlag()
        self.core = try Core(request: request, queue: queue, ended: ended)
        self.request = request
        self.queue = queue
        self.ended = ended
    }

    deinit {
        // Never blocks: the owner may be letting go on the main thread while a batch is being delivered.
        ended.set()
        queue.async { [core] in core.assumeIsolated { $0.stop() } }
    }

    /// Starts the query and delivers its events to `handler` on the runner's queue. Only the first call
    /// does anything. Returns at once; a query the engine does not start reports `.failed`.
    public func start(_ handler: @escaping Handler) {
        queue.async { [core] in core.assumeIsolated { $0.start(handler) } }
    }

    /// Ends the query and waits for a delivery in progress to end: when this returns, the handler will not
    /// be called again. Safe to call more than once, from any thread, and from inside the handler (where
    /// it cannot wait for the delivery it is part of; no further event follows that one).
    public func stop() {
        ended.set()
        if isOnQueue {
            core.assumeIsolated { $0.stop() }
        } else {
            queue.sync { core.assumeIsolated { $0.stop() } }
        }
    }

    /// Ends the query without waiting: a delivery under way at this moment still runs to its end, nothing
    /// is delivered after it, and the query itself is taken down as soon as the runner's queue is free.
    /// For callers that must not block, such as the main thread while a slow handler is at work.
    public func cancel() {
        ended.set()
        queue.async { [core] in core.assumeIsolated { $0.stop() } }
    }

    private var isOnQueue: Bool {
        DispatchQueue.getSpecific(key: Self.queueKey) == ObjectIdentifier(queue)
    }

    // MARK: Looking inside, for tests

    /// The Swift language mode this file was compiled in. A test checks it is 6: the wrapper around the
    /// engine has to hold under complete concurrency checking, not merely build in Swift 5 mode.
    static let swiftLanguageMode: Int = {
        #if swift(>=6)
        return 6
        #else
        return 5
        #endif
    }()

    /// What the runner holds at this moment, read on its queue.
    struct Snapshot: Sendable, Equatable {
        /// Result objects with a remembered path.
        var remembered: Int
        /// Result objects that had no path when they were read.
        var unresolved: Int
        /// Notification observers still registered.
        var observers: Int
        /// Results first found by the pass over every index when gathering ended, not by reading new
        /// indexes as they were announced. Zero as long as the engine appends results in order.
        var foundAtFinish: Int
        var isRunning: Bool
        var hasHandler: Bool
    }

    /// The runner's state, read on its queue (waits for a delivery in progress).
    func snapshot() -> Snapshot {
        queue.sync { core.assumeIsolated { $0.snapshot() } }
    }

    /// Hands the engine's query object to `body` on the runner's queue.
    func withQuery<T: Sendable>(_ body: @Sendable (MDQuery) -> T) -> T {
        queue.sync { core.assumeIsolated { $0.withQuery(body) } }
    }

    // MARK: - The end flag

    /// Set once when the runner is told to end, from any thread; read before every delivery.
    private final class EndFlag: Sendable {
        private let value = Atomic<Bool>(false)
        var isSet: Bool { value.load(ordering: .acquiring) }
        func set() { value.store(true, ordering: .releasing) }
    }

    // MARK: - The query and everything known about its results

    /// Owns the `MDQuery` and all bookkeeping. Its executor is the runner's serial queue, which is also
    /// the queue the engine delivers on: the engine's notifications arrive already inside this actor, and
    /// every piece of state below is only ever touched there.
    private actor Core {
        private enum Phase { case idle, gathering, live, stopped }

        /// One notification from the engine, reduced to what is acted on.
        private struct Note {
            enum Kind { case progress, finished, updated }
            var kind: Kind
            var added: [MDItem] = []
            var changed: [MDItem] = []
            var removed: [MDItem] = []
        }

        /// How many results are read and delivered at a time. A notification can announce tens of
        /// thousands of new results; delivering them in pieces keeps each handler call short and lets
        /// `cancel()` take effect between pieces.
        private static let batchSize = 2_000

        nonisolated let queue: DispatchSerialQueue
        nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }

        /// A result object with the values the query holds for it.
        private typealias Read = (item: MDItem, values: [String: PropertyListValue])

        private let query: MDQuery
        /// The attributes delivered with every result, besides its path.
        private let attributes: [String]
        /// The same names as the engine wants them, made once.
        private let attributeNames: [(name: String, key: CFString)]
        private let ended: EndFlag

        private var phase = Phase.idle
        private var handler: Handler?
        private var observers: [any NSObjectProtocol] = []
        /// Result object -> the path last reported for it.
        private var remembered: [MDItem: String] = [:]
        /// Result objects that had no path when read (the file went away in between, or the item is not
        /// a file). Never reported; kept so the index arithmetic and later changes account for them.
        private var unresolved: Set<MDItem> = []
        /// How many of the query's results, counted from index 0, have been read.
        private var fetched = 0
        /// How many results only the pass at the end of gathering found (see `reconcile`).
        private var foundAtFinish = 0

        init(request: SpotlightRequest, queue: DispatchSerialQueue, ended: EndFlag) throws(SpotlightQueryError) {
            let string = request.queryString
            // The attributes a request asks for are made value-list attributes of the query: the engine
            // then delivers their values with the results, and they are read from the query itself (see
            // `values(at:)` for why they are not asked of the files afterwards). A request that asks for
            // none pays nothing. No sorting attributes ever: sorting is the view's, and a sorted list
            // would put new results anywhere instead of at its end.
            let valueLists: CFArray? = request.attributes.isEmpty ? nil : request.attributes as CFArray
            guard let query = MDQueryCreate(kCFAllocatorDefault, string as CFString, valueLists, nil) else {
                throw .malformedQuery(string)
            }
            if !request.scopes.isEmpty {
                MDQuerySetSearchScope(query, request.scopes as CFArray, 0)
            }
            if let maxCount = request.maxCount, maxCount > 0 {
                MDQuerySetMaxCount(query, maxCount)
            }
            // The first results quickly (a screenful, or whatever is there after a tenth of a second), the
            // rest in large steps; live changes at most twice a second.
            MDQuerySetBatchingParameters(query, MDQueryBatchingParams(
                first_max_num: 200, first_max_ms: 100,
                progress_max_num: 5_000, progress_max_ms: 250,
                update_max_num: 500, update_max_ms: 500))
            MDQuerySetDispatchQueue(query, queue)
            self.query = query
            self.queue = queue
            self.ended = ended
            self.attributes = request.attributes
            self.attributeNames = request.attributes.map { ($0, $0 as CFString) }
        }

        func start(_ handler: @escaping Handler) {
            guard phase == .idle, !ended.isSet else { return }
            phase = .gathering
            self.handler = handler
            let center = NotificationCenter.default
            let names: [(CFString?, Note.Kind)] = [
                (kMDQueryProgressNotification, .progress),
                (kMDQueryDidFinishNotification, .finished),
                (kMDQueryDidUpdateNotification, .updated),
            ]
            for (name, kind) in names {
                guard let name else { continue }
                // The engine posts these to the default centre only, with the query as the object, on
                // the query's queue (an experiment).
                observers.append(center.addObserver(forName: Notification.Name(name as String), object: query, queue: nil) {
                    [weak self] notification in
                    self?.received(notification, kind: kind)
                })
            }
            // Called here, on the query's own queue. No run loop is involved: the queue set above is what
            // the engine delivers on.
            if !MDQueryExecute(query, CFOptionFlags(kMDQueryWantsUpdates.rawValue)) {
                deliver(.failed(.notStarted))
                stop()
            }
        }

        func stop() {
            guard phase != .stopped else { return }
            let wasRunning = phase == .gathering || phase == .live
            phase = .stopped
            handler = nil
            // Observers first: stopping can post a last progress notification from inside MDQueryStop.
            for observer in observers { NotificationCenter.default.removeObserver(observer) }
            observers.removeAll()
            if wasRunning { MDQueryStop(query) }
            remembered.removeAll()
            unresolved.removeAll()
        }

        func snapshot() -> Snapshot {
            Snapshot(remembered: remembered.count, unresolved: unresolved.count, observers: observers.count,
                     foundAtFinish: foundAtFinish, isRunning: phase == .gathering || phase == .live,
                     hasHandler: handler != nil)
        }

        func withQuery<T: Sendable>(_ body: @Sendable (MDQuery) -> T) -> T {
            body(query)
        }

        // MARK: Notifications

        /// Entry point for the engine's notifications. They are posted on the runner's queue, which is
        /// this actor's executor, so the work is done in place. Should one ever arrive on another thread
        /// it is passed to the queue instead of being handled there.
        private nonisolated func received(_ notification: Notification, kind: Note.Kind) {
            var note = Note(kind: kind)
            if let info = notification.userInfo {
                note.added = Self.items(info, kMDQueryUpdateAddedItems)
                note.changed = Self.items(info, kMDQueryUpdateChangedItems)
                note.removed = Self.items(info, kMDQueryUpdateRemovedItems)
            }
            // The result objects are not Sendable, and the compiler cannot know that this thread is
            // already the actor's. They are handed to the actor and not used here again.
            nonisolated(unsafe) let handedOver = note
            if DispatchQueue.getSpecific(key: SpotlightQueryRunner.queueKey) == ObjectIdentifier(queue) {
                assumeIsolated { $0.handle(handedOver) }
            } else {
                queue.async { self.assumeIsolated { $0.handle(handedOver) } }
            }
        }

        private static func items(_ info: [AnyHashable: Any], _ key: CFString?) -> [MDItem] {
            guard let key else { return [] }
            return info[key as String] as? [MDItem] ?? []
        }

        private func handle(_ note: Note) {
            // `isActive` is asked again after every step that calls the handler: the handler may stop the
            // runner.
            guard isActive else { return }
            // Removals first, so a file replaced by another at the same path is reported as gone before
            // its replacement is reported as new.
            applyRemoved(note.removed, shiftsUnreadIndex: phase == .gathering)
            guard isActive else { return }
            applyChanged(note.changed)
            guard isActive else { return }
            switch note.kind {
            case .progress:
                // A progress notification does not list the new results (MDQuery.h: to avoid creating
                // them); they are the indexes not read yet.
                if phase == .gathering { fetchNewResults() }
            case .finished:
                guard phase == .gathering else { return }
                fetchNewResults()
                guard isActive else { return }
                reconcile()
                guard isActive else { return }
                phase = .live
                deliver(.finishedGathering)
            case .updated:
                report(added: read(note.added))
            }
        }

        private var isActive: Bool {
            (phase == .gathering || phase == .live) && !ended.isSet
        }

        // MARK: Reading results

        /// Reads the results at the indexes not read yet and reports the new ones.
        private func fetchNewResults() {
            var fresh: [Read] = []
            // The list must not change while indexes are walked.
            MDQueryDisableUpdates(query)
            let count = MDQueryGetResultCount(query)
            if fetched < count {
                fresh.reserveCapacity(count - fetched)
                for index in fetched..<count {
                    guard let item = result(at: index) else { continue }
                    if remembered[item] == nil { fresh.append((item, values(at: index))) }
                }
            }
            fetched = count
            MDQueryEnableUpdates(query)
            report(added: fresh)
        }

        /// One pass over every result when gathering ends, so that what was delivered is exactly what the
        /// query holds, whatever order the results arrived in: anything not delivered yet is delivered,
        /// and anything delivered that the query no longer holds is reported as removed.
        private func reconcile() {
            var missing: [Read] = []
            // Results that had no path when first read may have one by now.
            var retry: [Read] = []
            var accountedFor = 0
            var stale: [MDItem] = []
            MDQueryDisableUpdates(query)
            let count = MDQueryGetResultCount(query)
            for index in 0..<count {
                guard let item = result(at: index) else { continue }
                if remembered[item] != nil {
                    accountedFor += 1
                } else if unresolved.contains(item) {
                    accountedFor += 1
                    retry.append((item, values(at: index)))
                } else {
                    missing.append((item, values(at: index)))
                }
            }
            if accountedFor != remembered.count + unresolved.count {
                var current = Set<MDItem>(minimumCapacity: count)
                for index in 0..<count {
                    if let item = result(at: index) { current.insert(item) }
                }
                stale = remembered.keys.filter { !current.contains($0) } + unresolved.filter { !current.contains($0) }
            }
            fetched = count
            MDQueryEnableUpdates(query)
            foundAtFinish = missing.count

            applyRemoved(stale, shiftsUnreadIndex: false)
            guard isActive else { return }
            report(added: missing + retry)
        }

        /// The result object at an index. The engine returns it unretained; ARC takes its own reference.
        private func result(at index: CFIndex) -> MDItem? {
            guard let pointer = MDQueryGetResultAtIndex(query, index) else { return nil }
            return Unmanaged<MDItem>.fromOpaque(pointer).takeUnretainedValue()
        }

        /// The values of the requested attributes that the query itself holds for the result at an
        /// index. Call it with updates disabled, so that the index still means the same result.
        ///
        /// Why from the query and not from the file: the two calls that ask a file for its attributes
        /// (`MDItemCopyAttribute`, `MDItemsCopyAttributes`) can answer for a moment as if a file indexed
        /// just now had not been indexed yet, and nothing announces when they catch up. In an experiment
        /// with files that a query matched on their last-opened date while they were being indexed, the
        /// query held that date for all 480 results, the batch call came back without it for 4 and the
        /// single call for 2; in a test run a document was delivered to "Recents" with no date at all.
        /// What the query holds is what it matched on, and it follows later changes (a changed result
        /// carries its new value here by the time the change is announced). It is also the cheapest
        /// to read: about 0.4 microseconds a value against 1.5 from the batch call and 220 from the
        /// single call (the performance test prints them). The price is memory in the query: measured
        /// once, a date held this way cost about 30 bytes a result and a file name about 55.
        private func values(at index: CFIndex) -> [String: PropertyListValue] {
            guard !attributeNames.isEmpty else { return [:] }
            var values: [String: PropertyListValue] = [:]
            for attribute in attributeNames {
                guard let pointer = MDQueryGetAttributeValueOfResultAtIndex(query, attribute.key, index) else { continue }
                // Returned unretained, like the result objects.
                let object = Unmanaged<AnyObject>.fromOpaque(pointer).takeUnretainedValue()
                if let value = PropertyListValue(object) { values[attribute.name] = value }
            }
            return values
        }

        /// What the query holds for result objects that a live update names (added or changed ones).
        /// The engine names them by object; where each stands in the list is asked of the query. A
        /// result that is not in the list after all (not seen in practice) is asked for its attributes
        /// itself instead.
        private func read(_ items: [MDItem]) -> [Read] {
            guard !attributeNames.isEmpty else { return items.map { ($0, [:]) } }
            var reads: [Read] = []
            reads.reserveCapacity(items.count)
            var notListed: [Int] = []
            MDQueryDisableUpdates(query)
            for item in items {
                let index = MDQueryGetIndexOfResult(query, Unmanaged.passUnretained(item).toOpaque())
                if index == kCFNotFound {
                    notListed.append(reads.count)
                    reads.append((item, [:]))
                } else {
                    reads.append((item, values(at: index)))
                }
            }
            MDQueryEnableUpdates(query)
            if !notListed.isEmpty {
                let asked = MetadataAttributes.values(of: notListed.map { reads[$0].item }, attributes: attributes)
                for (position, values) in zip(notListed, asked) { reads[position].values = values }
            }
            return reads
        }

        /// Asks each new result for its path and delivers the ones that have one, in batches.
        private func report(added reads: [Read]) {
            var start = 0
            while start < reads.count, isActive {
                let end = min(start + Self.batchSize, reads.count)
                var results: [SpotlightResult] = []
                results.reserveCapacity(end - start)
                for read in reads[start..<end] where remembered[read.item] == nil {
                    if let path = MetadataAttributes.path(of: read.item) {
                        unresolved.remove(read.item)
                        remembered[read.item] = path
                        results.append(SpotlightResult(path: path, attributes: read.values))
                    } else {
                        unresolved.insert(read.item)
                    }
                }
                start = end
                if !results.isEmpty { deliver(.added(results)) }
            }
        }

        /// Forgets result objects the query no longer holds and reports the paths they were delivered
        /// under. While results are still being read by index, a result leaving the list moves the ones
        /// after it down, and the next unread index with them.
        private func applyRemoved(_ items: [MDItem], shiftsUnreadIndex: Bool) {
            guard !items.isEmpty else { return }
            var paths: [String] = []
            var forgotten = 0
            for item in items {
                if let path = remembered.removeValue(forKey: item) {
                    paths.append(path)
                    forgotten += 1
                } else if unresolved.remove(item) != nil {
                    forgotten += 1
                }
            }
            if shiftsUnreadIndex { fetched = max(0, fetched - forgotten) }
            if !paths.isEmpty { deliver(.removed(paths)) }
        }

        /// Reports results whose files changed and still match: with the path each was last delivered
        /// under, so that a different path now shows as a rename or move.
        private func applyChanged(_ items: [MDItem]) {
            guard !items.isEmpty else { return }
            var changes: [SpotlightChange] = []
            var gone: [String] = []
            var appeared: [SpotlightResult] = []
            for (item, values) in read(items) {
                let previous = remembered[item]
                if let path = MetadataAttributes.path(of: item) {
                    let result = SpotlightResult(path: path, attributes: values)
                    remembered[item] = path
                    if let previous {
                        changes.append(SpotlightChange(previousPath: previous, result: result))
                    } else {
                        // Known without a path until now (or never read): to the handler it is new.
                        unresolved.remove(item)
                        appeared.append(result)
                    }
                } else if let previous {
                    // Still a match, but its path cannot be read any more: nothing a file view can show.
                    remembered.removeValue(forKey: item)
                    unresolved.insert(item)
                    gone.append(previous)
                }
            }
            if !gone.isEmpty { deliver(.removed(gone)) }
            if !changes.isEmpty { deliver(.changed(changes)) }
            if !appeared.isEmpty { deliver(.added(appeared)) }
        }

        private func deliver(_ event: SpotlightEvent) {
            // Checked before every call: `cancel()` and `stop()` set the flag from other threads, and the
            // handler itself may have stopped the runner during the previous call.
            guard !ended.isSet, let handler else { return }
            handler(event)
        }
    }
}
