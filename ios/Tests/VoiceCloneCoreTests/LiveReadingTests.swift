import XCTest
@testable import VoiceCloneCore

final class LiveReadingTests: XCTestCase {
    func testClockRoundsUpToFiveSeconds() {
        XCTAssertEqual(LiveReading.clock(0), "0:00")
        XCTAssertEqual(LiveReading.clock(1), "0:05")
        XCTAssertEqual(LiveReading.clock(61), "1:05")
        XCTAssertEqual(LiveReading.clock(-3), "0:00")
    }

    func testCompleteAudioIsReadyAtOnceAndAutoplayEndsAMinuteLater() throws {
        var t = 100.0
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("live-\(UUID().uuidString).wav")
        try AudioDsp.wavData([Float](repeating: 0, count: 4800)).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let reading = LiveReading.complete(id: "a", file: url, title: "t", now: { t })
        XCTAssertTrue(reading.finished); XCTAssertTrue(reading.complete)
        XCTAssertEqual(reading.samples, 4800)
        XCTAssertTrue(reading.ready()); XCTAssertEqual(reading.readyAt, 100)
        XCTAssertEqual(reading.totalSeconds(), 0.1, accuracy: 1e-9)
        XCTAssertTrue(reading.pending); XCTAssertTrue(reading.autoplayAllowed)
        t = 161
        XCTAssertFalse(reading.autoplayAllowed)
        reading.listened = true
        XCTAssertFalse(reading.pending)
        XCTAssertEqual(reading.describe(autoplay: true), "再生中")
    }

    func testAReadingBeingGeneratedWaitsForThePlanner() {
        var t = 0.0
        let sentences = Array(repeating: "今日はよく晴れています。", count: 6)
        let planner = LeadPlanner(sentences: sentences, priorRate: 0.5)
        let reading = LiveReading(id: "b", file: URL(fileURLWithPath: "/nonexistent"), title: "", planner: planner, now: { t })
        planner.begin(now: 0)
        XCTAssertFalse(reading.ready())
        XCTAssertTrue(reading.readyAt.isNaN)
        XCTAssertTrue(reading.describe(autoplay: true).hasPrefix("あと"))
        // generation much faster than playback: ready
        for i in 0..<6 { t += 0.2; planner.finished(index: i, seconds: 3, now: t) }
        XCTAssertTrue(reading.ready())
        XCTAssertFalse(reading.readyAt.isNaN)
    }

    func testSentenceProgressPercent() {
        XCTAssertEqual(SentenceProgress(index: 1, count: 4, stage: .wave, fraction: 1).percent, 49)
        XCTAssertEqual(SentenceProgress(index: 0, count: 4, stage: .text).percent, 0)
        XCTAssertTrue(SentenceProgress(index: 4, count: 4, stage: nil).finished)
    }

    func testEngineReportsTheStages() throws {
        let tokenizer = try UnigramTokenizer.load(Fixture.url("tokenizer_synthetic.json"))
        let voice = Voice(state: [Float](repeating: 0.1, count: 12 * speakerDim), len: 12, mask: [Float](repeating: 1, count: 12), refSeconds: 30)
        var seen = [(SynthesisStage, Double)]()
        _ = try IrodoriEngine(runner: FakeRunner(), tokenizer: tokenizer).synth(voice: voice, text: "こんにちは", seed: 1, stage: { seen.append(($0, $1)) }) { _ in }
        XCTAssertEqual(seen.first?.0, .text)
        XCTAssertEqual(seen.filter { $0.0 == .voice }.last?.1 ?? 0, 1, accuracy: 1e-9)
        XCTAssertEqual(seen.last?.0, .wave); XCTAssertEqual(seen.last?.1 ?? 0, 1, accuracy: 1e-9)
    }
}
