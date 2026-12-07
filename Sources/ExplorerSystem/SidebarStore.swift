import AppKit
import Foundation

/// The sidebar's sections and rows, kept in step with Finder's own sidebar.
///
/// Favourites and the Locations rows come from Finder's lists (through `SidebarListSource`), volumes from a
/// `VolumeProviding`, tags from Finder's tag list file; `SidebarBuilder` holds the rules that combine them.
/// The store reads again when a list's observer fires, when a list's seed has changed by the time Explorer
/// becomes active, when a volume is mounted, unmounted or renamed, and when the tag file changes. Reading
/// happens on a queue of its own; `snapshot` and `onChange` live on the main actor.
///
/// The store only reads. Explorer does not change Finder's lists.
@MainActor
public final class SidebarStore {
    /// The sidebar as last read. Has no sections until the first read has finished.
    public private(set) var snapshot = SidebarSnapshot(sections: [])
    /// False until the first read has finished.
    public private(set) var hasLoaded = false
    /// Called with the new snapshot whenever it differs from the one before (and once for the first).
    public var onChange: (@MainActor (SidebarSnapshot) -> Void)?

    /// Everything one read gathers off the main thread.
    private struct Sources: Sendable {
        var favorites: SidebarListContents?
        var locations: SidebarListContents?
        var tags: [SidebarTag]
        /// The cloud services' folders (`~/Library/CloudStorage`).
        var cloud: [CloudStorageFolder] = []
    }

    /// The two lists' change counters.
    private struct Seeds: Sendable, Equatable {
        var favorites: UInt32?
        var locations: UInt32?
    }

    private let lists: any SidebarListSource
    private let volumes: any VolumeProviding
    private let tagsFolder: URL
    private let home: URL
    private let standardLabels: @MainActor () -> [String]
    /// Lists and the tag file are read here, one read at a time.
    private let queue = DispatchQueue(label: "com.ferree.explorer.sidebar", qos: .userInitiated)

    private var isStarted = false
    private var volumeToken: VolumeChangeToken?
    private var tagsWatcher: FolderChangeWatcher?
    private var sources: Sources?
    private var seeds = Seeds()
    private var reloadRequested = false
    private var reloadTask: Task<Void, Never>?
    /// Raised by `stop()`, so a read that was under way then is thrown away.
    private var epoch = 0
    /// How many reads have completed; tests use it to see whether something led to a read.
    private(set) var reloadCount = 0

    /// Creates a store.
    ///
    /// - Parameters:
    ///   - lists: Finder's lists (`FinderSidebarLists()` in the app).
    ///   - volumes: the mounted volumes (a started `VolumeMonitor` in the app).
    ///   - tagsFolder: the folder holding Finder's tag list file.
    ///   - home: the user's home folder, to recognise it among the entries.
    ///   - standardLabels: the system's names for the seven colour labels, indexed by label number; used
    ///     when the tag file cannot be read.
    public init(lists: any SidebarListSource,
                volumes: any VolumeProviding,
                tagsFolder: URL = SidebarTags.finderFolder,
                home: URL = FileManager.default.homeDirectoryForCurrentUser,
                standardLabels: @escaping @MainActor () -> [String] = { NSWorkspace.shared.fileLabels }) {
        self.lists = lists
        self.volumes = volumes
        self.tagsFolder = tagsFolder
        self.home = home
        self.standardLabels = standardLabels
    }

    isolated deinit {
        if isStarted {
            lists.setChangeHandler(nil)
        }
        if let volumeToken {
            volumes.removeChangeHandler(volumeToken)
        }
        tagsWatcher?.cancel()
    }

    /// Starts observing the lists, the volumes and the tag file, and reads everything for the first time.
    public func start() {
        guard !isStarted else { return }
        isStarted = true
        // The list observer may call back on any thread; the work it asks for happens on the main actor.
        lists.setChangeHandler { [weak self] in
            Task { @MainActor in
                self?.observedChange()
            }
        }
        volumeToken = volumes.addChangeHandler { [weak self] _ in
            self?.volumesChanged()
        }
        let startedIn = epoch
        Task { [weak self] in
            // Watch the tag file first, then read: a change of the file can then never fall between the two.
            await self?.startWatchingTags()
            guard let self, self.isStarted, self.epoch == startedIn else { return }
            self.requestReload()
        }
    }

    /// Stops observing. `onChange` is not called after this returns, until `start()` or `reload()`.
    public func stop() {
        guard isStarted else { return }
        isStarted = false
        lists.setChangeHandler(nil)
        if let volumeToken {
            volumes.removeChangeHandler(volumeToken)
        }
        volumeToken = nil
        tagsWatcher?.cancel()
        tagsWatcher = nil
        epoch += 1
        // A read that was asked for while another was under way is dropped too: it would otherwise run in
        // the new epoch and report.
        reloadRequested = false
    }

    /// Reads everything now and returns the snapshot once it is current.
    @discardableResult
    public func reload() async -> SidebarSnapshot {
        requestReload()
        await reloadTask?.value
        return snapshot
    }

    /// The UI calls this when Explorer becomes the active app: if a list's seed has changed since the
    /// last read (a change whose notification was missed, as Finder guards against in the same way), the
    /// sidebar is read again. Also takes up watching the tag file if that was not possible before (Full
    /// Disk Access may have been granted in the meantime).
    public func applicationDidBecomeActive() {
        Task {
            await reloadIfListsChanged()
        }
    }

    /// The work of `applicationDidBecomeActive()`, awaitable. Returns whether a read was needed.
    @discardableResult
    public func reloadIfListsChanged() async -> Bool {
        let lists = self.lists
        let current = await queue.perform {
            Seeds(favorites: lists.seed(of: .favorites), locations: lists.seed(of: .locations))
        }
        var needsReload = current != seeds || !hasLoaded
        // A cloud service's folder that came or went since the last read (it is in no list).
        let home = self.home
        let cloud = await queue.perform { CloudStorageFolders.read(home: home) }
        if cloud != (sources?.cloud ?? []) { needsReload = true }
        if isStarted && tagsWatcher == nil, await startWatchingTags() {
            needsReload = true
        }
        guard needsReload else { return false }
        await reload()
        return true
    }

    /// Starts watching the tag file if that is not being done yet. The folder is opened off the main
    /// thread. Returns whether the file is being watched now; it is not when the folder cannot be opened.
    @discardableResult
    private func startWatchingTags() async -> Bool {
        guard isStarted, tagsWatcher == nil else { return tagsWatcher != nil }
        let folder = tagsFolder
        let made = await queue.perform { [weak self] in
            FolderChangeWatcher(folder: folder, fileName: SidebarTags.fileName) { [weak self] in
                Task { @MainActor in
                    self?.observedChange()
                }
            }
        }
        // While the folder was being opened the store may have been stopped, or watching may have begun.
        guard isStarted, tagsWatcher == nil else {
            made?.cancel()
            return tagsWatcher != nil
        }
        tagsWatcher = made
        return made != nil
    }

    /// An observer reported a change. One that was already on its way when `stop()` was called is dropped.
    private func observedChange() {
        guard isStarted else { return }
        requestReload()
    }

    /// A volume came or went: show that at once from what is already known, then read the lists again,
    /// because which of their volume entries resolve depends on what is mounted.
    private func volumesChanged() {
        guard isStarted else { return }
        rebuild()
        requestReload()
    }

    private func requestReload() {
        reloadRequested = true
        guard reloadTask == nil else { return }
        reloadTask = Task { [weak self] in
            await self?.runReloads()
        }
    }

    /// Reads until no further request came in while reading: a burst of change notifications costs one
    /// extra read, not one each.
    private func runReloads() async {
        while reloadRequested {
            reloadRequested = false
            let startedIn = epoch
            let lists = self.lists
            let folder = tagsFolder
            let labels = standardLabels()
            let home = self.home
            let read = await queue.perform {
                Sources(favorites: lists.read(.favorites), locations: lists.read(.locations),
                        tags: SidebarTags.load(folder: folder, labels: labels), cloud: CloudStorageFolders.read(home: home))
            }
            reloadCount += 1
            guard startedIn == epoch else { continue }
            sources = read
            seeds = Seeds(favorites: read.favorites?.seed, locations: read.locations?.seed)
            rebuild()
        }
        reloadTask = nil
    }

    /// Builds the snapshot from the last read and the current volumes, and reports it if it is new.
    private func rebuild() {
        guard let sources else { return }
        let next = SidebarBuilder.snapshot(favorites: sources.favorites, locations: sources.locations,
                                           volumes: volumes.volumes, tags: sources.tags, home: home, cloud: sources.cloud)
        let isFirst = !hasLoaded
        hasLoaded = true
        guard isFirst || next != snapshot else { return }
        snapshot = next
        onChange?(next)
    }
}
