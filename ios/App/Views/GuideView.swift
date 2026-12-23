import SwiftUI
import VoiceCloneCore

/// The guide (the Android app's build 137 onboarding, four short pages): once on a new installation right after the
/// terms, and any time from Settings (「使い方を見る」). The last button leads to the first step not yet done.
struct GuideView: View {
    @EnvironmentObject private var model: AppModel
    @State private var confirmDownload = false

    private struct Page {
        let symbol: String?
        let step: String?
        let title: String
        let body: String
        let points: [String]
    }

    private var pages: [Page] {
        [
            Page(symbol: nil, step: nil, title: "ようこそ",
                 body: "登録したあなたの声で、文章を読み上げるアプリです。音声はすべてこのiPhoneの中で作ります。",
                 points: ["① 読み上げの準備　" + (model.modelReady ? "✓ 完了" : "これから"),
                          "② 声の登録　" + (model.voiceReady ? "✓ 完了" : "これから"),
                          "③ 文章を読み上げる"]),
            Page(symbol: "arrow.down.circle", step: "ステップ 1 / 3", title: "読み上げの準備",
                 body: "最初の1回だけ、音声を作るためのデータ（約1.1 GB、Wi-Fi推奨）をダウンロードします。",
                 points: ["ホーム画面のボタンを押すだけです", "画面を閉じても、ほかのアプリを使っていても進みます"]),
            Page(symbol: "mic", step: "ステップ 2 / 3", title: "声を登録する",
                 body: "静かな場所で、いつもの話し方で30秒ほど話してください。音声ファイルからも登録できます。",
                 points: ["登録できるのは、あなた本人の声か、本人の許可を得た声だけです"]),
            Page(symbol: "doc.text", step: "ステップ 3 / 3", title: "文章を読み上げる",
                 body: "文章を入れて「この声で読み上げる」を押します。できた音声はライブラリに自動で保存されます。",
                 points: ["画面を閉じても、生成と再生は続きます", "テキストファイルからも読み込めます"]),
        ]
    }

    private var last: Int { pages.count - 1 }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("使い方 \(model.guidePage + 1) / \(pages.count)").font(.system(size: 14, weight: .semibold)).foregroundColor(Palette.muted)
                Spacer()
                Button(model.guidePage == last ? "閉じる" : "スキップ") { model.closeGuide() }.foregroundColor(Palette.accent)
            }
            .padding(.horizontal, 24).padding(.top, 16)
            TabView(selection: $model.guidePage) {
                ForEach(pages.indices, id: \.self) { index in page(pages[index]).tag(index) }
            }
            .tabViewStyle(.page(indexDisplayMode: .always))
            .indexViewStyle(.page(backgroundDisplayMode: .always))
            VStack(spacing: 10) {
                if model.guidePage == last {
                    Text("下のボタンから始めましょう。この案内は、設定の「使い方を見る」からいつでも見られます。")
                        .font(.system(size: 13)).foregroundColor(Palette.muted).multilineTextAlignment(.center)
                }
                HStack(spacing: 12) {
                    if model.guidePage > 0 {
                        Button("戻る") { withAnimation { model.guidePage -= 1 } }.buttonStyle(PillButtonStyle())
                    }
                    if model.guidePage < last {
                        Button("次へ") { withAnimation { model.guidePage += 1 } }.buttonStyle(PillButtonStyle(primary: true))
                    } else {
                        Button(finalTitle) { finish() }.buttonStyle(PillButtonStyle(primary: true))
                    }
                }
            }
            .padding(24)
        }
        .background(Color.white.ignoresSafeArea())
        .confirmationDialog("読み上げの準備", isPresented: $confirmDownload, titleVisibility: .visible) {
            Button("始める") { model.startModelDownload(); model.closeGuide() }
            Button("キャンセル", role: .cancel) {}
        } message: {
            Text("約1.1 GBを取得します（Wi-Fi推奨）。最初の1回だけで、画面を閉じても続きます。")
        }
    }

    private var finalTitle: String {
        if !model.modelReady { return "読み上げの準備を始める" }
        if !model.voiceReady { return "声を登録する" }
        return "読み上げを始める"
    }

    private func finish() {
        if !model.modelReady && model.canStartDownload { confirmDownload = true; return }
        if model.modelReady && !model.voiceReady { model.openVoiceScreen = true }
        model.closeGuide()
    }

    private func page(_ page: Page) -> some View {
        ScrollView {
            VStack(spacing: 18) {
                ZStack {
                    Circle().fill(Palette.pale).frame(width: 132, height: 132)
                    if let symbol = page.symbol {
                        Image(systemName: symbol).font(.system(size: 52, weight: .regular)).foregroundColor(Palette.primary)
                    } else {
                        MarkView(size: 96)
                    }
                }
                .padding(.top, 24)
                if let step = page.step { Text(step).font(.system(size: 14, weight: .bold)).foregroundColor(Palette.accent) }
                Text(page.title).font(.system(size: 26, weight: .bold)).foregroundColor(Palette.ink)
                Text(page.body).font(.system(size: 17)).foregroundColor(Palette.ink).multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(page.points, id: \.self) { point in
                        Text(point).font(.system(size: 15)).foregroundColor(Palette.ink).frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .padding(16)
                .background(RoundedRectangle(cornerRadius: 20).fill(Palette.card))
            }
            .padding(.horizontal, 24).padding(.bottom, 40)
            .accessibilityElement(children: .combine)
        }
    }
}
