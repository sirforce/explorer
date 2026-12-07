import AppKit
import ExplorerCore
import ExplorerSystem

// The commands of a browser window. Each is a plain action reached through the responder chain (a menu
// item with no target finds the window controller of the window in front) or sent by the toolbar, and
// `validateUserInterfaceItem` says for every one of them whether it can run, and ticks or retitles the
// menu item that shows a state.
extension BrowserWindowController {
    // MARK: Go

    @objc public func goBack(_ sender: Any?) {
        state.goBack()
    }

    @objc public func goForward(_ sender: Any?) {
        state.goForward()
    }

    /// A place picked from a history menu: the item's tag is the number of steps, negative for Back.
    @objc public func goToHistoryItem(_ sender: Any?) {
        guard let steps = (sender as? NSMenuItem)?.tag, steps != 0 else { return }
        state.jump(by: steps)
    }

    /// Sent by the Back/Forward control when its buttons carry no command of their own.
    @objc func navigationSegmentClicked(_ sender: Any?) {
        guard let group = sender as? NSToolbarItemGroup else { return }
        if group.selectedIndex == 0 { goBack(sender) } else if group.selectedIndex == 1 { goForward(sender) }
    }

    /// The folder that holds the one shown, or nil when the place has none (the top of the disk, Recents).
    private var enclosingFolder: URL? {
        guard let url = location.folderURL, url.standardizedFileURL.path != "/" else { return nil }
        return url.standardizedFileURL.deletingLastPathComponent()
    }

    /// Shows the folder that holds the one shown, with the one just left selected (as Finder does).
    @objc public func goToEnclosingFolder(_ sender: Any?) {
        guard let parent = enclosingFolder, let url = location.folderURL else { return }
        open(.folder(parent), selecting: [url])
    }

    @objc public func goToEnclosingFolderInNewWindow(_ sender: Any?) {
        guard let parent = enclosingFolder, let url = location.folderURL else { return }
        guard let manager else {
            open(.folder(parent), selecting: [url])
            return
        }
        manager.newWindow(at: .folder(parent), selecting: [url])
    }

    /// Go > Enclosing Folder with Option (Option-Command-Up): the enclosing folder in a new window, and
    /// this window closes, as Option does for Open. (Our reading of Finder's key: its menu shows no title
    /// of its own for it.)
    @objc public func goToEnclosingFolderClosingWindow(_ sender: Any?) {
        guard let parent = enclosingFolder, let url = location.folderURL else { return }
        guard let manager else {
            open(.folder(parent), selecting: [url])
            return
        }
        manager.newWindow(at: .folder(parent), selecting: [url])
        window?.close()
    }

    @objc public func goHome(_ sender: Any?) { open(.folder(places.home)) }
    @objc public func goToDesktop(_ sender: Any?) { open(.folder(places.desktop)) }
    @objc public func goToDocuments(_ sender: Any?) { open(.folder(places.documents)) }
    @objc public func goToDownloads(_ sender: Any?) { open(.folder(places.downloads)) }
    @objc public func goToApplications(_ sender: Any?) { open(.folder(places.applications)) }
    @objc public func goToUtilities(_ sender: Any?) { open(.folder(places.utilities)) }
    @objc public func goToLibrary(_ sender: Any?) { open(.folder(places.library)) }
    @objc public func goToICloudDrive(_ sender: Any?) { open(.folder(places.iCloudDrive)) }
    @objc public func goToComputer(_ sender: Any?) { open(.computer) }
    @objc public func goToRecents(_ sender: Any?) { open(.recents) }
    @objc public func goToShared(_ sender: Any?) { open(.shared) }

    /// AirDrop is a page in the window, as in Finder.
    @objc public func goToAirDrop(_ sender: Any?) { open(.airDrop) }

    /// Network is a page in the window: the computers sharing files on the local network.
    @objc public func goToNetwork(_ sender: Any?) { open(.network) }

    /// Command-L, Control-D, Go to Folder: the keyboard goes to the address bar, the whole path in it and
    /// the insertion point at its end.
    @objc public func focusAddressBar(_ sender: Any?) {
        // (The strip may be showing the folders, with the path's key still held: the path comes back.)
        showFolders(false)
        addressBar.beginEditing()
    }

    /// Command-F: the keyboard goes to the toolbar's search field.
    @objc public func focusSearchField(_ sender: Any?) {
        toolbarController.searchItem?.beginSearchInteraction()
    }


    // MARK: View

    @objc public func viewAsIcons(_ sender: Any?) { setViewStyle(.icon) }
    @objc public func viewAsList(_ sender: Any?) { setViewStyle(.list) }
    @objc public func viewAsColumns(_ sender: Any?) { setViewStyle(.column) }
    @objc public func viewAsGallery(_ sender: Any?) { setViewStyle(.gallery) }

    /// Sent by the view switcher when its buttons carry no command of their own.
    @objc func viewSegmentClicked(_ sender: Any?) {
        guard let group = sender as? NSToolbarItemGroup,
              BrowserToolbarController.viewStyles.indices.contains(group.selectedIndex) else { return }
        setViewStyle(BrowserToolbarController.viewStyles[group.selectedIndex])
    }

    /// Whether a kind of file view exists (all four do since 2026-11-26).
    static func isAvailable(_ style: ViewStyle) -> Bool { true }

    /// Shows the place in another kind of view. The choice is also what new windows start with.
    public func setViewStyle(_ style: ViewStyle) {
        guard Self.isAvailable(style) else {
            // The toolbar's control has already moved to the button that was clicked: put it back.
            toolbarController.update()
            return
        }
        state.setViewStyle(style)
        services.settings.update { $0.viewStyle = style }
    }

    /// The sort key of a Sort By item: its represented object (a `SortKey` or its raw value), else its
    /// tag as a position in Finder's Sort By list (0 is Name).
    private func sortKey(of sender: Any?) -> SortKey? {
        let item = sender as? NSMenuItem
        if let key = item?.representedObject as? SortKey { return key }
        if let raw = item?.representedObject as? String { return SortKey(rawValue: raw) }
        if let tag = (sender as? any NSValidatedUserInterfaceItem)?.tag, SortKey.allCases.indices.contains(tag) {
            return SortKey.allCases[tag]
        }
        return nil
    }

    /// View > Use Groups (Control-Command-0): groups the items, by the key last used; again, and the
    /// groups go.
    @objc public func toggleGroups(_ sender: Any?) {
        state.toggleGroups()
    }

    /// View > Group By: groups by the sender's key ("None" takes the groups away).
    @objc public func groupBy(_ sender: Any?) {
        guard let raw = (sender as? NSMenuItem)?.representedObject as? String, let key = GroupKey(rawValue: raw) else { return }
        state.setGroup(key)
    }

    /// True where items are kept in iCloud: Shared, and the folders of iCloud Drive.
    var showsCloudPlace: Bool {
        if case .shared = location { return true }
        guard let folder = location.folderURL else { return false }
        let cloud = places.home.appendingPathComponent("Library/Mobile Documents", isDirectory: true).standardizedFileURL.path
        let path = folder.standardizedFileURL.path
        return path == cloud || path.hasPrefix(cloud + "/")
    }

    /// True where items of several disks are shown together: Computer, and the places that are searches.
    var showsSeveralDisks: Bool {
        if case .computer = location { return true }
        return location.isSearch
    }

    /// The keys Group By offers here, in Finder's order: Shared By only where items are kept in iCloud,
    /// Volume only where items of several disks are shown together (and each wherever it is the key in
    /// use, so that it can be seen and changed).
    var groupKeys: [GroupKey] {
        GroupKey.offered(inCloud: showsCloudPlace || state.group == .sharedBy, acrossVolumes: showsSeveralDisks || state.group == .volume)
    }

    /// Sorts by the sender's key; choosing the key already in use flips the direction. Icons that were put
    /// by hand are kept sorted again (by that key, in the direction it has).
    @objc public func sortBy(_ sender: Any?) {
        guard let key = sortKey(of: sender) else { return }
        if content.iconPlacement?.isByHand == true {
            content.setIconPlacement(.sorted)
            if state.sort.key != key { state.chooseSort(by: key) }
            ViewOptionsController.shared?.refresh(for: self)
            return
        }
        state.chooseSort(by: key)
    }

    /// View > Sort By > None, or Snap to Grid (icon view): the icons are put by hand from now on, where
    /// they stand, or on the grid. The sender names which ("free", "grid").
    @objc public func arrangeIcons(_ sender: Any?) {
        guard let raw = (sender as? NSMenuItem)?.representedObject as? String, let mode = IconPlacementMode(rawValue: raw) else { return }
        content.setIconPlacement(mode)
        ViewOptionsController.shared?.refresh(for: self)
    }

    /// View > Clean Up, which is Clean Up Selection while items are selected, as in Finder: icons put by
    /// hand go onto the grid.
    @objc public func cleanUp(_ sender: Any?) {
        content.cleanUpIcons(selectionOnly: !content.selectedItems.isEmpty)
    }

    /// View > Clean Up By: icons put by hand are set out once in the order of the sender's key.
    @objc public func cleanUpBy(_ sender: Any?) {
        guard let key = sortKey(of: sender) else { return }
        content.cleanUpIcons(by: key)
    }

    /// Shift-Command-Period: Explorer's own switch (Finder's hidden-files setting is never written).
    @objc public func toggleHiddenFiles(_ sender: Any?) {
        let shows = !state.showsHidden
        state.setShowsHidden(shows)
        services.settings.update { $0.showsHiddenFiles = shows }
    }

    @objc public func togglePathBar(_ sender: Any?) {
        services.settings.update { $0.showsPathBar.toggle() }
    }

    @objc public func toggleStatusBar(_ sender: Any?) {
        services.settings.update { $0.showsStatusBar.toggle() }
    }

    @objc public func togglePreviewPane(_ sender: Any?) {
        setPreviewPaneShown(previewItem.isCollapsed)
    }

    /// View > Show Preview Options: which lines the preview shows for the kind of file previewed.
    @objc public func togglePreviewOptions(_ sender: Any?) {
        PreviewOptionsController.toggle(for: self, services: services)
    }

    // MARK: Opening

    @objc public func openSelection(_ sender: Any?) {
        // On the Network page what is opened is a computer: it is connected to.
        if let network = content as? NetworkViewController {
            network.connectToSelection()
            return
        }
        open(content.selectedItems, in: .here)
    }

    @objc public func openSelectionInNewTab(_ sender: Any?) {
        open(content.selectedItems, in: .newTab)
    }

    @objc public func openSelectionInNewWindow(_ sender: Any?) {
        open(content.selectedItems, in: .newWindow)
    }

    @objc public func openSelectionAndCloseWindow(_ sender: Any?) {
        open(content.selectedItems, in: .newWindowClosingThis)
    }

    /// The one selected package (an app, a bundle), if that is all that is selected.
    private var selectedPackage: FileItem? {
        let items = content.selectedItems
        guard items.count == 1, items[0].isDirectory, items[0].isPackage else { return nil }
        return items[0]
    }

    /// Shows what is inside a package, as a folder.
    @objc public func showPackageContents(_ sender: Any?) {
        guard let package = selectedPackage else { return }
        open(.folder(package.url))
    }

    /// What File > Add to Sidebar would add: the selected items, or else the folder shown.
    var itemsForSidebar: [URL] {
        let selected = content.selectedItems.map(\.url)
        if !selected.isEmpty { return selected }
        return location.folderURL.map { [$0] } ?? []
    }

    /// File > Add to Sidebar (Control-Command-T): the selected items (or the folder shown) become
    /// favourites, at the end of Finder's list, after the user's one-time yes to changing that list.
    @objc public func addToSidebar(_ sender: Any?) {
        let items = itemsForSidebar
        guard !items.isEmpty, sidebar.canAddFavorites else { return }
        sidebar.addFavorites(items)
    }

    /// What File > Eject would eject: the volume the first selected item is on, or else the one the folder
    /// shown is on, when that volume can be ejected (never the startup disk).
    var volumeToEject: (url: URL, name: String)? {
        if let first = content.selectedItems.first { return sidebar.ejectableVolume(containing: first.url) }
        guard let folder = location.folderURL else { return nil }
        return sidebar.ejectableVolume(containing: folder)
    }

    /// File > Eject (Command-E): ejects that volume, as its eject button in the sidebar does.
    @objc public func ejectVolume(_ sender: Any?) {
        guard let volume = volumeToEject else { return }
        sidebar.ejectVolume(at: volume.url, named: volume.name)
    }

    /// Shows the folder the first selected item is in, with the selected items of that folder selected
    /// (for search results, Recents, and rows of an expanded folder).
    @objc public func showInEnclosingFolder(_ sender: Any?) {
        // An alias (or a symbolic link) in a folder: Show Original, its original selected where it is.
        if let link = shownOriginalCandidate {
            Task { [weak self, places] in
                let original: URL?
                switch await places.resolveLink(link) {
                case .folder(let url), .file(let url): original = url
                case .broken: original = nil
                }
                guard let self else { return }
                guard let original else {
                    // Its original is gone: Finder's dialog for a broken alias.
                    await self.tellAboutBrokenAlias(link)
                    return
                }
                self.open(.folder(original.deletingLastPathComponent()), selecting: [original])
            }
            return
        }
        let urls = content.selectedItems.map(\.url)
        guard let first = urls.first else { return }
        let folder = first.deletingLastPathComponent()
        let inFolder = urls.filter { $0.deletingLastPathComponent().standardizedFileURL.path == folder.standardizedFileURL.path }
        open(.folder(folder), selecting: inFolder)
    }

    /// The one selected item when it is an alias or a symbolic link in a folder being shown: Command-R
    /// then shows its original.
    var shownOriginalCandidate: URL? {
        let selected = content.selectedItems
        guard selected.count == 1, location.folderURL != nil, selected[0].isAliasFile || selected[0].isSymbolicLink else { return nil }
        return selected[0].url
    }

    /// Open With: opens the selected files with the app the menu item names.
    @objc public func openSelectionWith(_ sender: Any?) {
        guard let app = (sender as? NSMenuItem)?.representedObject as? URL else { return }
        let urls = content.selectedItems.filter { !$0.isFolder }.map(\.url)
        guard !urls.isEmpty else { return }
        services.workspace.open(urls, withApplicationAt: app)
    }

    /// Always Open With (Open With with Option): the app the item names opens the selected files, and
    /// opens each of them from then on, as in Finder.
    @objc public func alwaysOpenSelectionWith(_ sender: Any?) {
        guard let app = (sender as? NSMenuItem)?.representedObject as? URL else { return }
        let urls = content.selectedItems.filter { !$0.isFolder }.map(\.url)
        guard !urls.isEmpty else { return }
        Task { [weak self] in await self?.open(urls, with: app, always: true) }
    }

    /// Open With > Other…: any app, chosen in an Open panel (Finder's LA2 message and its "Always Open
    /// With" box).
    @objc public func openSelectionWithOther(_ sender: Any?) { chooseOtherApplication(always: false) }

    /// Always Open With > Other…: the same, with the box ticked.
    @objc public func alwaysOpenSelectionWithOther(_ sender: Any?) { chooseOtherApplication(always: true) }

    private func chooseOtherApplication(always: Bool) {
        let files = content.selectedItems.filter { !$0.isFolder }
        guard let first = files.first else { return }
        let message = files.count == 1 ? "Choose an application to open the document “\(first.displayName)”."
                                       : "Choose an application to open the \(files.count) items."
        Task { [weak self] in
            guard let self, let choice = await self.services.windows.chooseApplication(message: message, alwaysTicked: always, in: self.window)
            else { return }
            await self.open(files.map(\.url), with: choice.app, always: choice.always)
        }
    }

    /// Opens files with an app; with `always`, the app becomes each file's own first (Finder's LA21 when
    /// the system refuses).
    func open(_ urls: [URL], with app: URL, always: Bool) async {
        if always {
            for url in urls where !(await services.workspace.setDefaultApplication(app, toOpen: url)) {
                let alert = NSAlert()
                alert.messageText = "You can’t change the item “\(FileNames.shown(url.lastPathComponent))” to always open in the selected application."
                await tell(alert)
            }
        }
        services.workspace.open(urls, withApplicationAt: app)
    }

    // MARK: Quick Actions

    /// The Quick Actions the selection offers, as the preview's row of actions does (Finder's "Quick
    /// Actions" in the right-click menu): Rotate Left for pictures, Markup for one picture or PDF, Create
    /// PDF for pictures. Empty when there is none.
    var quickActions: [PreviewAction] {
        let files = content.selectedItems.filter { !$0.isDirectory }
        guard !files.isEmpty, files.count == content.selectedItems.count else { return [] }
        let offered = files.map(PreviewAction.actions(for:))
        // What every selected file offers; Markup works on one file at a time.
        var common = offered.first ?? []
        for actions in offered.dropFirst() { common = common.filter(actions.contains) }
        // Markup and Trim work on one file at a time.
        if files.count > 1 { common.removeAll { $0 == .markup || $0 == .trim } }
        return common
    }

    /// Quick Actions > Rotate Left: every selected picture a quarter turn to the left (undoable).
    @objc public func quickRotateLeft(_ sender: Any?) {
        quickRotate(clockwise: false)
    }

    /// Quick Actions > Rotate Right (Rotate Left with Option held): a quarter turn to the right.
    @objc public func quickRotateRight(_ sender: Any?) {
        quickRotate(clockwise: true)
    }

    private func quickRotate(clockwise: Bool) {
        let urls = content.selectedItems.map(\.url)
        guard quickActions.contains(.rotateLeft) else { return }
        convertTask = Task { [weak self] in
            guard let self else { return }
            do throws(FileChangeError) {
                try await self.services.operations.rotate(urls, clockwise: clockwise)
            } catch {
                self.services.feedback.errorSound()
            }
        }
    }

    /// Quick Actions > Markup: the system's Markup editor on the selected file.
    @objc public func quickMarkup(_ sender: Any?) {
        guard quickActions.contains(.markup), let url = content.selectedItems.first?.url else { return }
        if !services.workspace.markUp(url, over: window) { services.feedback.errorSound() }
    }

    /// Quick Actions > Create PDF: one PDF of all the selected pictures, a page each, in their order.
    @objc public func quickCreatePDF(_ sender: Any?) {
        let urls = content.selectedItems.map(\.url)
        guard quickActions.contains(.createPDF) else { return }
        Task { [weak self] in
            guard let self else { return }
            do throws(FileChangeError) {
                let made = try await self.services.operations.createPDF(from: urls)
                if let shown = self.content.location.folderURL, Location.key(made.deletingLastPathComponent()) == Location.key(shown) {
                    self.content.reveal(made, renaming: false)
                }
            } catch {
                self.services.feedback.errorSound()
            }
        }
    }

    /// Quick Actions > Convert Image: Finder's sheet (format, size, whether what the pictures say about
    /// themselves is kept), then a copy of every selected picture in that format beside it (undoable).
    @objc public func quickConvertImage(_ sender: Any?) {
        let urls = content.selectedItems.map(\.url)
        guard quickActions.contains(.convertImage) else { return }
        convertTask = Task { [weak self] in
            guard let self, let choice = await ConvertImageSheet.ask(services: self.services, in: self.window) else { return }
            do throws(FileChangeError) {
                let made = try await self.services.operations.convertPictures(urls, to: choice.format, size: choice.size,
                                                                              keepsDetails: choice.keepsDetails)
                if let first = made.first, let shown = self.content.location.folderURL,
                   Location.key(first.deletingLastPathComponent()) == Location.key(shown) {
                    self.content.reveal(first, renaming: false)
                }
            } catch {
                self.services.feedback.errorSound()
            }
        }
    }

    /// Quick Actions > Remove Background: beside every selected picture a PNG of its subjects alone
    /// (undoable). A picture with no subject to be found is said with the alert sound.
    @objc public func quickRemoveBackground(_ sender: Any?) {
        let urls = content.selectedItems.map(\.url)
        guard quickActions.contains(.removeBackground) else { return }
        convertTask = Task { [weak self] in
            guard let self else { return }
            do throws(FileChangeError) {
                let made = try await self.services.operations.removeBackgrounds(of: urls)
                if let first = made.first, let shown = self.content.location.folderURL,
                   Location.key(first.deletingLastPathComponent()) == Location.key(shown) {
                    self.content.reveal(first, renaming: false)
                }
            } catch {
                self.services.feedback.errorSound()
            }
        }
    }

    /// Quick Actions > Trim: the trimming window for the one selected movie or sound file.
    @objc public func quickTrim(_ sender: Any?) {
        guard quickActions.contains(.trim), let url = content.selectedItems.first?.url else { return }
        TrimWindowController.begin(url, services: services)
    }

    /// Quick Actions > Add Password: asks for a password and writes, beside every selected PDF, a copy
    /// that opens only with it (undoable). A PDF that has a password already is said with the alert sound.
    @objc public func quickAddPassword(_ sender: Any?) {
        let urls = content.selectedItems.map(\.url)
        guard quickActions.contains(.addPassword) else { return }
        convertTask = Task { [weak self] in
            guard let self, let password = await PasswordSheet.ask(services: self.services, in: self.window) else { return }
            do throws(FileChangeError) {
                let made = try await self.services.operations.lockPDFs(urls, password: password)
                if let first = made.first, let shown = self.content.location.folderURL,
                   Location.key(first.deletingLastPathComponent()) == Location.key(shown) {
                    self.content.reveal(first, renaming: false)
                }
            } catch {
                self.services.feedback.errorSound()
            }
        }
    }

    /// Manage Shared File… / Manage Shared Folder…: the system's own window for the one selected item that
    /// is shared through iCloud.
    @objc public func manageSharedItem(_ sender: Any?) {
        guard let item = sharedItemToManage else { return }
        if !services.workspace.manageSharing(of: item.url) { services.feedback.errorSound() }
    }

    /// The one selected item, when it is shared through iCloud.
    var sharedItemToManage: FileItem? {
        let selected = content.selectedItems
        guard selected.count == 1, let item = selected.first, item.cloud?.isShared == true else { return nil }
        return item
    }

    /// Quick Actions > Customize…: System Settings' Extensions page for Finder's Quick Actions.
    @objc public func customizeQuickActions(_ sender: Any?) {
        services.workspace.openQuickActionSettings()
    }

    /// View > Show View Options (Command-J): Finder's small window of options for this window's view; the
    /// same item hides it.
    @objc public func toggleViewOptions(_ sender: Any?) {
        ViewOptionsController.toggle(for: self, services: services)
    }

    /// Window > Show Progress Window: the windows of copies, compressions and deletions under way come up
    /// at once (each comes up by itself when its work goes on for a moment). Nothing under way: the error
    /// sound.
    @objc public func showProgressWindow(_ sender: Any?) {
        if !CopyProgressController.showAll() { services.feedback.errorSound() }
    }

    // MARK: Connect to Server

    static let recentServersKey = ConnectToServerForm.recentsKey

    /// The servers connected to last, newest first (Explorer's own list; Finder keeps one of its own).
    var recentServers: [String] { services.store.object(forKey: Self.recentServersKey) as? [String] ?? [] }

    /// Go > Connect to Server… (Command-K): Finder's window ("Connect to Server", the address field with
    /// "Server Address" in it, the favourite servers and the ones connected to last, "+" and the clock's
    /// menu beside it: `ConnectToServerForm`), as a sheet. Connect mounts the server with macOS's own
    /// sign-in and shows it here; Browse shows the Network page, as Finder's does.
    @objc public func connectToServer(_ sender: Any?) {
        let form = ConnectToServerForm(store: services.store)
        let field = form.field
        let alert = NSAlert()
        alert.messageText = "Connect to Server"
        alert.informativeText = "Type the address of a server, such as smb://nas.local/Share."
        alert.accessoryView = form
        alert.addButton(withTitle: "Connect")
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Browse")
        alert.window.initialFirstResponder = field
        Task { [weak self] in
            guard let self else { return }
            let answer = await self.services.windows.ask(alert, in: self.window)
            if answer == .alertThirdButtonReturn {
                self.open(.network)
                return
            }
            guard answer == .alertFirstButtonReturn else { return }
            guard let url = ServerAddress.url(field.stringValue) else {
                let message = NSAlert()
                message.messageText = "“\(field.stringValue)” isn’t a server address."
                message.informativeText = "Type an address such as smb://nas.local/Share."
                await self.tell(message)
                return
            }
            self.connect(to: url)
        }
    }

    /// Mounts a server and shows its first share in this window.
    func connect(to url: URL) {
        Task { [weak self] in
            guard let self else { return }
            let host = url.host() ?? url.absoluteString
            switch await self.services.servers.mount(url) {
            case .success(let points):
                var recent = self.recentServers.filter { $0 != url.absoluteString }
                recent.insert(url.absoluteString, at: 0)
                self.services.store.set(Array(recent.prefix(10)), forKey: Self.recentServersKey)
                if let first = points.first { self.open(.folder(first)) }
            case .failure(.cancelled):
                break
            case .failure(.notSupported):
                let message = NSAlert()
                message.messageText = "There was a problem connecting to the server “\(host)”."
                message.informativeText = "AFP isn’t supported on this Mac. Ask for the server’s SMB address (smb://…)."
                await self.tell(message)
            case .failure(.failed(let reason)):
                let message = NSAlert()
                message.messageText = "There was a problem connecting to the server “\(host)”."
                message.informativeText = reason
                await self.tell(message)
            }
        }
    }

    // MARK: Services

    /// The app menu's Services (and the system's service keys) work on the selected files: services that
    /// take files are offered while files are selected and no text is being edited.
    public override func validRequestor(forSendType sendType: NSPasteboard.PasteboardType?,
                                        returnType: NSPasteboard.PasteboardType?) -> Any? {
        if sendType == .fileURL, returnType == nil, !content.selectedItems.isEmpty,
           !((window?.firstResponder as? NSView).map { $0 is NSText } ?? false) {
            return self
        }
        return super.validRequestor(forSendType: sendType, returnType: returnType)
    }

    /// What a service is given: the selected files.
    @objc public func writeSelection(to pasteboard: NSPasteboard, types: [NSPasteboard.PasteboardType]) -> Bool {
        let urls = content.selectedItems.map { $0.url as NSURL }
        guard !urls.isEmpty, types.contains(.fileURL) else { return false }
        pasteboard.clearContents()
        return pasteboard.writeObjects(urls)
    }

    /// Get Info: an Info window of Explorer's own (`InfoWindowController`) for each item selected or, with
    /// nothing selected, for the folder shown.
    @objc public func getInfo(_ sender: Any?) {
        let urls = infoTargets
        guard !urls.isEmpty else { return }
        services.info.showInfo(for: urls, services: services)
    }

    /// What Get Info is about: the selected items or, with nothing selected, the folder shown.
    var infoTargets: [URL] {
        let urls = content.selectedItems.map(\.url)
        if urls.isEmpty, let folder = location.folderURL { return [folder] }
        return urls
    }

    /// File > Get Summary Info (Control-Command-I): one window about the whole selection.
    @objc public func getSummaryInfo(_ sender: Any?) {
        let urls = infoTargets
        guard !urls.isEmpty else { return }
        services.info.showSummary(for: urls, services: services)
    }

    /// File > Show Inspector (Option-Command-I): one Info window that follows the selection; again, and
    /// it goes away.
    @objc public func toggleInspector(_ sender: Any?) {
        services.info.toggleInspector(for: infoTargets, services: services)
    }

    /// Space or Command-Y: opens the Quick Look panel on the selection, or closes it.
    @objc public func quickLookSelection(_ sender: Any?) {
        quickLook.toggle()
    }

    /// The selected items at the top of Downloads or the Desktop, as paths from the home: what "Exclude from
    /// Filing" works on.
    var filingExclusionPaths: [String] {
        guard let home = services.filing?.asking?.home else { return [] }
        return content.selectedItems.compactMap { FilingExclusions.path(of: $0.url, home: home) }
    }

    /// The context menu's Exclude from Filing: the selected loose items are left out of filing, or, when every one
    /// of them is left out already (the item is ticked), taken back in.
    @objc public func toggleFilingExclusion(_ sender: Any?) {
        let paths = filingExclusionPaths
        guard !paths.isEmpty else { return }
        let allExcluded = FilingExclusions.current().isSuperset(of: paths)
        FilingExclusions.set(paths, excluded: !allExcluded)
    }

    /// The context menu's Transcribe for Semantic Search: the selected films and sound files that Semantic Search
    /// reads are transcribed soon, before anything else, whatever Settings says of sound files. One transcribed
    /// already, as it is now, is not transcribed again.
    @objc public func transcribeSelection(_ sender: Any?) {
        guard let search = services.semanticSearch else { return }
        let urls = content.selectedItems.map(\.url).filter { search.canTranscribe($0) }
        guard !urls.isEmpty else {
            services.feedback.errorSound()
            return
        }
        search.transcribe(urls)
    }

    /// The toolbar's AirDrop button (Finder's "Share the selected items using AirDrop"): the selection goes
    /// to the system's AirDrop window, which lists the people nearby.
    @objc public func airDropSelection(_ sender: Any?) {
        let urls = content.selectedItems.map(\.url)
        guard !urls.isEmpty else { return }
        if !services.workspace.sendWithAirDrop(urls) { services.feedback.errorSound() }
    }

    /// File > Slideshow (Option-Command-Y): Quick Look over the whole screen, on the selection.
    @objc public func slideshowSelection(_ sender: Any?) {
        quickLook.slideshow()
    }

    /// File > Print (Command-P): each selected file is opened by its own app and printed from there, as
    /// Finder's Print does. Folders are not printed.
    @objc public func printSelection(_ sender: Any?) {
        let files = content.selectedItems.filter { !$0.isFolder }.map(\.url)
        guard !files.isEmpty else { return }
        services.workspace.printFiles(files)
    }

    // MARK: Edit

    /// Copies the selected files (their file URLs). Text that is being edited is copied by the text
    /// itself, which is ahead of the window in the responder chain.
    @objc public func copy(_ sender: Any?) {
        let urls = content.selectedItems.map(\.url)
        guard !urls.isEmpty else { return }
        let pasteboard = services.pasteboard
        pasteboard.clearContents()
        pasteboard.writeObjects(urls.map { $0 as NSURL })
    }

    /// Deselect All (Option-Command-A).
    @objc public func deselectAll(_ sender: Any?) {
        content.select([])
    }

    /// Option-C or Control-C: the selected file's full path goes to the clipboard as text,
    /// one path per line when several are selected. The same as Copy as Pathname, on a key of its own that
    /// is left to the text while text is being typed (Option-C types a letter there).
    @objc public func copyFullPath(_ sender: Any?) {
        copyPathname(sender)
    }

    /// True for the copy-path key: the key in C's place on the keyboard, whatever the layout types there,
    /// with Option alone or with Control alone.
    nonisolated static func isCopyPathKey(keyCode: UInt16, modifiers: NSEvent.ModifierFlags) -> Bool {
        let held = modifiers.intersection([.command, .control, .option, .shift])
        return keyCode == 8 && (held == [.option] || held == [.control])
    }

    /// The window's own look at a key press, before whatever has the keyboard in it (`ExplorerWindow`).
    /// The copy-path key copies the path as Finder's Option-Command-C does. As hidden menu keys alone it did
    /// not arrive: Option-C is a character, and the file view took it for a name being typed. While text is being edited (a name, the path, search
    /// words) the keys stay the text's.
    func windowKey(_ event: NSEvent) -> Bool {
        // (A key pressed with the folders key is a shortcut: the strip does not switch for it.)
        foldersKeyWasPartOfAShortcut()
        guard Self.isCopyPathKey(keyCode: event.keyCode, modifiers: event.modifierFlags), !(window?.firstResponder is NSText) else {
            return false
        }
        copyPathname(nil)
        return true
    }

    /// Copy as Pathname: the selected items' full paths as text, one per line; with nothing selected, the
    /// path of the folder shown, as Finder's Copy “folder” as Pathname.
    @objc public func copyPathname(_ sender: Any?) {
        var paths = content.selectedItems.map { Paths.display($0.url.path) }
        if paths.isEmpty, let folder = location.folderURL { paths = [Paths.display(folder.path)] }
        guard !paths.isEmpty else { return }
        let pasteboard = services.pasteboard
        pasteboard.clearContents()
        pasteboard.setString(paths.joined(separator: "\n"), forType: .string)
    }

    /// Copy as Link (Finder's N48.1): a link to each selected item, or with nothing selected to the folder
    /// shown, as text ("file:///Users/…", one per line) and, for one item, as a URL too. Pasted into a note
    /// or a message it leads back to the item on this Mac.
    @objc public func copyLink(_ sender: Any?) {
        var urls = content.selectedItems.map(\.url)
        if urls.isEmpty, let folder = location.folderURL { urls = [folder] }
        guard !urls.isEmpty else { return }
        let links = urls.map { $0.absoluteURL.absoluteString }
        let pasteboard = services.pasteboard
        pasteboard.clearContents()
        pasteboard.setString(links.joined(separator: "\n"), forType: .string)
        if links.count == 1 { pasteboard.setString(links[0], forType: .URL) }
    }

    // MARK: Tabs

    /// Command-T: a new tab in this window, showing what new windows show.
    @objc public func newTab(_ sender: Any?) {
        manager?.newTab(in: self)
    }

    // MARK: Validation

    public func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool {
        // While a text field is being edited, keys that also mean something in text (Command-Up,
        // Command-Down) must reach the text: a disabled menu item lets its key through.
        let editingText = window?.firstResponder is NSText
        let menuItem = item as? NSMenuItem
        // A sheet on the window (a question, the Tags field, a name being asked for) has the keyboard: no
        // command of the window answers a key that was meant for it.
        if window?.attachedSheet != nil { return false }
        let selected = content.selectedItems
        // In the Trash, Finder offers none of the commands that change what is there or add to it.
        let selectionInTrash = selected.contains { Paths.isInTrash($0.url.path) }
        let placeInTrash = content.location.folderURL.map { Paths.isInTrash($0.path) } ?? false
        switch item.action {
        case #selector(goBack(_:)):
            return state.canGoBack
        case #selector(goForward(_:)):
            return state.canGoForward
        case #selector(goToEnclosingFolder(_:)), #selector(goToEnclosingFolderInNewWindow(_:)):
            return !editingText && enclosingFolder != nil
        case #selector(viewAsIcons(_:)):
            menuItem?.state = state.viewStyle == .icon ? .on : .off
            return Self.isAvailable(.icon)
        case #selector(viewAsList(_:)):
            menuItem?.state = state.viewStyle == .list ? .on : .off
            return true
        case #selector(viewAsColumns(_:)):
            menuItem?.state = state.viewStyle == .column ? .on : .off
            return true
        case #selector(viewAsGallery(_:)):
            menuItem?.state = state.viewStyle == .gallery ? .on : .off
            return Self.isAvailable(.gallery)
        case #selector(toggleGroups(_:)):
            menuItem?.state = state.group == .none ? .off : .on
            return showsFiles
        case #selector(groupBy(_:)):
            let key = (menuItem?.representedObject as? String).flatMap(GroupKey.init(rawValue:))
            menuItem?.state = key == state.group ? .on : .off
            // Shared By is in the menu only where items are kept in iCloud.
            let offered = key.map(groupKeys.contains) ?? true
            menuItem?.isHidden = !offered
            return showsFiles && offered
        case #selector(arrangeIcons(_:)):
            // Only icon view has icons to put by hand.
            let mode = (menuItem?.representedObject as? String).flatMap(IconPlacementMode.init(rawValue:))
            menuItem?.state = mode != nil && content.iconPlacement == mode ? .on : .off
            return content.iconPlacement != nil
        case #selector(cleanUp(_:)):
            menuItem?.title = selected.isEmpty ? "Clean Up" : "Clean Up Selection"
            return content.iconPlacement?.isByHand == true
        case #selector(cleanUpBy(_:)):
            return content.iconPlacement?.isByHand == true
        case #selector(sortBy(_:)):
            // (With icons put by hand no key is in force.)
            menuItem?.state = sortKey(of: item) == state.sort.key && content.iconPlacement?.isByHand != true ? .on : .off
            return true
        case #selector(toggleHiddenFiles(_:)):
            menuItem?.state = state.showsHidden ? .on : .off
            return true
        case #selector(togglePathBar(_:)):
            menuItem?.title = services.settings.current.showsPathBar ? "Hide Path Bar" : "Show Path Bar"
            // With the path itself along the foot of the window (Explorer's setting) there is no path bar
            // to show or hide: the item is out of the menu, and its key does nothing.
            menuItem?.isHidden = pathIsAtBottom
            return !pathIsAtBottom
        case #selector(toggleStatusBar(_:)):
            menuItem?.title = services.settings.current.showsStatusBar ? "Hide Status Bar" : "Show Status Bar"
            return true
        case #selector(togglePreviewPane(_:)):
            menuItem?.title = previewItem.isCollapsed ? "Show Preview" : "Hide Preview"
            return true
        case #selector(togglePreviewOptions(_:)):
            let isUp = PreviewOptionsController.shared?.isShown == true
            menuItem?.title = isUp ? "Hide Preview Options" : "Show Preview Options"
            // There to be hidden while it is up; to be shown, the preview has to be there.
            return isUp || !previewItem.isCollapsed
        case #selector(openSelection(_:)):
            // (On the Network page Open connects to the selected computer.)
            if let network = content as? NetworkViewController { return !editingText && network.selectedComputer != nil }
            return !editingText && !selected.isEmpty
        case #selector(openSelectionInNewTab(_:)), #selector(openSelectionInNewWindow(_:)),
             #selector(openSelectionAndCloseWindow(_:)):
            return !editingText && !selected.isEmpty
        case #selector(sendSelectionToOpenDialog(_:)):
            // One item for an Open dialog; one item, or the folder shown, for a Save dialog.
            return !editingText && (selected.count == 1 || (selected.isEmpty && location.folderURL != nil))
        case #selector(showPackageContents(_:)):
            return selectedPackage != nil
        case #selector(showInEnclosingFolder(_:)):
            // Command-R on an alias in a folder: Show Original, as in Finder.
            if shownOriginalCandidate != nil {
                menuItem?.title = "Show Original"
                return !editingText
            }
            menuItem?.title = "Show in Enclosing Folder"
            // Only where it leads somewhere: an item that is not directly in the folder shown.
            guard let first = selected.first else { return false }
            guard let folder = location.folderURL else { return true }
            return first.url.deletingLastPathComponent().standardizedFileURL.path != folder.standardizedFileURL.path
        case #selector(quickLookSelection(_:)), #selector(slideshowSelection(_:)), #selector(copy(_:)):
            return !selected.isEmpty
        case #selector(copyPathname(_:)), #selector(copyLink(_:)):
            return !selected.isEmpty || location.folderURL != nil
        case #selector(airDropSelection(_:)):
            return !selected.isEmpty
        case #selector(printSelection(_:)):
            return !editingText && selected.contains { !$0.isFolder }
        case #selector(goToEnclosingFolderClosingWindow(_:)):
            return enclosingFolder != nil
        case #selector(deselectAll(_:)):
            return !editingText && !selected.isEmpty
        case #selector(copyFullPath(_:)):
            return !editingText && (!selected.isEmpty || location.folderURL != nil)
        case #selector(renameSelection(_:)):
            // Finder's titles (ME22): "Rename" for one item, "Rename 3 Items…" for several of one folder.
            if selected.count > 1 {
                menuItem?.title = "Rename \(selected.count) Items…"
                return !editingText && !selectionInTrash && Self.commonFolder(of: selected.map(\.url)) != nil
            }
            menuItem?.title = "Rename"
            return !editingText && selected.count == 1 && !selectionInTrash
        case #selector(makeAlias(_:)):
            return !editingText && !selected.isEmpty && !selectionInTrash
        case #selector(moveToTrash(_:)):
            // In the Trash, Command-Delete is Put Back: the item says so, and does that.
            menuItem?.title = placeInTrash ? "Put Back" : "Move to Trash"
            if placeInTrash { return !editingText && !selected.isEmpty && Self.isTrashFolder(content.location.folderURL) }
            // While text is being typed this key is the text's (Command-Delete deletes to the start of
            // the line).
            return !editingText && !selected.isEmpty && !selectionInTrash
        case #selector(duplicateSelection(_:)), #selector(duplicateExactly(_:)):
            return !editingText && !selected.isEmpty && !selectionInTrash
        case #selector(moveToTrashWithDeleteKey(_:)):
            return deleteKeyMovesToTrash && !selected.isEmpty && !selectionInTrash
        case #selector(putBack(_:)):
            return !editingText && !selected.isEmpty && Self.isTrashFolder(content.location.folderURL)
        case #selector(paste(_:)), #selector(moveItemsHere(_:)), #selector(pasteExactly(_:)):
            if case .folder = content.location { return !editingText && !placeInTrash && !filesOnPasteboard.isEmpty }
            return false
        case #selector(newFolder(_:)):
            if case .folder = content.location { return !editingText && !placeInTrash }
            return false
        case #selector(newFolderWithSelection(_:)):
            // Finder names what goes into the folder: one item by its name, several by their number.
            if selected.count == 1 {
                menuItem?.title = "New Folder with “\(selected[0].displayName)”"
            } else {
                menuItem?.title = selected.count > 1 ? "New Folder with Selection (\(selected.count) Items)" : "New Folder with Selection"
            }
            return !editingText && !selectionInTrash && Self.commonFolder(of: selected.map(\.url)) != nil
        case #selector(toggleFavoriteTag(_:)):
            guard let name = favoriteTagName(of: item) else { return false }
            // The tag row and its items say whether the selected items have the tag (all of them: on).
            menuItem?.title = name
            menuItem?.state = !selected.isEmpty && selected.allSatisfy { Self.has(name, $0) } ? .on : .off
            return !editingText && !selected.isEmpty
        case #selector(removeAllTags(_:)), #selector(editTags(_:)):
            return !editingText && !selected.isEmpty
        case #selector(getInfo(_:)), #selector(getSummaryInfo(_:)):
            return !selected.isEmpty || location.folderURL != nil
        case #selector(toggleInspector(_:)):
            menuItem?.title = services.info.isInspecting ? "Hide Inspector" : "Show Inspector"
            return services.info.isInspecting || !selected.isEmpty || location.folderURL != nil
        case #selector(openSelectionWith(_:)), #selector(alwaysOpenSelectionWith(_:)), #selector(openSelectionWithOther(_:)),
             #selector(alwaysOpenSelectionWithOther(_:)):
            return selected.contains { !$0.isFolder }
        case #selector(toggleViewOptions(_:)):
            menuItem?.title = ViewOptionsController.shared?.isShown == true ? "Hide View Options" : "Show View Options"
            return true
        case #selector(toggleFilingExclusion(_:)):
            let paths = filingExclusionPaths
            menuItem?.state = !paths.isEmpty && FilingExclusions.current().isSuperset(of: paths) ? .on : .off
            return !editingText && !paths.isEmpty
        case #selector(transcribeSelection(_:)):
            return !editingText && selected.contains { services.semanticSearch?.canTranscribe($0.url) == true }
        case #selector(compressSelection(_:)):
            menuItem?.title = Self.compressTitle(selected)
            return !editingText && !selectionInTrash && Self.commonFolder(of: selected.map(\.url)) != nil
        case #selector(deleteImmediately(_:)):
            return !editingText && !selected.isEmpty
        case #selector(showSearchCriteria(_:)):
            if case .savedSearch = location { return !editingText }
            return false
        case #selector(addToSidebar(_:)):
            return !editingText && sidebar.canAddFavorites && !itemsForSidebar.isEmpty
        case #selector(ejectVolume(_:)):
            // Finder's title: "Eject “Backup”"; plain "Eject", and off, when there is nothing to eject.
            guard let volume = volumeToEject else {
                menuItem?.title = "Eject"
                return false
            }
            menuItem?.title = "Eject “\(volume.name)”"
            return !editingText
        case #selector(downloadNow(_:)):
            return !editingText && selected.contains(where: Self.canDownload)
        case #selector(removeDownload(_:)):
            // "Remove Download", "Remove Downloads" (N153.4).
            menuItem?.title = selected.filter(Self.canRemoveDownload).count > 1 ? "Remove Downloads" : "Remove Download"
            return !editingText && selected.contains(where: Self.canRemoveDownload)
        default:
            return true
        }
    }
}
