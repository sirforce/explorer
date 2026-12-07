import AVFoundation
import CoreVideo
import Foundation
import Speech
import Testing
@testable import ExplorerSystem

/// What is said in films and recordings, and an index that keeps itself up to date: brought up to date in
/// the background, not only when the Semantic Search page is opened, with what is said in films
/// transcribed in the background so that it can be searched too.
/// Everything happens in scratch folders; nothing of the user's is read, and nothing plays a sound (`say`
/// writes its speech to a file).
@Suite struct MediaTranscriptTests {
    /// A stand-in model: a text's vector counts a few known words, on top of something every text has.
    private struct WordCounts: TextEmbedding {
        static let words = ["kite", "meadow", "sunday", "flies", "puzzle", "harbour", "soup", "pumpkin"]
        var name: String { "word-counts" }
        var dimension: Int { Self.words.count }
        var needsCentring: Bool { true }
        var closeScore: Float? { 0.5 }
        var passageBudget: Int { 60 }
        func cost(of text: String) -> Int { text.split(whereSeparator: { $0.isWhitespace }).count }
        func vector(for text: String, isQuery: Bool) -> [Float]? {
            let found = text.lowercased().split(whereSeparator: { !$0.isLetter }).map(String.init)
            guard !found.isEmpty else { return nil }
            return Self.words.map { word in 5 + Float(found.filter { $0 == word }.count) }
        }
    }

    /// Writes out, for each file, the words "said" in it: what a table gives, or nothing to transcribe.
    private final class StandInTranscriber: MediaTranscribing, @unchecked Sendable {
        private let lock = NSLock()
        private var said: [String: String?]
        private(set) var asked: [String] = []

        init(_ said: [String: String?]) { self.said = said }

        func transcript(of url: URL) async -> String? {
            lock.withLock {
                asked.append(url.lastPathComponent)
                return said[url.lastPathComponent] ?? ""
            }
        }

        var askedFor: [String] { lock.withLock { asked } }
    }

    private func scratch() throws -> URL {
        let folder = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("explorer-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        // The real path (the temporary folder is reached through a link), as a listing of it names files.
        // (`resolvingSymlinksInPath` would not do: it takes "/private" off again.)
        guard let real = realpath(folder.path, nil) else { return folder }
        defer { free(real) }
        return URL(fileURLWithPath: String(cString: real), isDirectory: true)
    }

    /// Waits up to `seconds` for something to come true.
    private func eventually(_ seconds: Double = 15, _ check: () async -> Bool) async -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            if await check() { return true }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return await check()
    }

    /// Films and recordings are documents of their own kind, named as such in front of their passages.
    @Test func filmsAndRecordingsAreDocuments() {
        for name in ["parade.mov", "recital.MP4", "puppy.m4v", "lullaby.m4a", "brook.mp3", "thunder.wav", "whistle.aiff"] {
            #expect(DocumentText.kind(of: URL(fileURLWithPath: "/fixtures/\(name)")) == .media, "\(name)")
        }
        #expect(DocumentText.kind(of: URL(fileURLWithPath: "/fixtures/cartoon.avi")) == nil)
        #expect(DocumentText.word(for: URL(fileURLWithPath: "/fixtures/parade.mov"))?.hasPrefix("video") == true)
        #expect(DocumentText.word(for: URL(fileURLWithPath: "/fixtures/lullaby.m4a"))?.hasPrefix("audio recording") == true)
        // Their text comes only from a transcript.
        #expect(DocumentText.text(of: URL(fileURLWithPath: "/fixtures/parade.mov")) == nil)
    }

    /// A transcript is kept with the file's size and date: a file that changed has none until it is made
    /// again; one that could not be made is kept as nothing, and tried again only after `forgetFailures`;
    /// the transcripts of files that are gone are forgotten. What is kept is there after a relaunch.
    @Test func transcriptsAreKeptForTheFileAsItWas() throws {
        let folder = try scratch()
        defer { try? FileManager.default.removeItem(at: folder) }
        let parade = folder.appendingPathComponent("parade.mov")
        let lullaby = folder.appendingPathComponent("lullaby.m4a")
        try Data("opening shot".utf8).write(to: parade)
        try Data("humming".utf8).write(to: lullaby)
        let file = folder.appendingPathComponent("store/transcripts.json")
        let store = TranscriptStore(file: file)
        #expect(store.text(for: parade) == nil)
        store.save("kites fly every Sunday", for: parade)
        store.save("", for: lullaby, failed: true)
        #expect(store.text(for: parade) == "kites fly every Sunday")
        #expect(store.text(for: lullaby) == "")
        #expect(TranscriptStore(file: file).text(for: parade) == "kites fly every Sunday")
        // Changed: nothing until it is transcribed again.
        try Data("the floats filmed once more from the bridge".utf8).write(to: parade)
        #expect(store.text(for: parade) == nil)
        store.forgetFailures()
        #expect(store.text(for: lullaby) == nil)
        try FileManager.default.removeItem(at: parade)
        store.forgetMissing()
        #expect(store.count == 0)
    }

    /// A film is found by its name and place until it is transcribed, and by what is said in it after; it
    /// is read again once its transcript is there (though its size and date have not changed), and after
    /// that counts as unchanged.
    @Test func theIndexReadsWhatIsSaidInAFilmOnceItIsTranscribed() async throws {
        let folder = try scratch()
        defer { try? FileManager.default.removeItem(at: folder) }
        let film = folder.appendingPathComponent("picnic.mov")
        try Data("bytes and nothing else".utf8).write(to: film)
        try "a puzzle of the harbour".write(to: folder.appendingPathComponent("jigsaw.txt"), atomically: true, encoding: .utf8)
        let store = TranscriptStore(file: nil)
        let index = SemanticIndex(embedding: WordCounts(), folder: nil, transcripts: store)
        let first = await index.built(roots: [folder])
        #expect(first.files == 2)
        #expect(index.search("kite meadow Sunday", limit: 5).first { $0.url == film }?.snippet == "")
        // Nothing transcribed yet: read again by every build (by its name), so that the transcript is
        // taken up as soon as it is there.
        let again = await index.built(roots: [folder])
        #expect(again.revision == first.revision + 1)
        store.save("On Sunday a kite flies over the meadow while the wind holds.", for: film)
        let read = await index.built(roots: [folder])
        #expect(read.revision == again.revision + 1)
        let found = index.search("kite meadow Sunday", limit: 5)
        #expect(found.first?.url == film)
        #expect(found.first?.snippet.hasPrefix("On Sunday a kite flies over the meadow") == true)
        // Transcribed and read: unchanged from now on.
        #expect(await index.built(roots: [folder]).revision == read.revision)
    }

    /// An index kept by an earlier version (before each file's rare words were kept) is taken up as it is,
    /// and everything in it is read again by the next build.
    @Test func anIndexOfAnEarlierVersionIsTakenUpAndReadAgain() async throws {
        let folder = try scratch()
        defer { try? FileManager.default.removeItem(at: folder) }
        let docs = folder.appendingPathComponent("shelf", isDirectory: true)
        let store = folder.appendingPathComponent("store", isDirectory: true)
        try FileManager.default.createDirectory(at: docs, withIntermediateDirectories: true)
        try "a puzzle of the harbour".write(to: docs.appendingPathComponent("jigsaw.txt"), atomically: true, encoding: .utf8)
        let film = docs.appendingPathComponent("picnic.mov")
        try Data("reel".utf8).write(to: film)
        let transcripts = TranscriptStore(file: nil)
        transcripts.save("a kite flies over the meadow on Sunday", for: film)
        let first = SemanticIndex(embedding: WordCounts(), folder: store, transcripts: transcripts)
        #expect(await first.built(roots: [docs]).files == 2)
        // As an older Explorer would have kept it.
        try EarlierIndex.keep(in: store)
        let kept = store.appendingPathComponent("index.json")
        var saved = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: kept)) as? [String: Any])
        saved["version"] = 5
        saved["wordStarts"] = nil
        // (Its vectors in 32 bits a number, in a file of the one name they had then.)
        let set = try #require(saved["set"] as? String)
        saved["set"] = nil
        try JSONSerialization.data(withJSONObject: saved).write(to: kept)
        let wide = HalfFloats.floats(try Data(contentsOf: store.appendingPathComponent("vectors-\(set).bin")))
        try wide.withUnsafeBufferPointer { Data(buffer: $0) }.write(to: store.appendingPathComponent("vectors.bin"))
        let later = SemanticIndex(embedding: WordCounts(), folder: store, transcripts: transcripts)
        #expect(later.load())
        #expect(later.status.files == 2)
        final class Found: @unchecked Sendable {
            let lock = NSLock()
            var most = 0
        }
        let found = Found()
        let done = await later.built(roots: [docs]) { status in
            found.lock.withLock { if status.isBuilding { found.most = max(found.most, status.filesFound) } }
        }
        #expect(done.files == 2)
        #expect(found.lock.withLock { found.most } == 2, "both are read again")
        // Read with this version, it is taken up as it stands from now on.
        let again = SemanticIndex(embedding: WordCounts(), folder: store, transcripts: transcripts)
        #expect(again.load())
        let before = again.status.revision
        #expect(await again.built(roots: [docs]).revision == before)
    }

    /// Everything read anew, asked for while an update by itself is reading what changed, is not answered
    /// by that update: everything is read anew after it.
    @Test func aFreshBuildDuringAnUpdateReadsEverythingAnew() async throws {
        final class Slow: TextEmbedding, @unchecked Sendable {
            let lock = NSLock()
            var calls = 0
            var name: String { "slow" }
            var dimension: Int { 2 }
            var needsCentring: Bool { false }
            var closeScore: Float? { nil }
            var passageBudget: Int { 60 }
            func cost(of text: String) -> Int { text.split(whereSeparator: { $0.isWhitespace }).count }
            func vector(for text: String, isQuery: Bool) -> [Float]? {
                lock.withLock { calls += 1 }
                Thread.sleep(forTimeInterval: 0.1)
                return [1, Float(text.count % 7)]
            }
        }
        let folder = try scratch()
        defer { try? FileManager.default.removeItem(at: folder) }
        for number in 1...4 { try "page \(number) of the scrapbook".write(to: folder.appendingPathComponent("s\(number).txt"), atomically: true, encoding: .utf8) }
        let model = Slow()
        let index = SemanticIndex(embedding: model, folder: nil)
        let service = LiveSemanticSearch(folders: [folder], index: index)
        _ = await service.build(fresh: false) { _ in }
        #expect(model.lock.withLock { model.calls } == 4)
        // One file changed: an update reads it (slowly); everything is asked for anew meanwhile.
        try "page one of the scrapbook, with a new photo".write(to: folder.appendingPathComponent("s1.txt"), atomically: true, encoding: .utf8)
        let update = Task { await service.build(fresh: false) { _ in } }
        try await Task.sleep(for: .milliseconds(30))
        _ = await service.build(fresh: true) { _ in }
        _ = await update.value
        let calls = model.lock.withLock { model.calls }
        #expect(calls == 9, "the update read one file, the fresh build all four: \(calls) in all after the first four")
    }

    /// The service keeps itself up to date: a while after it starts watching, what is in the folders is
    /// indexed and every film is transcribed, without anyone asking; a file added later is indexed a few
    /// seconds after it is written; a film added later is transcribed too; whoever listens hears each
    /// change. Started again (as at the next launch), it tries again a film whose transcript could not be made.
    @Test func theServiceKeepsItselfUpToDateAndTranscribesFilms() async throws {
        let folder = try scratch()
        defer { try? FileManager.default.removeItem(at: folder) }
        try "a puzzle of the harbour".write(to: folder.appendingPathComponent("jigsaw.txt"), atomically: true, encoding: .utf8)
        try Data("reel".utf8).write(to: folder.appendingPathComponent("picnic.mov"))
        try Data("humming".utf8).write(to: folder.appendingPathComponent("lullaby.m4a"))
        let transcriber = StandInTranscriber(["picnic.mov": "a kite flies over the meadow on Sunday", "lullaby.m4a": nil, "evening.mp4": "a soup made from pumpkin"])
        let store = TranscriptStore(file: nil)
        let index = SemanticIndex(embedding: WordCounts(), folder: nil, transcripts: store)
        let service = LiveSemanticSearch(folders: [folder], index: index, transcripts: store, transcriber: transcriber)
        service.quietTime = 0.3
        let changes = service.changes()
        let heard = Task { () -> [SemanticIndexStatus] in
            var all: [SemanticIndexStatus] = []
            for await status in changes {
                all.append(status)
                if all.count > 200 { break }
            }
            return all
        }
        service.startWatching(firstLookAfter: 0.1)
        defer { service.stopWatching() }

        // Everything indexed, the film transcribed and read with what is said in it, without asking.
        #expect(await eventually { await service.search("kite meadow Sunday", limit: 3).first?.url.lastPathComponent == "picnic.mov" })
        #expect(await eventually { await service.status().transcriptsWaiting == 0 && index.status.files == 3 })
        #expect(Set(transcriber.askedFor) == ["picnic.mov", "lullaby.m4a"])
        #expect(store.text(for: folder.appendingPathComponent("lullaby.m4a")) == "")

        // A file written later is found a few seconds after, and a film added later is transcribed.
        try "meadow flowers".write(to: folder.appendingPathComponent("evening.txt"), atomically: true, encoding: .utf8)
        try Data("reel".utf8).write(to: folder.appendingPathComponent("evening.mp4"))
        #expect(await eventually(20) { index.status.files == 5 })
        #expect(await eventually(20) { await service.search("soup pumpkin", limit: 3).first?.url.lastPathComponent == "evening.mp4" })
        // A hidden file changing is not a reason to look again.
        #expect(!TreeWatcher.matters(folder.appendingPathComponent(".DS_Store").path, under: [folder]))
        #expect(TreeWatcher.matters(folder.appendingPathComponent("evening.txt").path, under: [folder]))

        // Started again: the lullaby, whose transcript could not be made, is tried again.
        let asked = transcriber.askedFor.filter { $0 == "lullaby.m4a" }.count
        service.stopWatching()
        service.startWatching(firstLookAfter: 0.1)
        #expect(await eventually { transcriber.askedFor.filter { $0 == "lullaby.m4a" }.count == asked + 1 })

        service.stopWatching()
        heard.cancel()
        let statuses = await heard.value
        #expect(statuses.contains { $0.transcriptsWaiting > 0 }, "no one heard that films were waiting")
        #expect(statuses.contains { !$0.isBuilding && $0.files == 5 })
    }

    /// With sound files switched off, a film is transcribed by itself and a song is not: the song is found by its
    /// name until it is asked for, and then is transcribed before anything else and found by what is said in it.
    /// A file outside the folders read, or one that is no film or sound, is not taken; switched on again, the
    /// sound files waiting are transcribed by themselves.
    @Test func soundFilesSwitchedOffWaitUntilAskedFor() async throws {
        let folder = try scratch()
        defer { try? FileManager.default.removeItem(at: folder) }
        let outside = try scratch()
        defer { try? FileManager.default.removeItem(at: outside) }
        try Data("reel".utf8).write(to: folder.appendingPathComponent("picnic.mov"))
        try Data("song".utf8).write(to: folder.appendingPathComponent("ballad.mp3"))
        try Data("memo".utf8).write(to: folder.appendingPathComponent("memo.m4a"))
        try "a note".write(to: folder.appendingPathComponent("note.txt"), atomically: true, encoding: .utf8)
        try Data("song".utf8).write(to: outside.appendingPathComponent("elsewhere.mp3"))
        let transcriber = StandInTranscriber(["picnic.mov": "a kite flies over the meadow", "ballad.mp3": "a puzzle of the harbour",
                                              "memo.m4a": "soup made with pumpkin", "elsewhere.mp3": "never asked"])
        let store = TranscriptStore(file: nil)
        let index = SemanticIndex(embedding: WordCounts(), folder: nil, transcripts: store)
        let service = LiveSemanticSearch(folders: [folder], index: index, transcripts: store, transcriber: transcriber)
        service.setTranscribesSound(false)
        #expect(!service.transcribesSound && service.canTranscribe)
        service.quietTime = 0.3
        service.startWatching(firstLookAfter: 0.1)
        defer { service.stopWatching() }

        #expect(await eventually { await service.search("kite meadow", limit: 3).first?.url.lastPathComponent == "picnic.mov" })
        #expect(await eventually { await service.status().transcriptsWaiting == 0 && index.status.files == 4 })
        #expect(transcriber.askedFor == ["picnic.mov"])

        // Asked for by hand: only the song in the folders read, and nothing that is no film or sound.
        #expect(service.canTranscribe(folder.appendingPathComponent("ballad.mp3")))
        #expect(!service.canTranscribe(outside.appendingPathComponent("elsewhere.mp3")))
        #expect(!service.canTranscribe(folder.appendingPathComponent("note.txt")))
        #expect(service.transcribe([folder.appendingPathComponent("ballad.mp3"), outside.appendingPathComponent("elsewhere.mp3"),
                                    folder.appendingPathComponent("note.txt")]) == 1)
        // (Waited for by its transcript: before it, the song ties with the other files on the stand-in's words.)
        #expect(await eventually(20) { store.text(for: folder.appendingPathComponent("ballad.mp3")) == "a puzzle of the harbour" })
        #expect(await eventually(20) { await service.search("puzzle harbour", limit: 3).first?.url.lastPathComponent == "ballad.mp3" })
        #expect(!transcriber.askedFor.contains("memo.m4a") && !transcriber.askedFor.contains("elsewhere.mp3"))
        // Transcribed already: not taken again.
        #expect(service.transcribe([folder.appendingPathComponent("ballad.mp3")]) == 0)

        // Switched on again: the memo still waiting is transcribed by itself.
        service.setTranscribesSound(true)
        #expect(await eventually(20) { store.text(for: folder.appendingPathComponent("memo.m4a")) == "soup made with pumpkin" })
        #expect(await eventually(20) { await service.search("pumpkin soup", limit: 3).first?.url.lastPathComponent == "memo.m4a" })
        #expect(transcriber.askedFor.filter { $0 == "ballad.mp3" }.count == 1)
    }

    /// What the stream never reported is picked up all the same by the look taken every so often: files
    /// that were there before watching began, with the first look far off.
    @Test func theRegularLookFindsWhatTheStreamDidNotReport() async throws {
        let folder = try scratch()
        defer { try? FileManager.default.removeItem(at: folder) }
        try "a puzzle of the harbour".write(to: folder.appendingPathComponent("jigsaw.txt"), atomically: true, encoding: .utf8)
        let index = SemanticIndex(embedding: WordCounts(), folder: nil)
        let service = LiveSemanticSearch(folders: [folder], index: index)
        service.checkInterval = 0.3
        service.startWatching(firstLookAfter: 3600)
        defer { service.stopWatching() }
        // (Longer than a build waits for Spotlight to say when files were last opened, five seconds at
        // most: on a busy Mac the first look can take that long.)
        #expect(await eventually { index.status.files == 1 })
    }

    // MARK: Real speech

    /// Speech in a file, made by `say` (written to the file; nothing is played).
    private func speech(_ words: String, in folder: URL) throws -> URL {
        let file = folder.appendingPathComponent("speech.aiff")
        let say = Process()
        say.executableURL = URL(fileURLWithPath: "/usr/bin/say")
        say.arguments = ["-o", file.path, words]
        try say.run()
        say.waitUntilExit()
        #expect(say.terminationStatus == 0)
        return file
    }

    /// A black picture, 64 points square.
    private func blackPicture() throws -> CVReadOnlyPixelBuffer {
        var buffer: CVPixelBuffer?
        CVPixelBufferCreate(nil, 64, 64, kCVPixelFormatType_32BGRA, nil, &buffer)
        let made = try #require(buffer)
        return CVReadOnlyPixelBuffer(unsafeBuffer: made)
    }

    private func pictureInput() -> AVAssetWriterInput {
        AVAssetWriterInput(mediaType: .video, outputSettings: [AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 64, AVVideoHeightKey: 64])
    }

    /// A film: a second of black pictures, with the speech as its sound track (AAC), as a .mov. The
    /// pictures and the sound are written in the order of their times, as a film interleaves them.
    private func film(withSoundOf sound: URL, at file: URL) async throws {
        let writer = try AVAssetWriter(outputURL: file, fileType: .mov)
        let pictures = writer.inputPixelBufferReceiver(for: pictureInput(), pixelBufferAttributes: nil)
        let voice = writer.inputReceiver(for: AVAssetWriterInput(mediaType: .audio, outputSettings: [
            AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 44_100, AVNumberOfChannelsKey: 1, AVEncoderBitRateKey: 64_000,
        ]))
        try writer.start()
        writer.startSession(atSourceTime: .zero)

        let asset = AVURLAsset(url: sound)
        let track = try #require(try await asset.loadTracks(withMediaType: .audio).first)
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 44_100, AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false, AVLinearPCMIsNonInterleaved: false, AVLinearPCMIsBigEndianKey: false,
        ])
        let samples = reader.outputProvider(for: output)
        try reader.start()
        var frame = 0
        func time(of frame: Int) -> CMTime { CMTime(value: CMTimeValue(frame), timescale: 10) }
        while let sample = try await samples.next() {
            while frame < 10, time(of: frame) <= sample.presentationTimeStamp {
                try await pictures.append(try blackPicture(), with: time(of: frame))
                frame += 1
            }
            try await voice.append(sample)
        }
        while frame < 10 {
            try await pictures.append(try blackPicture(), with: time(of: frame))
            frame += 1
        }
        pictures.finish()
        voice.finish()
        await writer.finishWriting()
        #expect(writer.status == .completed, "\(String(describing: writer.error))")
    }

    /// A film with pictures and no sound track.
    private func silentFilm(at file: URL) async throws {
        let writer = try AVAssetWriter(outputURL: file, fileType: .mov)
        let pictures = writer.inputPixelBufferReceiver(for: pictureInput(), pixelBufferAttributes: nil)
        try writer.start()
        writer.startSession(atSourceTime: .zero)
        for frame in 0..<5 { try await pictures.append(try blackPicture(), with: CMTime(value: CMTimeValue(frame), timescale: 10)) }
        pictures.finish()
        await writer.finishWriting()
        #expect(writer.status == .completed, "\(String(describing: writer.error))")
    }

    /// Apple's on-device model writes out what is said in a recording, and in a film's sound track, with
    /// no permission asked and nothing sent anywhere; a film without sound has nothing to transcribe.
    @Test(.enabled(if: SpeechTranscriber.isAvailable), .timeLimit(.minutes(2)))
    func whatIsSaidInARecordingAndInAFilmIsWrittenOut() async throws {
        let folder = try scratch()
        defer { try? FileManager.default.removeItem(at: folder) }
        let sound = try speech("The bake sale opens at noon on Saturday in the school hall.", in: folder)
        let transcriber = AppleMediaTranscriber(locale: Locale(identifier: "en_US"))
        let started = Date()
        let heard = try #require(await transcriber.transcript(of: sound))
        print("transcribed a recording in \(Date().timeIntervalSince(started)) s: \(heard)")
        #expect(heard.lowercased().contains("bake sale"))
        #expect(heard.lowercased().contains("saturday"))

        let movie = folder.appendingPathComponent("sale.mov")
        try await film(withSoundOf: sound, at: movie)
        let said = try #require(await transcriber.transcript(of: movie))
        print("transcribed a film: \(said)")
        #expect(said.lowercased().contains("bake sale"))

        // Handed over a part at a time, each ending at a pause: two sentences with a pause between them
        // come back whole.
        let paused = folder.appendingPathComponent("paused.aiff")
        let say = Process()
        say.executableURL = URL(fileURLWithPath: "/usr/bin/say")
        say.arguments = ["-o", paused.path, "The bake sale opens on Saturday. [[slnc 2000]] Everyone is welcome to bring a friend along."]
        try say.run()
        say.waitUntilExit()
        let paced = AppleMediaTranscriber(locale: Locale(identifier: "en_US"), longest: AppleMediaTranscriber.longest, stretch: 1)
        let pacedText = try #require(await paced.transcript(of: paused)).lowercased()
        print("transcribed in parts: \(pacedText)")
        #expect(pacedText.contains("bake sale opens on saturday"), "\(pacedText)")
        #expect(pacedText.contains("everyone is welcome to bring a friend"), "\(pacedText)")
        // Longer than the most that is transcribed: nothing to transcribe, which is final.
        let short = AppleMediaTranscriber(locale: Locale(identifier: "en_US"), longest: 2, stretch: AppleMediaTranscriber.stretch)
        #expect(await short.transcript(of: sound) == "")

        // A film with no sound track: nothing to transcribe, which is final.
        let silent = folder.appendingPathComponent("silent.mov")
        try await silentFilm(at: silent)
        #expect(await transcriber.transcript(of: silent) == "")
        // Not a film at all: nothing to transcribe.
        let fake = folder.appendingPathComponent("pretend.mp4")
        try Data("only some letters".utf8).write(to: fake)
        #expect(await transcriber.transcript(of: fake) == "")
    }
}
