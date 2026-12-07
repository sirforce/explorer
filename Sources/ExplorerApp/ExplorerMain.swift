import AppKit
import ExplorerSystem
import ExplorerCore

/// Facts about the app that code and tests share.
public nonisolated enum ExplorerInfo {
    /// Never change this: macOS ties privacy grants (Full Disk Access, control of Finder) to it and to the
    /// signing identity.
    public static let bundleIdentifier = "com.ferree.explorer"
}

/// The app's entry point, called from the executable's `main.swift`.
public enum ExplorerMain {
    /// `NSApplication` holds its delegate weakly, so it is kept here.
    private static var delegate: AppDelegate?
    private static var terminationSource: DispatchSourceSignal?

    public static func run() -> Never {
        let app = NSApplication.shared
        let delegate = AppDelegate(finderSettings: { await FinderPreferences.loadInBackground() })
        Self.delegate = delegate
        app.delegate = delegate
        installTerminationHandler()
        app.run()
        exit(0)
    }

    /// `kill <pid>` (SIGTERM) quits the way Quit does, so a script can stop a running copy
    /// cleanly without sending it an Apple Event (which would raise an Automation prompt for the sender).
    private static func installTerminationHandler() {
        signal(SIGTERM, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        source.setEventHandler {
            MainActor.assumeIsolated { NSApp.terminate(nil) }
        }
        source.resume()
        terminationSource = source
    }
}
