import Foundation

/// Irodori-TTS v5 PDD2 on irodori-cpu (the app's Native/irodori): the Android app's speed-first standard since its
/// build 119 (docs/IRODORI_V5_ENGINE.md there). irodori-cpu makes each sentence's latent; the app's light decoder makes
/// the audio. It runs where the model (1.76 GB, downloaded once from Hugging Face and checked against its SHA-256) is
/// ready and the voice in use has its enrolment latent ([saveLatent], kept for every registration from iOS 1.1 on);
/// otherwise speed-first runs v4.1 as before. Quality-first is unchanged.
public enum IrodoriV5 {
    /// The model (MIT), pinned to a revision and checked against its SHA-256 before use.
    public static let modelRepository = "sakasegawa/Irodori-TTS-v5-Small-PDD-2step-GGUF"
    public static let modelRevision = "e74afc94f947742e59ffbbcd85f5ce6c851b72a5"
    public static let modelFileName = "Irodori-TTS-1.3B-PDD-2step-v5-Q8_0.gguf"
    public static let modelSize: Int64 = 1_759_669_920
    public static let modelSha256 = "de80a83609274d9808ea59ddcafdf5ec6208b5e7c73aa273493a7b4250f59976"
    public static var modelURL: URL { URL(string: "https://huggingface.co/\(modelRepository)/resolve/\(modelRevision)/\(modelFileName)")! }
    public static let directoryName = "irodori-v5-pdd2"

    /// irodori-cpu's commit in Native/irodori (with the app's latent-only change).
    public static let runtime = "irodori-cpu-37305ce-vc1"
    /// The audio and sentence keys of v5 readings (the Android app's, v2: the voice from the first 30 s of its latent).
    public static let lightSignature = "v5-pdd2-light-v2"
    public static var signature: String { "/\(lightSignature):\(modelSha256.prefix(12))" }

    /// At most this much enrolment latent is kept.
    public static let maxLatentSeconds = 120
    /// The speed-first standard makes the voice from the first 30 s of the enrolment latent (the Android app's build 131).
    public static let lightReferenceSeconds = 30
    public static let latentDim = 32

    /// The enrolment latent frames the voice is made from: the model's limit, and at most [lightReferenceSeconds].
    public static func referenceFrames(maxReferenceSeconds: Double, sampleRate: Int, hop: Int) -> Int {
        let most = Int(ceil(maxReferenceSeconds * Double(sampleRate) / Double(hop)))
        return min(most, Int((Double(lightReferenceSeconds) * (Double(sampleRate) / Double(hop))).rounded()))
    }

    // MARK: - the model file

    public static func modelFile(root: URL) -> URL { root.appendingPathComponent(directoryName, isDirectory: true).appendingPathComponent(modelFileName) }
    private static func receipt(root: URL) -> URL { root.appendingPathComponent(directoryName, isDirectory: true).appendingPathComponent(modelFileName + ".verified") }

    private static func receiptText(_ file: URL) -> String? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: file.path),
              let modified = attributes[.modificationDate] as? Date else { return nil }
        return "\(modelSize):\(modelSha256):\(Int64(modified.timeIntervalSince1970 * 1000))"
    }

    /// The model is there, complete, and was checked against [modelSha256] after its download (and not changed since).
    public static func modelReady(root: URL) -> Bool {
        let file = modelFile(root: root)
        guard let size = (try? FileManager.default.attributesOfItem(atPath: file.path)[.size]) as? NSNumber, size.int64Value == modelSize,
              let expected = receiptText(file) else { return false }
        return (try? String(contentsOf: receipt(root: root), encoding: .utf8)) == expected
    }

    /// Checks a downloaded model against its size and SHA-256 and remembers the result; throws when it does not match.
    public static func verify(root: URL, shouldStop: () -> Bool = { false }) throws {
        let file = modelFile(root: root)
        let size = ((try? FileManager.default.attributesOfItem(atPath: file.path)[.size]) as? NSNumber)?.int64Value ?? -1
        guard size == modelSize else { throw EngineError.message("v5モデルの大きさが合いません（\(size) バイト）") }
        guard try SHA256Hasher.hex(ofFile: file, shouldStop: shouldStop) == modelSha256 else {
            try? FileManager.default.removeItem(at: file)
            throw EngineError.message("v5モデルの内容が確認できませんでした。もう一度ダウンロードしてください")
        }
        guard let text = receiptText(file) else { throw EngineError.message("v5モデルを確認できませんでした") }
        try text.write(to: receipt(root: root), atomically: true, encoding: .utf8)
    }

    public static func deleteModel(root: URL) { try? FileManager.default.removeItem(at: root.appendingPathComponent(directoryName, isDirectory: true)) }

    // MARK: - the voice's enrolment latent

    /// Enrolment latents are kept apart from the voices, under the SHA-256 of the voice file made from the same
    /// recordings, so every way of switching voices finds the right one, or none.
    public static func latentDirectory(root: URL) -> URL { root.appendingPathComponent("voice-latents", isDirectory: true) }

    public static func latentFile(root: URL, voiceData: Data) -> URL {
        latentDirectory(root: root).appendingPathComponent(SHA256Hasher.hex(of: voiceData) + ".latent")
    }

    /// The enrolment latent of the voice file [voiceFile], or nil when none was kept for it.
    public static func latent(root: URL, voiceFile: URL) -> [Float]? {
        guard let data = try? Data(contentsOf: voiceFile) else { return nil }
        return readLatent(latentFile(root: root, voiceData: data))
    }

    public static func hasLatent(root: URL, voiceFile: URL) -> Bool {
        guard let data = try? Data(contentsOf: voiceFile) else { return false }
        return FileManager.default.fileExists(atPath: latentFile(root: root, voiceData: data).path)
    }

    /// The same format as the Android app's (big-endian: "V5LT", version 1, frames, dimension, floats).
    public static func encodeLatent(_ latent: [Float]) throws -> Data {
        guard !latent.isEmpty, latent.count % latentDim == 0 else { throw EngineError.message("潜在表現の形が不正です") }
        var data = Data(capacity: 16 + latent.count * 4)
        func be32(_ v: UInt32) { var x = v.bigEndian; withUnsafeBytes(of: &x) { data.append(contentsOf: $0) } }
        be32(magic); be32(1); be32(UInt32(latent.count / latentDim)); be32(UInt32(latentDim))
        for v in latent { be32(v.bitPattern) }
        return data
    }

    public static func decodeLatent(_ data: Data) -> [Float]? {
        let bytes = [UInt8](data)
        guard bytes.count >= 16 else { return nil }
        func be32(_ offset: Int) -> UInt32 {
            (UInt32(bytes[offset]) << 24) | (UInt32(bytes[offset + 1]) << 16) | (UInt32(bytes[offset + 2]) << 8) | UInt32(bytes[offset + 3])
        }
        let frames = Int(be32(8)), dim = Int(be32(12))
        guard be32(0) == magic, be32(4) == 1, dim == latentDim, frames >= 1, frames <= maxLatentSeconds * AudioDsp.sampleRate / hop + 1,
              bytes.count == 16 + frames * dim * 4 else { return nil }
        return (0..<(frames * dim)).map { Float(bitPattern: be32(16 + $0 * 4)) }
    }

    public static func readLatent(_ file: URL) -> [Float]? { (try? Data(contentsOf: file)).flatMap(decodeLatent) }

    public static func saveLatent(root: URL, voiceData: Data, latent: [Float]) throws {
        try FileManager.default.createDirectory(at: latentDirectory(root: root), withIntermediateDirectories: true)
        try encodeLatent(latent).write(to: latentFile(root: root, voiceData: voiceData), options: .atomic)
    }

    /// Removes the latents of voices that no longer exist (a deleted voice's latent goes with it).
    public static func prune(root: URL, keepVoiceShas: Set<String>) {
        let directory = latentDirectory(root: root)
        for file in (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? [] {
            let name = file.lastPathComponent
            let sha = name.hasSuffix(".latent") ? String(name.dropLast(".latent".count)) : name
            if !keepVoiceShas.contains(sha) { try? FileManager.default.removeItem(at: file) }
        }
    }

    private static let magic: UInt32 = 0x5635_4c54 // "V5LT"

    /// What keeps v5 from running now (nil when it can run).
    public static func blocker(speedFirst: Bool, bridge: Bool, modelReady: Bool, hasLatent: Bool) -> String? {
        if !speedFirst { return "速さ優先のときだけ使います（今は質優先）" }
        if !bridge { return "この端末では新しいエンジンを使えません" }
        if !modelReady { return "新しいエンジンのデータ（約1.76 GB）がまだありません" }
        if !hasLatent { return "いまの声には新しいエンジン用の情報がありません。声を登録し直すと使えます" }
        return nil
    }
}

/// Makes a sentence's latent [frames x 32] for the light decoder (irodori-cpu in the app; a stand-in in the tests).
public protocol LatentSource: AnyObject {
    func latent(text: String, seed: Int64, cancelled: () -> Bool) throws -> (latent: [Float], frames: Int)
}
