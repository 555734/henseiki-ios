import XCTest
@testable import VoiceCloneCore

/// The v5 engine's Swift side (the C++ runs only in the app): enrolment latent, its file, and the light decoder path.
final class V5Tests: XCTestCase {
    private let tokenizer = try! UnigramTokenizer.load(Fixture.url("tokenizer_synthetic.json"))
    private let voice = Voice(state: [Float](repeating: 0.1, count: 12 * speakerDim), len: 12, mask: [Float](repeating: 1, count: 12), refSeconds: 30)

    private final class Fixed: LatentSource {
        var texts = [String]()
        var seeds = [Int64]()
        let latent: [Float]
        init(latent: [Float]) { self.latent = latent }
        func latent(text: String, seed: Int64, cancelled: () -> Bool) throws -> (latent: [Float], frames: Int) {
            texts.append(text); seeds.append(seed)
            return (latent, latent.count / 32)
        }
    }

    func testEnrolmentKeepsTheWholeLatent() throws {
        let runner = FakeRunner()
        let engine = IrodoriEngine(runner: runner, tokenizer: tokenizer)
        let clip = (0..<48000).map { Float(0.2 * sin(Double($0) * 0.05)) }
        let (voice, latent) = try engine.enrollWithLatent(clips48k: [clip, clip])
        // 2 x 25 frames (padded clips), not cut to whole patches of 4
        XCTAssertEqual(latent.count, 50 * 32)
        XCTAssertEqual(voice.len, 12)
    }

    func testTheLatentFileRoundTripsAndRejectsDamage() throws {
        let latent = (0..<(7 * 32)).map { Float($0) * 0.25 - 3 }
        let data = try IrodoriV5.encodeLatent(latent)
        XCTAssertEqual(data.count, 16 + latent.count * 4)
        XCTAssertEqual(Array(data.prefix(4)), [0x56, 0x35, 0x4c, 0x54]) // "V5LT", as the Android app writes it
        XCTAssertEqual(IrodoriV5.decodeLatent(data), latent)
        XCTAssertNil(IrodoriV5.decodeLatent(data.dropLast(4)))
        var bad = data; bad[0] = 0
        XCTAssertNil(IrodoriV5.decodeLatent(bad))
        XCTAssertThrowsError(try IrodoriV5.encodeLatent([1, 2, 3]))
    }

    func testLatentsAreKeptByVoiceAndPruned() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("v5-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let voiceFile = root.appendingPathComponent("voice.bin")
        try Data([1, 2, 3]).write(to: voiceFile)
        XCTAssertFalse(IrodoriV5.hasLatent(root: root, voiceFile: voiceFile))
        let latent = [Float](repeating: 0.5, count: 64)
        try IrodoriV5.saveLatent(root: root, voiceData: Data([1, 2, 3]), latent: latent)
        XCTAssertTrue(IrodoriV5.hasLatent(root: root, voiceFile: voiceFile))
        XCTAssertEqual(IrodoriV5.latent(root: root, voiceFile: voiceFile), latent)
        try Data([4]).write(to: voiceFile) // another voice
        XCTAssertNil(IrodoriV5.latent(root: root, voiceFile: voiceFile))
        IrodoriV5.prune(root: root, keepVoiceShas: [SHA256Hasher.hex(of: Data([4]))])
        XCTAssertTrue(((try? FileManager.default.contentsOfDirectory(atPath: IrodoriV5.latentDirectory(root: root).path)) ?? []).isEmpty)
    }

    func testTheReferenceIsTheFirstThirtySeconds() {
        XCTAssertEqual(IrodoriV5.referenceFrames(maxReferenceSeconds: 120, sampleRate: 48000, hop: 1920), 750)
        XCTAssertEqual(IrodoriV5.referenceFrames(maxReferenceSeconds: 10, sampleRate: 48000, hop: 1920), 250)
        XCTAssertTrue(IrodoriV5.signature.hasPrefix("/v5-pdd2-light-v2:de80a8360927"))
    }

    func testTheModelNeedsItsReceipt() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("v5m-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let file = IrodoriV5.modelFile(root: root)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data([1, 2, 3]).write(to: file)
        XCTAssertFalse(IrodoriV5.modelReady(root: root))
        XCTAssertThrowsError(try IrodoriV5.verify(root: root)) // the wrong size
        XCTAssertFalse(IrodoriV5.modelReady(root: root))
    }

    func testV5LatentsSkipTheV41GraphsAndUseTheLightDecoder() throws {
        let runner = FakeRunner()
        let engine = IrodoriEngine(runner: runner, tokenizer: tokenizer, lightDecoder: true)
        // 40 frames of changing values: no flat tail, so every frame is decoded
        let latent = (0..<(40 * 32)).map { Float(sin(Double($0) * 0.37)) }
        let source = Fixed(latent: latent)
        var chunks = [[Float]]()
        let stats = try engine.synth(voice: voice, text: "今日は、いい天気です。", seed: 9, latents: source) { chunks.append($0) }
        XCTAssertEqual(source.texts, ["今日は、いい天気です。"])
        XCTAssertEqual(source.seeds, [9])
        XCTAssertEqual(Set(runner.calls), ["light_decoder"])
        XCTAssertEqual(stats.frames, 40)
        XCTAssertEqual(chunks.map { $0.count }, [13 * 1920, 25 * 1920, 2 * 1920])
        let audio = chunks.flatMap { $0 }
        for frame in 0..<40 { XCTAssertEqual(audio[frame * 1920], latent[frame * 32]) }
    }
}
