import Foundation
import UIKit
import VoiceCloneCore

/// What the engine runs with: the model files, the decoder and the 8-bit graphs (as in the Android app's EngineSettings).
struct EngineConfig: Equatable {
    var directory: URL
    var flow: FlowKind
    var threads: Int
    var lowMemory: Bool
    /// Speed-first: the bundled light decoder.
    var lightDecoder: URL?
    /// The 8-bit rewrites in use (model -> file).
    var int8: [String: URL] = [:]
    /// The light decoder's 8-bit graph, when the on-device check adopted it.
    var light8: URL?
    /// v5 (the Android app's speed-first standard): irodori-cpu's model and the voice's enrolment latent, when both are ready.
    var v5Model: URL?
    var v5Latent: URL?

    /// The part the ONNX Runtime engine depends on (the v5 voice changes without reloading it).
    var ortPart: EngineConfig { var c = self; c.v5Latent = nil; return c }

    func modelURL(_ graph: String) -> URL {
        if graph == IrodoriEngine.lightDecoderGraph { return light8 ?? lightDecoder ?? directory.appendingPathComponent("dacvae_decode.onnx") }
        if let file = int8[graph] { return file }
        return directory.appendingPathComponent("\(graph).onnx")
    }
}

/// Chooses the settings for this device and the mode (AutoSettings), prepares the 8-bit graphs and runs the one-time light8
/// check. Everything here is read or written off the main thread, on the engine queue.
final class SpeedSetup {
    static let int8Marker = ".int8c-loaded"
    private let defaults: UserDefaults

    /// Where the v5 model and the voices' latents are, and the voice in use (set by the app).
    var v5Root: URL?
    var voiceFile: URL?

    init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    /// irodori-cpu is built for 64-bit ARM (every iPhone this app runs on, and Apple silicon simulators).
    static var v5Bridge: Bool {
        #if arch(arm64)
        return true
        #else
        return false
        #endif
    }

    /// What keeps speed-first from running on v5 now (nil when it runs on v5).
    var v5Blocker: String? {
        guard let root = v5Root, let voice = voiceFile else { return "準備中" }
        return IrodoriV5.blocker(speedFirst: choice.speedFirst, bridge: Self.v5Bridge && Self.bundledLightDecoder != nil,
                                 modelReady: IrodoriV5.modelReady(root: root), hasLatent: IrodoriV5.hasLatent(root: root, voiceFile: voice))
    }

    /// irodori-cpu's own memory-saving mode where the device has less memory (about 0.1 GB instead of 1 GB, slower).
    static var v5LowMemory: Bool { totalMemory < 5_500_000_000 }

    static var bundledLightDecoder: URL? { Bundle.main.url(forResource: "light_decoder", withExtension: "onnx") }
    static var bundledLight8: URL? { Bundle.main.url(forResource: "int8c-light_decoder", withExtension: "onnx") }
    static func bundledInt8(_ model: String) -> URL? { Bundle.main.url(forResource: "int8c-\(model)", withExtension: "onnx") }

    static var totalMemory: UInt64 {
        #if DEBUG
        if let demo = ProcessInfo.processInfo.environment["DEMO_MEMORY"].flatMap(UInt64.init) { return demo }
        #endif
        return ProcessInfo.processInfo.physicalMemory
    }
    static var cpus: Int {
        #if DEBUG
        if let demo = ProcessInfo.processInfo.environment["DEMO_CPUS"].flatMap(Int.init) { return demo }
        #endif
        return ProcessInfo.processInfo.activeProcessorCount
    }

    /// The model name of this device, such as "iPhone15,2".
    static var deviceModel: String {
        #if targetEnvironment(simulator)
        if let model = ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"] { return model }
        #endif
        var info = utsname(); uname(&info)
        return withUnsafeBytes(of: &info.machine) { raw in String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self) }
    }

    /// Speed-first unless the user chose quality-first (as in the Android app, the default is speed-first).
    var speedRequested: Bool {
        get { defaults.object(forKey: "speed_mode") as? Bool ?? true }
        set { defaults.set(newValue, forKey: "speed_mode") }
    }

    var choice: AutoSettings.Choice {
        AutoSettings.choose(totalMemory: Self.totalMemory, cpus: Self.cpus, speedRequested: speedRequested, lightDecoder: Self.bundledLightDecoder != nil)
    }

    func steps(_ profile: ModelProfile) -> Int { AutoSettings.steps(profile, speedFirst: choice.speedFirst) }

    /// The verified light8 result for this device and runtime, if it was checked.
    private var light8Key: String { "light8|\(Int8Variants.light8.sha256)|ort-1.31.1|\(Self.deviceModel)" }
    var light8Adopted: Bool? { defaults.object(forKey: light8Key) as? Bool }

    /// The configuration for [profile]: the 8-bit graphs are prepared here (copied and verified once).
    func config(profile: ModelProfile, directory: URL) -> EngineConfig {
        let choice = self.choice
        var config = EngineConfig(directory: directory, flow: profile.flow, threads: choice.threads, lowMemory: choice.lowMemory)
        guard choice.speedFirst else { return config }
        config.lightDecoder = Self.bundledLightDecoder
        if v5Blocker == nil, let root = v5Root, let voice = voiceFile, let data = try? Data(contentsOf: voice) {
            config.v5Model = IrodoriV5.modelFile(root: root)
            config.v5Latent = IrodoriV5.latentFile(root: root, voiceData: data)
        }
        if AutoSettings.int8(profile, speedFirst: true) {
            let prepared = Int8Variants.prepare(modelDirectory: directory, bundled: Self.bundledInt8)
            if prepared.files.count == Int8Variants.models.count, loads(prepared.files, directory: directory) { config.int8 = prepared.files }
            if light8Adopted == true, let light8 = Self.bundledLight8, Int8Variants.matches(light8, Int8Variants.light8) { config.light8 = light8 }
        }
        return config
    }

    /// Opens each 8-bit graph once per pack and runtime (as in the Android app's verifyLoads).
    private func loads(_ files: [String: URL], directory: URL) -> Bool {
        let marker = directory.appendingPathComponent(Self.int8Marker)
        // [prepare] checked every file against its pin, so names and sizes identify them here
        let sizes = files.keys.sorted().map { model -> String in
            let size = ((try? FileManager.default.attributesOfItem(atPath: files[model]!.path)[.size]) as? NSNumber)?.intValue ?? 0
            return "\(model)=\(size)"
        }
        let expected = "\(Int8Variants.version)|ort-1.31.1|" + sizes.joined(separator: ",")
        if (try? String(contentsOf: marker, encoding: .utf8)) == expected { return true }
        do {
            let runner = try OrtRunner(modelURL: { files[$0] ?? directory.appendingPathComponent("\($0).onnx") }, threads: 2)
            for model in files.keys.sorted() { try runner.open(model); runner.release(model) }
        } catch { return false }
        try? expected.write(to: marker, atomically: true, encoding: .utf8)
        return true
    }

    /// Runs the light8 check once (speed-first with the MF mixed8 model only) and remembers the result.
    func checkLight8IfNeeded(profile: ModelProfile, cancelled: () -> Bool) {
        guard choice.speedFirst, AutoSettings.int8(profile, speedFirst: true), light8Adopted == nil,
              let light = Self.bundledLightDecoder, let light8 = Self.bundledLight8, Int8Variants.matches(light8, Int8Variants.light8) else { return }
        do {
            let runner = try OrtRunner(modelURL: { $0 == "light8" ? light8 : light }, threads: choice.threads)
            let result = try Light8Check.measure(runner: runner, fp32: IrodoriEngine.lightDecoderGraph, int8: "light8", cancelled: cancelled)
            defaults.set(result.adopted, forKey: light8Key)
            defaults.set(String(format: "SNR %.1f dB・%.0f ms → %.0f ms", result.snrDb, result.fp32Ms, result.int8Ms), forKey: light8Key + "|detail")
        } catch {
            // not decided: checked again next time (a cancelled check is not a result)
        }
    }

    /// One line for the settings screen.
    func describe(profile: ModelProfile) -> String {
        let choice = self.choice
        return AutoSettings.describe(model: Self.deviceModel, memory: Self.totalMemory, cpus: Self.cpus, choice: choice,
                                     steps: steps(profile), int8Used: AutoSettings.int8(profile, speedFirst: choice.speedFirst))
    }

    /// Everything here that shapes the waveform (part of the audio cache and sentence keys).
    func signature(_ config: EngineConfig) -> String {
        var parts = ["lowmem=\(config.lowMemory)"]
        if config.lightDecoder != nil { parts.append(SynthesisCache.lightRecipe) }
        if !config.int8.isEmpty { parts.append(Int8Variants.version) }
        if config.light8 != nil { parts.append("light8") }
        return parts.joined(separator: "/") + (config.v5Model != nil ? IrodoriV5.signature : "")
    }

    func recipe(_ config: EngineConfig) -> String { config.lightDecoder != nil ? SynthesisCache.lightRecipe : SynthesisCache.recipe }
}
