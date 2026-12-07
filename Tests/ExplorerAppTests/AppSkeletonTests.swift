import Testing
@testable import ExplorerApp

/// UI tests run in-process and must never order a window on screen or activate the app.
@Suite struct AppSkeletonTests {
    @Test func bundleIdentifierIsFixed() {
        #expect(ExplorerInfo.bundleIdentifier == "com.ferree.explorer")
    }
}
