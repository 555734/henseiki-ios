import SwiftUI
import VoiceCloneCore

struct SettingsView: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var confirmDeleteData = false
    @State private var confirmDeleteModel = false
    @State private var confirmV5 = false
    @State private var confirmDeleteV5 = false

    /// The new engine (v5): speed-first uses it once its data is downloaded and the voice has its information.
    @ViewBuilder private var v5Section: some View {
        Divider()
        Text("新しいエンジン（v5）").font(.system(size: 15, weight: .bold)).foregroundColor(Palette.ink)
        if let blocker = model.v5Blocker {
            Text("速さ優先は、新しいエンジンを準備すると、より速く・自然に読み上げます。いまは標準のエンジンで動きます（\(blocker)）。")
                .font(.system(size: 13)).foregroundColor(Palette.muted).fixedSize(horizontal: false, vertical: true)
        } else {
            Text("使用中：速さ優先は新しいエンジンで読み上げます。").font(.system(size: 13)).foregroundColor(Palette.muted)
        }
        if !model.v5Download.isEmpty {
            Text(model.v5Download).font(.system(size: 13, weight: .semibold)).foregroundColor(Palette.accent)
            Button("ダウンロードを中止") { model.cancelV5Download() }.buttonStyle(PillButtonStyle(.white))
        } else if !model.v5ModelReady {
            Button("新しいエンジンを準備する") { confirmV5 = true }.buttonStyle(PillButtonStyle()).disabled(model.isBusy || model.v5Downloading)
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text("設定").font(.system(size: 32, weight: .bold)).foregroundColor(Palette.ink).padding(.top, 4)
                Card {
                    Text("動作モード").font(.system(size: 16, weight: .bold)).foregroundColor(Palette.ink)
                    modeOption(speed: true, title: "速さ優先", detail: "話し始めが速い")
                    modeOption(speed: false, title: "質優先", detail: "本人に近い・遅め")
                    if model.modelReady {
                        Text(model.settingsLine).font(.system(size: 13)).foregroundColor(Palette.muted).fixedSize(horizontal: false, vertical: true)
                    }
                    if model.modelReady && model.speedFirst { v5Section }
                }
                Card {
                    Text("使い方").font(.system(size: 16, weight: .bold)).foregroundColor(Palette.ink)
                    Text("準備・声の登録・読み上げの3ステップを、4ページで案内します。").font(.system(size: 14)).foregroundColor(Palette.muted)
                    Button("使い方を見る") { dismiss(); DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { model.openGuide() } }.buttonStyle(PillButtonStyle())
                }
                Card {
                    Text("声").font(.system(size: 16, weight: .bold)).foregroundColor(Palette.ink)
                    Text(model.voiceReady ? "使用中：\(model.activeVoiceName)" : "まだ声が登録されていません").font(.system(size: 14)).foregroundColor(Palette.muted)
                    NavigationLink { VoiceView() } label: { Text("声を追加する") }.buttonStyle(PillButtonStyle()).disabled(model.isBusy || !model.modelReady)
                }
                Card {
                    Text("モデル").font(.system(size: 16, weight: .bold)).foregroundColor(Palette.ink)
                    Text(model.modelReady ? "標準・軽量：準備済み。ダウンロードは二度と必要ありません。" : "モデルはまだ準備されていません。ホーム画面から始められます。")
                        .font(.system(size: 14)).foregroundColor(Palette.muted)
                }
                Card {
                    Text("規約・ライセンス").font(.system(size: 16, weight: .bold)).foregroundColor(Palette.ink)
                    NavigationLink { DocumentView(title: "利用規約", text: LegalTexts.terms) } label: { Text("利用規約") }.buttonStyle(PillButtonStyle(.white))
                    NavigationLink { DocumentView(title: "プライバシーポリシー", text: LegalTexts.privacy) } label: { Text("プライバシーポリシー") }.buttonStyle(PillButtonStyle(.white))
                    NavigationLink { DocumentView(title: "ライセンス・出典", text: Self.licenseText()) } label: { Text("ライセンス・出典") }.buttonStyle(PillButtonStyle(.white))
                    Text("VoiceClone \(Self.version)").font(.system(size: 13)).foregroundColor(Palette.muted)
                    if !AppPaths.contact.isEmpty { Text("お問い合わせ：\(AppPaths.contact)").font(.system(size: 13)).foregroundColor(Palette.muted) }
                }
                Card {
                    Text("データの管理").font(.system(size: 16, weight: .bold)).foregroundColor(Palette.ink)
                    Button("録音・声・生成音声（ライブラリ）をすべて削除") { confirmDeleteData = true }.buttonStyle(PillButtonStyle()).disabled(model.isBusy)
                    Button("モデルを削除") { confirmDeleteModel = true }.buttonStyle(PillButtonStyle()).disabled(model.isBusy || !model.modelReady)
                    if model.v5ModelReady {
                        Button("新しいエンジンのデータを削除（約1.76 GB）") { confirmDeleteV5 = true }.buttonStyle(PillButtonStyle()).disabled(model.isBusy)
                    }
                }
            }
            .padding(20)
        }
        .background(Color.white.ignoresSafeArea())
        .onAppear { model.refreshV5() }
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { ToolbarItem(placement: .navigationBarTrailing) { Button("閉じる") { dismiss() } } }
        .confirmationDialog("録音・声・生成音声をすべて削除しますか？", isPresented: $confirmDeleteData, titleVisibility: .visible) {
            Button("すべて削除", role: .destructive) { model.deleteAllData() }
            Button("キャンセル", role: .cancel) {}
        } message: { Text("録音、登録した声、生成した音声（ライブラリを含む）、入力途中の文章を削除します。ダウンロード済みのモデルと、ファイルに保存した音声は消えません。") }
        .confirmationDialog("新しいエンジンを準備しますか？", isPresented: $confirmV5, titleVisibility: .visible) {
            Button("ダウンロードする") { model.startV5Download() }
            Button("キャンセル", role: .cancel) {}
        } message: {
            Text("約1.76 GBのデータを Hugging Face から一度だけダウンロードします（Wi-Fi推奨・アカウント不要・途中から再開できます）。画面を閉じても続きます。")
        }
        .confirmationDialog("新しいエンジンのデータを削除しますか？", isPresented: $confirmDeleteV5, titleVisibility: .visible) {
            Button("削除", role: .destructive) { model.deleteV5Model() }
            Button("キャンセル", role: .cancel) {}
        } message: { Text("約1.76 GBを削除します。声と標準のモデルは残り、速さ優先は標準のエンジンに戻ります。") }
        .confirmationDialog("モデルを削除しますか？", isPresented: $confirmDeleteModel, titleVisibility: .visible) {
            Button("削除", role: .destructive) { model.deleteModel() }
            Button("キャンセル", role: .cancel) {}
        } message: { Text("もう一度使うには、約1.1 GBのダウンロードが必要です。登録した声は残ります。") }
    }

    private func modeOption(speed: Bool, title: String, detail: String) -> some View {
        let selected = model.speedFirst == speed
        return Button { model.speedFirst = speed } label: {
            HStack(spacing: 12) {
                Image(systemName: selected ? "largecircle.fill.circle" : "circle").font(.system(size: 22)).foregroundColor(selected ? Palette.primary : Palette.muted)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.system(size: 16, weight: .bold)).foregroundColor(Palette.ink)
                    Text(detail).font(.system(size: 13)).foregroundColor(Palette.muted)
                }
                Spacer()
            }
            .padding(16)
            .background(RoundedRectangle(cornerRadius: 20).fill(selected ? Palette.pale : Color.white))
            .overlay(RoundedRectangle(cornerRadius: 20).stroke(selected ? Palette.primary : Palette.border, lineWidth: selected ? 2 : 1))
        }
        .disabled(model.isBusy)
        .accessibilityLabel("\(title)、\(detail)" + (selected ? "、選択中" : ""))
    }

    private static var version: String {
        let short = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? ""
        return build.isEmpty ? short : "\(short) (\(build))"
    }

    /// The same attribution file the Android app shows.
    private static func licenseText() -> String {
        guard let url = Bundle.main.url(forResource: "model-attribution", withExtension: "json"),
              let data = try? Data(contentsOf: url),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let licenses = root["licenses"] as? [[String: Any]] else { return "ライセンス情報を読み込めませんでした。" }
        let entries = licenses.map { ($0["name"] as? String ?? "") + "\n" + ($0["text"] as? String ?? "") }
        let notices = ((root["third_party_notices"] as? [String: Any])?["text"] as? String) ?? ""
        let apache = Bundle.main.url(forResource: "LICENSE", withExtension: nil).flatMap { try? String(contentsOf: $0, encoding: .utf8) } ?? ""
        return (entries + [notices, Self.v5Notice, "irodori-cpu: Apache License 2.0\n" + apache]).joined(separator: "\n\n")
    }

    /// The new engine (v5), as the Android app credits it (its app-notices.txt).
    private static let v5Notice = """
    速さ優先の新しいエンジン（v5）の計算処理は、irodori-cpu（https://github.com/nyosegawa/irodori-cpu、コミット 37305cefca39b5d26839efb726d901c642d85d7a、Copyright 2026 Sakasegawa）を含みます。irodori-cpu は Apache License 2.0 に従い、その全文をこの画面の最後に収録しています。VoiceClone は、潜在表現だけを返す処理、声ごとに話者の計算結果を一度だけ作って使い回す処理、行列の積やまとめた計算の処理（結果は同じ）などを加え、Apple の端末で動くように kernels/dispatch.cpp の一部を変えました（変更箇所に印を付けています）。

    v5エンジンが使うモデル「Irodori-TTS-1.3B-PDD-2step-v5-Q8_0.gguf」（https://huggingface.co/sakasegawa/Irodori-TTS-v5-Small-PDD-2step-GGUF）はアプリには含まれず、準備ボタンを押したときに Hugging Face から端末に直接ダウンロードされます。このモデルと、その元の dena-ai/Irodori-TTS-v5-Small-PDD-2step、dena-ai/Semantic-DACVAE-Japanese-32dim-Distilled-Decoder、Aratako/Irodori-TTS-v5-Small、Aratako/Semantic-DACVAE-Japanese-32dim は MIT License です。各モデルカードの利用上の制限（本人の同意なく声をまねること、人をだます目的の音声づくりの禁止など）が適用されます。
    """
    }
}
