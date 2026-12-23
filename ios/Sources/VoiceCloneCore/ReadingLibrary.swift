import Foundation

/// A reading's name (the Android app's `ReadingName`, build 123; the user: 「生成した音声のファイル名は、文章の最初の1文だけで
/// いい／年月日やvoicecloneなどの文字は不要」): its first sentence, for the library, the players and the saved file.
public enum ReadingName {
    /// The longest file name kept, in UTF-8 bytes without the extension (room for " (2)" and ".wav" within 255).
    public static let maxFileBytes = 200
    /// For a reading without any text.
    public static let untitled = "読み上げ"

    /// The first sentence of [text] as it is read out, on one line; "" without one.
    public static func firstSentence(_ text: String) -> String {
        guard let first = TextPrep.splitSentences(text).first else { return "" }
        return first.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ").trimmingCharacters(in: .whitespaces)
    }

    /// A reading's title: its first sentence, cut to [max] characters with "…" when longer; [untitled] without text.
    public static func title(_ text: String, max: Int = ReadingLibrary.maxTitle) -> String {
        let sentence = firstSentence(text)
        if sentence.isEmpty { return untitled }
        let scalars = Array(sentence.unicodeScalars)
        if scalars.count <= max { return sentence }
        return String(String.UnicodeScalarView(scalars.prefix(max - 1))) + "…"
    }

    /// The file name for a reading called [name]: the characters a file name cannot hold written full-width, control
    /// characters left out, no full stop before the extension, cut (with "…") to [maxFileBytes].
    public static func file(_ name: String, extension ext: String = "wav") -> String {
        let map: [Character: Character] = ["\\": "＼", "/": "／", ":": "：", "*": "＊", "?": "？", "\"": "”", "<": "＜", ">": "＞", "|": "｜"]
        var base = name.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        base = String(base.map { map[$0] ?? $0 })
        base = String(String.UnicodeScalarView(base.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }))
            .trimmingCharacters(in: .whitespaces)
        while let last = base.last, "。．. ".contains(last) { base.removeLast() }
        while let first = base.first, ". ".contains(first) { base.removeFirst() }
        if base.utf8.count > maxFileBytes {
            var kept = "", bytes = 0
            for scalar in base.unicodeScalars {
                let size = String(scalar).utf8.count
                if bytes + size > maxFileBytes - 3 { break }
                bytes += size; kept.unicodeScalars.append(scalar)
            }
            base = kept.trimmingCharacters(in: .whitespaces) + "…"
        }
        return (base.isEmpty ? untitled : base) + "." + ext
    }

    /// The file name for a reading of [text] (its first sentence).
    public static func fileFor(text: String, extension ext: String = "wav") -> String { file(firstSentence(text), extension: ext) }
}

/// Every finished reading, kept until the user deletes it (the Android app's `ReadingLibrary`, build 122). The audio
/// cache ([SynthesisCache]) keeps only the latest WAVs for reuse; the library keeps its own lossless copy ([Flac]) with
/// the text, the sentence timeline, a title the user can change, the "listen later" mark and bookmarks with notes.
///
/// Files in [directory]: `index.json` (the entries, newest first), `<id>.flac`, `<id>.flac.sentences.json` and `<id>.txt`.
public final class ReadingLibrary {
    public struct Bookmark: Equatable {
        public var ms: Int
        public var note: String
        public var created: Int64
        public init(ms: Int, note: String, created: Int64) { self.ms = ms; self.note = note; self.created = created }
    }

    public struct Entry: Equatable, Identifiable {
        public var id: String
        public var title: String
        public var created: Int64
        public var durationMs: Int
        public var bytes: Int64
        public var voice: String
        public var key: String?
        public var later: Bool
        public var bookmarks: [Bookmark]
    }

    public static let maxTitle = 60
    public static let maxNote = 200
    public static let maxBookmarks = 200
    public static let imported = "以前の読み上げ"

    public let directory: URL
    private static let lock = NSRecursiveLock()

    public init(directory: URL) { self.directory = directory }

    private func locked<T>(_ body: () throws -> T) rethrows -> T { Self.lock.lock(); defer { Self.lock.unlock() }; return try body() }

    public func list() -> [Entry] { locked { load() }.sorted { $0.created > $1.created } }
    public func find(_ id: String) -> Entry? { list().first { $0.id == id } }
    public func byKey(_ key: String) -> Entry? { list().first { $0.key == key } }
    public func byAudio(_ url: URL) -> Entry? { list().first { audio($0).standardizedFileURL == url.standardizedFileURL } }
    public func audio(_ entry: Entry) -> URL { directory.appendingPathComponent("\(entry.id).flac") }
    public func text(_ entry: Entry) -> String { (try? String(contentsOf: directory.appendingPathComponent("\(entry.id).txt"), encoding: .utf8)) ?? "" }
    public func timeline(_ entry: Entry) -> SentenceTimeline? { SentenceTimeline.read(audio(entry)) }
    public func totalBytes() -> Int64 { list().reduce(0) { $0 + $1.bytes } }

    /// Entries whose title or text holds every word of [query] (case, width and kana kind ignored); all for a blank query.
    public func search(_ query: String, in entries: [Entry]? = nil, text: ((Entry) -> String)? = nil) -> [Entry] {
        let all = entries ?? list()
        let words = Self.normalize(query).split(whereSeparator: { $0.isWhitespace }).map(String.init)
        if words.isEmpty { return all }
        let read = text ?? { self.text($0) }
        return all.filter { entry in
            let hay = Self.normalize(entry.title + "\n" + read(entry))
            return words.allSatisfy { hay.contains($0) }
        }
    }

    /// Adds the finished reading [wav] with its [text] and sentence [timeline]. A reading of the same cache [key] (so the
    /// same audio) is not added twice: the existing entry comes first again.
    @discardableResult
    public func add(wav: URL, text: String, voice: String, key: String?, timeline: SentenceTimeline?,
                    now: Int64 = Int64(Date().timeIntervalSince1970 * 1000), cancelled: () -> Bool = { false }) throws -> Entry {
        try locked { () throws -> Entry in
            if let key, let existing = byKey(key) { return touch(existing.id, now: now) ?? existing }
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let id = newId(now)
            let flac = directory.appendingPathComponent("\(id).flac")
            let part = directory.appendingPathComponent("\(id).flac.part")
            defer { try? FileManager.default.removeItem(at: part) }
            try Flac.encode(wav: wav, flac: part, cancelled: cancelled)
            try FileManager.default.moveItem(at: part, to: flac)
            try Data(text.utf8).write(to: directory.appendingPathComponent("\(id).txt"), options: .atomic)
            if let timeline { try? SentenceTimeline.write(flac, timeline) }
            let entry = Entry(id: id, title: Self.defaultTitle(text), created: now, durationMs: (try? Flac.info(flac).durationMs) ?? 0,
                              bytes: Self.size(flac), voice: String(voice.prefix(Self.maxTitle)), key: key, later: false, bookmarks: [])
            save([entry] + load().filter { $0.id != id })
            return entry
        }
    }

    /// The entry's audio becomes [wav] (a sentence made again) with its [timeline] and [text].
    @discardableResult
    public func replaceAudio(_ id: String, wav: URL, text: String, timeline: SentenceTimeline?) throws -> Entry? {
        try locked { () throws -> Entry? in
            guard let entry = find(id) else { return nil }
            let flac = audio(entry)
            let part = directory.appendingPathComponent("\(id).flac.part")
            defer { try? FileManager.default.removeItem(at: part) }
            try Flac.encode(wav: wav, flac: part)
            try? FileManager.default.removeItem(at: SentenceTimeline.file(flac))
            try? FileManager.default.removeItem(at: flac)
            try FileManager.default.moveItem(at: part, to: flac)
            try Data(text.utf8).write(to: directory.appendingPathComponent("\(id).txt"), options: .atomic)
            if let timeline { try? SentenceTimeline.write(flac, timeline) }
            // another audio: its cache key no longer describes it
            return update(id) { $0.durationMs = (try? Flac.info(flac).durationMs) ?? 0; $0.bytes = Self.size(flac); $0.key = nil }
        }
    }

    @discardableResult
    public func rename(_ id: String, to title: String) -> Entry? {
        let clean = String(title.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ").prefix(Self.maxTitle))
        if clean.isEmpty { return nil }
        return update(id) { $0.title = clean }
    }

    @discardableResult
    public func setLater(_ id: String, _ later: Bool) -> Entry? { update(id) { $0.later = later } }

    @discardableResult
    public func addBookmark(_ id: String, ms: Int, note: String, now: Int64 = Int64(Date().timeIntervalSince1970 * 1000)) -> Entry? {
        update(id) { e in
            let mark = Bookmark(ms: min(max(0, ms), e.durationMs), note: String(note.trimmingCharacters(in: .whitespacesAndNewlines).prefix(Self.maxNote)), created: now)
            e.bookmarks = Array((e.bookmarks + [mark]).sorted { $0.ms < $1.ms }.prefix(Self.maxBookmarks))
        }
    }

    @discardableResult
    public func editBookmark(_ id: String, index: Int, note: String) -> Entry? {
        update(id) { e in
            guard e.bookmarks.indices.contains(index) else { return }
            e.bookmarks[index].note = String(note.trimmingCharacters(in: .whitespacesAndNewlines).prefix(Self.maxNote))
        }
    }

    @discardableResult
    public func removeBookmark(_ id: String, index: Int) -> Entry? {
        update(id) { e in if e.bookmarks.indices.contains(index) { e.bookmarks.remove(at: index) } }
    }

    /// Deletes the entry and its files; true when it existed.
    @discardableResult
    public func delete(_ id: String) -> Bool {
        locked { () -> Bool in
            let entries = load()
            guard let entry = entries.first(where: { $0.id == id }) else { return false }
            save(entries.filter { $0.id != id })
            let flac = audio(entry)
            for url in [SentenceTimeline.file(flac), flac, directory.appendingPathComponent("\(id).txt")] { try? FileManager.default.removeItem(at: url) }
            return true
        }
    }

    public func clear() { locked { () -> Void in try? FileManager.default.removeItem(at: directory) } }

    private func touch(_ id: String, now: Int64) -> Entry? {
        locked { () -> Entry? in
            var entries = load()
            guard let index = entries.firstIndex(where: { $0.id == id }) else { return nil }
            var moved = entries.remove(at: index)
            moved.created = now
            save([moved] + entries)
            return moved
        }
    }

    private func update(_ id: String, _ change: (inout Entry) -> Void) -> Entry? {
        locked { () -> Entry? in
            var entries = load()
            guard let index = entries.firstIndex(where: { $0.id == id }) else { return nil }
            change(&entries[index])
            save(entries)
            return entries[index]
        }
    }

    private var indexFile: URL { directory.appendingPathComponent("index.json") }

    private func load() -> [Entry] {
        guard let data = try? Data(contentsOf: indexFile),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let list = root["entries"] as? [[String: Any]] else { return [] }
        return list.compactMap { j -> Entry? in
            guard let id = j["id"] as? String, let title = j["title"] as? String,
                  let created = (j["created"] as? NSNumber)?.int64Value, let duration = (j["duration_ms"] as? NSNumber)?.intValue,
                  let bytes = (j["bytes"] as? NSNumber)?.int64Value else { return nil }
            let marks = (j["bookmarks"] as? [[String: Any]] ?? []).map { b in
                Bookmark(ms: (b["ms"] as? NSNumber)?.intValue ?? 0, note: b["note"] as? String ?? "", created: (b["created"] as? NSNumber)?.int64Value ?? 0)
            }
            let key = (j["key"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            return Entry(id: id, title: title, created: created, durationMs: duration, bytes: bytes, voice: j["voice"] as? String ?? "",
                         key: key, later: (j["later"] as? NSNumber)?.boolValue ?? false, bookmarks: marks)
        }.filter { FileManager.default.fileExists(atPath: audio($0).path) }
    }

    private func save(_ entries: [Entry]) {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let list: [[String: Any]] = entries.map { e in
            ["id": e.id, "title": e.title, "created": e.created, "duration_ms": e.durationMs, "bytes": e.bytes, "voice": e.voice,
             "key": e.key ?? "", "later": e.later,
             "bookmarks": e.bookmarks.map { ["ms": $0.ms, "note": $0.note, "created": $0.created] as [String: Any] }]
        }
        if let data = try? JSONSerialization.data(withJSONObject: ["version": 1, "entries": list], options: [.sortedKeys]) {
            try? data.write(to: indexFile, options: .atomic)
        }
    }

    private func newId(_ now: Int64) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd_HHmmss"
        let stamp = formatter.string(from: Date(timeIntervalSince1970: Double(now) / 1000))
        var id: String
        repeat { id = "r_\(stamp)_" + String(format: "%04x", Int.random(in: 0..<0x10000)) }
        while FileManager.default.fileExists(atPath: directory.appendingPathComponent("\(id).flac").path)
        return id
    }

    private static func size(_ url: URL) -> Int64 {
        ((try? FileManager.default.attributesOfItem(atPath: url.path)[.size]) as? NSNumber)?.int64Value ?? 0
    }

    /// The first sentence of the text (the Android app's build 123 title).
    public static func defaultTitle(_ text: String) -> String { ReadingName.title(text) }

    /// Letters compared without case and width (全角/半角), and katakana as hiragana.
    public static func normalize(_ s: String) -> String {
        let folded = s.precomposedStringWithCompatibilityMapping.lowercased()
        return String(String.UnicodeScalarView(folded.unicodeScalars.map { scalar in
            (0x30A1...0x30F6).contains(scalar.value) ? Unicode.Scalar(scalar.value - 0x60)! : scalar
        }))
    }

    /// Once (the first start of a version with the library): the readings already in the audio cache are copied in, with
    /// their text where a sentence timeline gives it, oldest first so the newest comes first. Returns how many were added.
    @discardableResult
    public static func importCache(_ library: ReadingLibrary, cache: URL, lastAudio: URL?, lastText: String?, cancelled: () -> Bool = { false }) -> Int {
        let keys: [URLResourceKey] = [.contentModificationDateKey]
        let waves = ((try? FileManager.default.contentsOfDirectory(at: cache, includingPropertiesForKeys: keys)) ?? [])
            .filter { $0.pathExtension == "wav" && $0.deletingPathExtension().lastPathComponent.count == 64 }
            .map { ($0, (try? $0.resourceValues(forKeys: Set(keys)).contentModificationDate) ?? .distantPast) }
            .sorted { $0.1 < $1.1 }
        var added = 0
        for (wav, date) in waves {
            if cancelled() { break }
            let key = wav.deletingPathExtension().lastPathComponent
            guard SynthesisCache.isCompleteWave(wav), library.byKey(key) == nil else { continue }
            let timeline = SentenceTimeline.read(wav)
            let text = timeline?.text ?? (wav.standardizedFileURL == lastAudio?.standardizedFileURL ? lastText ?? "" : "")
            if let entry = try? library.add(wav: wav, text: text, voice: "", key: key, timeline: timeline,
                                            now: Int64(date.timeIntervalSince1970 * 1000), cancelled: cancelled) {
                if text.isEmpty { library.rename(entry.id, to: imported) }
                added += 1
            }
        }
        return added
    }
}

/// Sentence by sentence moves for the player, the lock screen and headphone buttons (the Android app's `PlayerControls`).
public enum PlayerControls {
    /// Back within this much of a sentence's start goes to the sentence before (as music players do with tracks).
    public static let restartMs = 2000
    /// The playback speeds offered (the pitch stays the same).
    public static let speeds: [Double] = [0.75, 1.0, 1.25, 1.5, 1.75, 2.0]
    /// Sleep timer choices in minutes; 0 is "at the end of this sentence".
    public static let sleepMinutes = [15, 30, 45, 60]

    /// Where to go from [positionMs] among sentences starting at [starts] (ms, ascending): [direction] 1 the next
    /// sentence (nil after the last one), -1 the start of this sentence, or of the one before within [restartMs] of it.
    public static func target(starts: [Int], positionMs: Int, direction: Int) -> Int? {
        guard !starts.isEmpty else { return nil }
        let current = max(0, starts.lastIndex { $0 <= positionMs } ?? 0)
        if direction > 0 { return current + 1 < starts.count ? starts[current + 1] : nil }
        if current == 0 || positionMs - starts[current] > restartMs { return starts[current] }
        return starts[current - 1]
    }

    /// The sentence playing at [positionMs], or nil without sentences.
    public static func index(starts: [Int], positionMs: Int) -> Int? {
        guard !starts.isEmpty else { return nil }
        return max(0, starts.lastIndex { $0 <= positionMs } ?? 0)
    }

    public static func startsMs(_ timeline: SentenceTimeline) -> [Int] { timeline.sentences.map { $0.start * 1000 / AudioDsp.sampleRate } }

    /// "At the end of this sentence": where to stop, a little before the next sentence starts (nil after the last one).
    public static func sentenceEndMs(starts: [Int], positionMs: Int) -> Int? {
        guard let next = target(starts: starts, positionMs: positionMs, direction: 1) else { return nil }
        return max(positionMs, next - 150)
    }

    public static func speedLabel(_ speed: Double) -> String {
        speed == speed.rounded() ? String(format: "%.1f倍", speed) : String(format: "%g倍", speed)
    }
}
