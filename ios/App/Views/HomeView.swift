import SwiftUI
import UniformTypeIdentifiers
import VoiceCloneCore

struct HomeView: View {
    @EnvironmentObject private var model: AppModel
    @Binding var showPlayer: Bool
    @Binding var showSettings: Bool
    @State private var confirmDownload = false
    @State private var importingText = false
    @State private var showLibrary = false

    /// The text field keeps one height (8 lines, the Android app's build 137); longer text scrolls inside it.
    static let textLines = 8
    static var textHeight: CGFloat { ceil(UIFont.systemFont(ofSize: 18).lineHeight * 1.25 * CGFloat(textLines)) + 16 }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                header
                if let line = statusLine { Text(line).font(.system(size: 14)).foregroundColor(Palette.muted).fixedSize(horizontal: false, vertical: true) }
                if model.isBusy && !model.taskMessage.isEmpty { taskCard }
                if !model.modelReady { setupCard } else if !model.voiceReady { registerCard } else { readCard }
            }
            .padding(.horizontal, 20).padding(.vertical, 12)
        }
        .background(Color.white.ignoresSafeArea())
        .onAppear { model.refreshModelState(); model.refreshVoices() }
        .sheet(isPresented: $showLibrary) {
            NavigationStack { LibraryView(openPlayer: { showPlayer = true }) }.tint(Palette.primary)
        }
        .navigationDestination(isPresented: $model.openVoiceScreen) { VoiceView() }
    }

    private var header: some View {
        HStack {
            Wordmark()
            Spacer()
            if model.modelReady {
                Button { showLibrary = true } label: {
                    Image(systemName: "books.vertical").font(.system(size: 19, weight: .medium)).foregroundColor(Palette.ink)
                        .frame(width: 48, height: 48).background(Circle().fill(Palette.card))
                }
                .accessibilityLabel("ライブラリ")
            }
            Button { showSettings = true } label: {
                Image(systemName: "gearshape").font(.system(size: 20, weight: .medium)).foregroundColor(Palette.ink)
                    .frame(width: 48, height: 48).background(Circle().fill(Palette.card))
            }
            .accessibilityLabel("設定")
        }
    }

    /// One line under the header: what is happening now, or the last result.
    private var statusLine: String? {
        if model.isBusy, let progress = model.progress, let stage = progress.stage, !progress.finished {
            return "音声を生成中 \(progress.index + 1)/\(progress.count)・\(stage.label)"
        }
        if !model.status.isEmpty { return model.status }
        if model.modelReady && model.voiceReady { return "準備完了。画面を閉じても生成・再生を続けます" }
        return nil
    }

    private var taskCard: some View {
        Card(background: Palette.pale) {
            Text("バックグラウンドで処理中").font(.system(size: 16, weight: .bold)).foregroundColor(Palette.onPale)
            Text(model.taskMessage).font(.system(size: 14)).foregroundColor(Palette.ink).fixedSize(horizontal: false, vertical: true)
            ProgressView(value: Double(model.progress?.percent ?? 0), total: 100).tint(Palette.primary)
            Button { model.stopSpeaking() } label: { Text("処理を停止") }.buttonStyle(PillButtonStyle(.white))
        }
    }

    // MARK: first step: download the model once

    private var setupCard: some View {
        VStack(spacing: 14) {
            MarkView(size: 104).padding(.top, 12)
            Text("読み上げの準備をします").font(.system(size: 24, weight: .bold)).foregroundColor(Palette.ink)
            switch model.modelState {
            case .downloading(let fraction, let message):
                ProgressView(value: fraction).tint(Palette.primary)
                Text("\(message) \(Int(fraction * 100))%").font(.system(size: 14)).foregroundColor(Palette.muted)
                Text("画面を閉じても、他のアプリを使っていても進みます。").font(.system(size: 13)).foregroundColor(Palette.muted)
                Button("中止") { model.cancelModelDownload() }.buttonStyle(PillButtonStyle())
            case .installing(let message):
                ProgressView().tint(Palette.primary)
                Text(message).font(.system(size: 14)).foregroundColor(Palette.muted)
            case .failed(let message):
                Text(message).font(.system(size: 14)).foregroundColor(Palette.accent)
                Button("もう一度試す") { confirmDownload = true }.buttonStyle(PillButtonStyle(primary: true))
            default:
                Text("ダウンロードは最初の1回だけ。画面を閉じても進み、終わると、この案内は消えます。")
                    .font(.system(size: 14)).foregroundColor(Palette.muted).multilineTextAlignment(.center)
                Button("モデルの準備を始める") { confirmDownload = true }.buttonStyle(PillButtonStyle(primary: true))
            }
        }
        .frame(maxWidth: .infinity)
        .confirmationDialog("読み上げの準備", isPresented: $confirmDownload, titleVisibility: .visible) {
            Button("始める") { model.startModelDownload() }
            Button("キャンセル", role: .cancel) {}
        } message: {
            Text("約1.1 GBを取得します（Wi-Fi推奨）。最初の1回だけで、画面を閉じても続きます。")
        }
    }

    // MARK: second step: register a voice

    private var registerCard: some View {
        VStack(spacing: 14) {
            MarkView(size: 104).padding(.top, 12)
            Text("あなたの声を登録します").font(.system(size: 24, weight: .bold)).foregroundColor(Palette.ink)
            Text("好きなことを30秒ほど話すだけで登録できます。").font(.system(size: 14)).foregroundColor(Palette.muted)
            NavigationLink { VoiceView() } label: { Text("声を登録する") }.buttonStyle(PillButtonStyle(primary: true))
        }
        .frame(maxWidth: .infinity)
    }

    // MARK: everyday use: type or load text, then read it aloud

    private var readCard: some View {
        VStack(spacing: 16) {
            Card {
                Text("読ませる文章").font(.system(size: 18, weight: .bold)).foregroundColor(Palette.ink)
                if model.voices.count >= 2 { voiceChips }
                if model.isBusy && !model.readingSentences.isEmpty {
                    LyricsBox(sentences: model.readingSentences, progress: model.progress)
                    Button {} label: { Text("音声を生成しています…") }.buttonStyle(PillButtonStyle(primary: true)).disabled(true)
                } else {
                    Button { importingText = true } label: { Text("ファイルから文章を読み込む") }.buttonStyle(PillButtonStyle()).disabled(model.isBusy)
                    Text("txt・md・html（最大2万文字）").font(.system(size: 13)).foregroundColor(Palette.muted)
                    TextEditor(text: $model.text)
                        .font(.system(size: 18)).foregroundColor(Palette.ink)
                        .scrollContentBackground(.hidden)
                        .frame(height: Self.textHeight)
                        .padding(12)
                        .background(RoundedRectangle(cornerRadius: 20).fill(Color.white))
                        .overlay(RoundedRectangle(cornerRadius: 20).stroke(Palette.border, lineWidth: 1))
                        .accessibilityLabel("読ませる文章")
                    Button { model.speak() } label: { Text("この声で読み上げる") }.buttonStyle(PillButtonStyle(primary: true)).disabled(!model.canSpeak)
                }
            }
            if let reading = model.liveShown {
                LiveMiniPlayer(reading: reading, player: model.livePlayer, tick: model.liveTick) { showPlayer = true; model.listenLive() }
            } else if model.lastAudio != nil {
                MiniPlayerView(player: model.player, title: model.lastAudioTitle) {
                    showPlayer = true
                    if !model.player.isPlaying { model.playSaved() }
                }
            }
            NavigationLink { VoiceView() } label: { Text("声を追加・管理する") }.buttonStyle(PillButtonStyle()).disabled(model.isBusy)
        }
        .fileImporter(isPresented: $importingText, allowedContentTypes: [.item], allowsMultipleSelection: false) { result in
            if case .success(let urls) = result, let url = urls.first { model.importTextFile(url) }
        }
    }

    private var voiceChips: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("話す声（タップで切り替え）").font(.system(size: 13)).foregroundColor(Palette.muted)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(model.voices, id: \.id) { voice in
                        let active = voice.id == model.activeVoiceId
                        Button { model.switchVoice(voice.id) } label: {
                            Text(voice.name).font(.system(size: 15, weight: .semibold))
                                .foregroundColor(active ? .white : Palette.onPale)
                                .padding(.horizontal, 18).frame(minHeight: 44)
                                .background(Capsule().fill(active ? Palette.primary : Palette.pale))
                        }
                        .disabled(model.isBusy)
                        .accessibilityLabel(voice.name + (active ? "、選択中" : ""))
                    }
                }
            }
        }
    }
}

/// The sentences of the reading being generated, like song lyrics: the one being made is large in the middle,
/// its characters fill with orange while its audio is written; finished ones above, the next ones below.
struct LyricsBox: View {
    let sentences: [String]
    let progress: SentenceProgress?

    private var active: Int { min(progress?.index ?? 0, sentences.count) }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("いま生成している文").font(.system(size: 14, weight: .bold)).foregroundColor(Palette.accent)
                Spacer()
                Text("\(min(active + 1, sentences.count)) / \(sentences.count)").font(.system(size: 14)).foregroundColor(Palette.muted)
            }
            ScrollViewReader { proxy in
                ScrollView(showsIndicators: false) {
                    VStack(alignment: .leading, spacing: 14) {
                        Color.clear.frame(height: 110)
                        ForEach(sentences.indices, id: \.self) { index in line(index).id(index) }
                        Color.clear.frame(height: 160)
                    }
                }
                .frame(height: 320)
                .mask(LinearGradient(stops: [.init(color: .clear, location: 0), .init(color: .black, location: 0.12),
                                             .init(color: .black, location: 0.85), .init(color: .clear, location: 1)],
                                     startPoint: .top, endPoint: .bottom))
                .onChange(of: active) { index in withAnimation(.easeInOut(duration: 0.35)) { proxy.scrollTo(min(index, sentences.count - 1), anchor: UnitPoint(x: 0, y: 0.42)) } }
                .onAppear { proxy.scrollTo(min(active, sentences.count - 1), anchor: UnitPoint(x: 0, y: 0.42)) }
            }
            if let progress, let stage = progress.stage, !progress.finished {
                HStack(spacing: 8) {
                    Circle().fill(Palette.primary).frame(width: 8, height: 8)
                    Text("\(stage.label)・\(progress.percent)%").font(.system(size: 14)).foregroundColor(Palette.muted)
                }
            }
        }
        .padding(16)
        .background(RoundedRectangle(cornerRadius: 20).fill(Color.white))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(active >= sentences.count ? "\(sentences.count)文すべて生成しました" : "\(active + 1)文目（全\(sentences.count)文）を生成中：\(sentences[active])")
    }

    @ViewBuilder private func line(_ index: Int) -> some View {
        let text = sentences[index]
        if index == active {
            karaoke(text).font(.system(size: 24, weight: .bold))
                .padding(.horizontal, 10).padding(.vertical, 8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 14).fill(Palette.pale))
        } else {
            Text(text).font(.system(size: 17, weight: .medium))
                .foregroundColor(index < active ? Palette.muted : Palette.ink.opacity(0.35))
                .padding(.horizontal, 10)
        }
    }

    /// The characters already turned into audio are orange (only while the audio is written).
    private func karaoke(_ text: String) -> Text {
        guard let progress, progress.stage == .wave else { return Text(text).foregroundColor(Palette.ink) }
        let characters = Array(text)
        let done = min(characters.count, Int((Double(characters.count) * progress.fraction).rounded()))
        return Text(String(characters[..<done])).foregroundColor(Palette.accent) + Text(String(characters[done...])).foregroundColor(Palette.ink)
    }
}

/// The mini player for a reading that is being generated: listen from the start while the rest is made.
struct LiveMiniPlayer: View {
    let reading: LiveReading
    let player: LivePlayer?
    let tick: Int
    let onOpen: () -> Void

    var body: some View {
        let state = LiveState(reading: reading, player: player)
        Button(action: onOpen) {
            HStack(spacing: 14) {
                ZStack {
                    Circle().fill(Palette.primary)
                    Image(systemName: state.playing ? "pause.fill" : "play.fill").foregroundColor(.white)
                }
                .frame(width: 48, height: 48)
                .opacity(state.ready ? 1 : 0.4)
                VStack(alignment: .leading, spacing: 2) {
                    Text(state.ready ? "最初から聞く" : "最初から聞けるまで準備中").font(.system(size: 16, weight: .bold)).foregroundColor(Palette.ink)
                    Text(state.text).font(.system(size: 13)).foregroundColor(Palette.muted).lineLimit(2)
                }
                Spacer()
                Text(state.listening ? "\(clock(state.position)) / \(state.about)\(clock(state.total))" : state.about + clock(state.total))
                    .font(.system(size: 13)).foregroundColor(Palette.muted)
            }
            .padding(16)
            .background(RoundedRectangle(cornerRadius: 24).fill(Color.white))
            .overlay(RoundedRectangle(cornerRadius: 24).stroke(Palette.border, lineWidth: 1))
        }
    }
}

/// What the players show for a live reading (as the Android app's updateLivePlayer).
struct LiveState {
    let listening: Bool, playing: Bool, waiting: Bool, ready: Bool
    let position: Double, generated: Double, total: Double
    let about: String, text: String

    init(reading: LiveReading, player: LivePlayer?) {
        listening = player != nil
        playing = player?.playing ?? false
        waiting = player?.waiting ?? false
        ready = listening || (reading.ready() && reading.samples > 0)
        position = player?.positionSeconds ?? 0
        generated = reading.availableSeconds
        total = reading.totalSeconds()
        about = reading.finished ? "" : "約"
        if listening && waiting {
            text = "生成を待っています" + (reading.resumeSeconds(position).map { "・あと約\(LiveReading.clock($0))で再開" } ?? "")
        } else if listening && playing {
            text = reading.finished ? "再生中" : "再生中・生成は先へ進んでいます"
        } else if listening {
            text = "一時停止中"
        } else {
            text = reading.describe(autoplay: true)
        }
    }
}

/// The compact player under the read button; tapping it opens the full-screen player and starts playing.
struct MiniPlayerView: View {
    @ObservedObject var player: PlaybackController
    let title: String
    let onOpen: () -> Void

    var body: some View {
        Button(action: onOpen) {
            HStack(spacing: 14) {
                ZStack {
                    Circle().fill(Palette.primary)
                    Image(systemName: player.isPlaying ? "pause.fill" : "play.fill").foregroundColor(.white)
                }
                .frame(width: 48, height: 48)
                VStack(alignment: .leading, spacing: 2) {
                    Text("できた音声を聞く").font(.system(size: 16, weight: .bold)).foregroundColor(Palette.ink)
                    Text(title).font(.system(size: 13)).foregroundColor(Palette.muted).lineLimit(1)
                }
                Spacer()
                Text(clock(player.duration)).font(.system(size: 13)).foregroundColor(Palette.muted)
            }
            .padding(16)
            .background(RoundedRectangle(cornerRadius: 24).fill(Color.white))
            .overlay(RoundedRectangle(cornerRadius: 24).stroke(Palette.border, lineWidth: 1))
        }
    }
}
