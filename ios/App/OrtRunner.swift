import Foundation
#if canImport(COnnxRuntime)
import COnnxRuntime  // Linux check build; the app gets the C API from its bridging header
#endif
import VoiceCloneCore

/// Thin wrapper over the ONNX Runtime C API (the official iOS framework from Microsoft's NuGet package).
enum Ort {
    static let api: OrtApi = OrtGetApiBase()!.pointee.GetApi!(UInt32(ORT_API_VERSION))!.pointee

    static func check(_ status: OpaquePointer?) throws {
        guard let status else { return }
        let message = String(cString: api.GetErrorMessage!(status)!)
        api.ReleaseStatus!(status)
        throw EngineError.message("ONNX Runtime: \(message)")
    }

    static let allocator: UnsafeMutablePointer<OrtAllocator> = {
        var out: UnsafeMutablePointer<OrtAllocator>?
        try! check(api.GetAllocatorWithDefaultOptions!(&out))
        return out!
    }()

    static let cpuMemory: OpaquePointer = {
        var out: OpaquePointer?
        try! check(api.CreateCpuMemoryInfo!(OrtArenaAllocator, OrtMemTypeDefault, &out))
        return out!
    }()
}

/// Runs the model graphs with ONNX Runtime (CPU). One session per graph, created on first use.
final class OrtRunner: GraphRunner {
    private final class Session {
        let handle: OpaquePointer
        let inputNames: [String]
        let outputNames: [String]
        init(handle: OpaquePointer, inputNames: [String], outputNames: [String]) {
            self.handle = handle; self.inputNames = inputNames; self.outputNames = outputNames
        }
        deinit { Ort.api.ReleaseSession!(handle) }
    }

    private let env: OpaquePointer
    private let modelURL: (String) -> URL
    private let threads: Int
    private var sessions = [String: Session]()
    private let lock = NSLock()
    private var cancelRequested = false

    convenience init(directory: URL, threads: Int = max(2, ProcessInfo.processInfo.activeProcessorCount - 2)) throws {
        try self.init(modelURL: { directory.appendingPathComponent("\($0).onnx") }, threads: threads)
    }

    /// [modelURL] gives the file of each graph, so a graph can come from the app bundle instead of the pack.
    init(modelURL: @escaping (String) -> URL, threads: Int = max(2, ProcessInfo.processInfo.activeProcessorCount - 2)) throws {
        var created: OpaquePointer?
        try Ort.check(Ort.api.CreateEnv!(ORT_LOGGING_LEVEL_WARNING, "VoiceClone", &created))
        env = created!
        self.modelURL = modelURL
        self.threads = threads
    }

    deinit {
        lock.lock(); sessions.removeAll(); lock.unlock()
        Ort.api.ReleaseEnv!(env)
    }

    /// Opens a graph now (used to check that every graph of a downloaded pack can be loaded on this device).
    func open(_ name: String) throws { _ = try session(name) }

    private func session(_ name: String) throws -> Session {
        lock.lock(); defer { lock.unlock() }
        if let existing = sessions[name] { return existing }
        var options: OpaquePointer?
        try Ort.check(Ort.api.CreateSessionOptions!(&options))
        defer { Ort.api.ReleaseSessionOptions!(options) }
        try Ort.check(Ort.api.SetIntraOpNumThreads!(options, Int32(threads)))
        try Ort.check(Ort.api.SetSessionGraphOptimizationLevel!(options, ORT_ENABLE_ALL))
        // the voice encoder runs on recordings of many lengths: without the arena its memory does not keep growing
        // (the Android app's build 136; the computation and its output are the same)
        if name == "dacvae_encode" { try Ort.check(Ort.api.DisableCpuMemArena!(options)) }
        var handle: OpaquePointer?
        try Ort.check(Ort.api.CreateSession!(env, modelURL(name).path, options, &handle))
        let created = Session(handle: handle!,
                              inputNames: try Self.names(handle!, input: true),
                              outputNames: try Self.names(handle!, input: false))
        sessions[name] = created
        return created
    }

    private static func names(_ session: OpaquePointer, input: Bool) throws -> [String] {
        var count = 0
        try Ort.check(input ? Ort.api.SessionGetInputCount!(session, &count) : Ort.api.SessionGetOutputCount!(session, &count))
        return try (0..<count).map { index in
            var raw: UnsafeMutablePointer<CChar>?
            try Ort.check(input ? Ort.api.SessionGetInputName!(session, index, Ort.allocator, &raw)
                                : Ort.api.SessionGetOutputName!(session, index, Ort.allocator, &raw))
            defer { _ = Ort.api.AllocatorFree!(Ort.allocator, raw) }
            return String(cString: raw!)
        }
    }

    func run(_ graph: String, inputs: [String: Tensor]) throws -> [NamedTensor] {
        if cancelRequested { throw EngineError.cancelled }
        let session = try self.session(graph)
        // Buffers stay alive until the run returns; ONNX Runtime reads them in place.
        var buffers = [UnsafeMutableRawPointer]()
        var values = [OpaquePointer?]()
        defer {
            values.forEach { Ort.api.ReleaseValue!($0) }
            buffers.forEach { $0.deallocate() }
        }
        var feedNames = [String]()
        for name in session.inputNames {
            guard let tensor = inputs[name] else { continue }
            let (buffer, value) = try makeValue(tensor)
            buffers.append(buffer); values.append(value); feedNames.append(name)
        }
        var outputs = [OpaquePointer?](repeating: nil, count: session.outputNames.count)
        defer { outputs.forEach { Ort.api.ReleaseValue!($0) } }
        try withCStrings(feedNames) { inNames in
            try withCStrings(session.outputNames) { outNames in
                try values.withUnsafeBufferPointer { inValues in
                    try outputs.withUnsafeMutableBufferPointer { outValues in
                        try Ort.check(Ort.api.Run!(session.handle, nil, inNames, inValues.baseAddress, feedNames.count,
                                                  outNames, session.outputNames.count, outValues.baseAddress))
                    }
                }
            }
        }
        return try zip(session.outputNames, outputs).map { name, value in
            guard let value else { throw EngineError.message("モデルの出力 \(name) が見つかりません") }
            return NamedTensor(name: name, tensor: try makeTensor(value))
        }
    }

    func release(_ graph: String) {
        lock.lock(); sessions[graph] = nil; lock.unlock()
    }

    func cancel() { cancelRequested = true }
    func resetCancel() { cancelRequested = false }

    private func makeValue(_ tensor: Tensor) throws -> (UnsafeMutableRawPointer, OpaquePointer?) {
        let shape = tensor.shape.map { Int64($0) }
        let type: ONNXTensorElementDataType
        let byteCount: Int
        let buffer: UnsafeMutableRawPointer
        if tensor.isInt64 {
            type = ONNX_TENSOR_ELEMENT_DATA_TYPE_INT64
            byteCount = tensor.ints.count * MemoryLayout<Int64>.size
            buffer = .allocate(byteCount: max(byteCount, 1), alignment: MemoryLayout<Int64>.alignment)
            tensor.ints.withUnsafeBytes { if let base = $0.baseAddress { buffer.copyMemory(from: base, byteCount: byteCount) } }
        } else {
            type = ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT
            byteCount = tensor.floats.count * MemoryLayout<Float>.size
            buffer = .allocate(byteCount: max(byteCount, 1), alignment: MemoryLayout<Float>.alignment)
            tensor.floats.withUnsafeBytes { if let base = $0.baseAddress { buffer.copyMemory(from: base, byteCount: byteCount) } }
        }
        var value: OpaquePointer?
        do {
            try shape.withUnsafeBufferPointer { dims in
                try Ort.check(Ort.api.CreateTensorWithDataAsOrtValue!(Ort.cpuMemory, buffer, byteCount, dims.baseAddress,
                                                                     shape.count, type, &value))
            }
        } catch {
            buffer.deallocate()
            throw error
        }
        return (buffer, value)
    }

    private func makeTensor(_ value: OpaquePointer) throws -> Tensor {
        var info: OpaquePointer?
        try Ort.check(Ort.api.GetTensorTypeAndShape!(value, &info))
        defer { Ort.api.ReleaseTensorTypeAndShapeInfo!(info) }
        var type = ONNX_TENSOR_ELEMENT_DATA_TYPE_UNDEFINED
        try Ort.check(Ort.api.GetTensorElementType!(info, &type))
        var rank = 0
        try Ort.check(Ort.api.GetDimensionsCount!(info, &rank))
        var dims = [Int64](repeating: 0, count: rank)
        try Ort.check(Ort.api.GetDimensions!(info, &dims, rank))
        var count = 0
        try Ort.check(Ort.api.GetTensorShapeElementCount!(info, &count))
        var raw: UnsafeMutableRawPointer?
        try Ort.check(Ort.api.GetTensorMutableData!(value, &raw))
        let shape = dims.map { Int($0) }
        switch type {
        case ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT:
            guard count > 0, let raw else { return .float([], shape) }
            return .float(Array(UnsafeBufferPointer(start: raw.assumingMemoryBound(to: Float.self), count: count)), shape)
        case ONNX_TENSOR_ELEMENT_DATA_TYPE_INT64:
            guard count > 0, let raw else { return .int64([], shape) }
            return .int64(Array(UnsafeBufferPointer(start: raw.assumingMemoryBound(to: Int64.self), count: count)), shape)
        default:
            throw EngineError.message("対応していないモデルの出力形式です")
        }
    }
}

/// Calls [body] with a C array of NUL-terminated copies of [strings], valid only during the call.
private func withCStrings<T>(_ strings: [String], _ body: (UnsafePointer<UnsafePointer<CChar>?>?) throws -> T) rethrows -> T {
    let copies = strings.map { UnsafePointer<CChar>(strdup($0)) }
    defer { copies.forEach { free(UnsafeMutablePointer(mutating: $0)) } }
    return try copies.withUnsafeBufferPointer { try body($0.baseAddress) }
}

/// Owns the engine and runs all model work on one background queue, so the screens never wait for it.
final class EngineHost {
    private let queue = DispatchQueue(label: "com.voiceclone.engine", qos: .userInitiated)
    private var runner: OrtRunner?
    private var engine: IrodoriEngine?
    private var loaded: EngineConfig?
    /// v5: irodori-cpu, opened once per model and threads (its voice follows the configuration's latent).
    private var v5: IrodoriCpu?
    private var v5Key: String?
    private var v5LatentFile: URL?
    private var v5Latent: [Float]?

    /// Runs [work] on the engine queue with an engine for the configuration [config] gives (loaded on first use and
    /// whenever the configuration changes). [config] itself runs on the engine queue (it may prepare files).
    func run<T>(config: @escaping () throws -> EngineConfig, _ work: @escaping (IrodoriEngine, OrtRunner, EngineConfig) throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                do {
                    let wanted = try config()
                    if self.engine == nil || self.loaded?.ortPart != wanted.ortPart {
                        self.engine = nil; self.runner = nil; self.loaded = nil
                        let runner = try OrtRunner(modelURL: wanted.modelURL, threads: wanted.threads)
                        let tokenizer = try UnigramTokenizer.load(wanted.directory.appendingPathComponent("tokenizer.json"))
                        self.runner = runner
                        self.engine = IrodoriEngine(runner: runner, tokenizer: tokenizer, flow: wanted.flow, lowMemory: wanted.lowMemory,
                                                    lightDecoder: wanted.lightDecoder != nil)
                    }
                    self.loaded = wanted
                    self.runner?.resetCancel()
                    try self.prepareV5(wanted)
                    continuation.resume(returning: try work(self.engine!, self.runner!, wanted))
                } catch { continuation.resume(throwing: error) }
            }
        }
    }

    /// Runs [work] on the engine queue without an engine (one-time checks that open their own sessions).
    func runPlain<T>(_ work: @escaping () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { do { continuation.resume(returning: try work()) } catch { continuation.resume(throwing: error) } }
        }
    }

    /// On the engine queue: irodori-cpu for [config]'s v5 model with its voice, or none.
    private func prepareV5(_ config: EngineConfig) throws {
        guard let model = config.v5Model, let latentFile = config.v5Latent else {
            engine?.latentSource = nil
            return
        }
        let low = config.lowMemory || SpeedSetup.v5LowMemory
        let key = "\(model.path)|\(config.threads)|\(low)"
        if v5 == nil || v5Key != key {
            v5 = nil
            v5 = try IrodoriCpu(model: model, threads: config.threads, lowMemory: low)
            v5Key = key
        }
        if v5LatentFile != latentFile || v5Latent == nil {
            guard let latent = IrodoriV5.readLatent(latentFile) else { throw EngineError.message("声の情報を読み込めませんでした。声を登録し直してください") }
            v5Latent = latent; v5LatentFile = latentFile
        }
        try v5!.useVoice(v5Latent!, cancelled: { false })
        engine?.latentSource = v5
    }

    /// Stops the work in progress. Safe to call from any thread.
    func cancel() { runner?.cancel(); v5?.cancel() }

    func unload() { queue.async { self.engine = nil; self.runner = nil; self.loaded = nil; self.v5 = nil; self.v5Key = nil } }
}
