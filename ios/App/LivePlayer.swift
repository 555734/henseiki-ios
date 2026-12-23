import AVFoundation
import VoiceCloneCore

/// Plays a [LiveReading]'s file from [start] (in samples) while it is still being written (as the Android app's
/// LivePlayer). It never plays past what is written: if it gets there before the reading is finished (only when the
/// generation became slower than predicted), it waits until [LiveReading.safeFrom] says it can go on at 1x without
/// waiting again, then goes on. [changed] is called from the player's thread when its state changes.
final class LivePlayer {
    private let reading: LiveReading
    private let changed: () -> Void
    private let engine = AVAudioEngine()
    private let node = AVAudioPlayerNode()
    /// The playback speed without changing the pitch (the Android app's build 122: faster than 1x also while generating;
    /// when it catches up with the generation it waits there, as it does when the generation falls behind).
    private let pitch = AVAudioUnitTimePitch()
    private let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: Double(AudioDsp.sampleRate), channels: 1, interleaved: false)!
    private let lock = NSLock()
    private var _paused = true
    private var _waiting = false
    private var _ended = false
    private var released = false
    private var seekTarget = -1
    /// Samples from the start of the file where the queued audio begins, and the samples played since.
    private var base: Int
    private var played = 0
    private var scheduled = 0
    /// Bumped by each seek, so buffers queued before it are not counted as played.
    private var generation = 0
    private var thread: Thread?

    private static let block = AudioDsp.sampleRate / 10       // 0.1 s
    private static let ahead = AudioDsp.sampleRate / 2        // queue at most 0.5 s

    init(reading: LiveReading, start: Int, changed: @escaping () -> Void) throws {
        self.reading = reading; self.changed = changed; self.base = max(0, start)
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playback, mode: .spokenAudio, options: [])
        try session.setActive(true)
        engine.attach(node)
        engine.attach(pitch)
        engine.connect(node, to: pitch, format: format)
        engine.connect(pitch, to: engine.mainMixerNode, format: format)
        try engine.start()
        let worker = Thread { [weak self] in self?.run() }
        worker.name = "voiceclone-live-playback"
        worker.qualityOfService = .userInitiated
        thread = worker
        worker.start()
    }

    private func locked<T>(_ body: () -> T) -> T { lock.lock(); defer { lock.unlock() }; return body() }

    var paused: Bool { locked { _paused } }
    var waiting: Bool { locked { _waiting } }
    var ended: Bool { locked { _ended } }
    var playing: Bool { locked { !_paused && !_ended } }
    /// Samples heard so far (never beyond what was queued).
    var position: Int { locked { seekTarget >= 0 ? seekTarget : base + played } }
    var positionSeconds: Double { Double(position) / Double(AudioDsp.sampleRate) }

    var rate: Float {
        get { pitch.rate }
        set { pitch.rate = newValue }
    }

    func play() { locked { if !_ended { _paused = false } }; changed() }
    func pause() { locked { _paused = true }; changed() }
    func seek(seconds: Double) { let s = Int(seconds * Double(AudioDsp.sampleRate)); locked { seekTarget = min(max(0, s), reading.samples) }; changed() }

    func release() {
        locked { released = true }
        node.stop(); engine.stop()
    }

    private func run() {
        guard let input = open() else { locked { _ended = true; _paused = true }; changed(); return }
        defer { try? input.close() }
        var nodePlaying = false
        func stopNode() { if nodePlaying { node.pause(); nodePlaying = false } }
        func startNode() { if !nodePlaying { node.play(); nodePlaying = true } }
        var written = base
        while !locked({ released }) {
            let target = locked { seekTarget }
            if target >= 0 {
                node.stop(); nodePlaying = false
                locked { generation += 1; base = target; played = 0; scheduled = 0; seekTarget = -1; _waiting = false }
                written = target
                changed()
            }
            if locked({ _paused }) { stopNode(); Thread.sleep(forTimeInterval: 0.02); continue }
            let available = reading.samples
            let queued = locked { scheduled - played }
            if written >= available && reading.finished {
                // the end: let what is queued play out, then stop
                startNode()
                if queued > 0 { Thread.sleep(forTimeInterval: 0.02); continue }
                locked { _ended = true; _paused = true }
                stopNode()
                changed()
                break
            }
            if locked({ _waiting }) {
                let position = Double(locked { base + played }) / Double(AudioDsp.sampleRate)
                if reading.safeFrom(position) { locked { _waiting = false }; changed() } else { Thread.sleep(forTimeInterval: 0.1); continue }
            }
            if written >= available {
                // the generation is behind: wait here once what is queued has played (it then continues without a gap)
                if queued > 0 { startNode(); Thread.sleep(forTimeInterval: 0.02); continue }
                stopNode(); locked { _waiting = true }; changed()
                continue
            }
            if queued >= Self.ahead { startNode(); Thread.sleep(forTimeInterval: 0.02); continue }
            let count = min(available - written, Self.block)
            guard let samples = read(input, from: written, count: count), let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count)) else {
                locked { _ended = true; _paused = true }; changed(); break
            }
            buffer.frameLength = AVAudioFrameCount(count)
            samples.withUnsafeBufferPointer { buffer.floatChannelData![0].update(from: $0.baseAddress!, count: count) }
            let mine = locked { () -> Int in scheduled += count; return generation }
            node.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { [weak self] _ in
                guard let self else { return }
                self.locked { if self.generation == mine { self.played += count } }
            }
            written += count
            startNode()
        }
        node.stop()
    }

    private func read(_ handle: FileHandle, from sample: Int, count: Int) -> [Float]? {
        do {
            try handle.seek(toOffset: UInt64(44 + sample * 2))
            guard let data = try handle.read(upToCount: count * 2), data.count == count * 2 else { return nil }
            return data.withUnsafeBytes { raw in
                (0..<count).map { Float(Int16(littleEndian: raw.loadUnaligned(fromByteOffset: $0 * 2, as: Int16.self))) / 32768 }
            }
        } catch { return nil }
    }

    /// The generation moves the finished file into the audio cache: open where it is now (an open file keeps working).
    private func open() -> FileHandle? {
        let deadline = Date().addingTimeInterval(5)
        while !locked({ released }) {
            for url in [reading.finalFile, reading.file].compactMap({ $0 }) {
                if let handle = try? FileHandle(forReadingFrom: url) { return handle }
            }
            if reading.finished && Date() > deadline { return nil }
            Thread.sleep(forTimeInterval: 0.02)
        }
        return nil
    }
}
