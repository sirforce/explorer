import Foundation

/// One tag of Finder's sidebar tag list (Finder Settings > Tags).
public struct SidebarTag: Sendable, Equatable {
    /// The tag's name.
    public var name: String
    /// 0 for a tag without a colour, else 1 to 7: Gray, Green, Purple, Blue, Yellow, Red, Orange (the
    /// numbering of `NSWorkspace.fileLabels` and of the legacy file label).
    public var colorIndex: Int
    /// Whether the tag's "show in the sidebar" box is ticked.
    public var isVisible: Bool

    /// A tag.
    public init(name: String, colorIndex: Int, isVisible: Bool = true) {
        self.name = name
        self.colorIndex = colorIndex
        self.isVisible = isVisible
    }
}

/// Reading Finder's sidebar tags.
///
/// No API lists them. Finder keeps them in `com.apple.LSSharedFileList.ProjectsItems.sfl4` next to its other
/// sidebar lists: a keyed archive whose root dictionary has `items`, one dictionary per tag with `Name`,
/// `visibility` and `CustomItemProperties` (`kLSSharedTagFileListItemLabel`: the colour, 1 to 7, absent for
/// none; `kLSSharedTagFileListItemShowing`: present and false when the tag's sidebar box is unticked;
/// `com.apple.LSSharedFileList.ItemIsHidden`). The format is undocumented and was read from the file on
/// macOS 27.0 (2026-11-24), where it marks as showing as many tags as Finder's sidebar shows. So the file
/// is decoded defensively, and anything unexpected falls back to the seven colour tags.
public enum SidebarTags {
    /// The name of Finder's tag list file.
    public static let fileName = "com.apple.LSSharedFileList.ProjectsItems.sfl4"

    /// The folder Finder keeps its sidebar lists in. Reading it needs Full Disk Access, which Explorer
    /// may not have yet; `load` then gives the standard tags.
    public static var finderFolder: URL {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support", isDirectory: true)
        return support.appendingPathComponent("com.apple.sharedfilelist", isDirectory: true)
    }

    /// Why the tag file gave nothing.
    public enum ReadFailure: Error, Sendable, Equatable {
        /// The file or its folder could not be read (missing, or no permission).
        case unreadable
        /// The file is not the archive Explorer knows.
        case malformed
    }

    /// The label numbers of the seven colour tags in the order Finder lists them: Red, Orange, Yellow,
    /// Green, Blue, Purple, Gray. This is the order the favourite tags have by default (their label
    /// numbers read 6, 7, 5, 2, 4, 3, 1), taken to be Finder's standard order.
    static let standardOrder = [6, 7, 5, 2, 4, 3, 1]

    /// Finder's own English names for the label numbers (its `TG_COLOR_1` to `TG_COLOR_7` strings), used
    /// when the system does not supply a name.
    static let standardNames = ["", "Gray", "Green", "Purple", "Blue", "Yellow", "Red", "Orange"]

    /// The seven standard colour tags, in Finder's order, named by `labels`: the system's label names
    /// indexed by label number (`NSWorkspace.shared.fileLabels`).
    public static func standardLabels(from labels: [String]) -> [SidebarTag] {
        standardOrder.map { index in
            let name = labels.indices.contains(index) && !labels[index].isEmpty ? labels[index] : standardNames[index]
            return SidebarTag(name: name, colorIndex: index)
        }
    }

    /// Decodes the contents of the tag list file.
    ///
    /// Only plain property-list classes are allowed in the archive (the ones the real file uses), so a
    /// damaged or hostile file cannot make the decoder create anything else.
    public static func decode(_ data: Data) throws(ReadFailure) -> [SidebarTag] {
        let allowed: [AnyClass] = [NSDictionary.self, NSArray.self, NSString.self, NSData.self, NSNumber.self,
                                   NSDate.self, NSUUID.self]
        let root: Any?
        do {
            root = try NSKeyedUnarchiver.unarchivedObject(ofClasses: allowed, from: data)
        } catch {
            throw .malformed
        }
        guard let dictionary = root as? [String: Any], let items = dictionary["items"] as? [Any] else {
            throw .malformed
        }
        var tags: [SidebarTag] = []
        var seen = Set<String>()
        for case let item as [String: Any] in items {
            guard let name = item["Name"] as? String, !name.isEmpty, seen.insert(name).inserted else { continue }
            let properties = item["CustomItemProperties"] as? [String: Any] ?? [:]
            let label = PreferenceValue.int(properties["kLSSharedTagFileListItemLabel"]) ?? 0
            let isShowing = PreferenceValue.bool(properties["kLSSharedTagFileListItemShowing"]) ?? true
            let isHidden = PreferenceValue.bool(properties["com.apple.LSSharedFileList.ItemIsHidden"]) ?? false
            let visibility = PreferenceValue.int(item["visibility"]) ?? 0
            tags.append(SidebarTag(
                name: name,
                colorIndex: (1...7).contains(label) ? label : 0,
                isVisible: isShowing && !isHidden && visibility == 0))
        }
        return tags
    }

    /// Reads and decodes the tag list file in `folder`. Reads the disk: call it off the main thread.
    public static func read(folder: URL) throws(ReadFailure) -> [SidebarTag] {
        let data: Data
        do {
            data = try Data(contentsOf: folder.appendingPathComponent(fileName, isDirectory: false))
        } catch {
            throw .unreadable
        }
        return try decode(data)
    }

    /// The sidebar's tags: Finder's list from `folder`, or the seven standard colour tags named by
    /// `labels` when the file cannot be read or understood. Reads the disk: call it off the main thread.
    public static func load(folder: URL, labels: [String]) -> [SidebarTag] {
        (try? read(folder: folder)) ?? standardLabels(from: labels)
    }
}

/// Calls back when one file in a folder is replaced, created, removed or rewritten in place.
///
/// Finder's list service replaces a list file by writing a new one and renaming it over the old, which
/// shows as a change of the folder; so the folder is watched, and each time it changes the file is looked
/// at again (other files come and go in the same folder, and those are none of the caller's business).
/// The file itself is watched as well, so a writer that reuses the file is noticed too. Both are kernel
/// event sources: nothing polls.
final class FolderChangeWatcher: @unchecked Sendable {
    // `@unchecked Sendable`: `folderSource`, `fileSource` and `signature` are touched on `queue` only
    // (the event handlers run there; `init` and `cancel` hop onto it). `isCancelled` is guarded by `lock`.

    /// What tells one state of the file from another without reading it.
    private struct Signature: Equatable {
        var fileNumber: UInt64
        var size: Int64
        var modifiedSeconds: Int
        var modifiedNanoseconds: Int
    }

    private let folder: URL
    private let fileName: String
    private let onChange: @Sendable () -> Void
    private let queue = DispatchQueue(label: "com.ferree.explorer.file-watcher", qos: .utility)
    private let lock = NSLock()
    private var isCancelled = false
    private var folderSource: (any DispatchSourceFileSystemObject)?
    private var fileSource: (any DispatchSourceFileSystemObject)?
    private var signature: Signature?

    /// Watches `fileName` in `folder`. Every change of that file from the moment this returns is
    /// reported by a call of `onChange`, on a queue of the watcher's own. Returns nil when the folder
    /// cannot be opened (it is missing, or reading it is not permitted).
    ///
    /// Opens the folder and looks at the file: call it off the main thread.
    init?(folder: URL, fileName: String, onChange: @escaping @Sendable () -> Void) {
        let descriptor = open(folder.path, O_EVTONLY)
        guard descriptor >= 0 else { return nil }
        self.folder = folder
        self.fileName = fileName
        self.onChange = onChange
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: descriptor, eventMask: [.write, .rename, .delete], queue: queue)
        source.setEventHandler { [weak self] in
            self?.folderChanged()
        }
        source.setCancelHandler {
            close(descriptor)
        }
        // Start listening first, then note the file's state: whatever happens to the file after that
        // note arrives as an event and is compared with it. Done on the queue, so no event is handled
        // before the starting state is in place.
        queue.sync {
            folderSource = source
            source.resume()
            signature = currentSignature()
            watchFile()
        }
    }

    deinit {
        folderSource?.cancel()
        fileSource?.cancel()
    }

    /// Stops watching. No call of `onChange` starts after this returns.
    func cancel() {
        lock.withLock { isCancelled = true }
        queue.async { [self] in
            folderSource?.cancel()
            folderSource = nil
            fileSource?.cancel()
            fileSource = nil
        }
    }

    private var filePath: String {
        folder.appendingPathComponent(fileName, isDirectory: false).path
    }

    private func currentSignature() -> Signature? {
        var info = stat()
        guard stat(filePath, &info) == 0 else { return nil }
        return Signature(fileNumber: UInt64(info.st_ino), size: Int64(info.st_size),
                         modifiedSeconds: info.st_mtimespec.tv_sec, modifiedNanoseconds: info.st_mtimespec.tv_nsec)
    }

    private func report() {
        guard !lock.withLock({ isCancelled }) else { return }
        onChange()
    }

    /// Something in the folder changed: report it only if it was our file. Runs on `queue`.
    private func folderChanged() {
        guard folderSource != nil else { return }
        let now = currentSignature()
        guard now != signature else { return }
        signature = now
        // The file may be a new one: watch that one from now on.
        watchFile()
        report()
    }

    /// The file was written, grew, or went away. Runs on `queue`.
    private func fileChanged() {
        guard folderSource != nil else { return }
        let now = currentSignature()
        if now?.fileNumber != signature?.fileNumber {
            watchFile()
        }
        signature = now
        report()
    }

    /// (Re)opens the file for watching. Runs on `queue`.
    private func watchFile() {
        fileSource?.cancel()
        fileSource = nil
        guard folderSource != nil else { return }
        let descriptor = open(filePath, O_EVTONLY)
        guard descriptor >= 0 else { return }
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: descriptor, eventMask: [.write, .extend, .delete, .rename], queue: queue)
        source.setEventHandler { [weak self] in
            self?.fileChanged()
        }
        source.setCancelHandler {
            close(descriptor)
        }
        fileSource = source
        source.resume()
    }
}
