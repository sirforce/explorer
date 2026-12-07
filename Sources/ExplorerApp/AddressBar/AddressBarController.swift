import AppKit
import ExplorerCore
import ExplorerSystem
import UniformTypeIdentifiers

/// What the address bar asks of whoever owns it (the browser window).
@MainActor public protocol AddressBarDelegate: AnyObject {
    /// Return was pressed on something that exists: a folder to open, or a file to select in its folder.
    func addressBar(_ addressBar: AddressBarController, didCommit destination: Paths.Destination)
    /// Editing was given up (Esc): the keyboard should go back to the files.
    func addressBarDidCancel(_ addressBar: AddressBarController)
    /// Return was pressed on a place's name ("Downloads", "Recents", "Recycle Bin") that is not a folder
    /// inside the one shown.
    func addressBar(_ addressBar: AddressBarController, didCommitPlace place: NamedPlace)
    /// Return was pressed on a server's address ("smb://nas.local/Share"): Connect to Server.
    func addressBar(_ addressBar: AddressBarController, didCommitServer url: URL)
}

extension AddressBarDelegate {
    public func addressBar(_ addressBar: AddressBarController, didCommitPlace place: NamedPlace) {}
    public func addressBar(_ addressBar: AddressBarController, didCommitServer url: URL) {}
}

/// The address bar: always shows the full path of the folder in the window as text, and can be typed into.
///
/// Not being edited, it shows the path (cut at its left end when it does not fit) or, for a place that is
/// not a folder, the place's name, or the whole path of the one item selected there. Selecting it (a click, a shortcut, the Tab key) puts the whole path in
/// the field with the insertion point at its end. While typing, the folder typed so far is listed under the
/// field; Tab takes the highlighted (or first) suggestion, Down and Up move the highlight, Return goes
/// there, Esc closes the list and then gives up.
public final class AddressBarController: NSObject, NSTextFieldDelegate {
    /// What the bar shows when it is not being edited.
    public enum Content: Equatable {
        /// A folder, by its path.
        case path(String)
        /// A place that is not a folder (Recents, a search), by its name.
        case place(String)
        /// The one item selected in a place that is not a folder, by its whole path: the items of such a
        /// place come from folders all over the disk, and the path is what says where this one is. Selected
        /// for editing, the bar holds that path; Return then goes to the item in its folder.
        case item(String, isFolder: Bool)

        /// The path shown, for a folder and for an item.
        var shownPath: String? {
            switch self {
            case .path(let path), .item(let path, _): return Paths.display(path)
            case .place: return nil
            }
        }
    }

    public var content: Content = .path("/") {
        didSet { if !isEditing { showContent() } }
    }

    public weak var delegate: (any AddressBarDelegate)?
    public let view = AddressBarView()
    public private(set) var isEditing = false
    /// True for a moment after Return on a path that does not exist.
    public private(set) var isShowingError = false
    /// Makes the error sound when Return or Tab cannot do anything (silent in tests).
    private let feedback: any UserFeedback

    let panel = SuggestionPanel()
    private(set) var suggestions: [PathSuggestion] = []
    private let completer = PathCompleter()
    /// One lookup at a time, off the main thread: a slow volume delays suggestions, never typing.
    private let lookups = DispatchQueue(label: "com.ferree.explorer.address-bar", qos: .userInitiated)
    /// Where the folder's icon comes from (read off the main thread, see `PathIcons`).
    private let icons: PathIcons
    /// The reading of the shown folder's own icon; tests wait for it.
    private(set) var iconLoad: Task<Void, Never>?
    /// Raised on every change, so the answer to an older lookup is dropped when it arrives.
    private var generation = 0
    /// The folders opened last, newest first (Go > Recent Folders): offered while the field is empty.
    public var recentFolders: () -> [URL] = { [] }
    /// Where a place that is a folder is (Downloads, iCloud Drive…), for its suggestion; nil for the others.
    public var placeFolder: (NamedPlace) -> URL? = { _ in nil }

    var field: AddressField { view.field }

    public convenience init(feedback: any UserFeedback) {
        self.init(feedback: feedback, icons: .shared)
    }

    init(feedback: any UserFeedback, icons: PathIcons) {
        self.feedback = feedback
        self.icons = icons
        super.init()
        panel.icons = icons
        field.delegate = self
        field.willBeginEditing = { [weak self] in self?.prepareForEditing() }
        field.didBeginEditing = { [weak self] in self?.editingBegan() }
        panel.onPick = { [weak self] row in self?.take(row, thenGo: true) }
        view.proxyIcon.onClick = { [weak self] in self?.beginEditing() }
        view.proxyIcon.menuProvider = { [weak self] in self?.enclosingFoldersMenu() }
        showContent()
    }

    // MARK: Showing

    private func showContent() {
        switch content {
        case .path(let path):
            let shown = Paths.display(path)
            field.stringValue = shown
            field.textColor = .labelColor
            // The plain folder at once, the folder's own icon when it has been read (the disk is never
            // read here: this runs on every change of place).
            view.icon = icons.immediate(for: shown, isFolder: true)
            view.proxyIcon.url = URL(fileURLWithPath: shown, isDirectory: true)
            loadOwnIcon(of: shown)
        case .item(let path, let isFolder):
            let shown = Paths.display(path)
            field.stringValue = shown
            field.textColor = .labelColor
            // The plain icon of a file or a folder at once, the item's own when it has been read.
            view.icon = icons.immediate(for: shown, isFolder: isFolder)
            view.proxyIcon.url = URL(fileURLWithPath: shown, isDirectory: isFolder)
            loadOwnIcon(of: shown)
        case .place(let name):
            iconLoad?.cancel()
            iconLoad = nil
            field.stringValue = name
            field.textColor = .secondaryLabelColor
            view.icon = nil
            view.proxyIcon.url = nil
        }
    }

    private func loadOwnIcon(of path: String) {
        iconLoad?.cancel()
        iconLoad = nil
        guard !icons.hasOwnIcon(for: path) else { return }
        iconLoad = Task { [weak self, icons] in
            guard let own = await icons.own(for: path), !Task.isCancelled, let self else { return }
            // Still what is shown?
            guard self.content.shownPath == path else { return }
            self.view.icon = own
        }
    }

    // MARK: The enclosing folders

    /// The menu a Command-click or a right-click on the icon shows: the folder shown, then each folder
    /// that encloses it, nearest first, down to the top of the disk (as a Command-click on a window's
    /// title lists them). Choosing one goes there. For the item selected in a place that is not a folder:
    /// the folders that enclose the item, its own first. Nil at the top of the disk and for a place's
    /// name: there is nothing to list.
    public func enclosingFoldersMenu() -> NSMenu? {
        guard let path = content.shownPath else { return nil }
        var parts = (path as NSString).pathComponents     // "/", "Users", "name", …
        guard parts.first == "/", parts.count > 1 else { return nil }
        if case .item = content { parts.removeLast() }
        let menu = NSMenu(title: "Enclosing Folders")
        menu.autoenablesItems = false
        // The plain folder icon: each folder's own would have to be read from disk while the menu opens.
        let icon = NSWorkspace.shared.icon(for: .folder).copy() as? NSImage
        icon?.size = NSSize(width: 16, height: 16)
        while !parts.isEmpty {
            let folder = parts.count == 1 ? "/" : "/" + parts.dropFirst().joined(separator: "/")
            let item = NSMenuItem(title: parts[parts.count - 1], action: #selector(enclosingFolderChosen(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = folder
            item.image = icon
            menu.addItem(item)
            parts.removeLast()
        }
        return menu
    }

    @objc private func enclosingFolderChosen(_ sender: NSMenuItem) {
        guard let folder = sender.representedObject as? String else { return }
        if isEditing { endEditing() }
        delegate?.addressBar(self, didCommit: .folder(folder))
    }

    /// The folder that relative paths are taken from.
    private var basePath: String? {
        if case .path(let path) = content { return Paths.display(path) }
        return nil
    }

    // MARK: Editing

    /// Gives the address bar the keyboard, with the insertion point at the end of the full path. With
    /// `replacingTextWith`, the field starts from that text instead (typing "/" or "~" in the file view).
    public func beginEditing(replacingTextWith text: String? = nil) {
        guard let window = view.window else { return }
        if !isEditing, !window.makeFirstResponder(field) { return }
        if let text, let editor = field.currentEditor() {
            editor.string = text
            field.moveInsertionPointToEnd()
            updateSuggestions()
        } else {
            field.moveInsertionPointToEnd()
        }
    }

    /// Before the field editor goes in: the full path, in a field that scrolls instead of truncating.
    private func prepareForEditing() {
        guard !isEditing else { return }
        field.cell?.isScrollable = true
        field.lineBreakMode = .byClipping
        field.textColor = .labelColor
        field.stringValue = content.shownPath ?? ""
    }

    private func editingBegan() {
        guard !isEditing else { return }
        isEditing = true
        generation += 1
        completer.reset()
        view.isEditing = true
    }

    /// Back to showing the current place. Safe to call at any time.
    private func endEditing() {
        guard isEditing else { return }
        isEditing = false
        generation += 1
        hideSuggestions()
        if field.currentEditor() != nil {
            field.abortEditing()
            view.window?.makeFirstResponder(nil)
        }
        field.cell?.isScrollable = false
        field.lineBreakMode = .byTruncatingHead
        view.isEditing = false
        showContent()
    }

    public func controlTextDidEndEditing(_ obj: Notification) {
        endEditing()
    }

    private func cancel() {
        endEditing()
        delegate?.addressBarDidCancel(self)
    }

    // MARK: Keys

    public func controlTextDidChange(_ obj: Notification) {
        updateSuggestions()
    }

    public func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        switch commandSelector {
        case #selector(NSResponder.insertNewline(_:)):
            commit()
        case #selector(NSResponder.cancelOperation(_:)):
            if suggestions.isEmpty { cancel() } else { hideSuggestions() }
        case #selector(NSResponder.insertTab(_:)):
            if suggestions.isEmpty { feedback.errorSound() } else { take(panel.highlightedRow ?? 0, thenGo: false) }
        case #selector(NSResponder.insertBacktab(_:)):
            break
        case #selector(NSResponder.moveDown(_:)):
            if suggestions.isEmpty {
                updateSuggestions()
            } else {
                panel.highlightedRow = min((panel.highlightedRow ?? -1) + 1, suggestions.count - 1)
                announceHighlighted()
            }
        case #selector(NSResponder.moveUp(_:)):
            guard !suggestions.isEmpty else { return false }
            if let row = panel.highlightedRow { panel.highlightedRow = row > 0 ? row - 1 : nil }
            announceHighlighted()
        default:
            return false
        }
        return true
    }

    /// What VoiceOver was last told about the list. The list never has the keyboard (typing stays in the
    /// bar), so VoiceOver would say nothing when the highlight moves: it is told the suggestion's name,
    /// whether it is a folder, and its place in the list.
    private(set) var lastAnnouncement: String?

    private func announceHighlighted() {
        guard let row = panel.highlightedRow, suggestions.indices.contains(row) else { return }
        let suggestion = suggestions[row]
        let words = suggestion.name + (suggestion.isFolder ? ", folder" : "") + ", \(row + 1) of \(suggestions.count)"
        lastAnnouncement = words
        NSAccessibility.post(element: field, notification: .announcementRequested,
                             userInfo: [.announcement: words, .priority: NSAccessibilityPriorityLevel.high.rawValue])
    }

    // MARK: Suggestions

    private func updateSuggestions() {
        guard isEditing, let editor = field.currentEditor() else { return }
        generation += 1
        let asked = generation
        let text = editor.string
        // Suggestions complete what is being typed at the end of the path only.
        guard editor.selectedRange.location == (text as NSString).length else {
            hideSuggestions()
            return
        }
        // An empty field offers the folders opened last.
        if text.isEmpty {
            let recents = recentFolders().prefix(12).map { url in
                PathSuggestion(name: url.path, isFolder: true, path: url.path, completion: url.path == "/" ? "/" : url.path + "/")
            }
            show(Array(recents), askedAt: asked)
            return
        }
        let base = basePath
        // Places by name ("Downl" offers Downloads), after what the folder shown holds.
        let places = NamedPlace.matching(text).map { place -> PathSuggestion in
            if let folder = placeFolder(place) {
                return PathSuggestion(name: place.name, isFolder: true, path: folder.path, completion: folder.path + "/")
            }
            return PathSuggestion(name: place.name, isFolder: true, path: PathIcons.placePrefix + place.rawValue, completion: place.name)
        }
        lookups.async { [weak self, completer] in
            let found = completer.suggestions(for: text, base: base)
            let shownNames = Set(found.map { $0.name.lowercased() })
            let all = found + places.filter { !shownNames.contains($0.name.lowercased()) }
            Task { @MainActor in self?.show(Array(all.prefix(12)), askedAt: asked) }
        }
    }

    private func show(_ found: [PathSuggestion], askedAt asked: Int) {
        guard isEditing, asked == generation, let window = view.window else { return }
        suggestions = found
        if found.isEmpty {
            panel.hide()
        } else {
            // The list hangs where it always has: just under the toolbar's capsule (the bar fills the
            // capsule now, and the list keeps the 4 points it has under a bar that draws its own).
            let extra = view.drawsCapsule || view.isInBottomBar ? 0 : (AddressBarView.toolbarHeight - AddressBarView.ownHeight) / 2
            let anchor = view.bounds.insetBy(dx: 0, dy: min(extra, view.bounds.height / 4))
            // (At the foot of the window the list opens above the bar: under it there is the status bar,
            // and then the window's edge.)
            panel.show(found, under: window.convertToScreen(view.convert(anchor, to: nil)), of: window, above: view.isInBottomBar)
        }
    }

    private func hideSuggestions() {
        suggestions = []
        panel.hide()
    }

    /// Puts a suggestion's text into the field. A folder keeps its "/" so its own contents are offered next.
    private func take(_ row: Int, thenGo: Bool) {
        guard suggestions.indices.contains(row), let editor = field.currentEditor() else { return }
        editor.string = suggestions[row].completion
        field.moveInsertionPointToEnd()
        if thenGo {
            hideSuggestions()
            commit()
        } else {
            updateSuggestions()
        }
    }

    // MARK: Going there

    private func commit() {
        guard isEditing, let editor = field.currentEditor() else { return }
        let text: String
        if let row = panel.highlightedRow, suggestions.indices.contains(row) {
            text = suggestions[row].completion
        } else {
            text = editor.string
        }
        // A server's address goes to Connect to Server.
        if ServerAddress.isServerAddress(text), let url = ServerAddress.url(text) {
            endEditing()
            delegate?.addressBar(self, didCommitServer: url)
            return
        }
        generation += 1
        let asked = generation
        let base = basePath
        lookups.async { [weak self] in
            let destination = Paths.destination(text, base: base)
            // Nothing by that path: a place's name ("Downloads", "Recycle Bin").
            let place = destination == nil ? NamedPlace.named(text) : nil
            Task { @MainActor in self?.finishCommit(destination, place: place, askedAt: asked) }
        }
    }

    private func finishCommit(_ destination: Paths.Destination?, place: NamedPlace? = nil, askedAt asked: Int) {
        guard isEditing, asked == generation else { return }
        if let destination {
            endEditing()
            delegate?.addressBar(self, didCommit: destination)
        } else if let place {
            endEditing()
            delegate?.addressBar(self, didCommitPlace: place)
        } else {
            showError()
        }
    }

    /// Nothing exists at what was typed: stay in the field, ring it red for a moment.
    private func showError() {
        hideSuggestions()
        feedback.errorSound()
        isShowingError = true
        view.showsError = true
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(800))
            self?.isShowingError = false
            self?.view.showsError = false
        }
    }
}

/// The address bar's view: the folder's icon, then the path field.
/// The part of the address bar around its text field (the strips above and below the text are this view).
/// A press on it goes on to the bar, which treats it as a press on the text at that place; it is never a
/// drag of the window (see `AddressBarView.mouseDownCanMoveWindow`).
final class AddressBarPadding: NSView {
    override var mouseDownCanMoveWindow: Bool { false }
}

public final class AddressBarView: NSView {
    let field = AddressField(string: "")
    /// The folder's icon, which also stands for the folder: it can be dragged and lists the enclosing
    /// folders.
    let proxyIcon = ProxyIconView()
    private var iconView: ProxyIconView { proxyIcon }
    /// Cuts the field off where its text begins. A text field is two points wider on each side than its
    /// text (the room the text system leaves beside a line), and while a long path is being edited the
    /// part scrolled out to the left would show in that strip, right beside the icon.
    private let fieldClip: NSView = AddressBarPadding()

    /// How far from the bar's left edge the icon starts.
    static let iconInset: CGFloat = 10
    /// How far from the bar's left edge the text starts when there is no icon (a place that is not a folder):
    /// clear of the round end.
    static let textInset: CGFloat = 14
    /// The room between the icon and the text.
    static let iconGap: CGFloat = 6
    /// How far from the bar's right edge the text ends.
    static let trailingInset: CGFloat = 10

    var icon: NSImage? {
        get { iconView.image }
        set {
            iconView.image = newValue
            // Without an icon the (empty) icon view moves left, so that the text starts at `textInset`.
            iconLeading.constant = newValue == nil ? Self.textInset - Self.iconGap - 16 : Self.iconInset
        }
    }

    var isEditing = false { didSet { needsDisplay = true } }
    var showsError = false { didSet { needsDisplay = true } }
    private var iconLeading: NSLayoutConstraint!

    public override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        field.isBordered = false
        field.isBezeled = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = .systemFont(ofSize: NSFont.systemFontSize)
        field.lineBreakMode = .byTruncatingHead
        field.maximumNumberOfLines = 1
        field.cell?.usesSingleLineMode = true
        field.cell?.wraps = false
        field.cell?.isScrollable = false
        field.placeholderString = "Type a path"
        field.setAccessibilityLabel("Address")
        // A path that does not fit is cut at its left end; hovering shows all of it.
        field.allowsExpansionToolTips = true
        field.translatesAutoresizingMaskIntoConstraints = false
        fieldClip.clipsToBounds = true
        fieldClip.translatesAutoresizingMaskIntoConstraints = false
        iconView.imageScaling = .scaleProportionallyUpOrDown
        iconView.isEditable = false
        iconView.setAccessibilityLabel("Folder")
        iconView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(iconView)
        addSubview(fieldClip)
        fieldClip.addSubview(field)
        iconLeading = iconView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: Self.textInset - Self.iconGap - 16)
        // The field's own edges (as Auto Layout sees them) are where its text begins and ends. The clip
        // starts exactly there on the left, and on the right reaches as far as the field itself does, so
        // that the insertion point after the last character is never cut.
        let sideRoom = field.alignmentRectInsets.right
        // Just below required, so that `clearOfTheCorner` can hold the field short of it.
        let fieldEnd = fieldClip.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -Self.trailingInset + sideRoom)
        fieldEnd.priority = NSLayoutConstraint.Priority(NSLayoutConstraint.Priority.required.rawValue - 1)
        NSLayoutConstraint.activate([
            iconLeading,
            iconView.centerYAnchor.constraint(equalTo: centerYAnchor),
            iconView.widthAnchor.constraint(equalToConstant: 16),
            iconView.heightAnchor.constraint(equalToConstant: 16),
            fieldClip.leadingAnchor.constraint(equalTo: iconView.trailingAnchor, constant: Self.iconGap),
            fieldEnd,
            fieldClip.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -Self.trailingInset + sideRoom),
            fieldClip.topAnchor.constraint(equalTo: topAnchor),
            fieldClip.bottomAnchor.constraint(equalTo: bottomAnchor),
            field.leadingAnchor.constraint(equalTo: fieldClip.leadingAnchor),
            field.trailingAnchor.constraint(equalTo: fieldClip.trailingAnchor, constant: -sideRoom),
            field.centerYAnchor.constraint(equalTo: fieldClip.centerYAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    /// The bar's height where it draws its own capsule, and in a toolbar. There the capsule is the toolbar's
    /// glass one, which is 36 points tall whatever is in it; a bar 28 points tall sat in its middle, and a
    /// click in the 4 points above or below it landed on the toolbar and did nothing. So in a toolbar the bar
    /// is as tall as the capsule, and every click in the capsule is the bar's.
    static let ownHeight: CGFloat = 28
    static let toolbarHeight: CGFloat = 36
    /// Along the foot of the window the bar is as tall as Finder's path bar, whose place it takes there
    /// (28 points, read off a picture of a Finder window's last 75 points, 2026-11-27), and its text a
    /// size smaller than in the toolbar (Finder's path bar is written smaller still, at 11 points, but
    /// this is text to be typed in).
    static let bottomHeight: CGFloat = PathBarController.height
    static let bottomTextSize: CGFloat = 12

    public override var intrinsicContentSize: NSSize {
        if isInBottomBar { return NSSize(width: NSView.noIntrinsicMetric, height: Self.bottomHeight) }
        return NSSize(width: NSView.noIntrinsicMetric, height: drawsCapsule ? Self.ownHeight : Self.toolbarHeight)
    }

    /// Along the foot of the window the bar runs into the window's lower right corner, which belongs to the
    /// window: macOS resizes the window from there. A text field brings a pointer of its own (the I-beam,
    /// and the field editor's while the path is being edited), and where it reaches into that corner the
    /// pointer does not change to the window's resize arrows. So there the field ends where the system's
    /// corner-adapted safe area ends (`NSView.LayoutRegion`), which is the window's corner radius from its
    /// edge; where the bar ends short of a corner (a preview pane beside it, a full-screen window) that
    /// leaves the field as it is.
    private lazy var clearOfTheCorner: NSLayoutConstraint = fieldClip.trailingAnchor.constraint(
        lessThanOrEqualTo: layoutGuide(for: .safeArea(cornerAdaptation: .horizontal)).trailingAnchor)

    /// True while the bar stands along the foot of the window (`AddressBarAccessoryController`) instead of
    /// in the toolbar: no capsule, the smaller text, the list of suggestions opens above it, and the text
    /// keeps out of the window's corner (`clearOfTheCorner`).
    public var isInBottomBar = false {
        didSet {
            guard isInBottomBar != oldValue else { return }
            field.font = .systemFont(ofSize: isInBottomBar ? Self.bottomTextSize : NSFont.systemFontSize)
            field.staysOutOfTheKeyLoop = isInBottomBar
            clearOfTheCorner.isActive = isInBottomBar
            needsDisplay = true
            invalidateIntrinsicContentSize()
        }
    }

    /// The bar draws its own capsule (the one outline around the icon and the text): a quiet fill, and a red
    /// ring for a moment when a typed path does not exist. Nothing is drawn for having the keyboard: no focus
    /// ring; the insertion point shows where typing goes.
    public var drawsCapsule = true {
        didSet {
            needsDisplay = true
            invalidateIntrinsicContentSize()
        }
    }

    public override func draw(_ dirtyRect: NSRect) {
        // (Along the foot of the window the bar is a plain strip: its ring is a box with soft corners.)
        let radius = isInBottomBar ? 6 : bounds.height / 2
        if drawsCapsule, !isInBottomBar {
            let capsule = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: radius - 0.5, yRadius: radius - 0.5)
            NSColor.quaternarySystemFill.setFill()
            capsule.fill()
            NSColor.separatorColor.setStroke()
            capsule.lineWidth = 1
            capsule.stroke()
        }
        guard showsError else { return }
        let ring = NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 1), xRadius: radius - 1, yRadius: radius - 1)
        ring.lineWidth = 2
        NSColor.systemRed.setStroke()
        ring.stroke()
    }

    /// A press anywhere in the bar is the bar's, never a drag of the window. A view that is not opaque says
    /// by default that a press on it may move the window, and in a toolbar that makes it part of the area the
    /// window is dragged by: the press then never reaches the view at all. That is why a click on the strips
    /// above and below the text did nothing in the real window while every test (which hands the press to the
    /// view directly) passed. The strip beside the text (`AddressBarPadding`) and the icon say the same.
    public override var mouseDownCanMoveWindow: Bool { false }

    /// A click on the padding starts editing too (the icon has clicks of its own). While the bar is being
    /// edited, it puts the insertion point where it points in the text: a click above or below the line
    /// counts as on it, one beside the text as at that end.
    public override func mouseDown(with event: NSEvent) {
        guard let editor = field.currentEditor() as? NSTextView else {
            window?.makeFirstResponder(field)
            return
        }
        let seen = editor.visibleRect
        var point = editor.convert(event.locationInWindow, from: nil)
        point.y = seen.midY
        point.x = min(max(point.x, seen.minX), seen.maxX)
        editor.selectedRange = NSRange(location: editor.characterIndexForInsertion(at: point), length: 0)
    }
}
