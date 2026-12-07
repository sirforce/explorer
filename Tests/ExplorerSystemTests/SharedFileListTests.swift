import CSharedFileList
import Foundation
import Testing
@testable import ExplorerSystem

/// Smoke tests of the real lists: the deprecated calls still work on this macOS, read quickly, and need no
/// dialog. They only read. Nothing the lists hold (names, folders) is asserted on, printed or kept: the
/// checks are on shapes and counts.
@MainActor
@Suite struct SharedFileListTests {
    @Test func bothListsCanBeOpenedAndRead() throws {
        for kind in [EXPSharedListKind.favoriteItems, .favoriteVolumes] {
            let list = try #require(EXPSharedListCreate(kind))
            defer { EXPSharedListDestroy(list) }

            var seed: UInt32 = 0
            let names = [FinderListNames.specialItemIdentifier] as CFArray
            let copied = try #require(EXPSharedListCopyItems(list, names, &seed))
            let items = try #require((copied as NSArray) as? [[String: Any]])
            // The seed the copy reports is the list's seed.
            #expect(seed == EXPSharedListGetSeed(list))
            for item in items {
                #expect(item[EXPSharedListItemIDKey] is NSNumber)
                #expect(item[EXPSharedListItemNameKey] is String)
                #expect(item[EXPSharedListItemPropertiesKey] is [String: Any])
                // A URL is there or it is not; when it is, it is a URL.
                if let url = item[EXPSharedListItemURLKey] {
                    #expect(url is URL)
                }
            }
            // Identifiers tell the entries apart.
            let ids = items.compactMap { ($0[EXPSharedListItemIDKey] as? NSNumber)?.uint32Value }
            #expect(ids.count == items.count)
            #expect(Set(ids).count == ids.count)
            // Properties are optional for the caller.
            let bare = try #require(EXPSharedListCopyItems(list, nil, nil))
            #expect(CFArrayGetCount(bare) == items.count)
        }
    }

    @Test func aPropertyTheListDoesNotHaveReadsAsNothing() throws {
        let list = try #require(EXPSharedListCreate(.favoriteVolumes))
        defer { EXPSharedListDestroy(list) }
        #expect(EXPSharedListCopyProperty(list, "com.ferree.explorer.tests.no-such-property" as CFString) == nil)
    }

    @Test func anObserverCanBeAddedReplacedAndRemoved() throws {
        let list = try #require(EXPSharedListCreate(.favoriteItems))
        let seed = EXPSharedListGetSeed(list)
        EXPSharedListSetChangeHandler(list) {}
        EXPSharedListSetChangeHandler(list) {}
        EXPSharedListSetChangeHandler(list, nil)
        EXPSharedListSetChangeHandler(list, nil)
        EXPSharedListSetChangeHandler(list) {}
        // Observing changes nothing: the list is as it was. (Destroy removes the observer still in place.)
        #expect(EXPSharedListGetSeed(list) == seed)
        EXPSharedListDestroy(list)
    }

    @Test func anUnknownListKindGivesNoList() throws {
        let unknown = try #require(EXPSharedListKind(rawValue: 99))
        #expect(EXPSharedListCreate(unknown) == nil)
    }

    /// The Swift wrapper on the real lists: it returns, never blocks for long, and what it returns has the
    /// shape the sidebar's rules expect.
    @Test func theRealListsReadQuicklyAndWellFormed() async throws {
        let lists = FinderSidebarLists()
        let started = ContinuousClock.now
        let favorites = await offMain { lists.read(.favorites) }
        let locations = await offMain { lists.read(.locations) }
        let elapsed = ContinuousClock.now - started
        // Each entry is resolved without mounting and without asking: the read cannot wait on a person or
        // a sleeping disk. (Measured on 2026-11-24: about a millisecond per entry.)
        #expect(elapsed < .seconds(1), "reading both lists took \(elapsed)")
        // Counts and time only: nothing the lists hold is printed.
        print("sidebar lists read in \(elapsed): \(favorites?.entries.count ?? -1) favourites (\(favorites?.entries.filter { $0.url == nil }.count ?? 0) unresolved), \(locations?.entries.count ?? -1) location entries, \(locations?.switches.count ?? 0) switches stored")

        let read = try #require(favorites)
        let places = try #require(locations)
        #expect(read.seed == lists.seed(of: .favorites))
        #expect(places.seed == lists.seed(of: .locations))
        #expect(Set(read.entries.map(\.id)).count == read.entries.count)
        #expect(Set(places.entries.map(\.id)).count == places.entries.count)
        // Every switch that was found is one of those asked for.
        #expect(Set(places.switches.keys).isSubset(of: [FinderListNames.showsHardDisks, FinderListNames.showsEjectableVolumes,
                                                        FinderListNames.showsNetworkVolumes, FinderListNames.showsShared]))
        // A special identifier, where an entry has one, is a real string.
        #expect((read.entries + places.entries).compactMap(\.specialIdentifier).allSatisfy { !$0.isEmpty })
        // Whatever the lists hold, the sidebar's rules make four sections of it, ending with All Tags….
        let snapshot = SidebarBuilder.snapshot(favorites: read, locations: places, volumes: [], tags: [],
                                               home: FileManager.default.homeDirectoryForCurrentUser)
        #expect(snapshot.sections.map(\.kind) == [.top, .favorites, .locations, .tags])
        #expect(snapshot.section(.favorites)?.items.count ?? 0 <= read.entries.count)
        #expect(snapshot.kinds(.tags) == [.allTags])
    }

    @Test func theRealListsCanBeObservedThroughTheWrapper() {
        let lists = FinderSidebarLists()
        let seeds = [lists.seed(of: .favorites), lists.seed(of: .locations)]
        lists.setChangeHandler {}
        lists.setChangeHandler(nil)
        #expect([lists.seed(of: .favorites), lists.seed(of: .locations)] == seeds)
    }

    /// The whole sidebar on the real lists, the real volumes and the real tag file. Shapes only.
    @Test func theRealSidebarLoads() async throws {
        let monitor = VolumeMonitor()
        monitor.start()
        defer { monitor.stop() }
        let store = SidebarStore(lists: FinderSidebarLists(), volumes: monitor)
        store.start()
        defer { store.stop() }
        await monitor.refresh()
        let snapshot = await store.reload()
        #expect(store.hasLoaded)
        #expect(snapshot.sections.map(\.kind) == [.top, .favorites, .locations, .tags])
        #expect(snapshot.sections.map(\.title) == [nil, "Favorites", "Locations", "Tags"])
        #expect(snapshot.kinds(.top).first == .recents)
        #expect(snapshot.kinds(.tags).last == .allTags)
        // The startup disk is mounted, so at most one row is its row, and it has no eject button.
        let startup = snapshot.section(.locations)?.items.filter { $0.url?.path == "/" } ?? []
        #expect(startup.count <= 1)
        #expect(startup.allSatisfy { $0.kind == .volume(URL(fileURLWithPath: "/", isDirectory: true), ejectable: false) })
        let ids = snapshot.sections.flatMap(\.items).map(\.id)
        #expect(Set(ids).count == ids.count)
        // The shape of the real sidebar, to compare with Finder's by eye: kinds and counts, no names.
        let shape = snapshot.sections.map { section in
            "\(section.kind): " + section.items.map { Self.kindName($0.kind) }.joined(separator: " ")
        }
        print("real sidebar shape | " + shape.joined(separator: " | "))
    }

    /// The name of a row's kind without what it points at.
    private static func kindName(_ kind: SidebarItem.Kind) -> String {
        switch kind {
        case .recents: return "recents"
        case .shared: return "shared"
        case .airDrop: return "airDrop"
        case .semanticSearch: return "semanticSearch"
        case .filing: return "filing"
        case .iCloudDrive: return "iCloudDrive"
        case .home: return "home"
        case .folder: return "folder"
        case .file: return "file"
        case .volume(_, let ejectable): return ejectable ? "volume(eject)" : "volume"
        case .computer: return "computer"
        case .network: return "network"
        case .trash: return "trash"
        case .tag(_, let colorIndex): return colorIndex == 0 ? "tag" : "tag(colour)"
        case .allTags: return "allTags"
        case .unresolved: return "unresolved"
        }
    }
}
