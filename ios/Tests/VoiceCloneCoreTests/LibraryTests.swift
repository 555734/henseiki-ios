import XCTest
@testable import VoiceCloneCore

/// Ported from the Android app's FlacTest, ReadingLibraryTest, ReadingNameTest, PlayerControlsTest and EncoderWindowsTest.
final class LibraryTests: XCTestCase {
    private func writeWave(_ url: URL, _ samples: [Int16]) throws {
        let w = try WavFileWriter(url: url)
        var data = Data()
        for v in samples { let u = UInt16(bitPattern: v); data.append(UInt8(u & 0xff)); data.append(UInt8(u >> 8)) }
        w.appendPCM(data)
        try w.close()
    }

    private func roundTrip(_ samples: [Int16], file: StaticString = #filePath, line: UInt = #line) throws -> Int {
        let d = makeTemporaryDirectory()
        let wav = d.appendingPathComponent("a.wav"), flac = d.appendingPathComponent("a.flac"), back = d.appendingPathComponent("b.wav")
        try writeWave(wav, samples)
        try Flac.encode(wav: wav, flac: flac)
        XCTAssertTrue(Flac.isFlac(flac), file: file, line: line)
        XCTAssertEqual(try Flac.info(flac).samples, Int64(samples.count), file: file, line: line)
        XCTAssertEqual(Flac.samples(flac), Int64(samples.count), file: file, line: line)
        try Flac.toWav(flac, back)
        XCTAssertEqual(try Data(contentsOf: back), try Data(contentsOf: wav), "every sample the same", file: file, line: line)
        return ((try FileManager.default.attributesOfItem(atPath: flac.path)[.size]) as? NSNumber)?.intValue ?? 0
    }

    func testMd5KnownValues() {
        XCTAssertEqual(MD5Hasher.hex(of: Data()), "d41d8cd98f00b204e9800998ecf8427e")
        XCTAssertEqual(MD5Hasher.hex(of: Data("abc".utf8)), "900150983cd24fb0d6963f7d28e17f72")
        XCTAssertEqual(MD5Hasher.hex(of: Data(String(repeating: "a", count: 1000).utf8)), "cabe45dcc9ae5b66ba86600cca6b8ba8")
    }

    func testFlacKeepsEverySample() throws {
        XCTAssertLessThan(try roundTrip([Int16](repeating: 0, count: 48000)), 300, "silence is tiny")
        _ = try roundTrip([1234])
        _ = try roundTrip((0..<Flac.block).map { $0 % 2 == 0 ? Int16.max : Int16.min })
        _ = try roundTrip((0..<(Flac.block * 3 + 17)).map { _ in Int16.random(in: Int16.min...Int16.max) })
        // a speech-like signal of 25 s (a sweep with an envelope): much smaller than the WAV
        let speech = (0..<(48000 * 25)).map { i -> Int16 in
            let t = Double(i) / 48000
            return Int16(9000 * sin(2 * .pi * (120 + 80 * sin(t)) * t) * (0.5 + 0.5 * sin(3 * t)))
        }
        XCTAssertLessThan(try roundTrip(speech), 44 + speech.count * 2)
    }

    func testFlacRejectsACorruptedFrame() throws {
        let d = makeTemporaryDirectory()
        let wav = d.appendingPathComponent("a.wav"), flac = d.appendingPathComponent("a.flac")
        try writeWave(wav, (0..<20000).map { Int16(truncatingIfNeeded: $0 * 7) })
        try Flac.encode(wav: wav, flac: flac)
        var bytes = try Data(contentsOf: flac)
        bytes[bytes.count - 40] ^= 0x10
        try bytes.write(to: flac)
        XCTAssertThrowsError(try Flac.toWav(flac, d.appendingPathComponent("b.wav")))
    }

    func testTimelineFitsTheLibraryFlac() throws {
        let d = makeTemporaryDirectory()
        let wav = d.appendingPathComponent("a.wav")
        try writeWave(wav, [Int16](repeating: 5, count: 30000))
        let timeline = SentenceTimeline(profile: "p", steps: 4, voice: "v", sentences: [
            .init(text: "一。", seed: 0, start: 0, end: 10000), .init(text: "二。", seed: 1, start: 10000, end: 30000)])
        let library = ReadingLibrary(directory: d.appendingPathComponent("library"))
        let entry = try library.add(wav: wav, text: "一。二。", voice: "声", key: String(repeating: "a", count: 64), timeline: timeline, now: 1000)
        XCTAssertEqual(library.timeline(entry), timeline)
        XCTAssertEqual(entry.durationMs, 625)
        XCTAssertEqual(entry.title, "一。")
        XCTAssertEqual(library.text(entry), "一。二。")
    }

    func testLibraryAddsOnceRenamesMarksAndDeletes() throws {
        let d = makeTemporaryDirectory()
        let wav = d.appendingPathComponent("a.wav")
        try writeWave(wav, [Int16](repeating: 1, count: 4800))
        let library = ReadingLibrary(directory: d.appendingPathComponent("library"))
        let key = String(repeating: "b", count: 64)
        let first = try library.add(wav: wav, text: "おはようございます。今日は晴れです。", voice: "", key: key, timeline: nil, now: 1000)
        let other = try library.add(wav: wav, text: "カタカナのテスト", voice: "", key: nil, timeline: nil, now: 2000)
        XCTAssertEqual(library.list().map(\.id), [other.id, first.id])
        // the same key comes first again instead of being added twice
        let again = try library.add(wav: wav, text: "おはようございます。今日は晴れです。", voice: "", key: key, timeline: nil, now: 3000)
        XCTAssertEqual(again.id, first.id)
        XCTAssertEqual(library.list().map(\.id), [first.id, other.id])
        XCTAssertEqual(library.rename(first.id, to: "  朝の  あいさつ ")?.title, "朝の あいさつ")
        XCTAssertNil(library.rename(first.id, to: "   "))
        XCTAssertEqual(library.setLater(other.id, true)?.later, true)
        XCTAssertEqual(library.addBookmark(first.id, ms: 50, note: " b ", now: 1)?.bookmarks.map(\.note), ["b"])
        XCTAssertEqual(library.addBookmark(first.id, ms: 10, note: "a", now: 2)?.bookmarks.map(\.ms), [10, 50])
        XCTAssertEqual(library.addBookmark(first.id, ms: 99999, note: "end", now: 3)?.bookmarks.last?.ms, 100)
        XCTAssertEqual(library.editBookmark(first.id, index: 0, note: "あ")?.bookmarks.first?.note, "あ")
        XCTAssertEqual(library.removeBookmark(first.id, index: 0)?.bookmarks.count, 2)
        // search ignores case, width and the kind of kana, and needs every word
        XCTAssertEqual(library.search("かたかな").map(\.id), [other.id])
        XCTAssertEqual(library.search("ＫＡＴＡ").count, 0)
        XCTAssertEqual(library.search("今日 晴れ").map(\.id), [first.id])
        XCTAssertEqual(library.search("今日 雨").count, 0)
        XCTAssertEqual(library.search(" ").count, 2)
        XCTAssertTrue(library.delete(first.id))
        XCTAssertFalse(library.delete(first.id))
        XCTAssertEqual(library.list().map(\.id), [other.id])
        XCTAssertFalse(FileManager.default.fileExists(atPath: library.directory.appendingPathComponent("\(first.id).flac").path))
    }

    func testReadingNamesAreTheFirstSentence() {
        XCTAssertEqual(ReadingName.title("船の中からでは、よく見えません。次の文です。"), "船の中からでは、よく見えません。")
        XCTAssertEqual(ReadingName.title("  "), "読み上げ")
        XCTAssertEqual(ReadingName.title(String(repeating: "あ", count: 80)), String(repeating: "あ", count: 59) + "…")
        XCTAssertEqual(ReadingName.fileFor(text: "こんにちは。"), "こんにちは.wav")
        XCTAssertEqual(ReadingName.file("a/b:c?"), "a／b：c？.wav")
        XCTAssertEqual(ReadingName.file(""), "読み上げ.wav")
        let long = ReadingName.file(String(repeating: "あ", count: 100))
        XCTAssertLessThanOrEqual(long.utf8.count, ReadingName.maxFileBytes + 4)
        XCTAssertTrue(long.hasSuffix("….wav"))
    }

    func testSentenceMovesLikeTrackButtons() {
        let starts = [0, 3000, 7000]
        XCTAssertEqual(PlayerControls.target(starts: starts, positionMs: 1000, direction: 1), 3000)
        XCTAssertNil(PlayerControls.target(starts: starts, positionMs: 7500, direction: 1))
        XCTAssertEqual(PlayerControls.target(starts: starts, positionMs: 6000, direction: -1), 3000)
        XCTAssertEqual(PlayerControls.target(starts: starts, positionMs: 4000, direction: -1), 0, "within 2 s: the one before")
        XCTAssertEqual(PlayerControls.target(starts: starts, positionMs: 500, direction: -1), 0)
        XCTAssertEqual(PlayerControls.index(starts: starts, positionMs: 7000), 2)
        XCTAssertNil(PlayerControls.index(starts: [], positionMs: 0))
        XCTAssertEqual(PlayerControls.sentenceEndMs(starts: starts, positionMs: 1000), 2850)
        XCTAssertEqual(PlayerControls.speedLabel(1.25), "1.25倍")
        XCTAssertEqual(PlayerControls.speedLabel(1), "1.0倍")
    }

    func testEncoderWindowsCoverEveryFrameOnce() {
        let hop = 1920
        XCTAssertEqual(IrodoriEngine.encoderWindows(samples: 300 * hop, hop: hop), [.init(start: 0, end: 300 * hop, keepFrom: 0, keepTo: 300)])
        for frames in [301, 500, 751, 1500, 3000] {
            let windows = IrodoriEngine.encoderWindows(samples: frames * hop, hop: hop)
            var next = 0
            for w in windows {
                XCTAssertEqual(w.start % hop, 0); XCTAssertEqual(w.end % hop, 0)
                XCTAssertLessThanOrEqual(w.end - w.start, (IrodoriEngine.encodeCore + 2 * IrodoriEngine.encodeMargin) * hop)
                XCTAssertEqual(w.start / hop + w.keepFrom, next, "in order, each frame once")
                if w.start > 0 { XCTAssertGreaterThanOrEqual(w.keepFrom, IrodoriEngine.encodeMargin) }
                if w.end < frames * hop { XCTAssertGreaterThanOrEqual(w.end / hop - (w.start / hop + w.keepTo), IrodoriEngine.encodeMargin) }
                next = w.start / hop + w.keepTo
            }
            XCTAssertEqual(next, frames)
        }
    }
}
