import CoreServices
import Foundation

/// Says that something changed anywhere below some folders: one FSEvents stream over the folders' whole
/// trees, with the paths of what changed. Unlike `DirectoryWatcher` it does not narrow events down to one
/// folder's own entries, and it does not tell what kind of change it was; it is for a client that looks
/// again for itself (the semantic index brings itself up to date, reading only what is new or changed).
///
/// The system gathers events for `latency` seconds before it reports them, so a file being written or a
/// folder being copied arrives as a few batches, not thousands of calls. `handler` is called on a queue of
/// the watcher's own.
public final class TreeWatcher: @unchecked Sendable {
    public let folders: [URL]
    private let latency: TimeInterval
    private let queue = DispatchQueue(label: "com.ferree.explorer.tree-watcher", qos: .utility)
    private let lock = NSLock()
    /// Guarded by `lock`.
    private var stream: FSEventStreamRef?

    /// What the stream holds on to: the handler, released by the stream when it is let go.
    private final class Context: @unchecked Sendable {
        let handler: @Sendable ([String]) -> Void
        init(handler: @escaping @Sendable ([String]) -> Void) { self.handler = handler }
    }

    private let context: Context

    /// - Parameter handler: called with the paths that changed (folders or files; when the system lost
    ///   track of single changes, the folder below which they happened).
    public init(folders: [URL], latency: TimeInterval = 2, handler: @escaping @Sendable ([String]) -> Void) {
        self.folders = folders
        self.latency = latency
        context = Context(handler: handler)
    }

    deinit { stop() }

    /// Starts watching; false when the system would not make the stream (no folder exists, for one).
    @discardableResult
    public func start() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard stream == nil else { return true }
        let paths = folders.map(\.path)
        let pointer = Unmanaged.passRetained(context).toOpaque()
        var info = FSEventStreamContext(version: 0, info: pointer, retain: nil, release: { info in
            if let info { Unmanaged<Context>.fromOpaque(info).release() }
        }, copyDescription: nil)
        let flags = FSEventStreamCreateFlags(kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagUseCFTypes)
        guard let made = FSEventStreamCreate(nil, Self.callback, &info, paths as CFArray,
                                             FSEventStreamEventId(kFSEventStreamEventIdSinceNow), latency, flags) else {
            Unmanaged<Context>.fromOpaque(pointer).release()
            return false
        }
        FSEventStreamSetDispatchQueue(made, queue)
        guard FSEventStreamStart(made) else {
            FSEventStreamInvalidate(made)
            FSEventStreamRelease(made)
            return false
        }
        stream = made
        return true
    }

    /// Stops watching. Nothing is reported after this returns.
    public func stop() {
        lock.lock()
        let running = stream
        stream = nil
        lock.unlock()
        guard let running else { return }
        FSEventStreamStop(running)
        FSEventStreamInvalidate(running)
        FSEventStreamRelease(running)
    }

    private static let callback: FSEventStreamCallback = { _, info, count, paths, _, _ in
        guard let info, count > 0 else { return }
        let context = Unmanaged<Context>.fromOpaque(info).takeUnretainedValue()
        // With `UseCFTypes` the paths come as a CFArray of strings.
        let array = Unmanaged<CFArray>.fromOpaque(paths).takeUnretainedValue() as NSArray
        context.handler(array.compactMap { $0 as? String })
    }

    /// True when a path is worth looking again for, which is when the index could read it or what is below
    /// it. Not: a hidden file or anything inside a hidden folder (Finder's `.DS_Store`, a sync tool's own
    /// bookkeeping); anything inside a folder the index passes over (`DocumentText.passedOverFolders`: what
    /// tools fetch and build); a file of a kind the index does not read (a compiler's output, a lock file).
    /// A build that runs in the folders writes thousands of such files, and each used to have the whole
    /// tree looked through again.
    ///
    /// A path whose ending is of no kind that is read may still be a folder with a dot in its name, so the
    /// disk is asked; one that is gone counts (a folder moved away is told as itself alone, not file by
    /// file).
    public static func matters(_ path: String, under folders: [URL]) -> Bool {
        var rest = path
        for folder in folders where path.hasPrefix(folder.path) {
            rest = String(path.dropFirst(folder.path.count))
            break
        }
        let parts = rest.split(separator: "/")
        if parts.contains(where: { $0.hasPrefix(".") || DocumentText.passedOverFolders.contains(String($0)) }) { return false }
        guard let last = parts.last, last.contains(".") else { return true }
        if DocumentText.kind(of: URL(fileURLWithPath: path)) != nil { return true }
        var isFolder: ObjCBool = false
        return !FileManager.default.fileExists(atPath: path, isDirectory: &isFolder) || isFolder.boolValue
    }
}
