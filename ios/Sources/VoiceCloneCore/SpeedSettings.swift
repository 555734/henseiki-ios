import Foundation

/// Automatic settings (ported from Android build 106+): the user chooses only speed-first or quality-first; everything
/// else follows from this device and the mode.
public enum AutoSettings {
    /// "4 GB" devices report about 3.6-3.9 GB: below this one model part is kept in memory at a time.
    public static let memorySavingBelow: UInt64 = 4_500_000_000
    /// Steps of MF mixed8 in quality-first mode (Android quality bench: 8 instead of 4 steps read better, similarity
    /// not lower). Speed-first keeps the model's 4 steps.
    public static let qualityMFSteps = 8

    public struct Choice: Equatable {
        public let speedFirst: Bool
        public let threads: Int
        public let lowMemory: Bool
        /// Generate the finished sentences ahead while the user types.
        public let prefetch: Bool
    }

    /// [lightDecoder]: the app contains the light decoder (speed-first needs it).
    public static func choose(totalMemory: UInt64, cpus: Int, speedRequested: Bool, lightDecoder: Bool) -> Choice {
        let lowMemory = totalMemory > 0 && totalMemory < memorySavingBelow
        return Choice(speedFirst: speedRequested && lightDecoder, threads: max(2, cpus - 2), lowMemory: lowMemory, prefetch: !lowMemory)
    }

    /// The step count for [profile]: the model's standard, more in quality-first only where measured better.
    public static func steps(_ profile: ModelProfile, speedFirst: Bool) -> Int {
        profile == .mfMixed8 && !speedFirst ? qualityMFSteps : profile.defaultSteps
    }

    /// 8-bit integer computation: speed-first with the MF mixed8 model only (the graphs it was checked on).
    public static func int8(_ profile: ModelProfile, speedFirst: Bool) -> Bool { speedFirst && profile == .mfMixed8 }

    /// Part of the audio cache and sentence keys: everything here that shapes the waveform.
    public static func signature(_ choice: Choice, profile: ModelProfile, int8Used: Bool, light8Used: Bool) -> String {
        var parts = ["lowmem=\(choice.lowMemory)"]
        if choice.speedFirst { parts.append(SynthesisCache.lightRecipe) }
        if int8Used { parts.append(Int8Variants.version) }
        if light8Used { parts.append("light8") }
        return parts.joined(separator: "/")
    }

    public static func recipe(_ choice: Choice) -> String { choice.speedFirst ? SynthesisCache.lightRecipe : SynthesisCache.recipe }

    /// One line for the settings screen: what this device runs with, chosen automatically.
    public static func describe(model: String, memory: UInt64, cpus: Int, choice: Choice, steps: Int, int8Used: Bool) -> String {
        var parts = ["標準・軽量モデル", "生成\(steps)回"]
        if choice.speedFirst { parts.append("軽量の音声変換") }
        if int8Used { parts.append("8bit整数計算") }
        parts.append(choice.lowMemory ? "メモリ節約" : "先読み生成")
        parts.append("準リアルタイム再生")
        let gb = memory > 0 ? String(format: "・メモリ %.1f GB", Double(memory) / 1e9) : ""
        return "この端末（\(model)\(gb)・CPU \(cpus)）に合わせて自動で設定：" + parts.joined(separator: "・")
    }
}

/// Int8 compute for speed-first (as in the Android app): the four 8-bit graphs of the MF mixed8 pack with accuracy_level 4.
/// The rewritten graphs are small files (their weights are read from the installed model files) made and checked on a
/// desktop; the app ships them byte-identical to Android's pins and copies them into the pack folder as
/// ".int8c-<model>.onnx". The installed model files are never changed.
public enum Int8Variants {
    /// Part of the audio cache / sentence key.
    public static let version = "int8c-v2"
    public static let models = ["text_encoder", "duration", "context_kv", "dit_step"]

    public struct Pin: Equatable { public let model: String; public let sha256: String; public let bytes: Int }

    /// Source SHA-256 (pack manifest) -> the rewrite (Android Int8Variants.PINNED).
    public static let pinned: [String: Pin] = [
        "60618d0b6ff54634945abb374934752ffc30b4511c1a447659e1252b68445236": Pin(model: "text_encoder", sha256: "495f2ce72dd1c3094ceacdfd00d1bdbaa89e8ed4ae37840b2fb18c0c29363adb", bytes: 1070766),
        "be935432f04b2fe3b51d17375c4af66910ed078dc3257ba8424d32219ea4b04c": Pin(model: "duration", sha256: "d6b85c0118109c4822ef34eb90a9108956a879553ff5cc575ce82333fcfab15e", bytes: 66380),
        "78a296d429aa22ec62f590f96e0bbd601a99aaf260e94b14c3efc6ce7a0dce5c": Pin(model: "context_kv", sha256: "ccd5876c96b79e4dc0474be7e07e4979bdd025a018c4aac6bae80495a12d269d", bytes: 130119),
        "5cd4fb62de25d236367c2d78e10517063e5f81a8e845e9a0d61d7b2d974d291e": Pin(model: "dit_step", sha256: "0ed8e8994f8d1dcaec3b668b0580dce5f279686585c169cc11c9c50664463d54", bytes: 1127049),
    ]

    /// The light decoder (v37) and its 8-bit rewrite, which reads its other weights from "light_decoder.onnx" next to it.
    public static let lightDecoderSha256 = "d48deee5c0648335b782fee340b2d0cb7bb297a0286cb5a678baad783b300132"
    public static let light8 = Pin(model: "light_decoder", sha256: "ee73942c794081d1dd4302be5166f060c609e81c93641a73ddc989b2b0589c38", bytes: 37154668)

    public static func file(_ modelDirectory: URL, _ model: String) -> URL { modelDirectory.appendingPathComponent(".int8c-\(model).onnx") }

    /// The pack manifest's SHA-256 of [model], when its file has the listed size.
    static func sourceSha256(_ modelDirectory: URL, _ model: String) -> String? {
        guard let data = try? Data(contentsOf: modelDirectory.appendingPathComponent("manifest.json")),
              let j = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let files = j["files"] as? [[String: Any]],
              let entry = files.first(where: { $0["name"] as? String == "\(model).onnx" }),
              let sha = entry["sha256"] as? String, let size = (entry["size"] as? NSNumber)?.int64Value else { return nil }
        let actual = ((try? FileManager.default.attributesOfItem(atPath: modelDirectory.appendingPathComponent("\(model).onnx").path)[.size]) as? NSNumber)?.int64Value
        return actual == size ? sha : nil
    }

    public struct Prepared { public let files: [String: URL]; public let reason: String }

    /// Puts the four rewrites into [modelDirectory] from [bundled] (model -> shipped file), all or none.
    public static func prepare(modelDirectory: URL, bundled: (String) -> URL?) -> Prepared {
        var files = [String: URL]()
        for model in models {
            guard let source = sourceSha256(modelDirectory, model), let pin = pinned[source], pin.model == model else {
                return Prepared(files: [:], reason: "このモデルは対象外")
            }
            let target = file(modelDirectory, model)
            if !matches(target, pin) {
                guard let shipped = bundled(model), matches(shipped, pin) else { return Prepared(files: [:], reason: "8bit用のファイルがありません") }
                let part = modelDirectory.appendingPathComponent(".int8c-\(model).onnx.part")
                try? FileManager.default.removeItem(at: part)
                do {
                    try FileManager.default.copyItem(at: shipped, to: part)
                    try? FileManager.default.removeItem(at: target)
                    try FileManager.default.moveItem(at: part, to: target)
                } catch {
                    try? FileManager.default.removeItem(at: part)
                    return Prepared(files: [:], reason: "保存できません")
                }
                guard matches(target, pin) else { return Prepared(files: [:], reason: "検証値と一致しません") }
            }
            files[model] = target
        }
        return Prepared(files: files, reason: "")
    }

    public static func matches(_ url: URL, _ pin: Pin) -> Bool {
        let size = ((try? FileManager.default.attributesOfItem(atPath: url.path)[.size]) as? NSNumber)?.intValue
        return size == pin.bytes && (try? SHA256Hasher.hex(ofFile: url)) == pin.sha256
    }
}

/// The one-time check of the light decoder's 8-bit graph (as in the Android app): used only when its output is close to
/// the FP32 light decoder's (at least 25 dB) and it is clearly faster here (median of 5 alternating runs below 0.9x).
public enum Light8Check {
    public static let frames = 41
    public static let runs = 5
    public static let minimumSnrDb = 25.0
    public static let faster = 0.9

    public struct Result: Equatable {
        public let adopted: Bool
        public let snrDb: Double
        public let fp32Ms: Double
        public let int8Ms: Double
    }

    /// A probe latent (as Android: java.util.Random(1234).nextGaussian() * 0.4).
    public static func probe(frames: Int = frames) -> [Float] {
        var random = JavaRandom(seed: 1234)
        return (0..<(frames * latentSize)).map { _ in Float(random.nextGaussian() * 0.4) }
    }

    public static func snrDb(_ output: [Float], _ reference: [Float]) -> Double {
        var signal = 0.0, error = 0.0
        for i in reference.indices {
            signal += Double(reference[i]) * Double(reference[i])
            let d = Double(output[i]) - Double(reference[i]); error += d * d
        }
        return error == 0 ? .infinity : 10 * log10(max(signal, 1e-30) / error)
    }

    /// Runs [fp32] and [int8] (graph names of [runner]) on the probe: an untimed warm-up of each, then alternating runs.
    public static func measure(runner: GraphRunner, fp32: String, int8: String, cancelled: () -> Bool = { false }) throws -> Result {
        let z = probe()
        func timed(_ graph: String) throws -> ([Float], Double) {
            if cancelled() { throw EngineError.cancelled }
            let start = Date()
            let out = try runner.run(graph, inputs: ["latent": .float(z, [1, frames, latentSize])])
            guard let y = out.first?.tensor.floats else { throw EngineError.message("\(graph) の出力がありません") }
            return (y, Date().timeIntervalSince(start) * 1000)
        }
        let reference = try timed(fp32).0
        let warm = try timed(int8).0
        guard warm.count == reference.count else { return Result(adopted: false, snrDb: -.infinity, fp32Ms: 0, int8Ms: 0) }
        let snr = snrDb(warm, reference)
        var before = [Double](), after = [Double]()
        for _ in 0..<runs { before.append(try timed(fp32).1); after.append(try timed(int8).1) }
        func median(_ v: [Double]) -> Double { v.sorted()[v.count / 2] }
        let adopted = snr >= minimumSnrDb && median(after) < median(before) * faster
        return Result(adopted: adopted, snrDb: snr, fp32Ms: median(before), int8Ms: median(after))
    }
}
