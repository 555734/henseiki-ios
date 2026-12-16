import SwiftUI
import UIKit
import VoiceCloneCore

enum ModelState: Equatable {
    case missing
    case downloading(Double, String)
    case installing(String)
    case ready
    case failed(String)
}

/// The text being typed, read by the work that generates its sentences ahead.
final class TextBox {
    private let lock = NSLock()
    private var value = ""
    func get() -> String { lock.lock(); defer { lock.unlock() }; return value }
    func set(_ text: String) { lock.lock(); value = text; lock.unlock() }
}

/// Thread-safe stop flag shared between the screens and the engine queue.
final class CancelToken {
    private let lock = NSLock()
    private var flag = false
    var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return flag }
    func cancel() { lock.lock(); flag = true; lock.unlock() }
}

@MainActor
final class AppModel: ObservableObject {
    let paths = AppPaths()
    let profile = ModelProfile.mfMixed8
    let player = PlaybackController()
    let recorder = MicRecorder()
    private let defaults = UserDefaults.standard
    private let host = EngineHost()
    private let library: VoiceLibrary
    private let clipStore: ClipStore
    private var speakToken: CancelToken?
    private var downloadTask: Task<Void, Never>?
    let setup = SpeedSetup()
    let positions = PlaybackPositions()
    private var ticker: Timer?
    private var ticks = 0
    private(set) var livePlayer: LivePlayer?
    private var foreground = true
    private var prefetching = false
    private var prefetchDelay: Task<Void, Never>?
    private var prefetchAbort = CancelToken()
    private var prefetchHold = CancelToken()
    private let prefetchText = TextBox()

    @Published var termsAccepted: Bool
    @Published var voiceConsent: Bool
    @Published private(set) var modelState: ModelState = .missing
    @Published private(set) var voices: [VoiceLibrary.Entry] = []
    @Published private(set) var activeVoiceId: String?
    @Published var text: String { didSet { defaults.set(text, forKey: "draft_text"); textChanged() } }
    @Published var status = ""
    @Published private(set) var isBusy = false
    @Published private(set) var lastAudio: URL?
    @Published private(set) var lastAudioTitle = ""
    @Published private(set) var clipSeconds = 0.0
    @Published private(set) var clipCount = 0
    @Published private(set) var isRecording = false
    @Published private(set) var promptIndex: Int
    @Published var freeTalk: Bool { didSet { defaults.set(freeTalk, forKey: "record_free") } }
    /// The sentences of the reading being generated, and where it stands (the lyrics view).
    @Published private(set) var readingSentences: [String] = []
    @Published private(set) var progress: SentenceProgress?
    @Published private(set) var taskMessage = ""
    /// The reading being generated or listened to while it is generated.
    @Published private(set) var live: LiveReading?
    /// Bumped whenever the live reading or its player changes (the screens read their state from them).
    @Published private(set) var liveTick = 0
    @Published private(set) var timeline: SentenceTimeline?
    /// Speed-first (the default) or quality-first.
    @Published var speedFirst: Bool { didSet { setup.speedRequested = speedFirst; schedulePrefetch() } }

    init() {
        termsAccepted = UserDefaults.standard.integer(forKey: "terms_version") >= LegalTexts.version
        voiceConsent = UserDefaults.standard.bool(forKey: "voice_consent")
        text = UserDefaults.standard.string(forKey: "draft_text") ?? "こんにちは。これは、私の声をもとにスマートフォンの中だけで作った音声です。"
        freeTalk = UserDefaults.standard.object(forKey: "record_free") as? Bool ?? true
        promptIndex = UserDefaults.standard.integer(forKey: "prompt_index")
        speedFirst = UserDefaults.standard.object(forKey: "speed_mode") as? Bool ?? true
        library = VoiceLibrary(directory: paths.voices, activeFile: paths.voiceFile)
        clipStore = ClipStore(directory: paths.clips)
        #if DEBUG
        demoScene = ProcessInfo.processInfo.environment["DEMO_SCENE"]
        #endif
        refreshModelState()
        refreshVoices()
        refreshClips()
        restoreLastAudio()
        prefetchText.set(text)
        let positions = self.positions
        player.stopped = { url, position, duration, ended in
            if ended { positions.clear(AppModel.positionKey(url)) }
            else { positions.save(AppModel.positionKey(url), ms: Int(position * 1000), durationMs: Int(duration * 1000)) }
        }
        #if DEBUG
        if let demoScene { applyDemo(demoScene) }
        #endif
    }

    /// Set only by the screenshot tests (debug builds): the screens are filled with sample content, nothing is generated.
    private var demoScene: String?

    #if DEBUG
    private func applyDemo(_ scene: String) {
        termsAccepted = scene != "terms"
        modelState = .ready
        let entry = #"[{"id":"demo","name":"あなたの声","source":"registered","createdAt":0,"refSeconds":30,"sha256":""},"#
            + #"{"id":"demo2","name":"読み聞かせ用","source":"registered","createdAt":0,"refSeconds":30,"sha256":""}]"#
        voices = (try? JSONDecoder().decode([VoiceLibrary.Entry].self, from: Data(entry.utf8))) ?? []
        activeVoiceId = "demo"
        text = "おはようございます。今日は朝から少し雨が降っていますが、午後には晴れる予報です。駅までの道は混みやすいので、いつもより早めに家を出ましょう。帰りにパン屋さんに寄って、明日の朝ごはんを買う予定です。"
        status = ""
        let sentences = TextPrep.splitSentences(text)
        // a quiet sample file with a sentence timeline, so the players show real lengths
        let sample = FileManager.default.temporaryDirectory.appendingPathComponent("demo.wav")
        if let writer = try? WavFileWriter(url: sample) {
            var starts = [Int](), ends = [Int]()
            for sentence in sentences {
                starts.append(writer.samples)
                try? writer.append([Float](repeating: 0, count: Int(Double(LeadPlanner.spokenCharacters(sentence)) * 0.2 * Double(AudioDsp.sampleRate))))
                ends.append(writer.samples)
            }
            try? writer.close()
            try? SentenceTimeline.write(sample, SentenceTimeline(profile: profile.rawValue, steps: 4, voice: "",
                sentences: sentences.indices.map { .init(text: sentences[$0], seed: Int64($0), start: starts[$0], end: ends[$0]) }))
        }
        lastAudio = sample
        lastAudioTitle = String(text.prefix(60))
        timeline = SentenceTimeline.read(sample)
        try? player.load(sample, title: lastAudioTitle)
        switch scene {
        case "lyrics":
            isBusy = true
            readingSentences = sentences
            progress = SentenceProgress(index: 1, count: sentences.count, stage: .wave, fraction: 0.55)
            let planner = LeadPlanner(sentences: sentences, priorRate: 1.3)
            planner.begin(now: LiveReading.clockNow() - 9)
            planner.finished(index: 0, seconds: 5.2, now: LiveReading.clockNow() - 2)
            let reading = LiveReading(id: "demo", file: sample, title: lastAudioTitle, planner: planner)
            reading.samples = Int(5.2 * Double(AudioDsp.sampleRate))
            live = reading
            taskMessage = "音声を生成中 2/\(sentences.count)・音声に変換中" + note()
        case "player":
            player.seek(to: 7)
        default:
            break
        }
    }
    #endif

    /// The last audio of an earlier session, with where the user stopped listening.
    private func restoreLastAudio() {
        guard let name = defaults.string(forKey: "last_audio_name"), let folder = defaults.string(forKey: "last_audio_folder") else { return }
        let url = paths.root.appendingPathComponent(folder, isDirectory: true).appendingPathComponent(name)
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        lastAudio = url
        lastAudioTitle = defaults.string(forKey: "last_audio_title") ?? ""
        timeline = SentenceTimeline.read(url)
        try? player.load(url, title: lastAudioTitle)
        if let ms = positions.get(Self.positionKey(url)) { player.seek(to: Double(ms) / 1000) }
    }

    /// Where the normal player starts a file: where the user stopped listening.
    func openLastAudio() {
        guard let url = lastAudio else { return }
        if player.url != url {
            try? player.load(url, title: lastAudioTitle)
            if let ms = positions.get(Self.positionKey(url)) { player.seek(to: Double(ms) / 1000) }
        }
    }

    // MARK: - derived

    var voiceReady: Bool { activeVoiceId != nil }
    var modelReady: Bool { modelState == .ready }
    var canStartDownload: Bool { switch modelState { case .missing, .failed: return true; default: return false } }
    var canSpeak: Bool { modelReady && voiceReady && !isBusy && !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    var settingsLine: String { setup.describe(profile: profile) }
    var canRegister: Bool { modelReady && !isBusy && !isRecording && clipSeconds >= 3 }
    var activeVoiceName: String { voices.first { $0.id == activeVoiceId }?.name ?? "" }
    var suggestedFileName: String { SavedAudioName.make(text: lastAudioTitle) }
    var nextPrompt: String? { promptIndex < RecordingPrompts.lines.count ? RecordingPrompts.lines[promptIndex] : nil }

    // MARK: - terms

    func acceptTerms() { defaults.set(LegalTexts.version, forKey: "terms_version"); termsAccepted = true }
    func giveVoiceConsent() { defaults.set(true, forKey: "voice_consent"); voiceConsent = true }

    // MARK: - model

    func refreshModelState() {
        if demoScene != nil { return }
        if case .downloading = modelState { return }
        if case .installing = modelState { return }
        modelState = ModelPack.isReady(paths.modelDirectory(profile), profile: profile) ? .ready : .missing
    }

    /// One-time download and set-up of the speech model. It continues in the background.
    func startModelDownload() {
        guard canStartDownload else { return }
        let profile = self.profile
        let paths = self.paths
        downloadTask = Task {
            do {
                modelState = .downloading(0, "配布情報を確認しています")
                let catalogURL = ModelPack.downloadURL(profile, repository: AppPaths.modelRepository, name: "download.json")
                let catalog = try ModelPack.parseCatalog(try await PublicFetch.data(from: catalogURL), profile: profile)
                let zip = paths.downloads.appendingPathComponent(profile.packName)
                let existing = ((try? FileManager.default.attributesOfItem(atPath: zip.path)[.size]) as? NSNumber)?.int64Value
                if existing != catalog.size {
                    try await BackgroundDownloader.shared.download(from: ModelPack.downloadURL(profile, repository: AppPaths.modelRepository, name: profile.packName), to: zip) { done, total in
                        Task { @MainActor in self.modelState = .downloading(total > 0 ? Double(done) / Double(total) : 0, "ダウンロード中") }
                    }
                }
                modelState = .installing("ファイルを確認しています…")
                let intact = try await Task.detached { try SHA256Hasher.hex(ofFile: zip) == catalog.sha256 }.value
                guard intact else {
                    try? FileManager.default.removeItem(at: zip)
                    throw EngineError.message("ダウンロードしたファイルが壊れていました。もう一度お試しください。")
                }
                try await Task.detached {
                    try ModelPack.install(zip: zip, root: paths.models, profile: profile, validate: AppModel.validatePack,
                                          progress: { message in Task { @MainActor in self.modelState = .installing(message) } })
                }.value
                try? FileManager.default.removeItem(at: zip)
                modelState = .missing
                refreshModelState()
                status = "準備ができました。次は、あなたの声を登録します。"
            } catch EngineError.cancelled {
                modelState = .missing
            } catch {
                modelState = .failed(error.localizedDescription)
            }
        }
    }

    func cancelModelDownload() { BackgroundDownloader.shared.cancel(); downloadTask?.cancel() }

    /// Opens every graph of a staged pack, so a pack this device cannot run is rejected before it replaces anything.
    nonisolated static func validatePack(_ directory: URL) throws {
        let tokenizer = try UnigramTokenizer.load(directory.appendingPathComponent("tokenizer.json"))
        guard tokenizer.bosId >= 0 else { throw EngineError.message("tokenizer: BOS token required") }
        let runner = try OrtRunner(directory: directory, threads: 2)
        for name in ["text_encoder", "dit_step", "context_kv", "duration", "speaker_encoder", "dacvae_encode", "dacvae_decode"] {
            try runner.open(name); runner.release(name)
        }
    }

    // MARK: - voices

    func refreshVoices() {
        if demoScene != nil { return }
        voices = library.list()
        activeVoiceId = library.activeId()
    }

    func switchVoice(_ id: String) {
        guard !isBusy, let entry = library.activate(id) else { return }
        refreshVoices()
        status = "声を「\(entry.name)」に切り替えました"
    }

    func renameVoice(_ id: String, to name: String) { library.rename(id, to: name); refreshVoices() }

    func deleteVoice(_ id: String) {
        guard !isBusy else { return }
        library.delete(id)
        refreshVoices()
    }

    // MARK: - recording and registration

    func refreshClips() { clipSeconds = clipStore.seconds(); clipCount = clipStore.list().count }

    func toggleRecording() {
        if isRecording { finishRecording(); return }
        guard !isBusy else { return }
        Task {
            guard await MicRecorder.requestPermission() else { status = "マイクの使用を許可すると録音できます（設定アプリ → VoiceClone）"; return }
            do { try recorder.start(); isRecording = true; status = "" } catch { status = "録音を始められませんでした" }
        }
    }

    private func finishRecording() {
        let audio = recorder.stop()
        isRecording = false
        guard audio.count >= AudioDsp.sampleRate / 2 else { status = "録音が短すぎます。もう一度お試しください"; return }
        do {
            try clipStore.add(audio)
            if !freeTalk { promptIndex += 1; defaults.set(promptIndex, forKey: "prompt_index") }
            refreshClips()
            status = "録音を保存しました"
        } catch { status = "録音を保存できませんでした" }
    }

    func undoLastClip() {
        guard !isBusy, !isRecording else { return }
        clipStore.removeLast()
        if !freeTalk && promptIndex > 0 { promptIndex -= 1; defaults.set(promptIndex, forKey: "prompt_index") }
        refreshClips()
    }

    func importAudioFile(_ url: URL) {
        guard !isBusy else { return }
        isBusy = true; status = "音声ファイルを読み込んでいます…"
        Task {
            defer { isBusy = false }
            do {
                let audio = try await Task.detached { try AudioFileLoader.load(url) }.value
                guard audio.count >= AudioDsp.sampleRate / 2 else { throw EngineError.message("音声が短すぎます") }
                try clipStore.add(audio)
                refreshClips()
                status = "音声ファイルを取り込みました（先頭120秒まで）"
            } catch { status = error.localizedDescription }
        }
    }

    func register() {
        guard canRegister else { return }
        isBusy = true; status = "声を登録しています…"
        let directory = paths.modelDirectory(profile), profile = self.profile, setup = self.setup
        holdPrefetch()
        Task {
            defer { isBusy = false; resumePrefetch() }
            do {
                let clips = try clipStore.load()
                let voice = try await host.run(config: { setup.config(profile: profile, directory: directory) }) { engine, _, _ in try engine.enroll(clips48k: clips) }
                try voice.encoded().write(to: paths.voiceFile, options: .atomic)
                library.sync(source: "registered")
                clipStore.clear(); promptIndex = 0; defaults.set(0, forKey: "prompt_index")
                refreshClips(); refreshVoices()
                status = "声を登録しました。読み上げで試せます"
            } catch { status = error.localizedDescription }
        }
    }

    // MARK: - speaking (as in the Android app: reuse, sentences made while typing, near-real-time listening)

    /// Where the reading of [text] stands: its sentences and the one being worked on.
    private func publish(_ progress: SentenceProgress?, message: String? = nil) {
        self.progress = progress
        if let message { taskMessage = message }
    }

    private func note() -> String { live.map { "・" + $0.describe(autoplay: true) } ?? "" }

    func speak() {
        guard canSpeak else { return }
        let sentences = TextPrep.splitSentences(text)
        guard !sentences.isEmpty else { status = "読み上げたい文章を入力してください"; return }
        releaseLive()
        player.stop()
        holdPrefetch()
        isBusy = true; status = ""
        readingSentences = sentences
        publish(SentenceProgress(index: 0, count: sentences.count, stage: .load), message: "音声を準備中")
        let token = CancelToken()
        speakToken = token
        let spoken = text
        let profile = self.profile, paths = self.paths, setup = self.setup, host = self.host
        let directory = paths.modelDirectory(profile)
        let steps = setup.steps(profile)
        let id = UUID().uuidString
        let title = String(spoken.split(whereSeparator: \.isWhitespace).joined(separator: " ").prefix(40))
        let voiceURL = paths.voiceFile
        let defaults = self.defaults
        Task {
            let background = UIApplication.shared.beginBackgroundTask(withName: "voiceclone-speech")
            defer { if background != .invalid { UIApplication.shared.endBackgroundTask(background) } }
            var job: URL?
            do {
                // the settings this reading runs with (prepared once), and its keys
                let prepared = try await host.runPlain { () -> (EngineConfig, String, String) in
                    if setup.choice.speedFirst && setup.light8Adopted == nil {
                        Task { @MainActor in self.taskMessage = "初回だけ、この端末に合う設定を確かめています" }
                        setup.checkLight8IfNeeded(profile: profile, cancelled: { token.isCancelled })
                    }
                    let config = setup.config(profile: profile, directory: directory)
                    return (config, try SynthesisCache.voiceHash(voiceURL), SynthesisCache.modelIdentity(profile: profile, modelDirectory: directory))
                }
                let (config, voiceHash, modelIdentity) = prepared
                if token.isCancelled { throw EngineError.cancelled }
                let signature = setup.signature(config), recipe = setup.recipe(config)
                let key = SynthesisCache.key(text: spoken, voiceHash: voiceHash, modelIdentity: modelIdentity, steps: steps, settings: signature, recipe: recipe)
                let cache = SynthesisCache(directory: paths.synthesisCache)
                if let reused = cache.find(key) {
                    let reading = LiveReading.complete(id: id, file: reused, title: title, changed: { Task { @MainActor in self.liveChanged() } })
                    beginLive(reading)
                    finishReading(file: reused, text: spoken, title: title)
                    publish(nil, message: "")
                    status = "生成済みの音声を再利用しました（再生成なし）。最初から再生します"
                    isBusy = false
                    return
                }
                let context = SentenceStore.context(voiceHash: voiceHash, modelIdentity: modelIdentity, steps: steps, settings: signature, recipe: recipe)
                let store = SentenceStore(directory: paths.sentenceStore)
                let keys = sentences.indices.map { SentenceStore.key(context, index: $0, sentence: sentences[$0]) }
                let rateKey = "live_rate|\(modelIdentity)|\(signature)|\(config.threads)|\(steps)"
                let planner = LeadPlanner(sentences: sentences, priorRate: Double(defaults.string(forKey: rateKey) ?? ""),
                                          priorSecondsPerChar: Double(defaults.string(forKey: "live_spc") ?? ""))
                let folder = paths.jobs.appendingPathComponent(id, isDirectory: true)
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                job = folder
                let wav = folder.appendingPathComponent("audio.wav")
                let writer = try WavFileWriter(url: wav)
                let reading = LiveReading(id: id, file: wav, title: title, planner: planner, changed: { Task { @MainActor in self.liveChanged() } })
                beginLive(reading)
                let voice = try Voice.load(from: voiceURL)
                var starts = [Int](repeating: -1, count: sentences.count), ends = [Int](repeating: -1, count: sentences.count)
                let show: (Int, SynthesisStage, Double, String) -> Void = { index, stage, fraction, prefix in
                    Task { @MainActor in
                        let progress = SentenceProgress(index: index, count: sentences.count, stage: stage, fraction: fraction)
                        self.publish(progress, message: "\(prefix) \(index + 1)/\(sentences.count)・\(stage.label)" + self.note())
                    }
                }
                func emit(_ audio: [Float]) throws {
                    if token.isCancelled { throw EngineError.cancelled }
                    try writer.append(audio)
                    reading.samples = writer.samples
                }
                // stored sentences at the start need no engine
                var leading = 0
                while leading < sentences.count, let stored = store.find(keys[leading]) {
                    show(leading, .wave, 1, "音声を準備中")
                    starts[leading] = writer.samples
                    var offset = 0
                    while offset < stored.count { let n = min(Self.storedPiece, stored.count - offset); try emit(Array(stored[offset..<(offset + n)])); offset += n }
                    ends[leading] = writer.samples
                    planner.finished(index: leading, seconds: Double(stored.count) / Double(AudioDsp.sampleRate), now: LiveReading.clockNow(), measured: false)
                    leading += 1
                }
                if leading < sentences.count {
                    try await host.run(config: { config }) { engine, runner, config in
                        // the one-time loading is not the generation speed
                        if !config.lowMemory {
                            show(leading, .load, 0, "音声を準備中")
                            for graph in ["text_encoder", "duration", "context_kv", "dit_step", IrodoriEngine.lightDecoderGraph, "dacvae_decode"]
                            where graph != (config.lightDecoder != nil ? "dacvae_decode" : IrodoriEngine.lightDecoderGraph) {
                                if token.isCancelled { throw EngineError.cancelled }
                                try runner.open(graph)
                            }
                        }
                        planner.begin(now: LiveReading.clockNow())
                        for index in leading..<sentences.count {
                            if token.isCancelled { throw EngineError.cancelled }
                            starts[index] = writer.samples
                            if let stored = store.find(keys[index]) {
                                show(index, .wave, 1, "音声を生成中")
                                try emit(stored)
                                planner.finished(index: index, seconds: Double(stored.count) / Double(AudioDsp.sampleRate), now: LiveReading.clockNow(), measured: false)
                            } else {
                                var pieces = [Float]()
                                _ = try engine.synth(voice: voice, text: sentences[index], steps: steps, seed: Int64(index), cancelled: { token.isCancelled },
                                                     stage: { stage, fraction in show(index, stage, fraction, "音声を生成中") }) { audio in
                                    try emit(audio); pieces += audio
                                }
                                planner.finished(index: index, seconds: Double(pieces.count) / Double(AudioDsp.sampleRate), now: LiveReading.clockNow())
                                try? store.store(keys[index], samples: pieces)
                            }
                            ends[index] = writer.samples
                        }
                    }
                }
                try writer.close()
                let saved = try cache.store(key, source: wav)
                if starts.allSatisfy({ $0 >= 0 }) && ends.allSatisfy({ $0 >= 0 }) {
                    try? SentenceTimeline.write(saved, SentenceTimeline(profile: profile.rawValue, steps: steps, voice: voiceHash,
                        sentences: sentences.indices.map { SentenceTimeline.Sentence(text: sentences[$0], seed: Int64($0), start: starts[$0], end: ends[$0]) }))
                }
                positions.move(from: PlaybackPositions.liveKey(id), to: Self.positionKey(saved))
                reading.finish(file: saved, complete: true)
                if let rate = planner.measuredRate() { defaults.set(String(rate), forKey: rateKey) }
                if let spc = planner.measuredSecondsPerCharacter() { defaults.set(String(spc), forKey: "live_spc") }
                try? FileManager.default.removeItem(at: folder)
                finishReading(file: saved, text: spoken, title: title)
                publish(SentenceProgress(index: sentences.count, count: sentences.count, stage: nil, fraction: 1), message: "生成完了" + note())
                status = "音声を生成しました。" + (reading.listened ? "再生を続けています" : "最初から聞けます") + "（同じ条件では保存済みの音声を再利用できます）"
            } catch {
                let stopped = (error as? EngineError) == .cancelled
                if let reading = live, !reading.finished {
                    let file = reading.file
                    reading.finish(file: SynthesisCache.isCompleteWave(file) ? file : nil, complete: false)
                }
                status = stopped ? "生成を停止しました" : error.localizedDescription
                if let job, live?.listened != true { try? FileManager.default.removeItem(at: job) }
            }
            isBusy = false
            readingSentences = []
            progress = nil
            taskMessage = ""
            resumePrefetch()
        }
    }

    func stopSpeaking() { speakToken?.cancel(); host.cancel() }

    static let storedPiece = AudioDsp.sampleRate / 2

    /// The key under which a file's listening position is kept (its name: the app's folder changes with updates).
    static func positionKey(_ url: URL) -> String { url.lastPathComponent }

    private func finishReading(file: URL, text spoken: String, title: String) {
        lastAudio = file
        lastAudioTitle = String(spoken.trimmingCharacters(in: .whitespacesAndNewlines).prefix(60))
        defaults.set(file.lastPathComponent, forKey: "last_audio_name")
        defaults.set(file.deletingLastPathComponent().lastPathComponent, forKey: "last_audio_folder")
        defaults.set(lastAudioTitle, forKey: "last_audio_title")
        timeline = SentenceTimeline.read(file)
    }

    // MARK: - near-real-time listening

    private func beginLive(_ reading: LiveReading) {
        live = reading
        liveTick += 1
        startTicker()
    }

    /// The reading's state changed (ready, finished): start listening by itself when it may.
    private func liveChanged() {
        liveTick += 1
        if demoScene != nil { return }
        guard let reading = live else { return }
        if livePlayer == nil, reading.pending, reading.autoplayAllowed, reading.ready(), reading.samples > 0 { listenLive() }
    }

    private func startTicker() {
        guard ticker == nil else { return }
        ticker = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
    }

    private func tick() {
        guard let reading = live else { ticker?.invalidate(); ticker = nil; return }
        liveChanged()
        if let livePlayer {
            ticks += 1
            if ticks % 8 == 0 || livePlayer.paused { saveLivePosition() }
            if livePlayer.ended {
                positions.clear(livePositionKey(reading))
                releaseLive(keepPosition: false)
                if let lastAudio { try? player.load(lastAudio, title: lastAudioTitle) }
            }
        } else if reading.finished && (!reading.pending || !reading.autoplayAllowed) {
            // nobody listens: the finished audio goes to the normal player
            releaseLive()
            if let lastAudio { try? player.load(lastAudio, title: lastAudioTitle) }
        }
    }

    private func livePositionKey(_ reading: LiveReading) -> String {
        if reading.finished, let file = reading.finalFile { return Self.positionKey(file) }
        return PlaybackPositions.liveKey(reading.id)
    }

    private func saveLivePosition() {
        guard let reading = live, let livePlayer else { return }
        positions.save(livePositionKey(reading), ms: Int(livePlayer.positionSeconds * 1000), durationMs: reading.finished ? Int(reading.totalSeconds() * 1000) : 0)
    }

    /// Starts (or resumes) listening to the reading from the start, or where the user stopped.
    func listenLive() {
        guard let reading = live else { return }
        if let livePlayer { livePlayer.play(); liveTick += 1; return }
        guard reading.ready() || reading.finished, reading.samples > 0 else { return }
        player.stop()
        let start = positions.get(livePositionKey(reading)).map { min($0 * AudioDsp.sampleRate / 1000, reading.samples) } ?? 0
        do {
            livePlayer = try LivePlayer(reading: reading, start: start) { [weak self] in Task { @MainActor in self?.liveTick += 1 } }
            reading.listened = true
            livePlayer?.play()
        } catch { status = "音声を再生できませんでした" }
        liveTick += 1
    }

    func toggleLive() {
        guard let livePlayer else { listenLive(); return }
        if livePlayer.playing { livePlayer.pause(); saveLivePosition() } else { livePlayer.play() }
        liveTick += 1
    }

    func seekLive(_ seconds: Double) { livePlayer?.seek(seconds: seconds); liveTick += 1 }

    /// Ends listening to the live reading (the finished audio stays available in the normal player).
    private func releaseLive(keepPosition: Bool = true) {
        if keepPosition { saveLivePosition() }
        livePlayer?.release(); livePlayer = nil
        if let reading = live, reading.finished { live = nil }
        liveTick += 1
    }

    /// Plays the finished audio in the normal player (the live reading is no longer offered).
    func playSaved() {
        if let reading = live { reading.dismissed = true; releaseLive() }
        openLastAudio()
        player.toggle()
    }

    /// The reading shown by the players: being generated, or being listened to.
    var liveShown: LiveReading? {
        guard let reading = live else { return nil }
        return (!reading.finished || livePlayer != nil) ? reading : nil
    }

    // MARK: - the sentence being heard, made again

    /// The sentence at the normal player's position, when the audio has a timeline.
    var currentSentence: (index: Int, text: String)? {
        guard let timeline, liveShown == nil else { return nil }
        guard let index = timeline.at(ms: Int(player.position * 1000)) else { return nil }
        return (index, timeline.sentences[index].text)
    }

    var canRemake: Bool { currentSentence != nil && !isBusy && modelReady && voiceReady }

    func remakeSentence(index: Int, text newText: String) {
        guard canRemake, let source = lastAudio, let timeline, timeline.sentences.indices.contains(index) else { return }
        player.pause()
        isBusy = true; status = "\(index + 1)文目を作り直しています"
        holdPrefetch()
        let old = timeline.sentences[index]
        let trimmed = newText.trimmingCharacters(in: .whitespacesAndNewlines)
        let text = trimmed.isEmpty ? old.text : trimmed
        // the same text: another take; changed text (e.g. a reading written in kana): that text
        let seed = text == old.text ? old.seed + SentenceTimeline.remakeSeedStep : old.seed
        let profile = self.profile, paths = self.paths, setup = self.setup, host = self.host
        let directory = paths.modelDirectory(profile)
        let voiceURL = paths.voiceFile
        let token = CancelToken()
        speakToken = token
        Task {
            do {
                guard timeline.profile == profile.rawValue else { throw EngineError.message("モデルが変わったため作り直せません") }
                let voiceHash = try SynthesisCache.voiceHash(voiceURL)
                guard timeline.voice == voiceHash else { throw EngineError.message("使用中の声が変わったため作り直せません") }
                let voice = try Voice.load(from: voiceURL)
                let audio = try await host.run(config: { setup.config(profile: profile, directory: directory) }) { engine, _, _ -> [Float] in
                    var pieces = [Float]()
                    _ = try engine.synth(voice: voice, text: text, steps: timeline.steps, seed: seed, cancelled: { token.isCancelled }) { pieces += $0 }
                    return pieces
                }
                let target = paths.edited.appendingPathComponent("\(UUID().uuidString).wav")
                let updated = try SentenceTimeline.splice(source: source, timeline: timeline, index: index, text: text, seed: seed, audio: audio, target: target)
                // older edited copies go (the one in use stays)
                let files = ((try? FileManager.default.contentsOfDirectory(at: paths.edited, includingPropertiesForKeys: [.contentModificationDateKey])) ?? [])
                    .filter { $0.pathExtension == "wav" && $0 != target }
                    .sorted { (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate ?? .distantPast) ?? .distantPast >
                              (try? $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate ?? .distantPast) ?? .distantPast }
                for file in files.dropFirst(Self.remakeKeep - 1) { try? FileManager.default.removeItem(at: file); try? FileManager.default.removeItem(at: SentenceTimeline.file(file)) }
                finishReading(file: target, text: updated.text, title: lastAudioTitle)
                try player.load(target, title: lastAudioTitle)
                player.seek(to: Double(updated.sentences[index].start) / Double(AudioDsp.sampleRate))
                player.play()
                status = "\(index + 1)文目を作り直しました。その文から再生します"
            } catch {
                status = (error as? EngineError) == .cancelled ? "作り直しを停止しました" : error.localizedDescription
            }
            isBusy = false
            resumePrefetch()
        }
    }

    static let remakeKeep = 3

    // MARK: - sentences made while typing (proposal 8 of the Android app)

    /// The text changed: the finished sentences are generated ahead (after a short pause in typing).
    func textChanged() {
        prefetchText.set(text)
        schedulePrefetch()
    }

    func setForeground(_ active: Bool) {
        foreground = active
        if active { schedulePrefetch() } else { prefetchAbort.cancel() }
    }

    private func schedulePrefetch() {
        prefetchDelay?.cancel()
        if demoScene != nil { return }
        guard foreground, modelReady, voiceReady, !isBusy, setup.choice.prefetch else { return }
        prefetchDelay = Task {
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            if Task.isCancelled { return }
            startPrefetch()
        }
    }

    private func holdPrefetch() { prefetchDelay?.cancel(); prefetchHold.cancel() }
    private func resumePrefetch() { schedulePrefetch() }

    private func startPrefetch() {
        guard !prefetching, foreground, modelReady, voiceReady, !isBusy else { return }
        prefetching = true
        let abort = CancelToken(), hold = CancelToken()
        prefetchAbort = abort; prefetchHold = hold
        let profile = self.profile, paths = self.paths, setup = self.setup, host = self.host, textBox = prefetchText
        let directory = paths.modelDirectory(profile), voiceURL = paths.voiceFile
        let steps = setup.steps(profile)
        Task {
            defer { prefetching = false }
            do {
                let voice = try Voice.load(from: voiceURL)
                let voiceHash = try SynthesisCache.voiceHash(voiceURL)
                let store = SentenceStore(directory: paths.sentenceStore)
                while !abort.isCancelled && !hold.isCancelled {
                    let more = try await host.run(config: { setup.config(profile: profile, directory: directory) }) { engine, _, config -> Bool in
                        if abort.isCancelled || hold.isCancelled { return false }
                        let context = SentenceStore.context(voiceHash: voiceHash, modelIdentity: SynthesisCache.modelIdentity(profile: profile, modelDirectory: directory),
                                                            steps: steps, settings: setup.signature(config), recipe: setup.recipe(config))
                        let sentences = SentenceStore.finishedSentences(textBox.get())
                        guard let index = sentences.indices.first(where: { !store.contains(SentenceStore.key(context, index: $0, sentence: sentences[$0])) }) else { return false }
                        var pieces = [Float]()
                        _ = try engine.synth(voice: voice, text: sentences[index], steps: steps, seed: Int64(index), cancelled: { abort.isCancelled }) { pieces += $0 }
                        try store.store(SentenceStore.key(context, index: index, sentence: sentences[index]), samples: pieces)
                        return true
                    }
                    if !more { break }
                }
            } catch {}
        }
    }

    // MARK: - text files

    func importTextFile(_ url: URL) {
        Task {
            do {
                let loaded = try await Task.detached { () -> TextFileReader.Loaded in
                    let scoped = url.startAccessingSecurityScopedResource()
                    defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                    let (data, cut) = try TextFileReader.readBytes(from: url)
                    return try TextFileReader.load(data, name: url.lastPathComponent, cut: cut)
                }.value
                text = loaded.text
                status = "「\(url.lastPathComponent)」を読み込みました（\(loaded.text.count)文字）" + (loaded.truncated ? "。長いため先頭の約\(TextFileReader.maxChars)文字までです" : "")
            } catch { status = (error as? TextFileReader.NotTextError)?.message ?? "ファイルを読み込めませんでした" }
        }
    }

    // MARK: - data

    func deleteAllData() {
        guard !isBusy, !isRecording else { return }
        releaseLive(keepPosition: false); live = nil
        player.stop()
        library.clear()
        for folder in [paths.synthesisCache, paths.sentenceStore, paths.jobs, paths.edited] { try? FileManager.default.removeItem(at: folder) }
        for folder in [paths.synthesisCache, paths.jobs, paths.edited] { try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        for key in ["last_audio_name", "last_audio_folder", "last_audio_title", "playback_positions"] { defaults.removeObject(forKey: key) }
        timeline = nil
        clipStore.clear()
        try? FileManager.default.removeItem(at: paths.cache)
        try? FileManager.default.createDirectory(at: paths.cache, withIntermediateDirectories: true)
        for key in ["draft_text", "voice_consent", "prompt_index"] { defaults.removeObject(forKey: key) }
        lastAudio = nil; lastAudioTitle = ""; voiceConsent = false; promptIndex = 0
        text = "こんにちは。これは、私の声をもとにスマートフォンの中だけで作った音声です。"
        refreshVoices(); refreshClips()
        status = "録音・登録した声・生成した音声をすべて削除しました"
    }

    func deleteModel() {
        guard !isBusy else { return }
        host.unload()
        prefetchAbort.cancel()
        try? FileManager.default.removeItem(at: paths.modelDirectory(profile))
        modelState = .missing
        refreshModelState()
    }
}
