import Foundation

/// The audio of single sentences, generated while the user types (or during an earlier reading), kept so that reading
/// the text later plays them instead of generating them again (as in the Android app). A sentence's audio depends only
/// on its text, its position in the text (the noise seed is the sentence number), the voice, the model, the number of
/// steps and the settings that shape the waveform; all of them are in the key. The samples are kept as 32-bit floats.
public final class SentenceStore {
    /// Everything but the sentence and its position: one hash per reading request.
    public struct Context: Equatable { let digest: String }

    public static let version = "sentence-store-v1"
    private static let magic: UInt32 = 0x5643_5331 // "VCS1"

    private let directory: URL
    private let maxBytes: Int
    private let maxEntries: Int
    private let lock = NSLock()

    public init(directory: URL, maxBytes: Int = 96 * 1024 * 1024, maxEntries: Int = 60) {
        self.directory = directory; self.maxBytes = maxBytes; self.maxEntries = maxEntries
    }

    public static func context(voiceHash: String, modelIdentity: String, steps: Int, settings: String, recipe: String) -> Context {
        Context(digest: SHA256Hasher.hex(of: Data(SynthesisCache.framed([version, recipe, voiceHash, modelIdentity, String(steps), settings]).utf8)))
    }

    public static func key(_ context: Context, index: Int, sentence: String) -> String {
        SHA256Hasher.hex(of: Data("\(context.digest)|\(index)|\(sentence.utf8.count):\(sentence)".utf8))
    }

    /// Sentences of [text] that are finished: every sentence except the last one, which may still be typed, unless the
    /// text ends with a sentence end or a line break.
    public static func finishedSentences(_ text: String) -> [String] {
        let sentences = TextPrep.splitSentences(text)
        guard !sentences.isEmpty else { return sentences }
        var end = Substring(text)
        while let last = end.last, last == " " || last == "\t" || last == "\u{3000}" { end = end.dropLast() }
        if let last = end.last, "。！？!?\n".contains(last) { return sentences }
        return Array(sentences.dropLast())
    }

    private func target(_ key: String) -> URL {
        precondition(key.count == 64 && key.allSatisfy { $0.isHexDigit && !$0.isUppercase })
        return directory.appendingPathComponent("\(key).f32")
    }

    public func contains(_ key: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return FileManager.default.fileExists(atPath: target(key).path)
    }

    /// The stored samples, or nil (also for a damaged file, which is removed).
    public func find(_ key: String) -> [Float]? {
        lock.lock(); defer { lock.unlock() }
        let file = target(key)
        guard let data = try? Data(contentsOf: file) else { return nil }
        let samples: [Float]? = data.withUnsafeBytes { raw in
            guard raw.count >= 8, raw.loadUnaligned(fromByteOffset: 0, as: UInt32.self).littleEndian == Self.magic else { return nil }
            let count = Int(raw.loadUnaligned(fromByteOffset: 4, as: UInt32.self).littleEndian)
            guard raw.count == 8 + count * 4 else { return nil }
            return (0..<count).map { Float(bitPattern: raw.loadUnaligned(fromByteOffset: 8 + $0 * 4, as: UInt32.self).littleEndian) }
        }
        guard let samples else { try? FileManager.default.removeItem(at: file); return nil }
        try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: file.path)
        return samples
    }

    public func store(_ key: String, samples: [Float]) throws {
        lock.lock(); defer { lock.unlock() }
        let bytes = 8 + samples.count * 4
        if bytes > maxBytes { return }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var data = Data(capacity: bytes)
        func put(_ value: UInt32) { var le = value.littleEndian; withUnsafeBytes(of: &le) { data.append(contentsOf: $0) } }
        put(Self.magic); put(UInt32(samples.count))
        for sample in samples { put(sample.bitPattern) }
        let destination = target(key)
        try data.write(to: destination, options: .atomic)
        try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: destination.path)
        prune(keep: destination, extension: "f32", maxBytes: maxBytes, maxEntries: maxEntries, directory: directory)
    }

    public func clear() { lock.lock(); try? FileManager.default.removeItem(at: directory); lock.unlock() }
}
