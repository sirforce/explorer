import Foundation
import os

/// The changes to files the user asks for, each of which can be undone: rename, new folder, new folder
/// with the selection.
///
/// One of these exists for the whole app, with one undo list for file changes (text fields keep their own
/// typing undo). The work itself is done by `FileChanges` on one background queue, one change after the
/// other, so two changes never race each other and nothing here blocks the main thread.
///
/// Undoing first checks that the item is still the one the change left there (its file identity): if it
/// was replaced or moved since, the undo is refused and says so, instead of touching another file.
@MainActor public final class FileOperations {
    /// The undo list for file changes. Its action names are Finder's ("Rename", "New Folder", …), so the
    /// Edit menu reads "Undo Rename".
    public let undoManager = UndoManager()

    /// Told when an undo or a redo could not be carried out, with a sentence for the user.
    public var onUndoFailure: ((String) -> Void)?
    /// Told where the items of each Move to Trash went (the app keeps a journal of it for Put Back).
    public var onTrashed: (([(original: URL, inTrash: URL)]) -> Void)?
    /// Told of every change to where an item is or what it is called, as it is made: by a command, and by an
    /// undo or a redo of one (which say so). The app writes them down (`ChangeLog`).
    public var onChanged: (([FileChange]) -> Void)?

    private let queue = DispatchQueue(label: "com.ferree.explorer.operations", qos: .userInitiated)
    /// How many changes, undos and redos are under way, with what belongs to a change and has to be finished with
    /// it (`hold`).
    public private(set) var activeCount = 0

    /// Something that belongs to a change and has to be finished with it: the record of the change being written,
    /// what a filing decided about its suggestions. Under way from the moment it is made until it is released,
    /// so that `idle` waits for it, and so does quitting.
    @MainActor public final class Hold {
        private weak var operations: FileOperations?

        fileprivate init(_ operations: FileOperations) {
            self.operations = operations
            operations.activeCount += 1
        }

        /// Done with. Released again, it changes nothing.
        public func release() {
            operations?.activeCount -= 1
            operations = nil
        }
    }

    /// Counts something as under way until the hold is released (`Hold`).
    public func hold() -> Hold { Hold(self) }

    /// Set when Explorer is about to quit and a filing is still under way (`endFilingsAfterTheItemBeingMoved`).
    private let filingsEnd = OSAllocatedUnfairLock(initialState: false)

    /// A filing under way ends after the item it is moving: what it has moved goes on record as it does at the
    /// end of any filing, and the items it has not reached are left as they were, their suggestions still
    /// waiting. For when Explorer quits in the middle of a filing that takes long (a filing writes its record
    /// when it ends: cut off, it left what it had moved with no record at all).
    public func endFilingsAfterTheItemBeingMoved() {
        filingsEnd.withLock { $0 = true }
    }

    /// Moves an item to the Trash and says where it is there. The app's is the system's Trash; tests pass
    /// a folder of their own, so that nothing of theirs ever lands in the user's Trash.
    public typealias Trasher = @Sendable (URL) throws -> URL
    private let trasher: Trasher

    /// The system's Trash (`FileManager.trashItem`).
    public static let systemTrash: Trasher = { url in
        var place: NSURL?
        try FileManager.default.trashItem(at: url, resultingItemURL: &place)
        guard let place = place as URL? else { throw CocoaError(.fileWriteUnknown) }
        return place
    }

    /// An item this object moved to the Trash: where it was, and what it is in the Trash (so that taking
    /// it back out can check it is still that item).
    private struct Trashed: Sendable {
        let original: URL
        let inTrash: ChangedItem

        init(original: URL, place: URL) {
            self.original = original
            inTrash = ChangedItem.read(place) ?? ChangedItem(url: place, identity: nil, created: nil)
        }
    }

    /// The items of a selection that are not inside another item of it, in their order and each once.
    /// What is done to a folder is done to everything in it: with a folder and a file inside it both
    /// selected (a list view with the folder open, Select All), the file is not a second thing to move.
    public nonisolated static func outermost(_ urls: [URL]) -> [URL] {
        let paths = urls.map { $0.standardizedFileURL.path }
        var seen = Set<String>()
        var kept: [URL] = []
        for (index, url) in urls.enumerated() {
            let path = paths[index]
            guard seen.insert(path).inserted else { continue }
            let isInsideAnother = paths.contains { $0 != path && path.hasPrefix($0.hasSuffix("/") ? $0 : $0 + "/") }
            if !isInsideAnother { kept.append(url) }
        }
        return kept
    }

    /// Moves several items to the Trash at once and says, item by item, where each went or why it did not
    /// (the app's asks Finder, so that Finder notes where each was). Nil from it: it could not be done that
    /// way, and each item goes with `trasher`.
    public typealias BatchTrasher = @Sendable ([URL]) -> [Result<URL, FileChangeError>]?
    private let userTrasher: BatchTrasher?

    /// - Parameters:
    ///   - trash: moves one item to the Trash (replaced items, undone copies, and Move to Trash when
    ///     `userTrash` cannot).
    ///   - userTrash: Move to Trash, for the whole selection at once.
    public init(trash: @escaping Trasher = FileOperations.systemTrash, userTrash: BatchTrasher? = nil) {
        trasher = trash
        userTrasher = userTrash
        // Each change is one undo step, whenever it is registered (most are registered when background
        // work comes back, not during an event).
        undoManager.groupsByEvent = false
    }

    // MARK: Rename

    /// Gives an item another name in the folder it is in. `typed` is the name as Finder shows names (a
    /// "/" in it becomes ":" on disk). Returns where the item is now. A name that is the item's own
    /// changes nothing.
    @discardableResult
    public func rename(_ url: URL, to typed: String) async throws(FileChangeError) -> URL {
        // A disk: its name, not its folder's (Finder renames disks this way too).
        if let old = Self.volumeName(ifRootOf: url) {
            guard typed != old else { return url }
            try await work { () throws(FileChangeError) in try FileChanges.renameVolume(url, to: typed) }
            record(Step(name: "Rename", undo: {
                await Task.detached { (try? FileChanges.renameVolume(url, to: old)) != nil }.value
            }, redo: {
                await Task.detached { (try? FileChanges.renameVolume(url, to: typed)) != nil }.value
            }))
            return url
        }
        let name = FileNames.onDisk(typed)
        guard name != url.lastPathComponent else { return url }
        let destination = url.deletingLastPathComponent().appendingPathComponent(name, isDirectory: url.hasDirectoryPath)
        let moved = try await work { () throws(FileChangeError) -> ChangedItem in
            try FileChanges.move(url, to: destination)
            return ChangedItem.read(destination) ?? ChangedItem(url: destination, identity: nil, created: nil)
        }
        let run = FileChange.newRun()
        tell([FileChange(action: .rename, from: url, to: destination, item: moved, run: run)])
        record(Step(name: "Rename", run: run, undo: { [weak self] in
            await self?.moveBack([(from: url, item: moved)]) ?? false
        }, redo: { [weak self] in
            await self?.moveAgain([(from: url, to: destination)]) ?? false
        }))
        return destination
    }

    /// Several items renamed at once (Finder's "Rename N Items…"), one undo step for all of them. Each
    /// pair is an item and its new name as Finder shows names. Items whose name does not change are left
    /// alone. Stops at the first that cannot be renamed; the ones before it keep their new names (and are
    /// undone with the others). Returns where each item is now, in the order given.
    @discardableResult
    public func renameAll(_ changes: [(url: URL, name: String)]) async throws(FileChangeError) -> [URL] {
        let moves: [(from: URL, to: URL)] = changes.compactMap { change in
            let name = FileNames.onDisk(change.name)
            guard name != change.url.lastPathComponent else { return nil }
            return (change.url, change.url.deletingLastPathComponent().appendingPathComponent(name, isDirectory: change.url.hasDirectoryPath))
        }
        let result: (done: [(from: URL, item: ChangedItem)], failure: FileChangeError?) = await workNoThrow {
            var done: [(from: URL, item: ChangedItem)] = []
            for move in moves {
                do throws(FileChangeError) {
                    try FileChanges.move(move.from, to: move.to)
                } catch {
                    return (done, error)
                }
                done.append((move.from, ChangedItem.read(move.to) ?? ChangedItem(url: move.to, identity: nil, created: nil)))
            }
            return (done, nil)
        }
        let done = result.done
        if !done.isEmpty {
            let redo = done.map { (from: $0.from, to: $0.item.url) }
            let run = FileChange.newRun()
            tell(done.map { FileChange(action: .rename, from: $0.from, to: $0.item.url, item: $0.item, run: run) })
            record(Step(name: done.count == 1 ? "Rename" : "Rename \(done.count) Items", run: run, undo: { [weak self] in
                await self?.moveBack(done) ?? false
            }, redo: { [weak self] in
                await self?.moveAgain(redo) ?? false
            }))
        }
        if let failure = result.failure { throw failure }
        let moved = Dictionary(done.map { (Location.key($0.from), $0.item.url) }, uniquingKeysWith: { first, _ in first })
        return changes.map { moved[Location.key($0.url)] ?? $0.url }
    }

    // MARK: New folder

    /// Makes an empty folder in `folder` with Finder's name for it ("untitled folder", then "untitled
    /// folder 2", …). Returns the new folder.
    @discardableResult
    public func makeFolder(in folder: URL) async throws(FileChangeError) -> URL {
        let made = try await work { () throws(FileChangeError) -> ChangedItem in
            try Self.makeFolder(named: FileNames.untitledFolder, in: folder)
        }
        let run = FileChange.newRun()
        tell([FileChange(action: .newFolder, from: nil, to: made.url, item: made, run: run)])
        recordCreation(of: made, name: "New Folder", run: run)
        return made.url
    }

    /// Makes "New Folder With Items" next to `items` (which are all in `folder`) and moves them into it.
    /// Returns the new folder.
    @discardableResult
    public func makeFolder(in folder: URL, holding items: [URL]) async throws(FileChangeError) -> URL {
        let result = try await work { () throws(FileChangeError) -> (folder: ChangedItem, moved: [(from: URL, item: ChangedItem)]) in
            let made = try Self.makeFolder(named: FileNames.folderWithItems, in: folder)
            var moved: [(from: URL, item: ChangedItem)] = []
            for item in items {
                let destination = made.url.appendingPathComponent(item.lastPathComponent, isDirectory: item.hasDirectoryPath)
                do throws(FileChangeError) {
                    try FileChanges.move(item, to: destination)
                } catch {
                    // What was moved so far goes back, and the folder goes away again: all or nothing.
                    for done in moved.reversed() { try? FileChanges.move(done.item.url, to: done.from) }
                    try? FileManager.default.removeItem(at: made.url)
                    throw error
                }
                moved.append((item, ChangedItem.read(destination) ?? ChangedItem(url: destination, identity: nil, created: nil)))
            }
            return (made, moved)
        }
        let made = result.folder
        let moved = result.moved
        let name = items.count == 1 ? "New Folder with “\(FileNames.shown(items[0].lastPathComponent))”"
                                    : "New Folder with Selection of \(items.count) Items"
        // Undoing puts the items back and moves the (then empty) folder to the Trash; doing it again
        // takes that same folder back out and fills it.
        let inTrash = Holder<Trashed>()
        let run = FileChange.newRun()
        tell([FileChange(action: .newFolder, from: nil, to: made.url, item: made, run: run)]
             + moved.map { FileChange(action: .move, from: $0.from, to: $0.item.url, item: $0.item, run: run) })
        record(Step(name: name, run: run, undo: { [weak self] in
            guard let self, await self.moveBack(moved) else { return false }
            guard let trashed = await self.trashReturningPlace(made) else { return false }
            inTrash.value = trashed
            return true
        }, redo: { [weak self] in
            guard let self, let trashed = inTrash.value else { return false }
            guard await self.takeOutOfTrash([trashed]) else { return false }
            return await self.moveAgain(moved.map { (from: $0.from, to: $0.item.url) })
        }))
        return made.url
    }

    private nonisolated static func makeFolder(named base: String, in folder: URL) throws(FileChangeError) -> ChangedItem {
        // Another program may take the name between the look and the making: then the next name is tried.
        for _ in 0..<50 {
            let name = FileNames.firstFree(base, hasExtension: false) { FileChanges.exists(folder.appendingPathComponent($0)) }
            let url = folder.appendingPathComponent(name, isDirectory: true)
            do throws(FileChangeError) {
                try FileChanges.makeFolder(at: url)
                return ChangedItem.read(url) ?? ChangedItem(url: url, identity: nil, created: nil)
            } catch {
                guard case .nameTaken = error else { throw error }
                continue
            }
        }
        throw .other("No free name was found for the new folder.")
    }

    /// A folder that was just made: undoing moves it to the Trash (nothing is ever deleted outright),
    /// doing it again takes it back out.
    private func recordCreation(of made: ChangedItem, name: String, run: String = FileChange.newRun()) {
        let inTrash = Holder<Trashed>()
        record(Step(name: name, run: run, undo: { [weak self] in
            guard let self else { return false }
            guard let trashed = await self.trashReturningPlace(made) else { return false }
            inTrash.value = trashed
            return true
        }, redo: { [weak self] in
            guard let self, let trashed = inTrash.value else { return false }
            return await self.takeOutOfTrash([trashed])
        }))
    }

    // MARK: Copies

    /// What to do about an item whose name is taken where it is being copied to.
    public enum ConflictAnswer: Sendable, Equatable {
        /// The copy gets the next free name ("report 2.pdf").
        case keepBoth
        /// The item that is there goes to the Trash and the copy takes its name.
        case replace
        /// This item is left out; the others go on.
        case skip
        /// Nothing more is copied. What was copied so far stays.
        case stop
        /// Finder's Merge, for a folder copied onto a folder of the same name: the two become one. What
        /// only the copied folder has is added; of what both have, the newer stays (an older one that
        /// gives way goes to the Trash); folders inside are merged the same way.
        case merge
    }

    /// Makes a copy of each item next to it, named as Finder names duplicates ("report copy.pdf", "report
    /// copy 2.pdf"). Returns the copies.
    @discardableResult
    public func duplicate(_ urls: [URL], control: CopyControl = CopyControl()) async throws(FileChangeError) -> [URL] {
        let result: (made: [ChangedItem], failure: FileChangeError?) = await workNoThrow {
            var made: [ChangedItem] = []
            for url in urls {
                let folder = url.deletingLastPathComponent()
                let isFolder = Self.isPlainFolder(url)
                let name = FileNames.duplicateName(of: url.lastPathComponent, hasExtension: !isFolder) {
                    FileChanges.exists(folder.appendingPathComponent($0))
                }
                let destination = folder.appendingPathComponent(name, isDirectory: url.hasDirectoryPath)
                do throws(FileChangeError) {
                    try CopyEngine.copy(url, to: destination, control: control)
                } catch {
                    // The copies made before this one stay, and can be undone like any others.
                    return (made, error)
                }
                made.append(ChangedItem.read(destination) ?? ChangedItem(url: destination, identity: nil, created: nil))
            }
            return (made, nil)
        }
        let made = result.made
        recordCopies(made, name: Self.actionName("Duplicate", of: Array(urls.prefix(made.count))))
        // A copy that failed is told even when others were made before it (it was passed over in silence);
        // one that was stopped by the user is not a failure once something was made.
        if let failure = result.failure, made.isEmpty || !CopyEngine.wasCancelled(failure) { throw failure }
        return made.map(\.url)
    }

    // MARK: Aliases

    /// Makes an alias of each item: next to it, named as Finder names one there ("report.pdf alias", then
    /// "report.pdf alias 2"), or in `folder` (an alias dragged there with Option and Command) under the
    /// item's own name, "… alias" when that is taken. Undo moves the aliases to the Trash. Returns them.
    @discardableResult
    public func makeAliases(of urls: [URL], in folder: URL? = nil) async throws(FileChangeError) -> [URL] {
        let result: (made: [ChangedItem], failure: FileChangeError?) = await workNoThrow {
            var made: [ChangedItem] = []
            for url in urls {
                let besideIt = url.deletingLastPathComponent()
                let target = folder ?? besideIt
                let elsewhere = Location.key(target) != Location.key(besideIt)
                let name = Self.aliasName(of: url.lastPathComponent, inAnotherFolder: elsewhere) {
                    FileChanges.exists(target.appendingPathComponent($0))
                }
                let destination = target.appendingPathComponent(name, isDirectory: false)
                do throws(FileChangeError) {
                    try Self.writeAlias(to: url, at: destination)
                } catch {
                    return (made, error)
                }
                made.append(ChangedItem.read(destination) ?? ChangedItem(url: destination, identity: nil, created: nil))
            }
            return (made, nil)
        }
        recordCopies(result.made, name: Self.actionName("Make Alias", of: Array(urls.prefix(result.made.count))))
        if let failure = result.failure, result.made.isEmpty { throw failure }
        return result.made.map(\.url)
    }

    /// Finder's Fix Alias…: the alias (or symbolic link) at `alias`, whose original is gone, is made to
    /// point at `original` instead. A new one is written under the same name (an alias stays an alias, a
    /// symbolic link a symbolic link) and the old one goes to the Trash, so that Undo can bring it back.
    public func fixAlias(_ alias: URL, to original: URL) async throws(FileChangeError) {
        let trasher = self.trasher
        let result: Result<(ChangedItem, Trashed), FileChangeError> = await workNoThrow {
            guard FileChanges.exists(original) else { return .failure(.notFound(original)) }
            var fresh = alias
            fresh.removeAllCachedResourceValues()
            let wasSymbolicLink = (try? fresh.resourceValues(forKeys: [.isSymbolicLinkKey]))?.isSymbolicLink ?? false
            // The old one makes room first (to the Trash: nothing is destroyed).
            guard let place = try? trasher(alias) else { return .failure(.notPermitted(alias)) }
            let old = Trashed(original: alias, place: place)
            do throws(FileChangeError) {
                if wasSymbolicLink {
                    try Self.writeSymbolicLink(to: original, at: alias)
                } else {
                    try Self.writeAlias(to: original, at: alias)
                }
            } catch {
                try? FileChanges.move(old.inTrash.url, to: old.original)
                return .failure(error)
            }
            return .success((ChangedItem.read(alias) ?? ChangedItem(url: alias, identity: nil, created: nil), old))
        }
        switch result {
        case .success(let (made, old)):
            recordCopies([made], replaced: [old], name: "Fix Alias")
        case .failure(let error):
            throw error
        }
    }

    /// Writes a symbolic link to `original` under a hidden name first and then under its real one, never
    /// over another item.
    nonisolated static func writeSymbolicLink(to original: URL, at destination: URL) throws(FileChangeError) {
        let temporary = destination.deletingLastPathComponent()
            .appendingPathComponent(".explorer-\(UUID().uuidString).partial", isDirectory: false)
        do {
            try FileManager.default.createSymbolicLink(at: temporary, withDestinationURL: original)
        } catch {
            throw .notPermitted(destination)
        }
        try CopyEngine.publish(temporary, as: destination)
    }

    /// Finder's name for an alias: beside its original "<name> alias" ("report.pdf alias", "report.pdf
    /// alias 2"); in another folder the original's own name while it is free. **Our reading** for the
    /// second, to be compared with an alias Finder makes by dragging.
    public nonisolated static func aliasName(of name: String, inAnotherFolder: Bool, isTaken: (String) -> Bool) -> String {
        if inAnotherFolder, !isTaken(name) { return name }
        return FileNames.firstFree(name + " alias", hasExtension: false, isTaken: isTaken)
    }

    /// Writes an alias file for `original` (the system's own bookmark file, as Finder's Make Alias makes),
    /// under a hidden name first and then under its real one, never over another item.
    nonisolated static func writeAlias(to original: URL, at destination: URL) throws(FileChangeError) {
        guard FileChanges.exists(original) else { throw .notFound(original) }
        let data: Data
        do {
            data = try original.bookmarkData(options: .suitableForBookmarkFile, includingResourceValuesForKeys: nil, relativeTo: nil)
        } catch {
            throw .other(error.localizedDescription)
        }
        let temporary = destination.deletingLastPathComponent()
            .appendingPathComponent(".explorer-\(UUID().uuidString).partial", isDirectory: false)
        do {
            try URL.writeBookmarkData(data, to: temporary)
        } catch {
            try? FileManager.default.removeItem(at: temporary)
            throw .notPermitted(destination)
        }
        try CopyEngine.publish(temporary, as: destination)
    }

    /// Copies items into `folder`, each under its own name. When that name is taken, `onConflict` is asked
    /// (on the main actor) with the item in the way. Returns the copies that were made.
    ///
    /// When a folder is copied onto a folder of the same name, `onFolderConflict` is asked instead (if
    /// given), and may answer `.merge`: Finder offers Merge for exactly that. (Asked `.merge` about anything
    /// else, the item is skipped.)
    @discardableResult
    public func copy(_ urls: [URL], into folder: URL, control: CopyControl = CopyControl(),
                     onConflict: @escaping @MainActor (URL) async -> ConflictAnswer,
                     onFolderConflict: (@MainActor (URL) async -> ConflictAnswer)? = nil) async throws(FileChangeError) -> [URL] {
        var made: [ChangedItem] = []
        var replaced: [Trashed] = []
        var failure: FileChangeError?
        for url in urls {
            let plain = folder.appendingPathComponent(url.lastPathComponent, isDirectory: url.hasDirectoryPath)
            var destination = plain
            // An item copied into its own folder is a duplicate: Finder calls it "X copy" without asking.
            let intoOwnFolder = Location.key(url.deletingLastPathComponent()) == Location.key(folder)
            let taken = await workNoThrow { FileChanges.exists(plain) }
            var toTrashFirst: URL?
            if intoOwnFolder {
                destination = await workNoThrow {
                    let name = FileNames.duplicateName(of: url.lastPathComponent, hasExtension: !Self.isPlainFolder(url)) {
                        FileChanges.exists(folder.appendingPathComponent($0))
                    }
                    return folder.appendingPathComponent(name, isDirectory: url.hasDirectoryPath)
                }
            } else if taken {
                // A folder onto a folder: Finder's question offers Merge too.
                var bothFolders = false
                if onFolderConflict != nil {
                    bothFolders = await workNoThrow { Self.isPlainFolder(url) && Self.isPlainFolder(plain) }
                }
                let answer: ConflictAnswer
                if bothFolders, let onFolderConflict {
                    answer = await onFolderConflict(destination)
                } else {
                    answer = await onConflict(destination)
                }
                // Stop: nothing more is copied. Skip: this one is left out.
                if answer == .stop { break }
                if answer == .skip { continue }
                if answer == .merge {
                    guard bothFolders else { continue }
                    let trasher = self.trasher
                    let merged = await workNoThrow { Self.merge(url, into: plain, control: control, trasher: trasher) }
                    made += merged.made
                    replaced += merged.replaced
                    if let stopped = merged.failure {
                        failure = stopped
                        break
                    }
                    continue
                }
                if answer == .replace {
                    toTrashFirst = destination
                } else {
                    destination = await workNoThrow {
                        let name = FileNames.firstFree(url.lastPathComponent, hasExtension: !Self.isPlainFolder(url)) {
                            FileChanges.exists(folder.appendingPathComponent($0))
                        }
                        return folder.appendingPathComponent(name, isDirectory: url.hasDirectoryPath)
                    }
                }
            }
            let trasher = self.trasher
            let target = destination
            let inTheWay = toTrashFirst
            let result: Result<(ChangedItem, Trashed?), FileChangeError> = await workNoThrow {
                var trashed: Trashed?
                if let old = inTheWay {
                    // Nothing is destroyed to make room: what is in the way goes to the Trash.
                    guard let place = try? trasher(old) else { return .failure(.notPermitted(old)) }
                    trashed = Trashed(original: old, place: place)
                }
                do throws(FileChangeError) {
                    try CopyEngine.copy(url, to: target, control: control)
                } catch {
                    // The item that made room comes back if the copy did not happen.
                    if let trashed { try? FileChanges.move(trashed.inTrash.url, to: trashed.original) }
                    return .failure(error)
                }
                return .success((ChangedItem.read(target) ?? ChangedItem(url: target, identity: nil, created: nil), trashed))
            }
            switch result {
            case .success(let (item, trashed)):
                made.append(item)
                if let trashed { replaced.append(trashed) }
            case .failure(let error):
                failure = error
            }
            if failure != nil { break }
        }
        if !made.isEmpty {
            recordCopies(made, replaced: replaced, name: Self.actionName("Copy", of: made.map(\.url)))
        }
        if let failure, made.isEmpty || !CopyEngine.wasCancelled(failure) { throw failure }
        return made.map(\.url)
    }

    /// What a merge did: the items it added (whole, each the outermost thing that was new), the older
    /// items that gave way (in the Trash now), and what stopped it, if anything did.
    private struct Merged: Sendable {
        var made: [ChangedItem] = []
        var replaced: [Trashed] = []
        var failure: FileChangeError?
    }

    /// Finder's Merge of the folder `source` into the folder `existing`: "Merge will combine the two
    /// folders, preserving all the newer items." What only `source` has is copied in; of two files of one
    /// name the one changed last stays (when that is the copied one, the old one goes to the Trash first:
    /// nothing is destroyed to make room, and Undo can bring it back); two folders of one name are merged
    /// the same way. `existing` itself and everything only it has are left as they are.
    private nonisolated static func merge(_ source: URL, into existing: URL, control: CopyControl, trasher: Trasher) -> Merged {
        var merged = Merged()
        func modified(_ url: URL) -> Date {
            var fresh = url
            fresh.removeAllCachedResourceValues()
            return (try? fresh.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
        }
        func add(_ item: URL, as target: URL) -> Bool {
            do throws(FileChangeError) {
                try CopyEngine.copy(item, to: target, control: control)
                merged.made.append(ChangedItem.read(target) ?? ChangedItem(url: target, identity: nil, created: nil))
                return true
            } catch {
                merged.failure = error
                return false
            }
        }
        func walk(_ from: URL, _ into: URL) -> Bool {
            let names: [String]
            do {
                names = try FileManager.default.contentsOfDirectory(atPath: from.path).sorted()
            } catch {
                merged.failure = .notPermitted(from)
                return false
            }
            // (Finder's own note of how a folder is shown is the folder's, not part of what is merged.)
            for name in names where name != ".DS_Store" {
                if control.isCancelled {
                    merged.failure = .other(CopyEngine.cancelledDescription)
                    return false
                }
                let item = from.appendingPathComponent(name)
                let target = into.appendingPathComponent(name)
                if !FileChanges.exists(target) {
                    guard add(item, as: target) else { return false }
                } else if isPlainFolder(item), isPlainFolder(target) {
                    guard walk(item, target) else { return false }
                } else if modified(item) > modified(target) {
                    // The copied one is newer: the old one gives way.
                    guard let place = try? trasher(target) else {
                        merged.failure = .notPermitted(target)
                        return false
                    }
                    let old = Trashed(original: target, place: place)
                    merged.replaced.append(old)
                    guard add(item, as: target) else {
                        // It comes back if its place was not taken after all.
                        try? FileChanges.move(old.inTrash.url, to: old.original)
                        merged.replaced.removeLast()
                        return false
                    }
                }
            }
            return true
        }
        _ = walk(source, existing)
        return merged
    }

    /// Moves items into `folder`, each under its own name. A name that is taken there is asked about, as
    /// for a copy. Returns where the items are now. Items that are in `folder` already stay where they are.
    ///
    /// An item on the same volume is renamed into place. One on another volume is copied there and then
    /// removed (`CrossVolumeMove`): `control` follows that copy and can stop it. Undo moves each back the
    /// way it came.
    @discardableResult
    public func move(_ urls: [URL], into folder: URL, control: CopyControl = CopyControl(),
                     onConflict: @escaping @MainActor (URL) async -> ConflictAnswer) async throws(FileChangeError) -> [URL] {
        var moved: [(from: URL, item: ChangedItem)] = []
        // Moved to another volume: copies with identities of their own.
        var carried: [(from: URL, item: ChangedItem)] = []
        var replaced: [Trashed] = []
        var failure: FileChangeError?
        // An item inside a folder that is moved too goes with that folder.
        for url in Self.outermost(urls) {
            guard Location.key(url.deletingLastPathComponent()) != Location.key(folder) else { continue }
            // A folder cannot be moved into itself.
            if await workNoThrow({ FileChanges.isInside(folder, folder: url) }) {
                failure = .intoItself(url)
                break
            }
            let plain = folder.appendingPathComponent(url.lastPathComponent, isDirectory: url.hasDirectoryPath)
            var destination = plain
            var inTheWay: URL?
            if await workNoThrow({ FileChanges.exists(plain) }) {
                let answer = await onConflict(plain)
                if answer == .stop { break }
                if answer == .skip { continue }
                if answer == .replace {
                    inTheWay = plain
                } else {
                    destination = await workNoThrow {
                        let name = FileNames.firstFree(url.lastPathComponent, hasExtension: !Self.isPlainFolder(url)) {
                            FileChanges.exists(folder.appendingPathComponent($0))
                        }
                        return folder.appendingPathComponent(name, isDirectory: url.hasDirectoryPath)
                    }
                }
            }
            let trasher = self.trasher
            let target = destination
            let old = inTheWay
            let result: Result<(ChangedItem, Trashed?, Bool), FileChangeError> = await workNoThrow {
                var trashed: Trashed?
                if let old {
                    guard let place = try? trasher(old) else { return .failure(.notPermitted(old)) }
                    trashed = Trashed(original: old, place: place)
                }
                // A rename cannot take an item to another volume: it is copied there and then removed.
                let crosses = !CrossVolumeMove.isSameVolume(url, folder)
                do throws(FileChangeError) {
                    if crosses {
                        try CrossVolumeMove.move(url, to: target, control: control)
                    } else {
                        try FileChanges.move(url, to: target)
                    }
                } catch {
                    if let trashed { try? FileChanges.move(trashed.inTrash.url, to: trashed.original) }
                    return .failure(error)
                }
                return .success((ChangedItem.read(target) ?? ChangedItem(url: target, identity: nil, created: nil), trashed, crosses))
            }
            switch result {
            case .success(let (item, trashed, crossed)):
                if crossed { carried.append((url, item)) } else { moved.append((url, item)) }
                if let trashed { replaced.append(trashed) }
            case .failure(let error):
                failure = error
            }
            if failure != nil { break }
        }
        if !moved.isEmpty || !carried.isEmpty {
            let done = moved
            let carriedNow = Holder<[(from: URL, item: ChangedItem)]>()
            carriedNow.value = carried
            let displaced = Holder<[Trashed]>()
            displaced.value = replaced
            let run = FileChange.newRun()
            tell(replaced.map { FileChange(action: .trash, from: $0.original, to: $0.inTrash.url, item: $0.inTrash, run: run) }
                 + (done + carried).map { FileChange(action: .move, from: $0.from, to: $0.item.url, item: $0.item, run: run) })
            record(Step(name: Self.actionName("Move", of: done.map(\.from) + carried.map(\.from)), run: run, undo: { [weak self] in
                guard let self, await self.moveBack(done) else { return false }
                guard await self.carryBack(carriedNow.value ?? []) else { return false }
                return await self.takeOutOfTrash(displaced.value ?? [])
            }, redo: { [weak self] in
                guard let self else { return false }
                var again: [Trashed] = []
                for old in displaced.value ?? [] {
                    guard let trashed = await self.trashAgain(old.original) else { return false }
                    again.append(trashed)
                }
                displaced.value = again
                guard await self.moveAgain(done.map { (from: $0.from, to: $0.item.url) }) else { return false }
                guard let forward = await self.carryAgain(carriedNow.value ?? []) else { return false }
                carriedNow.value = forward
                return true
            }))
        }
        // An item that could not be moved is told even when others were moved before it (it was passed
        // over in silence, and the items after it stayed where they were without a word).
        if let failure { throw failure }
        return moved.map(\.item.url) + carried.map(\.item.url)
    }

    // MARK: Trash

    /// Moves items to the Trash, one after the other. Returns the items that went (an item that could not
    /// be moved there stops the rest; when nothing went at all, that failure is thrown).
    ///
    /// Undo moves them back to where they were, by Explorer's own record of where each one came from.
    ///
    /// Of a folder and items inside it, only the folder is moved (`outermost`): what is in it goes with it.
    ///
    /// A locked item cannot be moved. Those named in `unlocking` (the ones the user said yes to, as Finder
    /// asks: "Item … is locked. Do you want to move it to the Trash anyway?") have their lock taken off
    /// for the move and put back on in the Trash, where Finder leaves a locked item locked too; one that
    /// did not go gets its lock back where it is. Undo brings such an item back locked.
    @discardableResult
    public func trash(_ urls: [URL], unlocking: Set<URL> = []) async throws(FileChangeError) -> [URL] {
        try await trashReporting(urls, unlocking: unlocking).went
    }

    /// What became of a Move to Trash.
    public struct TrashResult: Sendable, Equatable {
        /// The items that are in the Trash now (where they were before).
        public var went: [URL] = []
        /// Items on a disk that keeps no Trash (most servers): they are still where they were. Finder
        /// removes such items for good, after asking; so does the window that asked for this.
        public var withoutTrash: [URL] = []
    }

    /// True when the system refused a move to the Trash because the disk keeps none (Foundation's "the
    /// feature is not supported").
    nonisolated static func saysThereIsNoTrash(_ error: any Error) -> Bool {
        let error = error as NSError
        return error.domain == NSCocoaErrorDomain && error.code == NSFeatureUnsupportedError
    }

    /// For an item that whoever moves the whole selection at once (Finder) left where it was: does its
    /// disk keep no Trash? Foundation is asked; it can say "no Trash" of a disk that has one, which is
    /// why this is asked only about items that did not go (the worst it then does is turn "can't be moved
    /// to the Trash" into the question about removing for good). Tests give their own answer.
    public var saysDiskKeepsNoTrash: @Sendable (URL) -> Bool = { url in
        do {
            _ = try FileManager.default.url(for: .trashDirectory, in: .userDomainMask, appropriateFor: url, create: true)
            return false
        } catch {
            return FileOperations.saysThereIsNoTrash(error)
        }
    }

    /// `trash`, also saying which items are on a disk that keeps no Trash. Those are no failure: they are
    /// left where they are and named in the result, and the items after them still go.
    public func trashReporting(_ urls: [URL], unlocking: Set<URL> = []) async throws(FileChangeError) -> TrashResult {
        let trasher = self.trasher
        let batch = self.userTrasher
        let noTrashOn = self.saysDiskKeepsNoTrash
        let wanted = Self.outermost(urls)
        let result: (done: [Trashed], failure: FileChangeError?, withoutTrash: [URL]) = await workNoThrow {
            let unlocked = wanted.filter { unlocking.contains($0) && FileLocks.isLocked($0) && FileLocks.set(false, on: $0) }
            let attempt: () -> (done: [Trashed], failure: FileChangeError?, withoutTrash: [URL]) = {
                var done: [Trashed] = []
                var withoutTrash: [URL] = []
                // All at once when that can be done: every item is tried, and the first that did not go is said.
                if let batch, wanted.allSatisfy({ FileChanges.exists($0) }), let outcomes = batch(wanted), outcomes.count == wanted.count {
                    var failure: FileChangeError?
                    for (url, outcome) in zip(wanted, outcomes) {
                        switch outcome {
                        case .success(let place): done.append(Trashed(original: url, place: place))
                        case .failure(let error):
                            if noTrashOn(url) {
                                withoutTrash.append(url)
                            } else if failure == nil {
                                failure = error
                            }
                        }
                    }
                    return (done, failure, withoutTrash)
                }
                for url in wanted {
                    guard FileChanges.exists(url) else { return (done, .notFound(url), withoutTrash) }
                    do {
                        done.append(Trashed(original: url, place: try trasher(url)))
                    } catch {
                        // The system itself says this disk keeps no Trash: not a failure, and the rest go on.
                        if Self.saysThereIsNoTrash(error) {
                            withoutTrash.append(url)
                            continue
                        }
                        return (done, .notPermitted(url), withoutTrash)
                    }
                }
                return (done, nil, withoutTrash)
            }
            let outcome = attempt()
            // The locks go back on: in the Trash for what went, where it is for what did not.
            for url in unlocked {
                if let entry = outcome.done.first(where: { $0.original == url }) {
                    FileLocks.set(true, on: entry.inTrash.url)
                } else {
                    FileLocks.set(true, on: url)
                }
            }
            return outcome
        }
        if !result.done.isEmpty {
            onTrashed?(result.done.map { (original: $0.original, inTrash: $0.inTrash.url) })
            let places = Holder<[Trashed]>()
            places.value = result.done
            let run = FileChange.newRun()
            tell(result.done.map { FileChange(action: .trash, from: $0.original, to: $0.inTrash.url, item: $0.inTrash, run: run) })
            record(Step(name: Self.actionName("Move", of: result.done.map(\.original)), run: run, undo: { [weak self] in
                guard let self else { return false }
                // Newest first, so a folder comes back before what was trashed out of it afterwards.
                return await self.takeOutOfTrash((places.value ?? []).reversed())
            }, redo: { [weak self] in
                guard let self else { return false }
                var again: [Trashed] = []
                for entry in places.value ?? [] {
                    guard let trashed = await self.trashAgain(entry.original) else {
                        places.value = again
                        return false
                    }
                    again.append(trashed)
                }
                places.value = again
                return true
            }))
        }
        if let failure = result.failure, result.done.isEmpty, result.withoutTrash.isEmpty { throw failure }
        return TrashResult(went: result.done.map(\.original), withoutTrash: result.withoutTrash)
    }

    // MARK: Put Back

    /// Puts items back from the Trash, each to its place (the folder and the name it had). A name that is
    /// taken there is asked about, as for a move. The folder must still be there. Not undoable, as in
    /// Finder. Returns where the items are now.
    @discardableResult
    public func putBack(_ items: [(inTrash: URL, original: URL)],
                        onConflict: @escaping @MainActor (URL) async -> ConflictAnswer) async throws(FileChangeError) -> [URL] {
        var done: [URL] = []
        let run = FileChange.newRun()
        for item in items {
            let folder = item.original.deletingLastPathComponent()
            guard await workNoThrow({ FileChanges.exists(folder) }) else { throw .notFound(folder) }
            var target = item.original
            var inTheWay: URL?
            if await workNoThrow({ FileChanges.exists(item.original) }) {
                let answer = await onConflict(item.original)
                if answer == .stop { break }
                if answer == .skip { continue }
                if answer == .replace {
                    inTheWay = item.original
                } else {
                    let original = item.original
                    let source = item.inTrash
                    target = await workNoThrow {
                        let name = FileNames.firstFree(original.lastPathComponent, hasExtension: !Self.isPlainFolder(source)) {
                            FileChanges.exists(folder.appendingPathComponent($0))
                        }
                        return folder.appendingPathComponent(name, isDirectory: source.hasDirectoryPath)
                    }
                }
            }
            let trasher = self.trasher
            let source = item.inTrash
            let destination = target
            let old = inTheWay
            let failure: FileChangeError? = await workNoThrow {
                var trashed: URL?
                if let old {
                    guard let place = try? trasher(old) else { return .notPermitted(old) }
                    trashed = place
                }
                // A locked item in the Trash (Finder leaves it locked there) is put back locked.
                let wasLocked = FileLocks.isLocked(source) && FileLocks.set(false, on: source)
                do throws(FileChangeError) {
                    if CrossVolumeMove.isSameVolume(source, folder) {
                        try FileChanges.move(source, to: destination)
                    } else {
                        try CrossVolumeMove.move(source, to: destination)
                    }
                    if wasLocked { FileLocks.set(true, on: destination) }
                } catch {
                    if wasLocked { FileLocks.set(true, on: source) }
                    if let trashed, let old { try? FileChanges.move(trashed, to: old) }
                    return error
                }
                return nil
            }
            if let failure { throw failure }
            done.append(destination)
            tell([FileChange(action: .putBack, from: source, to: destination, run: run)])
        }
        return done
    }

    // MARK: Tags

    /// Changes the tags of items: adds one, takes one off, or sets them. Items the change leaves as they
    /// are (a tag they have already) are not touched. Undo puts each item's tags back as they were, as
    /// long as they are still what the change made them; an item whose tags were changed again since is
    /// left as it is, and said.
    public func changeTags(_ change: TagChange, of urls: [URL]) async throws(FileChangeError) {
        let result: (done: [TagStep], failure: FileChangeError?) = await workNoThrow {
            var done: [TagStep] = []
            for url in urls {
                let before = FileTags.read(url)
                let after = change.applied(to: before)
                guard after != before else { continue }
                do throws(FileChangeError) {
                    try FileTags.write(after, to: url)
                } catch {
                    return (done, error)
                }
                done.append(TagStep(url: url, before: before, after: after))
            }
            return (done, nil)
        }
        if !result.done.isEmpty {
            let steps = result.done
            record(Step(name: change.actionName, undo: { [weak self] in
                await self?.writeTags(steps.map { ($0.url, $0.after, $0.before) }) ?? false
            }, redo: { [weak self] in
                await self?.writeTags(steps.map { ($0.url, $0.before, $0.after) }) ?? false
            }))
        }
        if let failure = result.failure { throw failure }
    }

    /// One item's tags before and after a change.
    private struct TagStep: Sendable {
        let url: URL
        let before: [String]
        let after: [String]
    }

    /// Writes `to` on each item whose tags are still `from`.
    private func writeTags(_ changes: [(url: URL, from: [String], to: [String])]) async -> Bool {
        let failure: String? = await workNoThrow {
            for change in changes {
                let name = FileNames.shown(change.url.lastPathComponent)
                guard FileTags.read(change.url) == change.from else {
                    return "The tags of “\(name)” have changed since, so they were left as they are."
                }
                do throws(FileChangeError) {
                    try FileTags.write(change.to, to: change.url)
                } catch {
                    return Self.sentence(for: error, doing: "given its tags back", name: change.url.lastPathComponent)
                }
            }
            return nil
        }
        if let failure { report(failure) }
        return failure == nil
    }

    /// Finder's undo names: 'Copy of “report.pdf”', "Copy of 3 Items".
    private nonisolated static func actionName(_ verb: String, of urls: [URL]) -> String {
        urls.count == 1 ? "\(verb) of “\(FileNames.shown(urls[0].lastPathComponent))”" : "\(verb) of \(urls.count) Items"
    }

    /// The name of the disk whose top folder `url` is; nil for anything else.
    nonisolated static func volumeName(ifRootOf url: URL) -> String? {
        guard let values = try? url.resourceValues(forKeys: [.isVolumeKey, .volumeNameKey]), values.isVolume == true else { return nil }
        return values.volumeName
    }

    /// True for a folder with no file in it at any depth: nothing, or only folders that hold nothing (Finder's
    /// ".DS_Store" aside). What cannot be read counts as holding something.
    nonisolated static func holdsNoFiles(_ folder: URL) -> Bool {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: folder.path) else { return false }
        return names.allSatisfy { name in
            if name == ".DS_Store" { return true }
            let child = folder.appendingPathComponent(name)
            return isPlainFolder(child) && !isSymbolicLink(child) && holdsNoFiles(child)
        }
    }

    private nonisolated static func isSymbolicLink(_ url: URL) -> Bool {
        (try? url.resourceValues(forKeys: [.isSymbolicLinkKey]))?.isSymbolicLink == true
    }

    private nonisolated static func isPlainFolder(_ url: URL) -> Bool {
        guard let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isPackageKey]) else { return url.hasDirectoryPath }
        return values.isDirectory == true && values.isPackage != true
    }

    /// Copies that were just made: undoing moves them to the Trash (and brings back what they replaced),
    /// doing it again takes them back out (and what they replaced goes to the Trash again).
    private func recordCopies(_ made: [ChangedItem], replaced: [Trashed] = [], name: String) {
        guard !made.isEmpty else { return }
        let places = Holder<[Trashed]>()
        let replacedNow = Holder<[Trashed]>()
        replacedNow.value = replaced
        record(Step(name: name, undo: { [weak self] in
            guard let self else { return false }
            var trashed: [Trashed] = []
            for item in made {
                guard let place = await self.trashReturningPlace(item) else {
                    places.value = trashed
                    return false
                }
                trashed.append(place)
            }
            places.value = trashed
            // What the copies had replaced comes back to its place.
            return await self.takeOutOfTrash(replacedNow.value ?? [])
        }, redo: { [weak self] in
            guard let self, let trashed = places.value else { return false }
            // What was replaced makes room again first.
            var again: [Trashed] = []
            for old in replacedNow.value ?? [] {
                guard let place = await self.trashAgain(old.original) else { return false }
                again.append(place)
            }
            replacedNow.value = again
            return await self.takeOutOfTrash(trashed)
        }))
    }

    // MARK: The parts undo and redo are made of

    /// Moves items back to where they came from, each only if it is still the item that was moved.
    private func moveBack(_ moves: [(from: URL, item: ChangedItem)]) async -> Bool {
        let result: (failure: String?, done: [FileChange]) = await workNoThrow {
            var done: [FileChange] = []
            for move in moves.reversed() {
                guard move.item.isStillThere else {
                    return ("“\(FileNames.shown(move.item.url.lastPathComponent))” has changed since, so it was left as it is.", done)
                }
                do throws(FileChangeError) {
                    try FileChanges.move(move.item.url, to: move.from)
                } catch {
                    return (Self.sentence(for: error, doing: "put back", name: move.item.url.lastPathComponent), done)
                }
                done.append(Self.placeChange(from: move.item.url, to: move.from))
            }
            return (nil, done)
        }
        tell(result.done)
        if let failure = result.failure { report(failure) }
        return result.failure == nil
    }

    /// Takes items that were moved to another volume back where they came from (a move to another volume
    /// again), each only if it is still the item that was moved.
    private func carryBack(_ moves: [(from: URL, item: ChangedItem)]) async -> Bool {
        guard !moves.isEmpty else { return true }
        let result: (failure: String?, done: [FileChange]) = await workNoThrow {
            var done: [FileChange] = []
            for move in moves.reversed() {
                guard move.item.isStillThere else {
                    return ("“\(FileNames.shown(move.item.url.lastPathComponent))” has changed since, so it was left as it is.", done)
                }
                do throws(FileChangeError) {
                    try CrossVolumeMove.move(move.item.url, to: move.from)
                } catch {
                    return (Self.sentence(for: error, doing: "put back", name: move.item.url.lastPathComponent), done)
                }
                done.append(Self.placeChange(from: move.item.url, to: move.from))
            }
            return (nil, done)
        }
        tell(result.done)
        if let failure = result.failure { report(failure) }
        return result.failure == nil
    }

    /// Moves items to the other volume again (a redo). Returns what each one is there now (a copy has a
    /// file identity of its own, which the next undo checks), or nil when one could not be moved.
    private func carryAgain(_ moves: [(from: URL, item: ChangedItem)]) async -> [(from: URL, item: ChangedItem)]? {
        guard !moves.isEmpty else { return moves }
        let result: Result<[(from: URL, item: ChangedItem)], Refused> = await workNoThrow {
            var done: [(from: URL, item: ChangedItem)] = []
            for move in moves {
                do throws(FileChangeError) {
                    try CrossVolumeMove.move(move.from, to: move.item.url)
                } catch {
                    return .failure(Refused(Self.sentence(for: error, doing: "moved again", name: move.from.lastPathComponent)))
                }
                done.append((move.from, ChangedItem.read(move.item.url) ?? ChangedItem(url: move.item.url, identity: nil, created: nil)))
            }
            return .success(done)
        }
        switch result {
        case .success(let done):
            tell(done.map { Self.placeChange(from: $0.from, to: $0.item.url) })
            return done
        case .failure(let refused):
            report(refused.sentence)
            return nil
        }
    }

    /// Moves items forward again (a redo).
    private func moveAgain(_ moves: [(from: URL, to: URL)]) async -> Bool {
        let result: (failure: String?, done: [FileChange]) = await workNoThrow {
            var done: [FileChange] = []
            for move in moves {
                do throws(FileChangeError) {
                    try FileChanges.move(move.from, to: move.to)
                } catch {
                    return (Self.sentence(for: error, doing: "moved again", name: move.from.lastPathComponent), done)
                }
                done.append(Self.placeChange(from: move.from, to: move.to))
            }
            return (nil, done)
        }
        tell(result.done)
        if let failure = result.failure { report(failure) }
        return result.failure == nil
    }

    /// Takes items back out of the Trash to where they were, in the order given. An item whose place in
    /// the Trash now holds something else (the Trash was emptied and another item of that name put there
    /// since) is left alone, and so is everything after it.
    private func takeOutOfTrash(_ entries: [Trashed]) async -> Bool {
        let result: (failure: String?, done: [FileChange]) = await workNoThrow {
            var done: [FileChange] = []
            for entry in entries {
                let name = entry.original.lastPathComponent
                guard !entry.inTrash.wasReplaced else {
                    return ("“\(FileNames.shown(name))” is no longer the item in the Trash under that name, so nothing was put back.", done)
                }
                // A locked item (it went with the user's yes, and is locked in the Trash) comes back locked.
                let wasLocked = FileLocks.isLocked(entry.inTrash.url) && FileLocks.set(false, on: entry.inTrash.url)
                do throws(FileChangeError) {
                    try FileChanges.move(entry.inTrash.url, to: entry.original)
                    if wasLocked { FileLocks.set(true, on: entry.original) }
                } catch {
                    if wasLocked { FileLocks.set(true, on: entry.inTrash.url) }
                    if case .notFound = error {
                        return ("“\(FileNames.shown(name))” could not be put back because it is no longer in the Trash.", done)
                    }
                    return (Self.sentence(for: error, doing: "put back", name: name), done)
                }
                done.append(FileChange(action: .putBack, from: entry.inTrash.url, to: entry.original,
                                       item: ChangedItem.read(entry.original), run: ""))
            }
            return (nil, done)
        }
        tell(result.done)
        if let failure = result.failure { report(failure) }
        return result.failure == nil
    }

    /// Moves an item this object made to the Trash, if it is still that item. Returns what it is there.
    private func trashReturningPlace(_ item: ChangedItem) async -> Trashed? {
        let trasher = self.trasher
        let result: Result<Trashed, Refused> = await workNoThrow {
            guard item.isStillThere else {
                return .failure(Refused("“\(FileNames.shown(item.url.lastPathComponent))” has changed since, so it was left as it is."))
            }
            do {
                return .success(Trashed(original: item.url, place: try trasher(item.url)))
            } catch {
                return .failure(Refused("“\(FileNames.shown(item.url.lastPathComponent))” could not be moved to the Trash."))
            }
        }
        switch result {
        case .success(let place):
            tell([FileChange(action: .trash, from: place.original, to: place.inTrash.url, item: place.inTrash, run: "")])
            return place
        case .failure(let refused):
            report(refused.sentence)
            return nil
        }
    }

    /// Moves what is at `url` now to the Trash once more (a redo: the item was put back there by the
    /// undo). Nothing there is a failure that is told.
    private func trashAgain(_ url: URL) async -> Trashed? {
        let trasher = self.trasher
        let result: Result<Trashed, Refused> = await workNoThrow {
            guard FileChanges.exists(url) else {
                return .failure(Refused("“\(FileNames.shown(url.lastPathComponent))” is no longer there."))
            }
            // Doing a move again that the user already said yes to: a lock comes off for it and goes
            // back on in the Trash, as the first time.
            let wasLocked = FileLocks.isLocked(url) && FileLocks.set(false, on: url)
            do {
                let trashed = Trashed(original: url, place: try trasher(url))
                if wasLocked { FileLocks.set(true, on: trashed.inTrash.url) }
                return .success(trashed)
            } catch {
                if wasLocked { FileLocks.set(true, on: url) }
                return .failure(Refused("“\(FileNames.shown(url.lastPathComponent))” could not be moved to the Trash."))
            }
        }
        switch result {
        case .success(let place):
            tell([FileChange(action: .trash, from: place.original, to: place.inTrash.url, item: place.inTrash, run: "")])
            return place
        case .failure(let refused):
            report(refused.sentence)
            return nil
        }
    }

    private struct Refused: Error, Sendable {
        let sentence: String
        init(_ sentence: String) { self.sentence = sentence }
    }

    private nonisolated static func sentence(for error: FileChangeError, doing what: String, name: String) -> String {
        let shown = FileNames.shown(name)
        switch error {
        case .nameTaken: return "“\(shown)” could not be \(what) because something with that name is in the way."
        case .notFound: return "“\(shown)” could not be \(what) because it is no longer there."
        case .notPermitted: return "“\(shown)” could not be \(what): you don’t have permission."
        case .nameTooLong: return "“\(shown)” could not be \(what) because the name is too long."
        case .otherVolume: return "“\(shown)” could not be \(what) because it would have to go to another disk."
        case .intoItself: return "“\(shown)” could not be \(what) into itself."
        case .locked: return "“\(shown)” could not be \(what) because it is locked."
        case .changedWhileMoving: return "“\(shown)” could not be \(what) because it changed while it was being copied."
        case .sourceNotRemoved: return "“\(shown)” was copied but could not be removed from where it was."
        case .notEnoughSpace: return "“\(shown)” could not be \(what) because there isn’t enough free space."
        case .other(let description): return "“\(shown)” could not be \(what) (\(description))."
        }
    }

    private func report(_ sentence: String) {
        onUndoFailure?(sentence)
    }

    // MARK: Filing

    /// One item to file: into a folder (made when it is not there yet), or to the Trash.
    public struct Placement: Sendable, Equatable {
        public enum Kind: Sendable, Equatable {
            /// Into `into`, under its own name or `name`.
            case move(into: URL, name: String?)
            case trash
            /// A folder to the Trash only when no file is in it at any depth (Finder's ".DS_Store" aside): left
            /// otherwise. For a loose folder a filing took everything out of.
            case trashIfEmpty
            /// A folder to the path `folder`. When nothing is there, the folder becomes it (one move, under that
            /// name). When a folder is there, everything in the item joins it, a folder inside joining one of the
            /// same name there, and nothing is replaced (a taken name becomes "name 2"); the item, emptied, then
            /// goes to the Trash.
            case join(folder: URL)
        }

        public var item: URL
        public var kind: Kind
        /// The item must still be this one (as it was when proposed); nil: whatever is at `item`.
        public var expected: FileIdentity?
        public var reason: String?
        public var proposal: String?

        public init(item: URL, kind: Kind, expected: FileIdentity? = nil, reason: String? = nil, proposal: String? = nil) {
            self.item = item
            self.kind = kind
            self.expected = expected
            self.reason = reason
            self.proposal = proposal
        }
    }

    /// What a filing did, item by item.
    public struct FilingResult: Sendable {
        public struct Filed: Sendable, Equatable {
            public let proposal: String?
            public let from: URL
            /// Where it is now (for the Trash, its place there).
            public let to: URL
        }

        public struct Skipped: Sendable, Equatable {
            public let proposal: String?
            public let item: URL
            public let sentence: String
        }

        public var filed: [Filed] = []
        public var skipped: [Skipped] = []
        /// The folders made for it, outermost first.
        public var madeFolders: [URL] = []
        /// The run its changes are recorded under.
        public var run: String = ""
    }

    /// The items a filing is about to move out of iCloud whose contents are not on this Mac: those that go to a
    /// place outside iCloud. The Trash is no such place (an item in iCloud goes to iCloud's own), and within iCloud
    /// nothing has to be downloaded for a move.
    nonisolated static func leavingCloud(_ placements: [Placement], isAway: (URL) -> Bool = CloudItems.isAway,
                                         isInCloud: (URL) -> Bool = CloudItems.isInCloud) -> [URL] {
        placements.compactMap { placement in
            let place: URL
            switch placement.kind {
            case .move(let into, _): place = into
            case .join(let folder): place = folder
            case .trash, .trashIfEmpty: return nil
            }
            return isAway(placement.item) && !isInCloud(place) ? placement.item : nil
        }
    }

    /// Files items as one step on the undo list ("File 12 Items"): each into its folder, making the folders
    /// that are not there yet, or to the Trash. Nothing is replaced: a name that is taken in the folder gets
    /// the next free one ("report 2.pdf"). An item that is no longer there, or is not the one expected, is
    /// skipped and said, and the rest go on. Every change is told with its reason and its proposal, under one
    /// run. Undo puts every item back, takes the trashed ones out of the Trash and moves the folders the
    /// filing made to the Trash when nothing else is in them; redo does it all again.
    public func file(_ placements: [Placement], actionName: String? = nil) async -> FilingResult {
        let trasher = self.trasher
        let ending = filingsEnd
        struct Done: Sendable {
            var made: [ChangedItem] = []
            var moved: [(from: URL, item: ChangedItem, index: Int)] = []
            var carried: [(from: URL, item: ChangedItem, index: Int)] = []
            var trashed: [(entry: Trashed, index: Int)] = []
            var skipped: [(index: Int, sentence: String)] = []
        }
        let done: Done = await workNoThrow {
            var done = Done()
            // What is about to leave iCloud and is not on this Mac is sent for together, before anything moves
            // (`CloudItems`: moved as they were, each was downloaded in its turn).
            CloudItems.sendFor(Self.leavingCloud(placements))
            for (index, placement) in placements.enumerated() {
                let url = placement.item
                let name = FileNames.shown(url.lastPathComponent)
                // Explorer is quitting: nothing more is begun (`endFilingsAfterTheItemBeingMoved`).
                if ending.withLock({ $0 }) {
                    done.skipped.append((index, "“\(name)” was left as it is: Explorer was quitting."))
                    continue
                }
                guard let now = ChangedItem.read(url) else {
                    done.skipped.append((index, "“\(name)” is no longer there."))
                    continue
                }
                if let expected = placement.expected, now.identity != nil, now.identity != expected {
                    done.skipped.append((index, "“\(name)” has changed since it was proposed, so it was left as it is."))
                    continue
                }
                switch placement.kind {
                case .join(let target):
                    guard Self.isPlainFolder(url) else {
                        done.skipped.append((index, "“\(name)” is not a folder, so it was left as it is."))
                        continue
                    }
                    if FileChanges.isInside(target, folder: url) || Location.key(target) == Location.key(url) {
                        done.skipped.append((index, "“\(name)” could not be filed into itself."))
                        continue
                    }
                    // The folders above the place that are not there yet, outermost first.
                    var missing: [URL] = []
                    var walk = target.standardizedFileURL.deletingLastPathComponent()
                    while !FileChanges.exists(walk), walk.path != "/" {
                        missing.insert(walk, at: 0)
                        walk = walk.deletingLastPathComponent()
                    }
                    var refused: String?
                    for wanted in missing {
                        do throws(FileChangeError) {
                            try FileChanges.makeFolder(at: wanted)
                            done.made.append(ChangedItem.read(wanted) ?? ChangedItem(url: wanted, identity: nil, created: nil))
                        } catch {
                            refused = Self.sentence(for: error, doing: "filed", name: url.lastPathComponent)
                            break
                        }
                    }
                    // One item from where it is to a place that is free.
                    func carry(_ item: URL, to place: URL) -> String? {
                        let crosses = !CrossVolumeMove.isSameVolume(item, place.deletingLastPathComponent())
                        // (A function of its own: with the two moves written straight into the `do`, the
                        // compiler says, wrongly, that nothing in it throws.)
                        func move() throws(FileChangeError) {
                            if crosses {
                                try CrossVolumeMove.move(item, to: place)
                            } else {
                                try FileChanges.move(item, to: place)
                            }
                        }
                        do throws(FileChangeError) {
                            try move()
                        } catch {
                            return Self.sentence(for: error, doing: "filed", name: item.lastPathComponent)
                        }
                        let now = ChangedItem.read(place) ?? ChangedItem(url: place, identity: nil, created: nil)
                        if crosses { done.carried.append((item, now, index)) } else { done.moved.append((item, now, index)) }
                        return nil
                    }
                    // Everything in `from` into `into`, which is there: a folder joins one of its name, anything
                    // else goes in under a name that is free.
                    func join(_ from: URL, _ into: URL) {
                        let names = ((try? FileManager.default.contentsOfDirectory(atPath: from.path)) ?? []).sorted()
                        for child in names where child != ".DS_Store" && refused == nil {
                            let item = from.appendingPathComponent(child)
                            let there = into.appendingPathComponent(child)
                            if Self.isPlainFolder(item), FileChanges.exists(there), Self.isPlainFolder(there) {
                                join(item, there)
                                continue
                            }
                            let free = FileNames.firstFree(child, hasExtension: !Self.isPlainFolder(item)) { FileChanges.exists(into.appendingPathComponent($0)) }
                            refused = carry(item, to: into.appendingPathComponent(free, isDirectory: item.hasDirectoryPath))
                        }
                    }
                    if refused == nil {
                        if FileChanges.exists(target) {
                            if Self.isPlainFolder(target) {
                                join(url, target)
                            } else {
                                refused = "“\(name)” was left: “\(FileNames.shown(target.lastPathComponent))” is not a folder."
                            }
                        } else {
                            refused = carry(url, to: target)
                        }
                    }
                    if let refused {
                        done.skipped.append((index, refused))
                        continue
                    }
                    // Emptied by joining another folder: to the Trash, where undo finds it.
                    if FileChanges.exists(url), Self.holdsNoFiles(url) {
                        do {
                            done.trashed.append((Trashed(original: url, place: try trasher(url)), index))
                        } catch {
                            done.skipped.append((index, "“\(name)” was emptied but could not be moved to the Trash."))
                        }
                    }
                case .trashIfEmpty:
                    guard Self.isPlainFolder(url), Self.holdsNoFiles(url) else {
                        done.skipped.append((index, "“\(name)” was left because something is in it."))
                        continue
                    }
                    do {
                        done.trashed.append((Trashed(original: url, place: try trasher(url)), index))
                    } catch {
                        done.skipped.append((index, "“\(name)” could not be moved to the Trash."))
                    }
                case .trash:
                    do {
                        done.trashed.append((Trashed(original: url, place: try trasher(url)), index))
                    } catch {
                        done.skipped.append((index, "“\(name)” could not be moved to the Trash."))
                    }
                case .move(let folder, let newName):
                    if FileChanges.isInside(folder, folder: url) {
                        done.skipped.append((index, "“\(name)” could not be filed into itself."))
                        continue
                    }
                    // The folders that are not there yet, outermost first.
                    var missing: [URL] = []
                    var walk = folder.standardizedFileURL
                    while !FileChanges.exists(walk), walk.path != "/" {
                        missing.insert(walk, at: 0)
                        walk = walk.deletingLastPathComponent()
                    }
                    var refused: String?
                    for wanted in missing {
                        do throws(FileChangeError) {
                            try FileChanges.makeFolder(at: wanted)
                            done.made.append(ChangedItem.read(wanted) ?? ChangedItem(url: wanted, identity: nil, created: nil))
                        } catch {
                            refused = Self.sentence(for: error, doing: "filed", name: url.lastPathComponent)
                            break
                        }
                    }
                    if let refused {
                        done.skipped.append((index, refused))
                        continue
                    }
                    let base = newName.map(FileNames.onDisk) ?? url.lastPathComponent
                    // Already where it is to go, under that name: nothing to do.
                    if Location.key(url.deletingLastPathComponent()) == Location.key(folder), url.lastPathComponent == base {
                        done.skipped.append((index, "“\(name)” is already there."))
                        continue
                    }
                    let free = FileNames.firstFree(base, hasExtension: !Self.isPlainFolder(url)) {
                        FileChanges.exists(folder.appendingPathComponent($0))
                    }
                    let target = folder.appendingPathComponent(free, isDirectory: url.hasDirectoryPath)
                    let crosses = !CrossVolumeMove.isSameVolume(url, folder)
                    do throws(FileChangeError) {
                        if crosses {
                            try CrossVolumeMove.move(url, to: target)
                        } else {
                            try FileChanges.move(url, to: target)
                        }
                    } catch {
                        done.skipped.append((index, Self.sentence(for: error, doing: "filed", name: url.lastPathComponent)))
                        continue
                    }
                    let item = ChangedItem.read(target) ?? ChangedItem(url: target, identity: nil, created: nil)
                    if crosses { done.carried.append((url, item, index)) } else { done.moved.append((url, item, index)) }
                }
            }
            // A folder made for an item that then could not be moved into it is taken away again, the innermost
            // first, while nothing at all is in it. (It was left behind empty, as a step of its own to undo, with
            // nothing said of it.) Only a folder that is empty can go this way.
            for folder in done.made.reversed() where rmdir(folder.url.path) == 0 {
                done.made.removeAll { $0.url == folder.url }
            }
            return done
        }

        let run = FileChange.newRun()
        var result = FilingResult(run: run)
        result.madeFolders = done.made.map(\.url)
        result.skipped = done.skipped.map { FilingResult.Skipped(proposal: placements[$0.index].proposal, item: placements[$0.index].item, sentence: $0.sentence) }
        var changes = done.made.map { FileChange(action: .newFolder, from: nil, to: $0.url, item: $0, run: run) }
        var filed: [(index: Int, change: FileChange)] = []
        for move in done.moved + done.carried {
            let placement = placements[move.index]
            filed.append((move.index, FileChange(action: .move, from: move.from, to: move.item.url, item: move.item, run: run,
                                                 reason: placement.reason, proposal: placement.proposal)))
        }
        for trashed in done.trashed {
            let placement = placements[trashed.index]
            filed.append((trashed.index, FileChange(action: .trash, from: trashed.entry.original, to: trashed.entry.inTrash.url,
                                                    item: trashed.entry.inTrash, run: run, reason: placement.reason, proposal: placement.proposal)))
        }
        // In the order of the placements, and for one placement in the order its changes were made (a folder that
        // joined another: what moved first, the emptied folder to the Trash last).
        filed = filed.enumerated().sorted { ($0.element.index, $0.offset) < ($1.element.index, $1.offset) }.map(\.element)
        changes += filed.map(\.change)
        result.filed = filed.map { FilingResult.Filed(proposal: placements[$0.index].proposal, from: $0.change.from ?? placements[$0.index].item, to: $0.change.to) }
        guard !filed.isEmpty || !done.made.isEmpty else { return result }
        tell(changes)
        if !done.trashed.isEmpty { onTrashed?(done.trashed.map { (original: $0.entry.original, inTrash: $0.entry.inTrash.url) }) }

        let moved = done.moved.map { (from: $0.from, item: $0.item) }
        let carriedNow = Holder<[(from: URL, item: ChangedItem)]>()
        carriedNow.value = done.carried.map { (from: $0.from, item: $0.item) }
        let trashedNow = Holder<[Trashed]>()
        trashedNow.value = done.trashed.map(\.entry)
        let folders = done.made
        let foldersInTrash = Holder<[Trashed]>()
        // A folder that joined another gave many changes: it is still one item filed.
        let count = Set(filed.map(\.index)).count
        let stepName = actionName
            ?? (count == 1 ? "File “\(FileNames.shown(placements[filed[0].index].item.lastPathComponent))”" : "File \(count) Items")
        record(Step(name: stepName, run: run, undo: { [weak self] in
            // What went to the Trash comes back first: a folder the filing emptied must be there again before
            // what was in it returns to it.
            guard let self, await self.takeOutOfTrash((trashedNow.value ?? []).reversed()) else { return false }
            guard await self.moveBack(moved) else { return false }
            guard await self.carryBack(carriedNow.value ?? []) else { return false }
            foldersInTrash.value = await self.trashIfEmpty(folders.reversed())
            return true
        }, redo: { [weak self] in
            guard let self else { return false }
            guard await self.takeOutOfTrash((foldersInTrash.value ?? []).reversed()) else { return false }
            foldersInTrash.value = []
            guard await self.moveAgain(moved.map { (from: $0.from, to: $0.item.url) }) else { return false }
            guard let forward = await self.carryAgain(carriedNow.value ?? []) else { return false }
            carriedNow.value = forward
            var again: [Trashed] = []
            for entry in trashedNow.value ?? [] {
                guard let trashed = await self.trashAgain(entry.original) else {
                    trashedNow.value = again
                    return false
                }
                again.append(trashed)
            }
            trashedNow.value = again
            return true
        }))
        return result
    }

    /// Moves folders a filing made to the Trash, each only while it is still that folder and holds nothing
    /// but other folders the filing made that hold nothing (Finder's ".DS_Store" aside): a folder something
    /// else was put into since stays. Of nested ones, only the outermost goes, with the others inside it.
    private func trashIfEmpty(_ folders: [ChangedItem]) async -> [Trashed] {
        let removable: [ChangedItem] = await workNoThrow {
            var empty: Set<String> = []
            // Innermost first, so a folder holding only emptied folders of the filing counts as empty.
            for folder in folders.sorted(by: { $0.url.path.count > $1.url.path.count }) where folder.isStillThere {
                let inside = (try? FileManager.default.contentsOfDirectory(atPath: folder.url.path)) ?? ["?"]
                let path = folder.url.standardizedFileURL.path
                if inside.allSatisfy({ $0 == ".DS_Store" || empty.contains(path + "/" + $0) }) { empty.insert(path) }
            }
            return folders.filter { folder in
                let path = folder.url.standardizedFileURL.path
                return empty.contains(path) && !empty.contains(folder.url.deletingLastPathComponent().standardizedFileURL.path)
            }
        }
        var trashed: [Trashed] = []
        for folder in removable {
            guard let place = await trashReturningPlace(folder) else { continue }
            trashed.append(place)
        }
        return trashed
    }

    // MARK: Telling of changes

    /// Tells `onChanged` of changes just made. Under an undo or a redo they are marked as such and get its
    /// run; a change made outside a command without a run of its own gets a new one.
    private func tell(_ changes: [FileChange]) {
        guard !changes.isEmpty, let onChanged else { return }
        var told = changes
        let replay = ChangeReplay.current
        let fallback = FileChange.newRun()
        for index in told.indices {
            if let replay {
                told[index].cause = replay.cause
                told[index].undoes = replay.undoes
                told[index].run = replay.run
            } else if told[index].run.isEmpty {
                told[index].run = fallback
            }
        }
        onChanged(told)
    }

    /// An item moved or renamed from one place to another, read where it is now (run filled in by `tell`).
    private nonisolated static func placeChange(from: URL, to: URL) -> FileChange {
        FileChange(action: FileChange.placeAction(from: from, to: to), from: from, to: to, item: ChangedItem.read(to), run: "")
    }

    // MARK: Undo steps

    /// One change that can be undone and done again. Both directions are asynchronous and say whether
    /// they worked.
    private final class Step {
        let name: String
        /// The run of the changes the step made (`FileChange.run`): its undo and redo name it.
        let run: String
        let undo: @MainActor () async -> Bool
        let redo: @MainActor () async -> Bool

        init(name: String, run: String = FileChange.newRun(), undo: @escaping @MainActor () async -> Bool,
             redo: @escaping @MainActor () async -> Bool) {
            self.name = name
            self.run = run
            self.undo = undo
            self.redo = redo
        }
    }

    /// A value filled in later (where the Trash put something).
    private final class Holder<Value> {
        var value: Value?
    }

    /// What the undo list calls. (The list keeps an Objective-C target and message; the closure-taking
    /// variant of `registerUndo` was seen to hand a dictionary to a handler registered from inside another
    /// one, on macOS 27.0.) The list does not keep its targets alive, so each invoker is also passed as
    /// the message's argument, which it does keep.
    @MainActor private final class Invoker: NSObject {
        var handler: (() -> Void)?

        @objc func invoke(_ sender: Any?) {
            handler?()
        }
    }

    /// The run of the step put on the undo list last, for as long as it is known to be the one Undo takes next:
    /// nil once it was undone. The list itself tells only a step's name, and steps of different kinds, made in
    /// different windows, can share one ("Move of 2 Items").
    public private(set) var topStepRun: String?

    /// Puts a step on the undo list. Undoing it puts it on the redo list at once and then does the work;
    /// if the work fails, the step is taken off again, so the menus never offer what cannot be done.
    @discardableResult
    private func record(_ step: Step) -> Invoker {
        topStepRun = step.run
        let undoInvoker = Invoker()
        undoInvoker.handler = { [weak self] in
            guard let self else { return }
            // Undone, it is no longer the step to be undone next (a redo records it again).
            if self.topStepRun == step.run { self.topStepRun = nil }
            // This runs inside undo(): what is registered now is the redo.
            let redoInvoker = Invoker()
            redoInvoker.handler = { [weak self] in
                guard let self else { return }
                // And this inside redo(): the step goes back on the undo list.
                let again = self.record(step)
                self.run(step.redo, as: .redo, of: step.run, takingOffOnFailure: again)
            }
            self.register(redoInvoker, named: step.name)
            self.run(step.undo, as: .undo, of: step.run, takingOffOnFailure: redoInvoker)
        }
        register(undoInvoker, named: step.name)
        return undoInvoker
    }

    private func register(_ invoker: Invoker, named name: String) {
        // Inside undo() and redo() the list has a group of its own open.
        let needsGroup = !undoManager.isUndoing && !undoManager.isRedoing
        if needsGroup { undoManager.beginUndoGrouping() }
        undoManager.registerUndo(withTarget: invoker, selector: #selector(Invoker.invoke(_:)), object: invoker)
        undoManager.setActionName(name)
        if needsGroup { undoManager.endUndoGrouping() }
    }

    private func run(_ direction: @escaping @MainActor () async -> Bool, as cause: FileChange.Cause, of stepRun: String,
                     takingOffOnFailure invoker: Invoker) {
        activeCount += 1
        // What the direction changes is told as this undo or redo of the step's run, in a run of its own.
        let replay = ChangeReplay(cause: cause, undoes: stepRun, run: FileChange.newRun())
        Task {
            let worked = await ChangeReplay.$current.withValue(replay) { await direction() }
            self.activeCount -= 1
            if !worked { self.undoManager.removeAllActions(withTarget: invoker) }
        }
    }

    /// Waits until no change, undo or redo is under way (for tests).
    public func idle() async {
        while activeCount > 0 { try? await Task.sleep(for: .milliseconds(5)) }
    }

    // MARK: The background queue

    private func work<Value: Sendable>(_ body: @escaping @Sendable () throws(FileChangeError) -> Value) async throws(FileChangeError) -> Value {
        activeCount += 1
        defer { activeCount -= 1 }
        let result: Result<Value, FileChangeError> = await withCheckedContinuation { continuation in
            queue.async {
                do throws(FileChangeError) {
                    continuation.resume(returning: .success(try body()))
                } catch {
                    continuation.resume(returning: .failure(error))
                }
            }
        }
        return try result.get()
    }

    /// Under way like `work`. (It was not counted: a filing, a move to the Trash and most other changes were
    /// under way with `activeCount` at nought, so `idle` did not wait for them and nothing could tell that files
    /// were being moved.)
    private func workNoThrow<Value: Sendable>(_ body: @escaping @Sendable () -> Value) async -> Value {
        activeCount += 1
        defer { activeCount -= 1 }
        return await withCheckedContinuation { continuation in
            queue.async { continuation.resume(returning: body()) }
        }
    }
}

// MARK: Pictures

extension FileOperations {
    /// Turns pictures a quarter, to the left unless `clockwise` (`PictureEdits.rotate`). Undo turns them
    /// back. Stops at the first picture that cannot be turned; the ones before it stay turned (and can be
    /// undone).
    public func rotate(_ urls: [URL], clockwise: Bool) async throws(FileChangeError) {
        let result = await turnEach(urls, clockwise: clockwise)
        if !result.done.isEmpty {
            let turned = result.done
            record(Step(name: clockwise ? "Rotate Right" : "Rotate Left", undo: { [weak self] in
                await self?.turn(turned, clockwise: !clockwise, doing: "turned back") ?? false
            }, redo: { [weak self] in
                await self?.turn(turned, clockwise: clockwise, doing: "turned again") ?? false
            }))
        }
        if let failure = result.failure { throw failure }
    }

    private func turn(_ urls: [URL], clockwise: Bool, doing what: String) async -> Bool {
        let result = await turnEach(urls, clockwise: clockwise)
        guard let failure = result.failure else { return true }
        let name = urls.indices.contains(result.done.count) ? urls[result.done.count].lastPathComponent : ""
        report(Self.sentence(for: failure, doing: what, name: name))
        return false
    }

    /// Turns each of them a quarter, in order: a picture by `PictureEdits`, a movie by `MovieEdits` (its
    /// picture data is not encoded again). Stops at the first that cannot be turned.
    private func turnEach(_ urls: [URL], clockwise: Bool) async -> (done: [URL], failure: FileChangeError?) {
        activeCount += 1
        defer { activeCount -= 1 }
        var done: [URL] = []
        for url in urls {
            do throws(FileChangeError) {
                if MovieEdits.isMovie(url) {
                    try await MovieEdits.rotate(url, clockwise: clockwise)
                } else {
                    try await work { () throws(FileChangeError) in try PictureEdits.rotate(url, clockwise: clockwise) }
                }
            } catch {
                return (done, error)
            }
            done.append(url)
        }
        return (done, nil)
    }

    /// Quick Actions > Trim: the part of a movie or a sound file from `start` to `end` seconds
    /// (`MovieEdits.trim`). Without `replacing` it is written beside the file as "<name> Trimmed"; with it
    /// the part takes the file's name and the whole file goes to the Trash, so nothing is lost and Undo
    /// brings it back. Returns the file the part is in.
    @discardableResult
    public func trim(_ url: URL, from start: Double, to end: Double, replacing: Bool) async throws(FileChangeError) -> URL {
        activeCount += 1
        defer { activeCount -= 1 }
        let clip = try await MovieEdits.trim(url, from: start, to: end)
        guard replacing else {
            if let item = ChangedItem.read(clip) { recordCopies([item], name: "Trim") }
            return clip
        }
        let trasher = self.trasher
        let result: Result<(ChangedItem, Trashed), FileChangeError> = await workNoThrow {
            // The whole file makes room first (to the Trash: nothing is destroyed).
            guard let place = try? trasher(url) else { return .failure(.notPermitted(url)) }
            let old = Trashed(original: url, place: place)
            do throws(FileChangeError) {
                try FileChanges.move(clip, to: url)
            } catch {
                try? FileChanges.move(old.inTrash.url, to: old.original)
                return .failure(error)
            }
            return .success((ChangedItem.read(url) ?? ChangedItem(url: url, identity: nil, created: nil), old))
        }
        switch result {
        case .success(let (made, old)):
            recordCopies([made], replaced: [old], name: "Trim")
            return url
        case .failure(let error):
            // (The part stays beside the file under its "Trimmed" name.)
            if let item = ChangedItem.read(clip) { recordCopies([item], name: "Trim") }
            throw error
        }
    }

    /// Quick Actions > Add Password: beside each PDF a copy that opens only with the password
    /// (`PDFEdits.lockedCopy`). Returns the copies made; when one cannot be made the ones before it stay
    /// and the error is thrown. Undo moves the copies to the Trash.
    @discardableResult
    public func lockPDFs(_ urls: [URL], password: String) async throws(FileChangeError) -> [URL] {
        activeCount += 1
        defer { activeCount -= 1 }
        let result: (made: [URL], failure: FileChangeError?) = await workNoThrow {
            var made: [URL] = []
            for url in urls {
                do throws(FileChangeError) {
                    made.append(try PDFEdits.lockedCopy(of: url, password: password))
                } catch {
                    return (made, error)
                }
            }
            return (made, nil)
        }
        let items = result.made.compactMap { ChangedItem.read($0) }
        if !items.isEmpty { recordCopies(items, name: "Add Password") }
        if let failure = result.failure { throw failure }
        return result.made
    }

    /// Makes one PDF of the pictures, beside the first of them and named after it (`PictureEdits.makePDF`).
    /// Returns the PDF. Undo moves it to the Trash.
    @discardableResult
    public func createPDF(from urls: [URL]) async throws(FileChangeError) -> URL {
        let made = try await work { () throws(FileChangeError) -> URL in
            try PictureEdits.makePDF(of: urls)
        }
        if let item = ChangedItem.read(made) {
            recordCopies([item], name: "Create PDF")
        }
        return made
    }
}

// MARK: Convert Image

extension FileOperations {
    /// Quick Actions > Convert Image: a copy of each picture in another format, beside it
    /// (`PictureEdits.convert`). Returns the copies made; when one cannot be converted the ones before it
    /// stay and the error is thrown. Undo moves the copies to the Trash.
    @discardableResult
    public func convertPictures(_ urls: [URL], to format: PictureEdits.Format, size: PictureEdits.Size = .actual,
                                keepsDetails: Bool = true) async throws(FileChangeError) -> [URL] {
        let result: (made: [URL], failure: FileChangeError?) = await workNoThrow {
            var made: [URL] = []
            for url in urls {
                do throws(FileChangeError) {
                    made.append(try PictureEdits.convert(url, to: format, size: size, keepsDetails: keepsDetails))
                } catch {
                    return (made, error)
                }
            }
            return (made, nil)
        }
        let items = result.made.compactMap { ChangedItem.read($0) }
        if !items.isEmpty { recordCopies(items, name: "Convert Image") }
        if let failure = result.failure { throw failure }
        return result.made
    }
}

// MARK: Remove Background

extension FileOperations {
    /// Quick Actions > Remove Background: beside each picture a PNG of its subjects alone
    /// (`PictureEdits.removeBackground`). Returns the copies made; when one cannot be done the ones before
    /// it stay and the error is thrown. Undo moves the copies to the Trash.
    @discardableResult
    public func removeBackgrounds(of urls: [URL]) async throws(FileChangeError) -> [URL] {
        let result: (made: [URL], failure: FileChangeError?) = await workNoThrow {
            var made: [URL] = []
            for url in urls {
                do throws(FileChangeError) {
                    made.append(try PictureEdits.removeBackground(of: url))
                } catch {
                    return (made, error)
                }
            }
            return (made, nil)
        }
        let items = result.made.compactMap { ChangedItem.read($0) }
        if !items.isEmpty { recordCopies(items, name: "Remove Background") }
        if let failure = result.failure { throw failure }
        return result.made
    }
}

// MARK: Compress

extension FileOperations {
    /// File > Compress: a zip archive of the items next to them (`Archives.compress`): "Report.pdf.zip" for
    /// one item, "Archive.zip" for several. Undo moves the archive to the Trash, as Finder's Undo Compress
    /// does. Returns the archive.
    @discardableResult
    public func compress(_ urls: [URL], control: CopyControl = CopyControl()) async throws(FileChangeError) -> URL {
        let made = try await work { () throws(FileChangeError) -> URL in
            try Archives.compress(urls, control: control)
        }
        if let item = ChangedItem.read(made) {
            recordCopies([item], name: "Compress")
        }
        return made
    }
}

/// The undo or redo being carried out in the current task, and the run of the step it belongs to: the
/// changes it makes are told as that (`FileOperations.tell`).
struct ChangeReplay: Sendable {
    let cause: FileChange.Cause
    let undoes: String
    let run: String

    @TaskLocal static var current: ChangeReplay?
}
