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

/// Full-screen player in the style of a music app: artwork, title, seek bar, transport controls, then save and share.
/// While a reading is being generated it plays what is there and shows the rest as still to come.
struct PlayerView: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        if let reading = model.liveShown {
            LivePlayerContent(reading: reading, tick: model.liveTick) { dismiss() }
        } else {
            PlayerContent(player: model.player, title: model.lastAudioTitle, url: model.lastAudio, fileName: model.suggestedFileName) { dismiss() }
        }
    }
}

private struct PlayerFrame<Controls: View>: View {
    let title: String
    let animating: Bool
    let close: () -> Void
    @ViewBuilder let controls: () -> Controls

    var body: some View {
        VStack(spacing: 18) {
            HStack {
                Button(action: close) { Image(systemName: "chevron.down").font(.system(size: 20, weight: .semibold)).foregroundColor(Palette.ink).frame(width: 48, height: 48) }
                    .accessibilityLabel("閉じる")
                Spacer()
                Text("再生中").font(.system(size: 14, weight: .medium)).foregroundColor(Palette.muted)
                Spacer()
                Color.clear.frame(width: 48, height: 48)
            }
            ZStack {
                RoundedRectangle(cornerRadius: 32).fill(Palette.pale)
                MarkView(size: 170).scaleEffect(animating ? 1.04 : 1).animation(animating ? .easeInOut(duration: 0.9).repeatForever() : .default, value: animating)
            }
            .aspectRatio(1, contentMode: .fit)
            .frame(maxWidth: 360)
            VStack(alignment: .leading, spacing: 4) {
                Text(title.isEmpty ? "音声" : title).font(.system(size: 22, weight: .bold)).foregroundColor(Palette.ink).lineLimit(2)
                Text("VoiceClone ・ あなたの声").font(.system(size: 15)).foregroundColor(Palette.muted)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            controls()
            Spacer(minLength: 0)
        }
        .padding(24)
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

private func transport(playing: Bool, enabled: Bool, back: @escaping () -> Void, toggle: @escaping () -> Void, forward: @escaping () -> Void) -> some View {
    HStack(spacing: 28) {
        Button(action: back) { Image(systemName: "gobackward.10").font(.system(size: 30)).foregroundColor(Palette.ink) }
            .accessibilityLabel("10秒戻る")
        Button(action: toggle) {
            ZStack {
                Circle().fill(Palette.primary)
                Image(systemName: playing ? "pause.fill" : "play.fill").font(.system(size: 32)).foregroundColor(.white)
            }
            .frame(width: 76, height: 76)
            .opacity(enabled ? 1 : 0.4)
        }
        .accessibilityLabel(playing ? "一時停止" : "再生")
        Button(action: forward) { Image(systemName: "goforward.10").font(.system(size: 30)).foregroundColor(Palette.ink) }
            .accessibilityLabel("10秒進む")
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

    var body: some View {
        let state = LiveState(reading: reading, player: model.livePlayer)
        PlayerFrame(title: reading.title, animating: state.playing && !state.waiting, close: close) {
            VStack(spacing: 4) {
                SeekBar(position: state.position, buffered: state.generated, total: max(state.total, 0.1)) { model.seekLive(min($0, state.generated)) }
                HStack { Text(clock(state.position)); Spacer(); Text(state.about + clock(state.total)) }
                    .font(.system(size: 13)).foregroundColor(Palette.muted)
            }
            transport(playing: state.playing, enabled: state.ready,
                      back: { model.seekLive(max(0, state.position - 10)) },
                      toggle: { model.toggleLive() },
                      forward: { model.seekLive(min(state.generated, state.position + 10)) })
            HStack(spacing: 40) {
                actionLabel("square.and.arrow.down", "保存").opacity(0.4)
                actionLabel("square.and.arrow.up", "共有").opacity(0.4)
            }
            .accessibilityHidden(true)
            Text(state.text + (reading.finished ? "" : "\n生成済み \(clock(state.generated))（バーの薄い部分）・保存と共有は生成の完了後にできます"))
                .font(.system(size: 13)).foregroundColor(Palette.muted).multilineTextAlignment(.center)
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
    @State private var exporting = false
    @State private var document: WavDocument?
    @State private var saveMessage = "保存先を選べます（ファイル）"
    @State private var remaking: (index: Int, text: String)?
    @State private var remakeText = ""

    var body: some View {
        PlayerFrame(title: title, animating: player.isPlaying, close: close) {
            VStack(spacing: 4) {
                SeekBar(position: player.position, buffered: nil, total: max(player.duration, 0.1)) { player.seek(to: $0) }
                HStack { Text(clock(player.position)); Spacer(); Text(clock(player.duration)) }
                    .font(.system(size: 13)).foregroundColor(Palette.muted)
            }
            transport(playing: player.isPlaying, enabled: true, back: { player.skip(-10) }, toggle: { player.toggle() }, forward: { player.skip(10) })
            if let sentence = model.currentSentence {
                VStack(alignment: .leading, spacing: 8) {
                    Text("いまの文：\(sentence.text)").font(.system(size: 14)).foregroundColor(Palette.ink).lineLimit(3)
                    Button { remakeText = sentence.text; remaking = sentence } label: { Text("この文を作り直す") }
                        .buttonStyle(PillButtonStyle()).disabled(!model.canRemake)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            HStack(spacing: 40) {
                Button { prepareExport() } label: { actionLabel("square.and.arrow.down", "保存") }
                if let url { ShareLink(item: url) { actionLabel("square.and.arrow.up", "共有") } }
            }
            Text(model.isBusy || model.status.contains("作り直") ? model.status : saveMessage).font(.system(size: 13)).foregroundColor(Palette.muted)
        }
        .fileExporter(isPresented: $exporting, document: document, contentType: .wav, defaultFilename: fileName) { result in
            switch result {
            case .success: saveMessage = "保存しました"
            case .failure: saveMessage = "保存できませんでした"
            }
        }
        .alert(remaking.map { "\($0.index + 1)文目を作り直す" } ?? "", isPresented: Binding(get: { remaking != nil }, set: { if !$0 { remaking = nil } })) {
            TextField("", text: $remakeText)
            Button("キャンセル", role: .cancel) { remaking = nil }
            Button("作り直す") { if let remaking { model.remakeSentence(index: remaking.index, text: remakeText) }; remaking = nil }
        } message: {
            Text("このままなら同じ文の別の候補を作ります。読み方を直したいときは、その言葉をひらがななどに書き換えてください。ほかの文はそのままです。")
        }
    }

    private func prepareExport() {
        guard let url, let data = try? Data(contentsOf: url) else { saveMessage = "音声を読み込めませんでした"; return }
        document = WavDocument(data: data)
        exporting = true
    }
}
