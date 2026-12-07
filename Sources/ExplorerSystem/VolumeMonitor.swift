import AppKit
import Foundation

/// Something that knows the mounted volumes and says when they change. `VolumeMonitor` is the real one;
/// `SidebarStore` takes this protocol so its rules can be tested with made-up volumes.
@MainActor
public protocol VolumeProviding: AnyObject {
    /// The volumes Finder would show, as last read.
    var volumes: [Volume] { get }
    /// Adds a handler that is called with the new list after `volumes` changed. Keep the token to remove it.
    @discardableResult
    func addChangeHandler(_ handler: @escaping @MainActor ([Volume]) -> Void) -> VolumeChangeToken
    /// Removes a handler added with `addChangeHandler`.
    func removeChangeHandler(_ token: VolumeChangeToken)
}

/// Identifies one change handler of a `VolumeProviding`.
public struct VolumeChangeToken: Sendable, Hashable {
    private let id = UUID()

    /// A new token, different from every other. For types that implement `VolumeProviding`.
    public init() {}
}

/// The mounted volumes, kept current.
///
/// Lists what `FileManager.mountedVolumeURLs` reports (skipping hidden volumes, and leaving out any that is
/// not browsable) and reads the list again whenever the workspace says a volume was mounted, unmounted or
/// renamed. The listing runs on a queue of its own, because it may block on a slow volume; results and
/// change handlers arrive on the main actor.
@MainActor
public final class VolumeMonitor: VolumeProviding {
    /// How the monitor asks macOS to unmount: `FileManager.unmountVolume(at:options:completionHandler:)`.
    public typealias Unmounter = @Sendable (URL, FileManager.UnmountOptions, @escaping @Sendable ((any Error)?) -> Void) -> Void

    /// The volumes Finder would show, as last listed. Empty until the first listing has come back.
    public private(set) var volumes: [Volume] = []
    /// False until the first listing has come back.
    public private(set) var hasLoaded = false

    private let notifications: NotificationCenter
    private let list: @Sendable () -> [Volume]
    private let unmounter: Unmounter
    /// Listing happens here, one at a time; a volume that hangs stalls this queue only.
    private let queue = DispatchQueue(label: "com.ferree.explorer.volumes", qos: .userInitiated)
    private var observers: [any NSObjectProtocol] = []
    private var handlers: [(token: VolumeChangeToken, handler: @MainActor ([Volume]) -> Void)] = []
    private var refreshRequested = false
    private var refreshTask: Task<Void, Never>?
    /// Raised by `stop()`, so a listing that was under way then is thrown away.
    private var epoch = 0
    /// How many listings have completed; tests use it to see that a notification led to one.
    private(set) var refreshCount = 0

    /// Creates a monitor. The defaults are the real ones; tests pass their own notification centre, list
    /// and unmounter.
    ///
    /// - Parameters:
    ///   - notifications: where mount, unmount and rename notifications are posted (the workspace's own
    ///     centre; they are not posted to the default one).
    ///   - list: reads the volumes; called on the monitor's queue.
    ///   - unmounter: starts an unmount and reports back on any thread.
    public init(notifications: NotificationCenter = NSWorkspace.shared.notificationCenter,
                list: @escaping @Sendable () -> [Volume] = { Volume.mounted() },
                unmounter: @escaping Unmounter = { url, options, completion in
                    FileManager.default.unmountVolume(at: url, options: options, completionHandler: completion)
                }) {
        self.notifications = notifications
        self.list = list
        self.unmounter = unmounter
    }

    isolated deinit {
        for observer in observers {
            notifications.removeObserver(observer)
        }
    }

    /// Starts watching for mounts, unmounts and renames, and reads the list for the first time.
    public func start() {
        guard observers.isEmpty else { return }
        let names = [NSWorkspace.didMountNotification, NSWorkspace.didUnmountNotification, NSWorkspace.didRenameVolumeNotification]
        for name in names {
            // Delivered on the main queue, which is where this object lives.
            observers.append(notifications.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.volumesMayHaveChanged()
                }
            })
        }
        requestRefresh()
    }

    /// Stops watching. No change handler is called after this returns, until `start()`, `refresh()` or
    /// `eject(_:options:)` (which lists again when it is done) is called.
    public func stop() {
        for observer in observers {
            notifications.removeObserver(observer)
        }
        observers.removeAll()
        epoch += 1
        // A listing that was asked for while another was under way is dropped too: it would otherwise run
        // in the new epoch and report.
        refreshRequested = false
    }

    /// Adds a handler that is called with the new list whenever a listing differs from the one before
    /// (and once for the very first listing).
    @discardableResult
    public func addChangeHandler(_ handler: @escaping @MainActor ([Volume]) -> Void) -> VolumeChangeToken {
        let token = VolumeChangeToken()
        handlers.append((token, handler))
        return token
    }

    /// Removes a handler added with `addChangeHandler`.
    public func removeChangeHandler(_ token: VolumeChangeToken) {
        handlers.removeAll { $0.token == token }
    }

    /// Reads the list now and returns it once it is in `volumes`. Works whether or not the monitor has
    /// been started.
    @discardableResult
    public func refresh() async -> [Volume] {
        requestRefresh()
        await refreshTask?.value
        return volumes
    }

    /// Ejects a volume: asks macOS to unmount it with exactly the options given.
    ///
    /// The caller chooses the options, as Finder does: `.allPartitionsAndEjectDisk` when the volume is the
    /// only one on its disk (the disk is then ejected as well), none to unmount this volume alone.
    /// Without `.withoutUI` macOS may show its own "disk is in use" dialog before this returns; tests
    /// always pass `.withoutUI`.
    ///
    /// - Throws: `EjectFailure` when the volume stays mounted, naming the process that is using it when
    ///   macOS says which one.
    public func eject(_ volume: Volume, options: FileManager.UnmountOptions) async throws(EjectFailure) {
        let unmounter = self.unmounter
        let result: Result<Void, EjectFailure> = await withCheckedContinuation { continuation in
            // Not on the listing queue: a listing stuck on a dead volume must not hold up ejecting it.
            DispatchQueue.global(qos: .userInitiated).async {
                unmounter(volume.url, options) { error in
                    if let error {
                        let failure = EjectFailure(volume: volume, error: error, nameOfProcess: VolumeMonitor.nameOfProcess)
                        continuation.resume(returning: .failure(failure))
                    } else {
                        continuation.resume(returning: .success(()))
                    }
                }
            }
        }
        // The unmount notification leads to a new listing too; this covers the case where none is posted.
        requestRefresh()
        try result.get()
    }

    /// The name to show for a process that keeps a disk busy: the app's name as the user knows it, or the
    /// plain process name for something that is not an app.
    nonisolated static func nameOfProcess(_ processID: Int32) -> String? {
        if let name = NSRunningApplication(processIdentifier: processID)?.localizedName, !name.isEmpty {
            return name
        }
        var buffer = [CChar](repeating: 0, count: 256)
        let length = proc_name(processID, &buffer, UInt32(buffer.count))
        guard length > 0 else { return nil }
        let name = String(decoding: buffer.prefix(Int(length)).map { UInt8(bitPattern: $0) }, as: UTF8.self)
        return name.isEmpty ? nil : name
    }

    /// A mount, unmount or rename was announced. One that was already on its way when `stop()` was called
    /// is dropped.
    private func volumesMayHaveChanged() {
        guard !observers.isEmpty else { return }
        requestRefresh()
    }

    private func requestRefresh() {
        refreshRequested = true
        guard refreshTask == nil else { return }
        refreshTask = Task { [weak self] in
            await self?.runRefreshes()
        }
    }

    /// Lists until no further request came in while listing: several notifications in a row cost one
    /// extra listing, not one each.
    private func runRefreshes() async {
        while refreshRequested {
            refreshRequested = false
            let startedIn = epoch
            let list = self.list
            let found = await queue.perform { list() }
            refreshCount += 1
            if startedIn == epoch {
                apply(found)
            }
        }
        refreshTask = nil
    }

    private func apply(_ found: [Volume]) {
        let changed = !hasLoaded || found != volumes
        volumes = found
        hasLoaded = true
        guard changed else { return }
        for entry in handlers {
            entry.handler(found)
        }
    }
}
