import XCTest
@testable import VoiceCloneCore

/// Ported from Android's SentenceTimelineTest, PlaybackPositionsTest, SynthesisCacheTest and SentenceStoreTest.
final class SentenceTimelineTests: XCTestCase {
    private func tone(_ n: Int, _ f: Double) -> [Float] { (0..<n).map { Float(0.3 * sin(Double($0) * f)) } }
    private func writeWave(_ url: URL, _ parts: [[Float]]) throws {
        let w = try WavFileWriter(url: url)
        for p in parts { try w.append(p) }
        try w.close()
    }

    func testOneSentenceIsReplacedAndEveryOtherSampleStaysTheSame() throws {
        let d = makeTemporaryDirectory()
        let parts = [tone(24000, 0.01), tone(36000, 0.02), tone(12000, 0.03)]
        let wav = d.appendingPathComponent("a.wav")
        try writeWave(wav, parts)
        var at = 0
        let timeline = SentenceTimeline(profile: ModelProfile.mfMixed8.rawValue, steps: 4, voice: "v", sentences: parts.enumerated().map { i, p in
            defer { at += p.count }
            return .init(text: "文\(i)。", seed: Int64(i), start: at, end: at + p.count)
        })
        try SentenceTimeline.write(wav, timeline)
        XCTAssertEqual(SentenceTimeline.read(wav), timeline)
        XCTAssertEqual(timeline.at(ms: 0), 0); XCTAssertEqual(timeline.at(ms: 1000), 1)
        XCTAssertEqual(timeline.at(ms: 2600), 2); XCTAssertEqual(timeline.at(ms: 99999), 2)
        XCTAssertEqual(timeline.text, "文0。文1。文2。")

        let remade = tone(30000, 0.05)
        let target = d.appendingPathComponent("edited/b.wav")
        let spliced = try SentenceTimeline.splice(source: wav, timeline: timeline, index: 1, text: "ぶん1。", seed: 1001, audio: remade, target: target)
        XCTAssertEqual(spliced.sentences.map { [$0.start, $0.end] }, [[0, 24000], [24000, 54000], [54000, 66000]])
        XCTAssertEqual(spliced.sentences[1], .init(text: "ぶん1。", seed: 1001, start: 24000, end: 54000))
        XCTAssertEqual(spliced.sentences[2].text, timeline.sentences[2].text)
        XCTAssertEqual(SentenceTimeline.read(target), spliced)
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.path + ".part"))
        XCTAssertTrue(SynthesisCache.isCompleteWave(target))

        let before = try Data(contentsOf: wav), after = try Data(contentsOf: target)
        XCTAssertEqual(after.count, 44 + 66000 * 2)
        XCTAssertEqual(before.subdata(in: 44..<(44 + 48000)), after.subdata(in: 44..<(44 + 48000)))
        XCTAssertEqual(before.subdata(in: (44 + 120000)..<before.count), after.subdata(in: (44 + 108000)..<after.count))
        let aloneURL = d.appendingPathComponent("alone.wav")
        try writeWave(aloneURL, [remade])
        let alone = try Data(contentsOf: aloneURL)
        XCTAssertEqual(alone.subdata(in: 44..<alone.count), after.subdata(in: (44 + 48000)..<(44 + 108000)))
    }

    func testATimelineThatDoesNotFitItsAudioIsNotUsed() throws {
        let d = makeTemporaryDirectory()
        let wav = d.appendingPathComponent("a.wav")
        try writeWave(wav, [tone(1000, 0.01)])
        XCTAssertNil(SentenceTimeline.read(wav))
        try SentenceTimeline.write(wav, .init(profile: "p", steps: 4, voice: "v", sentences: [.init(text: "あ。", seed: 0, start: 0, end: 999)]))
        XCTAssertNil(SentenceTimeline.read(wav))
        try SentenceTimeline.write(wav, .init(profile: "p", steps: 4, voice: "v", sentences: [
            .init(text: "あ。", seed: 0, start: 0, end: 400), .init(text: "い。", seed: 0, start: 500, end: 1000)]))
        XCTAssertNil(SentenceTimeline.read(wav))
        try SentenceTimeline.write(wav, .init(profile: "p", steps: 4, voice: "v", sentences: [.init(text: "あ。", seed: 0, start: 0, end: 1000)]))
        XCTAssertNotNil(SentenceTimeline.read(wav))
    }
}

final class PlaybackPositionsTests: XCTestCase {
    private func store() -> PlaybackPositions {
        let name = "positions-\(UUID().uuidString)"
        var clock = 1_000_000.0
        return PlaybackPositions(defaults: UserDefaults(suiteName: name)!, now: { clock += 1; return Date(timeIntervalSince1970: clock) })
    }

    func testKeptUntilHeardToTheEnd() {
        let p = store()
        p.save("/a.wav", ms: 30_000, durationMs: 60_000); XCTAssertEqual(p.get("/a.wav"), 30_000)
        p.save("/a.wav", ms: 59_000, durationMs: 60_000); XCTAssertNil(p.get("/a.wav"))
        p.save("/a.wav", ms: 40_000, durationMs: 60_000); p.save("/a.wav", ms: 500, durationMs: 60_000); XCTAssertNil(p.get("/a.wav"))
        p.save("/a.wav", ms: 40_000, durationMs: 60_000); p.clear("/a.wav"); XCTAssertNil(p.get("/a.wav"))
    }

    func testAReadingListenedToWhileGeneratedKeepsItsPositionInItsFile() {
        let p = store()
        let live = PlaybackPositions.liveKey("id1")
        p.save(live, ms: 12_000, durationMs: 0); XCTAssertEqual(p.get(live), 12_000)
        p.move(from: live, to: "/final.wav")
        XCTAssertNil(p.get(live)); XCTAssertEqual(p.get("/final.wav"), 12_000)
        p.move(from: PlaybackPositions.liveKey("none"), to: "/other.wav"); XCTAssertNil(p.get("/other.wav"))
    }

    func testOnlyTheLatestAudiosAreKept() {
        let p = store()
        for i in 0..<(PlaybackPositions.max + 5) { p.save("/\(i).wav", ms: 10_000 + i, durationMs: 60_000) }
        XCTAssertEqual(p.count, PlaybackPositions.max)
        XCTAssertNil(p.get("/0.wav"))
        XCTAssertEqual(p.get("/\(PlaybackPositions.max + 4).wav"), 10_000 + PlaybackPositions.max + 4)
    }
}

final class SynthesisCacheTests: XCTestCase {
    private func wave(_ root: URL, _ name: String, _ samples: [Float] = [-0.5, 0.1, 0.5]) throws -> URL {
        let url = root.appendingPathComponent(name)
        let w = try WavFileWriter(url: url); try w.append(samples); try w.close()
        return url
    }
    private func setDate(_ url: URL, _ seconds: Double) {
        try? FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: seconds)], ofItemAtPath: url.path)
    }

    func testKeysChangeWithVoiceModelTextAndSettings() throws {
        let root = makeTemporaryDirectory()
        let models = root.appendingPathComponent("models")
        try FileManager.default.createDirectory(at: models, withIntermediateDirectories: true)
        let graph = models.appendingPathComponent("dit_step.onnx")
        try Data("model-one".utf8).write(to: graph)
        let identity = SynthesisCache.modelIdentity(profile: .mfMixed8, modelDirectory: models)
        func key(_ text: String = "こんにちは。", voice: String = "v1", model: String = identity, steps: Int = 4, settings: String = "a",
                 recipe: String = SynthesisCache.recipe) -> String {
            SynthesisCache.key(text: text, voiceHash: voice, modelIdentity: model, steps: steps, settings: settings, recipe: recipe)
        }
        let original = key()
        XCTAssertEqual(original, key())
        for other in [key("こんばんは。"), key(voice: "v2"), key(steps: 8), key(settings: "b"), key(recipe: SynthesisCache.lightRecipe),
                      key(model: SynthesisCache.modelIdentity(profile: .rfMixed8, modelDirectory: models))] {
            XCTAssertNotEqual(original, other)
        }
        try Data("model-replaced-with-different-content".utf8).write(to: graph)
        XCTAssertNotEqual(identity, SynthesisCache.modelIdentity(profile: .mfMixed8, modelDirectory: models))
        // fields cannot run into each other
        XCTAssertNotEqual(key("a", voice: "bc"), key("ab", voice: "c"))
    }

    func testOnlyCompleteWavesAreReusedAndOldEntriesAreBounded() throws {
        let root = makeTemporaryDirectory()
        let directory = root.appendingPathComponent("cache")
        let cache = SynthesisCache(directory: directory, maxBytes: 200, maxEntries: 2)
        let a = String(repeating: "a", count: 64), b = String(repeating: "b", count: 64), c = String(repeating: "c", count: 64)
        setDate(try cache.store(a, source: try wave(root, "a.wav")), 1)
        setDate(try cache.store(b, source: try wave(root, "b.wav")), 2)
        let latest = try cache.store(c, source: try wave(root, "c.wav"))
        XCTAssertNil(cache.find(a)); XCTAssertNotNil(cache.find(b)); XCTAssertEqual(cache.find(c), latest)
        try Data(count: 60).write(to: latest)
        XCTAssertNil(cache.find(c)); XCTAssertFalse(FileManager.default.fileExists(atPath: latest.path))
        let incomplete = root.appendingPathComponent("unfinished.wav")
        try Data(count: 44).write(to: incomplete)
        XCTAssertThrowsError(try cache.store(a, source: incomplete))
        cache.clear(); XCTAssertNil(cache.find(b))
        let bounded = SynthesisCache(directory: directory, maxBytes: 75, maxEntries: 20)
        setDate(try bounded.store(a, source: try wave(root, "small-a.wav")), 1)
        _ = try bounded.store(b, source: try wave(root, "small-b.wav"))
        XCTAssertNil(bounded.find(a)); XCTAssertNotNil(bounded.find(b))
        let large = try wave(root, "too-large.wav", [Float](repeating: 0, count: 40))
        XCTAssertEqual(try bounded.store(c, source: large), large)
        XCTAssertNil(bounded.find(c)); XCTAssertTrue(FileManager.default.fileExists(atPath: large.path))
    }
}

final class SentenceStoreTests: XCTestCase {
    func testOnlyFinishedSentencesAreGeneratedAhead() {
        XCTAssertEqual(SentenceStore.finishedSentences("今日は晴れ。明日"), ["今日は晴れ。"])
        XCTAssertEqual(SentenceStore.finishedSentences("今日は晴れ。明日も。"), ["今日は晴れ。", "明日も。"])
        XCTAssertEqual(SentenceStore.finishedSentences("今日は晴れ。明日も。　 "), ["今日は晴れ。", "明日も。"])
        XCTAssertEqual(SentenceStore.finishedSentences("一行目\n二行目\n"), ["一行目", "二行目"])
        XCTAssertEqual(SentenceStore.finishedSentences("一行目\n二行目"), ["一行目"])
        XCTAssertEqual(SentenceStore.finishedSentences("まだ途中"), [])
        XCTAssertEqual(SentenceStore.finishedSentences(""), [])
        let text = "雨です！傘を持って。駅まで?"
        XCTAssertEqual(SentenceStore.finishedSentences(text), TextPrep.splitSentences(text))
    }

    func testKeysDependOnEverythingTheAudioDependsOn() {
        let base = SentenceStore.context(voiceHash: "voice", modelIdentity: "model", steps: 4, settings: "settings", recipe: "recipe")
        let key = SentenceStore.key(base, index: 0, sentence: "こんにちは。")
        XCTAssertEqual(key, SentenceStore.key(SentenceStore.context(voiceHash: "voice", modelIdentity: "model", steps: 4, settings: "settings", recipe: "recipe"), index: 0, sentence: "こんにちは。"))
        XCTAssertNotEqual(key, SentenceStore.key(base, index: 1, sentence: "こんにちは。"))
        XCTAssertNotEqual(key, SentenceStore.key(base, index: 0, sentence: "こんにちは！"))
        for other in [SentenceStore.context(voiceHash: "voice2", modelIdentity: "model", steps: 4, settings: "settings", recipe: "recipe"),
                      SentenceStore.context(voiceHash: "voice", modelIdentity: "model2", steps: 4, settings: "settings", recipe: "recipe"),
                      SentenceStore.context(voiceHash: "voice", modelIdentity: "model", steps: 8, settings: "settings", recipe: "recipe"),
                      SentenceStore.context(voiceHash: "voice", modelIdentity: "model", steps: 4, settings: "settings2", recipe: "recipe"),
                      SentenceStore.context(voiceHash: "voice", modelIdentity: "model", steps: 4, settings: "settings", recipe: "recipe2")] {
            XCTAssertNotEqual(key, SentenceStore.key(other, index: 0, sentence: "こんにちは。"))
        }
        XCTAssertEqual(key.count, 64)
    }

    func testSamplesComeBackBitForBit() throws {
        let store = SentenceStore(directory: makeTemporaryDirectory().appendingPathComponent("s"))
        let key = SentenceStore.key(SentenceStore.context(voiceHash: "v", modelIdentity: "m", steps: 4, settings: "s", recipe: "r"), index: 0, sentence: "あ。")
        var samples = (0..<48_000).map { Float(sin(Double($0) * 0.01) * 0.5) }
        samples[7] = .leastNonzeroMagnitude; samples[8] = -0.0
        XCTAssertFalse(store.contains(key)); XCTAssertNil(store.find(key))
        try store.store(key, samples: samples)
        XCTAssertTrue(store.contains(key))
        XCTAssertEqual(store.find(key)!.map(\.bitPattern), samples.map(\.bitPattern))
    }

    func testDamagedFilesAreDroppedAndTheStoreStaysBounded() throws {
        let dir = makeTemporaryDirectory().appendingPathComponent("s")
        let store = SentenceStore(directory: dir, maxBytes: 10_000, maxEntries: 3)
        let context = SentenceStore.context(voiceHash: "v", modelIdentity: "m", steps: 4, settings: "s", recipe: "r")
        let keys = (0..<5).map { SentenceStore.key(context, index: $0, sentence: "文\($0)。") }
        for (i, key) in keys.enumerated() {
            try store.store(key, samples: [Float](repeating: Float(i), count: 100))
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_000_000 + Double(i) * 10_000)],
                                                  ofItemAtPath: dir.appendingPathComponent("\(key).f32").path)
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dir.path).filter { $0.hasSuffix(".f32") }.count, 3)
        XCTAssertEqual(store.find(keys[4]), [Float](repeating: 4, count: 100))
        try Data([1, 2, 3]).write(to: dir.appendingPathComponent("\(keys[4]).f32"))
        XCTAssertNil(store.find(keys[4])); XCTAssertFalse(store.contains(keys[4]))
        try store.store(keys[0], samples: [Float](repeating: 0, count: 10_000))
        XCTAssertFalse(store.contains(keys[0]))
        store.clear(); XCTAssertFalse(FileManager.default.fileExists(atPath: dir.path))
    }
}
