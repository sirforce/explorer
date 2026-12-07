import AppKit
import ExplorerCore
import ExplorerSystem

/// Changes to Finder's Favorites made from Explorer: Add to Sidebar, Remove from Sidebar, a favourite
/// dragged to another place among the favourites, files dragged in between them.
///
/// The list is Finder's own, and what changes in it changes in Finder's sidebar and in the sidebar of
/// every app's Open and Save windows too. So the first time, the user is asked once whether Explorer may
/// do that (`consentQuestion`); a yes is remembered, a no changes nothing and is asked again next time.
/// Explorer's own sidebar hears of each change from the list itself, like any other change to it.
@MainActor final class SidebarFavorites {
    /// Where the user's yes is remembered.
    static let consentKey = "MayChangeFindersSidebar"
    /// What a favourite's row carries while it is dragged within the sidebar: its entry's identifier.
    static let dragType = NSPasteboard.PasteboardType("com.ferree.explorer.sidebar-favorite")

    private let services: AppServices

    init(services: AppServices) {
        self.services = services
    }

    /// True when the list can be changed at all: in the running app, and in a test that gives a stand-in.
    var isAvailable: Bool { services.sidebarFavorites != nil }

    /// The entry of Finder's list a row stands for, when it is a favourite.
    nonisolated static func entryID(of item: SidebarItem?) -> UInt32? {
        guard let id = item?.id, id.hasPrefix("favorite:") else { return nil }
        return UInt32(id.dropFirst("favorite:".count))
    }

    /// The question asked before Explorer changes Finder's list for the first time.
    static func consentQuestion() -> NSAlert {
        let alert = NSAlert()
        alert.messageText = "Do you want Explorer to change Finder’s sidebar?"
        alert.informativeText = "The Favorites shown here are Finder’s own list. Adding, removing or moving a favourite in Explorer changes it in Finder too, and in the Open and Save windows of every app. Explorer asks this once."
        alert.addButton(withTitle: "Change Favorites")
        alert.addButton(withTitle: "Cancel")
        return alert
    }

    /// Whether the user has said yes, asking once when not.
    func allowed(in window: NSWindow?) async -> Bool {
        if services.store.object(forKey: Self.consentKey) as? Bool == true { return true }
        guard await services.windows.ask(Self.consentQuestion(), in: window) == .alertFirstButtonReturn else { return false }
        services.store.set(true, forKey: Self.consentKey)
        return true
    }

    /// Adds files and folders to the favourites, in their order, starting at `position`.
    func add(_ urls: [URL], at position: SidebarListPosition, in window: NSWindow?) async {
        guard let editor = services.sidebarFavorites, !urls.isEmpty, await allowed(in: window) else { return }
        let refused = await Task.detached { () -> [URL] in
            var refused: [URL] = []
            var next = position
            for url in urls {
                if let id = editor.addFavorite(url, at: next) {
                    // The next one follows this one, so several stay in the order they were given in.
                    next = .after(id)
                } else {
                    refused.append(url)
                }
            }
            return refused
        }.value
        if let first = refused.first {
            let alert = NSAlert()
            alert.messageText = refused.count == 1
                ? "“\(FileNames.shown(first.lastPathComponent))” couldn’t be added to the sidebar."
                : "\(refused.count) items couldn’t be added to the sidebar."
            alert.informativeText = "Finder’s list of favourites did not take it."
            _ = await services.windows.ask(alert, in: window)
        }
    }

    /// Takes a favourite out of the list. The folder or file it stands for is not touched.
    func remove(_ id: UInt32, in window: NSWindow?) async {
        guard let editor = services.sidebarFavorites, await allowed(in: window) else { return }
        let removed = await Task.detached { editor.removeFavorite(id) }.value
        if !removed { services.feedback.errorSound() }
    }

    /// Moves a favourite to another place in the list.
    func move(_ id: UInt32, to position: SidebarListPosition, in window: NSWindow?) async {
        guard let editor = services.sidebarFavorites, await allowed(in: window) else { return }
        let moved = await Task.detached { editor.moveFavorite(id, to: position) }.value
        if !moved { services.feedback.errorSound() }
    }
}
