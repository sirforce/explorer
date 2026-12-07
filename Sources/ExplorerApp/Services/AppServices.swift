import AppKit
import UniformTypeIdentifiers
import ExplorerCore
import ExplorerSearch
import ExplorerSystem
import Quartz

/// Everything the app does that reaches outside its own views goes through here: sounds, the clipboard,
/// opening things in other apps, putting a window or a dialog on screen, stored settings.
///
/// Why one gateway: tests run on a Mac while someone is working on it. With `AppServices.silent` nothing a
/// test does can make a sound, replace the clipboard, launch an app, show a window or a dialog, or write
/// settings. `scripts/check-sources.sh` fails the build if UI code calls those system APIs anywhere but in
/// this folder.
public struct AppServices {
    public var feedback: any UserFeedback
    /// The clipboard: the general pasteboard in the app, a private one in tests.
    public var pasteboard: NSPasteboard
    public var workspace: any WorkspaceOpening
    /// Get Info: Explorer's own window for each item (`InfoWindows`); a recorder in tests.
    public var info: any InfoShowing
    public var windows: any WindowPresenting
    /// Where Explorer keeps its own small settings: its user defaults in the app, memory in tests.
    public var store: any KeyValueStoring
    /// False in tests: no toolbar, split-view, table-column or window-frame state is saved or restored.
    public var savesInterfaceState: Bool
    /// Browsing settings (view, bars, text sizes), saved in `store`.
    public var settings: SettingsStore
    /// Live items for a place.
    public var sources: any ItemSourceProviding
    public var icons: any IconProviding
    public var places: any PlacesProviding
    public var tagColors: any TagColorProviding
    /// The system's Quick Look panel (a recorder in tests).
    public var quickLookPanel: any QuickLookPanelPresenting
    /// Makes the parts of a browser window.
    public var components: any BrowserComponentFactory
    /// Changes to files (rename, new folder), with the app's one undo list for them.
    public var operations: FileOperations
    /// Who the AirDrop page says AirDrop is used as: the user's name and picture in the app, a made-up
    /// person in tests.
    public var account: () -> AirDropViewController.Account = { .current() }
    /// The view options Finder keeps for one folder of its own (read from the folder's hidden settings
    /// file, off the main thread), or nil when it keeps none. Tests answer from memory.
    public var folderViewSettings: @Sendable (URL) async -> FolderViewSettings? = { await FolderViewSettingsReader.shared.settings(for: $0) }
    /// Open dialogs waiting in other apps, and handing a file to one. The real one does nothing outside the
    /// installed app; tests put a stand-in here.
    public var openDialogs: any OpenDialogHandingOff = SystemOpenDialogs()
    /// Connect to Server: mounts a server with macOS's own sign-in (`NetFSServerMounter`). Tests put a
    /// stand-in here: nothing they do reaches a server.
    public var servers: any ServerMounting = NetFSServerMounter()
    /// The computers sharing files on the local network, for the Network page. Nothing unless the running
    /// app says otherwise (`live`): a test never looks at a network, and never makes macOS ask whether it may.
    public var network: any NetworkBrowsing = NoNetwork()
    /// Who may discover this Mac with AirDrop, changed through Explorer's shortcut. Tests put a stand-in
    /// here: nothing they do changes AirDrop or runs a shortcut.
    public var airDropReceiving: any AirDropReceivingSetting = ShortcutAirDropReceiving()
    /// Whether Explorer is the Mac's file viewer, and switching it. Nothing to tell and nothing changed unless
    /// the running app says otherwise (`live`): a test never changes the Mac's file viewer.
    public var fileViewer: any FileViewerSetting = NoFileViewerSetting()
    /// Looking for a newer Explorer and installing it; nil where there is nothing to look for (tests, and a
    /// copy built without a list of releases).
    public var updates: (any AppUpdating)?
    /// Where the items Explorer moved to the Trash came from, for Put Back. The app's is a file of its own
    /// (`live()`); tests give one in a scratch folder, or none.
    public var trashJournal: TrashJournal?
    /// Where Save puts a search: Saved Searches in the Library folder, where Finder puts its smart folders.
    /// Nil in tests unless a test gives a scratch folder.
    public var savedSearchesFolder: URL?
    /// The user's Trash folders (their own, every other disk's, iCloud Drive's), for Empty Trash. None in
    /// tests unless a test gives scratch folders: a test never empties a real Trash.
    public var trashFolders: @Sendable () async -> [URL] = { [] }
    /// Finder's Favorites list, for adding, removing and moving favourites (`SidebarFavorites`). Nil where
    /// the list cannot be changed: in tests, unless one gives a stand-in. The real list is never changed
    /// by a test.
    public var sidebarFavorites: (any SidebarFavoritesEditing)?
    /// What is found out about items before they go to the Trash (locked, on a disk with no Trash or one
    /// that cannot be written, in iCloud Drive). The app's reads the disk and asks Foundation (`live()`);
    /// tests read locks only, in their scratch folders, unless one puts its own answers here.
    public var trashProbe: TrashPlan.Probe = .locksOnly
    /// Every Spotlight attribute the system has a name for, for the "Other…" list of the search rows. None
    /// in tests unless a test gives its own.
    public var searchAttributes: @Sendable () async -> [SearchAttribute] = { [] }
    /// Finder's "Show item info" line for an item of icon view (how many items a folder holds, a picture's
    /// size in pixels), read off the main thread. The app reads the disk (`ItemInfo`); tests know nothing
    /// unless one gives its own answers.
    public var itemInfo: @Sendable (FileItem) async -> String? = { _ in nil }
    /// Finder's settings as they are now, for View Options' Restore to Defaults (the settings changed in
    /// Explorer follow Finder's again). The app reads Finder's preferences; tests have none unless one
    /// gives its own.
    public var finderPreferences: () -> FinderPreferences? = { nil }
    /// Search by meaning (an experiment, 2026-11-26): the sidebar's Semantic Search row and its page are
    /// there only where this is set. The app indexes a few of the user's folders with Apple's own model
    /// (`LiveSemanticSearch`); tests have none unless one gives a stand-in, so nothing of the user's is read.
    public var semanticSearch: (any SemanticSearching)?
    /// The record of every change to where items are, and the proposals of where items belong (the Filing
    /// page); nil where there is none (most tests).
    public var filing: FilingRecords?
    /// The name of the application that opens an item, for Group By Application. The app asks the system,
    /// once per kind of file (`ApplicationNames`); tests know none unless one gives its own answers.
    public var applicationName: @Sendable (FileItem) -> String? = { _ in nil }
    /// Where an item is among the disks, for Group By Volume. The app asks the system, once per disk
    /// (`VolumePlaces`); tests know none unless one gives its own answers.
    public var volumePlace: @Sendable (FileItem) -> VolumePlace? = { _ in nil }
    /// The modifier keys held right now, whichever window or menu has the keyboard. The app asks the
    /// system; tests have none (they say what is held themselves, and must not depend on what is held on
    /// the Mac they run on) unless one gives its own answer.
    public var heldModifiers: (() -> NSEvent.ModifierFlags)?
    /// Puts up a pointer while a drag is over a place of the window (the no-entry pointer over a row that
    /// cannot take what is dragged, as Finder shows it). The app sets the system's pointer; tests have none
    /// (a test must never change the pointer on the Mac it runs on) unless one records them.
    public var dragPointer: ((NSCursor) -> Void)?

    public init(feedback: any UserFeedback, pasteboard: NSPasteboard, workspace: any WorkspaceOpening,
                info: any InfoShowing, windows: any WindowPresenting, store: any KeyValueStoring, savesInterfaceState: Bool,
                settings: SettingsStore, sources: any ItemSourceProviding, icons: any IconProviding,
                places: any PlacesProviding, tagColors: any TagColorProviding,
                quickLookPanel: any QuickLookPanelPresenting, components: any BrowserComponentFactory,
                operations: FileOperations = FileOperations()) {
        self.feedback = feedback
        self.pasteboard = pasteboard
        self.workspace = workspace
        self.info = info
        self.windows = windows
        self.store = store
        self.savesInterfaceState = savesInterfaceState
        self.settings = settings
        self.sources = sources
        self.icons = icons
        self.places = places
        self.tagColors = tagColors
        self.quickLookPanel = quickLookPanel
        self.components = components
        self.operations = operations
    }

    /// What the running app uses: Finder's sidebar, settings that start from (and follow) Finder's, real
    /// folder listings, Spotlight for Recents, Shared, tags and typed searches, icons and thumbnails, the
    /// column and list views, the preview and Quick Look.
    public static func live() -> AppServices {
        // One volume monitor and one sidebar store for the whole app, started in this order.
        let volumes = VolumeMonitor()
        volumes.start()
        let finderLists = FinderSidebarLists()
        let sidebar = SidebarModel(store: SidebarStore(lists: finderLists, volumes: volumes))
        sidebar.start()
        // Finder's settings are read here once, before the first window; a handful of preference reads.
        let finder = FinderPreferences.load()
        let settings = SettingsStore(store: UserDefaults.standard, seed: BrowserSettings(finder: finder))
        settings.update { $0.follow(finder) }
        let tagColors = FinderTagColors(content: sidebar)
        // Counts only, for the log: what Finder's lists gave at this launch.
        LaunchFacts.recordSidebar(sidebar, volumes: { [weak volumes] in volumes?.volumes.count ?? 0 }, keeper: tagColors)
        var services = AppServices(feedback: SystemFeedback(), pasteboard: .general, workspace: SystemWorkspace(),
                                   info: InfoWindows(), windows: ScreenWindowPresenter(), store: UserDefaults.standard, savesInterfaceState: true,
                                   settings: settings, sources: LiveSources(volumes: volumes, tagColors: tagColors, settings: settings),
                                   icons: SystemIcons(), places: SidebarPlaces(content: sidebar),
                                   tagColors: tagColors, quickLookPanel: SystemQuickLookPanel(),
                                   components: LiveComponents(sidebarContent: sidebar, volumes: volumes),
                                   // Move to Trash goes through Finder, so that Finder notes where things were.
                                   operations: FileOperations(userTrash: { FinderTrash.trash($0) }))
        services.useTrashJournal(TrashJournal(file: SessionStore.defaultFile.deletingLastPathComponent()
            .appendingPathComponent("TrashJournal.json")))
        // The record of changes and the proposals, beside the session: appended, never rewritten.
        let records = SessionStore.defaultFile.deletingLastPathComponent()
        // Asking a model where loose files go: every run kept whole in "Filing Runs", the keys in the Keychain.
        // Credit can be bought where this copy was built with a credit service's address.
        var asking = FilingAsking(home: FileManager.default.homeDirectoryForCurrentUser, reading: FilingReading.live,
                                  runs: FilingRunStore(folder: records.appendingPathComponent("Filing Runs", isDirectory: true)),
                                  setup: .live,
                                  credit: ExplorerInfo.creditService.map { FilingCreditDesk.live(client: FilingCreditClient(service: $0), setup: FilingSetup.live) },
                                  model: { $0.asker() })
        // What the asking costs is written down run by run; the month's limit for every run is one of its
        // settings.
        asking.money = .live(file: records.appendingPathComponent("Filing Spend.jsonl"))
        services.useFiling(FilingRecords(changes: ChangeLog(file: records.appendingPathComponent("Changes.jsonl")),
                                         proposals: ProposalStore(file: records.appendingPathComponent("Proposals.jsonl")),
                                         trashFolders: { TrashFolders.all() }, asking: asking))
        services.savedSearchesFolder = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask).first?
            .appendingPathComponent("Saved Searches", isDirectory: true)
        services.network = BonjourNetworkBrowser()
        services.fileViewer = SystemFileViewerSetting(bundleIdentifier: ExplorerInfo.bundleIdentifier,
                                                      backups: SessionStore.defaultFile.deletingLastPathComponent()
                                                          .appendingPathComponent("Backups", isDirectory: true))
        services.heldModifiers = { NSEvent.modifierFlags }
        services.dragPointer = { $0.set() }
        services.updates = SparkleUpdates()
        services.trashFolders = { await Task.detached { TrashFolders.all() }.value }
        services.trashProbe = .system
        services.sidebarFavorites = finderLists
        services.searchAttributes = { await SearchAttributeCache.shared.all() }
        services.applicationName = { ApplicationNames.shared.name(for: $0) }
        services.volumePlace = { VolumePlaces.shared.place(for: $0) }
        services.finderPreferences = { FinderPreferences.load() }
        services.itemInfo = { item in await Task.detached(priority: .utility) { ItemInfo.text(for: item) }.value }
        // The folders the search by meaning reads: the ones chosen in Settings, or the usual places for
        // documents.
        let support = SessionStore.defaultFile.deletingLastPathComponent()
        services.semanticSearch = LiveSemanticSearch(
            folders: SemanticSearchFolders.current(in: UserDefaults.standard),
            store: support.appendingPathComponent("SemanticIndex", isDirectory: true),
            // An open model trained for search, converted for Core ML, kept here: fetched once, the first
            // time it is needed, when none is here; Apple's general model (which finds far less) when it
            // could not be fetched.
            models: support.appendingPathComponent("SemanticModels", isDirectory: true),
            download: SemanticModelDownload.standard,
            // Pictures and videos by what they show, with a second model kept beside the first: fetched when
            // that was chosen in Settings, or by itself when the disk has room to spare.
            pictures: SemanticSearchPictures.chosen(in: UserDefaults.standard),
            pictureDownload: SemanticModelDownload.pictures,
            // Songs and recordings: transcribed by themselves unless that was switched off in Settings.
            transcribesSound: SemanticSearchSound.chosen(in: UserDefaults.standard))
        return services
    }

    /// Keeps a journal of where the items moved to the Trash came from.
    /// Writes every change the file operations make into the record of changes, as Explorer, and keeps the
    /// records for the Filing page.
    public mutating func useFiling(_ records: FilingRecords) {
        filing = records
        let log = records.changes
        let proposals = records.proposals
        operations.onChanged = { [weak operations] changes in
            // The time is taken now, so the record keeps the order the changes were made in.
            let time = Date()
            // Under way until it is written (`FileOperations.Hold`): quitting waits for the record of a change
            // as it waits for the change. (Written a moment after the change, it was lost when Explorer quit in
            // that moment.)
            let written = operations?.hold()
            Task { @MainActor in
                await log.append(changes, by: "explorer", at: time)
                written?.release()
            }
            // An undo or a redo of a filing (or of a Put Back) takes back, or makes again, what was decided in it
            // about suggestions, wherever it was asked for (Edit > Undo, its keys, the Filing page's Undo).
            var replays: [(run: String, undo: Bool)] = []
            for change in changes {
                guard let run = change.undoes, let cause = change.cause, !replays.contains(where: { $0.run == run }) else { continue }
                replays.append((run, cause == .undo))
            }
            guard !replays.isEmpty else { return }
            let replayed = operations?.hold()
            Task { @MainActor in
                defer { replayed?.release() }
                var changed = false
                var reopened: [String] = []
                for replay in replays {
                    if replay.undo {
                        // (Undone, also when no suggestion waits again: the undo of a Put Back takes its own
                        // suggestion away, and the page has to hear of that too.)
                        if let again = await proposals.undo(run: replay.run) {
                            reopened += again
                            changed = true
                        }
                    } else {
                        changed = await proposals.redo(run: replay.run) || changed
                    }
                }
                // The suggestions an undo brought back are named, so that the Filing page shows them again.
                guard changed else { return }
                NotificationCenter.default.post(name: FilingAutopilot.proposalsChanged, object: proposals,
                                                userInfo: reopened.isEmpty ? nil : [FilingAutopilot.reopenedKey: reopened])
            }
        }
    }

    public mutating func useTrashJournal(_ journal: TrashJournal) {
        trashJournal = journal
        operations.onTrashed = { [weak operations] moves in
            let noted = operations?.hold()
            Task { @MainActor in
                await journal.note(moves)
                noted?.release()
            }
        }
    }
}

// MARK: Item info

/// Finder's "Show item info" line under an icon's name: how many items a folder holds, a picture's size in
/// pixels. Reads the disk: call it off the main thread.
public nonisolated enum ItemInfo {
    public static func text(for item: FileItem) -> String? {
        if item.isFolder {
            guard let inside = try? FileManager.default.contentsOfDirectory(at: item.url, includingPropertiesForKeys: nil,
                                                                             options: [.skipsHiddenFiles]) else { return nil }
            return words(forItems: inside.count)
        }
        guard item.contentType?.conforms(to: .image) == true, let source = CGImageSourceCreateWithURL(item.url as CFURL, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int, let height = properties[kCGImagePropertyPixelHeight] as? Int else {
            return nil
        }
        return words(forWidth: width, height: height)
    }

    public static func words(forItems count: Int) -> String {
        count == 1 ? "1 item" : "\(count.formatted(.number)) items"
    }

    public static func words(forWidth width: Int, height: Int) -> String {
        "\(width.formatted(.number)) × \(height.formatted(.number))"
    }
}

// MARK: Applications by name

/// The application that opens each kind of file, by its name as Finder shows it. The system is asked once
/// per kind (a content type, or a file extension where there is no type) and the answer kept: a grouped
/// view asks for every item it lists.
public nonisolated final class ApplicationNames: @unchecked Sendable {
    public static let shared = ApplicationNames()
    private let lock = NSLock()
    private var names: [String: String] = [:]
    private var unknown: Set<String> = []

    public init() {}

    /// Nil for a folder and an application (nothing opens them), and where the system knows no application.
    public func name(for item: FileItem) -> String? {
        guard !item.isDirectory else { return nil }
        let key = item.contentType?.identifier ?? "." + item.url.pathExtension.lowercased()
        lock.lock()
        let known = names[key]
        let isUnknown = unknown.contains(key)
        lock.unlock()
        if let known { return known }
        if isUnknown { return nil }
        let application = item.contentType.flatMap { NSWorkspace.shared.urlForApplication(toOpen: $0) }
            ?? NSWorkspace.shared.urlForApplication(toOpen: item.url)
        let name = application.map { FileNames.shown(FileManager.default.displayName(atPath: $0.path)) }
            .map { $0.hasSuffix(".app") ? String($0.dropLast(4)) : $0 }
        lock.lock()
        if let name { names[key] = name } else { unknown.insert(key) }
        lock.unlock()
        return name
    }
}

/// Where items are among the disks, for Group By Volume: a disk itself by its kind (the startup disk, one
/// of this Mac's, one that can be taken out, one on another computer), anything else by the name of the
/// disk it is on. The system is asked once per disk for its name and the answer kept: a grouped view asks
/// for every item it lists.
public nonisolated final class VolumePlaces: @unchecked Sendable {
    public static let shared = VolumePlaces()
    private let lock = NSLock()
    /// The names of disks, by the identifier a listed item carries for its disk.
    private var names: [String: String] = [:]

    public init() {}

    private static let keys: Set<URLResourceKey> = [.volumeURLKey, .volumeLocalizedNameKey, .volumeIsLocalKey, .volumeIsRemovableKey,
                                                    .volumeIsEjectableKey, .volumeIsRootFileSystemKey]

    /// Nil where the system says nothing about the item's disk (an item that is gone).
    public func place(for item: FileItem) -> VolumePlace? {
        if let volume = item.identity?.volume, !item.isDirectory {
            lock.lock()
            let known = names[volume]
            lock.unlock()
            if let known { return .on(known) }
        }
        var fresh = item.url
        fresh.removeAllCachedResourceValues()
        guard let values = try? fresh.resourceValues(forKeys: Self.keys) else { return nil }
        // A disk itself: what kind of disk it is.
        if let root = values.volume, root.standardizedFileURL.path == item.url.standardizedFileURL.path {
            return Self.kind(isStartup: values.volumeIsRootFileSystem ?? false, isLocal: values.volumeIsLocal ?? true,
                             canBeTakenOut: (values.volumeIsRemovable ?? false) || (values.volumeIsEjectable ?? false))
        }
        guard let name = values.volumeLocalizedName, !name.isEmpty else { return nil }
        if let volume = item.identity?.volume {
            lock.lock()
            names[volume] = name
            lock.unlock()
        }
        return .on(name)
    }

    /// The kind of a disk, from what the system says of it.
    public static func kind(isStartup: Bool, isLocal: Bool, canBeTakenOut: Bool) -> VolumePlace {
        if isStartup { return .startup }
        if !isLocal { return .remote }
        return canBeTakenOut ? .removable : .local
    }
}

// MARK: Sounds

public protocol UserFeedback {
    /// The system alert sound, for a key that cannot do anything.
    func errorSound()
}

public struct SystemFeedback: UserFeedback {
    public init() {}
    public func errorSound() { NSSound.beep() }
}

// MARK: Other apps

public protocol WorkspaceOpening {
    /// Opens files with their default apps (or `application`, when given).
    func open(_ urls: [URL], withApplicationAt application: URL?)
    /// File > Print: each file is opened by its own app, which is told to print it (the app shows its
    /// Print dialog), as Finder's Print does.
    func printFiles(_ urls: [URL])
    /// Hands files to AirDrop: the system's own AirDrop window comes up with the people nearby. Returns
    /// false when AirDrop cannot take them (it is switched off, or there is nothing to send).
    @discardableResult
    func sendWithAirDrop(_ urls: [URL]) -> Bool
    /// Opens the system's Markup editor for a picture or a PDF, over `window`. What is drawn there is
    /// saved into the file when the editor is done. Returns false when the editor cannot take the file.
    @discardableResult
    func markUp(_ url: URL, over window: NSWindow?) -> Bool
    /// Opens the system's own window for an item shared through iCloud: who it is shared with, what they
    /// may do, the link, and Stop Sharing. Returns false when the system has no such window for the item.
    @discardableResult
    func manageSharing(of url: URL) -> Bool
    /// Opens System Settings where the actions under a preview (Finder's Quick Actions) are chosen: where
    /// Finder's own "Customize…" leads.
    func openQuickActionSettings()
    /// Starts fetching a file that is only in iCloud.
    func startDownloading(_ url: URL)
    /// Remove Download: the file stays in iCloud and its copy on this Mac is let go. False when refused.
    func removeDownload(_ url: URL) async -> Bool
    /// Waits until a file that is being fetched from iCloud is on this Mac. False when it is not there
    /// after two minutes (or cannot be asked about).
    func whenDownloaded(_ url: URL) async -> Bool
    /// Makes `application` the app that opens this one file from now on (Finder's Always Open With).
    /// False when the system refused.
    func setDefaultApplication(_ application: URL, toOpen file: URL) async -> Bool
    /// Makes `application` the app that opens every file of a kind from now on (Get Info's "Change All…").
    /// False when the system refused.
    func setDefaultApplication(_ application: URL, toOpenFilesOfType type: UTType) async -> Bool
}

public struct SystemWorkspace: WorkspaceOpening {
    public init() {}

    public func open(_ urls: [URL], withApplicationAt application: URL?) {
        let configuration = NSWorkspace.OpenConfiguration()
        if let application {
            NSWorkspace.shared.open(urls, withApplicationAt: application, configuration: configuration)
        } else {
            for url in urls { NSWorkspace.shared.open(url, configuration: configuration) }
        }
    }

    public func printFiles(_ urls: [URL]) {
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.isForPrinting = true
        for url in urls { NSWorkspace.shared.open(url, configuration: configuration) }
    }

    public func sendWithAirDrop(_ urls: [URL]) -> Bool {
        guard !urls.isEmpty, let service = NSSharingService(named: .sendViaAirDrop) else { return false }
        let items = urls.map { $0 as NSURL }
        guard service.canPerform(withItems: items) else { return false }
        service.perform(withItems: items)
        return true
    }

    public func markUp(_ url: URL, over window: NSWindow?) -> Bool {
        MarkupSession.begin(url, over: window)
    }

    public func manageSharing(of url: URL) -> Bool {
        guard let service = NSSharingService(named: .cloudSharing) else { return false }
        let items = [url as NSURL]
        guard service.canPerform(withItems: items) else { return false }
        service.perform(withItems: items)
        return true
    }

    public func openQuickActionSettings() {
        // (The address Finder's own "Customize…" opens, read from Finder.)
        guard let url = URL(string: "x-apple.systempreferences:com.apple.ExtensionsPreferences?extensionPointIdentifier=com.apple.finder-quick-actions") else { return }
        NSWorkspace.shared.open(url)
    }

    public func startDownloading(_ url: URL) {
        Task.detached { try? FileManager.default.startDownloadingUbiquitousItem(at: url) }
    }

    public func removeDownload(_ url: URL) async -> Bool {
        await Task.detached {
            do {
                try FileManager.default.evictUbiquitousItem(at: url)
                return true
            } catch {
                return false
            }
        }.value
    }

    public func whenDownloaded(_ url: URL) async -> Bool {
        await Task.detached {
            for _ in 0..<400 {
                var fresh = url
                fresh.removeAllCachedResourceValues()
                guard let values = try? fresh.resourceValues(forKeys: [.ubiquitousItemDownloadingStatusKey, .isUbiquitousItemKey]) else { return false }
                // A file that is not in iCloud at all is on this Mac.
                if values.isUbiquitousItem != true || values.ubiquitousItemDownloadingStatus == .current { return true }
                try? await Task.sleep(for: .milliseconds(300))
            }
            return false
        }.value
    }

    public func setDefaultApplication(_ application: URL, toOpen file: URL) async -> Bool {
        do {
            try await NSWorkspace.shared.setDefaultApplication(at: application, toOpenFileAt: file)
            return true
        } catch {
            Log.app.error("always open with: refused (\((error as NSError).code, privacy: .public))")
            return false
        }
    }

    public func setDefaultApplication(_ application: URL, toOpenFilesOfType type: UTType) async -> Bool {
        do {
            try await NSWorkspace.shared.setDefaultApplication(at: application, toOpen: type)
            return true
        } catch {
            Log.app.error("change all: refused (\((error as NSError).code, privacy: .public))")
            return false
        }
    }
}

// MARK: Windows and dialogs

public protocol WindowPresenting {
    /// Puts one of the app's windows on screen and gives it the keyboard.
    func show(_ window: NSWindow)
    /// Adds `window` as a tab of `existing` and brings it forward.
    func addTab(_ window: NSWindow, to existing: NSWindow)
    /// Makes `window` the selected tab of its group, without bringing anything forward (restoring a session).
    func selectTab(_ window: NSWindow)
    /// Asks a question: as a sheet on `window` when one is given, else in a dialog of its own. Returns the
    /// button pressed.
    func ask(_ alert: NSAlert, in window: NSWindow?) async -> NSApplication.ModalResponse
    /// Brings Explorer to the front (after it sent the user to another app and has something to say).
    func activateApp()
    /// Opens a menu at a point of a view (the "More…" under a preview).
    func popUp(_ menu: NSMenu, at point: NSPoint, in view: NSView)
    /// Open With > Other…: an Open panel on the Applications folder, as a sheet on `window`, with Finder's
    /// "Always Open With" box. The app chosen and whether the box was ticked; nil when cancelled.
    func chooseApplication(message: String, alwaysTicked: Bool, in window: NSWindow?) async -> (app: URL, always: Bool)?
    /// An Open panel for one item of any kind (a file or a folder), as a sheet on `window`, with `message`
    /// over it (Fix Alias…: "Select the item you want alias … to open."). Nil when cancelled.
    func chooseItem(message: String, in window: NSWindow?) async -> URL?
    /// An Open panel for one or more folders, as a sheet on `window` (the scope bar's "Other…": the places
    /// a search looks in). Empty when cancelled.
    func chooseFolders(message: String, in window: NSWindow?) async -> [URL]
    /// The part of each screen that windows may use, the main screen first. Empty where there are no
    /// screens to speak of (tests): windows then keep the frames they are given.
    var screenFrames: [CGRect] { get }
    /// The ordinary windows on screen, every app's, front to back (`WindowStackKeeper`).
    var windowStack: [StackedWindow] { get }
    /// Puts one of Explorer's windows just behind another window, of any app, by its number.
    func order(_ window: NSWindow, below other: Int)
    /// Puts one of Explorer's windows behind every other window.
    func orderBack(_ window: NSWindow)
    /// Makes another app the active one (the app whose window stood right behind an Explorer window that
    /// was closed). False when the system would not.
    @discardableResult
    func activate(processIdentifier: pid_t) -> Bool
}

extension WindowPresenting {
    public var screenFrames: [CGRect] { [] }
    public var windowStack: [StackedWindow] { [] }
    public func order(_ window: NSWindow, below other: Int) { window.order(.below, relativeTo: other) }
    public func orderBack(_ window: NSWindow) { window.orderBack(nil) }
    /// Nothing outside the live presenter activates another app.
    @discardableResult
    public func activate(processIdentifier: pid_t) -> Bool { false }
}

/// One ordinary window on screen, of any app: its number (the window server's, which is an NSWindow's
/// `windowNumber`) and whether it is one of Explorer's.
public struct StackedWindow: Equatable, Sendable {
    public var number: Int
    public var isExplorer: Bool
    /// The process the window belongs to (0 when not known).
    public var owner: pid_t

    public init(number: Int, isExplorer: Bool, owner: pid_t = 0) {
        self.number = number
        self.isExplorer = isExplorer
        self.owner = owner
    }

    /// The window server's list, front to back: ordinary windows only (layer 0; not the menu bar, the
    /// Dock, panels floating above). Numbers and owners only: no titles are read.
    public static func onScreen() -> [StackedWindow] {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else { return [] }
        let me = Int(ProcessInfo.processInfo.processIdentifier)
        return list.compactMap { info in
            guard (info[kCGWindowLayer as String] as? Int) == 0, let number = info[kCGWindowNumber as String] as? Int,
                  let owner = info[kCGWindowOwnerPID as String] as? Int else { return nil }
            return StackedWindow(number: number, isExplorer: owner == me, owner: pid_t(owner))
        }
    }
}

public struct ScreenWindowPresenter: WindowPresenting {
    public init() {}

    public var windowStack: [StackedWindow] { StackedWindow.onScreen() }

    @discardableResult
    public func activate(processIdentifier: pid_t) -> Bool {
        guard let app = NSRunningApplication(processIdentifier: processIdentifier) else { return false }
        return app.activate(from: .current, options: [])
    }

    public func show(_ window: NSWindow) { window.makeKeyAndOrderFront(nil) }

    public func addTab(_ window: NSWindow, to existing: NSWindow) {
        existing.addTabbedWindow(window, ordered: .above)
        window.makeKeyAndOrderFront(nil)
    }

    public func selectTab(_ window: NSWindow) {
        window.tabGroup?.selectedWindow = window
    }

    public func ask(_ alert: NSAlert, in window: NSWindow?) async -> NSApplication.ModalResponse {
        if let window {
            return await alert.beginSheetModal(for: window)
        }
        return alert.runModal()
    }

    public func activateApp() {
        NSApp.activate()
    }

    public func popUp(_ menu: NSMenu, at point: NSPoint, in view: NSView) {
        menu.popUp(positioning: nil, at: point, in: view)
    }

    public func chooseApplication(message: String, alwaysTicked: Bool, in window: NSWindow?) async -> (app: URL, always: Bool)? {
        let panel = NSOpenPanel()
        panel.message = message
        panel.prompt = "Open"
        panel.directoryURL = URL(fileURLWithPath: "/Applications", isDirectory: true)
        panel.allowedContentTypes = [.application]
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        let box = NSButton(checkboxWithTitle: "Always Open With", target: nil, action: nil)
        box.state = alwaysTicked ? .on : .off
        box.sizeToFit()
        let holder = NSView(frame: NSRect(x: 0, y: 0, width: box.frame.width + 40, height: box.frame.height + 16))
        box.setFrameOrigin(NSPoint(x: 20, y: 8))
        holder.addSubview(box)
        panel.accessoryView = holder
        panel.isAccessoryViewDisclosed = true
        let answer: NSApplication.ModalResponse
        if let window {
            answer = await panel.beginSheetModal(for: window)
        } else {
            answer = panel.runModal()
        }
        guard answer == .OK, let url = panel.url else { return nil }
        return (url, box.state == .on)
    }

    public func chooseItem(message: String, in window: NSWindow?) async -> URL? {
        let panel = NSOpenPanel()
        panel.message = message
        panel.prompt = "Choose"
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.resolvesAliases = false
        let answer: NSApplication.ModalResponse
        if let window {
            answer = await panel.beginSheetModal(for: window)
        } else {
            answer = panel.runModal()
        }
        guard answer == .OK else { return nil }
        return panel.url
    }

    public func chooseFolders(message: String, in window: NSWindow?) async -> [URL] {
        let panel = NSOpenPanel()
        panel.message = message
        panel.prompt = "Choose"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        let answer: NSApplication.ModalResponse
        if let window {
            answer = await panel.beginSheetModal(for: window)
        } else {
            answer = panel.runModal()
        }
        return answer == .OK ? panel.urls : []
    }

    public var screenFrames: [CGRect] { NSScreen.screens.map(\.visibleFrame) }
}

// MARK: Quick Look

/// The real panel. It is created by the system the first time it is asked for, so nothing here touches it
/// until Quick Look is first used.
public final class SystemQuickLookPanel: QuickLookPanelPresenting {
    public init() {}

    private var panel: QLPreviewPanel? { QLPreviewPanel.shared() }

    public var isVisible: Bool {
        QLPreviewPanel.sharedPreviewPanelExists() && (panel?.isVisible ?? false)
    }

    public func show() { panel?.makeKeyAndOrderFront(nil) }

    public func showFullScreen() {
        panel?.makeKeyAndOrderFront(nil)
        _ = panel?.enterFullScreenMode(nil, withOptions: nil)
    }

    public func hide() {
        guard QLPreviewPanel.sharedPreviewPanelExists() else { return }
        panel?.orderOut(nil)
    }

    public func setController(_ controller: (any QLPreviewPanelDataSource & QLPreviewPanelDelegate)?) {
        guard controller != nil || QLPreviewPanel.sharedPreviewPanelExists() else { return }
        panel?.dataSource = controller
        panel?.delegate = controller
    }

    public func reloadData() {
        guard QLPreviewPanel.sharedPreviewPanelExists() else { return }
        panel?.reloadData()
    }

    public var currentIndex: Int {
        get { QLPreviewPanel.sharedPreviewPanelExists() ? (panel?.currentPreviewItemIndex ?? 0) : 0 }
        set {
            guard QLPreviewPanel.sharedPreviewPanelExists() else { return }
            panel?.currentPreviewItemIndex = newValue
        }
    }
}

// MARK: Stored settings

/// A place to keep small values under string keys. The app uses its user defaults; tests keep everything in
/// memory, so nothing is ever written to the user's Preferences folder by a test.
public protocol KeyValueStoring: AnyObject {
    func object(forKey key: String) -> Any?
    func set(_ value: Any?, forKey key: String)
    func removeObject(forKey key: String)
}

extension KeyValueStoring {
    public func dictionary(forKey key: String) -> [String: Any]? { object(forKey: key) as? [String: Any] }
    public func string(forKey key: String) -> String? { object(forKey: key) as? String }
    public func data(forKey key: String) -> Data? { object(forKey: key) as? Data }
    /// False when nothing is stored.
    public func bool(forKey key: String) -> Bool { object(forKey: key) as? Bool ?? false }
}

extension UserDefaults: KeyValueStoring {}
