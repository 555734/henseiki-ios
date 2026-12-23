import Foundation
import VoiceCloneCore

/// irodori-cpu (Native/irodori, Apache-2.0) through its C bridge: Irodori-TTS v5 PDD2 makes each sentence's latent in
/// a voice made from the enrolment latent, for the light decoder ([IrodoriV5], the Android app's `IrodoriCpu`). Used on
/// the engine queue only; [cancel] from any thread.
final class IrodoriCpu: LatentSource {
    struct Info { let sampleRate: Int, hop: Int, latentDim: Int, maxReferenceSeconds: Double, threads: Int, kernels: String }

    private var handle: OpaquePointer?
    let info: Info
    /// The voice irodori-cpu holds: its reference latent's size and contents hash.
    private var voiceKey: (Int, Int)?

    init(model: URL, threads: Int, lowMemory: Bool) throws {
        var error = [CChar](repeating: 0, count: 512)
        guard let opened = irodori_open(model.path, Int32(threads), lowMemory ? 1 : 0, &error, Int32(error.count)) else {
            throw EngineError.message("新しいエンジンを開けませんでした（\(String(cString: error))）")
        }
        handle = opened
        var rate: Int32 = 0, hop: Int32 = 0, dim: Int32 = 0, used: Int32 = 0
        var reference = 0.0
        var kernels = [CChar](repeating: 0, count: 256)
        irodori_info(opened, &rate, &hop, &dim, &reference, &used, &kernels, Int32(kernels.count))
        info = Info(sampleRate: Int(rate), hop: Int(hop), latentDim: Int(dim), maxReferenceSeconds: reference, threads: Int(used),
                    kernels: String(cString: kernels))
    }

    deinit { if let handle { irodori_close(handle) } }

    func cancel() { if let handle { irodori_cancel(handle) } }

    /// The voice from [full] (the enrolment latent), from its first 30 s (made again only when it changes).
    func useVoice(_ full: [Float], cancelled: () -> Bool) throws {
        let most = IrodoriV5.referenceFrames(maxReferenceSeconds: info.maxReferenceSeconds, sampleRate: info.sampleRate, hop: info.hop)
        let latent = full.count / IrodoriV5.latentDim > most ? Array(full.prefix(most * IrodoriV5.latentDim)) : full
        var hasher = Hasher()
        latent.withUnsafeBytes { hasher.combine(bytes: $0) }
        let key = (latent.count, hasher.finalize())
        if let voiceKey, voiceKey == key { return }
        voiceKey = nil
        if cancelled() { throw EngineError.cancelled }
        var error = [CChar](repeating: 0, count: 512)
        let status = latent.withUnsafeBufferPointer { irodori_set_voice(handle, $0.baseAddress, Int64($0.count), &error, Int32(error.count)) }
        try check(status, error)
        voiceKey = key
    }

    func latent(text: String, seed: Int64, cancelled: () -> Bool) throws -> (latent: [Float], frames: Int) {
        if cancelled() { throw EngineError.cancelled }
        var error = [CChar](repeating: 0, count: 512)
        var out: UnsafeMutablePointer<Float>?
        var frames: Int32 = 0
        var cut: Int64 = 0
        // a watcher turns the app's stop into irodori-cpu's (the call runs on this thread); it ends before this returns
        let status: Int32 = withoutActuallyEscaping(cancelled) { cancelled in
            let done = DispatchSemaphore(value: 0), finished = DispatchSemaphore(value: 0)
            let handle = self.handle
            let watcher = Thread {
                while done.wait(timeout: .now() + .milliseconds(20)) == .timedOut {
                    if cancelled() { if let handle { irodori_cancel(handle) }; done.wait(); break }
                }
                finished.signal()
            }
            watcher.start()
            let status = irodori_latent(handle, text, UInt64(bitPattern: seed), &out, &frames, &cut, &error, Int32(error.count))
            done.signal()
            finished.wait()
            return status
        }
        defer { irodori_free(out) }
        try check(status, error)
        guard let out, frames > 0 else { throw EngineError.cancelled }
        return (Array(UnsafeBufferPointer(start: out, count: Int(frames) * info.latentDim)), Int(frames))
    }

    private func check(_ status: Int32, _ error: [CChar]) throws {
        if status == 1 { throw EngineError.cancelled }
        if status != 0 { throw EngineError.message("新しいエンジンで音声を作れませんでした（\(String(cString: error))）") }
    }
}
