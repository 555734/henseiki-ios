import Foundation

/// Private, bounded, complete-WAV cache of whole readings (as in the Android app). Voice, model and settings changes
/// produce different keys, so a found file is the audio the reading would generate.
public final class SynthesisCache {
    public static let recipe = "irodori-mf-rf-euler-ios-v1"
    /// Speed-first decodes with the light decoder, so its waveforms differ from the original decoder's.
    public static let lightRecipe = "irodori-light-decoder-v37-ios-v1"

    private let directory: URL
    private let maxBytes: Int
    private let maxEntries: Int
    private let lock = NSLock()

    public init(directory: URL, maxBytes: Int = 128 * 1024 * 1024, maxEntries: Int = 20) {
        self.directory = directory; self.maxBytes = maxBytes; self.maxEntries = maxEntries
    }

    /// Length-prefixed fields, so no two different field lists hash alike (arbitrary user text included).
    static func framed(_ fields: [String]) -> String { fields.map { "\($0.utf8.count):\($0)" }.joined() }

    /// The pack's verified manifest and its files' sizes and dates.
    public static func modelIdentity(profile: ModelProfile, modelDirectory: URL) -> String {
        let receipt = (try? String(contentsOf: modelDirectory.appendingPathComponent("manifest.ok"), encoding: .utf8)) ?? "none"
        let records = ModelPack.files.sorted().map { name -> String in
            let attributes = try? FileManager.default.attributesOfItem(atPath: modelDirectory.appendingPathComponent(name).path)
            let size = (attributes?[.size] as? NSNumber)?.int64Value ?? 0
            let date = Int64(((attributes?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0) * 1000)
            return "\(name):\(size):\(date)"
        }.joined(separator: "|")
        return SHA256Hasher.hex(of: Data("\(profile.rawValue)|\(receipt)|\(records)".utf8))
    }

    public static func voiceHash(_ voice: URL) throws -> String { try SHA256Hasher.hex(ofFile: voice) }

    public static func key(text: String, voiceHash: String, modelIdentity: String, steps: Int, settings: String,
                           recipe: String = recipe) -> String {
        SHA256Hasher.hex(of: Data(framed([recipe, text, voiceHash, modelIdentity, String(steps), settings]).utf8))
    }

    public static func isCompleteWave(_ url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        let length = Int(handle.seekToEndOfFile())
        guard length > 44 else { return false }
        handle.seek(toFileOffset: 0)
        let h = [UInt8](handle.readData(ofLength: 44))
        guard h.count == 44 else { return false }
        func u16(_ o: Int) -> Int { Int(h[o]) | Int(h[o + 1]) << 8 }
        func u32(_ o: Int) -> Int { u16(o) | u16(o + 2) << 16 }
        func tag(_ o: Int, _ s: String) -> Bool { Array(h[o..<(o + s.utf8.count)]) == Array(s.utf8) }
        return tag(0, "RIFF") && tag(8, "WAVEfmt ") && tag(36, "data") && u16(20) == 1 && u16(22) == 1 &&
            u32(24) == AudioDsp.sampleRate && u16(34) == 16 && u32(40) == length - 44 && u32(4) == length - 8
    }

    private func target(_ key: String) -> URL {
        precondition(key.count == 64 && key.allSatisfy { $0.isHexDigit && !$0.isUppercase })
        return directory.appendingPathComponent("\(key).wav")
    }

    private func touch(_ url: URL) {
        try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)
    }

    public func find(_ key: String) -> URL? {
        lock.lock(); defer { lock.unlock() }
        let file = target(key)
        guard FileManager.default.fileExists(atPath: file.path) else { return nil }
        guard Self.isCompleteWave(file) else {
            try? FileManager.default.removeItem(at: file)
            try? FileManager.default.removeItem(at: SentenceTimeline.file(file))
            return nil
        }
        touch(file)
        return file
    }

    /// Moves the complete WAV [source] into the cache (a file larger than the cache stays where it is).
    @discardableResult
    public func store(_ key: String, source: URL) throws -> URL {
        lock.lock(); defer { lock.unlock() }
        guard Self.isCompleteWave(source) else { throw EngineError.message("未完了の音声は再利用できません") }
        let size = ((try? FileManager.default.attributesOfItem(atPath: source.path)[.size]) as? NSNumber)?.intValue ?? 0
        if size > maxBytes { return source }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let destination = target(key)
        try? FileManager.default.removeItem(at: SentenceTimeline.file(destination))
        try? FileManager.default.removeItem(at: destination)
        try FileManager.default.moveItem(at: source, to: destination)
        touch(destination)
        prune(keep: destination, extension: "wav", maxBytes: maxBytes, maxEntries: maxEntries, directory: directory) {
            try? FileManager.default.removeItem(at: SentenceTimeline.file($0))
        }
        return destination
    }

    public func clear() { lock.lock(); try? FileManager.default.removeItem(at: directory); lock.unlock() }
}

/// Removes the oldest files with [extension] in [directory] (never [keep]) until at most [maxEntries] files and
/// [maxBytes] bytes remain.
func prune(keep: URL, extension ext: String, maxBytes: Int, maxEntries: Int, directory: URL, removed: (URL) -> Void = { _ in }) {
    let keys: [URLResourceKey] = [.contentModificationDateKey, .fileSizeKey]
    var files = ((try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: keys)) ?? [])
        .filter { $0.pathExtension == ext }
        .map { url -> (URL, Date, Int) in
            let values = try? url.resourceValues(forKeys: Set(keys))
            return (url, values?.contentModificationDate ?? .distantPast, values?.fileSize ?? 0)
        }
        .sorted { $0.1 < $1.1 }
    var total = files.reduce(0) { $0 + $1.2 }
    while files.count > maxEntries || total > maxBytes {
        guard let index = files.firstIndex(where: { $0.0.standardizedFileURL != keep.standardizedFileURL }) else { break }
        let (url, _, size) = files.remove(at: index)
        if (try? FileManager.default.removeItem(at: url)) != nil { total -= size; removed(url) }
    }
}
