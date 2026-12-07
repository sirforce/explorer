import AppKit
import ExplorerCore
import ExplorerSystem
import Testing
@testable import ExplorerApp

extension UITests {
    /// Explorer > Settings… and Edit > Show Clipboard: two small windows of the app's own.
    @Suite struct SettingsAndClipboardTests {
        /// The Settings window holds Explorer's own settings and nothing else: its switches say what they
        /// are, change them, and follow a change made elsewhere.
        /// Settings lists what is left out of filing in one place: every excluded item in order, one that is no
        /// longer there said to be not found, each with a button that takes it back in; and it follows a change
        /// made with the context menu while it is open.
        @Test func theSettingsWindowListsWhatIsExcludedFromFiling() throws {
            defer { HiddenWindows.closeAll() }
            let saved = UserDefaults.standard.object(forKey: FilingExclusions.key)
            defer { UserDefaults.standard.set(saved, forKey: FilingExclusions.key) }
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("explorer-tests-\(UUID().uuidString)", isDirectory: true)
            defer { try? FileManager.default.removeItem(at: root) }
            let tag = UUID().uuidString.prefix(8)
            let here = "Downloads/kept-\(tag)", gone = "Downloads/gone-\(tag)", later = "Desktop/later-\(tag)"
            try FileManager.default.createDirectory(at: root.appendingPathComponent(here), withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: root.appendingPathComponent(later), withIntermediateDirectories: true)
            UserDefaults.standard.set([gone, here], forKey: FilingExclusions.key)

            let world = TestWorld()
            world.windows.parksWindows = true
            var records = FilingRecords.inMemory()
            records.asking = FilingAsking(home: root, reading: .bytes, runs: FilingRunStore(), setup: .inMemory(key: nil, automatic: false),
                                          model: { _ in FilingAutopilotTests.Model() })
            world.services.useFiling(records)
            let controller = SettingsWindowController(services: world.services)
            controller.show()
            #expect(world.windows.problems.isEmpty)
            // In order of path: "gone-…" before "kept-…".
            #expect(controller.model.exclusions == [FilingExclusionRow(path: gone, exists: false), FilingExclusionRow(path: here, exists: true)])

            // The remove button on a row.
            controller.include(gone)
            #expect(controller.model.exclusions == [FilingExclusionRow(path: here, exists: true)])
            #expect(FilingExclusions.current() == [here])

            // Excluded with the context menu meanwhile: the list follows.
            FilingExclusions.set([later], excluded: true)
            #expect(controller.model.exclusions?.map(\.path) == [later, here])

            // Without filing there is no list.
            let without = SettingsWindowController(services: TestWorld().services)
            without.refresh()
            #expect(without.model.exclusions == nil)
        }

        /// A picture of Settings with the Filing section: three excluded folders and one that is gone.
        @Test(.enabled(if: HiddenWindows.picturesPossible)) func pictureOfTheExclusionsInSettings() async throws {
            defer { HiddenWindows.closeAll() }
            let saved = UserDefaults.standard.object(forKey: FilingExclusions.key)
            defer { UserDefaults.standard.set(saved, forKey: FilingExclusions.key) }
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("explorer-tests-\(UUID().uuidString)", isDirectory: true)
            defer { try? FileManager.default.removeItem(at: root) }
            for folder in ["Downloads/BuildLoop", "Downloads/zyx", "Downloads/zz3d"] {
                try FileManager.default.createDirectory(at: root.appendingPathComponent(folder), withIntermediateDirectories: true)
            }
            UserDefaults.standard.set(["Downloads/BuildLoop", "Downloads/Old Project", "Downloads/zyx", "Downloads/zz3d"], forKey: FilingExclusions.key)
            let world = TestWorld()
            world.windows.parksWindows = true
            var records = FilingRecords.inMemory()
            records.asking = FilingAsking(home: root, reading: .bytes, runs: FilingRunStore(), setup: .inMemory(key: nil, automatic: false),
                                          model: { _ in FilingAutopilotTests.Model() })
            world.services.useFiling(records)
            let controller = SettingsWindowController(services: world.services)
            controller.show()
            let window = try #require(controller.window)
            try HiddenWindows.show(window, .belowDesktop)
            await HiddenWindows.settle(0.4)
            try HiddenWindows.checkNothingVisible()
            try HiddenWindows.saveSnapshot(window, named: "settings-filing-exclusions")
            window.close()
        }

        @Test func theSettingsWindowChangesExplorersOwnSettings() throws {
            defer { HiddenWindows.closeAll() }
            let world = TestWorld()
            world.windows.parksWindows = true
            let controller = SettingsWindowController(services: world.services)
            controller.show()
            #expect(world.windows.shown.count == 1)
            #expect(world.windows.problems.isEmpty)
            #expect(controller.window?.title == "Explorer Settings")
            // Off until it is chosen: opening Explorer never brings old tabs back.
            #expect(!controller.isOn(.reopensWindows))
            #expect(!controller.isOn(.hiddenFiles))

            controller.set(.hiddenFiles, true)
            #expect(world.settings.current.showsHiddenFiles && controller.isOn(.hiddenFiles))
            controller.set(.reopensWindows, true)
            #expect(world.settings.current.reopensWindows && controller.isOn(.reopensWindows))

            // Changed somewhere else (Shift-Command-Period in a window): the switch follows.
            world.settings.update { $0.showsHiddenFiles = false }
            #expect(!controller.isOn(.hiddenFiles))
            // The switches are all there is in it, in groups: no words about Finder's settings, no list of
            // folders. One that does not apply here is not shown, and a group with none is not either (no
            // search by meaning in this world, and nothing to look for updates with).
            #expect(!controller.shows(.pictures) && !controller.shows(.updates) && controller.shows(.fileViewer))
            #expect(controller.model.sections == [SettingsSection(title: nil, settings: [.reopensWindows, .hiddenFiles, .returnOpens]),
                                                  SettingsSection(title: "Finder", settings: [.fileViewer, .sidebarFavorites])])
            #expect(SettingsSection.all.flatMap(\.settings).sorted { "\($0)" < "\($1)" } == ExplorerSetting.allCases.sorted { "\($0)" < "\($1)" })
            // The window is as wide as the form and as tall as what it shows.
            let content = try #require(controller.window?.contentView)
            content.layoutSubtreeIfNeeded()
            #expect(content.frame.width == 460 && content.frame.height > 150 && content.frame.height < 420)
            try HiddenWindows.checkNothingVisible()
        }

        /// A look at the Settings window (scripts/uitest.sh). Behind the wallpaper, never on screen.
        @Test(.enabled(if: HiddenWindows.picturesPossible)) func pictureOfTheSettingsWindow() async throws {
            defer { HiddenWindows.closeAll() }
            let world = TestWorld()
            // (With a search by meaning, so that its switch is in the picture.)
            let search = PicturesOnly(reads: true)
            world.services.semanticSearch = search
            let controller = SettingsWindowController(services: world.services)
            controller.show()
            let window = try #require(controller.window)
            try HiddenWindows.show(window, .belowDesktop)
            await HiddenWindows.settle(0.4)
            try HiddenWindows.checkNothingVisible()
            try HiddenWindows.saveSnapshot(window, named: "settings-window")
            // And with the line under it, for each thing that line can say.
            var status = SemanticIndexStatus()
            status.pictureModelDownload = 0.45
            controller.note(status)
            await HiddenWindows.settle(0.4)
            try HiddenWindows.saveSnapshot(window, named: "settings-window-downloading")
            status.pictureModelDownload = nil
            status.pictureModelWaits = true
            controller.note(status)
            await HiddenWindows.settle(0.4)
            try HiddenWindows.saveSnapshot(window, named: "settings-window-paused")
        }

        /// The switch for Finder's sidebar is the yes given once: greyed where the list cannot be changed;
        /// on, Explorer no longer asks; off, it asks again.
        /// A search by meaning that only keeps whether it reads pictures by what they show, and notes each
        /// time it is told.
        private nonisolated final class PicturesOnly: SemanticSearching, @unchecked Sendable {
            private let lock = NSLock()
            private var reads: Bool
            private var told: [Bool] = []
            init(reads: Bool) { self.reads = reads }
            var folders: [URL] { [] }
            var readsPictures: Bool { lock.withLock { reads } }
            var choices: [Bool] { lock.withLock { told } }
            func setPictures(_ wanted: Bool) {
                lock.withLock {
                    reads = wanted
                    told.append(wanted)
                }
            }
            func status() async -> SemanticIndexStatus { SemanticIndexStatus() }
            func build(fresh: Bool, onProgress: @escaping @Sendable (SemanticIndexStatus) -> Void) async -> SemanticIndexStatus { SemanticIndexStatus() }
            func search(_ query: String, limit: Int) async -> [SemanticMatch] { [] }
        }

        /// Pictures by what they show: the switch says what the search does now (it decides by itself
        /// until the switch is used), and using it is kept and told to the search.
        @Test func theSwitchForPicturesSaysAndChangesWhatSemanticSearchReads() {
            let world = TestWorld()
            let search = PicturesOnly(reads: true)
            world.services.semanticSearch = search
            let controller = SettingsWindowController(services: world.services)
            controller.refresh()
            #expect(controller.shows(.pictures) && controller.isOn(.pictures))
            #expect(controller.model.sections.map(\.title) == [nil, "Finder", "Semantic Search"])
            #expect(SemanticSearchPictures.chosen(in: world.services.store) == nil)
            controller.set(.pictures, false)
            #expect(SemanticSearchPictures.chosen(in: world.services.store) == false && search.choices == [false] && !controller.isOn(.pictures))
            controller.set(.pictures, true)
            #expect(SemanticSearchPictures.chosen(in: world.services.store) == true && search.choices == [false, true])
            // Where the search does not read pictures that way (little room on the disk, say), the switch is off.
            world.services.semanticSearch = PicturesOnly(reads: false)
            let other = SettingsWindowController(services: world.services)
            other.refresh()
            #expect(!other.isOn(.pictures))
        }

        /// While the model that reads pictures is on its way, held back by the connection, or could not be
        /// fetched, a line under the switch says so; held back or failed, its button asks for the model now.
        @Test func aLineUnderTheSwitchForPicturesSaysWhereItsModelIs() {
            let world = TestWorld()
            let search = PicturesOnly(reads: true)
            world.services.semanticSearch = search
            let controller = SettingsWindowController(services: world.services)
            var status = SemanticIndexStatus()
            controller.note(status)
            #expect(controller.model.pictureModel == nil)
            status.pictureModelDownload = 0.45
            controller.note(status)
            #expect(controller.model.pictureModel == .downloading(0.45))
            status.pictureModelDownload = nil
            status.pictureModelWaits = true
            controller.note(status)
            #expect(controller.model.pictureModel == .paused)
            // The button: asked for now, which is what ticking the box anew does.
            controller.downloadPictureModel()
            #expect(search.choices == [true] && SemanticSearchPictures.chosen(in: world.services.store) == true)
            status.pictureModelWaits = false
            status.pictureModelDownloadFailed = true
            controller.note(status)
            #expect(controller.model.pictureModel == .failed)
            // Switched off, there is nothing to say of the model.
            controller.set(.pictures, false)
            #expect(controller.model.pictureModel == nil)
            controller.note(status)
            #expect(controller.model.pictureModel == nil)
        }

        @Test func theSidebarSwitchIsTheYesGivenOnce() {
            let world = TestWorld()
            let plain = SettingsWindowController(services: world.services)
            plain.refresh()
            #expect(!plain.isEnabled(.sidebarFavorites))
            world.services.sidebarFavorites = RecordingFavorites()
            let controller = SettingsWindowController(services: world.services)
            controller.refresh()
            #expect(controller.isEnabled(.sidebarFavorites))
            #expect(!controller.isOn(.sidebarFavorites))
            controller.set(.sidebarFavorites, true)
            #expect(world.store.object(forKey: SidebarFavorites.consentKey) as? Bool == true && controller.isOn(.sidebarFavorites))
            controller.set(.sidebarFavorites, false)
            #expect(world.store.object(forKey: SidebarFavorites.consentKey) == nil && !controller.isOn(.sidebarFavorites))
        }

        /// Hidden files are one setting for every window: changed in the Settings window (or with the key
        /// in one window), every window shows or hides them.
        @Test func hiddenFilesAreOneSettingForEveryWindow() {
            let world = TestWorld()
            let (first, _) = makeBrowser(world, at: "/fixtures/a")
            let (second, _) = makeBrowser(world, at: "/fixtures/b")
            #expect(!first.state.showsHidden && !second.state.showsHidden)
            world.settings.update { $0.showsHiddenFiles = true }
            #expect(first.state.showsHidden && second.state.showsHidden)
            first.toggleHiddenFiles(nil)
            #expect(!first.state.showsHidden && !second.state.showsHidden)
            #expect(!world.settings.current.showsHiddenFiles)
            first.window?.close()
            second.window?.close()
        }

        /// The Clipboard window shows what is on the clipboard (the test's own): nothing, text, files by
        /// name; and Finder's line under it.
        @Test func theClipboardWindowShowsWhatIsOnTheClipboard() throws {
            defer { HiddenWindows.closeAll() }
            let world = TestWorld()
            world.windows.parksWindows = true
            world.pasteboard.clearContents()
            let controller = ClipboardWindowController(services: world.services)
            #expect(!controller.isShown)
            controller.show()
            #expect(controller.isShown)
            #expect(controller.panel?.title == "Clipboard")
            #expect(world.windows.shown.count == 1)
            #expect(controller.contents == .nothing)
            #expect(controller.kindLabel.stringValue == "Clipboard contents: none")

            world.pasteboard.clearContents()
            world.pasteboard.setString("some words", forType: .string)
            controller.refresh()
            #expect(controller.contents == .text("some words"))
            #expect(controller.textView.string == "some words")
            #expect(controller.kindLabel.stringValue == "Clipboard contents: text")

            world.pasteboard.clearContents()
            world.pasteboard.writeObjects([URL(fileURLWithPath: "/fixtures/a/report.pdf") as NSURL, URL(fileURLWithPath: "/fixtures/a/notes.txt") as NSURL])
            controller.refresh()
            #expect(controller.contents == .items(["report.pdf", "notes.txt"]))
            #expect(controller.textView.string == "report.pdf\nnotes.txt")
            #expect(controller.kindLabel.stringValue == "Clipboard contents: 2 items")

            // Hidden: nothing is read any more.
            controller.hide()
            #expect(!controller.isShown)
            world.pasteboard.clearContents()
            controller.refresh()
            #expect(controller.contents == .items(["report.pdf", "notes.txt"]))
            try HiddenWindows.checkNothingVisible()
        }

        @Test func theWordsForWhatTheClipboardHolds() {
            #expect(ClipboardWindowController.Contents.nothing.kind == "none")
            #expect(ClipboardWindowController.Contents.unknown.kind == "unknown")
            #expect(ClipboardWindowController.Contents.items(["a"]).kind == "1 item")
            #expect(ClipboardWindowController.Contents.picture.kind == "picture")
        }

        /// The menus: Settings… with Command-comma in the app's menu, Show Clipboard in the Edit menu.
        @Test func theMenusHaveSettingsAndShowClipboard() throws {
            let bar = MainMenu.make()
            let settings = try #require(bar.item(withTitle: "Explorer")?.submenu?.items.first { $0.title == "Settings…" })
            #expect(settings.keyEquivalent == "," && settings.keyEquivalentModifierMask == [.command])
            #expect(bar.item(withTitle: "Edit")?.submenu?.items.contains { $0.title == "Show Clipboard" } == true)
        }
    }
}
