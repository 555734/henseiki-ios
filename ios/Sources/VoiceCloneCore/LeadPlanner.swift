import Foundation

/// Near-real-time listening (ported from Android's LeadPlanner, build 111). A reading is generated sentence by sentence,
/// in order. Playing from the start at time S reaches sentence k (position P_k) at S + P_k, so 1x playback never catches
/// up when every sentence k is finished by then: F_k <= S + P_k. This predicts the finish times of the sentences still to
/// come from this reading's own measurements and gives the earliest S that keeps every F_k + margin <= S + P_k.
/// The rate is an upper bound of what this reading measured (a few fast sentences do not make it look fast), raised by
/// [Tuning.safety]. Times are seconds on one monotonic clock; positions and durations are seconds of audio. Thread safe.
public final class LeadPlanner {
    public struct Tuning {
        public var safety = LeadPlanner.safety
        public var margin = LeadPlanner.marginSeconds
        public var z = 1.96
        public var spreadFloor = 0.05
        public var minimumSentences = 3
        public var minimumAudio = 60.0
        public var minimumShare = 0.25
        public init() {}
    }

    /// The predicted generation time per audio second is raised by 2 %.
    public static let safety = 1.02
    /// Every sentence must be predicted to be finished this long before playback needs it.
    public static let marginSeconds = 10.0
    /// Audio seconds per spoken character before any sentence of this voice was measured.
    public static let defaultSecondsPerChar = 0.23
    private static let priorAudioSeconds = 30.0
    private static let priorChars = 40.0
    private static let recentAudioSeconds = 60.0
    private static let recentMinAudioSeconds = 20.0
    private static let minSentenceSeconds = 0.54
    private static let maxSentenceSeconds = 30.0

    /// Student's t (97.5 %) for 1..30 degrees of freedom.
    private static let t975: [Double] = [12.706, 4.303, 3.182, 2.776, 2.571, 2.447, 2.365, 2.306, 2.262, 2.228, 2.201, 2.179,
        2.160, 2.145, 2.131, 2.120, 2.110, 2.101, 2.093, 2.086, 2.080, 2.074, 2.069, 2.064, 2.060, 2.056, 2.052, 2.048, 2.045, 2.042]

    static func widening(_ samples: Double) -> Double {
        let df = Int(samples - 1)
        let t = df < 1 ? t975[0] : (df <= t975.count ? t975[df - 1] : 1.96 + 2.5 / Double(df))
        return t / 1.96
    }

    /// Letters and digits: what is spoken, without punctuation and spaces.
    public static func spokenCharacters(_ sentence: String) -> Int {
        max(1, sentence.filter { $0.isLetter || $0.isNumber }.count)
    }

    private let tuning: Tuning
    private let count: Int
    private let weights: [Int]
    private let priorRate: Double?
    private let priorSpc: Double?
    private var durations: [Double]
    private var costs: [Double]
    private var measuredFlags: [Bool]
    private var done = 0
    private var lastFinish = Double.nan
    private var doneAudio = 0.0
    private var doneChars = 0.0
    private var measuredAudio = 0.0
    private var measuredCost = 0.0
    private var measuredCount = 0
    private var measuredSquares = 0.0
    private var measuredAudioSquares = 0.0
    private let lock = NSRecursiveLock()

    public init(sentences: [String], priorRate: Double? = nil, priorSecondsPerChar: Double? = nil, tuning: Tuning = Tuning()) {
        self.tuning = tuning
        count = sentences.count
        weights = sentences.map(LeadPlanner.spokenCharacters)
        self.priorRate = priorRate.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
        priorSpc = priorSecondsPerChar.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
        durations = Array(repeating: 0, count: count)
        costs = Array(repeating: 0, count: count)
        measuredFlags = Array(repeating: false, count: count)
    }

    private func locked<T>(_ body: () -> T) -> T { lock.lock(); defer { lock.unlock() }; return body() }

    /// Sentences finished so far (in order).
    public var finished: Int { locked { done } }
    public var complete: Bool { locked { done >= count } }

    /// Generation of the sentences still to come starts (or restarts after stored sentences) at [now].
    public func begin(now: Double) { locked { lastFinish = now } }

    /// Sentence [index] (the next one) is finished at [now] with [seconds] of audio. [measured] is false for audio that was
    /// not generated now (stored sentences); [oneTimeSeconds] is time that does not come back for later sentences.
    public func finished(index: Int, seconds: Double, now: Double, measured: Bool = true, oneTimeSeconds: Double = 0) {
        locked {
            precondition(index == done, "sentences finish in order (\(index), expected \(done))")
            durations[index] = seconds
            doneAudio += seconds; doneChars += Double(weights[index])
            if measured && !lastFinish.isNaN && seconds > 0 {
                let cost = max(0, now - lastFinish - oneTimeSeconds)
                measuredFlags[index] = true; costs[index] = cost
                measuredAudio += seconds; measuredCost += cost; measuredCount += 1
                measuredSquares += cost * cost / seconds; measuredAudioSquares += seconds * seconds
            }
            lastFinish = now
            done += 1
        }
    }

    /// Generation seconds per audio second used for the prediction, or nil before anything is known.
    public func rate() -> Double? {
        locked {
            if measuredAudio <= 0 { return priorRate.map { $0 * tuning.safety } }
            let mean = measuredCost / measuredAudio
            let floor = tuning.spreadFloor * mean
            let variance = max(measuredSquares / measuredAudio - mean * mean, floor * floor)
            let samples = measuredAudio * measuredAudio / measuredAudioSquares
            var rate = mean + tuning.z * LeadPlanner.widening(samples) * (variance / samples).squareRoot()
            if let priorRate {
                rate = max(rate, (measuredCost + priorRate * LeadPlanner.priorAudioSeconds) / (measuredAudio + LeadPlanner.priorAudioSeconds))
            }
            var audio = 0.0, cost = 0.0
            var i = done - 1
            while i >= 0 {
                if measuredFlags[i] {
                    audio += durations[i]; cost += costs[i]
                    if audio >= LeadPlanner.recentAudioSeconds { break }
                }
                i -= 1
            }
            if audio >= LeadPlanner.recentMinAudioSeconds { rate = max(rate, cost / audio) }
            return rate * tuning.safety
        }
    }

    /// Audio seconds per spoken character for the sentences not generated yet.
    public func secondsPerCharacter() -> Double {
        locked {
            let prior = priorSpc ?? LeadPlanner.defaultSecondsPerChar
            return (doneAudio + prior * LeadPlanner.priorChars) / (doneChars + LeadPlanner.priorChars)
        }
    }

    private func estimate(_ index: Int, _ spc: Double) -> Double {
        index < done ? durations[index]
            : min(LeadPlanner.maxSentenceSeconds, max(LeadPlanner.minSentenceSeconds, spc * Double(weights[index])))
    }

    /// Seconds of audio of the whole reading: measured for finished sentences, estimated for the rest.
    public func totalSeconds() -> Double {
        locked {
            let spc = secondsPerCharacter()
            var total = doneAudio
            for i in done..<count { total += estimate(i, spc) }
            return total
        }
    }

    /// The earliest time playback from the start keeps every sentence finished [Tuning.margin] before it is needed.
    public func earliestStart(now: Double) -> Double? {
        locked {
            if done >= count { return -Double.infinity }
            guard let rate = rate() else { return nil }
            let spc = secondsPerCharacter()
            var position = doneAudio
            var finish = now
            var worst = -Double.infinity
            for i in done..<count {
                let length = estimate(i, spc)
                let work = rate * length
                if i == done {
                    let elapsed = lastFinish.isNaN ? 0 : max(0, now - lastFinish)
                    finish += max(work - elapsed, work / 4)
                } else {
                    finish += work
                }
                worst = max(worst, finish - position)
                position += length
            }
            return worst + tuning.margin
        }
    }

    /// True when playback from the start can begin at [now].
    public func ready(now: Double) -> Bool { safeFrom(position: 0, now: now) }

    /// Seconds until [ready], 0 when ready, nil while unknown.
    public func waitSeconds(now: Double) -> Double? {
        locked {
            if ready(now: now) { return 0 }
            guard let start = earliestStart(now: now) else { return nil }
            return max(1, start - now)
        }
    }

    /// True when playback that is at [position] seconds now can go on at 1x without reaching audio predicted late.
    public func safeFrom(position: Double, now: Double) -> Bool {
        locked {
            if done >= count { return true }
            guard measuredCount >= min(tuning.minimumSentences, count),
                  measuredAudio >= min(tuning.minimumAudio, tuning.minimumShare * totalSeconds()) else { return false }
            return (earliestStart(now: now) ?? .infinity) <= now - position
        }
    }

    /// Seconds until [safeFrom] holds for playback waiting at [position], nil while unknown.
    public func resumeSeconds(position: Double, now: Double) -> Double? {
        locked {
            if safeFrom(position: position, now: now) { return 0 }
            guard let start = earliestStart(now: now) else { return nil }
            return max(1, start + position - now)
        }
    }

    /// Measured generation seconds per audio second of this reading (no safety), for saving; nil if too little.
    public func measuredRate(minimumAudio: Double = 20) -> Double? {
        locked { measuredAudio >= minimumAudio ? measuredCost / measuredAudio : nil }
    }

    /// Measured audio seconds per spoken character of this reading, for saving; nil if too little.
    public func measuredSecondsPerCharacter(minimumChars: Double = 40) -> Double? {
        locked { doneChars >= minimumChars ? doneAudio / doneChars : nil }
    }
}
