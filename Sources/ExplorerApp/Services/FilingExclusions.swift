import ExplorerCore
import Foundation

/// The loose files and folders the user left out of filing ("Downloads/zyx"): never read, shown to the model,
/// asked about or counted, by Suggest Places or by the suggestions Explorer makes by itself. Set and unset with
/// the context menu's "Exclude from Filing" on an item at the top of Downloads or the Desktop. Kept as paths from
/// the home in the app's defaults; an excluded item that is renamed or moved is no longer excluded.
public nonisolated enum FilingExclusions {
    /// Where the list is kept.
    public static let key = "FilingExcludedItems"
    /// Posted when the list changes (the context menu, Settings), so that what shows it can follow.
    public static let changed = Notification.Name("ExplorerFilingExclusionsChanged")

    /// The paths left out now.
    public static func current(in defaults: UserDefaults = .standard) -> Set<String> {
        Set(defaults.stringArray(forKey: key) ?? [])
    }

    /// Leaves these paths out (`excluded`) or takes them back in.
    public static func set(_ paths: [String], excluded: Bool, in defaults: UserDefaults = .standard) {
        var all = current(in: defaults)
        if excluded { all.formUnion(paths) } else { all.subtract(paths) }
        defaults.set(all.sorted(), forKey: key)
        NotificationCenter.default.post(name: changed, object: nil)
    }

    /// The item's path from the home when it lies at the top of Downloads or the Desktop (where filing finds
    /// loose items); nil anywhere else.
    public static func path(of url: URL, home: URL) -> String? {
        let parent = url.standardizedFileURL.deletingLastPathComponent().path
        guard HomeSurvey.looseFolders.contains(where: { home.appendingPathComponent($0).standardizedFileURL.path == parent }) else { return nil }
        return HomeSurvey.path(of: url, home: home)
    }
}
