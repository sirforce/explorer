import AppKit
import ExplorerCore
import ExplorerSystem
import SwiftUI

/// The settings in the Settings window: each a switch.
enum ExplorerSetting: Hashable, CaseIterable {
    case reopensWindows, hiddenFiles, returnOpens
    /// Explorer or Finder as the Mac's file viewer (asked once at the first launch, `FileViewerQuestion`).
    case fileViewer
    /// The yes given once to changing Finder's Favorites list.
    case sidebarFavorites
    /// Semantic Search reads pictures and videos by what they show (`SemanticSearchPictures`).
    case pictures
    /// Semantic Search transcribes sound files by itself (`SemanticSearchSound`).
    case transcribesSound
    case updates

    var title: String {
        switch self {
        case .reopensWindows: "Reopen windows from last time"
        case .hiddenFiles: "Show hidden files"
        case .returnOpens: "Return opens items, F2 renames"
        case .fileViewer: "Use Explorer as the default file viewer"
        case .sidebarFavorites: "Allow changes to Finder’s Favorites"
        case .pictures: "Find pictures and videos by what’s in them"
        case .transcribesSound: "Transcribe audio files automatically"
        case .updates: "Automatically check for updates"
        }
    }

    /// What the pointer resting on it says; nil for a switch whose title says it all.
    var help: String? {
        switch self {
        case .fileViewer: "Folders you open, and “Show in Finder” in other apps, go to Explorer. Folders follow from the next login."
        case .pictures: "Uses a second model, downloaded once (about 870 MB)."
        case .transcribesSound: "Off, songs and other audio files are found by their names. To transcribe some anyway, Control-click them and choose Transcribe for Semantic Search."
        default: nil
        }
    }
}

/// How the settings are laid out: in groups, as System Settings lays its own out, each under its title or
/// under none.
struct SettingsSection: Identifiable, Equatable {
    var title: String?
    var settings: [ExplorerSetting]
    var id: String { title ?? settings.first.map { "\($0)" } ?? "" }

    static let all: [SettingsSection] = [
        SettingsSection(title: nil, settings: [.reopensWindows, .hiddenFiles, .returnOpens, .updates]),
        SettingsSection(title: "Finder", settings: [.fileViewer, .sidebarFavorites]),
        SettingsSection(title: "Semantic Search", settings: [.pictures, .transcribesSound]),
    ]
}

/// The tabs of the Settings window, as Finder's settings has them: a toolbar of icons, one group to a tab.
enum SettingsTab: String, CaseIterable, Identifiable {
    case general = "General"
    case finder = "Finder"
    case semanticSearch = "Semantic Search"
    case filing = "Filing"

    var id: String { rawValue }

    /// The symbol in the toolbar.
    var symbol: String {
        switch self {
        case .general: "gearshape"
        case .finder: "macwindow"
        case .semanticSearch: "sparkle.magnifyingglass"
        case .filing: "tray.full"
        }
    }

    /// The group of switches it shows (`SettingsSection.title`, nil for the group without one); Filing shows
    /// its list instead (`showsSwitches` false).
    var sectionTitle: String? {
        switch self {
        case .general, .filing: nil
        case .finder: "Finder"
        case .semanticSearch: "Semantic Search"
        }
    }

    var showsSwitches: Bool { self != .filing }
}

/// One item left out of filing, as Settings lists it.
struct FilingExclusionRow: Identifiable, Equatable {
    /// Its path from the home ("Downloads/zyx").
    var path: String
    /// False when nothing is at that path any more (renamed, moved or deleted): it can be removed from the list.
    var exists: Bool
    var id: String { path }
}

/// Where the model that reads pictures is, when it is not simply in place.
enum PictureModelDownload: Equatable {
    /// On its way: how far, from 0 to 1.
    case downloading(Double)
    /// Held back because the connection costs (a phone's hotspot, Low Data Mode).
    case paused
    case failed
}

/// What the Settings window shows.
final class SettingsModel: ObservableObject {
    @Published var on: Set<ExplorerSetting> = []
    /// The settings that do not apply here, which are not shown, and the ones that cannot be changed.
    @Published var hidden: Set<ExplorerSetting> = []
    @Published var disabled: Set<ExplorerSetting> = []
    @Published var pictureModel: PictureModelDownload?
    /// What is left out of filing (`FilingExclusions`), in order; nil where there is no filing (the section is not
    /// shown).
    @Published var exclusions: [FilingExclusionRow]?

    /// The groups with a switch to show, each with the switches it shows.
    var sections: [SettingsSection] {
        SettingsSection.all.compactMap { section in
            let shown = section.settings.filter { !hidden.contains($0) }
            return shown.isEmpty ? nil : SettingsSection(title: section.title, settings: shown)
        }
    }
}

/// Explorer > Settings… (Command-comma): the few settings that are Explorer's own, and nothing else, in tabs
/// (`SettingsTab`): General, Finder, Semantic Search and Filing, each tab shown only where it applies.
///
/// Everything Finder has a setting for (what new windows show, folders in tabs, folders on top, the
/// warnings, extensions, the favourite tags, what the sidebar lists) is followed from Finder and changed
/// in Finder's settings: Explorer never writes those. This window holds the rest, as switches in groups,
/// the way System Settings lays its own out (it is drawn by the system's own grouped form, so it looks as
/// the system's settings do on whichever macOS it runs). The folders Semantic Search reads are not here:
/// they have a window of their own, behind that page's "Folders…" button (`SemanticFoldersWindowController`);
/// whether it reads pictures by what they show is, with a line under it while the model for that is on its
/// way or waits.
final class SettingsWindowController: NSObject {
    /// The one Settings window of the app.
    private(set) static var shared: SettingsWindowController?

    private let services: AppServices
    private(set) var window: ExplorerWindow?
    let model = SettingsModel()
    /// The tabs the window has, in order; set when it is made.
    private(set) var tabs: [SettingsTab] = []
    private var tabController: NSTabViewController?
    /// Hears from the search by meaning while the window is open.
    private var listening: Task<Void, Never>?
    private var closing: NSObjectProtocol?
    private var exclusionsChanged: NSObjectProtocol?

    init(services: AppServices) {
        self.services = services
        super.init()
        services.settings.observe(self) { [weak self] _ in self?.refresh() }
        exclusionsChanged = NotificationCenter.default.addObserver(forName: FilingExclusions.changed, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
    }

    /// Shows the app's Settings window, making it the first time.
    static func show(services: AppServices) {
        // (One per set of settings: the app has one; each test has its own.)
        if let current = shared, current.services.settings !== services.settings {
            current.window?.close()
            shared = nil
        }
        let controller = shared ?? SettingsWindowController(services: services)
        shared = controller
        controller.show()
    }

    func show() {
        let made = window == nil
        let window = self.window ?? makeWindow()
        self.window = window
        refresh()
        listen()
        if made {
            // Each tab sizes the window to what it shows (`fit`), and the window follows when a line comes or
            // goes or another tab is chosen.
            fit()
            window.center()
        }
        services.windows.show(window)
    }

    func isOn(_ setting: ExplorerSetting) -> Bool { model.on.contains(setting) }
    func shows(_ setting: ExplorerSetting) -> Bool { !model.hidden.contains(setting) }
    func isEnabled(_ setting: ExplorerSetting) -> Bool { !model.disabled.contains(setting) }

    /// The switches say what the settings are now.
    func refresh() {
        let settings = services.settings.current
        var on: Set<ExplorerSetting> = []
        var hidden: Set<ExplorerSetting> = []
        var disabled: Set<ExplorerSetting> = []
        if settings.reopensWindows { on.insert(.reopensWindows) }
        if settings.showsHiddenFiles { on.insert(.hiddenFiles) }
        if settings.returnOpens { on.insert(.returnOpens) }
        // The yes given once to changing Finder's Favorites list; switched off, Explorer asks again before
        // the next change. Greyed where the list cannot be changed at all.
        if services.store.object(forKey: SidebarFavorites.consentKey) as? Bool == true { on.insert(.sidebarFavorites) }
        if services.sidebarFavorites == nil { disabled.insert(.sidebarFavorites) }
        // Not shown where the setting can be neither told nor changed.
        let isExplorer = services.fileViewer.isExplorer
        if isExplorer == nil { hidden.insert(.fileViewer) }
        if isExplorer == true { on.insert(.fileViewer) }
        // Not shown where there is nothing to look for.
        if services.updates == nil { hidden.insert(.updates) }
        if services.updates?.checksAutomatically == true { on.insert(.updates) }
        // Not shown where there is no search by meaning.
        if services.semanticSearch == nil { hidden.insert(.pictures) }
        if services.semanticSearch?.readsPictures == true { on.insert(.pictures) }
        if services.semanticSearch?.canTranscribe != true { hidden.insert(.transcribesSound) }
        if services.semanticSearch?.transcribesSound == true { on.insert(.transcribesSound) }
        if model.on != on { model.on = on }
        if model.hidden != hidden { model.hidden = hidden }
        if model.disabled != disabled { model.disabled = disabled }
        if !on.contains(.pictures), model.pictureModel != nil { model.pictureModel = nil }
        let rows = services.filing?.asking.map { asking in
            FilingExclusions.current().sorted { $0.localizedStandardCompare($1) == .orderedAscending }.map { path in
                FilingExclusionRow(path: path, exists: FileManager.default.fileExists(atPath: asking.home.appendingPathComponent(path).path))
            }
        }
        if model.exclusions != rows { model.exclusions = rows }
    }

    /// Takes an item back into filing.
    func include(_ path: String) {
        include([path])
    }

    /// Takes items back into filing: the − button, Delete, or the context menu on the selected rows.
    func include(_ paths: Set<String>) {
        guard !paths.isEmpty else { return }
        FilingExclusions.set(Array(paths), excluded: false)
        refresh()
    }

    /// Takes back in every item that is no longer at its path: Remove Not Found.
    func removeMissing() {
        include(Set((model.exclusions ?? []).filter { !$0.exists }.map(\.path)))
    }

    /// The tab shown now.
    var selectedTab: SettingsTab? {
        guard let tabController, tabs.indices.contains(tabController.selectedTabViewItemIndex) else { return nil }
        return tabs[tabController.selectedTabViewItemIndex]
    }

    /// Shows a tab.
    func select(_ tab: SettingsTab) {
        guard let index = tabs.firstIndex(of: tab) else { return }
        tabController?.selectedTabViewItemIndex = index
        fit()
    }

    /// The window as large as the tab shown, its title the tab's name: kept where its top is, as a settings
    /// window grows and shrinks downward when another tab is chosen.
    func fit() {
        guard let window, let tabController, tabController.tabViewItems.indices.contains(tabController.selectedTabViewItemIndex),
              let child = tabController.tabViewItems[tabController.selectedTabViewItemIndex].viewController else { return }
        window.title = tabs[tabController.selectedTabViewItemIndex].rawValue
        child.view.layoutSubtreeIfNeeded()
        let size = child.view.fittingSize
        guard size.width > 0, size.height > 0 else { return }
        let frame = window.frameRect(forContentRect: NSRect(origin: .zero, size: size))
        var placed = window.frame
        placed.origin.y += placed.height - frame.height
        placed.size = frame.size
        if placed != window.frame { window.setFrame(placed, display: true, animate: window.isVisible) }
    }

    /// The Add… button: items at the top of Downloads or the Desktop, chosen in an Open panel, are left out of
    /// filing. Anything chosen elsewhere is not filing's to leave out, and is said to be so.
    func addExclusions() {
        guard let home = services.filing?.asking?.home, let window else { return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.treatsFilePackagesAsDirectories = false
        panel.directoryURL = home.appendingPathComponent("Downloads", isDirectory: true)
        panel.message = "Choose files or folders in Downloads or on the Desktop to leave out of Filing."
        panel.prompt = "Exclude"
        panel.beginSheetModal(for: window) { [weak self] response in
            MainActor.assumeIsolated {
                guard response == .OK, let self else { return }
                let paths = panel.urls.compactMap { FilingExclusions.path(of: $0, home: home) }
                if !paths.isEmpty { FilingExclusions.set(paths, excluded: true) }
                if paths.count < panel.urls.count { self.services.feedback.errorSound() }
                self.refresh()
            }
        }
    }

    /// Switches a setting, as its switch in the window does.
    func set(_ setting: ExplorerSetting, _ on: Bool) {
        switch setting {
        case .reopensWindows: services.settings.update { $0.reopensWindows = on }
        case .hiddenFiles: services.settings.update { $0.showsHiddenFiles = on }
        case .returnOpens: services.settings.update { $0.returnOpens = on }
        case .fileViewer:
            if on { services.fileViewer.makeExplorer() } else { services.fileViewer.restoreFinder() }
        case .pictures: SemanticSearchPictures.choose(on, services: services)
        case .transcribesSound: SemanticSearchSound.choose(on, services: services)
        case .updates: services.updates?.checksAutomatically = on
        case .sidebarFavorites:
            if on {
                services.store.set(true, forKey: SidebarFavorites.consentKey)
            } else {
                services.store.removeObject(forKey: SidebarFavorites.consentKey)
            }
        }
        refresh()
    }

    /// The model that reads pictures is asked for now, over whatever connection there is: the button
    /// beside a download that is paused or failed.
    func downloadPictureModel() {
        SemanticSearchPictures.choose(true, services: services)
        refresh()
    }

    /// What the search by meaning says of the model that reads pictures.
    func note(_ status: SemanticIndexStatus) {
        refresh()
        var download: PictureModelDownload?
        if model.on.contains(.pictures) {
            if let fraction = status.pictureModelDownload {
                download = .downloading(fraction)
            } else if status.pictureModelWaits {
                download = .paused
            } else if status.pictureModelDownloadFailed {
                download = .failed
            }
        }
        if model.pictureModel != download { model.pictureModel = download }
    }

    /// Follows the search by meaning for as long as the window is open.
    private func listen() {
        guard listening == nil, let search = services.semanticSearch else { return }
        let changes = search.changes()
        listening = Task { [weak self] in
            self?.note(await search.status())
            for await status in changes { self?.note(status) }
        }
    }

    private func makeWindow() -> ExplorerWindow {
        let window = ExplorerWindow(contentRect: NSRect(x: 0, y: 0, width: SettingsTabView.width, height: 240), styleMask: [.titled, .closable],
                                    backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.toolbarStyle = .preference
        refresh()
        // The tabs that apply here: Semantic Search where there is a search by meaning, Filing where there is
        // filing.
        tabs = SettingsTab.allCases.filter { tab in
            switch tab {
            case .general, .finder: true
            case .semanticSearch: services.semanticSearch != nil
            case .filing: services.filing?.asking != nil
            }
        }
        let tabController = SettingsTabsController()
        tabController.tabStyle = .toolbar
        tabController.chose = { [weak self] in self?.fit() }
        for tab in tabs {
            let view = SettingsTabView(tab: tab, model: model, set: { [weak self] in self?.set($0, $1) },
                                       download: { [weak self] in self?.downloadPictureModel() },
                                       include: { [weak self] in self?.include($0) }, add: { [weak self] in self?.addExclusions() },
                                       removeMissing: { [weak self] in self?.removeMissing() })
            let hosting = NSHostingController(rootView: view)
            hosting.title = tab.rawValue
            // (A line that comes or goes changes what the tab wants; the window follows it, `fit`.)
            hosting.sizingOptions = [.preferredContentSize]
            let item = NSTabViewItem(viewController: hosting)
            item.label = tab.rawValue
            item.image = NSImage(systemSymbolName: tab.symbol, accessibilityDescription: tab.rawValue)
            tabController.addTabViewItem(item)
        }
        self.tabController = tabController
        window.contentViewController = tabController
        window.title = tabs.first?.rawValue ?? "Settings"
        closing = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.listening?.cancel()
                self?.listening = nil
            }
        }
        return window
    }
}

/// The tab controller of the Settings window: says when another tab is chosen, or the tab shown wants another
/// size, so that the window takes its size.
private final class SettingsTabsController: NSTabViewController {
    var chose: (() -> Void)?

    override func tabView(_ tabView: NSTabView, didSelect tabViewItem: NSTabViewItem?) {
        super.tabView(tabView, didSelect: tabViewItem)
        chose?()
    }

    override func preferredContentSizeDidChange(for viewController: NSViewController) {
        super.preferredContentSizeDidChange(for: viewController)
        chose?()
    }
}

/// One tab's contents: the system's grouped form, a switch to a line; or Filing's list of what is excluded.
private struct SettingsTabView: View {
    static let width: CGFloat = 460

    let tab: SettingsTab
    @ObservedObject var model: SettingsModel
    let set: (ExplorerSetting, Bool) -> Void
    let download: () -> Void
    let include: (Set<String>) -> Void
    let add: () -> Void
    let removeMissing: () -> Void

    var body: some View {
        if tab.showsSwitches {
            Form {
                if let section = model.sections.first(where: { $0.title == tab.sectionTitle }) {
                    Section {
                        ForEach(section.settings, id: \.self) { setting in
                            line(for: setting)
                            if setting == .pictures, let state = model.pictureModel { line(for: state) }
                        }
                    }
                }
            }
            .formStyle(.grouped)
            .scrollDisabled(true)
            .fixedSize(horizontal: false, vertical: true)
            .frame(width: Self.width)
        } else {
            FilingExclusionsView(rows: model.exclusions ?? [], include: include, add: add, removeMissing: removeMissing)
        }
    }

    @ViewBuilder private func line(for setting: ExplorerSetting) -> some View {
        let toggle = Toggle(setting.title, isOn: Binding(get: { model.on.contains(setting) }, set: { set(setting, $0) }))
            .disabled(model.disabled.contains(setting))
        if let help = setting.help { toggle.help(help) } else { toggle }
    }

    /// The line under the switch for pictures while the model for it is not in place.
    @ViewBuilder private func line(for state: PictureModelDownload) -> some View {
        switch state {
        case .downloading(let fraction):
            LabeledContent("Downloading model…") {
                ProgressView(value: min(max(fraction, 0), 1)).frame(width: 120)
                Text("\(Int(fraction * 100))%").monospacedDigit().foregroundStyle(.secondary)
            }
        case .paused:
            LabeledContent("Download paused on this connection") { Button("Download Now", action: download) }
        case .failed:
            LabeledContent("Couldn’t download the model") { Button("Try Again", action: download) }
        }
    }
}

/// The Filing tab: everything excluded from filing in a table of its own size, however long the list grows. A
/// field filters it; rows can be chosen several at a time and taken back in with −, Delete or the context menu;
/// + adds more; Remove Not Found takes back in what is no longer at its path.
private struct FilingExclusionsView: View {
    static let width: CGFloat = 560
    static let tableHeight: CGFloat = 320

    let rows: [FilingExclusionRow]
    let include: (Set<String>) -> Void
    let add: () -> Void
    let removeMissing: () -> Void

    @State private var selection = Set<String>()
    @State private var filter = ""

    private var shown: [FilingExclusionRow] {
        let words = filter.trimmingCharacters(in: .whitespaces)
        return words.isEmpty ? rows : rows.filter { $0.path.localizedCaseInsensitiveContains(words) }
    }

    private var missing: Int { rows.filter { !$0.exists }.count }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Items excluded from Filing are never read, sent to the model or counted. Exclude an item in Downloads or on the Desktop with +, or by right-clicking it and choosing Exclude from Filing.")
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            TextField("Filter", text: $filter, prompt: Text("Filter \(rows.count) excluded item\(rows.count == 1 ? "" : "s")"))
                .textFieldStyle(.roundedBorder)
            Table(shown, selection: $selection) {
                TableColumn("Item") { row in
                    Text(row.path).lineLimit(1).truncationMode(.middle).foregroundStyle(row.exists ? .primary : .secondary)
                }
                TableColumn("Status") { row in
                    if !row.exists { Text("Not found").foregroundStyle(.secondary).help("Renamed, moved or deleted") }
                }
                .width(90)
            }
            .contextMenu(forSelectionType: String.self) { chosen in
                Button("Include in Filing Again") { include(chosen) }
            }
            .onDeleteCommand { include(selection) }
            .overlay {
                if rows.isEmpty {
                    ContentUnavailableView("Nothing Excluded", systemImage: "tray",
                                           description: Text("Everything in Downloads and on the Desktop can be filed."))
                } else if shown.isEmpty {
                    ContentUnavailableView.search(text: filter)
                }
            }
            .frame(height: Self.tableHeight)
            HStack(spacing: 4) {
                Button(action: add) { Image(systemName: "plus").frame(width: 20, height: 18) }
                    .help("Exclude items in Downloads or on the Desktop")
                    .accessibilityLabel("Exclude Items")
                Button { include(selection) } label: { Image(systemName: "minus").frame(width: 20, height: 18) }
                    .disabled(selection.isEmpty)
                    .help("Include the selected items in Filing again")
                    .accessibilityLabel("Include Selected Items Again")
                Spacer()
                Button("Remove Not Found (\(missing))", action: removeMissing)
                    .disabled(missing == 0)
                    .help("Take items that were renamed, moved or deleted off the list")
            }
        }
        .padding(20)
        .frame(width: Self.width)
        .onChange(of: rows) { _, now in selection.formIntersection(now.map(\.path)) }
    }
}
