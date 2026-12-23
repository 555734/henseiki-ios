import SwiftUI
import UniformTypeIdentifiers
import VoiceCloneCore

/// A WAV file the user can save to Files.
struct WavDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.wav] }
    var data: Data
    init(data: Data) { self.data = data }
    init(configuration: ReadConfiguration) throws { data = configuration.file.regularFileContents ?? Data() }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper { FileWrapper(regularFileWithContents: data) }
}

/// Full-screen player in the style of a music app: title, seek bar, transport, speed and sleep timer, the whole text
/// with the sentence being heard marked (tap a sentence to play from it), bookmarks, then save and share.
/// While a reading is being generated it plays what is there and shows the rest as still to come.
struct PlayerView: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var showLibrary = false

    var body: some View {
        Group {
            if let reading = model.liveShown {
                LivePlayerContent(reading: reading, tick: model.liveTick, close: { dismiss() }, library: { showLibrary = true })
            } else {
                PlayerContent(player: model.player, title: model.lastAudioTitle, url: model.lastAudio, fileName: model.suggestedFileName,
                              close: { dismiss() }, library: { showLibrary = true })
            }
        }
        .sheet(isPresented: $showLibrary) {
            NavigationStack { LibraryView(openPlayer: {}) }.tint(Palette.primary)
        }
    }
}

private struct PlayerFrame<Controls: View>: View {
    let title: String
    let close: () -> Void
    let library: () -> Void
    @ViewBuilder let controls: () -> Controls

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Button(action: close) { Image(systemName: "chevron.down").font(.system(size: 20, weight: .semibold)).foregroundColor(Palette.ink).frame(width: 48, height: 48) }
                    .accessibilityLabel("閉じる")
                Spacer()
                Text("再生中").font(.system(size: 14, weight: .medium)).foregroundColor(Palette.muted)
                Spacer()
                Button(action: library) { Image(systemName: "books.vertical").font(.system(size: 20)).foregroundColor(Palette.ink).frame(width: 48, height: 48) }
                    .accessibilityLabel("ライブラリ")
            }
            .padding(.horizontal, 12)
            ScrollView {
                VStack(spacing: 18) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(title.isEmpty ? "音声" : title).font(.system(size: 22, weight: .bold)).foregroundColor(Palette.ink).lineLimit(3)
                        Text("超すご変声機くん ・ あなたの声").font(.system(size: 15)).foregroundColor(Palette.muted)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    controls()
                }
                .padding(.horizontal, 24).padding(.bottom, 24)
            }
        }
        .background(Color.white.ignoresSafeArea())
    }
}

/// A seek bar with a lighter part for what is generated so far.
private struct SeekBar: View {
    let position: Double
    let buffered: Double?
    let total: Double
    let seek: (Double) -> Void
    @State private var dragging: Double?

    var body: some View {
        GeometryReader { geometry in
            let width = geometry.size.width
            let shown = dragging ?? position
            let fraction = total > 0 ? min(1, max(0, shown / total)) : 0
            ZStack(alignment: .leading) {
                Capsule().fill(Palette.border).frame(height: 6)
                if let buffered { Capsule().fill(Palette.buffered).frame(width: width * min(1, max(0, buffered / max(total, 0.1))), height: 6) }
                Capsule().fill(Palette.primary).frame(width: width * fraction, height: 6)
                Circle().fill(Palette.primary).frame(width: 18, height: 18).offset(x: width * fraction - 9)
            }
            .frame(height: 32)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { value in dragging = max(0, min(1, value.location.x / max(width, 1))) * total }
                .onEnded { _ in if let dragging { seek(dragging) }; dragging = nil })
        }
        .frame(height: 32)
        .accessibilityElement()
        .accessibilityLabel("再生位置")
        .accessibilityValue(clock(position))
        .accessibilityAdjustableAction { direction in seek(direction == .increment ? position + 10 : max(0, position - 10)) }
    }
}

/// Previous sentence, back 10 s, play/pause, on 10 s, next sentence.
private struct Transport: View {
    @EnvironmentObject private var model: AppModel
    let playing: Bool
    let enabled: Bool
    let back: () -> Void
    let toggle: () -> Void
    let forward: () -> Void

    var body: some View {
        HStack(spacing: 18) {
            Button { model.stepSentence(-1) } label: { Image(systemName: "backward.end.fill").font(.system(size: 24)).foregroundColor(Palette.ink) }
                .accessibilityLabel("前の文")
            Button(action: back) { Image(systemName: "gobackward.10").font(.system(size: 26)).foregroundColor(Palette.ink) }
                .accessibilityLabel("10秒戻る")
            Button(action: toggle) {
                ZStack {
                    Circle().fill(Palette.primary)
                    Image(systemName: playing ? "pause.fill" : "play.fill").font(.system(size: 30)).foregroundColor(.white)
                }
                .frame(width: 72, height: 72)
                .opacity(enabled ? 1 : 0.4)
            }
            .accessibilityLabel(playing ? "一時停止" : "再生")
            Button(action: forward) { Image(systemName: "goforward.10").font(.system(size: 26)).foregroundColor(Palette.ink) }
                .accessibilityLabel("10秒進む")
            Button { model.stepSentence(1) } label: { Image(systemName: "forward.end.fill").font(.system(size: 24)).foregroundColor(Palette.ink) }
                .accessibilityLabel("次の文")
        }
    }
}

/// Speed and sleep timer menus.
private struct SpeedAndTimer: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        HStack(spacing: 12) {
            Menu {
                ForEach(PlayerControls.speeds, id: \.self) { speed in
                    Button { model.playbackSpeed = speed } label: {
                        if speed == model.playbackSpeed { Label(PlayerControls.speedLabel(speed), systemImage: "checkmark") } else { Text(PlayerControls.speedLabel(speed)) }
                    }
                }
            } label: { chip("speedometer", "速さ " + PlayerControls.speedLabel(model.playbackSpeed)) }
            .accessibilityLabel("再生速度、\(PlayerControls.speedLabel(model.playbackSpeed))")
            Menu {
                ForEach(PlayerControls.sleepMinutes, id: \.self) { minutes in Button("\(minutes)分後") { model.setSleep(minutes) } }
                Button("この文の終わりで") { model.setSleep(0) }
                if model.sleepLabel != nil { Button("オフ", role: .destructive) { model.setSleep(nil) } }
            } label: { chip("moon.zzz", model.sleepLabel ?? "スリープタイマー") }
            .accessibilityLabel(model.sleepLabel ?? "スリープタイマー、オフ")
        }
    }

    private func chip(_ symbol: String, _ text: String) -> some View {
        Label(text, systemImage: symbol).font(.system(size: 14, weight: .semibold)).foregroundColor(Palette.onPale)
            .padding(.horizontal, 14).frame(minHeight: 40).background(Capsule().fill(Palette.pale))
    }
}

/// The whole text, the sentence being heard marked; a tap plays from that sentence.
private struct FullText: View {
    @EnvironmentObject private var model: AppModel
    let sentences: [String]
    let current: Int?
    /// Sentences up to this one can be played (while a reading is generated); nil: all.
    let playableUpTo: Int?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("全文").font(.system(size: 16, weight: .bold)).foregroundColor(Palette.ink)
                Spacer()
                Text("文をタップするとそこから再生").font(.system(size: 12)).foregroundColor(Palette.muted)
            }
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 6) {
                        ForEach(sentences.indices, id: \.self) { index in
                            let playable = playableUpTo.map { index <= $0 } ?? true
                            Button { model.playSentence(index) } label: {
                                Text(sentences[index]).font(.system(size: 16, weight: index == current ? .bold : .regular))
                                    .foregroundColor(index == current ? Palette.onPale : (playable ? Palette.ink : Palette.ink.opacity(0.35)))
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(.horizontal, 10).padding(.vertical, 6)
                                    .background(RoundedRectangle(cornerRadius: 12).fill(index == current ? Palette.pale : Color.clear))
                            }
                            .disabled(!playable)
                            .id(index)
                        }
                    }
                }
                .frame(maxHeight: 280)
                .onChange(of: current) { index in if let index { withAnimation { proxy.scrollTo(index, anchor: .center) } } }
                .onAppear { if let current { proxy.scrollTo(current, anchor: .center) } }
            }
            if current != nil {
                Button("いまの文へ") { if let current { model.playSentence(current) } }.font(.system(size: 14)).foregroundColor(Palette.accent)
            }
        }
        .padding(16)
        .background(RoundedRectangle(cornerRadius: 20).fill(Palette.card))
    }
}

private func actionLabel(_ symbol: String, _ title: String) -> some View {
    VStack(spacing: 8) {
        Image(systemName: symbol).font(.system(size: 22)).foregroundColor(Palette.onPale)
            .frame(width: 56, height: 56).background(Circle().fill(Palette.pale))
        Text(title).font(.system(size: 13)).foregroundColor(Palette.ink)
    }
}

private struct LivePlayerContent: View {
    @EnvironmentObject private var model: AppModel
    let reading: LiveReading
    let tick: Int
    let close: () -> Void
    let library: () -> Void

    var body: some View {
        let state = LiveState(reading: reading, player: model.livePlayer)
        PlayerFrame(title: reading.title, close: close, library: library) {
            VStack(spacing: 4) {
                SeekBar(position: state.position, buffered: state.generated, total: max(state.total, 0.1)) { model.seekLive(min($0, state.generated)) }
                HStack { Text(clock(state.position)); Spacer(); Text(state.about + clock(state.total)) }
                    .font(.system(size: 13)).foregroundColor(Palette.muted)
            }
            Transport(playing: state.playing, enabled: state.ready,
                      back: { model.seekLive(max(0, state.position - 10)) },
                      toggle: { model.toggleLive() },
                      forward: { model.seekLive(min(state.generated, state.position + 10)) })
            SpeedAndTimer()
            Text(state.text + (reading.finished ? "" : "\n生成済み \(clock(state.generated))（バーの薄い部分）・保存と共有は生成の完了後にできます"))
                .font(.system(size: 13)).foregroundColor(Palette.muted).multilineTextAlignment(.center)
            let sentences = model.sentenceTexts
            if !sentences.isEmpty {
                FullText(sentences: sentences, current: state.listening ? model.heardSentence : nil,
                         playableUpTo: reading.finished ? nil : model.liveStarts.count - 1)
            }
        }
    }
}

private struct PlayerContent: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject var player: PlaybackController
    let title: String
    let url: URL?
    let fileName: String
    let close: () -> Void
    let library: () -> Void
    @State private var exporting = false
    @State private var document: WavDocument?
    @State private var sharing: PreparedFile?
    @State private var saveMessage = ""
    @State private var remaking: (index: Int, text: String)?
    @State private var remakeText = ""
    @State private var addingBookmark = false
    @State private var editingBookmark: Int?
    @State private var bookmarkNote = ""

    var body: some View {
        PlayerFrame(title: title, close: close, library: library) {
            VStack(spacing: 4) {
                SeekBar(position: player.position, buffered: nil, total: max(player.duration, 0.1)) { player.seek(to: $0) }
                HStack { Text(clock(player.position)); Spacer(); Text(clock(player.duration)) }
                    .font(.system(size: 13)).foregroundColor(Palette.muted)
            }
            Transport(playing: player.isPlaying, enabled: true, back: { player.skip(-10) }, toggle: { player.toggle() }, forward: { player.skip(10) })
            SpeedAndTimer()
            let sentences = model.sentenceTexts
            if !sentences.isEmpty { FullText(sentences: sentences, current: model.heardSentence, playableUpTo: nil) }
            if let sentence = model.currentSentence {
                Button { remakeText = sentence.text; remaking = sentence } label: { Text("\(sentence.index + 1)文目を作り直す") }
                    .buttonStyle(PillButtonStyle()).disabled(!model.canRemake)
            }
            if let entry = model.currentEntry { bookmarks(entry) }
            HStack(spacing: 32) {
                Button { save() } label: { actionLabel("square.and.arrow.down", "保存") }
                Button { share() } label: { actionLabel("square.and.arrow.up", "共有") }
                if let entry = model.currentEntry {
                    Button { model.setLater(entry.id, !entry.later) } label: { actionLabel(entry.later ? "clock.fill" : "clock", entry.later ? "あとで聞く済" : "あとで聞く") }
                }
            }
            let line = model.isBusy || model.status.contains("作り直") || model.status.contains("スリープ") ? model.status : saveMessage
            if !line.isEmpty { Text(line).font(.system(size: 13)).foregroundColor(Palette.muted) }
        }
        .fileExporter(isPresented: $exporting, document: document, contentType: .wav, defaultFilename: fileName) { result in
            switch result {
            case .success: saveMessage = "保存しました"
            case .failure: saveMessage = "保存できませんでした"
            }
        }
        .sheet(item: $sharing) { ActivityView(url: $0.url) }
        .alert(remaking.map { "\($0.index + 1)文目を作り直す" } ?? "", isPresented: Binding(get: { remaking != nil }, set: { if !$0 { remaking = nil } })) {
            TextField("", text: $remakeText)
            Button("キャンセル", role: .cancel) { remaking = nil }
            Button("作り直す") { if let remaking { model.remakeSentence(index: remaking.index, text: remakeText) }; remaking = nil }
        } message: {
            Text("このままなら同じ文の別の候補を作ります。読み方を直したいときは、その言葉をひらがななどに書き換えてください。ほかの文はそのままです。")
        }
        .alert("しおりを付ける", isPresented: $addingBookmark) {
            TextField("メモ（なくてもかまいません）", text: $bookmarkNote)
            Button("キャンセル", role: .cancel) {}
            Button("付ける") { model.addBookmark(note: bookmarkNote) }
        } message: { Text("\(clock(player.position)) の位置にしおりを付けます。") }
        .alert("しおりのメモ", isPresented: Binding(get: { editingBookmark != nil }, set: { if !$0 { editingBookmark = nil } })) {
            TextField("メモ", text: $bookmarkNote)
            Button("削除", role: .destructive) { if let editingBookmark { model.removeBookmark(index: editingBookmark) }; editingBookmark = nil }
            Button("キャンセル", role: .cancel) { editingBookmark = nil }
            Button("変更") { if let editingBookmark { model.editBookmark(index: editingBookmark, note: bookmarkNote) }; editingBookmark = nil }
        }
    }

    private func bookmarks(_ entry: ReadingLibrary.Entry) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("しおり").font(.system(size: 16, weight: .bold)).foregroundColor(Palette.ink)
                Spacer()
                Button { bookmarkNote = ""; addingBookmark = true } label: { Label("しおりを付ける", systemImage: "bookmark") }
                    .font(.system(size: 14, weight: .semibold)).foregroundColor(Palette.accent)
                    .disabled(entry.bookmarks.count >= ReadingLibrary.maxBookmarks)
            }
            if entry.bookmarks.isEmpty {
                Text("いまの位置に印を付けて、あとからその位置へ戻れます。").font(.system(size: 13)).foregroundColor(Palette.muted)
            }
            ForEach(Array(entry.bookmarks.enumerated()), id: \.offset) { index, mark in
                Button { player.seek(to: Double(mark.ms) / 1000); if !player.isPlaying { player.play() } } label: {
                    HStack {
                        Image(systemName: "bookmark.fill").foregroundColor(Palette.primary)
                        Text(clock(Double(mark.ms) / 1000)).font(.system(size: 14, weight: .semibold)).foregroundColor(Palette.ink)
                        Text(mark.note).font(.system(size: 14)).foregroundColor(Palette.muted).lineLimit(1)
                        Spacer()
                    }
                }
                .contextMenu {
                    Button { bookmarkNote = mark.note; editingBookmark = index } label: { Label("メモを変更・削除", systemImage: "pencil") }
                }
                .simultaneousGesture(LongPressGesture().onEnded { _ in bookmarkNote = mark.note; editingBookmark = index })
            }
        }
        .padding(16)
        .background(RoundedRectangle(cornerRadius: 20).fill(Palette.card))
    }

    private func share() {
        Task { if let url = await model.exportWav() { sharing = PreparedFile(url: url) } }
    }

    private func save() {
        Task {
            guard let url = await model.exportWav(), let data = try? Data(contentsOf: url) else { saveMessage = "音声を読み込めませんでした"; return }
            document = WavDocument(data: data)
            exporting = true
        }
    }
}
