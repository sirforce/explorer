import Foundation
import UniformTypeIdentifiers

/// A home folder as the filing assistant is shown it: the folders that are kept, each with its files, and the
/// loose files (the top of Downloads and the Desktop) to find places for. Only names, dates, sizes and the
/// first words of files are read; nothing is changed.
///
/// The method is the filing lab's (`explorer-filing-lab`, `big.py`), which was measured on made-up homes of up
/// to 10,006 folders: whatever differs from it here is a fact a Mac has and the lab's files did not (where a
/// file was downloaded from), or a limit a real home needs (hidden folders, packages, Library).
///
/// A git repository among the kept folders is not gone into. Nothing is ever filed into one (`FilingPrompt`'s
/// fifth rule), so what is inside it is no place for a download: its folders are not kept folders, and its files
/// are neither read nor counted. The repository itself is there, marked as one. A developer's home of tens of
/// thousands of folders is mostly the insides of repositories: of a made-up one's 36,276 folders and 127,601
/// files the reading takes in 3,972 and 14,765 (and a request, which only ever showed the folders a word search
/// found for its files, is a sixth to a seventh smaller).
public struct HomeSurvey: Sendable {
    public struct File: Sendable, Equatable {
        /// Its name, and its path from the home folder ("Downloads/Statement.pdf").
        public var name: String
        public var path: String
        public var modified: Date
        public var size: Int64
        /// Its first words (at most 300 characters, on one line); empty when nothing in it could be read.
        public var text: String
        /// True for a file with contents of which nothing could be read (a scan, a picture without words).
        public var unreadable: Bool
        /// For a loose file: the kept file it is an exact copy of, byte for byte.
        public var identicalTo: String?
        /// For a loose file: the site it was downloaded from, when the Mac noted one.
        public var source: String?
        /// A loose folder (in Downloads, on the Desktop, or dropped on the Filing page), or a folder inside one.
        public var isFolder = false
        /// For a folder: how many files are in it, at every depth.
        public var files = 0
        /// For a file or folder inside a loose folder: that loose folder's path.
        public var inside: String?
        /// A package (an app, a document kept as a bundle): one item, never looked into.
        public var isPackage = false

        public init(name: String, path: String, modified: Date, size: Int64, text: String, unreadable: Bool = false,
                    identicalTo: String? = nil, source: String? = nil) {
            self.name = name
            self.path = path
            self.modified = modified
            self.size = size
            self.text = text
            self.unreadable = unreadable
            self.identicalTo = identicalTo
            self.source = source
        }
    }

    /// How a file's first words are read. The live app reads documents, PDFs and pictures (`DocumentText`);
    /// tests read the bytes as the lab did.
    public struct Reading: Sendable {
        /// The words of a loose file: all of what can be read (nil when nothing).
        public var loose: @Sendable (URL) -> String?
        /// The words of a kept file. Only the first five files of each folder are read, so this should be
        /// quick (a real home has thousands of folders): plain text is, a scan read by Vision is not.
        public var kept: @Sendable (URL) -> String?
        /// Where a loose file was downloaded from.
        public var source: @Sendable (URL) -> String?

        public init(loose: @escaping @Sendable (URL) -> String?, kept: @escaping @Sendable (URL) -> String?,
                    source: @escaping @Sendable (URL) -> String? = { _ in nil }) {
            self.loose = loose
            self.kept = kept
            self.source = source
        }

        /// The lab's reading: a file is its bytes as UTF-8, unless it starts with a zero byte (a made-up scan).
        public static let bytes = Reading(loose: Reading.plainBytes, kept: Reading.plainBytes)

        @Sendable public static func plainBytes(_ url: URL) -> String? {
            guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
            defer { try? handle.close() }
            guard let data = try? handle.read(upToCount: 4096), let first = data.first, first != 0 else { return nil }
            return String(decoding: data, as: UTF8.self)
        }
    }

    public var home: URL
    /// The folders that are kept, by their path from the home folder ("Clients/Birch Dental"), each with its
    /// files in order of name. Folders that hold only folders, and empty ones, are here too.
    public var folders: [String: [File]]
    /// Every folder path in the order of a walk that takes names in order: what "the folders in it" lists.
    public var order: [String]
    /// The loose single files: the top of Downloads and the Desktop, and files dropped on the Filing page.
    public var loose: [File]
    /// The loose folders, each with everything in it.
    public var looseFolders: [Folder] = []
    /// True when the home was larger than a survey reads (`mostFiles`): the rest is not shown to the model.
    public var cutShort: Bool
    /// The kept folders that are git repositories, by their path from the home: each is in `folders` and `order`
    /// with no files, and nothing inside it is in either.
    public var repositories: Set<String> = []

    /// A loose folder with everything in it, so that it can be placed whole or have things taken out of it.
    public struct Folder: Sendable, Equatable {
        /// The folder itself. Its `text` is the names at its top (what the word search knows it by); its
        /// `identicalTo` is the kept folder it is an exact copy of, file for file.
        public var top: File
        /// Everything in it at every depth, in the order of a walk: a folder's files in order of name, then each
        /// folder in it (itself, then what is in it). Empty for a folder shown by a summary.
        public var items: [File]
        /// True for a folder holding more than a survey lists (`mostListed`): shown by its count and the names
        /// at its top, and placed whole only.
        public var summarized = false
    }

    /// Every loose single file, loose folder, and item inside a loose folder.
    public var everyLooseItem: [File] { loose + looseFolders.flatMap { [$0.top] + $0.items } }

    /// The folders whose top files are loose ones.
    public static let looseFolders = ["Downloads", "Desktop"]
    /// Folders at the top of the home that are not the user's filing: the system's, and the apps'.
    static let notFiling: Set<String> = ["Library", "Applications", "Public"]
    /// Folders anywhere that hold a program's parts, not the user's documents.
    static let programFolders: Set<String> = ["node_modules", ".git", "__pycache__", "DerivedData", "Pods", ".build", "venv", ".venv"]
    /// True for the name of a folder that holds a program's parts ("node_modules"): never looked into.
    public static func isProgramFolder(_ name: String) -> Bool { programFolders.contains(name) }
    /// True for a folder that is a git repository: it has ".git" in it, a folder, or the file a worktree or a
    /// submodule has.
    public static func isRepository(_ folder: URL) -> Bool {
        FileManager.default.fileExists(atPath: folder.appendingPathComponent(".git").path)
    }
    public static let mostFiles = 300_000
    static let mostCharacters = 300
    /// A loose folder holding more items than this is not listed item by item but shown by a summary (its count
    /// and the names at its top) and placed whole: a project, a photo dump or a library of thousands of files
    /// costs one item, not thousands, and is rarely taken apart by filing anyway.
    public static let mostListed = 200
    /// The most items of a folder that are counted (for a summary's count, for what a run may cost) or looked
    /// through: a safeguard for time and memory.
    public static let mostInside = 10_000
    /// Of a folder shown by a summary, this many of the names at its top are shown.
    static let namesShown = 12

    public init(home: URL, folders: [String: [File]], order: [String], loose: [File], cutShort: Bool = false) {
        self.home = home
        self.folders = folders
        self.order = order
        self.loose = loose
        self.cutShort = cutShort
    }

    /// Reads the home. `looseFolders` are read at their top only; the files there are the loose ones. `extra` are
    /// files to find places for wherever they are (dropped on the Filing page): each is a loose file too, named by
    /// its path from the home, or by its whole path when it is outside the home. `only`: the loose items to read
    /// (paths as they are named to the model); the others are not looked at at all (reading a folder of pictures
    /// takes Vision half a second each).
    ///
    /// `excluded`: loose files and folders the user left out of filing (paths from the home, "Downloads/zyx"): not
    /// read, not shown, not asked about. One dropped on the Filing page (`extra`) is asked about all the same.
    public static func make(home: URL, looseFolders: [String] = looseFolders, extra: [URL] = [], only: Set<String>? = nil, reading: Reading,
                            mostFiles: Int = mostFiles, excluded: Set<String> = [], mostListed: Int = mostListed) -> HomeSurvey {
        let fm = FileManager.default
        let keys: [URLResourceKey] = [.isDirectoryKey, .isRegularFileKey, .isPackageKey, .isSymbolicLinkKey, .isHiddenKey,
                                      .contentModificationDateKey, .fileSizeKey]
        var folders: [String: [File]] = [:]
        var order: [String] = []
        var repositories: Set<String> = []
        var seen = 0
        var cutShort = false

        func entries(of folder: URL) -> [URL] {
            let found = (try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: keys, options: [])) ?? []
            return found.sorted { $0.lastPathComponent.unicodeScalars.lexicographicallyPrecedes($1.lastPathComponent.unicodeScalars) }
        }
        func file(_ url: URL, path: String, values: URLResourceValues) -> File {
            File(name: url.lastPathComponent, path: path, modified: values.contentModificationDate ?? .distantPast,
                 size: Int64(values.fileSize ?? 0), text: "")
        }
        // A file inside a loose folder, or a package anywhere among the loose items (one item, never looked into).
        func item(_ url: URL, path: String, values: URLResourceValues, top: String?) -> File {
            var made = file(url, path: path, values: values)
            made.inside = top
            if values.isRegularFile != true {
                made.isPackage = true
                made.size = 1
            }
            return made
        }
        // A loose folder with everything in it: each folder's files in order of name, then each folder in it. Its
        // words for the word search are the names at its top. Program folders are not looked into.
        func folder(_ url: URL, path: String, values: URLResourceValues) -> Folder {
            var items: [File] = []
            var tooMany = false
            func walk(_ dir: URL, _ dirPath: String) -> (names: [String], files: Int) {
                var names: [String] = [], subfolders: [(URL, String, URLResourceValues)] = [], count = 0
                for child in entries(of: dir) {
                    let name = child.lastPathComponent
                    guard !tooMany, let values = try? child.resourceValues(forKeys: Set(keys)), !skipped(name, values) else { continue }
                    if values.isDirectory == true && values.isPackage != true && !isRepository(child) {
                        if !programFolders.contains(name) { subfolders.append((child, dirPath + "/" + name, values)) }
                    } else if isLeftOut(name) {
                        // Neither listed nor named: nothing of it goes to the model.
                        continue
                    } else {
                        items.append(item(child, path: dirPath + "/" + name, values: values, top: path))
                        count += 1
                    }
                    names.append(name)
                    if items.count > mostListed { tooMany = true }
                }
                for (child, childPath, values) in subfolders where !tooMany {
                    var entry = file(child, path: childPath, values: values)
                    entry.isFolder = true
                    entry.size = 0
                    entry.inside = path
                    let index = items.count
                    items.append(entry)
                    let inner = walk(child, childPath)
                    items[index].files = inner.files
                    count += inner.files
                }
                return (names.sorted { $0.unicodeScalars.lexicographicallyPrecedes($1.unicodeScalars) }, count)
            }
            var top = file(url, path: path, values: values)
            top.isFolder = true
            top.size = 0
            let found = walk(url, path)
            top.files = found.files
            if tooMany {
                top.files = countInside(url)
                top.text = found.names.prefix(namesShown).joined(separator: ", ") + (found.names.count > namesShown ? " and \(found.names.count - namesShown) more" : "")
                return Folder(top: top, items: [], summarized: true)
            }
            top.text = String(found.names.joined(separator: " ").prefix(mostCharacters))
            return Folder(top: top, items: items)
        }
        // Kept folders, depth first with names in order, as the lab walked them.
        func walk(_ folder: URL, path: String) {
            folders[path] = []
            order.append(path)
            // A git repository is there, and that is all that is read of it.
            if isRepository(folder) {
                repositories.insert(path)
                return
            }
            var subfolders: [(URL, String)] = []
            for url in entries(of: folder) {
                let name = url.lastPathComponent
                guard let values = try? url.resourceValues(forKeys: Set(keys)), !skipped(name, values) else { continue }
                let inner = path + "/" + name
                if values.isDirectory == true && values.isPackage != true {
                    if !programFolders.contains(name) { subfolders.append((url, inner)) }
                } else if values.isRegularFile == true || values.isPackage == true {
                    seen += 1
                    if seen > mostFiles { cutShort = true; return }
                    folders[path, default: []].append(file(url, path: inner, values: values))
                }
            }
            for (url, inner) in subfolders where !cutShort { walk(url, path: inner) }
        }
        for url in entries(of: home) {
            let name = url.lastPathComponent
            guard let values = try? url.resourceValues(forKeys: Set(keys)), !skipped(name, values),
                  values.isDirectory == true, values.isPackage != true,
                  !looseFolders.contains(name), !notFiling.contains(name) else { continue }
            if cutShort { break }
            walk(url, path: name)
        }

        // The loose items: the top of each loose folder. Single files (and packages, each one item) in order of
        // name without regard to case; folders after them, each with everything in it.
        var loose: [File] = []
        var folderList: [Folder] = []
        for top in looseFolders.sorted(by: { $0.unicodeScalars.lexicographicallyPrecedes($1.unicodeScalars) }) {
            for url in entries(of: home.appendingPathComponent(top, isDirectory: true)) {
                let name = url.lastPathComponent
                guard only?.contains(top + "/" + name) ?? true, !excluded.contains(top + "/" + name),
                      let values = try? url.resourceValues(forKeys: Set(keys)), !skipped(name, values) else { continue }
                // A git repository lying loose (or inside a loose folder) is one item, as a package is: it is never
                // looked into, so nothing in it is suggested out of it (which took tracked files from it).
                if values.isDirectory == true, values.isPackage != true, !isRepository(url) {
                    // A folder of nothing but songs, films, archives or installers is not shown, not even by name.
                    if holdsOnlyLeftOut(url) { continue }
                    folderList.append(folder(url, path: top + "/" + name, values: values))
                } else if !isLeftOut(name) {
                    loose.append(item(url, path: top + "/" + name, values: values, top: nil))
                }
            }
        }
        for url in extra {
            let path = Self.path(of: url, home: home)
            guard only?.contains(path) ?? true, !loose.contains(where: { $0.path == path }), !folderList.contains(where: { $0.top.path == path }),
                  let values = try? url.resourceValues(forKeys: Set(keys)) else { continue }
            if values.isDirectory == true, values.isPackage != true, !isRepository(url) {
                folderList.append(folder(url, path: path, values: values))
            } else {
                loose.append(item(url, path: path, values: values, top: nil))
            }
        }
        // Reading a picture's words takes Vision about half a second, so loose files are read side by side: the
        // single files, and every file inside a loose folder.
        var reads: [(folder: Int?, index: Int)] = loose.indices.map { (nil, $0) }
        for (number, each) in folderList.enumerated() {
            reads += each.items.indices.filter { !each.items[$0].isFolder }.map { (number, $0) }
        }
        let read = Gathered(count: reads.count)
        let toRead: [File] = reads.map { place in place.folder.map { folderList[$0].items[place.index] } ?? loose[place.index] }
        DispatchQueue.concurrentPerform(iterations: toRead.count) { number in
            let entry = toRead[number]
            let url = Self.url(of: entry.path, home: home)
            let text = entry.size > 0 ? String((reading.loose(url).map(Self.oneLine) ?? "").prefix(mostCharacters)) : ""
            read.put(number, text: text, source: entry.inside == nil ? reading.source(url) : nil)
        }
        for (number, place) in reads.enumerated() {
            let (text, source) = read.got(number)
            func fill(_ entry: inout File) {
                entry.text = text
                entry.source = source
                // A package with no words is not called a scan: its name says what it is.
                entry.unreadable = entry.size > 0 && text.isEmpty && !entry.isPackage
            }
            if let folder = place.folder { fill(&folderList[folder].items[place.index]) } else { fill(&loose[place.index]) }
        }
        loose = loose.enumerated().sorted { a, b in
            let x = a.element.name.lowercased(), y = b.element.name.lowercased()
            return x == y ? a.offset < b.offset : x.unicodeScalars.lexicographicallyPrecedes(y.unicodeScalars)
        }.map(\.element)

        // The first five files of each folder are read: the word search looks at their words.
        for path in order {
            guard var files = folders[path], !files.isEmpty else { continue }
            for index in files.indices.prefix(5) {
                files[index].text = String((reading.kept(home.appendingPathComponent(files[index].path)).map(Self.oneLine) ?? "").prefix(mostCharacters))
            }
            folders[path] = files
        }

        var survey = HomeSurvey(home: home, folders: folders, order: order, loose: loose, cutShort: cutShort)
        survey.repositories = repositories
        survey.looseFolders = folderList
        survey.markCopies()
        survey.leaveOutOfTheKept(extra.map { Self.path(of: $0, home: home) })
        return survey
    }

    /// Takes what is asked about outright (dropped on the Filing page) out of the kept folders: for this survey it
    /// is loose, not kept. Left in, a file dropped from a kept folder was shown to the model twice, as a loose
    /// file and as one of the files that folder already keeps, and the answer was that it is where it
    /// belongs. (Done last: a copy of a dropped file lying in Downloads is still marked as its copy.)
    mutating func leaveOutOfTheKept(_ asked: [String]) {
        for path in asked {
            if folders[path] != nil {
                // A folder: it and every folder in it.
                let inside = path + "/"
                for key in folders.keys where key == path || key.hasPrefix(inside) { folders[key] = nil }
                order.removeAll { $0 == path || $0.hasPrefix(inside) }
                repositories = repositories.filter { $0 != path && !$0.hasPrefix(inside) }
            } else if let slash = path.lastIndex(of: "/") {
                // A file: no longer one of its folder's.
                let parent = String(path[..<slash])
                folders[parent]?.removeAll { $0.path == path }
            }
        }
    }

    /// A file named by its path from the home, or by its whole path when it is outside the home.
    public static func url(of path: String, home: URL) -> URL {
        path.hasPrefix("/") ? URL(fileURLWithPath: path) : home.appendingPathComponent(path)
    }

    public func url(of file: File) -> URL { Self.url(of: file.path, home: home) }

    /// How a file is named to the model: its path from the home, or its whole path when it is outside the home.
    public static func path(of url: URL, home: URL) -> String {
        let full = url.standardized.path, homePath = home.standardized.path + "/"
        return full.hasPrefix(homePath) ? String(full.dropFirst(homePath.count)) : full
    }

    /// Endings of files the filing assistant is never shown, beside what their kind says (`isLeftOut`): kinds this
    /// Mac may not know, and installers that call themselves no archive.
    static let leftOutEndings: Set<String> = [
        // Sound
        "mp3", "m4a", "m4b", "aac", "wav", "aif", "aiff", "flac", "alac", "ogg", "oga", "opus", "wma", "mid", "midi",
        // Film
        "mp4", "m4v", "mov", "avi", "mkv", "webm", "wmv", "flv", "mpg", "mpeg", "3gp",
        // Archives
        "zip", "rar", "7z", "tar", "gz", "tgz", "bz2", "xz", "zst",
        // Installers and disk images
        "dmg", "pkg", "mpkg", "iso", "img",
    ]

    /// True for a file the filing assistant is never shown when it lies loose in Downloads or on the Desktop, or
    /// inside a folder there: sound, film, archives, installers and disk images. They are many, they are
    /// seldom kept, and their first words say nothing of where they belong: nothing of them is read, sent or
    /// paid for. Told by the name alone, so the counting before a run and the run itself agree. A file the user
    /// drops on the Filing page is asked about all the same.
    public static func isLeftOut(_ name: String) -> Bool {
        let ending = (name as NSString).pathExtension.lowercased()
        guard !ending.isEmpty else { return false }
        if leftOutEndings.contains(ending) { return true }
        guard let kind = UTType(filenameExtension: ending) else { return false }
        return [UTType.audio, .audiovisualContent, .archive, .diskImage].contains { kind.conforms(to: $0) }
    }

    /// How many items a folder holds at every depth, as a survey would list them (no hidden files, programs'
    /// folders, the insides of packages and repositories, or left-out files), counted up to `mostInside`.
    public static func countInside(_ folder: URL) -> Int {
        let keys: [URLResourceKey] = [.isDirectoryKey, .isPackageKey, .isSymbolicLinkKey, .isHiddenKey]
        guard let walker = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: keys,
                                                          options: [.skipsHiddenFiles, .skipsPackageDescendants]) else { return 0 }
        var count = 0
        while count < mostInside, let next = walker.nextObject() as? URL {
            let name = next.lastPathComponent
            guard let values = try? next.resourceValues(forKeys: Set(keys)), !skipped(name, values) else { continue }
            if values.isDirectory == true && values.isPackage != true {
                if programFolders.contains(name) || isRepository(next) { walker.skipDescendants() }
                if programFolders.contains(name) { continue }
            } else if isLeftOut(name) {
                continue
            }
            count += 1
        }
        return count
    }

    /// True for a folder whose files are all left out (`isLeftOut`), at every depth, and that holds at least one:
    /// a folder of songs, say, that a script of the user's gathers them in. Such a folder lying loose is not shown
    /// to the model at all, not even by its name. A folder with nothing in it, or with anything else in it (a
    /// document, a package, a git repository), is shown as before, with only what may be shown listed. Looked
    /// through until the first file that is not left out, and through at most `mostInside` items: a folder larger
    /// than that is shown.
    public static func holdsOnlyLeftOut(_ folder: URL) -> Bool {
        guard !isRepository(folder) else { return false }
        let keys: [URLResourceKey] = [.isDirectoryKey, .isPackageKey, .isSymbolicLinkKey, .isHiddenKey]
        guard let walker = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: keys,
                                                          options: [.skipsHiddenFiles, .skipsPackageDescendants]) else { return false }
        var leftOut = 0, seen = 0
        while let next = walker.nextObject() as? URL {
            seen += 1
            guard seen <= mostInside else { return false }
            let name = next.lastPathComponent
            guard let values = try? next.resourceValues(forKeys: Set(keys)), !skipped(name, values) else { continue }
            if values.isDirectory == true && values.isPackage != true {
                // A repository is one item the model is shown; a program's folder is never looked into.
                if isRepository(next) { return false }
                if programFolders.contains(name) { walker.skipDescendants() }
                continue
            }
            guard isLeftOut(name) else { return false }
            leftOut += 1
        }
        return leftOut > 0
    }

    /// Hidden files, aliases and the Finder's own files are not the user's.
    static func skipped(_ name: String, _ values: URLResourceValues) -> Bool {
        name.hasPrefix(".") || name == "Icon\r" || values.isHidden == true || values.isSymbolicLink == true
    }

    /// Text on one line, its runs of spaces and line breaks made single spaces.
    public static func oneLine(_ text: String) -> String {
        text.split(whereSeparator: { $0.isWhitespace || $0.isNewline }).joined(separator: " ")
    }

    /// Notes for each loose file (single, or inside a loose folder) that is an exact copy of a kept file, byte for
    /// byte, and for each loose folder that is an exact copy of a kept folder, file for file. Only kept files of
    /// the same size are read. The model is told which are copies, and only those may go to the Trash unasked.
    mutating func markCopies() {
        func isFile(_ file: File) -> Bool { !file.isFolder && !file.isPackage && file.size > 0 }
        let sizes = Set(everyLooseItem.filter(isFile).map(\.size))
        var bySize: [Int64: [String]] = [:]
        if !sizes.isEmpty {
            for path in order {
                for file in folders[path] ?? [] where sizes.contains(file.size) { bySize[file.size, default: []].append(file.path) }
            }
        }
        func copy(of file: File) -> String? {
            guard isFile(file), let candidates = bySize[file.size] else { return nil }
            let mine = Self.url(of: file.path, home: home)
            // A dropped file that is itself kept is not a copy of itself.
            return candidates.first { $0 != file.path && Self.sameBytes(mine, home.appendingPathComponent($0)) }
        }
        for index in loose.indices { loose[index].identicalTo = copy(of: loose[index]) }
        for number in looseFolders.indices {
            for index in looseFolders[number].items.indices {
                looseFolders[number].items[index].identicalTo = copy(of: looseFolders[number].items[index])
            }
        }
        markFolderCopies()
    }

    /// A loose folder is an exact copy of a kept folder when both hold the same files under the same names at the
    /// same places inside, each pair the same byte for byte (and nothing else but folders).
    mutating func markFolderCopies() {
        let candidates = looseFolders.indices.filter { !looseFolders[$0].summarized && looseFolders[$0].top.files > 0
            && !looseFolders[$0].items.contains { $0.isPackage } }
        guard !candidates.isEmpty else { return }
        // Every kept folder's files at every depth: how many, and their sizes together.
        var totals: [String: (count: Int, size: Int64)] = [:]
        for path in order {
            let files = folders[path] ?? []
            guard !files.isEmpty else { continue }
            let size = files.reduce(Int64(0)) { $0 + $1.size }
            var at = path
            while true {
                let had = totals[at] ?? (0, 0)
                totals[at] = (had.count + files.count, had.size + size)
                guard let slash = at.lastIndex(of: "/") else { break }
                at = String(at[..<slash])
            }
        }
        for number in candidates {
            let folder = looseFolders[number]
            let mine = folder.items.filter { !$0.isFolder }
            let size = mine.reduce(Int64(0)) { $0 + $1.size }
            let inside = Dictionary(mine.map { (String($0.path.dropFirst(folder.top.path.count + 1)), $0) }, uniquingKeysWith: { first, _ in first })
            let match = order.first { kept in
                guard let total = totals[kept], total.count == mine.count, total.size == size,
                      kept != folder.top.path, !kept.hasPrefix(folder.top.path + "/") else { return false }
                // The kept folder's files, by their place inside it.
                var theirs: [(String, File)] = []
                for path in order where path == kept || path.hasPrefix(kept + "/") {
                    for file in folders[path] ?? [] { theirs.append((String(file.path.dropFirst(kept.count + 1)), file)) }
                }
                guard theirs.count == inside.count, theirs.allSatisfy({ inside[$0.0]?.size == $0.1.size }) else { return false }
                return theirs.allSatisfy { Self.sameBytes(Self.url(of: inside[$0.0]!.path, home: home), home.appendingPathComponent($0.1.path)) }
            }
            looseFolders[number].top.identicalTo = match
        }
    }

    static func sameBytes(_ a: URL, _ b: URL) -> Bool {
        guard let x = try? FileHandle(forReadingFrom: a), let y = try? FileHandle(forReadingFrom: b) else { return false }
        defer { try? x.close(); try? y.close() }
        while true {
            let one = (try? x.read(upToCount: 1 << 20)) ?? Data()
            let two = (try? y.read(upToCount: 1 << 20)) ?? Data()
            if one != two { return false }
            if one.isEmpty { return true }
        }
    }
}

/// What side-by-side reads found, kept under a lock.
private final class Gathered: @unchecked Sendable {
    private var texts: [String]
    private var sources: [String?]
    private let lock = NSLock()

    init(count: Int) {
        texts = Array(repeating: "", count: count)
        sources = Array(repeating: nil, count: count)
    }

    func put(_ index: Int, text: String, source: String?) {
        lock.lock(); defer { lock.unlock() }
        texts[index] = text
        sources[index] = source
    }

    func got(_ index: Int) -> (String, String?) {
        lock.lock(); defer { lock.unlock() }
        return (texts[index], sources[index])
    }
}
