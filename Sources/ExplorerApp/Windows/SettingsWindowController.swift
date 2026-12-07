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

/// Explorer > Settings… (Command-comma): the few settings that are Explorer's own, and nothing else.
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
            // Sized once the switches that do not apply here are left out (`refresh`): the window is as
            // tall as what it shows, and follows when a line comes or goes.
            window.layoutIfNeeded()
            if let content = window.contentView { window.setContentSize(content.fittingSize) }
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
            FilingExclusions.current().sorted().map { path in
                FilingExclusionRow(path: path, exists: FileManager.default.fileExists(atPath: asking.home.appendingPathComponent(path).path))
            }
        }
        if model.exclusions != rows { model.exclusions = rows }
    }

    /// Takes an item back into filing: the remove button on its row.
    func include(_ path: String) {
        FilingExclusions.set([path], excluded: false)
        refresh()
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
        let window = ExplorerWindow(contentRect: NSRect(x: 0, y: 0, width: SettingsView.width, height: 240), styleMask: [.titled, .closable],
                                    backing: .buffered, defer: true)
        window.title = "Explorer Settings"
        window.isReleasedWhenClosed = false
        let view = SettingsView(model: model, set: { [weak self] in self?.set($0, $1) }, download: { [weak self] in self?.downloadPictureModel() },
                                include: { [weak self] in self?.include($0) }, add: { [weak self] in self?.addExclusions() })
        let hosting = NSHostingController(rootView: view)
        // (The window is as tall as the form, and follows it when a line comes or goes.)
        hosting.sizingOptions = [.preferredContentSize]
        window.contentViewController = hosting
        closing = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.listening?.cancel()
                self?.listening = nil
            }
        }
        return window
    }
}

/// The window's contents: the system's grouped form, a switch to a line.
private struct SettingsView: View {
    static let width: CGFloat = 460

    @ObservedObject var model: SettingsModel
    let set: (ExplorerSetting, Bool) -> Void
    let download: () -> Void
    let include: (String) -> Void
    let add: () -> Void

    var body: some View {
        Form {
            ForEach(model.sections) { section in
                Section {
                    ForEach(section.settings, id: \.self) { setting in
                        line(for: setting)
                        if setting == .pictures, let state = model.pictureModel { line(for: state) }
                    }
                } header: {
                    if let title = section.title { Text(title) }
                }
            }
            if let exclusions = model.exclusions { filing(exclusions) }
        }
        .formStyle(.grouped)
        .scrollDisabled(true)
        .fixedSize(horizontal: false, vertical: true)
        .frame(width: Self.width)
    }

    @ViewBuilder private func line(for setting: ExplorerSetting) -> some View {
        let toggle = Toggle(setting.title, isOn: Binding(get: { model.on.contains(setting) }, set: { set(setting, $0) }))
            .disabled(model.disabled.contains(setting))
        if let help = setting.help { toggle.help(help) } else { toggle }
    }

    /// Filing: what is left out of it, each with a button that takes it back in, and Add… for more.
    @ViewBuilder private func filing(_ rows: [FilingExclusionRow]) -> some View {
        Section {
            if rows.isEmpty {
                Text("Nothing is excluded. Right-click an item in Downloads or on the Desktop and choose Exclude from Filing, or use Add…")
                    .foregroundStyle(.secondary)
            }
            ForEach(rows) { row in
                LabeledContent {
                    Button { include(row.path) } label: { Image(systemName: "minus.circle") }
                        .buttonStyle(.borderless)
                        .help("Include in Filing again")
                        .accessibilityLabel("Include \(row.path) in Filing again")
                } label: {
                    Text(row.path).lineLimit(1).truncationMode(.middle)
                    if !row.exists { Text("Not found: renamed, moved or deleted") }
                }
            }
            HStack {
                Spacer()
                Button("Add…", action: add)
            }
        } header: {
            Text("Excluded from Filing")
        } footer: {
            Text("Excluded items are never read, sent to the model or counted.").foregroundStyle(.secondary)
        }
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
