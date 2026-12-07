import ExplorerCore
import Foundation

/// Writes the record of windows and tabs to the session file and reads it back at launch.
///
/// A change is written one second after the last change (browsing changes the session many times a
/// second), on a background queue; quitting writes at once. The file's place is given by whoever makes the
/// store: the app passes a file in its Application Support folder, tests one in a scratch folder.
public final class SessionStore {
    /// Runs `work` on the main actor after `delay` seconds and returns what cancels it. The app's waits
    /// with a task; tests pass one that only records, and run the work themselves.
    public typealias Scheduler = @MainActor (_ delay: TimeInterval, _ work: @escaping @MainActor () -> Void) -> (@MainActor () -> Void)

    /// How long after the last change the file is written.
    public static let delay: TimeInterval = 1

    public let file: URL
    /// Gives the record to write; set by the window manager.
    public var snapshot: (() -> SessionSnapshot)?

    private let schedule: Scheduler
    private var cancelPending: (@MainActor () -> Void)?
    /// What was last handed to the writer, so that a change that changes nothing is not written again.
    private var lastWritten: Data?
    /// One writer at a time, in order, off the main thread.
    private let writer = DispatchQueue(label: "com.ferree.explorer.session", qos: .utility)

    public init(file: URL, scheduler: Scheduler? = nil) {
        self.file = file
        schedule = scheduler ?? { delay, work in
            let task = Task { @MainActor in
                try? await Task.sleep(for: .seconds(delay))
                if !Task.isCancelled { work() }
            }
            return { task.cancel() }
        }
    }

    /// The file the app keeps its session in: `Explorer/Session.json` in the user's Application Support
    /// folder. (Only the path is worked out here; the folder is made when the file is first written.)
    public nonisolated static var defaultFile: URL {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support", isDirectory: true)
        return support.appendingPathComponent("Explorer", isDirectory: true).appendingPathComponent("Session.json", isDirectory: false)
    }

    /// Something about the windows or tabs changed: the file is written `delay` seconds after the last
    /// such call.
    public func noteChange() {
        cancelPending?()
        cancelPending = schedule(Self.delay) { [weak self] in
            self?.cancelPending = nil
            self?.write(waiting: false)
        }
    }

    /// Writes now and returns when the file is on disk. For quitting: nothing runs after
    /// `applicationWillTerminate` returns, so this one write cannot be left to the background.
    public func saveNow() {
        cancelPending?()
        cancelPending = nil
        write(waiting: true)
    }

    /// True while a change is waiting for its second to pass.
    public var hasPendingChange: Bool { cancelPending != nil }

    private func write(waiting: Bool) {
        guard let snapshot else { return }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(snapshot()) else {
            Log.app.error("the session could not be encoded")
            return
        }
        guard data != lastWritten else {
            // Nothing new, but an earlier write may still be on its way to the disk.
            if waiting { writer.sync {} }
            return
        }
        lastWritten = data
        let file = file
        let work: @Sendable () -> Void = {
            do {
                try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                try data.write(to: file, options: .atomic)
            } catch {
                Log.app.error("the session file could not be written: error \((error as NSError).code, privacy: .public)")
            }
        }
        if waiting { writer.sync(execute: work) } else { writer.async(execute: work) }
    }

    /// Waits until every write handed to the background so far is on disk (tests use this).
    public func waitForWrites() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            writer.async { continuation.resume() }
        }
    }

    /// Reads a session file, off the main thread. Nil when there is none or it cannot be read.
    public nonisolated static func load(from file: URL) async -> SessionSnapshot? {
        await Task.detached(priority: .userInitiated) { () -> SessionSnapshot? in
            guard let data = try? Data(contentsOf: file) else { return nil }
            return try? JSONDecoder().decode(SessionSnapshot.self, from: data)
        }.value
    }
}
