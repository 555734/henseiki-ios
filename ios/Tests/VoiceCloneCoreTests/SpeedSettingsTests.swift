import XCTest
@testable import VoiceCloneCore

final class SpeedSettingsTests: XCTestCase {
    private let tokenizer = try! UnigramTokenizer.load(Fixture.url("tokenizer_synthetic.json"))
    private let voice = Voice(state: [Float](repeating: 0.1, count: 12 * speakerDim), len: 12, mask: [Float](repeating: 1, count: 12), refSeconds: 30)

    func testLightDecoderStartsWithAShorterChunkAndReproducesTheLatent() throws {
        let runner = FakeRunner()
        let engine = IrodoriEngine(runner: runner, tokenizer: tokenizer, lightDecoder: true)
        var chunks = [[Float]]()
        _ = try engine.synth(voice: voice, text: "今日はとてもいい天気です。", seed: 7) { chunks.append($0) }
        XCTAssertFalse(runner.calls.contains("dacvae_decode"))
        XCTAssertEqual(runner.calls.filter { $0 == "light_decoder" }.count, 3)
        XCTAssertEqual(chunks.map { $0.count }, [13 * 1920, 25 * 1920, 22 * 1920])
        var rng = JavaRandom(seed: 7)
        let noise = (0..<(60 * 32)).map { _ in Float(rng.nextGaussian()) }
        let audio = chunks.flatMap { $0 }
        for frame in [0, 12, 13, 37, 38, 59] { XCTAssertEqual(audio[frame * 1920 + 5], noise[frame * 32], accuracy: 1e-6, "frame \(frame)") }
    }

    func testAutoSettingsFollowTheDeviceAndTheMode() {
        let small = AutoSettings.choose(totalMemory: 3_800_000_000, cpus: 6, speedRequested: true, lightDecoder: true)
        XCTAssertEqual(small, AutoSettings.Choice(speedFirst: true, threads: 4, lowMemory: true, prefetch: false))
        let large = AutoSettings.choose(totalMemory: 8_000_000_000, cpus: 2, speedRequested: false, lightDecoder: true)
        XCTAssertEqual(large, AutoSettings.Choice(speedFirst: false, threads: 2, lowMemory: false, prefetch: true))
        XCTAssertFalse(AutoSettings.choose(totalMemory: 8_000_000_000, cpus: 6, speedRequested: true, lightDecoder: false).speedFirst)
        XCTAssertEqual(AutoSettings.steps(.mfMixed8, speedFirst: false), 8)
        XCTAssertEqual(AutoSettings.steps(.mfMixed8, speedFirst: true), ModelProfile.mfMixed8.defaultSteps)
        XCTAssertTrue(AutoSettings.int8(.mfMixed8, speedFirst: true))
        XCTAssertFalse(AutoSettings.int8(.mfMixed8, speedFirst: false))
        // everything that shapes the waveform changes the key
        let a = AutoSettings.signature(large, profile: .mfMixed8, int8Used: false, light8Used: false)
        let b = AutoSettings.signature(small, profile: .mfMixed8, int8Used: true, light8Used: true)
        XCTAssertNotEqual(a, b)
        XCTAssertTrue(b.contains(Int8Variants.version)); XCTAssertTrue(b.contains(SynthesisCache.lightRecipe))
        XCTAssertEqual(AutoSettings.recipe(small), SynthesisCache.lightRecipe)
        XCTAssertEqual(AutoSettings.recipe(large), SynthesisCache.recipe)
        let line = AutoSettings.describe(model: "iPhone", memory: 6_000_000_000, cpus: 6, choice: small, steps: 4, int8Used: true)
        XCTAssertTrue(line.hasPrefix("この端末（iPhone・メモリ 6.0 GB・CPU 6）に合わせて自動で設定："), line)
        XCTAssertTrue(line.contains("軽量の音声変換・8bit整数計算"), line)
    }

    func testInt8PrepareNeedsThePinnedSourcesAndCopiesNothingOtherwise() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("int8-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let bytes = Data("model".utf8)
        try bytes.write(to: dir.appendingPathComponent("text_encoder.onnx"))
        let manifest: [String: Any] = ["files": [["name": "text_encoder.onnx", "size": bytes.count, "sha256": SHA256Hasher.hex(of: bytes)]]]
        try JSONSerialization.data(withJSONObject: manifest).write(to: dir.appendingPathComponent("manifest.json"))
        let result = Int8Variants.prepare(modelDirectory: dir) { _ in XCTFail("nothing is copied for a model that is not pinned"); return nil }
        XCTAssertTrue(result.files.isEmpty)
        XCTAssertEqual(result.reason, "このモデルは対象外")
        XCTAssertFalse(FileManager.default.fileExists(atPath: Int8Variants.file(dir, "text_encoder").path))
        XCTAssertEqual(Set(Int8Variants.pinned.values.map { $0.model }), Set(Int8Variants.models))
    }

    /// With PACK_DIR=<MF mixed8 pack> and INT8_DIR=<the rewrites>, checks the real files against the pins.
    func testInt8PrepareWithTheRealPackWhenGiven() throws {
        guard let pack = ProcessInfo.processInfo.environment["PACK_DIR"], let shipped = ProcessInfo.processInfo.environment["INT8_DIR"] else {
            throw XCTSkip("PACK_DIR and INT8_DIR not set")
        }
        let dir = URL(fileURLWithPath: pack)
        let result = Int8Variants.prepare(modelDirectory: dir) { URL(fileURLWithPath: shipped).appendingPathComponent("int8c-\($0).onnx") }
        XCTAssertEqual(result.reason, "")
        XCTAssertEqual(Set(result.files.keys), Set(Int8Variants.models))
    }

    func testLight8ProbeIsJavaCompatibleAndTheGateNeedsBothQualityAndSpeed() throws {
        var random = JavaRandom(seed: 1234)
        let first = Float(random.nextGaussian() * 0.4)
        let probe = Light8Check.probe()
        XCTAssertEqual(probe.count, 41 * 32)
        XCTAssertEqual(probe[0], first)
        XCTAssertEqual(Light8Check.snrDb([1, 2], [1, 2]), .infinity)
        XCTAssertEqual(Light8Check.snrDb([1.1, 0], [1, 0]), 20, accuracy: 1e-4)

        final class Timed: GraphRunner {
            let noise: Float; let slow: Double
            init(noise: Float, slow: Double) { self.noise = noise; self.slow = slow }
            func run(_ graph: String, inputs: [String: Tensor]) throws -> [NamedTensor] {
                let z = inputs["latent"]!.floats
                let int8 = graph == "light8"
                // 20 ms so that timer jitter on a busy machine stays small next to the 10% speed gate
                Thread.sleep(forTimeInterval: int8 ? 0.02 * slow : 0.02)
                return [NamedTensor(name: "audio", tensor: .float(z.map { int8 ? $0 * (1 + noise) : $0 }, [z.count]))]
            }
            func release(_ graph: String) {}
            func cancel() {}
        }
        XCTAssertTrue(try Light8Check.measure(runner: Timed(noise: 0.01, slow: 0.3), fp32: "light", int8: "light8").adopted)
        XCTAssertFalse(try Light8Check.measure(runner: Timed(noise: 0.2, slow: 0.3), fp32: "light", int8: "light8").adopted, "too far from FP32")
        // slower, not equal: equal sleeps can look 10% apart on a busy runner (macOS Intel, 2026-12-24)
        XCTAssertFalse(try Light8Check.measure(runner: Timed(noise: 0.01, slow: 1.5), fp32: "light", int8: "light8").adopted, "not faster")
    }
}

final class BundledInt8Tests: XCTestCase {
    /// The files the app ships are the pinned bytes.
    func testBundledRewritesMatchThePins() throws {
        let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Resources/Int8")
        for pin in Int8Variants.pinned.values {
            XCTAssertTrue(Int8Variants.matches(folder.appendingPathComponent("int8c-\(pin.model).onnx"), pin), pin.model)
        }
        XCTAssertTrue(Int8Variants.matches(folder.appendingPathComponent("int8c-light_decoder.onnx"), Int8Variants.light8))
    }
}
