import XCTest
@testable import VoiceCloneCore

/// Ported from Android's LeadPlannerTest (simulated readings; the random numbers differ, the properties are the same).
final class LeadPlannerTests: XCTestCase {
    private struct Rng {
        var state: UInt64
        mutating func next() -> Double {
            state &+= 0x9E3779B97F4A7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
            z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
            return Double((z ^ (z >> 31)) >> 11) / Double(1 << 53)
        }
        mutating func int(_ bound: Int) -> Int { min(bound - 1, Int(next() * Double(bound))) }
    }

    private struct Reading { let texts: [String]; let seconds: [Double]; let costs: [Double] }

    private func reading(_ count: Int, rate: (Int) -> Double, seed: UInt64 = 1, spc: Double = 0.22, noise: Double = 0.10,
                         overhead: Double = 0.4) -> Reading {
        var random = Rng(state: seed)
        let texts = (0..<count).map { _ in String(repeating: "あ", count: 15 + random.int(46)) + "。" }
        var seconds = [Double](), costs = [Double]()
        for i in 0..<count {
            let jitter: Double = random.next() * 2 - 1
            let chars = Double(texts[i].count - 1)
            seconds.append(spc * chars * (1 + jitter * 0.15))
        }
        for i in 0..<count {
            let jitter: Double = random.next() * 2 - 1
            let work: Double = rate(i) * seconds[i]
            costs.append(overhead + work * (1 + jitter * noise))
        }
        return Reading(texts: texts, seconds: seconds, costs: costs)
    }

    private func firstReady(_ reading: Reading, _ planner: LeadPlanner, begin: Double = 8, firstOneTime: Double = 0) -> (Double, [Double]) {
        var finish = [Double](repeating: 0, count: reading.seconds.count)
        var t = begin
        for i in finish.indices { t += reading.costs[i] + (i == 0 ? firstOneTime : 0); finish[i] = t }
        planner.begin(now: begin)
        var next = 0, now = 0.0, ready = Double.nan
        while next < finish.count || ready.isNaN {
            while next < finish.count && finish[next] <= now {
                planner.finished(index: next, seconds: reading.seconds[next], now: finish[next], oneTimeSeconds: next == 0 ? firstOneTime : 0)
                next += 1
            }
            if ready.isNaN && planner.ready(now: now) { ready = now }
            now += 0.25
        }
        return (ready, finish)
    }

    private func starts(_ reading: Reading) -> [Double] {
        var p = [Double](repeating: 0, count: reading.seconds.count)
        for i in 1..<max(1, p.count) { p[i] = p[i - 1] + reading.seconds[i - 1] }
        return p
    }

    func testPlaybackStartedWhenReadyNeverCatchesUpAtTheMeasuredPhoneRate() {
        let r = reading(180, rate: { _ in 1.065 }, overhead: 0)
        let (start, finish) = firstReady(r, LeadPlanner(sentences: r.texts), firstOneTime: 30)
        let p = starts(r)
        for k in finish.indices { XCTAssertLessThanOrEqual(finish[k], start + p[k], "sentence \(k)") }
        let needed = finish.indices.map { finish[$0] - p[$0] }.max()!
        let total = r.seconds.reduce(0, +)
        XCTAssertGreaterThan(total, 1300)
        XCTAssertLessThanOrEqual(start, needed + 0.05 * total + 20)
    }

    func testAFasterThanRealTimeDeviceWaitsOnlyUntilItsFirstMinuteOfAudioIsMeasured() {
        let r = reading(80, rate: { _ in 0.5 })
        let (start, finish) = firstReady(r, LeadPlanner(sentences: r.texts))
        let p = starts(r)
        for k in finish.indices { XCTAssertLessThanOrEqual(finish[k], start + p[k]) }
        let minute = finish[p.firstIndex { $0 >= 60 }! - 1]
        XCTAssertLessThanOrEqual(start, minute + 0.5)
    }

    func testShortAndLongTextsWaitAccordingly() {
        let short = reading(40, rate: { _ in 1.065 }, seed: 2)
        let long = reading(400, rate: { _ in 1.065 }, seed: 2)
        XCTAssertGreaterThan(firstReady(long, LeadPlanner(sentences: long.texts)).0, firstReady(short, LeadPlanner(sentences: short.texts)).0 * 3)
    }

    func testASlowdownAfterPlaybackStartedMakesThePlayerWaitOnceAndThenNeverAgain() {
        let r = reading(200, rate: { $0 < 100 ? 1.0 : 1.25 }, seed: 3, noise: 0.05)
        let planner = LeadPlanner(sentences: r.texts)
        var finish = [Double](repeating: 0, count: 200)
        var t = 5.0
        for i in finish.indices { t += r.costs[i]; finish[i] = t }
        planner.begin(now: 5)
        let p = starts(r)
        var next = 0, now = 0.0, playing = false, waiting = false, position = 0.0, waits = 0
        let step = 0.05
        while true {
            while next < finish.count && finish[next] <= now { planner.finished(index: next, seconds: r.seconds[next], now: finish[next]); next += 1 }
            let available = next == 0 ? 0 : p[next - 1] + r.seconds[next - 1]
            if !playing && planner.ready(now: now) { playing = true }
            if playing {
                if waiting && planner.safeFrom(position: position, now: now) { waiting = false }
                if !waiting && next < finish.count && position + step > available { waiting = true; waits += 1 }
                if !waiting { position += step }
                XCTAssertTrue(position <= available + 1e-9 || next >= finish.count)
            }
            if next >= finish.count && position >= available { break }
            now += step
        }
        XCTAssertEqual(waits, 1)
    }

    func testStoredSentencesAreNotTakenAsGenerationSpeed() {
        let r = reading(60, rate: { _ in 1.1 }, seed: 4)
        let planner = LeadPlanner(sentences: r.texts)
        planner.begin(now: 0)
        for i in 0..<3 { planner.finished(index: i, seconds: r.seconds[i], now: 0.01 * Double(i), measured: false) }
        XCTAssertNil(planner.rate())
        XCTAssertFalse(planner.ready(now: 1))
        XCTAssertNil(planner.waitSeconds(now: 1))
        planner.begin(now: 1)
        planner.finished(index: 3, seconds: r.seconds[3], now: 1 + r.costs[3])
        XCTAssertGreaterThan(planner.rate()!, 1.5 * LeadPlanner.safety * r.costs[3] / r.seconds[3])
    }

    func testASavedRateGivesACountdownButNeverMakesTheReadingReadyAlone() {
        let r = reading(100, rate: { _ in 1.0 }, seed: 5)
        let planner = LeadPlanner(sentences: r.texts, priorRate: 0.2, priorSecondsPerChar: 0.22)
        planner.begin(now: 0)
        XCTAssertNotNil(planner.waitSeconds(now: 0))
        XCTAssertFalse(planner.ready(now: 60))
        planner.finished(index: 0, seconds: r.seconds[0], now: r.costs[0])
        XCTAssertGreaterThanOrEqual(planner.rate()!, LeadPlanner.safety * r.costs[0] / r.seconds[0] - 1e-9)
    }

    func testTheEstimatedLengthLearnsFromTheFinishedSentences() {
        let planner = LeadPlanner(sentences: Array(repeating: "あいうえおかきくけこ。", count: 20))
        XCTAssertEqual(planner.totalSeconds(), 20 * 10 * LeadPlanner.defaultSecondsPerChar, accuracy: 1e-9)
        planner.begin(now: 0)
        for i in 0..<10 { planner.finished(index: i, seconds: 3, now: 4 * Double(i + 1)) }
        let spc = (30.0 + 0.23 * 40) / (100 + 40)
        XCTAssertEqual(planner.totalSeconds(), 30 + 100 * spc, accuracy: 1e-9)
        XCTAssertEqual(planner.measuredSecondsPerCharacter()!, 0.3, accuracy: 1e-9)
        XCTAssertEqual(planner.measuredRate()!, 4.0 / 3.0, accuracy: 1e-9)
    }

    func testNoSimulatedPlaybackCatchesUpWithVariationAndASlowDrift() {
        for (noise, drift) in [(0.0, 0.0), (0.10, 0.0), (0.25, 0.0), (0.10, 0.05)] {
            for count in [40, 180] {
                for seed in UInt64(1)...10 {
                    let r = reading(count, rate: { 1.065 * (1 + drift * Double($0) / Double(count)) }, seed: seed, noise: noise)
                    let (start, finish) = firstReady(r, LeadPlanner(sentences: r.texts), begin: 0)
                    let p = starts(r)
                    for k in finish.indices { XCTAssertLessThanOrEqual(finish[k], start + p[k], "noise \(noise) drift \(drift) seed \(seed): \(k)") }
                }
            }
        }
    }

    func testACompleteReadingIsReadyAndSafeEverywhere() {
        let planner = LeadPlanner(sentences: ["こんにちは。"])
        planner.begin(now: 0)
        planner.finished(index: 0, seconds: 1.5, now: 2)
        XCTAssertTrue(planner.complete)
        XCTAssertTrue(planner.ready(now: 2))
        XCTAssertEqual(planner.waitSeconds(now: 2), 0)
        XCTAssertTrue(planner.safeFrom(position: 1.4, now: 2))
    }

    func testSpokenCharactersCountLettersAndDigitsOnly() {
        XCTAssertEqual(LeadPlanner.spokenCharacters("こんにちは、世界！ 123。"), 10)
        XCTAssertEqual(LeadPlanner.spokenCharacters("。"), 1)
    }
}
