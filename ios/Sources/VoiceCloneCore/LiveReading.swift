import Foundation

/// Where a sentence is in its generation (as in the Android app).
public enum SynthesisStage: Equatable {
    case load, text, voice, wave

    public var label: String {
        switch self {
        case .load: return "準備中"
        case .text: return "文章を準備中"
        case .voice: return "声を生成中"
        case .wave: return "音声に変換中"
        }
    }

    /// Rough share of one sentence's time already spent when the stage is [fraction] done (for the overall percentage).
    public func share(_ fraction: Double) -> Double {
        let f = min(max(fraction, 0), 1)
        switch self {
        case .load, .text: return 0
        case .voice: return min(0.99, 0.05 + 0.25 * f)
        case .wave: return min(0.99, 0.30 + 0.70 * f)
        }
    }
}

/// The sentence being worked on in a reading: [index] == [count] once every sentence is done.
public struct SentenceProgress: Equatable {
    public let index: Int
    public let count: Int
    public let stage: SynthesisStage?
    public let fraction: Double
    public init(index: Int, count: Int, stage: SynthesisStage?, fraction: Double = 0) {
        self.index = index; self.count = count; self.stage = stage; self.fraction = fraction
    }
    public var finished: Bool { index >= count }
    public var percent: Int { count == 0 ? 0 : Int((Double(index) + (stage?.share(fraction) ?? 0)) * 100 / Double(count)) }
}

/// Near-real-time listening (as in the Android app, [LeadPlanner]): one reading being generated, whose WAV file grows while
/// it can already be listened to from the start. The generation writes the audio and reports finished sentences to the
/// planner; the player starts from the moment the planner says 1x playback from the start will not catch up.
public final class LiveReading {
    public let id: String
    public let file: URL
    public let title: String
    public let planner: LeadPlanner
    private let now: () -> Double
    private let changed: () -> Void
    private let lock = NSLock()

    private var _samples = 0
    private var _finished = false
    private var _complete = false
    private var _finalFile: URL?
    private var _readyAt = Double.nan
    private var _finishedAt = Double.nan
    private var _listened = false
    private var _dismissed = false
    public let started: Double

    public static func clockNow() -> Double { ProcessInfo.processInfo.systemUptime }

    public init(id: String, file: URL, title: String, planner: LeadPlanner, now: @escaping () -> Double = LiveReading.clockNow,
                changed: @escaping () -> Void = {}) {
        self.id = id; self.file = file; self.title = title; self.planner = planner; self.now = now; self.changed = changed
        started = now()
    }

    /// Audio that is already complete (reused): ready at once.
    public static func complete(id: String, file: URL, title: String, now: @escaping () -> Double = LiveReading.clockNow,
                                changed: @escaping () -> Void = {}) -> LiveReading {
        let reading = LiveReading(id: id, file: file, title: title, planner: LeadPlanner(sentences: []), now: now, changed: changed)
        let size = ((try? FileManager.default.attributesOfItem(atPath: file.path)[.size]) as? NSNumber)?.intValue ?? 44
        reading.samples = max(0, size - 44) / 2
        reading.finish(file: file, complete: true)
        return reading
    }

    private func locked<T>(_ body: () -> T) -> T { lock.lock(); defer { lock.unlock() }; return body() }

    /// 16-bit samples written to [file] after its 44-byte header.
    public var samples: Int { get { locked { _samples } } set { locked { _samples = newValue } } }
    public var finished: Bool { locked { _finished } }
    public var complete: Bool { locked { _complete } }
    public var finalFile: URL? { locked { _finalFile } }
    public var readyAt: Double { locked { _readyAt } }
    public var finishedAt: Double { locked { _finishedAt } }
    /// Listening started (by the user or by itself).
    public var listened: Bool { get { locked { _listened } } set { locked { _listened = newValue } } }
    /// The user chose not to listen now (no automatic start; the app still offers it).
    public var dismissed: Bool { get { locked { _dismissed } } set { locked { _dismissed = newValue }; changed() } }

    /// True when playback from the start can begin now (everything there is, once finished).
    public func ready(at time: Double? = nil) -> Bool {
        let t = time ?? now()
        let ready = finished || planner.ready(now: t)
        if ready {
            let first = locked { () -> Bool in
                if _readyAt.isNaN { _readyAt = t; return true }
                return false
            }
            if first { changed() }
        }
        return ready
    }

    /// Seconds until [ready] (0 when ready), nil while unknown.
    public func waitSeconds(at time: Double? = nil) -> Double? {
        let t = time ?? now()
        return ready(at: t) ? 0 : planner.waitSeconds(now: t)
    }

    /// Playback at [position] seconds can go on at 1x now without waiting again.
    public func safeFrom(_ position: Double, at time: Double? = nil) -> Bool { finished || planner.safeFrom(position: position, now: time ?? now()) }

    public func resumeSeconds(_ position: Double, at time: Double? = nil) -> Double? {
        let t = time ?? now()
        return safeFrom(position, at: t) ? 0 : planner.resumeSeconds(position: position, now: t)
    }

    public var availableSeconds: Double { Double(samples) / Double(AudioDsp.sampleRate) }

    /// The whole reading: measured once finished, else what is there plus the estimate for the rest.
    public func totalSeconds() -> Double { finished ? availableSeconds : max(availableSeconds, planner.totalSeconds()) }

    /// Waiting for its start: not listened to, not dismissed, and there is (or will be) something to play.
    public var pending: Bool { !listened && !dismissed && (!finished || samples > 0) }

    /// May start by itself: while it is generated and for a minute after (not when the app is opened much later).
    public var autoplayAllowed: Bool { !finished || now() - finishedAt < 60 }

    public func finish(file: URL?, complete: Bool) {
        let t = now()
        locked { _finalFile = file; _complete = complete; _finishedAt = t; _finished = true }
        changed()
    }

    /// "m:ss", rounded up to 5 s so the countdown does not jitter with the estimate.
    public static func clock(_ seconds: Double) -> String {
        let s = max(0, Int((seconds / 5).rounded(.up) * 5))
        return String(format: "%d:%02d", s / 60, s % 60)
    }

    /// A short state for messages.
    public func describe(autoplay: Bool) -> String {
        if listened { return finished ? "再生中" : "再生中・生成も先へ進んでいます" }
        if ready() { return "最初から聞けます" }
        guard let wait = waitSeconds() else { return "最初から聞けるまでの時間を計算中" }
        return "あと\(LiveReading.clock(wait))で最初から" + (autoplay ? "再生します" : "聞けます")
    }
}
