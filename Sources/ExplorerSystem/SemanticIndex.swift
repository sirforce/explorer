import Accelerate
import AppKit
import CoreML
import CoreServices
import ExplorerCore
import Foundation
import NaturalLanguage
import Network
import PDFKit

// Search by meaning. The text of documents is cut into passages, each passage (with the folders and the name
// of its file in front) is turned into a list of numbers by a model on this Mac, nothing sent anywhere, and a
// search turns the words asked for into the same kind of list and takes the passages that lie closest.
// Spotlight finds the words; this finds what is meant.
//
// The model: an open one trained for search, run with Apple's Core ML (`CoreMLTextEmbedding`), when its files
// are on this Mac; Apple's own general model (`AppleTextEmbedding`) otherwise, which finds far less.
//
// Exact words: a model's vector does not hold a number, a code or an unusual name exactly, so the index also
// keeps, for each file, which such words it holds (`RareWords`), and a file that holds the ones asked for
// stands higher for it.
//
// Pictures: with a picture model on this Mac as well (`PictureEmbedding`), a picture is also turned into a
// list of numbers by what it shows (and so are a few pictures out of a film, and the pages of a PDF that are
// scans), and a search looks among the pictures with the same words; a file is then as close as the closer of
// the two, its words or its picture.

/// One file found by meaning.
public struct SemanticMatch: Sendable, Equatable {
    public var url: URL
    /// How close the file's best passage is to what was asked: 1 the same, 0 unrelated.
    public var score: Float
    /// The start of that passage.
    public var snippet: String
    /// True when what was typed is the file's name, or part of it: such a file is listed before the ones
    /// found by meaning alone, whatever its score.
    public var byName: Bool

    public init(url: URL, score: Float, snippet: String, byName: Bool = false) {
        self.url = url
        self.score = score
        self.snippet = snippet
        self.byName = byName
    }
}

/// What the index holds, and whether it is being built.
public struct SemanticIndexStatus: Sendable, Equatable {
    /// False when Apple's model is not on this Mac: nothing can be indexed or searched.
    public var modelAvailable = true
    public var files = 0
    public var passages = 0
    public var isBuilding = false
    /// How long the last build took (or has taken so far).
    public var seconds: Double = 0
    /// The model in use, by its name.
    public var model = ""
    /// A match that scores at least this is close to what was asked; under it, it is only the nearest
    /// there is. Nil when the model's scores do not tell a match from none.
    public var closeScore: Float?
    /// While building: the documents to read, and how many of them have been read.
    public var filesFound = 0
    public var filesRead = 0
    /// Goes up each time what the index holds changes: a build that found nothing new, changed or gone
    /// leaves it as it was, which tells whoever shows results that they still stand.
    public var revision = 0
    /// Films and sound recordings whose transcript is still to be made (the service makes them in the
    /// background, one at a time); until then they are found by their names and places alone.
    public var videosWaiting = 0
    public var recordingsWaiting = 0
    /// True while a build only reads what is new or has changed since the index was made (the rest is
    /// kept as it is): `filesFound` then counts those documents alone, and may be none.
    public var changedOnly = false
    /// Documents in the folders that are not read because there are more than the index takes
    /// (`SemanticIndex.maxDocuments`): the oldest, by when they were last opened or changed.
    public var filesLeftOut = 0
    /// While the search model is being fetched (once, the first time; `SemanticModelDownload`): how far,
    /// from 0 to 1. Nothing is indexed until it is in.
    public var modelDownload: Double?
    /// True when the search model could not be fetched: Apple's general model is used until the app
    /// starts again, when it is tried once more.
    public var modelDownloadFailed = false
    /// How many of the files are pictures and films read by what they show (none without a picture model).
    /// (PDFs whose scanned pages are read that way are not counted.)
    public var pictures = 0
    /// While the picture model is being fetched (once; `SemanticModelDownload.pictures`): how far, from 0 to
    /// 1. Documents are indexed and searched meanwhile; pictures are found by their words until it is in.
    public var pictureModelDownload: Double?
    /// True when the picture model could not be fetched: it is tried again later (not when what came was
    /// not the published file: then when the app next starts).
    public var pictureModelDownloadFailed = false
    /// True while the picture model is wanted and not fetched because the connection costs (a phone's
    /// hotspot, Low Data Mode) and nobody asked for it by hand: it is fetched once the Mac is on another.
    public var pictureModelWaits = false

    public init() {}
}

/// Turns text into a list of numbers such that texts of like meaning get lists that lie close together.
public protocol TextEmbedding: Sendable {
    /// The model's name: an index made with one model is not searched with another.
    var name: String { get }
    var dimension: Int { get }
    /// True for a model whose vectors have much in common whatever the text (Apple's general one): the
    /// common part is then taken off before vectors are compared. False for a model trained for search.
    var needsCentring: Bool { get }
    /// The score from which a match is close to what was asked, when the model's scores tell.
    var closeScore: Float? { get }
    /// The most a passage may cost, and what a text costs, in the model's own measure (its tokens; for
    /// Apple's model, words). A passage that costs more is cut off by the model.
    var passageBudget: Int { get }
    func cost(of text: String) -> Int
    /// Nil when the text gives nothing (it is empty, or the model cannot read it). `isQuery` says the text
    /// is what is being looked for, which some models are told.
    func vector(for text: String, isQuery: Bool) -> [Float]?
}

/// Apple's own model: `NLContextualEmbedding` for English, the mean of a passage's token vectors. It reads at
/// most 256 tokens at a time and drops the rest (measured 2026-11-26), which is why text is cut into
/// passages first. One model per thread at work: they are kept and handed out.
public final class AppleTextEmbedding: TextEmbedding, @unchecked Sendable {
    public let name = "apple-contextual-en"
    public let dimension: Int
    public let needsCentring = true
    /// Its scores do not separate a close match from an unrelated one.
    public let closeScore: Float? = nil
    /// 150 words stay under the model's 256 tokens for ordinary prose.
    public let passageBudget = 150
    public func cost(of text: String) -> Int { text.split(whereSeparator: { $0.isWhitespace }).count }
    private let lock = NSLock()
    private var idle: [NLContextualEmbedding] = []

    /// Nil when the model's data is not on this Mac. (It is never fetched here.)
    public init?() {
        guard let model = NLContextualEmbedding(language: .english), model.hasAvailableAssets, (try? model.load()) != nil else { return nil }
        dimension = model.dimension
        idle = [model]
    }

    private func borrow() -> NLContextualEmbedding? {
        lock.lock()
        if let model = idle.popLast() {
            lock.unlock()
            return model
        }
        lock.unlock()
        guard let model = NLContextualEmbedding(language: .english), (try? model.load()) != nil else { return nil }
        return model
    }

    private func giveBack(_ model: NLContextualEmbedding) {
        lock.lock()
        idle.append(model)
        lock.unlock()
    }

    public func vector(for text: String, isQuery: Bool) -> [Float]? {
        guard !text.isEmpty, let model = borrow() else { return nil }
        defer { giveBack(model) }
        guard let result = try? model.embeddingResult(for: text, language: .english) else { return nil }
        var sum = [Double](repeating: 0, count: dimension)
        var tokens = 0
        result.enumerateTokenVectors(in: text.startIndex..<text.endIndex) { vector, _ in
            for index in 0..<min(vector.count, sum.count) { sum[index] += vector[index] }
            tokens += 1
            return true
        }
        guard tokens > 0 else { return nil }
        return sum.map { Float($0 / Double(tokens)) }
    }
}

/// An open model trained for search, run with Apple's Core ML: a BERT-family model converted once
/// (`scripts/semantic/convert.py`) and kept in a folder with its vocabulary and a small description. The
/// vector is the model's own for the passage (its first position), at length 1. Words are cut into the
/// model's pieces by Explorer's own `WordPieceTokenizer`.
///
/// The model comes in two makes, which give the same vectors. Kept as one function to each of its lengths
/// (`Info.functions`, in `engine.mlmodelc`), with every shape fixed and its attention written out, it runs
/// on the neural engine: passages are read there, at next to no cost to the processor and several times as
/// fast. Kept as one function that takes a list of lengths (`model.mlmodelc`, the make Explorer published
/// first), Core ML runs none of it on the neural engine, and it is read on the processor, on a few copies
/// at once.
public final class CoreMLTextEmbedding: TextEmbedding, @unchecked Sendable {
    /// What `info.json` in the model's folder says.
    struct Info: Codable {
        var name: String
        var dimension: Int
        var maxTokens: Int
        /// What the model wants in front of what is being looked for.
        var queryPrefix: String
        var lowercases: Bool
        /// The lengths the converted model takes; a passage is padded up to the next one. (A model that
        /// takes any length is prepared anew for every new length: indexing then takes minutes.)
        var sizes: [Int]?
        /// The score from which a match is close to what was asked, measured for this model.
        var closeScore: Float?
        /// For the make with one function to each length: what the functions' names begin with ("embed_"
        /// for `embed_32` … `embed_512`). Nil for the make that is one function for all lengths.
        var functions: String?
    }

    /// The compiled model of each make. (They are named apart so that an Explorer from before the second
    /// make reads a folder that holds it as no model, and fetches the one it knows, in place of loading one
    /// function of it and getting no answer for any other length.)
    static let compiledForProcessor = "model.mlmodelc"
    static let compiledForEngine = "engine.mlmodelc"

    public let name: String
    public let dimension: Int
    public let needsCentring = false
    public let closeScore: Float?
    public let passageBudget: Int
    /// True for the make that is read on the neural engine (one function to a length).
    public let runsOnEngine: Bool
    private let info: Info
    private let tokenizer: WordPieceTokenizer
    private let compiled: URL
    /// A Core ML model is used from one thread at a time. On the processor there are a few copies: the ones
    /// not in use wait in `free`, and `gate` lets in as many threads as there are copies.
    private var free: [MLModel]
    private let gate: DispatchSemaphore
    private let lock = NSLock()
    /// Three copies read about 35 full passages a second on a Mac, one reads 22, six read 39 (measured
    /// 2026-11-26).
    static let copies = 3
    /// The functions loaded so far, by length: on the neural engine (for passages), and on the processor
    /// (for a question, and for a length the neural engine would not take). Each is loaded when it is first
    /// needed. Guarded by `lock`; one load runs at a time on each (`loadingEngine`, `loadingProcessor`:
    /// apart, so that a question never waits for the neural engine), and one reading at a time on each
    /// (`asking`, `askingProcessor`).
    private var onEngine: [Int: MLModel] = [:]
    private var onProcessor: [Int: MLModel] = [:]
    private var refused: Set<Int> = []
    private let loadingEngine = NSLock()
    private let loadingProcessor = NSLock()
    private let asking = NSLock()
    private let askingProcessor = NSLock()

    /// Nil when the folder does not hold a model that can be loaded: `info.json`, `vocab.txt` and the
    /// compiled model.
    public init?(folder: URL) {
        guard let data = try? Data(contentsOf: folder.appendingPathComponent("info.json")),
              let info = try? JSONDecoder().decode(Info.self, from: data),
              let tokenizer = WordPieceTokenizer(vocabularyFile: folder.appendingPathComponent("vocab.txt"), lowercases: info.lowercases) else { return nil }
        self.info = info
        self.tokenizer = tokenizer
        name = info.name
        dimension = info.dimension
        closeScore = info.closeScore
        // The opening and the closing piece are the model's own.
        passageBudget = info.maxTokens - 2
        if let functions = info.functions {
            // One function to a length. The shortest is loaded on the processor, which takes a moment: it
            // shows that the model loads, and it is what a question is read with.
            let compiled = folder.appendingPathComponent(Self.compiledForEngine, isDirectory: true)
            guard let shortest = (info.sizes ?? []).min(),
                  let first = Self.function(functions + String(shortest), of: compiled, units: .cpuOnly) else { return nil }
            self.compiled = compiled
            runsOnEngine = true
            free = []
            gate = DispatchSemaphore(value: 1)
            onProcessor[shortest] = first
        } else {
            let compiled = folder.appendingPathComponent(Self.compiledForProcessor, isDirectory: true)
            let configuration = MLModelConfiguration()
            configuration.computeUnits = Self.computeUnits
            let models = (0..<Self.copies).compactMap { _ in try? MLModel(contentsOf: compiled, configuration: configuration) }
            guard !models.isEmpty else { return nil }
            self.compiled = compiled
            runsOnEngine = false
            free = models
            gate = DispatchSemaphore(value: models.count)
        }
    }

    /// Whether a folder's description says it holds the make with one function to a length. (Nothing is
    /// loaded for this: it is how a fetch tells the make it brings from the other, which may be in use.)
    static func saysEngineMake(_ folder: URL) -> Bool {
        guard let data = try? Data(contentsOf: folder.appendingPathComponent("info.json")),
              let info = try? JSONDecoder().decode(Info.self, from: data) else { return false }
        return info.functions != nil
    }

    /// What the make that is one function for all lengths runs on: the processor, which is the fastest for
    /// it by far (Core ML puts none of it on the neural engine). A benchmark can ask for another with
    /// EXPLORER_SEMANTIC_UNITS (all, gpu, ane).
    static var computeUnits: MLComputeUnits {
        switch ProcessInfo.processInfo.environment["EXPLORER_SEMANTIC_UNITS"] {
        case "all": return .all
        case "gpu": return .cpuAndGPU
        case "ane": return .cpuAndNeuralEngine
        default: return .cpuOnly
        }
    }

    /// What the make with one function to a length reads passages on: the neural engine. A benchmark can
    /// ask for the processor with EXPLORER_SEMANTIC_UNITS=cpu.
    static var engineUnits: MLComputeUnits {
        switch ProcessInfo.processInfo.environment["EXPLORER_SEMANTIC_UNITS"] {
        case "cpu": return .cpuOnly
        case "all": return .all
        case "gpu": return .cpuAndGPU
        default: return .cpuAndNeuralEngine
        }
    }

    /// A load that took longer than this was the system making the function ready for the neural engine.
    static let longLoad: TimeInterval = 5

    /// Loads one function of the model. The first time ever, the system makes it ready for the neural
    /// engine, which takes a while, and what that first load gives can run slower than what every later
    /// load gives (measured for the picture model, `CoreMLPictureEmbedding.part`): a load that took long is
    /// done once more.
    private static func function(_ name: String, of compiled: URL, units: MLComputeUnits) -> MLModel? {
        let configuration = MLModelConfiguration()
        configuration.computeUnits = units
        configuration.functionName = name
        let started = ProcessInfo.processInfo.systemUptime
        guard let first = try? MLModel(contentsOf: compiled, configuration: configuration) else { return nil }
        guard units != .cpuOnly, ProcessInfo.processInfo.systemUptime - started > longLoad else { return first }
        return (try? MLModel(contentsOf: compiled, configuration: configuration)) ?? first
    }

    /// The function for a length, loaded when it is not: on the neural engine for a passage; on the
    /// processor for a question (which is short and asked seldom, takes the processor a few thousandths of
    /// a second, and must not wait while the system makes a function ready for the neural engine) and for
    /// a length the neural engine would not load.
    private func function(length: Int, forQuestion: Bool) -> (model: MLModel, onEngine: Bool)? {
        guard let functions = info.functions else { return nil }
        let name = functions + String(length)
        if !forQuestion, Self.engineUnits != .cpuOnly, let model = engineFunction(name, length: length) { return (model, true) }
        return processorFunction(name, length: length).map { ($0, false) }
    }

    private func engineFunction(_ name: String, length: Int) -> MLModel? {
        func known() -> (model: MLModel?, refused: Bool) { lock.withLock { (onEngine[length], refused.contains(length)) } }
        var found = known()
        if found.model != nil || found.refused { return found.model }
        loadingEngine.lock()
        defer { loadingEngine.unlock() }
        // (Another thread may have loaded it while this one waited.)
        found = known()
        if found.model != nil || found.refused { return found.model }
        var made = Self.function(name, of: compiled, units: Self.engineUnits)
        // What the neural engine gives is compared once with what the processor gives for the same passage
        // (the model was measured on some Macs, not on every chip there is): where the two differ, this
        // length is read on the processor.
        if let engine = made, !agrees(engine, name: name, length: length) { made = nil }
        if made == nil { Log.search.error("semantic: length \(length, privacy: .public) is read on the processor") }
        lock.withLock {
            if let made { onEngine[length] = made } else { refused.insert(length) }
        }
        return made
    }

    /// From this closeness on, two answers for the same pieces are the same answer (the two makes, and the
    /// neural engine beside the processor, were measured at 0.9999 and more).
    static let sameAnswer: Float = 0.995

    /// Whether a function loaded for the neural engine answers as the processor does: a short passage,
    /// padded to the function's length, against the same passage read on the processor by the shortest
    /// function (which is loaded already; padding does not change a passage's vector). Loading every
    /// length on the processor as well, to compare like with like, took two seconds and more a length.
    private func agrees(_ engine: MLModel, name: String, length: Int) -> Bool {
        guard let functions = info.functions, let shortest = (info.sizes ?? []).min() else { return false }
        let pieces = tokenizer.encode("the letter came on a grey morning in march and nobody opened it for days", most: shortest)
        guard let processor = processorFunction(functions + String(shortest), length: shortest),
              let padded = input(pieces, length: length), let short = input(pieces, length: shortest),
              let one = Self.vector(try? engine.prediction(from: padded), dimension: dimension),
              let other = Self.vector(askingProcessor.withLock({ try? processor.prediction(from: short) }), dimension: dimension) else { return false }
        var dot: Float = 0, first: Float = 0, second: Float = 0
        for index in 0..<dimension {
            dot += one[index] * other[index]
            first += one[index] * one[index]
            second += other[index] * other[index]
        }
        return first > 0 && second > 0 && dot / (first.squareRoot() * second.squareRoot()) >= Self.sameAnswer
    }

    private func processorFunction(_ name: String, length: Int) -> MLModel? {
        if let model = lock.withLock({ onProcessor[length] }) { return model }
        loadingProcessor.lock()
        defer { loadingProcessor.unlock() }
        if let model = lock.withLock({ onProcessor[length] }) { return model }
        guard let made = Self.function(name, of: compiled, units: .cpuOnly) else { return nil }
        lock.withLock { onProcessor[length] = made }
        return made
    }

    /// Runs the model: on the function for the length (the make with one to a length), or on one of the
    /// copies, waiting for one when all are in use.
    private func predict(_ input: MLFeatureProvider, length: Int, forQuestion: Bool) -> MLFeatureProvider? {
        if runsOnEngine {
            guard let (model, engine) = function(length: length, forQuestion: forQuestion) else { return nil }
            let one = engine ? asking : askingProcessor
            one.lock()
            defer { one.unlock() }
            return try? model.prediction(from: input)
        }
        gate.wait()
        lock.lock()
        let model = free.removeLast()
        lock.unlock()
        let output = try? model.prediction(from: input)
        lock.lock()
        free.append(model)
        lock.unlock()
        gate.signal()
        return output
    }

    public func cost(of text: String) -> Int { tokenizer.count(text) }

    public func vector(for text: String, isQuery: Bool) -> [Float]? {
        let pieces = tokenizer.encode(isQuery ? info.queryPrefix + text : text, most: info.maxTokens)
        // Padded up to the next length the model takes; the mask says where the passage ends.
        let length = (info.sizes ?? [info.maxTokens]).sorted().first { $0 >= pieces.count } ?? pieces.count
        guard pieces.count > 2, let input = input(pieces, length: length) else { return nil }
        return Self.vector(predict(input, length: length, forQuestion: isQuery), dimension: dimension)
    }

    /// What the model is given: the pieces' numbers padded to a length, and the mask that says which are
    /// pieces.
    private func input(_ pieces: [Int32], length: Int) -> MLFeatureProvider? {
        guard let ids = try? MLMultiArray(shape: [1, NSNumber(value: length)], dataType: .int32),
              let mask = try? MLMultiArray(shape: [1, NSNumber(value: length)], dataType: .int32) else { return nil }
        ids.withUnsafeMutableBytes { bytes, _ in
            let numbers = bytes.bindMemory(to: Int32.self)
            for index in 0..<length { numbers[index] = index < pieces.count ? pieces[index] : 0 }
        }
        mask.withUnsafeMutableBytes { bytes, _ in
            let numbers = bytes.bindMemory(to: Int32.self)
            for index in 0..<length { numbers[index] = index < pieces.count ? 1 : 0 }
        }
        return try? MLDictionaryFeatureProvider(dictionary: ["input_ids": ids, "attention_mask": mask])
    }

    /// The vector in what the model answered.
    private static func vector(_ answer: MLFeatureProvider?, dimension: Int) -> [Float]? {
        guard let made = answer?.featureValue(for: "embedding")?.multiArrayValue, made.count >= dimension else { return nil }
        var vector = [Float](repeating: 0, count: dimension)
        for index in 0..<dimension { vector[index] = made[index].floatValue }
        return vector
    }

    /// The models kept under a folder (one folder each), the first that loads. Nil when there is none.
    public static func first(in folder: URL) -> CoreMLTextEmbedding? {
        let found = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        for candidate in found.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            if let model = CoreMLTextEmbedding(folder: candidate) { return model }
        }
        return nil
    }
}

/// Cuts text into passages the model can read whole.
public enum TextChunker {
    /// Passages that each cost at most `budget` in the model's measure (`cost` says what a stretch of words
    /// costs), at most `limit` of them; each starts with the last `overlap` words of the one before, so
    /// that nothing said across a cut is lost. A tail of a few words is no passage of its own.
    ///
    /// No more than a quarter of a passage is repeated at the start of the next. Where few words fit a
    /// passage (words the model cuts into many pieces: a bundle of code on one line, a row of long numbers),
    /// fewer than `overlap` do, and with the whole overlap repeated the next passage began one word on: such
    /// a file was cut into as many passages as it may have, each all but the same as the one before.
    public static func passages(of text: String, budget: Int, mostWords: Int? = nil, overlap: Int = 0, limit: Int = 60,
                                cost: (String) -> Int) -> [String] {
        let words = text.split(whereSeparator: { $0.isWhitespace })
        guard !words.isEmpty else { return [] }
        var passages: [String] = []
        var start = 0
        while start < words.count, passages.count < limit {
            // As many words as fit: grown in steps, measured as a whole (pieces do not add up word by word
            // exactly, and a passage is measured once or twice, not once per word).
            var end = min(words.count, start + max(8, min(budget, mostWords ?? budget)))
            var passage = words[start..<end].joined(separator: " ")
            while end - start > 8, cost(passage) > budget {
                end = start + max(8, (end - start) * 9 / 10)
                passage = words[start..<end].joined(separator: " ")
            }
            if end - start >= 5 || passages.isEmpty { passages.append(passage) }
            if end >= words.count { break }
            start = max(start + 1, end - min(overlap, (end - start) / 4))
        }
        return passages
    }
}

/// Work that may not answer in time, asked on a thread of its own and waited for only so long. One that
/// ran out of time goes on by itself (stopping it would mean waiting for it), and until it has ended no
/// other is started: whoever asks meanwhile gets no answer at once, and no waiting thread is left behind
/// for each ask.
final class TimedQuestion<Answer: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    /// Whether one that ran out of time is still on its way.
    private var late = false
    private var count = 0
    /// How often the work was started.
    var asked: Int { lock.withLock { count } }

    /// The answer of `work`, or nil when it did not come within `limit` seconds, or when an earlier one that
    /// ran out of time has not ended yet (then `work` is not run).
    func ask(waitingAtMost limit: TimeInterval, _ work: @escaping @Sendable () -> Answer) -> Answer? {
        let goes = lock.withLock { () -> Bool in
            guard !late else { return false }
            count += 1
            return true
        }
        guard goes else { return nil }
        let answered = DispatchSemaphore(value: 0)
        let box = Box()
        Thread.detachNewThread { [self] in
            let answer = work()
            lock.withLock {
                box.answer = answer
                // (Nobody waits any more: the next ask may go.)
                if box.givenUp { late = false }
            }
            answered.signal()
        }
        if answered.wait(timeout: .now() + limit) == .success { return lock.withLock { box.answer } }
        return lock.withLock {
            // (It may have answered just now.)
            if let answer = box.answer { return answer }
            box.givenUp = true
            late = true
            return nil
        }
    }

    /// What one ask and its thread share. (Guarded by the lock.)
    private final class Box: @unchecked Sendable {
        var answer: Answer?
        var givenUp = false
    }
}

/// The text of a document, by the kind of file it is. Everything here reads the disk: call it off the main
/// thread.
public enum DocumentText {
    /// The kinds of file that are read, each with its own way of giving its text.
    public enum Kind: Sendable, Equatable {
        /// Plain writing: text, Markdown, source code.
        case plain
        /// Rows or records (CSV, JSON, logs): the beginning says what the file holds, so only that is read.
        case data
        /// Rich text and Word, through AppKit.
        case rich
        case pdf
        case webPage
        /// A drawing kept as text (SVG): the words written in it.
        case drawing
        /// A picture: the words in it and what it shows, through Vision.
        case picture
        /// Keynote, Pages, Numbers.
        case iWork
        /// PowerPoint and Excel since 2007.
        case office
        /// A message Outlook saved.
        case message
        /// A kind Explorer has no reader for but Quick Look can draw: its first page, read as a picture.
        case preview
        /// A film or a sound recording: what is said in it, transcribed on the Mac in the background
        /// (`TranscriptStore`, `MediaTranscribing`); until then it is found by its name and place.
        case media
    }

    private static let kinds: [Kind: Set<String>] = [
        .plain: ["txt", "text", "md", "markdown", "rst", "org", "tex", "swift", "py", "js", "jsx", "ts", "tsx", "c", "h", "m", "mm", "cpp", "cc", "hpp",
                 "java", "kt", "go", "rs", "rb", "php", "sh", "zsh", "bash", "sql", "r", "jl", "css", "scss", "lua", "pl"],
        .data: ["csv", "tsv", "json", "jsonl", "ndjson", "log", "xml", "plist", "yaml", "yml", "toml", "ini", "conf", "cfg"],
        .rich: ["rtf", "rtfd", "doc", "docx", "docm", "odt", "webarchive"],
        .pdf: ["pdf"],
        .webPage: ["html", "htm", "xhtml"],
        .drawing: ["svg"],
        .picture: ["png", "jpg", "jpeg", "heic", "heif", "tif", "tiff", "gif", "bmp", "webp"],
        .iWork: ["key", "pages", "numbers"],
        .office: ["pptx", "ppsx", "potx", "xlsx", "xlsm"],
        .message: ["msg"],
        .preview: ["ppt", "pps", "xls", "odp", "ods", "psd", "ai", "eps"],
        .media: movieEndings.union(soundEndings),
    ]
    /// Films and recordings AVFoundation reads.
    static let movieEndings: Set<String> = ["mov", "mp4", "m4v", "3gp"]
    static let soundEndings: Set<String> = ["m4a", "mp3", "wav", "aif", "aiff", "aifc", "aac", "caf", "flac"]
    private static let kindOfExtension: [String: Kind] = {
        var made: [String: Kind] = [:]
        for (kind, names) in kinds { for name in names { made[name] = kind } }
        return made
    }()

    /// The kind of a file, by the end of its name; nil for a kind that is not read.
    public static func kind(of url: URL) -> Kind? { kindOfExtension[url.pathExtension.lowercased()] }

    /// What a kind is called in front of a file's passages, so that "the slides about…" or "a screenshot
    /// of…" has something to meet. Nil where the name of the kind says nothing about what is in the file
    /// (a PDF or a Word file can be anything).
    static func word(for url: URL) -> String? {
        switch url.pathExtension.lowercased() {
        case "key": "Keynote presentation, slides"
        case "pptx", "ppsx", "potx", "ppt", "pps", "odp": "PowerPoint presentation, slides"
        case "numbers": "Numbers spreadsheet"
        case "xlsx", "xlsm", "xls", "ods": "Excel spreadsheet"
        case "png", "jpg", "jpeg", "heic", "heif", "tif", "tiff", "gif", "bmp", "webp": "picture, image"
        case "svg": "drawing"
        case "csv", "tsv": "table of data"
        case "msg": "email message"
        case let ending where movieEndings.contains(ending): "video, film, what is said in it"
        case let ending where soundEndings.contains(ending): "audio recording, what is said in it"
        default: nil
        }
    }

    /// No more than this much of one file is read.
    static let mostCharacters = 600_000
    /// No more than this many pages of a PDF are read, and of those no more than this many that are scans.
    static let mostPages = 80
    static let mostScannedPages = 30

    /// The endings of source code among the plain kinds (the others are writing: text, Markdown, TeX).
    static let codeEndings: Set<String> = ["swift", "py", "js", "jsx", "ts", "tsx", "c", "h", "m", "mm", "cpp", "cc", "hpp", "java", "kt", "go",
                                           "rs", "rb", "php", "sh", "zsh", "bash", "sql", "r", "jl", "css", "scss", "lua", "pl"]

    /// How many passages a file of a kind may give: a file of rows or records gives its beginning, a
    /// spreadsheet somewhat more, writing as much as there is (up to sixty). Source code gives twenty,
    /// which is the whole of all but the longest files (some five thousand words, six hundred lines or so):
    /// folders of code are where the files are many, and a very long one is as a rule made by a tool.
    static func mostPassages(for kind: Kind, url: URL) -> Int {
        switch kind {
        case .data: return 3
        // An hour of speech is about 9,000 words.
        case .media: return 200
        case .picture, .preview, .drawing: return 6
        case .plain where codeEndings.contains(url.pathExtension.lowercased()): return 20
        case .office where ["xlsx", "xlsm"].contains(url.pathExtension.lowercased()): return 12
        case .iWork where url.pathExtension.lowercased() == "numbers": return 12
        default: return 60
        }
    }

    /// True for a file that gives way to others where the index cannot take every file: source code, and
    /// a file of rows or records.
    static func givesWay(_ url: URL) -> Bool {
        kind(of: url).map { givesWay($0, path: url.path) } ?? false
    }

    static func givesWay(_ kind: Kind, path: String) -> Bool {
        switch kind {
        case .data: true
        case .plain: codeEndings.contains((path as NSString).pathExtension.lowercased())
        default: false
        }
    }

    /// True for text that is not written to be read: code packed by a tool for sending, data written out
    /// as letters, with hardly a space in it. Judged by its first four thousand characters: plain letters
    /// and digits only (writing in a script that has no spaces is no such thing), and fewer than one
    /// character in twelve a space or a line end. Measured: ten well-known packed scripts and style sheets
    /// have 1 to 5 in a hundred, the same files as they were written 14 to 22, English prose 13 to 18. (How
    /// long the lines are does not tell: some tools break packed code every 500 characters, and prose is
    /// often a line to a paragraph.) Such a file is found by its name and its beginning; the rest of it
    /// says nothing to a search by meaning.
    static func isPacked(_ text: String) -> Bool {
        var seen = 0, spaces = 0
        for byte in text.utf8.prefix(4096) {
            guard byte < 0x80 else { return false }
            seen += 1
            if byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0D { spaces += 1 }
        }
        return seen >= 1024 && spaces * 12 < seen
    }

    /// True for a file whose contents are not on this Mac (kept in iCloud or by another service until it is
    /// opened): reading it would fetch it, so it is left alone.
    static func isElsewhere(_ url: URL) -> Bool {
        var info = stat()
        return lstat(url.path, &info) == 0 && info.st_flags & datalessFlag != 0
    }

    /// SF_DATALESS: the file is a stand-in for contents kept elsewhere.
    private static let datalessFlag: UInt32 = 0x4000_0000

    /// The words of a PDF, page after page. A page without words that can be taken out is a scan: it is
    /// drawn as a picture, the words in that picture are read (unless `recognising` is false: then only
    /// the pages' own words come back), and the picture is handed to `scannedPage`, for whoever reads
    /// pictures by what they show. Nil for a file that is no PDF.
    static func text(ofPDF url: URL, recognising: Bool = true, scannedPage: (CGImage) -> Void = { _ in }) -> String? {
        guard let document = PDFDocument(url: url) else { return nil }
        var text = ""
        var scanned = 0
        for index in 0..<min(document.pageCount, mostPages) {
            // (A page at a time in a pool of its own: the picture a scanned page is drawn as goes before
            // the next one is drawn.)
            let words: String? = autoreleasepool {
                guard let page = document.page(at: index) else { return nil }
                var words = page.string ?? ""
                if words.filter({ !$0.isWhitespace }).count < 20, scanned < mostScannedPages, let picture = ImageText.picture(of: page) {
                    scanned += 1
                    if recognising {
                        let seen = ImageText.text(in: picture, describing: false)
                        if seen.count > words.count { words = seen }
                    }
                    scannedPage(picture)
                }
                return words
            }
            guard let words else { continue }
            text += words + "\n"
            if text.utf8.count > mostCharacters { break }
        }
        return text
    }

    /// `namingWhatPicturesShow`: whether a picture's text also says, in a few words, what it is a picture of
    /// (not needed where a picture model reads that off the picture itself).
    public static func text(of url: URL, namingWhatPicturesShow: Bool = true) -> String? {
        guard let kind = kind(of: url), !isElsewhere(url) else { return nil }
        switch kind {
        case .plain, .data:
            guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { return nil }
            return String(decoding: data.prefix(mostCharacters), as: UTF8.self)
        case .rich:
            return richText(of: url)
        case .pdf:
            return text(ofPDF: url)
        case .webPage:
            guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { return nil }
            return plainText(fromHTML: String(decoding: data.prefix(3_000_000), as: UTF8.self))
        case .drawing:
            guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { return nil }
            return words(inDrawing: String(decoding: data.prefix(3_000_000), as: UTF8.self))
        case .picture:
            return ImageText.text(of: url, describing: namingWhatPicturesShow)
        case .iWork:
            // What the document says; when that cannot be read (an older or a newer format), its first page.
            if let text = IWorkText.text(of: url), text.contains(where: { !$0.isWhitespace }) { return text }
            return ImageText.textOfPreview(of: url)
        case .office:
            return OfficeText.text(of: url) ?? ImageText.textOfPreview(of: url)
        case .message:
            return OutlookMessageText.text(of: url)
        case .preview:
            return ImageText.textOfPreview(of: url)
        case .media:
            // What is said in it comes from its transcript, which the index asks for (`TranscriptStore`).
            return nil
        }
    }

    /// A rich-text or Word file larger than this is not handed to AppKit's readers, which take a whole
    /// file into memory with every picture in it; it is found by its name. (64 MB: text alone never comes
    /// near it.)
    static let mostForAppKit: Int64 = 64 << 20

    /// What a rich-text or Word file says, or a page Safari saved. AppKit reads each kind with the reader
    /// named for it, never with the one it would choose by looking into the file: left to choose, it
    /// reads a file that turns out to be a web page (a saved page, a ".doc" written as HTML) with its HTML
    /// importer, which is not made for whole pages nor for any thread but the main one, and may ask the
    /// network for what the page refers to. Such a file is read here as a web page is: as text, nothing
    /// in it run, drawn or fetched.
    static func richText(of url: URL) -> String? {
        let ending = url.pathExtension.lowercased()
        // (The text of a package is the one file in it; what is attached to it is not read.)
        let file = ending == "rtfd" ? url.appendingPathComponent("TXT.rtf") : url
        guard let size = ((try? FileManager.default.attributesOfItem(atPath: file.path))?[.size] as? NSNumber)?.int64Value else { return nil }
        // (Too large for AppKit: a Word file is still read as the archive it is, which takes its text out
        // and leaves the pictures where they are.)
        guard size <= mostForAppKit else { return OfficeText.text(of: url) }
        if ending == "webarchive" { return text(ofSavedPage: file) }
        // What the file begins with says what it is, whatever its name says.
        let head = (try? FileHandle(forReadingFrom: file)).flatMap { handle -> Data? in
            defer { try? handle.close() }
            return try? handle.read(upToCount: 1024)
        } ?? Data()
        let type: NSAttributedString.DocumentType
        if head.starts(with: Array("{\\rtf".utf8)) {
            type = .rtf
        } else if looksLikeAWebPage(head) {
            guard let data = try? Data(contentsOf: file, options: .mappedIfSafe) else { return nil }
            return plainText(fromHTML: String(decoding: data.prefix(3_000_000), as: UTF8.self))
        } else if head.starts(with: [0x50, 0x4B]) {
            // (A zip: Word's format since 2007, or OpenDocument.)
            type = ending == "odt" ? .openDocument : .officeOpenXML
        } else {
            switch ending {
            case "rtf", "rtfd": type = .plain
            case "odt": type = .openDocument
            case "docx", "docm": type = .officeOpenXML
            default: type = .docFormat
            }
        }
        let read = (try? NSAttributedString(url: file, options: [.documentType: type], documentAttributes: nil))?.string
        if let read, read.contains(where: { !$0.isWhitespace }) { return String(read.prefix(mostCharacters)) }
        // (A Word file AppKit makes nothing of is read as the archive it is.)
        return OfficeText.text(of: url) ?? read
    }

    /// Whether a file's first bytes are a web page's: a tag at the start, and one of the marks of HTML.
    static func looksLikeAWebPage(_ head: Data) -> Bool {
        let text = String(decoding: head, as: UTF8.self).drop { $0.isWhitespace || $0 == "\u{FEFF}" }.lowercased()
        guard text.hasPrefix("<") else { return false }
        return ["<!doctype html", "<html", "<head", "<body", "<meta "].contains { text.contains($0) }
    }

    /// The words of a page Safari saved (a .webarchive: a property list that holds the page and what it
    /// uses): the page itself, read as a web page is.
    static func text(ofSavedPage url: URL) -> String? {
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe),
              let list = (try? PropertyListSerialization.propertyList(from: data, options: [], format: nil)) as? [String: Any],
              let main = list["WebMainResource"] as? [String: Any], let page = main["WebResourceData"] as? Data else { return nil }
        let start = page.prefix(3_000_000)
        // (In the encoding the archive names, when it names one the system knows; as UTF-8 otherwise.)
        if let name = main["WebResourceTextEncodingName"] as? String {
            let known = CFStringConvertIANACharSetNameToEncoding(name as CFString)
            if known != kCFStringEncodingInvalidId, known != CFStringBuiltInEncodings.UTF8.rawValue,
               let text = String(data: start, encoding: String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(known))) {
                return plainText(fromHTML: text)
            }
        }
        return plainText(fromHTML: String(decoding: start, as: UTF8.self))
    }

    /// The words written in a drawing kept as text (SVG): what its text, title and description elements
    /// hold. Styles, scripts and the pictures packed into it are left out.
    static func words(inDrawing svg: String) -> String {
        var text = svg
        for pattern in ["<(style|script|metadata)\\b[\\s\\S]*?</\\1>", "<!--[\\s\\S]*?-->", "<!\\[CDATA\\[[\\s\\S]*?\\]\\]>", "<[^>]+>"] {
            text = text.replacingOccurrences(of: pattern, with: " ", options: [.regularExpression, .caseInsensitive])
        }
        return OfficeText.unescaped(text).split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }

    /// A page with fewer words of its own than this is taken to be built by its scripts, and what the
    /// scripts say in plain language is read too.
    static let fewWords = 40

    /// A web page's words: its title, then the page with scripts, styles and drawings taken out, then the
    /// tags, then the commonest character names put back as characters. A page that shows next to nothing
    /// until its scripts have run (some hundred thousand characters of script and a few words of page)
    /// gives what its scripts say in plain language
    /// instead: see `sentences(inScript:)`.
    public static func plainText(fromHTML html: String) -> String {
        var title = ""
        if let found = html.range(of: "<title\\b[^>]*>[\\s\\S]*?</title>", options: [.regularExpression, .caseInsensitive]) {
            title = String(html[found]).replacingOccurrences(of: "<[^>]+>", with: " ", options: .regularExpression)
        }
        var text = html
        for pattern in ["<(script|style|svg|head|noscript)\\b[\\s\\S]*?</\\1>", "<!--[\\s\\S]*?-->", "<[^>]+>"] {
            text = text.replacingOccurrences(of: pattern, with: " ", options: [.regularExpression, .caseInsensitive])
        }
        text = title + "\n" + text
        if text.split(whereSeparator: { $0.isWhitespace }).count < fewWords,
           let scripts = try? NSRegularExpression(pattern: "<script\\b[^>]*>([\\s\\S]*?)</script>", options: .caseInsensitive) {
            var said: [String] = []
            var seen = Set<String>()
            let whole = html as NSString
            for match in scripts.matches(in: html, range: NSRange(location: 0, length: whole.length)) where match.range(at: 1).length > 0 {
                for sentence in sentences(inScript: whole.substring(with: match.range(at: 1))) where seen.insert(sentence.lowercased()).inserted {
                    said.append(sentence)
                }
            }
            text += "\n" + said.joined(separator: "\n")
        }
        for (name, character) in [("&nbsp;", " "), ("&amp;", "&"), ("&lt;", "<"), ("&gt;", ">"), ("&quot;", "\""), ("&#39;", "'")] {
            text = text.replacingOccurrences(of: name, with: character)
        }
        return String(text.prefix(mostCharacters))
    }

    /// What a script says in plain language: its comments and the strings in it that read like sentences
    /// (a heading, a question, an answer, a row of data with words in it), in the order they stand, each
    /// once. Code, names, addresses and licence notices are left out. This reads the script's text only;
    /// nothing is run.
    static func sentences(inScript script: String) -> [String] {
        // A script that opens with a licence notice is somebody's library: what its strings say is for
        // programmers ("icon name was not found in the provided icons object"), the same in every page.
        if script.prefix(600).range(of: "licen[sc]e|copyright", options: [.regularExpression, .caseInsensitive]) != nil { return [] }
        let scalars = Array(script.unicodeScalars)
        var found: [String] = []
        var seen = Set<String>()
        func keep(_ raw: [Unicode.Scalar], isComment: Bool) {
            guard raw.count >= 12 else { return }
            var view = String.UnicodeScalarView()
            view.append(contentsOf: raw)
            var text = String(view).replacingOccurrences(of: "<[^>]+>", with: " ", options: .regularExpression)
            text = text.split(whereSeparator: { $0.isWhitespace || $0 == "*" }).joined(separator: " ")
            if isComment, text.range(of: "licen[sc]e|copyright", options: [.regularExpression, .caseInsensitive]) != nil { return }
            guard readsLikeASentence(text), seen.insert(text).inserted else { return }
            found.append(text)
        }
        var index = 0
        let count = scalars.count
        while index < count {
            let scalar = scalars[index]
            if scalar == "/", index + 1 < count, scalars[index + 1] == "*" {
                var end = index + 2
                while end + 1 < count, !(scalars[end] == "*" && scalars[end + 1] == "/") { end += 1 }
                keep(Array(scalars[(index + 2)..<min(end, count)]), isComment: true)
                index = end + 2
            } else if scalar == "/", index + 1 < count, scalars[index + 1] == "/", index == 0 || scalars[index - 1] != ":" {
                var end = index + 2
                while end < count, scalars[end] != "\n" { end += 1 }
                keep(Array(scalars[(index + 2)..<end]), isComment: true)
                index = end + 1
            } else if scalar == "\"" || scalar == "'" || scalar == "`" {
                // A string: up to the same mark again; a backslash keeps the next character as it is, and
                // what a template fills in (`${…}`) is a gap.
                var content: [Unicode.Scalar] = []
                var end = index + 1
                var closed = false
                while end < count {
                    let inside = scalars[end]
                    if inside == "\\", end + 1 < count {
                        let escaped = scalars[end + 1]
                        if escaped == "u", end + 5 < count,
                           let value = UInt32(String(String.UnicodeScalarView(scalars[(end + 2)...(end + 5)])), radix: 16), let made = Unicode.Scalar(value) {
                            content.append(made)
                            end += 6
                        } else {
                            content.append(escaped == "n" || escaped == "t" || escaped == "r" ? " " : escaped)
                            end += 2
                        }
                    } else if inside == scalar {
                        closed = true
                        break
                    } else if inside == "\n", scalar != "`" {
                        break
                    } else if scalar == "`", inside == "$", end + 1 < count, scalars[end + 1] == "{" {
                        var depth = 1
                        end += 2
                        while end < count, depth > 0 {
                            if scalars[end] == "{" { depth += 1 } else if scalars[end] == "}" { depth -= 1 }
                            end += 1
                        }
                        content.append(" ")
                    } else {
                        content.append(inside)
                        end += 1
                    }
                }
                if closed { keep(content, isComment: false) }
                // A mark that is never closed on its line is an apostrophe or part of an expression: on
                // from the next character.
                index = closed ? end + 1 : index + 1
            } else {
                index += 1
            }
        }
        return found
    }

    /// Whether a piece of text taken from a script is for people: at least four plain words, most of what
    /// is in it words, and next to nothing that only code has.
    static func readsLikeASentence(_ text: String) -> Bool {
        let tokens = text.split(separator: " ")
        guard tokens.count >= 4 else { return false }
        var words = 0
        for token in tokens {
            let core = token.trimmingCharacters(in: CharacterSet(charactersIn: ".,;:!?()\"'’“”"))
            if core.unicodeScalars.count >= 2, core.unicodeScalars.allSatisfy({ $0.properties.isAlphabetic || $0 == "'" || $0 == "’" || $0 == "-" }) { words += 1 }
        }
        guard words >= 4, Double(words) >= Double(tokens.count) * 0.6 else { return false }
        var plain = 0, all = 0
        for scalar in text.unicodeScalars {
            all += 1
            if scalar.properties.isAlphabetic || scalar.properties.isWhitespace || plainMarks.contains(scalar) { plain += 1 }
        }
        return Double(plain) >= Double(all) * 0.92
    }

    /// The digits and the marks ordinary writing has.
    private static let plainMarks = Set("0123456789.,;:!?()\"'’“”-–—%/&".unicodeScalars)

    /// Folders never read, wherever they are: what tools fetch and make, not what people write (dependencies,
    /// build output, caches, environments). Hidden folders (.git) and packages are passed over already.
    static let passedOverFolders: Set<String> = [
        "node_modules", "bower_components", "Pods", "Carthage", "DerivedData", "build", "dist", "target", "vendor",
        "venv", "__pycache__", "site-packages", "Caches",
    ]

    /// Documents with their stamps, the one opened or changed most recently first: by when it was last opened
    /// (`opened`, by path, as Spotlight keeps it), or else last changed. Ties go by path.
    static func newestFirst(_ documents: [(url: URL, stamp: SemanticIndex.Stamp)], opened: [String: TimeInterval]) -> [(url: URL, stamp: SemanticIndex.Stamp)] {
        let keyed = documents.map { document in (document: document, recent: max(opened[document.url.path] ?? 0, document.stamp.modified)) }
        return keyed.sorted { $0.recent != $1.recent ? $0.recent > $1.recent : $0.document.url.path < $1.document.url.path }.map(\.document)
    }

    /// When the files under some folders were last opened, by path, as Spotlight keeps it: one query for the
    /// files that have the date at all (those ever opened), so that it costs the same for a million files as
    /// for a hundred. Empty where Spotlight keeps nothing (a folder it does not index).
    ///
    /// Spotlight is waited for no longer than `limit` seconds: while it is busy (thousands of files have just
    /// arrived, say) it can take minutes to answer, and the dates only order what is read. Without them the
    /// documents go by when they were last changed. A question that was not answered in its time goes on by
    /// itself, and until it has ended no other is asked (`TimedQuestion`).
    static func lastOpenedDates(under roots: [URL], waitingAtMost limit: TimeInterval = 5) -> [String: TimeInterval] {
        lastOpenedDatesIfAnswered(under: roots, waitingAtMost: limit) ?? [:]
    }

    /// The same, with nil when Spotlight did not answer in time (or an earlier question is still on its
    /// way), so that whoever asks can tell "nothing is known" from "not answered".
    static func lastOpenedDatesIfAnswered(under roots: [URL], waitingAtMost limit: TimeInterval = 5) -> [String: TimeInterval]? {
        guard !roots.isEmpty else { return [:] }
        let paths = roots.map(\.path)
        return spotlight.ask(waitingAtMost: limit) {
            guard let query = MDQueryCreate(kCFAllocatorDefault, "kMDItemLastUsedDate == *" as CFString, [kMDItemPath, kMDItemLastUsedDate] as CFArray, nil)
            else { return [:] }
            MDQuerySetSearchScope(query, paths as CFArray, 0)
            guard MDQueryExecute(query, CFOptionFlags(kMDQuerySynchronous.rawValue)) else { return [:] }
            var dates: [String: TimeInterval] = [:]
            for row in 0..<MDQueryGetResultCount(query) {
                guard let raw = MDQueryGetResultAtIndex(query, row) else { continue }
                let item = unsafeBitCast(raw, to: MDItem.self)
                guard let path = MDItemCopyAttribute(item, kMDItemPath) as? String,
                      let date = MDItemCopyAttribute(item, kMDItemLastUsedDate) as? Date else { continue }
                dates[path] = date.timeIntervalSinceReferenceDate
            }
            return dates
        }
    }

    /// The questions asked of Spotlight: one unanswered at a time.
    private static let spotlight = TimedQuestion<[String: TimeInterval]>()

    /// The documents under some folders, in the order of their paths. Hidden files and what is inside
    /// packages are left out; a package that is itself a document (a Keynote file kept as a folder) is one.
    /// (For folders of a size to be listed whole: a build goes through them with `walk`.)
    public static func documents(under roots: [URL]) -> [URL] {
        var found: [String] = []
        walk(roots) { document in
            found.append(document.path)
            return true
        }
        return found.sorted().map { URL(fileURLWithPath: $0) }
    }

    /// A document a walk came to: where it is, what kind it is, and its file's stamp.
    struct Found: Sendable {
        let path: String
        let kind: Kind
        let stamp: SemanticIndex.Stamp
        /// Whether its contents are kept elsewhere until it is opened (`isElsewhere`).
        let isElsewhere: Bool
        /// (Said to be a folder or not, so that the system is not asked again: a document that is a folder,
        /// a package, has no size.)
        var url: URL { URL(fileURLWithPath: path, isDirectory: stamp.size < 0) }
    }

    /// Goes through the folders and hands over every document in them, one at a time; `each` says whether
    /// to go on. Hidden files and folders are passed over, and the folders tools fill (`passedOverFolders`).
    /// A package is not gone into, and is a document itself when it is one (a Keynote file kept as a
    /// folder). Symbolic links are not followed, and a folder to walk that is one itself gives nothing; the
    /// paths handed over are real ones (with a link on the way to the folder resolved), as they always were.
    ///
    /// Nothing is kept of the files passed, so what a walk holds does not grow with their number: a folder
    /// is read an entry at a time, and only the folders inside it are remembered until it has been read.
    /// The system is asked about a file (`lstat`) only when its name says it is a document, and about every
    /// folder. As it was (FileManager's enumerator, a URL to each file, each asked again for its size and
    /// date), every file under the folders took a quarter of a thousandth of a second and left about a
    /// kilobyte behind until the build ended: 300,000 files were 76 seconds and 400 MB at every look, and
    /// folders of tens of millions of files tens of gigabytes.
    @discardableResult
    static func walk(_ roots: [URL], each: (Found) -> Bool) -> Int {
        // How many files and folders were looked at: not the hidden ones, nor what is inside a package or a
        // folder that is passed over.
        var looked = 0
        for root in roots {
            var itself = stat()
            guard lstat(root.path, &itself) == 0, itself.st_mode & S_IFMT == S_IFDIR, let start = realpath(root.path, nil) else { continue }
            // The folders still to go into (the last one next: which order they come in does not matter).
            var waiting = [String(cString: start)]
            free(start)
            while let folder = waiting.popLast() {
                guard let directory = opendir(folder) else { continue }
                defer { closedir(directory) }
                let inFolder = folder == "/" ? "/" : folder + "/"
                while let entry = readdir(directory) {
                    let length = Int(entry.pointee.d_namlen)
                    var type = Int32(entry.pointee.d_type)
                    // One entry: its name's ending, and the whole path only when something is asked of it.
                    let goesOn: Bool = withUnsafePointer(to: &entry.pointee.d_name) { tuple in
                        tuple.withMemoryRebound(to: UInt8.self, capacity: length + 1) { name in
                            // Hidden by its name (which also takes "." and ".." out).
                            guard length > 0, name[0] != 0x2E else { return true }
                            let ending = Self.ending(of: name, length: length)
                            // A plain file whose name is no document's: nothing to ask, nothing to keep.
                            if type == DT_REG, ending.flatMap({ kindOfExtension[$0] }) == nil {
                                looked += 1
                                return true
                            }
                            guard type == DT_REG || type == DT_DIR || type == DT_UNKNOWN else { return true }
                            let path = inFolder + String(decoding: UnsafeBufferPointer(start: name, count: length), as: UTF8.self)
                            var info = stat()
                            guard lstat(path, &info) == 0 else { return true }
                            // (Some file systems do not say what an entry is: then the file itself does.)
                            if type == DT_UNKNOWN { type = info.st_mode & S_IFMT == S_IFDIR ? DT_DIR : info.st_mode & S_IFMT == S_IFREG ? DT_REG : DT_UNKNOWN }
                            // Hidden by the flag (as the Library folder is, and as the system shows what the
                            // Finder was told to keep out of sight).
                            guard type != DT_UNKNOWN, info.st_flags & UInt32(UF_HIDDEN) == 0 else { return true }
                            looked += 1
                            if type == DT_REG {
                                guard let ending, let kind = kindOfExtension[ending] else { return true }
                                return each(Found(path: path, kind: kind, stamp: SemanticIndex.Stamp(info), isElsewhere: info.st_flags & datalessFlag != 0))
                            }
                            guard !passedOverFolders.contains(String(decoding: UnsafeBufferPointer(start: name, count: length), as: UTF8.self)) else { return true }
                            // Whether a folder is a package is the system's to say (by its ending, as the
                            // programs on this Mac declare it, or by a mark on the folder itself): asked of
                            // every folder, in a pool of its own so that nothing of the question stays.
                            let isPackage = autoreleasepool {
                                (try? URL(fileURLWithPath: path, isDirectory: true).resourceValues(forKeys: [.isPackageKey]))?.isPackage == true
                            }
                            guard isPackage else {
                                waiting.append(path)
                                return true
                            }
                            guard let ending, let kind = kindOfExtension[ending], kind == .iWork || kind == .rich else { return true }
                            return each(Found(path: path, kind: kind, stamp: SemanticIndex.Stamp(info), isElsewhere: false))
                        }
                    }
                    if !goesOn { return looked }
                }
            }
        }
        return looked
    }

    /// The end of a file's name after its last dot, in lower case; nil for a name without one (or with
    /// nothing before it or after it).
    private static func ending(of name: UnsafePointer<UInt8>, length: Int) -> String? {
        var dot = length - 1
        while dot > 0, name[dot] != 0x2E { dot -= 1 }
        guard dot > 0, dot < length - 1 else { return nil }
        return String(decoding: UnsafeBufferPointer(start: name + dot + 1, count: length - dot - 1), as: UTF8.self).lowercased()
    }
}

/// The words a search by meaning is weak at, which are kept for each file as they are written: numbers and
/// codes (anything with a digit in it), and words the model has no piece of its own for (names, terms of a
/// trade, unusual forms), which it reads only as a row of fragments.
public enum RareWords {
    /// No more than this many are kept for one file, and fewer for a file of rows or records (a table of
    /// numbers has a great many, and is seldom looked for by one of them): eight bytes each on the disk, for
    /// every file in the index.
    static let mostPerFile = 1000
    static let mostPerDataFile = 200

    /// The runs of letters and digits in a text, in lower case, each at least two characters long.
    static func words(in text: String) -> [String] {
        var found: [String] = []
        var current = String.UnicodeScalarView()
        func close() {
            if current.count >= 2 { found.append(String(current).lowercased()) }
            current = String.UnicodeScalarView()
        }
        for scalar in text.unicodeScalars {
            if scalar.properties.isAlphabetic || scalar.properties.numericType != nil {
                current.append(scalar)
            } else {
                close()
            }
        }
        close()
        return found
    }

    /// Whether a word (as `words(in:)` gives it) is one to keep: it has a digit in it, or the model cuts it
    /// into more than one piece.
    static func isRare(_ word: String, cost: (String) -> Int) -> Bool {
        if word.unicodeScalars.contains(where: { $0.properties.numericType != nil }) { return true }
        return word.unicodeScalars.count >= 3 && cost(word) > 1
    }

    /// A word as it is kept: 64 bits made of its bytes (FNV-1a), so that a file's words are a row of numbers.
    static func mark(_ word: String) -> UInt64 {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in word.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x0000_0100_0000_01b3
        }
        return hash
    }

    /// The rare words of a text as they are kept: each once, in rising order, the first `most` of them.
    static func marks(in text: String, most: Int = mostPerFile, cost: (String) -> Int) -> [UInt64] {
        var seen = Set<String>()
        var marks: [UInt64] = []
        for word in words(in: text) where seen.insert(word).inserted && isRare(word, cost: cost) {
            marks.append(mark(word))
            if marks.count >= most { break }
        }
        return Array(Set(marks)).sorted()
    }
}

/// The passages of some documents as vectors, and the search over them. Building and searching block: both
/// are called off the main thread (`LiveSemanticSearch` does).
public final class SemanticIndex: @unchecked Sendable {
    /// The most documents the index takes: in folders with more, the ones opened or changed most recently.
    /// Twenty thousand documents of a few passages each is some hundreds of megabytes of vectors on the disk,
    /// all of which a search goes through.
    public static let maxDocuments = 20_000
    /// When the files under some folders were last opened, as Spotlight keeps it. Asked only by a build that
    /// has something to read or more documents than it takes (tests count the asking).
    var lastOpened: @Sendable ([URL]) -> [String: TimeInterval]? = { DocumentText.lastOpenedDatesIfAnswered(under: $0) }
    private let embedding: any TextEmbedding
    /// The model the passages are read with.
    var textModel: any TextEmbedding { embedding }
    /// Where the index is kept between launches; nil keeps it in memory only.
    private let folder: URL?
    private let lock = NSLock()
    /// What the index holds of one file. Its passages, how each starts, what the picture model made of it
    /// and its rare words are rows of the index's four files (`GrowingFile`), read from there when they are
    /// asked for: nothing of a passage is held in memory, so what Explorer holds does not grow with what
    /// has been read.
    struct Held: Sendable {
        /// What the file was when it was read: a file that still is that is not read again.
        var stamp: Stamp
        /// Its passages: rows of the file of vectors.
        var passages = 0..<0
        /// How each passage starts, one after another, each behind its length: bytes of the file of starts.
        var starts = 0..<0
        /// What the picture model made of it, each at length 1 (one vector for a picture, a few for a film,
        /// one for each scanned page of a PDF): rows of the file of pictures.
        var pictures = 0..<0
        /// Its rare words (`RareWords.marks`): marks of the file of words.
        var words = 0..<0
        /// Whether the picture model has yet to read it: a picture, a film or a PDF read while the model
        /// had to wait (the Mac saving power or running hot), when it could not be run on it, or, for a PDF,
        /// before there was a model that reads its scanned pages. It is found by its words meanwhile, and
        /// the first build that may run the model gives it its reading: a picture or a film is read again,
        /// a PDF keeps what was read of its words and has only its scanned pages looked at.
        var owed = false
        /// For a film the picture model has read: what the film was then. A film waiting for its transcript
        /// is read again and again, its pictures only once.
        var shown: Stamp?
        /// The words of its name and its ending, for telling when what is typed names it.
        var name: [String] = []
        var ending = ""
        /// Whether it is a PDF, whose pictures are scanned pages (`pageOffset`).
        var isPDF = false
    }

    /// Every file in the index, by its path.
    private var held: [String: Held] = [:]
    /// The index's four files (`IndexLedger.kinds`): the passages' vectors, how the passages start, the
    /// pictures' vectors, and the files' rare words. The passages' vectors are kept as the model gave them
    /// for a model whose vectors have the mean taken off (the mean changes with every file read, so it is
    /// taken off when a search asks), and at length 1, ready to be compared, for any other.
    private var vectorFile = GrowingFile()
    private var startFile = GrowingFile()
    private var shownFile = GrowingFile()
    private var wordFile = GrowingFile()
    /// How much of the four files a file in the index points at: passages, bytes of starts, pictures, rare
    /// words. The rest is what files read again, or gone, have left behind (`tidy`).
    private var passageCount = 0
    private var startBytes = 0
    private var shownCount = 0
    private var wordCount = 0
    /// How many of the files are pictures and films the picture model has read.
    private var shownFiles = 0
    /// All the passages' vectors added up, for a model whose vectors have the mean taken off: the mean is
    /// this over the number of passages. Every vector of such a model has much in common with every other
    /// (its vectors for any English text point roughly the same way); with the mean taken off, what differs
    /// is what counts.
    private var centreSum: [Double] = []
    /// Leftovers in one of the four files are cleared out when they are more than half of what the file
    /// holds that is pointed at, and more than this many bytes (`tidy`).
    var tidiesFrom = 1 << 20
    private var state = SemanticIndexStatus()
    /// What is said in films and recordings; nil when they are found by their names alone.
    private let transcripts: TranscriptStore?
    /// The model that reads pictures by what they show; nil when pictures are found by their words alone.
    /// (Guarded by the lock; changed with `use(pictures:)`.)
    private var pictures: (any PictureEmbedding)?
    /// A few pictures out of a film, which the picture model reads as it reads a picture (tests put a
    /// stand-in in its place).
    var filmFrames: @Sendable (URL) -> [CGImage] = { FilmFrames.frames(of: $0) }
    /// Only so many films are read by their pictures: the ones opened or changed most recently. (A thousand
    /// short films took under three minutes on an M4; a library of tens of thousands would still keep the
    /// Mac busy for hours.) The others are found by their names and by what is said in them.
    var mostFilmsShown = 2000
    /// Whether the picture model may be run now. Reading pictures is the heaviest work the index does, so
    /// it waits while the Mac saves power or runs hot: pictures and films are then read by their words
    /// alone and are owed their reading by the model (`Held.owed`), which a later look gives them.
    var mayReadPictures: @Sendable () -> Bool = {
        !ProcessInfo.processInfo.isLowPowerModeEnabled && ProcessInfo.processInfo.thermalState.rawValue < ProcessInfo.ThermalState.serious.rawValue
    }
    /// How hard documents may be read at a moment.
    public enum Pace: Sendable, Equatable {
        /// With every worker: someone is waiting for the result.
        case full
        /// With `quietWorkers`: the index is bringing itself up to date and nobody waits for it.
        case quiet
        /// With one worker, which rests as long as it worked: while the Mac saves power or runs hot. The
        /// documents are still read (a Mac kept in Low Power Mode would otherwise never have an index), at
        /// well under half the cost.
        case gentle
        /// Not at all: the Mac has to cool down. What is not read stays as it is, for a later look.
        case wait
    }

    /// How many workers read at the quiet pace.
    var quietWorkers = 1

    /// How hard the documents may be read now, asked before each document (tests put their own in its place).
    var pace: @Sendable () -> Pace = { SemanticIndex.paceNow }

    /// By the Mac's own word: Low Power Mode, and how hot it runs.
    static var paceNow: Pace {
        let process = ProcessInfo.processInfo
        if process.thermalState == .critical || holdsTooMuch { return .wait }
        return process.isLowPowerModeEnabled || process.thermalState == .serious ? .gentle : .full
    }

    /// How much memory Explorer holds now (its footprint, the number Activity Monitor shows), in bytes; nil
    /// when the system does not say.
    static var held: UInt64? {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let answer = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        return answer == KERN_SUCCESS ? info.phys_footprint : nil
    }

    /// Nothing is read while Explorer holds more memory than this: a quarter of the Mac's, no less than four
    /// gigabytes and no more than twelve. (Reading twenty thousand documents, pictures and films among them,
    /// was measured at under two.) Whatever made it grow, a fault of Explorer's own or of one of the
    /// system's readers on some kind of file, reading in the background must not be what takes a Mac's
    /// memory: one Mac was seen at sixty gigabytes.
    static func mostHeld(ofMemory memory: UInt64) -> UInt64 {
        min(max(memory / 4, 4 << 30), 12 << 30)
    }

    static var holdsTooMuch: Bool {
        guard let held else { return false }
        return held > mostHeld(ofMemory: ProcessInfo.processInfo.physicalMemory)
    }

    /// While a build runs, what it has read is kept on the disk, and not only when it ends: a build of
    /// many documents takes passes of ten minutes each, and a program that is ended in the middle of one
    /// would otherwise start that pass again every time. It is kept for the first time after this long,
    /// and then each time after twice as long as the time before (two minutes, four, and so on up to
    /// `keepsAtLeastEvery`): keeping has what was read written through to the disk and writes the ledger
    /// anew. Nil for only at the end.
    var keepsEvery: TimeInterval? = 60
    static let keepsAtLeastEvery: TimeInterval = 480

    /// The files owed the picture model's reading (`Held.owed`) that it failed on since the program started    /// Those of them the model failed on since the program started: not tried again until it starts anew,
    /// so that a model that does not run is not asked for every picture at every look.
    private var picturesFailed: Set<String> = []
    /// When the files were last opened, as Spotlight last said: used again when it does not answer in time,
    /// so that the choice and the order of what is read do not jump about with Spotlight's mood.
    private var lastOpenedKnown: [String: TimeInterval]?
    /// What going through the folders came to the last time a build did it: how long it took, how many
    /// files and folders were looked at, and how many of them were documents.
    private var walkLast = (seconds: 0.0, looked: 0, documents: 0)
    var lastWalk: (seconds: Double, looked: Int, documents: Int) { lock.withLock { walkLast } }
    public init(embedding: any TextEmbedding, folder: URL?, transcripts: TranscriptStore? = nil, pictures: (any PictureEmbedding)? = nil) {
        self.embedding = embedding
        self.folder = folder
        self.transcripts = transcripts
        self.pictures = pictures
    }

    public var status: SemanticIndexStatus {
        lock.lock()
        defer { lock.unlock() }
        return state
    }

    /// The picture model in use; nil when pictures are found by their words alone.
    public var pictureModel: (any PictureEmbedding)? { lock.withLock { pictures } }

    /// When the files under some folders were last opened, by path: as Spotlight says now, or, when it
    /// does not answer in time, as it last said (nothing, the first time: the files then go by when they
    /// were last changed). The most recent documents are chosen and ordered by this, and a choice that
    /// jumped about with Spotlight would have thousands of documents read again.
    func openedDates(under roots: [URL]) -> [String: TimeInterval] { openedDatesIfKnown(under: roots) ?? [:] }

    /// The same; nil when Spotlight has given no answer since the program started.
    func openedDatesIfKnown(under roots: [URL]) -> [String: TimeInterval]? {
        if let answered = lastOpened(roots) {
            lock.withLock { lastOpenedKnown = answered }
            return answered
        }
        return lock.withLock { lastOpenedKnown }
    }

    /// How many pictures and films in the index the picture model has yet to read (for tests).
    var owedCount: Int { lock.withLock { held.values.reduce(0) { $0 + ($1.owed ? 1 : 0) } } }

    /// Whether any file in the index is a picture or a film: what a picture model would have to read.
    public var holdsPicturesOrFilms: Bool {
        let paths = lock.withLock { Array(held.keys) }
        return paths.contains {
            let url = URL(fileURLWithPath: $0)
            return DocumentText.kind(of: url) == .picture || Self.isFilm(url)
        }
    }

    /// Reads pictures with this model from now on, or with none. With another model than before, what the
    /// earlier one made of the pictures is dropped, and the pictures in the index are read again by the
    /// next build (with a model, the films too): by what they show, or, without a model, with the few words
    /// for what they show among their text again. With a model, the PDFs are owed its reading of their
    /// scanned pages (`Held.owed`). The other documents stay as they are. Not to be called while a build
    /// runs (the service calls both from one queue).
    public func use(pictures model: (any PictureEmbedding)?) {
        lock.lock()
        defer { lock.unlock() }
        // The same model again: the one in use stays, with what it has loaded.
        guard model?.name != pictures?.name || model?.dimension != pictures?.dimension else { return }
        pictures = model
        picturesFailed = []
        forgetPictures()
        for (path, entry) in held {
            let url = URL(fileURLWithPath: path)
            let kind = DocumentText.kind(of: url)
            var changed = entry
            if kind == .picture || (model != nil && Self.isFilm(url)) { changed.stamp = .unfinished }
            if kind == .pdf, model != nil { changed.owed = true }
            held[path] = changed
        }
        state.revision += 1
    }

    /// Lets go of what a picture model made of the files. Another model's rows are of another width, so
    /// the file of pictures is begun anew (the one before goes when the ledger is next written). (Called
    /// with the lock held.)
    private func forgetPictures() {
        for (path, entry) in held where !entry.pictures.isEmpty || entry.shown != nil || entry.owed {
            var changed = entry
            changed.pictures = 0..<0
            changed.shown = nil
            changed.owed = false
            held[path] = changed
        }
        shownCount = 0
        shownFiles = 0
        state.pictures = 0
        // (An empty one serves any model.)
        guard shownFile.end > 0 else { return }
        if let folder, vectorFile.url != nil, let made = Self.newFile("pictures", in: folder) {
            shownFile = made
        } else {
            shownFile = GrowingFile()
        }
    }

    /// Puts what the index holds of a file in place of what it held of it (nil: the file goes), and keeps
    /// count of how much of the four files is pointed at. (Called with the lock held.)
    private func set(_ entry: Held?, for path: String) {
        let old = held[path]
        if let old {
            passageCount -= old.passages.count
            startBytes -= old.starts.count
            wordCount -= old.words.count
            shownCount -= old.pictures.count
            if !old.pictures.isEmpty, !old.isPDF { shownFiles -= 1 }
        }
        if let entry {
            passageCount += entry.passages.count
            startBytes += entry.starts.count
            wordCount += entry.words.count
            shownCount += entry.pictures.count
            if !entry.pictures.isEmpty, !entry.isPDF { shownFiles += 1 }
        }
        if embedding.needsCentring, old?.passages != entry?.passages {
            if let old { addToCentre(old.passages, times: -1) }
            if let entry { addToCentre(entry.passages, times: 1) }
        }
        held[path] = entry
        state.files = held.count
        state.passages = passageCount
        state.pictures = shownFiles
    }

    /// Adds some passages' vectors to the sum of them all, or takes them off it. (Called with the lock held.)
    private func addToCentre(_ rows: Range<Int>, times: Double) {
        let width = embedding.dimension
        guard !rows.isEmpty, let sum = HalfRows.sum(of: vectorFile.view, rows: rows, width: width) else { return }
        if centreSum.count != width { centreSum = [Double](repeating: 0, count: width) }
        for column in 0..<width { centreSum[column] += times * sum[column] }
    }

    /// The mean of all the passages' vectors, for a model whose vectors have it taken off; nil for any
    /// other. (Called with the lock held.)
    private var centreNow: [Float]? {
        guard embedding.needsCentring else { return nil }
        let dimension = embedding.dimension
        guard passageCount > 0, centreSum.count == dimension else { return [Float](repeating: 0, count: dimension) }
        return centreSum.map { Float($0 / Double(passageCount)) }
    }

    /// Counts anew how much of the four files is pointed at. (Called with the lock held.)
    private func recount() {
        (passageCount, startBytes, shownCount, wordCount, shownFiles) = (0, 0, 0, 0, 0)
        for entry in held.values {
            passageCount += entry.passages.count
            startBytes += entry.starts.count
            wordCount += entry.words.count
            shownCount += entry.pictures.count
            if !entry.pictures.isEmpty, !entry.isPDF { shownFiles += 1 }
        }
        state.files = held.count
        state.passages = passageCount
        state.pictures = shownFiles
    }

    /// What the index holds of a file at a path before anything of it is read: what its name tells.
    private static func held(at path: String, stamp: Stamp) -> Held {
        let url = URL(fileURLWithPath: path)
        var made = Held(stamp: stamp)
        made.name = words(ofName: url.deletingPathExtension().lastPathComponent)
        made.ending = url.pathExtension.lowercased()
        made.isPDF = DocumentText.kind(of: url) == .pdf
        return made
    }

    // MARK: Building

    /// A file's size and when it was last changed: what tells that it has to be read again.
    struct Stamp: Codable, Equatable, Sendable {
        var size: Int64
        var modified: Double

        /// The stamp of the file at a place, asked of the system now (a link is not followed).
        static func of(_ url: URL) -> Stamp {
            var info = stat()
            guard lstat(url.path, &info) == 0 else { return Stamp(size: -1, modified: 0) }
            return Stamp(info)
        }

        init(size: Int64, modified: Double) {
            self.size = size
            self.modified = modified
        }

        /// From what the system says of a file: its size (a folder that is a document, a package, has
        /// none) and when it was last changed, in seconds since 2001 as Foundation counts them.
        init(_ info: stat) {
            size = info.st_mode & S_IFMT == S_IFREG ? Int64(info.st_size) : -1
            modified = Double(info.st_mtimespec.tv_sec) - 978_307_200 + Double(info.st_mtimespec.tv_nsec) / 1_000_000_000
        }

        /// The same file as it was: the same size, and the same date to within two millionths of a second.
        /// (A date is kept as a number that holds a tenth of a millionth of a second at best, and stamps
        /// kept by an Explorer that asked Foundation for it may differ from these in its last place.)
        static func == (one: Stamp, other: Stamp) -> Bool {
            one.size == other.size && abs(one.modified - other.modified) < 0.000_002
        }

        /// The stamp of a file that was not read to its end (the build's time ran out): no file has it, so
        /// the next build reads the file again. (Found in review, 2026-11-26: such a
        /// file was kept under its real size and date, counted as unchanged ever after, and the rest of
        /// it was never read.)
        static let unfinished = Stamp(size: -2, modified: -1)
    }

    /// What stands in front of every passage of a file before it is turned into a vector: the folders that
    /// lead to the file, from the indexed folder down, and the file's name without its extension. A search
    /// then also finds a file by what it is called and where it is kept, which in testing found the right
    /// file first far more often than the text alone.
    static func header(for file: URL, under roots: [URL], namingKind: Bool = false) -> String {
        let path = file.standardizedFileURL.path
        var folders = file.deletingLastPathComponent().lastPathComponent
        for root in roots {
            let base = root.standardizedFileURL.deletingLastPathComponent().path
            if path.hasPrefix(base + "/") {
                folders = String(path.dropFirst(base.count + 1)).split(separator: "/").dropLast().joined(separator: " / ")
                break
            }
        }
        let name = file.deletingPathExtension().lastPathComponent.replacingOccurrences(of: "_", with: " ").replacingOccurrences(of: "-", with: " ")
        let kind = namingKind ? DocumentText.word(for: file).map { " (" + $0 + ")" } ?? "" : ""
        return (folders.isEmpty ? name : folders + " / " + name) + kind
    }

    /// How a file's text is cut up and what is made of its name.
    public struct Passaging: Sendable {
        /// The most words in a passage (on top of what the model can read whole); nil for as many as fit.
        public var mostWords: Int?
        /// How many words of a passage are repeated at the start of the next.
        public var overlap: Int
        /// Whether every file also gets a passage that is its folders and its name alone (a file without
        /// text always does).
        public var nameAlone: Bool
        /// Whether the kind of the file ("Keynote presentation", "picture") stands after its name.
        public var namesKind: Bool
        /// How many of a document's first words stand in front of each of its later passages, to say what
        /// the passage is part of; 0 for none, which is what is built in (more did not help in testing).
        public var leadWords: Int
        /// The most words in a passage of what is said in a film or a recording, and how many are repeated:
        /// speech wanders from one thing to the next, so its passages are shorter than a document's (120
        /// words did best in testing).
        public var spokenWords: Int
        public var spokenOverlap: Int
        /// Whether a picture's text names, in a few words, what the picture shows, beside the words written
        /// on it. Nil for: only when no picture model reads the pictures.
        public var picturesNamed: Bool?

        /// 350 words with 60 repeated did best of the ways tried; a passage for the name alone changed
        /// nothing.
        public init(mostWords: Int? = 350, overlap: Int = 60, nameAlone: Bool = false, namesKind: Bool = true, leadWords: Int = 0,
                    spokenWords: Int = 120, spokenOverlap: Int = 30) {
            self.mostWords = mostWords
            self.overlap = overlap
            self.spokenWords = spokenWords
            self.spokenOverlap = spokenOverlap
            self.nameAlone = nameAlone
            self.namesKind = namesKind
            self.leadWords = leadWords
        }
    }

    /// Brings the index up to date with the documents under `roots`: a document that is as it was when it
    /// was last read keeps its passages, one that is new or has changed is read, one that is gone is taken
    /// out. With `fresh`, or the first time, every document is read. It reads for at most `budget` seconds
    /// (what has not been read by then is left out, and the count says so). `onProgress` is called a few
    /// times a second, from whichever thread is reading.
    ///
    /// Reading everything in a few large folders takes a minute or two; with nothing changed this takes
    /// a fraction of a second, which is what lets the page bring the index up to date each time it is shown.
    @discardableResult
    /// Reads the documents of `roots` into the index: those opened or changed most recently first, and what
    /// is read is searched within `searchableAfter` seconds, before the build is done (then at longer and
    /// longer intervals, so that a large first build does not spend its time copying what it has).
    public func build(roots: [URL], budget: TimeInterval = 600, workers: Int = 4, passaging: Passaging = Passaging(), fresh: Bool = false,
                      searchableAfter: TimeInterval = 3, maxDocuments: Int = SemanticIndex.maxDocuments,
                      onProgress: (@Sendable (SemanticIndexStatus) -> Void)? = nil) -> SemanticIndexStatus {
        // Time by a clock that stands still while the Mac sleeps: otherwise a Mac that sleeps in the middle
        // of a build spends the whole budget asleep.
        @Sendable func now() -> TimeInterval { ProcessInfo.processInfo.systemUptime }
        let started = now()
        lock.lock()
        state.isBuilding = true
        state.filesFound = 0
        state.filesRead = 0
        // What the index holds as the build begins. (What is read is put in its place as the build goes;
        // nothing that is kept is copied.)
        let before = held
        let pictures = self.pictures
        let failedBefore = picturesFailed
        let keeping = !fresh && !before.isEmpty
        state.changedOnly = keeping
        // How long reading everything took is kept while only what changed is read.
        let lastFullRead = state.seconds
        if !keeping { state.seconds = 0 }
        lock.unlock()
        onProgress?(status)

        // What is kept: what the index holds of each file that is as it was.
        let earlier: [String: Held] = keeping ? before : [:]
        var toRead: [(url: URL, stamp: Stamp)] = []
        // The files read again for the picture model alone: as they were, and owed its reading.
        var owedAsTheyWere: [String: Stamp] = [:]
        // The documents opened or changed most recently first, and no more than `maxDocuments` of them: in
        // folders with an enormous number of files the oldest are left out, rather than the index and its
        // builds growing without end. The folders are gone through once, and no more is kept of them on the
        // way than the index could take (`Gathered`): what a look holds, and how long it takes, used to grow
        // with every file under the folders.
        var gathered = Gathered(most: maxDocuments)
        var walkedCount = 0
        // Whether every document met is in the index as it is.
        var asItIs = keeping
        // When each file was last opened, as Spotlight keeps it: asked once, and only when it is needed
        // (to tell which documents are the most recent when there are more than can be kept, and to order
        // what is read).
        var opened: [String: TimeInterval]?
        var openedAsked = false
        var heldTooMuch = false
        let walkStarted = now()
        let looked = DocumentText.walk(roots) { document in
            walkedCount += 1
            let known = earlier[document.path]
            if asItIs, known?.stamp != document.stamp { asItIs = false }
            if gathered.add(document, held: known != nil) {
                if !openedAsked {
                    opened = openedDatesIfKnown(under: roots)
                    openedAsked = true
                    // (Until Spotlight has said, what the index holds stays chosen: see below.)
                    gathered.setOrder(opened: opened, heldFirst: opened == nil && keeping)
                }
                gathered.thin()
            }
            // (Not while Explorer holds too much memory: see `mostHeld`.)
            if walkedCount % 4096 == 0, Self.holdsTooMuch {
                heldTooMuch = true
                return false
            }
            return true
        }
        lock.withLock { walkLast = (now() - walkStarted, looked, walkedCount) }
        if heldTooMuch {
            lock.lock()
            state.isBuilding = false
            state.changedOnly = false
            let asBefore = state
            lock.unlock()
            onProgress?(asBefore)
            return asBefore
        }
        // Nothing new, nothing changed, nothing gone, and no more documents than the index takes: the index
        // stays as it is, and the walk alone has told. The look ends here, before Spotlight is asked when
        // each file was last opened (that only orders what is read, and chooses the documents when there are
        // too many). Most looks are this one: the index looks after every change in its folders and every
        // quarter of an hour.
        // While the picture model may not be run, the pictures and films wait for it (see `mayReadPictures`).
        let picturesWait = pictures != nil && !mayReadPictures()
        // The ones owed a reading, and those of them that can have it now.
        let owedBefore = pictures == nil ? Set<String>() : Set(earlier.lazy.filter { $0.value.owed }.map(\.key))
        let due = picturesWait ? Set<String>() : owedBefore.subtracting(failedBefore)
        if keeping, due.isEmpty, walkedCount <= maxDocuments, walkedCount == before.count, asItIs {
            lock.lock()
            state.filesFound = 0
            state.filesLeftOut = 0
            state.isBuilding = false
            state.changedOnly = false
            let same = state
            lock.unlock()
            onProgress?(same)
            return same
        }
        if !openedAsked { opened = openedDatesIfKnown(under: roots) }
        var found = DocumentText.newestFirst(gathered.all.map { ($0.url, $0.stamp) }, opened: opened ?? [:])
        if opened == nil, keeping, walkedCount > maxDocuments {
            // More documents than the index takes, and Spotlight has not said when any was opened: the ones
            // the index holds stay chosen, rather than others being read in their place by change date.
            found = found.filter { earlier[$0.url.path] != nil } + found.filter { earlier[$0.url.path] == nil }
        }
        let leftOut = max(0, walkedCount - maxDocuments)
        let chosen = Self.chosen(from: found, most: maxDocuments)
        // With more documents than the index takes, the look could not end above. It ends here when every
        // document chosen is held as it is.
        if keeping, due.isEmpty, chosen.count == before.count, chosen.allSatisfy({ earlier[$0.url.path]?.stamp == $0.stamp }) {
            lock.lock()
            state.filesFound = 0
            state.filesLeftOut = leftOut
            state.isBuilding = false
            state.changedOnly = false
            let same = state
            lock.unlock()
            onProgress?(same)
            return same
        }
        // The films read by their pictures: the most recent ones.
        let filmsToShow = pictures == nil ? Set<String>() : Set(chosen.lazy.filter { Self.isFilm($0.url) }.prefix(mostFilmsShown).map(\.url.path))
        var keptCount = 0
        for (url, stamp) in chosen {
            // A file that is as it was keeps what was read of it, unless the picture model owes it a
            // reading that it can have now.
            if let known = earlier[url.path], known.stamp == stamp, !due.contains(url.path) {
                keptCount += 1
            } else {
                toRead.append((url, stamp))
                if earlier[url.path]?.stamp == stamp { owedAsTheyWere[url.path] = stamp }
            }
        }
        let asItWas = owedAsTheyWere
        // The documents opened or changed most recently are read first (`found` is in that order): they are
        // the likeliest to be looked for, and with what is read searched as the build goes, they are found
        // within seconds.
        let documents = toRead
        let unchanged = keeping && documents.isEmpty && keptCount == before.count
        lock.lock()
        if !unchanged {
            // The files that are gone, or no longer among the ones chosen, go from the index now; the first
            // time, and when everything is read anew, all it held goes. A changed document keeps its old
            // passages until it is read again, so that it is not missing from a search made in the meantime.
            // (Whoever shows results hears of it with what is read: `revision` goes up once for a build.)
            let stays = keeping ? Set(chosen.lazy.map(\.url.path)) : Set<String>()
            for path in before.keys where !stays.contains(path) && held[path] != nil { set(nil, for: path) }
            putFilesOnDisk()
        }
        state.filesFound = documents.count
        state.filesLeftOut = leftOut
        lock.unlock()
        if !documents.isEmpty { onProgress?(status) }

        let embedding = self.embedding
        let filmFrames = self.filmFrames
        let pictureSize = pictures?.dimension ?? 0
        let progress = NSLock()
        nonisolated(unsafe) var next = 0
        nonisolated(unsafe) var lastReport = Date.distantPast
        nonisolated(unsafe) var nextSearchable = now() + searchableAfter
        nonisolated(unsafe) var searchableEvery = max(searchableAfter, 0)
        // The documents a worker took up, whatever came of them.
        nonisolated(unsafe) var reached = Set<String>()
        nonisolated(unsafe) var nextKept = keepsEvery.map { now() + $0 } ?? .infinity
        nonisolated(unsafe) var keepsAfter = keepsEvery ?? 0
        nonisolated(unsafe) var keepingNow = false
        let askPace = pace
        let every = max(1, workers), quiet = max(1, quietWorkers)
        DispatchQueue.concurrentPerform(iterations: documents.isEmpty ? 1 : every) { worker in
            while true {
                // How hard to read is asked before each document: the Mac may start saving power, or grow
                // hot, in the middle of a build.
                let pace = documents.isEmpty ? Pace.full : askPace()
                if pace == .wait { return }
                if worker >= (pace == .full ? every : pace == .quiet ? quiet : 1) {
                    // (This worker is one too many for the pace. It looks again in a moment, for as long as
                    // there is something left to read: someone may open the page, or the Mac be plugged in
                    // again, before the build ends.)
                    let over = progress.withLock { next >= documents.count }
                    if over || now() - started >= budget { return }
                    Thread.sleep(forTimeInterval: 0.5)
                    continue
                }
                // Each document in a pool of its own: what AppKit, PDFKit, Vision and Core ML hand out while one is
                // read (a scanned page drawn as a picture alone is some fifteen megabytes) is given back when it
                // is done, and not when the whole build is.
                let goesOn: Bool = autoreleasepool {
                    progress.lock()
                    let index = next
                    next += 1
                    progress.unlock()
                    guard index < documents.count, now() - started < budget else { return false }
                    let (url, stamp) = documents[index]
                    var passages: [(snippet: String, vector: [Float])] = []
                    let header = Self.header(for: url, under: roots, namingKind: passaging.namesKind)
                    let kind = DocumentText.kind(of: url)
                    var cutShort = false
                    // A picture is read by what it shows, and a film by a few pictures out of it: by the picture
                    // model, when there is one and it may be run. One it cannot read now (it has to wait, or
                    // could not be run) is found by its words and is owed the reading.
                    var shown: [[Float]] = []
                    // Whether the file keeps what the picture model made of it before, and, for a film the
                    // model has read now, what the film is.
                    var shownKept = false
                    var shownStamp: Stamp?
                    var owed = false
                    let isFilm = filmsToShow.contains(url.path)
                    if let pictures, kind == .picture || isFilm, !DocumentText.isElsewhere(url) {
                        if picturesWait {
                            owed = true
                        } else if now() - started >= budget {
                            cutShort = true
                        } else if isFilm {
                            if let read = self.lock.withLock({ self.held[url.path]?.shown }), read == stamp {
                                // (A film that is as it was when the model read it is not read again.)
                                shownKept = true
                                shownStamp = stamp
                            } else {
                                (shown, owed) = Self.shown(ofFilm: url, frames: filmFrames, by: pictures)
                                if !owed { shownStamp = stamp }
                            }
                        } else {
                            switch pictures.reading(ofPictureAt: url) {
                            case .shown(let vector): shown = [Self.unitVector(vector, centre: [])]
                            case .nothing: break
                            case .failed: owed = true
                            }
                        }
                        if owed, !picturesWait { self.lock.withLock { _ = self.picturesFailed.insert(url.path) } }
                    } else if pictures != nil, Self.isFilm(url) {
                        // A film no longer among the most recent keeps the pictures it was read by.
                        shownKept = true
                    }
                    // A PDF that is as it was and only owed the picture model's reading of its scanned pages
                    // keeps what was read of its words: its pages are looked at, nothing is read again.
                    let wordsKept = kind == .pdf && asItWas[url.path] != nil && earlier[url.path] != nil
                    // A film or a recording not yet transcribed is found by its name and place until it is, and
                    // is kept under a stamp no file has, so that the build after the transcript reads it again.
                    var waiting = false
                    let text: String
                    if kind == .media, let transcripts, !DocumentText.isElsewhere(url) {
                        let said = transcripts.text(for: url, stamp: stamp)
                        waiting = said == nil
                        text = said ?? ""
                    } else if kind == .pdf, let pictures, !DocumentText.isElsewhere(url) {
                        // A page that is a scan is also read by what it shows, as a picture is: the picture
                        // the page is drawn as for its words is the one the picture model reads.
                        var scans = 0
                        var failed = false
                        var ranOut = false
                        text = DocumentText.text(ofPDF: url, recognising: !wordsKept) { page in
                            scans += 1
                            guard !picturesWait, !ranOut else { return }
                            guard now() - started < budget else {
                                ranOut = true
                                return
                            }
                            switch pictures.reading(ofPicture: page) {
                            case .shown(let vector): shown.append(Self.unitVector(vector, centre: []))
                            case .nothing: break
                            case .failed: failed = true
                            }
                        } ?? ""
                        if ranOut {
                            // (Not half its pages: the next build looks at them all.)
                            shown = []
                            owed = true
                        } else if scans > 0, picturesWait || (failed && shown.isEmpty) {
                            owed = true
                            if !picturesWait { self.lock.withLock { _ = self.picturesFailed.insert(url.path) } }
                        }
                    } else {
                        // (A picture the model has read is not also named in a few words: that found photographs
                        // a little less well. One it has not read is.)
                        text = DocumentText.text(of: url, namingWhatPicturesShow: passaging.picturesNamed ?? shown.isEmpty) ?? ""
                    }
                    var words: [UInt64] = []
                    if !wordsKept {
                        let lead = passaging.leadWords > 0 ? text.split(whereSeparator: { $0.isWhitespace }).prefix(passaging.leadWords).joined(separator: " ") : ""
                        let room = max(40, embedding.passageBudget - embedding.cost(of: header) - 1 - (lead.isEmpty ? 0 : embedding.cost(of: lead) + 2))
                        // (A file that is one long line of packed code gives its beginning alone.)
                        let packed = kind == .plain && DocumentText.isPacked(text)
                        let most = packed ? 1 : kind.map { DocumentText.mostPassages(for: $0, url: url) } ?? 60
                        let spoken = kind == .media
                        for passage in TextChunker.passages(of: text, budget: room, mostWords: spoken ? passaging.spokenWords : passaging.mostWords,
                                                            overlap: spoken ? passaging.spokenOverlap : passaging.overlap, limit: most,
                                                            cost: embedding.cost) {
                            guard now() - started < budget else {
                                cutShort = true
                                break
                            }
                            let opening = passages.isEmpty || lead.isEmpty ? header : header + "\n" + lead + " …"
                            let asked = now()
                            if let vector = embedding.vector(for: opening + "\n" + passage, isQuery: false) {
                                passages.append((String(passage.prefix(220)), vector))
                            }
                            // (Reading gently, the worker rests as long as the model worked.)
                            if pace == .gentle { Thread.sleep(forTimeInterval: min(now() - asked, 2)) }
                        }
                        // A file that gives no text (a scan, a page built by a script) is still found by its name
                        // and its place.
                        if passages.isEmpty || passaging.nameAlone, let vector = embedding.vector(for: header, isQuery: false) {
                            passages.append((passages.first?.snippet ?? "", vector))
                        }
                        // (Worked out before the others are held up at the lock: a long document's words take a while.)
                        words = passages.isEmpty ? [] : RareWords.marks(in: header + "\n" + text, most: kind == .data || packed ? RareWords.mostPerDataFile : RareWords.mostPerFile,
                                                                         cost: embedding.cost)
                    }
                    // What was read, made ready to be kept: also before the others are held up at the lock.
                    // A file the time ran out on is found by what was read of it, and is read again by the next
                    // build: it is kept under a stamp no file has, so that it never counts as unchanged.
                    let read = self.packed(Read(path: url.path, stamp: cutShort || waiting ? .unfinished : stamp, passages: wordsKept ? nil : passages,
                                                words: words, pictures: shownKept ? nil : shown, owed: owed, shown: shownStamp), pictureSize: pictureSize)
                    progress.lock()
                    reached.insert(url.path)
                    let report = Date().timeIntervalSince(lastReport) > 0.25
                    if report { lastReport = Date() }
                    // What is read is searched from the moment the index takes it. Whoever shows results is
                    // told that there is more to find at longer and longer intervals, so that a large first
                    // build does not have every search made again several times a second.
                    var tells = false
                    if now() >= nextSearchable, index + 1 < documents.count {
                        tells = true
                        searchableEvery = min(max(searchableEvery * 2, 1), 60)
                        nextSearchable = now() + searchableEvery
                    }
                    // Kept on the disk too, about once a minute (one worker does it; the others read on).
                    var keeps = false
                    if !keepingNow, now() >= nextKept, index + 1 < documents.count {
                        keepingNow = true
                        keeps = true
                    }
                    progress.unlock()
                    self.lock.lock()
                    self.take(read)
                    if tells { self.state.revision += 1 }
                    self.state.filesRead += 1
                    if !keeping { self.state.seconds = now() - started }
                    let soFar = self.state
                    self.lock.unlock()
                    if keeps {
                        self.keep(seconds: keeping ? lastFullRead : now() - started)
                        progress.lock()
                        keepingNow = false
                        keepsAfter = min(keepsAfter * 2, Self.keepsAtLeastEvery)
                        nextKept = now() + keepsAfter
                        progress.unlock()
                    }
                    if report { onProgress?(soFar) }
                    return true
                }
                if !goesOn { return }
            }
        }

        // Nothing new, nothing changed, nothing gone: the index stays as it is.
        if unchanged {
            lock.lock()
            state.isBuilding = false
            state.changedOnly = false
            let same = state
            lock.unlock()
            onProgress?(same)
            return same
        }
        // What no worker reached (the time ran out, or the Mac had to cool down) stays in the index as it
        // was: a file that has changed under a stamp no file has, so that the next build reads it, and a
        // file that is as it was and only owed the picture model's reading as it is, still owed. (A changed
        // file that was not reached used to go from the index until a later build read it.)
        lock.lock()
        for (url, _) in documents where !reached.contains(url.path) {
            guard var entry = held[url.path] else { continue }
            if asItWas[url.path] != nil { entry.owed = true } else { entry.stamp = .unfinished }
            held[url.path] = entry
        }
        state.model = embedding.name
        state.closeScore = embedding.closeScore
        state.revision += 1
        state.isBuilding = false
        state.changedOnly = false
        state.seconds = keeping ? lastFullRead : now() - started
        let done = state
        lock.unlock()
        keep(seconds: done.seconds)
        tidy()
        onProgress?(done)
        return done
    }

    /// What was read of a file.
    private struct Read: Sendable {
        var path: String
        var stamp: Stamp
        /// Its passages, each with how it starts; nil when the file keeps the ones it has, and its rare words.
        var passages: [(snippet: String, vector: [Float])]?
        /// The file's rare words, as they are kept.
        var words: [UInt64] = []
        /// What the picture model made of the file, each at length 1: one vector for a picture, a few for
        /// a film (of pictures out of it), one for each scanned page of a PDF, none for other files and
        /// when there is no picture model; nil when the file keeps what the model made of it before.
        var pictures: [[Float]]?
        /// Whether the picture model has yet to read it.
        var owed = false
        /// For a film the picture model has read: what the film was then.
        var shown: Stamp?
    }

    /// What was read of a file as it goes into the index's four files: the vectors in 16 bits a number, each
    /// passage's start behind its length. (Made outside the lock: turning the numbers takes a moment.)
    private struct Packed {
        var path: String
        var stamp: Stamp
        var passages: (rows: Data, count: Int, starts: Data, words: Data)?
        var pictures: (rows: Data, count: Int)?
        var owed: Bool
        var shown: Stamp?
    }

    private func packed(_ read: Read, pictureSize: Int) -> Packed {
        var made = Packed(path: read.path, stamp: read.stamp, owed: read.owed, shown: read.shown)
        if let passages = read.passages {
            let dimension = embedding.dimension
            var numbers: [Float] = []
            numbers.reserveCapacity(passages.count * dimension)
            var starts = Data()
            var count = 0
            for passage in passages where passage.vector.count == dimension {
                numbers.append(contentsOf: embedding.needsCentring ? passage.vector : Self.unitVector(passage.vector, centre: []))
                // (A start is 220 characters at most; no more than this many bytes of it are kept.)
                let text = Array(passage.snippet.utf8.prefix(60_000))
                starts.append(UInt8(text.count & 0xff))
                starts.append(UInt8(text.count >> 8))
                starts.append(contentsOf: text)
                count += 1
            }
            made.passages = (HalfFloats.data(numbers), count, starts, read.words.withUnsafeBufferPointer { Data(buffer: $0) })
        }
        if let pictures = read.pictures {
            var numbers: [Float] = []
            var count = 0
            for picture in pictures where pictureSize > 0 && picture.count == pictureSize {
                numbers.append(contentsOf: picture)
                count += 1
            }
            made.pictures = (HalfFloats.data(numbers), count)
        }
        return made
    }

    /// Takes what was read of a file as the index's own, in place of what it held of it: the rows are added
    /// at the end of the four files, and what the index held of the file before is no longer pointed at. A
    /// file that gave no passage goes from the index. False when the rows could not be written (the disk
    /// is full): what the index held of the file then stays, and the next build reads it again. (Called
    /// with the lock held.)
    @discardableResult
    private func take(_ read: Packed) -> Bool {
        var entry = held[read.path] ?? Self.held(at: read.path, stamp: read.stamp)
        if let passages = read.passages {
            guard passages.count > 0 else {
                set(nil, for: read.path)
                return true
            }
            guard let rows = vectorFile.append(passages.rows), let starts = startFile.append(passages.starts),
                  let words = wordFile.append(passages.words) else { return false }
            let width = embedding.dimension * 2
            entry.passages = (rows / width)..<(rows / width + passages.count)
            entry.starts = starts..<(starts + passages.starts.count)
            entry.words = (words / 8)..<((words + passages.words.count) / 8)
        }
        if let pictures = read.pictures {
            if pictures.count == 0 {
                entry.pictures = 0..<0
            } else {
                guard let rows = shownFile.append(pictures.rows) else { return false }
                let width = pictures.rows.count / pictures.count
                entry.pictures = (rows / width)..<(rows / width + pictures.count)
            }
            entry.shown = read.shown
        }
        guard !entry.passages.isEmpty else {
            set(nil, for: read.path)
            return true
        }
        entry.stamp = read.stamp
        entry.owed = read.owed
        set(entry, for: read.path)
        return true
    }

    /// What a look keeps of the documents it meets on its way through the folders: of each of the two sorts
    /// (what people write and look at; source code and files of rows, which give way to it, `givesWay`) the
    /// most recent, and never more than twice as many as the index takes. With no more documents than that
    /// under the folders it keeps them all; with millions it still keeps a few tens of thousands.
    struct Gathered {
        private struct Kept {
            let document: DocumentText.Found
            /// When it was last opened or changed, whichever is later.
            var recent: Double
            /// Whether the index holds it.
            let held: Bool
        }

        let most: Int
        private var writing: [Kept] = []
        private var others: [Kept] = []
        private var opened: [String: TimeInterval]?
        private var heldFirst = false

        init(most: Int) { self.most = max(1, most) }

        /// Takes a document. True when one sort has grown to twice what is kept of it: time to `thin`.
        mutating func add(_ document: DocumentText.Found, held: Bool) -> Bool {
            let kept = Kept(document: document, recent: max(opened?[document.path] ?? 0, document.stamp.modified), held: held)
            if DocumentText.givesWay(document.kind, path: document.path) {
                others.append(kept)
                return others.count >= 2 * most
            }
            writing.append(kept)
            return writing.count >= 2 * most
        }

        /// What the documents are ordered by from now on: when each was last opened, where Spotlight has
        /// said; and, where it has not and an index is kept, what the index holds before what it does not.
        mutating func setOrder(opened: [String: TimeInterval]?, heldFirst: Bool) {
            self.opened = opened
            self.heldFirst = heldFirst
            guard let opened else { return }
            for place in writing.indices { writing[place].recent = max(opened[writing[place].document.path] ?? 0, writing[place].document.stamp.modified) }
            for place in others.indices { others[place].recent = max(opened[others[place].document.path] ?? 0, others[place].document.stamp.modified) }
        }

        /// Lets go of all but the most recent of a sort that has grown to twice what is kept.
        mutating func thin() {
            let heldFirst = heldFirst
            func first(_ one: Kept, _ other: Kept) -> Bool {
                if heldFirst, one.held != other.held { return one.held }
                return one.recent != other.recent ? one.recent > other.recent : one.document.path < other.document.path
            }
            if writing.count >= 2 * most {
                writing.sort(by: first)
                writing.removeLast(writing.count - most)
            }
            if others.count >= 2 * most {
                others.sort(by: first)
                others.removeLast(others.count - most)
            }
        }

        /// The documents kept, in no order.
        var all: [DocumentText.Found] { writing.map(\.document) + others.map(\.document) }
    }

    /// The documents the index takes when the folders hold more than it takes: what people write and look at
    /// (documents, pictures, films, saved pages, mail) before source code and files of rows and records, and
    /// each of the two in the order given (the most recent first); what is chosen stays in that order. With
    /// the most recent taken whatever they were, a few folders of code that a tool had just written over
    /// took the index, and the documents of someone who writes code were not in it.
    static func chosen(from found: [(url: URL, stamp: Stamp)], most: Int) -> [(url: URL, stamp: Stamp)] {
        guard found.count > most else { return found }
        var taken = [Bool](repeating: false, count: found.count)
        var count = 0
        for place in found.indices where count < most && !DocumentText.givesWay(found[place].url) {
            taken[place] = true
            count += 1
        }
        for place in found.indices where count < most && !taken[place] {
            taken[place] = true
            count += 1
        }
        return found.indices.filter { taken[$0] }.map { found[$0] }
    }

    /// Whether a file is a film (not a sound recording).
    static func isFilm(_ url: URL) -> Bool {
        DocumentText.kind(of: url) == .media && DocumentText.movieEndings.contains(url.pathExtension.lowercased())
    }

    /// What the picture model makes of a few pictures out of a film, each at length 1.
    /// `owed`: the model could not be run on any of its pictures this time, so the film is owed its reading.
    private static func shown(ofFilm url: URL, frames: @Sendable (URL) -> [CGImage], by pictures: any PictureEmbedding) -> (vectors: [[Float]], owed: Bool) {
        var vectors: [[Float]] = []
        var failed = false
        for frame in frames(url) {
            switch pictures.reading(ofPicture: frame) {
            case .shown(let vector): vectors.append(Self.unitVector(vector, centre: []))
            case .nothing: break
            case .failed: failed = true
            }
        }
        // (What a failed model gave is not kept as the film's reading.)
        if vectors.isEmpty, failed { return ([], true) }
        return (vectors, false)
    }

    /// A vector with the mean taken off, at length 1 (all zeros when nothing is left).
    static func unitVector(_ vector: [Float], centre: [Float]) -> [Float] {
        var made = vector
        if centre.count == made.count { for index in made.indices { made[index] -= centre[index] } }
        var length: Float = 0
        vDSP_svesq(made, 1, &length, vDSP_Length(made.count))
        length = length.squareRoot()
        guard length > 0 else { return made }
        var scale = 1 / length
        vDSP_vsmul(made, 1, &scale, &made, 1, vDSP_Length(made.count))
        return made
    }

    // MARK: Searching

    /// From this closeness on, two files' best passages say the same (two copies of a file, versions of one
    /// page): later ones are held back to the end of the list, so that look-alikes do not crowd out the rest.
    public static let alike: Float = 0.92

    /// The words of a file's name, or of what was typed, for telling whether one names the other: lower case,
    /// cut wherever something is neither a letter nor a digit, where a small letter is followed by a capital
    /// and between letters and digits.
    static func words(ofName text: String) -> [String] {
        var words: [String] = []
        var current = ""
        var last: Character?
        for character in text {
            guard character.isLetter || character.isNumber else {
                if !current.isEmpty { words.append(current.lowercased()) }
                current = ""
                last = nil
                continue
            }
            if let last, (last.isLowercase && character.isUppercase) || last.isLetter != character.isLetter, !current.isEmpty {
                words.append(current.lowercased())
                current = ""
            }
            current.append(character)
            last = character
        }
        if !current.isEmpty { words.append(current.lowercased()) }
        return words
    }

    /// How much of a file's name what was typed makes up, from just above 0 to 1 (all of it); nil when
    /// what was typed does not name the file. It names it when every word typed is a word of the name or
    /// the start of one (three letters at least), the name's ending aside ("report.pdf" names "Report.pdf",
    /// and "pdf" alone names nothing).
    static func share(ofName name: [String], ending: String, typed: [String]) -> Float? {
        guard !name.isEmpty, !typed.isEmpty else { return nil }
        var named = [Bool](repeating: false, count: name.count)
        for word in typed {
            var found = false
            for (index, part) in name.enumerated() where part == word || (word.count >= 3 && part.hasPrefix(word)) {
                named[index] = true
                found = true
            }
            if !found, word != ending { return nil }
        }
        let count = named.filter { $0 }.count
        return count > 0 ? Float(count) / Float(name.count) : nil
    }

    /// The files whose passages lie closest to what is asked, best first: each file once, with its best
    /// passage.
    ///
    /// A file whose name is what was typed, or has every word typed in it, comes before the ones found by
    /// meaning alone, the one whose name is most fully typed first. `namesFirst: false` lists by closeness
    /// alone.
    ///
    /// A file whose best passage says nearly the same as that of a file already listed is held back to the
    /// end of the list, so that one set of look-alikes does not fill its top; pass nil for `holdingBackAlike`
    /// to leave them where they are.
    ///
    /// With a picture model, the pictures are asked too: a picture's score is how close it lies to the
    /// words, read on the scale of the text model's scores (`PictureEmbedding.close`), and a picture counts
    /// by the better of its two scores, what is written on it or what it shows.
    ///
    /// A file that holds the rare words asked for (`RareWords`: numbers, codes, words the model has no piece
    /// of its own for) scores `wordsWeight` higher when it holds them all, and by the square of the share it
    /// holds otherwise; 0 leaves the words out of it.
    public func search(_ query: String, limit: Int = 30, holdingBackAlike alike: Float? = SemanticIndex.alike,
                       namesFirst: Bool = true, wordsWeight: Float = SemanticIndex.wordsWeight) -> [SemanticMatch] {
        let asked = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !asked.isEmpty, let raw = embedding.vector(for: asked, isQuery: true) else { return [] }
        lock.lock()
        let dimension = embedding.dimension
        // What the index holds at this moment: its files, and the four files of rows as far as they go now.
        // (Rows added while the search runs are not looked at, and none that is there is ever changed.)
        let files = Array(held)
        let vectors = vectorFile.view, starts = startFile.view, shown = shownFile.view, marks = wordFile.view
        let centre = centreNow
        let shownCount = self.shownCount
        let pictures = self.pictures
        lock.unlock()
        let count = dimension > 0 ? vectors.count / (dimension * 2) : 0
        guard !files.isEmpty, count > 0, raw.count == dimension else { return [] }
        let wanted = Self.unitVector(raw, centre: centre ?? [])
        let scores = HalfRows.closeness(of: vectors, rows: count, width: dimension, to: wanted, centre: centre)
        // For each file: its best score, the passage that gave its best score among passages (whose start is
        // shown), and the picture, when what the picture shows is what scored best.
        var best = [(score: Float, passage: Int, picture: Int?)?](repeating: nil, count: files.count)
        for (place, file) in files.enumerated() {
            for passage in file.value.passages where passage < count {
                if let known = best[place], known.score >= scores[passage] { continue }
                best[place] = (scores[passage], passage, nil)
            }
        }
        let pictureSize = pictures?.dimension ?? 0
        let shownRows = pictureSize > 0 ? shown.count / (pictureSize * 2) : 0
        if let pictures, shownCount > 0, shownRows > 0, let words = pictures.vector(forWords: asked), words.count == pictureSize {
            let sought = Self.unitVector(words, centre: [])
            let closeness = HalfRows.closeness(of: shown, rows: shownRows, width: pictureSize, to: sought)
            for (place, file) in files.enumerated() {
                for picture in file.value.pictures where picture < shownRows {
                    // Where the text model has no mark for a close match (the general model), the two models'
                    // scores cannot be laid side by side: a picture then counts only when the picture model
                    // itself calls it close, and not for every question it lies somewhere near.
                    if embedding.closeScore == nil, let mark = pictures.close, closeness[picture] < mark { continue }
                    var score = Self.score(ofPictureAt: closeness[picture], by: pictures, besideTextCloseAt: embedding.closeScore)
                    if file.value.isPDF { score -= Self.pageOffset }
                    guard let known = best[place] else { continue }
                    if score > known.score { best[place] = (score, known.passage, picture) }
                }
            }
        }
        // Exact words: the rare words asked for, and which files hold them. The files' words are read a
        // stretch of their file at a time, in the order they lie in it.
        let sought = Array(Set(RareWords.words(in: asked).filter { RareWords.isRare($0, cost: embedding.cost) }.map(RareWords.mark)))
        if wordsWeight > 0, !sought.isEmpty {
            let all = marks.count / 8
            var stretch: [UInt64] = []
            var stretchStart = 0
            for place in files.indices.sorted(by: { files[$0].value.words.lowerBound < files[$1].value.words.lowerBound }) {
                let words = files[place].value.words
                guard let known = best[place], !words.isEmpty, words.upperBound <= all else { continue }
                if words.lowerBound < stretchStart || words.upperBound > stretchStart + stretch.count {
                    let length = min(max(words.count, 1 << 17), all - words.lowerBound)
                    stretch = [UInt64](repeating: 0, count: length)
                    stretchStart = words.lowerBound
                    let read = stretch.withUnsafeMutableBytes { bytes in
                        bytes.baseAddress.map { marks.read((stretchStart * 8)..<((stretchStart + length) * 8), into: $0) } ?? false
                    }
                    if !read {
                        stretch = []
                        continue
                    }
                }
                let holds = stretch.withUnsafeBufferPointer { kept in
                    sought.filter { Self.holds(kept, from: words.lowerBound - stretchStart, to: words.upperBound - stretchStart, $0) }.count
                }
                if holds > 0 {
                    let share = Float(holds) / Float(sought.count)
                    best[place] = (known.score + wordsWeight * share * share, known.passage, known.picture)
                }
            }
        }
        // The files named by what was typed, the most fully named first, the closer one first among equals.
        var named: [(file: Int, share: Float, score: Float)] = []
        let typed = namesFirst ? Self.words(ofName: asked) : []
        if !typed.isEmpty {
            for (place, file) in files.enumerated() {
                if let share = Self.share(ofName: file.value.name, ending: file.value.ending, typed: typed), let found = best[place] {
                    named.append((place, share, found.score))
                }
            }
            named.sort { ($0.share, $0.score) != ($1.share, $1.score) ? ($0.share, $0.score) > ($1.share, $1.score) : files[$0.file].key < files[$1.file].key }
            named = Array(named.prefix(limit))
        }
        let byName = Set(named.map(\.file))
        // (Ties go by the file's path, so that the same search lists the same way every time.)
        var listed: [(file: Int, found: (score: Float, passage: Int, picture: Int?))] = files.indices.compactMap { place in
            byName.contains(place) ? nil : best[place].map { (place, $0) }
        }
        listed.sort { $0.found.score != $1.found.score ? $0.found.score > $1.found.score : files[$0.file].key < files[$1.file].key }
        listed = Array(listed.prefix(max(0, limit - named.count)))
        if let alike {
            var front: [(file: Int, found: (score: Float, passage: Int, picture: Int?))] = []
            var back: [(file: Int, found: (score: Float, passage: Int, picture: Int?))] = []
            // The vectors of the passages and pictures compared, each read once, ready to be compared.
            var passagesRead: [Int: [Float]] = [:]
            var picturesRead: [Int: [Float]] = [:]
            func passage(_ row: Int) -> [Float] {
                if let known = passagesRead[row] { return known }
                let read = HalfRows.row(row, of: vectors, width: dimension, centre: centre) ?? []
                passagesRead[row] = read
                return read
            }
            func picture(_ row: Int) -> [Float] {
                if let known = picturesRead[row] { return known }
                let read = HalfRows.row(row, of: shown, width: pictureSize) ?? []
                picturesRead[row] = read
                return read
            }
            for candidate in listed {
                // Two files found by their words are alike when the passages are; two found by what they
                // show, when the pictures are; one of each is not compared, nor a film with a picture (a
                // film that holds a picture is no copy of it).
                let isAlike = front.contains { other in
                    var closeness: Float = 0
                    if let first = candidate.found.picture, let second = other.found.picture,
                       Self.isFilm(URL(fileURLWithPath: files[candidate.file].key)) == Self.isFilm(URL(fileURLWithPath: files[other.file].key)) {
                        let one = picture(first), two = picture(second)
                        if pictureSize > 0, one.count == pictureSize, two.count == pictureSize { vDSP_dotpr(one, 1, two, 1, &closeness, vDSP_Length(pictureSize)) }
                    } else if candidate.found.picture == nil, other.found.picture == nil {
                        let one = passage(candidate.found.passage), two = passage(other.found.passage)
                        if one.count == dimension, two.count == dimension { vDSP_dotpr(one, 1, two, 1, &closeness, vDSP_Length(dimension)) }
                    }
                    return closeness >= alike
                }
                if isAlike { back.append(candidate) } else { front.append(candidate) }
            }
            listed = front + back
        }
        func start(of passage: Int, in file: Int) -> String {
            Self.start(ofPassage: passage - files[file].value.passages.lowerBound, among: files[file].value.starts, of: starts)
        }
        let first = named.compactMap { entry in
            best[entry.file].map { SemanticMatch(url: URL(fileURLWithPath: files[entry.file].key), score: $0.score, snippet: start(of: $0.passage, in: entry.file), byName: true) }
        }
        return first + listed.map { entry in
            SemanticMatch(url: URL(fileURLWithPath: files[entry.file].key), score: entry.found.score, snippet: start(of: entry.found.passage, in: entry.file))
        }
    }

    /// How one of a file's passages starts: the starts lie one after another in the file of starts, each
    /// behind its length (two bytes).
    private static func start(ofPassage passage: Int, among range: Range<Int>, of starts: GrowingFile.View) -> String {
        guard passage >= 0, let bytes = starts.bytes(range) else { return "" }
        var at = 0
        var index = 0
        while at + 2 <= bytes.count {
            let length = Int(bytes[at]) | Int(bytes[at + 1]) << 8
            at += 2
            guard at + length <= bytes.count else { break }
            if index == passage { return String(decoding: bytes[at..<(at + length)], as: UTF8.self) }
            at += length
            index += 1
        }
        return ""
    }

    /// Gets the picture model ready to be asked for words (it loads when first used, which takes a moment):
    /// called when a search is likely to follow.
    public func prepareToSearch() {
        let model = lock.withLock { shownCount == 0 ? nil : pictures }
        model?.prepare()
    }

    /// What is taken off the score the picture model gives a scanned page of a PDF. A page full of writing
    /// lies closer to any words on its subject than a photograph lies to words that say what it shows, so
    /// that, read on the photographs' scale, scanned pages stood before the documents on the same subject.
    /// Measured among 47,000 files of every kind: with nothing taken off, the right paper fell out of the
    /// first ten for 6 questions in 100 of one set of papers; with this taken off the papers stand as they
    /// did before pages were read this way, and a scanned figure is still found first for 51 questions in
    /// 100, where it was 31 by its words alone (and 57 with nothing taken off).
    public static let pageOffset: Float = 0.06

    /// How much higher a file scores that holds every rare word asked for.
    public static let wordsWeight: Float = 0.1

    /// Whether a rising row of marks holds one, between two places.
    private static func holds(_ marks: UnsafeBufferPointer<UInt64>, from: Int, to: Int, _ mark: UInt64) -> Bool {
        var low = from, high = to
        while low < high {
            let middle = (low + high) / 2
            if marks[middle] < mark { low = middle + 1 } else { high = middle }
        }
        return low < to && marks[low] == mark
    }

    /// How a picture's closeness to the words reads beside the text model's scores: the picture model's
    /// mark for a picture that shows what was asked stands at the text model's mark for a close match
    /// (`textClose`), and closeness above or below it counts as the picture model says. Where either mark
    /// is unknown the closeness is taken as it is.
    static func score(ofPictureAt closeness: Float, by pictures: any PictureEmbedding, besideTextCloseAt textClose: Float?) -> Float {
        guard let mark = pictures.close, let textClose else { return closeness }
        return textClose + (closeness - mark) * pictures.scale
    }

    // MARK: Keeping

    /// The index as it was kept before the ledger (versions 4 to 6: index.json beside three files of
    /// numbers, all read into memory when the program started and written whole at every save). One kept
    /// that way is taken up once (`takeUpEarlier`) and kept the new way from then on.
    private struct Saved: Codable {
        /// Raised when what is embedded changed (2: the folders and the name in front of each passage,
        /// passages by the model's own measure with an overlap, a passage for a file without text; 3: many
        /// more kinds of file, and the kind named after the file's name; 4: each file's size and date, so
        /// that a file that has not changed is not read again; 5: what is said in films and recordings in
        /// passages of 120 words; 6: each file's rare words, the pictures as the picture model reads them, and
        /// the vectors in 16 bits a number: an earlier index is taken up with everything read again, and one
        /// made with another picture model or with none with its pictures read again).
        static let last = 6
        var version: Int
        var model: String
        var dimension: Int
        var files: [String]
        var stamps: [Stamp]
        var passageFile: [Int]
        var snippets: [String]
        var seconds: Double
        /// The picture model the pictures were read with (nil for none), and which file each is.
        var pictureModel: String?
        var pictureDimension: Int?
        var pictureFile: [Int]?
        /// Where each file's rare words begin in the row of them (one more entry than there are files).
        var wordStarts: [Int]?
        /// The files the picture model has yet to read.
        var owed: [Int]?
        /// True when the picture model also read the scanned pages of the PDFs (or owes them that); nil for
        /// an index kept before it did, and for one kept without a picture model.
        var pages: Bool?
        /// What that save's three files of numbers are named after ("vectors-<set>.bin" and so on); nil
        /// for an index kept before they were (then "vectors.bin", "pictures.bin", "words.bin").
        var set: String?
    }

    private static func numberFile(_ kind: String, set: String?, in folder: URL) -> URL {
        folder.appendingPathComponent(set.map { "\(kind)-\($0).bin" } ?? "\(kind).bin")
    }

    /// A new, empty file of rows in the index's folder, under a name of its own; nil when it cannot be made.
    private static func newFile(_ kind: String, in folder: URL) -> GrowingFile? {
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let name = String(UUID().uuidString.prefix(8)).lowercased()
        return GrowingFile(at: folder.appendingPathComponent("\(kind)-\(name).bin"))
    }

    /// Four new, empty files of rows (`IndexLedger.kinds`): in the folder, or in memory; nil when they cannot
    /// all be made in the folder.
    private static func newFiles(in folder: URL?) -> [GrowingFile]? {
        guard let folder else { return IndexLedger.kinds.map { _ in GrowingFile() } }
        let made = IndexLedger.kinds.compactMap { newFile($0, in: folder) }
        guard made.count == IndexLedger.kinds.count else {
            remove(made)
            return nil
        }
        return made
    }

    private static func remove(_ files: [GrowingFile]) {
        for file in files { if let url = file.url { try? FileManager.default.removeItem(at: url) } }
    }

    /// Whether a file in the index's folder is one the index made: a file of rows, or the index as it was
    /// kept before the ledger.
    private static func isOfTheIndex(_ name: String) -> Bool {
        name == "index.json" || (name.hasSuffix(".bin") && IndexLedger.kinds.contains { name == "\($0).bin" || name.hasPrefix("\($0)-") })
    }

    /// The four files are made on the disk the first time something is to be kept in them (an index taken
    /// up from the disk has them already). Where they cannot be made, the index stays in memory. (Called
    /// with the lock held.)
    private func putFilesOnDisk() {
        guard let folder, vectorFile.url == nil, vectorFile.end == 0, startFile.end == 0, shownFile.end == 0, wordFile.end == 0,
              let made = Self.newFiles(in: folder) else { return }
        (vectorFile, startFile, shownFile, wordFile) = (made[0], made[1], made[2], made[3])
    }

    /// Keeps the index on disk. What was added to the four files since the last time is written through to
    /// the disk; then the ledger, which names the files and says where each file's rows lie, is written in
    /// one step. So the ledger and the rows always belong together, whatever happens in between (the disk
    /// fills, the program is ended), and keeping costs what was read since the last time and the ledger,
    /// never the whole index. The files an earlier ledger named go once the new one is in place.
    private func keep(seconds: Double) {
        guard let folder else { return }
        lock.lock()
        let files = [vectorFile, startFile, shownFile, wordFile]
        let names = files.compactMap { $0.url?.lastPathComponent }
        guard names.count == files.count else {
            lock.unlock()
            return
        }
        let entries = held.map { path, entry in
            IndexLedger.Entry(path: path, size: entry.stamp.size, modified: entry.stamp.modified, passages: entry.passages, starts: entry.starts,
                              pictures: entry.pictures, words: entry.words, owed: entry.owed, shown: entry.shown.map { ($0.size, $0.modified) })
        }
        let ledger = IndexLedger(model: embedding.name, dimension: embedding.dimension, pictureModel: pictures?.name, pictureDimension: pictures?.dimension ?? 0,
                                 seconds: seconds, names: names, ends: files.map(\.end), centre: embedding.needsCentring ? centreSum : [],
                                 entries: entries.sorted { $0.path < $1.path })
        lock.unlock()
        for file in files { file.sync() }
        guard ledger.write(in: folder) else { return }
        let mine = Set(names)
        for name in (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [] where !mine.contains(name) && Self.isOfTheIndex(name) {
            try? FileManager.default.removeItem(at: folder.appendingPathComponent(name))
        }
    }

    /// Writes the four files anew without what no file in the index points at any more, when such leftovers
    /// have come to more than half of what one of them holds that is pointed at (and to more than
    /// `tidiesFrom` bytes): a file that is read again leaves its earlier rows behind, and one that is gone
    /// all of them. Each file's rows are copied as they are, in the order of the paths, with never more
    /// than one file's in memory; whoever is searching goes on reading the files as they were.
    private func tidy() {
        lock.lock()
        let pictureSize = pictures?.dimension ?? 0
        // How many bytes a row of each of the four files is.
        let units = [embedding.dimension * 2, 1, pictureSize * 2, 8]
        let files = [vectorFile, startFile, shownFile, wordFile]
        let pointedAt = [passageCount * units[0], startBytes, shownCount * units[2], wordCount * 8]
        guard zip(files, pointedAt).contains(where: { $0.end - $1 > max($1 / 2, tidiesFrom) }) else {
            lock.unlock()
            return
        }
        let before = held
        let views = files.map(\.view)
        let folder = vectorFile.url == nil ? nil : self.folder
        lock.unlock()
        guard let made = Self.newFiles(in: folder) else { return }
        var moved: [String: Held] = [:]
        moved.reserveCapacity(before.count)
        var whole = true
        func move(_ rows: Range<Int>, of file: Int) -> Range<Int>? {
            guard !rows.isEmpty else { return 0..<0 }
            let unit = units[file]
            guard unit > 0, let bytes = views[file].bytes((rows.lowerBound * unit)..<(rows.upperBound * unit)),
                  let start = bytes.withUnsafeBytes({ made[file].append($0) }) else { return nil }
            return (start / unit)..<(start / unit + rows.count)
        }
        for path in before.keys.sorted() {
            guard var entry = before[path] else { continue }
            guard let passages = move(entry.passages, of: 0), let starts = move(entry.starts, of: 1), let pictures = move(entry.pictures, of: 2),
                  let words = move(entry.words, of: 3) else {
                whole = false
                break
            }
            (entry.passages, entry.starts, entry.pictures, entry.words) = (passages, starts, pictures, words)
            moved[path] = entry
        }
        lock.lock()
        // (Nothing was read meanwhile: only a build adds to the index, and this is the end of one.)
        let now = [vectorFile, startFile, shownFile, wordFile]
        guard whole, held.count == before.count, zip(now, zip(files, views)).allSatisfy({ $0 === $1.0 && $0.end == $1.1.count }) else {
            lock.unlock()
            Self.remove(made)
            return
        }
        (vectorFile, startFile, shownFile, wordFile) = (made[0], made[1], made[2], made[3])
        held = moved
        let seconds = state.seconds
        lock.unlock()
        keep(seconds: seconds)
    }

    /// Takes up the index kept on disk. False when there is none that fits this model. Nothing of the
    /// passages is read: the ledger says where each file's rows lie, and a search reads them from there.
    /// Where there is no ledger that can be taken up, an index kept the earlier way is (an earlier Explorer
    /// run in between keeps its own and clears away files of this one's).
    @discardableResult
    public func load() -> Bool {
        guard let folder else { return false }
        if let ledger = IndexLedger.read(in: folder), takeUp(ledger, in: folder) { return true }
        return takeUpEarlier(in: folder)
    }

    private func takeUp(_ ledger: IndexLedger, in folder: URL) -> Bool {
        let dimension = embedding.dimension
        let units = [dimension * 2, 1, ledger.pictureDimension * 2, 8]
        guard ledger.model == embedding.name, ledger.dimension == dimension, dimension > 0, ledger.names.count == units.count, ledger.ends.count == units.count,
              ledger.names.allSatisfy({ Self.isOfTheIndex($0) && !$0.contains("/") }), Set(ledger.names).count == units.count,
              zip(ledger.ends, units).allSatisfy({ $1 > 0 ? $0 % $1 == 0 : $0 == 0 }),
              !embedding.needsCentring || ledger.centre.count == dimension || ledger.entries.isEmpty else { return false }
        // The four files as the ledger names them, each holding at least what the ledger counts. (A file
        // of some other name does not stand in for one that is gone.)
        let files = zip(ledger.names, ledger.ends).compactMap { name, end -> GrowingFile? in
            let url = folder.appendingPathComponent(name)
            return FileManager.default.fileExists(atPath: url.path) ? GrowingFile(at: url, end: end) : nil
        }
        guard files.count == units.count else { return false }
        let rows = zip(ledger.ends, units).map { $1 > 0 ? $0 / $1 : 0 }
        var taken: [String: Held] = [:]
        taken.reserveCapacity(ledger.entries.count)
        for entry in ledger.entries {
            guard !entry.passages.isEmpty, entry.passages.upperBound <= rows[0], entry.starts.upperBound <= rows[1], entry.pictures.upperBound <= rows[2],
                  entry.words.upperBound <= rows[3], taken[entry.path] == nil else { return false }
            var made = Self.held(at: entry.path, stamp: Stamp(size: entry.size, modified: entry.modified))
            (made.passages, made.starts, made.pictures, made.words) = (entry.passages, entry.starts, entry.pictures, entry.words)
            made.owed = entry.owed
            made.shown = entry.shown.map { Stamp(size: $0.size, modified: $0.modified) }
            taken[entry.path] = made
        }
        lock.lock()
        (vectorFile, startFile, shownFile, wordFile) = (files[0], files[1], files[2], files[3])
        held = taken
        recount()
        centreSum = embedding.needsCentring ? ledger.centre : []
        settlePictures(keptWith: ledger.pictureModel, dimension: ledger.pictureDimension, pages: true, rowsThere: true)
        state.seconds = ledger.seconds
        state.model = embedding.name
        state.closeScore = embedding.closeScore
        state.revision += 1
        lock.unlock()
        return true
    }

    /// After an index is taken up from the disk: what follows from the picture model in use now not being
    /// the one the index was kept with. (Called with the lock held.)
    private func settlePictures(keptWith model: String?, dimension: Int, pages: Bool, rowsThere: Bool) {
        let pictures = self.pictures
        // The pictures as the picture model read them stay when they were read with the one in use now.
        let kept = pictures != nil && rowsThere && model == pictures?.name && dimension == pictures?.dimension
        if !kept { forgetPictures() }
        if pictures != nil, !kept {
            // Read without the picture model, or with another: the next build reads the pictures again
            // (only them), and looks at the PDFs' pages for scans to read.
            for (path, entry) in held {
                let url = URL(fileURLWithPath: path)
                let kind = DocumentText.kind(of: url)
                var changed = entry
                if kind == .picture || Self.isFilm(url) { changed.stamp = .unfinished }
                if kind == .pdf { changed.owed = true }
                held[path] = changed
            }
        } else if pictures == nil, model != nil {
            // Read with a picture model, and none is in use now: the pictures were read without the few
            // words for what they show, so the next build reads them again with those.
            for (path, entry) in held where DocumentText.kind(of: URL(fileURLWithPath: path)) == .picture {
                var changed = entry
                changed.stamp = .unfinished
                held[path] = changed
            }
        } else if kept, !pages {
            // Kept before the picture model read the scanned pages of PDFs: the PDFs are owed that.
            for (path, entry) in held where entry.isPDF && !entry.owed {
                var changed = entry
                changed.owed = true
                held[path] = changed
            }
        }
    }

    /// Takes up an index kept before the ledger, and keeps it the new way at once: its vectors are copied
    /// into the new files as they are (an index older than version 6 has them in 32 bits a number, which
    /// are brought to 16), so nothing is read again that would not have been. False when there is none
    /// that fits this model.
    private func takeUpEarlier(in folder: URL) -> Bool {
        let pictures = lock.withLock { self.pictures }
        guard let json = try? Data(contentsOf: folder.appendingPathComponent("index.json")),
              let saved = try? JSONDecoder().decode(Saved.self, from: json), (4...Saved.last).contains(saved.version),
              saved.model == embedding.name, saved.dimension == embedding.dimension, saved.dimension > 0,
              saved.snippets.count == saved.passageFile.count, saved.stamps.count == saved.files.count,
              saved.passageFile.allSatisfy({ $0 >= 0 && $0 < saved.files.count }),
              // (Each file's passages lie together, in the order of the files.)
              zip(saved.passageFile, saved.passageFile.dropFirst()).allSatisfy({ $0 <= $1 }) else { return false }
        let dimension = saved.dimension
        let count = saved.passageFile.count
        // (An index kept before version 6 has its vectors in 32 bits a number.)
        let wide = saved.version != Saved.last
        func size(_ url: URL) -> Int? { ((try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? NSNumber)?.intValue }
        let vectors = Self.numberFile("vectors", set: saved.set, in: folder)
        // (What an earlier try at this left in the folder goes first: with no ledger there, only the three
        // files index.json names are the index's.)
        let earlier = Set(IndexLedger.kinds.map { Self.numberFile($0, set: saved.set, in: folder).lastPathComponent } + ["index.json"])
        for name in (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [] where !earlier.contains(name) && Self.isOfTheIndex(name) {
            try? FileManager.default.removeItem(at: folder.appendingPathComponent(name))
        }
        guard size(vectors) == count * dimension * (wide ? 4 : 2), var made = Self.newFiles(in: folder) else { return false }
        guard Self.copy(vectors, into: made[0], wide: wide), made[0].end == count * dimension * 2 else {
            Self.remove(made)
            return false
        }
        // (A file of numbers that could not be copied whole is begun anew, so that what is added later lies where it should.)
        func begunAnew(_ kind: Int) {
            Self.remove([made[kind]])
            made[kind] = Self.newFile(IndexLedger.kinds[kind], in: folder) ?? GrowingFile()
        }
        // Each file's rare words. An index kept before they were (or whose words do not add up) is taken
        // up as it is, found as before, and everything in it is read again by the next build.
        var wordStarts: [Int]?
        let words = Self.numberFile("words", set: saved.set, in: folder)
        if saved.version == Saved.last, let starts = saved.wordStarts, starts.count == saved.files.count + 1, starts.first == 0,
           zip(starts, starts.dropFirst()).allSatisfy({ $0 <= $1 }), size(words) == (starts.last ?? 0) * 8 {
            if Self.copy(words, into: made[3], wide: false), made[3].end == (starts.last ?? 0) * 8 { wordStarts = starts } else { begunAnew(3) }
        }
        // The pictures as the picture model read them, when they were read with the one in use now.
        var pictureRows = false
        let shown = Self.numberFile("pictures", set: saved.set, in: folder)
        if let pictures, saved.pictureModel == pictures.name, saved.pictureDimension == pictures.dimension, let which = saved.pictureFile,
           which.allSatisfy({ $0 >= 0 && $0 < saved.files.count }), zip(which, which.dropFirst()).allSatisfy({ $0 <= $1 }),
           size(shown) == which.count * pictures.dimension * 2 {
            if Self.copy(shown, into: made[2], wide: false), made[2].end == which.count * pictures.dimension * 2 { pictureRows = true } else { begunAnew(2) }
        }
        var taken: [String: Held] = [:]
        var starts = Data()
        var passage = 0
        var picture = 0
        let which = pictureRows ? saved.pictureFile ?? [] : []
        let owed = Set(saved.owed ?? [])
        for (index, path) in saved.files.enumerated() {
            let first = passage
            let startsFrom = starts.count
            while passage < count, saved.passageFile[passage] == index {
                let text = Array(saved.snippets[passage].utf8.prefix(60_000))
                starts.append(UInt8(text.count & 0xff))
                starts.append(UInt8(text.count >> 8))
                starts.append(contentsOf: text)
                passage += 1
            }
            let firstPicture = picture
            while picture < which.count, which[picture] == index { picture += 1 }
            guard passage > first, taken[path] == nil else { continue }
            var entry = Self.held(at: path, stamp: wordStarts == nil ? .unfinished : saved.stamps[index])
            entry.passages = first..<passage
            entry.starts = startsFrom..<starts.count
            entry.pictures = firstPicture..<picture
            if let wordStarts { entry.words = wordStarts[index]..<wordStarts[index + 1] }
            entry.owed = pictureRows && owed.contains(index)
            taken[path] = entry
        }
        guard made[1].append(starts) != nil else {
            Self.remove(made)
            return false
        }
        lock.lock()
        (vectorFile, startFile, shownFile, wordFile) = (made[0], made[1], made[2], made[3])
        held = taken
        recount()
        centreSum = embedding.needsCentring ? HalfRows.sum(of: vectorFile.view, rows: 0..<count, width: dimension) ?? [] : []
        settlePictures(keptWith: saved.pictureModel, dimension: saved.pictureDimension ?? 0, pages: saved.pages == true, rowsThere: pictureRows)
        state.seconds = saved.seconds
        state.model = embedding.name
        state.closeScore = embedding.closeScore
        state.revision += 1
        lock.unlock()
        keep(seconds: saved.seconds)
        return true
    }

    /// Copies a file of numbers to the end of one of the index's files, a stretch at a time; numbers in 32
    /// bits (`wide`) are brought to 16. False when it could not all be copied.
    private static func copy(_ url: URL, into file: GrowingFile, wide: Bool) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        while true {
            // (At the file's end there is nothing more; whoever calls checks that all of it came.)
            guard let stretch = try? handle.read(upToCount: 1 << 22), !stretch.isEmpty else { return true }
            if wide {
                guard stretch.count % 4 == 0 else { return false }
                let numbers = stretch.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
                guard file.append(HalfFloats.data(numbers)) != nil else { return false }
            } else {
                guard file.append(stretch) != nil else { return false }
            }
        }
    }
}

/// Search by meaning, as the app uses it. The real one reads the user's folders; tests put a stand-in in its
/// place.
public protocol SemanticSearching: AnyObject, Sendable {
    /// The folders whose documents are indexed.
    var folders: [URL] { get }
    /// What the index holds now (the one kept on disk is taken up the first time).
    func status() async -> SemanticIndexStatus
    /// Brings the index up to date with the folders: only what is new or has changed is read, unless
    /// `fresh` asks for everything to be read anew (the first time everything is read in any case).
    func build(fresh: Bool, onProgress: @escaping @Sendable (SemanticIndexStatus) -> Void) async -> SemanticIndexStatus
    func search(_ query: String, limit: Int) async -> [SemanticMatch]
    /// What the index holds each time it changes or is being changed, also by itself (a background
    /// update, a transcript made): a page that shows results listens, to show them anew.
    func changes() -> AsyncStream<SemanticIndexStatus>
    /// Keeps the index up to date by itself from now on.
    func startWatching()
    /// Reads these folders from now on: what is in them is indexed, what is only in the folders read before
    /// is taken out of the index.
    func setFolders(_ folders: [URL])
    /// Whether pictures and films are read by what they show: as chosen with `setPictures`, or, when
    /// nothing was chosen, when the picture model is here or the disk has room to spare for it (it is then
    /// fetched once the folders hold a picture or a film).
    var readsPictures: Bool { get }
    /// Reads pictures and films by what they show from now on (the picture model is fetched when it is not
    /// here), or no longer (the model is taken off the disk again).
    func setPictures(_ wanted: Bool)
    /// Whether sound files (songs, recordings) are transcribed by themselves, among the films and recordings
    /// opened or changed most recently. Off, they are found by their names and places only, until one is asked
    /// for with `transcribe`. Films are transcribed either way.
    var transcribesSound: Bool { get }
    func setTranscribesSound(_ wanted: Bool)
    /// Whether this search can transcribe at all (it has a transcriber).
    var canTranscribe: Bool { get }
    /// Transcribes these films and sound files soon, before any other and whatever `transcribesSound` and the
    /// most transcribed by themselves say: those in the folders read, with no transcript of them as they are
    /// now. Returns how many were taken.
    @discardableResult func transcribe(_ files: [URL]) -> Int
    /// A search is about to be asked for (someone is typing one): what answers it is made ready meanwhile,
    /// and kept ready. Returns at once.
    func prepareToSearch()
}

extension SemanticIndexStatus {
    /// Files still to be transcribed, of either kind.
    public var transcriptsWaiting: Int { videosWaiting + recordingsWaiting }
}

public extension SemanticSearching {
    /// A stand-in that never changes by itself.
    func changes() -> AsyncStream<SemanticIndexStatus> { AsyncStream { $0.finish() } }
    func startWatching() {}
    func setFolders(_ folders: [URL]) {}
    var readsPictures: Bool { false }
    func setPictures(_ wanted: Bool) {}
    var transcribesSound: Bool { true }
    func setTranscribesSound(_ wanted: Bool) {}
    var canTranscribe: Bool { false }
    @discardableResult func transcribe(_ files: [URL]) -> Int { 0 }
    func prepareToSearch() {}

    /// Whether a transcript of the file can be asked for here: a film or a sound file in the folders read.
    func canTranscribe(_ url: URL) -> Bool {
        canTranscribe && DocumentText.kind(of: url) == .media && LiveSemanticSearch.isInside(url, folders)
    }
}

/// The app's own: Apple's model, an index kept in `store`, everything on a queue of its own. Once
/// `startWatching` is called it keeps itself up to date: a few seconds after anything changes in its folders
/// it reads what is new or changed, and it transcribes films and sound recordings one at a time, so that
/// what is said in them is searched as well.
public final class LiveSemanticSearch: SemanticSearching, @unchecked Sendable {
    /// The folders read now (changed with `setFolders`).
    public var folders: [URL] { lock.withLock { chosenFolders } }
    private var chosenFolders: [URL]
    private let store: URL
    /// Where open models converted for Core ML are kept, one folder each; nil to use Apple's model only.
    private let models: URL?
    /// Fetches the search model into `models` when none is there (once per launch); nil never to fetch.
    private let download: (any SemanticModelFetching)?
    /// The model kept in a models folder, if one loads; and the model used when there is none.
    private let modelIn: @Sendable (URL) -> (any TextEmbedding)?
    private let fallback: @Sendable () -> (any TextEmbedding)?
    /// The picture model kept in a models folder, if there is one: pictures are then read by what they show.
    private let picturesIn: @Sendable (URL) -> (any PictureEmbedding)?
    /// Fetches the picture model into `models` when it is wanted and not there (once per launch); nil never
    /// to fetch.
    private let pictureDownload: (any SemanticModelFetching)?
    /// How much room is free on the disk that holds a folder, in bytes; nil when it cannot be told.
    private let freeRoom: @Sendable (URL) -> Int64?
    /// Whether pictures are read by what they show: yes or no as chosen, nil while nothing was chosen (then
    /// it goes by the room on the disk, `roomForPictures`). Guarded by `lock`, as the four below.
    private var picturesChosen: Bool?
    private var pictureFetch: Double?
    private var pictureFetchFailed = false
    /// When the last fetch ended without the model (the system's uptime), nil when none did; whether it
    /// may be tried again by itself (the connection failed or costs, not: what came was not the published
    /// file); whether it is only waiting for a connection that does not cost; how often the connection
    /// failed.
    private var pictureFetchEnded: TimeInterval?
    private var pictureFetchMayRepeat = false
    private var pictureFetchWaits = false
    private var pictureFetchFailures = 0
    /// How long after a fetch that failed the next is tried by itself: on a connection that costs (nothing
    /// was fetched, so asking again is free), and after the connection failed. After so many failures of
    /// the connection it is left until the app next starts.
    var pictureRetryOnCostly: TimeInterval = 60
    var pictureRetryAfterFailure: TimeInterval = 30 * 60
    static let mostPictureFetchFailures = 6
    /// The fetch of the picture model that is running, to give it up when pictures are chosen off.
    private var pictureFetching: Task<Void, Never>?
    /// True from the moment the box was ticked by hand until the fetch that answers it has started: that
    /// one fetch goes over any connection. Every other (when the program starts, when a fetch is tried
    /// again) stays off connections that cost, whatever was chosen on an earlier day.
    private var pictureAskedNow = false
    /// Tells when the connection changed (the Mac left a hotspot, Low Data Mode went off), while the
    /// picture model waits for one that does not cost; what it gives back ends the telling. Nil where
    /// nothing tells (tests): the fetch is then asked for again after `pictureRetryOnCostly`.
    private let connectionChanges: (@Sendable (@escaping @Sendable () -> Void) -> (@Sendable () -> Void))?
    private var connectionWatch: (@Sendable () -> Void)?
    /// Told when the Mac stops saving power or cools down: the pictures the model owes a reading get it.
    private var powerWatch: [NSObjectProtocol] = []
    /// How long after such a change the folders are looked at.
    var lookAfterPowerChange: TimeInterval = 5
    /// With at least this much room free on the disk (10 GB) the picture model is fetched without being
    /// asked for: it takes less than a tenth of that.
    public static let roomForPictures: Int64 = 10_000_000_000
    /// How far a fetch of the model is (nil when none runs), whether one was tried this launch, and
    /// whether it failed. Guarded by `lock`.
    private var downloadProgress: Double?
    private var downloadTried = false
    private var downloadFailed = false
    /// The fetch of a better make of the model that is in use (`fetchBetterMake`): whether one runs, whether
    /// one has brought it, and when the last ended without it (the system's uptime). Guarded by `lock`.
    private var betterMakeFetching = false
    private var betterMakeCame = false
    private var betterMakeEnded: TimeInterval?
    /// How long after a fetch of the better make that failed the next is tried.
    var betterMakeRetry: TimeInterval = 6 * 3600
    /// What is said in films and recordings, and who writes it out; nil for neither.
    private let transcripts: TranscriptStore?
    private let transcriber: (any MediaTranscribing)?
    /// Reading runs here, at the priority of work that nobody waits at the screen for: it took the
    /// processor's fast cores at the priority of something the user had just asked for, for as long as
    /// there was anything to read.
    private let queue = DispatchQueue(label: "com.jacknaimer.explorer.semantic", qos: .utility)
    /// Searches run here, beside a build rather than behind it, at the priority of something asked for.
    private let asking = DispatchQueue(label: "com.jacknaimer.explorer.semantic.search", qos: .userInitiated)
    /// Where the next update by itself waits for the folders to be quiet.
    private let timing = DispatchQueue(label: "com.jacknaimer.explorer.semantic.timing", qos: .utility)
    /// Guards what is below, which is read from any thread.
    private let lock = NSLock()
    /// How many builds that were asked for are on their way (the page asks for one each time it is shown,
    /// and shows how far it is): while there is one, the documents are read at the full pace; when the
    /// index brings itself up to date behind everything else, at the quiet one. Guarded by `lock`.
    private var askedFor = 0
    /// Made on the queue, the first time anything is asked.
    private var index: SemanticIndex?
    private var triedModel = false
    /// Who is told how far a build is, by the ask that brought them.
    private var listeners: [UUID: @Sendable (SemanticIndexStatus) -> Void] = [:]
    /// Who hears every change (`changes()`).
    private var observers: [UUID: AsyncStream<SemanticIndexStatus>.Continuation] = [:]
    /// When the last build ended, by the clock that stands still while the Mac sleeps, and whether it read
    /// everything anew.
    private var lastBuildEnded: TimeInterval = 0
    private var lastBuildWasFresh = false
    private var watcher: TreeWatcher?
    /// Whether the watcher's stream is running (it cannot start while none of the folders is there).
    private var watching = false
    /// The look taken every `checkInterval` whatever the stream said.
    private var check: DispatchSourceTimer?
    private var nextUpdate: DispatchWorkItem?
    private var updating = false
    private var updateAgain = false
    /// Whether sound files are transcribed by themselves (`transcribesSound`).
    private var soundChosen = true
    /// The files asked to be transcribed by hand (`transcribe`), in the order asked; taken off once done.
    private var transcribeAsked: [URL] = []
    private var waiting = (videos: 0, recordings: 0)
    /// How long the folders must be quiet before an update by itself (the system gathers events for two
    /// seconds before that).
    var quietTime: TimeInterval = 4
    /// The most films and recordings transcribed: those opened or changed most recently.
    var mostTranscribed = 200
    /// How often the folders are looked at whatever the system said about them: a change the stream did not
    /// report (events dropped, a folder that came back) is picked up within this, at the cost of a fraction
    /// of a second when nothing changed.
    var checkInterval: TimeInterval = 15 * 60

    /// `pictures`: whether pictures are read by what they show, as it was chosen (nil: nothing chosen, so it
    /// goes by the room on the disk); `pictureDownload` fetches the picture model when it is wanted and not
    /// in `models`.
    public convenience init(folders: [URL], store: URL, models: URL? = nil, download: (any SemanticModelFetching)? = nil,
                            transcriber: (any MediaTranscribing)? = AppleMediaTranscriber(),
                            pictures: Bool? = nil, pictureDownload: (any SemanticModelFetching)? = nil,
                            transcribesSound: Bool = true) {
        self.init(folders: folders, store: store, models: models, download: download,
                  modelIn: { CoreMLTextEmbedding.first(in: $0) }, fallback: { AppleTextEmbedding() }, transcriber: transcriber,
                  picturesIn: { CoreMLPictureEmbedding.first(in: $0) }, pictures: pictures, pictureDownload: pictureDownload,
                  connectionChanges: { LiveSemanticSearch.watchConnection($0) })
        soundChosen = transcribesSound
    }

    /// Calls `changed` each time the system says the Mac's connection changed, until what it returns is
    /// called.
    static func watchConnection(_ changed: @escaping @Sendable () -> Void) -> (@Sendable () -> Void) {
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { _ in changed() }
        monitor.start(queue: DispatchQueue.global(qos: .utility))
        return { monitor.cancel() }
    }

    /// The room free on the disk that holds a folder: what the system counts as free for things the user
    /// asked for (what it can clear away included), or, where it does not tell that (it answers 0 to a
    /// process outside a login session, and for some disks), what is plainly free.
    static func freeRoom(at folder: URL) -> Int64? {
        var place = folder
        // (The folder may not be made yet: the nearest one above it that is there.)
        while !FileManager.default.fileExists(atPath: place.path), place.path != "/" { place = place.deletingLastPathComponent() }
        let values = try? place.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey])
        if let room = values?.volumeAvailableCapacityForImportantUsage, room > 0 { return room }
        return values?.volumeAvailableCapacity.map(Int64.init)
    }

    /// For tests: stand-ins for the models a folder holds and for Apple's model.
    init(folders: [URL], store: URL, models: URL?, download: (any SemanticModelFetching)?,
         modelIn: @escaping @Sendable (URL) -> (any TextEmbedding)?, fallback: @escaping @Sendable () -> (any TextEmbedding)?,
         transcriber: (any MediaTranscribing)?, picturesIn: @escaping @Sendable (URL) -> (any PictureEmbedding)? = { _ in nil },
         pictures: Bool? = nil, pictureDownload: (any SemanticModelFetching)? = nil,
         freeRoom: @escaping @Sendable (URL) -> Int64? = { LiveSemanticSearch.freeRoom(at: $0) },
         connectionChanges: (@Sendable (@escaping @Sendable () -> Void) -> (@Sendable () -> Void))? = nil) {
        chosenFolders = folders
        self.store = store
        self.models = models
        self.download = download
        self.modelIn = modelIn
        self.fallback = fallback
        self.picturesIn = picturesIn
        self.pictureDownload = pictureDownload
        self.freeRoom = freeRoom
        self.connectionChanges = connectionChanges
        picturesChosen = pictures
        self.transcriber = transcriber
        transcripts = transcriber == nil ? nil : TranscriptStore(file: store.appendingPathComponent("transcripts.json"))
    }

    /// For tests: how many asks are waiting on a build or running one.
    var listenerCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return listeners.count
    }

    /// For tests: the same service over an index that is given (with a stand-in for the model), and with
    /// the transcripts that index reads and a stand-in for the transcriber.
    init(folders: [URL], index: SemanticIndex, transcripts: TranscriptStore? = nil, transcriber: (any MediaTranscribing)? = nil) {
        chosenFolders = folders
        store = folders.first ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        models = nil
        download = nil
        modelIn = { _ in nil }
        fallback = { nil }
        picturesIn = { _ in nil }
        pictureDownload = nil
        freeRoom = { _ in nil }
        connectionChanges = nil
        self.transcripts = transcripts
        self.transcriber = transcriber
        self.index = index
        triedModel = true
    }

    /// The index, with what is kept on disk taken up. Nil while the search model is being fetched, and when
    /// Apple's model is not on this Mac either. (On the queue.)
    private func ready() -> SemanticIndex? {
        lock.lock()
        let known = index
        let tried = triedModel
        let fetching = downloadProgress != nil
        let fetchedOnce = downloadTried
        lock.unlock()
        if let known { return known }
        guard !tried, !fetching else { return nil }
        // The model trained for search when its files are here; fetched (once a launch) when they are not;
        // Apple's general one when it could not be.
        if let models, let model = modelIn(models) {
            fetchBetterMake(than: model)
            return adopt(model)
        }
        if let models, let download, !fetchedOnce {
            fetch(download, into: models)
            return nil
        }
        guard let general = fallback() else {
            lock.withLock { triedModel = true }
            return nil
        }
        return adopt(general)
    }

    /// The search model on this Mac is one Explorer fetched in an earlier make (the one that is read on the
    /// processor), and what it fetches now is the same model in a make it reads better (on the neural
    /// engine): that one is fetched behind everything else, off connections that cost, and takes the
    /// other's place in the models folder once it is whole and checked. The index is then taken up with it
    /// as it is, between builds: the two makes give the same vectors, so nothing is read again. A fetch
    /// the connection failed is tried again after `betterMakeRetry`, and when Explorer next starts. When
    /// what came was not a model this Mac loads (or not the published file), it is not fetched again: a
    /// hidden file in the models folder, named after that zip, says so from then on (`betterMakeRefusal`).
    private func fetchBetterMake(than model: any TextEmbedding) {
        guard let models, let download, download.betters(model) else { return }
        let refusal = betterMakeRefusal(in: models)
        if let refusal, FileManager.default.fileExists(atPath: refusal.path) { return }
        let now = ProcessInfo.processInfo.systemUptime
        let due = lock.withLock { () -> Bool in
            if betterMakeFetching || betterMakeCame { return false }
            if let ended = betterMakeEnded, now - ended < betterMakeRetry { return false }
            betterMakeFetching = true
            return true
        }
        guard due else { return }
        let fetch = download.sparing
        Task.detached(priority: .utility) { [self] in
            var came = false, refused = false
            do {
                try await fetch.install(into: models) { _ in }
                came = true
            } catch {
                if let failure = error as? SemanticModelDownload.Failure, failure == .checksum || failure == .unpack { refused = true }
            }
            if refused, let refusal { try? Data().write(to: refusal) }
            lock.withLock {
                betterMakeFetching = false
                // (Neither is tried again while Explorer runs: the one that came, and the one refused.)
                betterMakeCame = came || refused
                betterMakeEnded = came || refused ? nil : ProcessInfo.processInfo.systemUptime
            }
            guard came else { return }
            queue.async { [self] in
                lock.withLock {
                    index = nil
                    triedModel = false
                }
                scheduleUpdate(after: 1)
            }
        }
    }

    /// Where it is noted that the better make, as this Explorer fetches it, was not a model this Mac loads:
    /// a hidden file in the models folder named after the zip (so a later Explorer's other zip is tried).
    /// Nil for a fetch that is not Explorer's own.
    private func betterMakeRefusal(in models: URL) -> URL? {
        guard let download = download as? SemanticModelDownload else { return nil }
        return models.appendingPathComponent(".refused-" + download.name + "-" + download.sha256.lowercased().prefix(12))
    }

    private func adopt(_ embedding: any TextEmbedding) -> SemanticIndex {
        // (What a fetch that was cut off left behind in the models folder goes.)
        if let models { SemanticModelDownload.removeLeftovers(in: models) }
        // The picture model that is here is used unless pictures were chosen not to be read that way.
        let here = lock.withLock({ picturesChosen }) == false ? nil : models.flatMap(picturesIn)
        let made = SemanticIndex(embedding: embedding, folder: store, transcripts: transcripts, pictures: here)
        made.pace = { [weak self] in self?.pace() ?? SemanticIndex.paceNow }
        made.load()
        lock.withLock {
            index = made
            triedModel = true
        }
        settlePictures(for: made, here: here)
        return made
    }

    /// How hard the documents may be read now: as the Mac allows (`SemanticIndex.paceNow`), and with every
    /// worker only while someone waits for a build they asked for.
    private func pace() -> SemanticIndex.Pace {
        let allowed = SemanticIndex.paceNow
        guard allowed == .full else { return allowed }
        return lock.withLock { askedFor > 0 } ? .full : .quiet
    }

    // MARK: Pictures by what they show

    public var readsPictures: Bool {
        lock.lock()
        let chosen = picturesChosen
        let inUse = index?.pictureModel != nil || pictureFetch != nil
        lock.unlock()
        if let chosen { return chosen }
        if inUse { return true }
        guard let models else { return false }
        if Self.holdsPictureModel(models) { return true }
        return pictureDownload != nil && (freeRoom(models) ?? 0) >= Self.roomForPictures
    }

    public func setPictures(_ wanted: Bool) {
        let (running, watch) = lock.withLock { () -> (Task<Void, Never>?, (@Sendable () -> Void)?) in
            picturesChosen = wanted
            // Asked for by hand: a fetch that failed earlier is tried again, now and over any connection.
            pictureAskedNow = wanted
            pictureFetchEnded = nil
            pictureFetchMayRepeat = false
            pictureFetchWaits = false
            pictureFetchFailures = 0
            pictureFetchFailed = false
            defer { connectionWatch = nil }
            return (wanted ? nil : pictureFetching, connectionWatch)
        }
        // No longer wanted: a fetch on its way is given up.
        running?.cancel()
        watch?()
        queue.async { [self] in
            guard let index = lock.withLock({ index }) else { return }
            settlePictures(for: index)
            tell(told(index.status))
            scheduleUpdate(after: 1)
        }
    }

    /// Brings the picture model in line with what is wanted (on the queue, between builds). Chosen off:
    /// none is used, and the one on the disk is taken off it. Otherwise the one on the disk is used. When
    /// there is none it is fetched: when it was chosen, or, with nothing chosen, when the disk has room to
    /// spare and the index holds a picture or a film to read with it. A model that has just been fetched
    /// is put to use once its part that reads a question is ready (`prepare`). Only the fetch that answers the box
    /// being ticked goes over any connection; every other stays off connections that cost
    /// (`SemanticModelFetching.sparing`). A fetch that the connection failed is tried again by itself after
    /// a while, and one refused on a costly connection when the connection changes.
    /// `here`: the model already found in the models folder, when the caller looked.
    private func settlePictures(for index: SemanticIndex, here: (any PictureEmbedding)? = nil) {
        guard let models else { return }
        lock.lock()
        let chosen = picturesChosen
        let fetching = pictureFetch != nil
        // (The tick is answered here and now, by a fetch or by the model being found: it does not stand
        // for a fetch that starts on some later day.)
        let askedNow = pictureAskedNow
        pictureAskedNow = false
        // A fetch that ended without the model is tried again by itself after a while, when it was the
        // connection that failed or cost.
        var tried = false
        if let ended = pictureFetchEnded {
            let wait = pictureFetchWaits ? pictureRetryOnCostly : pictureRetryAfterFailure
            tried = !pictureFetchMayRepeat || pictureFetchFailures >= Self.mostPictureFetchFailures
                || ProcessInfo.processInfo.systemUptime - ended < wait
        }
        lock.unlock()
        if chosen == false {
            index.use(pictures: nil)
            Self.removePictureModels(in: models)
            // (And what a fetch that did not end kept of it.)
            pictureDownload?.forget(in: models)
            return
        }
        guard index.pictureModel == nil else { return }
        // (While a fetch is on its way, the model it has put in place is taken up by that fetch, once the
        // part that reads a question is ready: not by a look that happens by in the meantime.)
        if here == nil, fetching { return }
        if let model = here ?? picturesIn(models) {
            index.use(pictures: model)
            endWatchingTheConnection()
            // (One that came in by another way than this fetch, another copy of the program's say: the
            // pictures are read with it now, not at the next look.)
            if here == nil { scheduleUpdate(after: 1) }
            return
        }
        guard let pictureDownload, !fetching, !tried else { return }
        guard chosen == true || ((freeRoom(models) ?? 0) >= Self.roomForPictures && index.holdsPicturesOrFilms) else { return }
        lock.withLock { pictureFetch = 0 }
        let fetch = askedNow ? pictureDownload : pictureDownload.sparing
        let picturesIn = self.picturesIn
        let task = Task.detached(priority: .utility) { [self] in
            var failure: (any Error)?
            var arrived: (any PictureEmbedding)?
            do {
                try await fetch.install(into: models) { [weak self] fraction in self?.fetchedPictures(fraction) }
                // (What is in place must be a model that can be read: a folder that is not would be fetched
                // for again and again.)
                arrived = picturesIn(models)
                if arrived == nil { failure = SemanticModelDownload.Failure.unpack }
            } catch {
                failure = error
            }
            // The part that reads a question is made ready before the model is put to use. The first time
            // ever the system takes some ten seconds over that, and several times as long while the parts
            // that read pictures are made ready beside it (measured: 40 s): a search made in that time
            // waited for it. Until it is ready the searches go on without the model, as before it came.
            if let model = arrived, !Task.isCancelled {
                await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
                    DispatchQueue.global(qos: .utility).async {
                        model.prepare()
                        done.resume()
                    }
                }
            }
            let ready = arrived
            let fetched = failure == nil
            // Given up because it was chosen off meanwhile: that is no failure, and no try either.
            let givenUp = !fetched && Task.isCancelled
            let why = failure as? SemanticModelDownload.Failure
            let again: TimeInterval? = lock.withLock {
                pictureFetch = nil
                pictureFetching = nil
                pictureFetchEnded = fetched || givenUp ? nil : ProcessInfo.processInfo.systemUptime
                // On a connection that costs nothing was fetched: that is waiting, not failing.
                pictureFetchWaits = !fetched && !givenUp && why == .costly
                pictureFetchFailed = !fetched && !givenUp && why != .costly
                if case .download = why {
                    pictureFetchMayRepeat = true
                    pictureFetchFailures += 1
                } else {
                    pictureFetchMayRepeat = why == .costly
                }
                guard pictureFetchMayRepeat, pictureFetchFailures < Self.mostPictureFetchFailures else { return nil }
                return pictureFetchWaits ? pictureRetryOnCostly : pictureRetryAfterFailure
            }
            await onQueue { [self] in
                // (Chosen off while the model was on its way: it goes again. Given up and asked for again
                // before the fetch had stopped: it is fetched anew.)
                if fetched || givenUp { settlePictures(for: index, here: ready) }
                tell(told(index.status))
            }
            if let again { settlePicturesAgain(after: again, waitingForTheConnection: why == .costly) }
            guard fetched else { return }
            scheduleUpdate(after: 1)
        }
        lock.withLock { if pictureFetch != nil { pictureFetching = task } }
    }

    /// Asks for the picture model again by itself: after the wait that follows a fetch the connection
    /// failed; and, for one refused on a costly connection, as soon as the system says the connection
    /// changed (where nothing tells that, after its own wait).
    private func settlePicturesAgain(after wait: TimeInterval, waitingForTheConnection: Bool) {
        let settle: @Sendable () -> Void = { [weak self] in
            guard let self else { return }
            self.queue.async { [weak self] in
                guard let self, let index = self.lock.withLock({ self.index }) else { return }
                self.settlePictures(for: index)
                self.tell(self.told(index.status))
            }
        }
        guard waitingForTheConnection, let connectionChanges else {
            timing.asyncAfter(deadline: .now() + wait + 0.05) { settle() }
            return
        }
        let watching = lock.withLock { connectionWatch != nil }
        guard !watching else { return }
        let end = connectionChanges { [weak self] in
            guard let self else { return }
            // (A change is reason to ask at once, whatever the wait since the last refusal.)
            let waits = self.lock.withLock { () -> Bool in
                if self.pictureFetchWaits { self.pictureFetchEnded = 0 }
                return self.pictureFetchWaits
            }
            if waits { settle() }
        }
        let late = lock.withLock { () -> Bool in
            guard connectionWatch == nil else { return true }
            connectionWatch = end
            return false
        }
        if late { end() }
    }

    /// The connection no longer needs watching: the model is here, or no longer wanted.
    private func endWatchingTheConnection() {
        let watch = lock.withLock { () -> (@Sendable () -> Void)? in
            defer { connectionWatch = nil }
            return connectionWatch
        }
        watch?()
    }

    /// Notes how far the picture model's fetch is, telling listeners at each whole percent.
    private func fetchedPictures(_ fraction: Double) {
        let changed: Bool = lock.withLock {
            guard let before = pictureFetch else { return false }
            pictureFetch = fraction
            return Int(fraction * 100) != Int(before * 100)
        }
        if changed, let index = lock.withLock({ index }) { tell(told(index.status)) }
    }

    /// The folders in a models folder that hold a picture model: the ones with its description
    /// (`picture.json`).
    private static func pictureModelFolders(in models: URL) -> [URL] {
        ((try? FileManager.default.contentsOfDirectory(at: models, includingPropertiesForKeys: nil)) ?? [])
            .filter { FileManager.default.fileExists(atPath: $0.appendingPathComponent("picture.json").path) }
    }

    /// Whether a models folder holds a picture model (told without loading it).
    static func holdsPictureModel(_ models: URL) -> Bool { !pictureModelFolders(in: models).isEmpty }

    /// Takes the picture models off the disk.
    static func removePictureModels(in models: URL) {
        for folder in pictureModelFolders(in: models) { try? FileManager.default.removeItem(at: folder) }
    }

    /// What is said while there is no index: how far the model's fetch is, or that there is no model.
    private func notReady() -> SemanticIndexStatus {
        var none = SemanticIndexStatus()
        if let fraction = lock.withLock({ downloadProgress }) {
            none.modelDownload = fraction
        } else {
            none.modelAvailable = false
        }
        return told(none)
    }

    /// Fetches the search model, telling everyone who listens how far it is, then makes the index with it
    /// (or with Apple's model when it could not be fetched).
    private func fetch(_ download: any SemanticModelFetching, into models: URL) {
        lock.withLock {
            downloadProgress = 0
            downloadTried = true
        }
        tell(notReady())
        Task.detached { [self] in
            var failed = false
            do {
                try await download.install(into: models) { [weak self] fraction in self?.fetched(fraction) }
            } catch {
                failed = true
            }
            lock.withLock {
                downloadProgress = nil
                downloadFailed = failed
            }
            _ = await build(fresh: false) { _ in }
        }
    }

    /// Notes how far the fetch is, telling listeners at each whole percent.
    private func fetched(_ fraction: Double) {
        let changed: Bool = lock.withLock {
            guard let before = downloadProgress else { return false }
            downloadProgress = fraction
            return Int(fraction * 100) != Int(before * 100)
        }
        if changed { tell(notReady()) }
    }

    private func onQueue<Result: Sendable>(_ work: @escaping @Sendable () -> Result) async -> Result {
        await withCheckedContinuation { continuation in
            queue.async { continuation.resume(returning: work()) }
        }
    }

    /// The index's own state with what the service adds: the films and recordings still to be transcribed.
    private func told(_ status: SemanticIndexStatus) -> SemanticIndexStatus {
        var told = status
        lock.lock()
        (told.videosWaiting, told.recordingsWaiting) = waiting
        told.modelDownloadFailed = downloadFailed
        told.pictureModelDownload = pictureFetch
        told.pictureModelDownloadFailed = pictureFetchFailed
        told.pictureModelWaits = pictureFetchWaits
        lock.unlock()
        return told
    }

    /// Tells everyone who listens (`changes()`).
    private func tell(_ status: SemanticIndexStatus) {
        lock.lock()
        let hearing = Array(observers.values)
        lock.unlock()
        for observer in hearing { observer.yield(status) }
    }

    /// What the index holds, at once: while a build runs this says so and how far it is.
    /// (The part of the picture model that reads a question is let go when no one has asked for a while, and
    /// takes a few seconds to load again: it loads while the question is typed.)
    public func prepareToSearch() {
        guard let known = lock.withLock({ index }) else { return }
        asking.async { known.prepareToSearch() }
    }

    public func status() async -> SemanticIndexStatus {
        let known = lock.withLock { index }
        // Whoever asks what the index holds is about to search it (the page asks when it is shown).
        if let known { asking.async { known.prepareToSearch() } }
        if let known { return told(known.status) }
        return await onQueue { [self] in
            guard let index = ready() else { return notReady() }
            return told(index.status)
        }
    }

    /// Makes the index anew, or joins the build that is running: whoever asks while one runs hears how far
    /// it is and gets its result, and no second build follows it. (Two copies of the page each started one,
    /// one after the other.) Reading everything anew (`fresh`) also tries again the films and
    /// recordings whose transcript could not be made. (The app reads anew only when the kept index does not
    /// fit; there is no button for it.)
    public func build(fresh: Bool, onProgress: @escaping @Sendable (SemanticIndexStatus) -> Void) async -> SemanticIndexStatus {
        if fresh, let transcripts {
            transcripts.forgetFailures()
        }
        lock.withLock { askedFor += 1 }
        let done = await read(fresh: fresh, onProgress: onProgress)
        lock.withLock { askedFor -= 1 }
        if fresh, transcriber != nil { scheduleUpdate(after: 1) }
        return done
    }

    private func read(fresh: Bool, onProgress: @escaping @Sendable (SemanticIndexStatus) -> Void) async -> SemanticIndexStatus {
        let folders = self.folders
        let asked = ProcessInfo.processInfo.systemUptime
        let key = UUID()
        lock.withLock { listeners[key] = onProgress }
        let done = await onQueue { [self] in
            defer {
                lock.lock()
                listeners[key] = nil
                lock.unlock()
            }
            guard let index = ready() else { return notReady() }
            // A build that ended after this was asked for is the one that was waited for, unless this asks
            // for everything to be read anew and that one only read what had changed (found in review,
            // 2026-11-27).
            lock.lock()
            let ended = lastBuildEnded
            let endedFresh = lastBuildWasFresh
            lock.unlock()
            if ended > asked, endedFresh || !fresh { return told(index.status) }
            let done = index.build(roots: folders, fresh: fresh) { [self] progress in
                let progress = told(progress)
                lock.lock()
                let hearing = Array(listeners.values)
                lock.unlock()
                for listener in hearing { listener(progress) }
                tell(progress)
            }
            lock.lock()
            lastBuildEnded = ProcessInfo.processInfo.systemUptime
            lastBuildWasFresh = fresh
            lock.unlock()
            // What a build did goes to the log, in numbers alone, when it read anything (or would not read),
            // and when going through the folders took long. (As notices: the system keeps those on the disk,
            // so that they are still there after a restart, which is when they are wanted.)
            let walk = index.lastWalk
            if walk.seconds >= 5 {
                Log.search.notice("semantic: went through \(walk.looked, privacy: .public) files and folders in \(Int(walk.seconds), privacy: .public) s, \(walk.documents, privacy: .public) documents")
            }
            let megabytes = Int((SemanticIndex.held ?? 0) >> 20)
            if SemanticIndex.holdsTooMuch {
                Log.search.error("semantic: not reading, \(megabytes, privacy: .public) MB held")
            } else if done.filesRead > 0 {
                Log.search.notice("semantic: read \(done.filesRead, privacy: .public) of \(done.filesFound, privacy: .public), now \(done.files, privacy: .public) files, \(done.passages, privacy: .public) passages, \(done.pictures, privacy: .public) pictures, \(megabytes, privacy: .public) MB held")
            }
            // (The folders may hold pictures now that nothing was fetched for before.)
            settlePictures(for: index)
            return told(done)
        }
        tell(done)
        return done
    }

    /// Searches what the index holds now. It does not wait for a build that is running: until the build
    /// is done the index it replaces answers.
    public func search(_ query: String, limit: Int) async -> [SemanticMatch] {
        let known = lock.withLock { index }
        guard let known else { return await onQueue { [self] in ready()?.search(query, limit: limit) ?? [] } }
        return await withCheckedContinuation { continuation in
            asking.async { continuation.resume(returning: known.search(query, limit: limit)) }
        }
    }

    // MARK: Keeping itself up to date

    public func changes() -> AsyncStream<SemanticIndexStatus> {
        let (stream, continuation) = AsyncStream.makeStream(of: SemanticIndexStatus.self, bufferingPolicy: .bufferingNewest(1))
        let key = UUID()
        lock.withLock { observers[key] = continuation }
        continuation.onTermination = { [weak self] _ in
            guard let self else { return }
            self.lock.withLock { self.observers[key] = nil }
        }
        return stream
    }

    /// Watches the folders from now on, looks at them `firstLookAfter` seconds from now (what changed while
    /// Explorer was not running) and every `checkInterval` after that, and tries again the films and
    /// recordings whose transcript could not be made the last time Explorer ran.
    public func startWatching() {
        startWatching(firstLookAfter: 15)
    }

    func startWatching(firstLookAfter delay: TimeInterval) {
        let folders = self.folders
        lock.lock()
        guard watcher == nil else {
            lock.unlock()
            return
        }
        let made = TreeWatcher(folders: folders) { [weak self] paths in
            guard let self, paths.contains(where: { TreeWatcher.matters($0, under: folders) }) else { return }
            self.scheduleLook(after: self.quietTime)
        }
        watcher = made
        let timer = DispatchSource.makeTimerSource(queue: timing)
        // (Leeway lets the system fold the look in with other work; a tenth of the interval, at most 30 s.)
        timer.schedule(deadline: .now() + checkInterval, repeating: checkInterval,
                       leeway: .milliseconds(Int(min(30, checkInterval / 10) * 1000)))
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            self.keepWatching()
            // At once, not after a quiet time: this is no change being written. (One update at a time; one
            // asked for while another runs follows it.) Not while the folders rest after a look that took
            // long (`restBeforeLook`): the next time round, then.
            guard self.restBeforeLook() <= 0 else { return }
            Task.detached(priority: .utility) { await self.update() }
        }
        check = timer
        // When the Mac stops saving power or cools down, the pictures and films that waited for the picture
        // model are read by it (the look finds them owed).
        let look: @Sendable (Notification) -> Void = { [weak self] _ in
            guard let self else { return }
            self.scheduleLook(after: self.lookAfterPowerChange)
        }
        powerWatch = [Notification.Name.NSProcessInfoPowerStateDidChange, ProcessInfo.thermalStateDidChangeNotification].map {
            NotificationCenter.default.addObserver(forName: $0, object: nil, queue: nil, using: look)
        }
        lock.unlock()
        transcripts?.forgetFailures()
        keepWatching()
        timer.resume()
        scheduleUpdate(after: delay)
    }

    /// Starts the watcher's stream when it is not running (it could not start while none of the folders was
    /// there, at login say).
    private func keepWatching() {
        let (running, started) = lock.withLock { (watcher, watching) }
        guard let running, !started, running.start() else { return }
        lock.withLock { watching = true }
    }

    /// Reads these folders from now on. While it keeps itself up to date it watches them instead of the
    /// others; either way the index is brought up to date with them a moment later.
    // MARK: Transcripts by choice

    public var transcribesSound: Bool { lock.withLock { soundChosen } }

    public func setTranscribesSound(_ wanted: Bool) {
        let changed = lock.withLock { () -> Bool in
            defer { soundChosen = wanted }
            return soundChosen != wanted
        }
        // Switched on: the recordings waiting are transcribed at the next update. (Switched off, a transcript
        // already made is kept: what it found it still finds.)
        if changed && wanted { scheduleUpdate(after: 1) }
    }

    public var canTranscribe: Bool { transcriber != nil && transcripts != nil }

    @discardableResult
    public func transcribe(_ files: [URL]) -> Int {
        guard canTranscribe, let transcripts else { return 0 }
        let folders = self.folders
        let wanted = files.filter { url in
            DocumentText.kind(of: url) == .media && Self.isInside(url, folders) && !DocumentText.isElsewhere(url)
                && FileManager.default.fileExists(atPath: url.path) && transcripts.text(for: url) == nil
        }
        guard !wanted.isEmpty else { return 0 }
        lock.withLock {
            let known = Set(transcribeAsked.map(\.path))
            transcribeAsked += wanted.filter { !known.contains($0.path) }
        }
        scheduleUpdate(after: 0.5)
        return wanted.count
    }

    /// True for a sound file (a song, a recording): what `transcribesSound` is about.
    public static func isSound(_ url: URL) -> Bool { DocumentText.soundEndings.contains(url.pathExtension.lowercased()) }

    /// True for a file in one of these folders, at any depth.
    public static func isInside(_ url: URL, _ folders: [URL]) -> Bool {
        let path = url.standardizedFileURL.path
        return folders.contains { path.hasPrefix($0.standardizedFileURL.path + "/") }
    }

    public func setFolders(_ folders: [URL]) {
        let watched = lock.withLock { () -> Bool? in
            guard chosenFolders != folders else { return nil }
            chosenFolders = folders
            return watcher != nil
        }
        guard let watched else { return }
        if watched {
            stopWatching()
            startWatching(firstLookAfter: 1)
        } else {
            scheduleUpdate(after: 1)
        }
    }

    /// Stops watching (tests; the app watches for as long as it runs).
    func stopWatching() {
        lock.lock()
        let running = watcher
        watcher = nil
        watching = false
        nextUpdate?.cancel()
        nextUpdate = nil
        check?.cancel()
        check = nil
        let watches = powerWatch
        powerWatch = []
        lock.unlock()
        watches.forEach { NotificationCenter.default.removeObserver($0) }
        running?.stop()
    }

    /// How long a look by itself should still wait. Going through the folders is work too, and where they
    /// hold millions of files it takes minutes: a look is not taken sooner after the last one than
    /// `restPerWalk` times as long as going through them took then, however often something in them
    /// changes. Where it took under a second (`restFromWalksOf`) there is no rest at all. A build someone
    /// asked for is never held back.
    var restPerWalk: Double = 20
    var restFromWalksOf: TimeInterval = 1
    private func restBeforeLook() -> TimeInterval {
        let (ended, known) = lock.withLock { (lastBuildEnded, index) }
        guard let known, ended > 0 else { return 0 }
        let took = known.lastWalk.seconds
        guard took >= restFromWalksOf else { return 0 }
        return ended + restPerWalk * took - ProcessInfo.processInfo.systemUptime
    }

    /// A look by itself because something changed in the folders or about the Mac: `seconds` from now, and
    /// not before the rest after the last look is over (`restBeforeLook`).
    func scheduleLook(after seconds: TimeInterval) {
        scheduleUpdate(after: max(seconds, restBeforeLook()))
    }

    /// An update by itself `seconds` from now, unless another change comes first (then from that one).
    func scheduleUpdate(after seconds: TimeInterval) {
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            Task.detached(priority: .utility) { await self.update() }
        }
        lock.lock()
        nextUpdate?.cancel()
        nextUpdate = work
        lock.unlock()
        timing.asyncAfter(deadline: .now() + seconds, execute: work)
    }

    /// Brings everything up to date by itself: what is new or changed is read (films and recordings by
    /// their names until they are transcribed), then the films and recordings not yet transcribed are,
    /// one at a time, and read again with what is said in them. One update at a time: one asked for while
    /// another runs follows it.
    func update() async {
        let joined = lock.withLock { () -> Bool in
            if updating {
                updateAgain = true
                return true
            }
            updating = true
            return false
        }
        if joined { return }
        if let model = lock.withLock({ index })?.textModel { fetchBetterMake(than: model) }
        while true {
            _ = await read(fresh: false) { _ in }
            if await transcribeWaiting() > 0 {
                _ = await read(fresh: false) { _ in }
            }
            let again = lock.withLock { () -> Bool in
                let again = updateAgain
                updateAgain = false
                if !again { updating = false }
                return again
            }
            if !again { return }
            // One asked for while this ran follows it: at once where going through the folders takes no
            // time, after the rest where it takes long (in folders that large something always changes
            // while a look runs, and the looks would follow each other without end).
            let rest = restBeforeLook()
            if rest > 0 {
                lock.withLock { updating = false }
                scheduleUpdate(after: rest)
                return
            }
        }
    }

    /// Transcribes the films and recordings in the folders that have no transcript yet (or have changed
    /// since), saying how many are left as it goes. Returns how many it made.
    private func transcribeWaiting() async -> Int {
        guard let transcriber, let transcripts else { return 0 }
        let folders = self.folders
        let limit = mostTranscribed
        let (index, sound, asked) = lock.withLock { (self.index, soundChosen, transcribeAsked) }
        // What was asked for by hand comes first, whatever the switch and the limit say; what is no longer
        // there, no longer in the folders, or transcribed meanwhile is let go.
        let askedFiles = asked.filter { FileManager.default.fileExists(atPath: $0.path) && Self.isInside($0, folders) && transcripts.text(for: $0) == nil }
        lock.withLock { transcribeAsked.removeAll { url in !askedFiles.contains(url) } }
        let byThemselves = await Task.detached(priority: .utility) { () -> [URL] in
            transcripts.forgetMissing()
            // (As the index orders them: by Spotlight's last answer when it gives none in time.)
            let opened = index?.openedDates(under: folders) ?? DocumentText.lastOpenedDates(under: folders)
            // Only the films and recordings opened or changed most recently are transcribed, newest first: a
            // library of thousands would keep the Mac busy for days. The others are found by their names.
            // (No more is kept on the way through the folders than twice what is transcribed.)
            var media: [(url: URL, stamp: SemanticIndex.Stamp)] = []
            DocumentText.walk(folders) { document in
                guard document.kind == .media, !document.isElsewhere else { return true }
                // Sound files switched off: found by their names only, and not counted among the most recent.
                guard sound || !Self.isSound(document.url) else { return true }
                media.append((document.url, document.stamp))
                if media.count >= 2 * max(limit, 1_000) { media = Array(DocumentText.newestFirst(media, opened: opened).prefix(max(limit, 1_000))) }
                return true
            }
            let recent = DocumentText.newestFirst(media, opened: opened)
            return recent.prefix(limit).map(\.url).filter { transcripts.text(for: $0) == nil }
        }.value
        let askedPaths = Set(askedFiles.map(\.path))
        let waitingFiles = askedFiles + byThemselves.filter { !askedPaths.contains($0.path) }
        guard !waitingFiles.isEmpty else { return 0 }
        func count(_ files: [URL]) -> (videos: Int, recordings: Int) {
            let videos = files.filter { DocumentText.movieEndings.contains($0.pathExtension.lowercased()) }.count
            return (videos, files.count - videos)
        }
        var left = waitingFiles
        var made = 0
        while !left.isEmpty {
            let counted = count(left)
            lock.withLock { waiting = (counted.videos, counted.recordings) }
            if let index = lock.withLock({ index }) { tell(told(index.status)) }
            // (Not while Explorer holds too much memory: see `SemanticIndex.mostHeld`.)
            if SemanticIndex.holdsTooMuch { break }
            let url = left.removeFirst()
            let said = await transcriber.transcript(of: url)
            transcripts.save(said ?? "", for: url, failed: said == nil)
            lock.withLock { transcribeAsked.removeAll { $0.path == url.path } }
            made += 1
        }
        lock.withLock { waiting = (0, 0) }
        return made
    }
}
