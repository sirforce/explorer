import Foundation

/// The request the filing assistant sends for one batch of loose files: the outline of the top of the home, a
/// word search's shortlist of folders, and the loose files.
///
/// Where a file goes is left to the model: whether it fits a folder that is there, needs a new folder (of any
/// kind, anywhere in the home) or should stay where it is. The rules hold only what is wrong whatever the files
/// say, and the program checks both on its own account (`FilingAssistant`).
///
/// The Trash only for a file marked as identical to a filed file: anything else in the Trash is a file lost.
///
/// Never into a git repository. A repository is kept by a program that tracks every file in it, so a download
/// moved into one is a change waiting to be committed; and a repository looks like the right place for exactly
/// such files, a read-me, a patch or a screenshot of the project, being named for the project and full of files
/// like them. In tests every model moved every such download into the repository, in every run, and marking the
/// folder as a repository did not stop one of them; with the rule none was moved. So the rule is said outright,
/// every repository a request shows is marked as one, and nothing inside a repository is shown at all. The rule
/// speaks of the mark, as the Trash rule speaks of the mark on a copy: which folders are repositories is the
/// program's to know (it looks for ".git"), not the model's to guess from a folder that looks like code.
public enum FilingPrompt {
    public static let bare = "Below is someone's home folder: the folders they already keep files in, and a list of loose files. "
        + "For each loose file, say where it should go."
    public static let rules = """
        Rules:
        - Send a file to the Trash only when it is marked as identical to a filed file.
        - Never move a file into a folder marked as a git repository.
        """
    public static let format = "Answer for every loose file. action is move, trash or leave. For move, to is the folder's path as written "
        + "below (for a new folder, the path it should have). For trash and leave, to is empty. Keep reason to a few words."
    /// How to answer when loose folders are among what is asked about (the lab's `big_folders.FORMAT_FOLDERS`,
    /// EXPERIMENTS.md section 11, word for word): one answer for a folder goes for everything in it. With the plain
    /// line above, which says "every loose file", the models answered for every file inside a folder one by one.
    public static let formatFolders = "Answer for every loose file and every loose folder. An answer for a folder is for everything in it: answer for a "
        + "file or folder inside it only when that one should go somewhere else. action is move, trash or leave. For move, to "
        + "is the folder's path as written below (for a new folder, the path it should have). To move a loose folder, to is "
        + "the path the folder itself should have; where a folder is already there, what is in the loose folder joins it. "
        + "For trash and leave, to is empty. Keep reason to a few words."

    /// The shape of the answer, given to the model as a strict JSON schema (JSON text).
    public static let schema: Data = {
        let item: [String: Any] = [
            "type": "object", "additionalProperties": false, "required": ["file", "action", "to", "reason"],
            "properties": ["file": ["type": "string"], "action": ["type": "string", "enum": ["move", "trash", "leave"]],
                           "to": ["type": "string"], "reason": ["type": "string"]],
        ]
        let whole: [String: Any] = ["type": "object", "additionalProperties": false, "required": ["files"],
                                    "properties": ["files": ["type": "array", "items": item]]]
        return (try? JSONSerialization.data(withJSONObject: whole, options: [.sortedKeys])) ?? Data()
    }()

    /// The whole request for one batch of single files. `proposed` are new folders earlier batches proposed.
    public static func text(for batch: [HomeSurvey.File], survey: HomeSurvey, shortlist: FolderShortlist, proposed: [String]) -> String {
        text(lines: looseFiles(batch), search: batch, survey: survey, shortlist: shortlist, proposed: proposed)
    }

    /// The whole request: the instructions, the folders a word search finds for `search` (every file asked about
    /// in this request) and those in `also`, the new folders earlier requests proposed, and the lines of what is
    /// asked about. `folderAnswers`: loose folders are among what the run asks about.
    public static func text(lines: String, search: [HomeSurvey.File], survey: HomeSurvey, shortlist: FolderShortlist, proposed: [String],
                            also: Set<String> = [], folderAnswers: Bool = false) -> String {
        var text = bare + "\n\n" + rules + "\n\n" + (folderAnswers ? formatFolders : format) + "\n\n"
            + folders(for: search, survey: survey, shortlist: shortlist, also: also)
        let carried = Array(Set(proposed)).sorted(by: FolderShortlist.precedes)
        if !carried.isEmpty {
            text += "\n\nNEW FOLDERS ALREADY PROPOSED FOR EARLIER FILES (use one of these when a file belongs in it)\n" + carried.joined(separator: "\n")
        }
        return text + "\n\n" + lines
    }

    /// The folders part: the top two levels of the home with what each holds, then the folders a word search
    /// finds likely for these files (and those in `also`), each with its newest files and the folders in it.
    ///
    /// The folders beside a folder are named once. A folder's own "beside it" line is left out where the request
    /// names them anyway: where its parent is shown too (that folder's "folders in it" line, a few lines up),
    /// and for the folders of the top two levels (the outline lists every one of those). Said for every folder
    /// shown, those lines were a third to three fifths of a request, and the answers were the same without them
    /// (the lab's section 15).
    public static func folders(for batch: [HomeSurvey.File], survey: HomeSurvey, shortlist: FolderShortlist, also: Set<String> = []) -> String {
        let folders = survey.folders
        var shown = also.filter { folders[$0] != nil }
        for entry in batch {
            for folder in shortlist.likely(entry) {
                shown.insert(folder)
                let parent = FolderShortlist.parent(folder)
                if !parent.isEmpty { shown.insert(parent) }
            }
            for folder in shortlist.named(entry) {
                shown.insert(folder)
                shown.formUnion(shortlist.children[folder, default: []].prefix(12))
            }
        }
        let outline = survey.order.filter { $0.filter { $0 == "/" }.count <= 1 }.sorted(by: FolderShortlist.precedes)
        var lines = ["THE TOP OF THE HOME FOLDER, each folder with how many files are in it and its newest one (\(folders.count) folders in all)"]
        for folder in outline {
            let files = folders[folder] ?? []
            let inside = shortlist.children[folder, default: []].count
            let holds: String
            if survey.repositories.contains(folder) {
                holds = "a git repository"
            } else if let newest = newest(files, most: 1).first {
                holds = "\(files.count) file\(files.count == 1 ? "" : "s"), newest: \(newest.name)"
            } else if inside > 0 {
                holds = "no files of its own, \(inside) folder\(inside == 1 ? "" : "s") in it"
            } else {
                holds = "empty"
            }
            lines.append("\(folder)/  (\(holds))")
        }
        lines += ["", "FOLDERS THAT MAY MATTER FOR THESE FILES (found by a word search; each with its file count, its newest three files "
                  + "and the folders in it)"]
        for folder in shown.sorted(by: FolderShortlist.precedes) {
            lines.append(line(folder, files: folders[folder] ?? [], inside: shortlist.children[folder, default: []],
                              repository: survey.repositories.contains(folder)))
            let parent = FolderShortlist.parent(folder)
            // Named already: by its parent's "folders in it" line, or by the outline.
            if shown.contains(parent) || folder.filter({ $0 == "/" }).count <= 1 { continue }
            let beside = shortlist.children[parent, default: []].filter { $0 != folder }
                .map(FolderShortlist.name).sorted(by: FolderShortlist.precedes)
            if !beside.isEmpty { lines.append("    beside it: " + listed(beside)) }
        }
        return lines.joined(separator: "\n")
    }

    public static let wantedMoved = "    they want this moved: suggest a folder other than where it is now"

    /// The line under an item the user wants moved (Suggest Another Place): somewhere other than where it is now,
    /// and other than `turnedDown`, the folders the user turned down for it before (paths from the home). None
    /// for an item that was not asked about that way.
    public static func wanted(_ turnedDown: [String]?) -> [String] {
        guard let turnedDown else { return [] }
        var line = wantedMoved
        if !turnedDown.isEmpty { line += ", and other than " + turnedDown.joined(separator: "; ") }
        return [line]
    }

    /// The loose files, each with its date, what is known of it and its first words.
    public static func looseFiles(_ batch: [HomeSurvey.File]) -> String {
        (["LOOSE FILES"] + batch.flatMap { lines(for: $0) }).joined(separator: "\n")
    }

    /// The lines of a folder: how many files it holds and, for a loose folder that is an exact copy of a kept one,
    /// which. `below`: only some of what is in it follows in this request. `summary`: a folder too large to list,
    /// shown by the names at its top.
    public static func lines(forFolder entry: HomeSurvey.File, below: (shown: Int, of: Int)? = nil, summary: Bool = false) -> [String] {
        let count = summary && entry.files >= HomeSurvey.mostInside ? "\(entry.files) or more files" : "\(entry.files) file\(entry.files == 1 ? "" : "s")"
        var lines = [entry.path + "/", "    changed " + day(entry.modified) + "; a folder holding " + count]
        if let copy = entry.identicalTo { lines.append("    identical to the filed folder " + copy) }
        if let below {
            lines.append("    below: \(below.shown) of the \(below.of) files and folders in it (the rest are asked about separately)")
        }
        if summary, !entry.text.isEmpty { lines.append("    holds: " + entry.text) }
        return lines
    }

    /// The lines of one file (or of a folder, by `lines(forFolder:)`).
    public static func lines(for entry: HomeSurvey.File) -> [String] {
        var lines: [String] = []
        do {
            if entry.isFolder { return self.lines(forFolder: entry) }
            lines.append(entry.path)
            var notes = ["changed " + day(entry.modified)]
            if let source = entry.source { notes.append("downloaded from " + source) }
            if entry.size == 0 {
                notes.append("empty file")
            } else if entry.unreadable {
                notes.append("nothing in it could be read (a scan or a picture)")
            }
            lines.append("    " + notes.joined(separator: "; "))
            if let copy = entry.identicalTo {
                lines.append("    identical to the filed file " + copy)
            } else if !entry.text.isEmpty {
                lines.append("    says: " + entry.text)
            }
        }
        return lines
    }

    /// A folder as the shortlist shows it: how many files it holds, its newest three, and the folders in it. A
    /// git repository is said to be one, and no more: it is not looked into.
    static func line(_ folder: String, files: [HomeSurvey.File], inside: [String], repository: Bool = false) -> String {
        if repository { return "\(folder)/  (a git repository)" }
        var line = "\(folder)/  (\(files.count) file\(files.count == 1 ? "" : "s"))"
        for file in newest(files, most: 3) { line += "\n    " + file.name }
        if !inside.isEmpty {
            line += "\n    folders in it: " + listed(inside.map(FolderShortlist.name).sorted(by: FolderShortlist.precedes))
        }
        return line
    }

    static func listed(_ names: [String]) -> String {
        names.prefix(25).joined(separator: ", ") + (names.count > 25 ? " and \(names.count - 25) more" : "")
    }

    /// The newest files first; of files changed at the same moment, the first by name.
    static func newest(_ files: [HomeSurvey.File], most: Int) -> [HomeSurvey.File] {
        Array(files.enumerated().sorted { a, b in
            a.element.modified == b.element.modified ? a.offset < b.offset : a.element.modified > b.element.modified
        }.prefix(most).map(\.element))
    }

    /// A date as the lab wrote it: the day, in the Mac's time zone.
    static func day(_ date: Date) -> String {
        let parts = Calendar.current.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
    }
}

/// A plain word search over the kept folders: which ones share rare words with a loose file (the filing lab's
/// `Finder`). A large home cannot be shown whole; this picks the part of it that matters for a batch.
public struct FolderShortlist: Sendable {
    let count: Int
    let pathWords: [String: Set<String>]
    let own: [String: Set<String>]
    let index: [String: Set<String>]
    let byOwn: [String: Set<String>]
    let weight: [String: Double]
    let ownWeight: [String: Double]
    /// The folders in each folder, in order of name ("" for the top of the home).
    public let children: [String: [String]]

    static let stop: Set<String> = Set("the and for with from this that are was were has have not you your our into per all due new old pdf docx xlsx txt jpg png"
        .split(separator: " ").map(String.init))

    public init(_ survey: HomeSurvey) {
        var pathWords: [String: Set<String>] = [:], own: [String: Set<String>] = [:]
        var index: [String: Set<String>] = [:], byOwn: [String: Set<String>] = [:]
        var children: [String: [String]] = [:]
        for folder in survey.order {
            let files = survey.folders[folder] ?? []
            let inPath = Set(Self.words(folder.replacingOccurrences(of: "/", with: " ")))
            own[folder] = Set(Self.words(Self.name(folder)))
            for word in own[folder]! { byOwn[word, default: []].insert(folder) }
            var bag = inPath
            for file in files.prefix(40) { bag.formUnion(Self.words(file.name)) }
            for file in files.prefix(5) { bag.formUnion(Self.words(file.text)) }
            pathWords[folder] = inPath
            for word in bag { index[word, default: []].insert(folder) }
            children[Self.parent(folder), default: []].append(folder)
        }
        let count = max(1, survey.order.count)
        self.count = survey.order.count
        self.pathWords = pathWords
        self.own = own
        self.index = index
        self.byOwn = byOwn
        weight = index.mapValues { log(1 + Double(count) / Double($0.count)) }
        ownWeight = byOwn.mapValues { log(1 + Double(count) / Double($0.count)) }
        self.children = children
    }

    /// The folders most likely for a file, by the rare words it shares with them; a word in a folder's own path
    /// counts twice. Of folders that score the same, the first by path.
    public func likely(_ file: HomeSurvey.File, most: Int = 6) -> [String] {
        var score: [String: Double] = [:]
        for word in Set(Self.words(file.name + " " + file.text)).sorted() {
            guard let found = index[word], Double(found.count) <= 0.5 * Double(count) else { continue }
            for folder in found {
                score[folder, default: 0] += weight[word]! * (pathWords[folder]!.contains(word) ? 2 : 1)
            }
        }
        return score.sorted { $0.value == $1.value ? Self.precedes($0.key, $1.key) : $0.value > $1.value }.prefix(most).map(\.key)
    }

    /// Folders whose own name is wholly in the file's name or words ("Birch Dental"), rarest names first. A file
    /// for something new of theirs belongs under such a folder even when nothing in it mentions the new thing.
    public func named(_ file: HomeSurvey.File, most: Int = 3) -> [String] {
        let asked = Set(Self.words(file.name + " " + file.text))
        var found = Set<String>()
        for word in asked { found.formUnion(byOwn[word] ?? []) }
        let whole = found.compactMap { folder -> (Double, String)? in
            guard let name = own[folder], !name.isEmpty, name.isSubset(of: asked) else { return nil }
            return (name.sorted().reduce(0) { $0 + ownWeight[$1]! }, folder)
        }
        let rare = log(1 + Double(count) / max(1.0, 0.01 * Double(count)))
        // As the lab sorted them: by weight and then by path, both from the largest.
        return whole.sorted { $0.0 == $1.0 ? Self.precedes($1.1, $0.1) : $0.0 > $1.0 }.prefix(most).filter { $0.0 >= rare }.map(\.1)
    }

    /// Words of three letters or more, lowercased, without the commonest ones.
    public static func words(_ text: String) -> [String] {
        var found: [String] = []
        var word = String.UnicodeScalarView()
        func end() {
            if word.count >= 3 {
                let made = String(word)
                if !stop.contains(made) { found.append(made) }
            }
            word = String.UnicodeScalarView()
        }
        for scalar in text.lowercased().unicodeScalars {
            if ("a"..."z").contains(scalar) || ("0"..."9").contains(scalar) { word.append(scalar) } else { end() }
        }
        end()
        return found
    }

    static func parent(_ folder: String) -> String {
        guard let slash = folder.lastIndex(of: "/") else { return "" }
        return String(folder[..<slash])
    }

    static func name(_ folder: String) -> String {
        guard let slash = folder.lastIndex(of: "/") else { return folder }
        return String(folder[folder.index(after: slash)...])
    }

    /// Order by code point, as the lab's sorting was.
    static func precedes(_ a: String, _ b: String) -> Bool { a.unicodeScalars.lexicographicallyPrecedes(b.unicodeScalars) }
}
