import Foundation

/// Where each sentence of a generated reading is in its WAV, kept next to the audio as "<wav>.sentences.json"
/// (the same format as the Android app, build 109). The player shows the sentence being heard and can make one sentence
/// again: with the same text another take (another seed), with changed text (e.g. a reading written in kana) that text.
public struct SentenceTimeline: Equatable {
    /// [start] and [end] in samples of the WAV; [seed] is the seed the sentence's audio was made with.
    public struct Sentence: Equatable {
        public var text: String
        public var seed: Int64
        public var start: Int
        public var end: Int
        public init(text: String, seed: Int64, start: Int, end: Int) { self.text = text; self.seed = seed; self.start = start; self.end = end }
    }

    public var profile: String
    public var steps: Int
    public var voice: String
    public var sentences: [Sentence]

    public init(profile: String, steps: Int, voice: String, sentences: [Sentence]) {
        self.profile = profile; self.steps = steps; self.voice = voice; self.sentences = sentences
    }

    /// The seed step for another take of the same text.
    public static let remakeSeedStep: Int64 = 1000

    /// The sentence playing at [ms], or nil outside every sentence.
    public func at(ms: Int) -> Int? {
        let sample = ms * AudioDsp.sampleRate / 1000
        if let index = sentences.firstIndex(where: { sample >= $0.start && sample < $0.end }) { return index }
        return sentences.indices.last { sample >= sentences[$0].start }
    }

    /// The whole text as it was read.
    public var text: String { sentences.map(\.text).joined() }

    public func json() -> Data {
        let object: [String: Any] = [
            "version": 1, "profile": profile, "steps": steps, "voice": voice,
            "sentences": sentences.map { ["text": $0.text, "seed": $0.seed, "start": $0.start, "end": $0.end] as [String: Any] },
        ]
        return (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data()
    }

    public static func file(_ wav: URL) -> URL { URL(fileURLWithPath: wav.path + ".sentences.json") }

    /// The timeline of [wav] (a WAV, or a library FLAC), only if it fits its audio.
    public static func read(_ wav: URL) -> SentenceTimeline? {
        guard let data = try? Data(contentsOf: file(wav)),
              let j = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              (j["version"] as? NSNumber)?.intValue == 1,
              let profile = j["profile"] as? String, let steps = (j["steps"] as? NSNumber)?.intValue,
              let voice = j["voice"] as? String, let list = j["sentences"] as? [[String: Any]] else { return nil }
        var sentences = [Sentence]()
        for s in list {
            guard let text = s["text"] as? String, let seed = (s["seed"] as? NSNumber)?.int64Value,
                  let start = (s["start"] as? NSNumber)?.intValue, let end = (s["end"] as? NSNumber)?.intValue else { return nil }
            sentences.append(Sentence(text: text, seed: seed, start: start, end: end))
        }
        // a WAV's samples from its length, a library FLAC's from its STREAMINFO
        let samples = Int(Flac.samples(wav) ?? -1)
        guard let first = sentences.first, let last = sentences.last, first.start == 0, last.end == samples,
              zip(sentences, sentences.dropFirst()).allSatisfy({ $0.end == $1.start }) else { return nil }
        return SentenceTimeline(profile: profile, steps: steps, voice: voice, sentences: sentences)
    }

    public static func write(_ wav: URL, _ timeline: SentenceTimeline) throws {
        try timeline.json().write(to: file(wav), options: .atomic)
    }

    /// A copy of [source] (a [WavFileWriter] WAV) in [target] whose sentence [index] is [audio] instead; returns its
    /// timeline (the later sentences move by the change of length).
    public static func splice(source: URL, timeline: SentenceTimeline, index: Int, text: String, seed: Int64, audio: [Float],
                              target: URL) throws -> SentenceTimeline {
        let old = timeline.sentences[index]
        try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        let part = URL(fileURLWithPath: target.path + ".part")
        defer { try? FileManager.default.removeItem(at: part) }
        let input = try FileHandle(forReadingFrom: source)
        defer { try? input.close() }
        let total = Int(input.seekToEndOfFile() - 44) / 2
        let writer = try WavFileWriter(url: part)
        func copy(_ from: Int, _ to: Int) {
            var at = from
            while at < to {
                let count = min(to - at, AudioDsp.sampleRate)
                input.seek(toFileOffset: UInt64(44 + at * 2))
                writer.appendPCM(input.readData(ofLength: count * 2))
                at += count
            }
        }
        copy(0, old.start)
        try writer.append(audio)
        copy(old.end, total)
        try writer.close()
        try? FileManager.default.removeItem(at: target)
        try FileManager.default.moveItem(at: part, to: target)
        let shift = audio.count - (old.end - old.start)
        var result = timeline
        result.sentences = timeline.sentences.enumerated().map { i, s in
            if i < index { return s }
            if i == index { return Sentence(text: text, seed: seed, start: s.start, end: s.start + audio.count) }
            return Sentence(text: s.text, seed: s.seed, start: s.start + shift, end: s.end + shift)
        }
        try write(target, result)
        return result
    }
}

/// Where the user stopped listening to each audio: saved when playback pauses or stops (and every few seconds while
/// it plays), used when the same audio is played again, cleared when it was heard to the end. The latest [max] are kept.
/// A reading listened to while it is generated is kept under its session until it is finished ([move]).
public final class PlaybackPositions {
    public static let max = 20
    /// Not resumed so close to the start or the end that resuming would not help.
    static let marginMs = 1500
    private let defaults: UserDefaults
    private let key = "playback_positions"
    private let now: () -> Date

    public init(defaults: UserDefaults = .standard, now: @escaping () -> Date = Date.init) { self.defaults = defaults; self.now = now }

    private var entries: [String: [String: Double]] {
        get { defaults.dictionary(forKey: key) as? [String: [String: Double]] ?? [:] }
        set { defaults.set(newValue, forKey: key) }
    }

    public func save(_ id: String, ms: Int, durationMs: Int) {
        if ms < Self.marginMs || (durationMs > 0 && ms > durationMs - Self.marginMs) { clear(id); return }
        var all = entries
        all[id] = ["ms": Double(ms), "at": now().timeIntervalSince1970]
        let older = all.filter { $0.key != id }.sorted { ($0.value["at"] ?? 0) > ($1.value["at"] ?? 0) }
        for entry in older.dropFirst(Self.max - 1) { all[entry.key] = nil }
        entries = all
    }

    public func get(_ id: String) -> Int? { entries[id]?["ms"].map { Int($0) } }
    public func clear(_ id: String) { var all = entries; all[id] = nil; entries = all }
    public var count: Int { entries.count }

    /// A reading finished: its position goes with it to the file it is kept in.
    public func move(from: String, to: String) {
        var all = entries
        guard let value = all[from] else { return }
        all[from] = nil; all[to] = value
        entries = all
    }

    public static func liveKey(_ id: String) -> String { "live:\(id)" }
}
