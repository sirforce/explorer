import AppKit
import ExplorerCore

/// The menus for a right-click in a file view and for the toolbar's Action button: Finder's items, in
/// Finder's order, for the commands that exist. Every item's target is the window, which also decides
/// whether it is enabled.
enum ContextMenus {
    /// A context menu as a view hands it to AppKit: Explorer's own items and nothing appended. While files are
    /// selected AppKit adds the Services that take files to any context menu it shows, and for files those are
    /// Finder's own ("Show in Finder", "Show Info in Finder", "Open"): they send the item back to Finder, beside
    /// Explorer's Open, Show in Enclosing Folder and Get Info. AppKit keeps what it appends out of the menu's own
    /// list of items, so some of them cannot be left out while others stay (tried on macOS 26: no call an app
    /// gets sees them before the menu is on screen); the switch takes them all. Every service is still in
    /// Explorer > Services, which is given the selected files. Every view's `menu(for:)` returns through here
    /// (scripts/check-sources.sh sees to it).
    static func shown(_ menu: NSMenu?) -> NSMenu? {
        menu?.allowsContextMenuPlugIns = false
        return menu
    }

    /// The menu for a right-click on `items`; with none, the menu of the view's background.
    static func menu(for items: [FileItem], in window: BrowserWindowController) -> NSMenu {
        let menu = NSMenu()
        func add(_ title: String, _ action: Selector, key: String = "", modifiers: NSEvent.ModifierFlags = []) -> NSMenuItem {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
            item.keyEquivalentModifierMask = modifiers
            item.target = window
            menu.addItem(item)
            return item
        }
        guard !items.isEmpty else {
            _ = add("New Folder", #selector(BrowserWindowController.newFolder(_:)))
            let paste = NSMenuItem(title: "Paste Item", action: #selector(BrowserWindowController.paste(_:)), keyEquivalent: "")
            paste.target = window
            if window.validateUserInterfaceItem(paste) { menu.addItem(paste) }
            menu.addItem(.separator())
            _ = add("Get Info", #selector(BrowserWindowController.getInfo(_:)))
            menu.addItem(.separator())
            let sort = NSMenu(title: "Sort By")
            for (title, key, _) in MainMenu.sortKeys {
                let entry = NSMenuItem(title: title, action: #selector(BrowserWindowController.sortBy(_:)), keyEquivalent: "")
                entry.representedObject = key.rawValue
                entry.target = window
                sort.addItem(entry)
            }
            let sortItem = NSMenuItem(title: "Sort By", action: nil, keyEquivalent: "")
            sortItem.submenu = sort
            // Finder's: Use Groups, then Group By while there are groups, and Sort By.
            _ = add("Use Groups", #selector(BrowserWindowController.toggleGroups(_:)))
            if window.state.group != .none {
                let groupItem = NSMenuItem(title: "Group By", action: nil, keyEquivalent: "")
                groupItem.submenu = MainMenu.groupMenu(target: window, shortcuts: false)
                menu.addItem(groupItem)
            }
            // Icons put by hand: Finder's Clean Up and Clean Up By.
            if window.content.iconPlacement?.isByHand == true {
                _ = add("Clean Up", #selector(BrowserWindowController.cleanUp(_:)))
                let cleanUpBy = NSMenuItem(title: "Clean Up By", action: nil, keyEquivalent: "")
                cleanUpBy.submenu = MainMenu.cleanUpByMenu(target: window, shortcuts: false)
                menu.addItem(cleanUpBy)
            }
            menu.addItem(sortItem)
            return menu
        }
        // Several items of one folder can be gathered into a new one: Finder's first item for them.
        if items.count > 1, BrowserWindowController.commonFolder(of: items.map(\.url)) != nil {
            _ = add("New Folder with Selection (\(items.count) Items)", #selector(BrowserWindowController.newFolderWithSelection(_:)))
            menu.addItem(.separator())
        }
        let onlyFolders = items.allSatisfy(\.isFolder)
        if onlyFolders {
            _ = add("Open in New Tab", #selector(BrowserWindowController.openSelectionInNewTab(_:)))
            let inWindow = add("Open in New Window", #selector(BrowserWindowController.openSelectionInNewWindow(_:)), modifiers: [.option])
            inWindow.isAlternate = true
        } else {
            _ = add("Open", #selector(BrowserWindowController.openSelection(_:)))
            let openWith = NSMenuItem(title: "Open With", action: nil, keyEquivalent: "")
            openWith.submenu = OpenWithMenu.make(for: window)
            menu.addItem(openWith)
            let alwaysOpenWith = NSMenuItem(title: "Always Open With", action: nil, keyEquivalent: "")
            alwaysOpenWith.keyEquivalentModifierMask = [.option]
            alwaysOpenWith.isAlternate = true
            alwaysOpenWith.submenu = OpenWithMenu.make(for: window, always: true)
            menu.addItem(alwaysOpenWith)
        }
        if items.count == 1, items[0].isDirectory, items[0].isPackage {
            _ = add("Show Package Contents", #selector(BrowserWindowController.showPackageContents(_:)))
        }

        menu.addItem(.separator())
        if Paths.isInTrash(window.location.folderURL?.path ?? "") {
            _ = add("Put Back", #selector(BrowserWindowController.putBack(_:)))
        } else {
            _ = add("Move to Trash", #selector(BrowserWindowController.moveToTrash(_:)))
            let deleteNow = add("Delete Immediately…", #selector(BrowserWindowController.deleteImmediately(_:)), modifiers: [.option])
            deleteNow.isAlternate = true
        }
        // Items in iCloud: Finder's next items (N153.3, N153.4), each only where it does something.
        if items.contains(where: BrowserWindowController.canDownload) {
            _ = add("Download Now", #selector(BrowserWindowController.downloadNow(_:)))
        }
        if items.contains(where: BrowserWindowController.canRemoveDownload) {
            let count = items.filter(BrowserWindowController.canRemoveDownload).count
            _ = add(count > 1 ? "Remove Downloads" : "Remove Download", #selector(BrowserWindowController.removeDownload(_:)))
        }
        menu.addItem(.separator())
        _ = add("Get Info", #selector(BrowserWindowController.getInfo(_:)))
        if items.count == 1 {
            _ = add("Rename", #selector(BrowserWindowController.renameSelection(_:)))
        } else if BrowserWindowController.commonFolder(of: items.map(\.url)) != nil {
            _ = add("Rename \(items.count) Items…", #selector(BrowserWindowController.renameSelection(_:)))
        }
        // (Finder's order: Compress before Duplicate.)
        if BrowserWindowController.commonFolder(of: items.map(\.url)) != nil {
            _ = add(BrowserWindowController.compressTitle(items), #selector(BrowserWindowController.compressSelection(_:)))
        }
        _ = add("Duplicate", #selector(BrowserWindowController.duplicateSelection(_:)))
        _ = add("Make Alias", #selector(BrowserWindowController.makeAlias(_:)))
        _ = add("Quick Look", #selector(BrowserWindowController.quickLookSelection(_:)))
        // Items at the top of Downloads or the Desktop: left out of filing, or taken back in (`toggleFilingExclusion`;
        // its title and tick are set when the menu is validated).
        if let home = window.services.filing?.asking?.home, items.contains(where: { FilingExclusions.path(of: $0.url, home: home) != nil }) {
            _ = add("Exclude from Filing", #selector(BrowserWindowController.toggleFilingExclusion(_:)))
        }
        // Films and sound files Semantic Search reads: transcribed now, by hand (`transcribeSelection`).
        if let search = window.services.semanticSearch, items.contains(where: { search.canTranscribe($0.url) }) {
            _ = add("Transcribe for Semantic Search", #selector(BrowserWindowController.transcribeSelection(_:)))
        }
        menu.addItem(.separator())
        _ = add("Copy", #selector(BrowserWindowController.copy(_:)))
        let pathname = add("Copy as Pathname", #selector(BrowserWindowController.copyPathname(_:)), modifiers: [.option])
        pathname.isAlternate = true
        menu.addItem(NSSharingServicePicker(items: items.map { $0.url as NSURL }).standardShareMenuItem)
        // An item shared through iCloud: Finder's N166.1 and N166.2, the system's own window for it.
        if items.count == 1, let item = items.first, item.cloud?.isShared == true {
            _ = add(item.isDirectory ? "Manage Shared Folder…" : "Manage Shared File…", #selector(BrowserWindowController.manageSharedItem(_:)))
        }
        menu.addItem(.separator())
        if let tags = TagMenus.paletteItem(in: window) { menu.addItem(tags) }
        _ = add("Tags…", #selector(BrowserWindowController.editTags(_:)))
        // Finder's Quick Actions (N270), with the actions the selection offers, and Customize….
        let actions = window.quickActions
        if !actions.isEmpty {
            let submenu = NSMenu(title: "Quick Actions")
            for action in actions {
                let selector: Selector
                switch action {
                case .rotateLeft: selector = #selector(BrowserWindowController.quickRotateLeft(_:))
                case .markup: selector = #selector(BrowserWindowController.quickMarkup(_:))
                case .createPDF: selector = #selector(BrowserWindowController.quickCreatePDF(_:))
                case .convertImage: selector = #selector(BrowserWindowController.quickConvertImage(_:))
                case .removeBackground: selector = #selector(BrowserWindowController.quickRemoveBackground(_:))
                case .trim: selector = #selector(BrowserWindowController.quickTrim(_:))
                case .addPassword: selector = #selector(BrowserWindowController.quickAddPassword(_:))
                }
                let entry = NSMenuItem(title: action.title, action: selector, keyEquivalent: "")
                entry.image = NSImage(systemSymbolName: action.symbol, accessibilityDescription: action.title)
                entry.target = window
                submenu.addItem(entry)
                if action == .rotateLeft {
                    // With Option held it turns to the right, as in Finder.
                    let right = NSMenuItem(title: "Rotate Right", action: #selector(BrowserWindowController.quickRotateRight(_:)), keyEquivalent: "")
                    right.image = NSImage(systemSymbolName: "rotate.right", accessibilityDescription: "Rotate Right")
                    right.target = window
                    right.keyEquivalentModifierMask = [.option]
                    right.isAlternate = true
                    submenu.addItem(right)
                }
            }
            submenu.addItem(.separator())
            let customize = NSMenuItem(title: "Customize…", action: #selector(BrowserWindowController.customizeQuickActions(_:)), keyEquivalent: "")
            customize.target = window
            submenu.addItem(customize)
            menu.addItem(.separator())
            let holder = NSMenuItem(title: "Quick Actions", action: nil, keyEquivalent: "")
            holder.submenu = submenu
            menu.addItem(holder)
        }
        // Only offered where it leads somewhere (a search result, an item of Recents): the window says.
        let enclosing = NSMenuItem(title: window.shownOriginalCandidate != nil ? "Show Original" : "Show in Enclosing Folder",
                                   action: #selector(BrowserWindowController.showInEnclosingFolder(_:)), keyEquivalent: "")
        enclosing.target = window
        if window.validateUserInterfaceItem(enclosing) {
            menu.addItem(.separator())
            menu.addItem(enclosing)
        }
        return menu
    }
}

/// The Open With submenu: the apps that can open the selected files, the default one first, filled each
/// time the menu is about to open.
final class OpenWithMenu: NSObject, NSMenuDelegate {
    /// The window whose selection is opened. Nil for the menu bar's copy, which asks the window in front.
    private weak var window: BrowserWindowController?
    /// Always Open With: the app chosen also becomes the file's own from then on.
    private var always = false

    /// A submenu for one window (a context menu), or with `nil` for the menu bar.
    static func make(for window: BrowserWindowController?, always: Bool = false) -> NSMenu {
        let menu = NSMenu(title: always ? "Always Open With" : "Open With")
        let filler = OpenWithMenu()
        filler.window = window
        filler.always = always
        menu.delegate = filler
        // The menu keeps its filler alive.
        objc_setAssociatedObject(menu, &fillerKey, filler, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        // One item, so the submenu's arrow shows before it has ever been opened.
        menu.addItem(NSMenuItem(title: "", action: nil, keyEquivalent: ""))
        return menu
    }

    private nonisolated(unsafe) static var fillerKey: UInt8 = 0

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let controller = window ?? (NSApp.mainWindow?.windowController as? BrowserWindowController)
        let urls = controller?.content.selectedItems.filter { !$0.isFolder }.map(\.url) ?? []
        guard let controller, let first = urls.first else {
            menu.addItem(NSMenuItem(title: "No Applications", action: nil, keyEquivalent: ""))
            return
        }
        let apps = Self.applications(for: first)
        if apps.isEmpty { menu.addItem(NSMenuItem(title: "No Applications", action: nil, keyEquivalent: "")) }
        for (index, app) in apps.enumerated() {
            let item = NSMenuItem(title: app.name + (app.isDefault ? " (default)" : ""),
                                  action: always ? #selector(BrowserWindowController.alwaysOpenSelectionWith(_:))
                                                 : #selector(BrowserWindowController.openSelectionWith(_:)), keyEquivalent: "")
            item.representedObject = app.url
            item.target = controller
            menu.addItem(item)
            // The app's icon is read off the main thread and put on the item when it has come.
            let asItem = FileItem(url: app.url, name: app.url.lastPathComponent, displayName: app.name, isDirectory: true,
                                  isPackage: true, isApplication: true)
            let icons = controller.services.icons
            let scale = NSScreen.main?.backingScaleFactor ?? 2
            Task { [weak item] in
                let image = await icons.icon(for: asItem, pointSize: 16, scale: scale)
                item?.image = image
            }
            if index == 0, app.isDefault, apps.count > 1 { menu.addItem(.separator()) }
        }
        // Finder's last item (FI23): any app, chosen in an Open panel.
        menu.addItem(.separator())
        let other = NSMenuItem(title: "Other…", action: always ? #selector(BrowserWindowController.alwaysOpenSelectionWithOther(_:))
                                                                : #selector(BrowserWindowController.openSelectionWithOther(_:)), keyEquivalent: "")
        other.target = controller
        menu.addItem(other)
    }

    struct App {
        let url: URL
        let name: String
        let isDefault: Bool
    }

    /// The apps Launch Services lists for a file, the default one first, the rest by name.
    static func applications(for file: URL) -> [App] {
        let workspace = NSWorkspace.shared
        let preferred = workspace.urlForApplication(toOpen: file)
        var seen = Set<String>()
        var apps: [App] = []
        for url in ([preferred].compactMap { $0 } + workspace.urlsForApplications(toOpen: file)) where seen.insert(url.path).inserted {
            let name = url.deletingPathExtension().lastPathComponent
            apps.append(App(url: url, name: name, isDefault: url == preferred))
        }
        let rest = apps.dropFirst(preferred == nil ? 0 : 1).sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        return Array(apps.prefix(preferred == nil ? 0 : 1)) + rest
    }
}
