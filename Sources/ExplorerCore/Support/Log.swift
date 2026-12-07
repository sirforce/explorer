import os

/// Explorer's logging, one `Logger` per area.
///
/// Read with `scripts/mac-logs.sh` (it runs `log show` for this subsystem). Text put into a message is hidden
/// in the stored log unless marked `privacy.public`, which is what keeps the user's file and folder names out
/// of logs: mark only counts, durations, error codes and fixed words as public, never a name or a path.
public enum Log {
    public static let subsystem = "com.ferree.explorer"

    /// Launch, quit, windows, sessions.
    public static let app = Logger(subsystem: subsystem, category: "app")
    /// Reading and watching folders.
    public static let listing = Logger(subsystem: subsystem, category: "listing")
    /// Spotlight queries.
    public static let search = Logger(subsystem: subsystem, category: "search")
    /// Finder's settings and lists, volumes, privacy permissions.
    public static let system = Logger(subsystem: subsystem, category: "system")
    /// Copy, move, rename, Trash, undo.
    public static let operations = Logger(subsystem: subsystem, category: "operations")
    /// Views, menus, keys.
    public static let ui = Logger(subsystem: subsystem, category: "ui")
}
