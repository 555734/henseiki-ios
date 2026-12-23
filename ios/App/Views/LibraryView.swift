import SwiftUI
import UIKit
import UniformTypeIdentifiers
import VoiceCloneCore

/// The system share sheet for a file.
struct ActivityView: UIViewControllerRepresentable {
    let url: URL
    func makeUIViewController(context: Context) -> UIActivityViewController { UIActivityViewController(activityItems: [url], applicationActivities: nil) }
    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}

/// A file prepared for the share sheet or for saving to Files.
struct PreparedFile: Identifiable {
    let id = UUID()
    let url: URL
}

/// Every finished reading (the Android app's build 122 library): search, filters, play, rename, listen later, share,
/// save to Files and delete.
struct LibraryView: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    let openPlayer: () -> Void
    @State private var query = ""
    @State private var filter = 0
    @State private var renaming: ReadingLibrary.Entry?
    @State private var newTitle = ""
    @State private var deleting: ReadingLibrary.Entry?
    @State private var sharing: PreparedFile?
    @State private var exporting = false
    @State private var document: WavDocument?
    @State private var exportName = ""
    @State private var message = ""

    private var shown: [ReadingLibrary.Entry] {
        let base: [ReadingLibrary.Entry]
        switch filter {
        case 1: base = model.libraryEntries.filter(\.later)
        case 2: base = model.libraryEntries.filter { !$0.bookmarks.isEmpty }
        default: base = model.libraryEntries
        }
        return model.readings.search(query, in: base)
    }

    var body: some View {
        List {
            Section {
                Text(summary).font(.system(size: 13)).foregroundColor(Palette.muted)
                Picker("表示", selection: $filter) {
                    Text("すべて").tag(0)
                    Text("あとで聞く").tag(1)
                    Text("しおり付き").tag(2)
                }
                .pickerStyle(.segmented)
                if !message.isEmpty { Text(message).font(.system(size: 13)).foregroundColor(Palette.accent) }
            }
            if shown.isEmpty {
                Text(model.libraryEntries.isEmpty ? "まだ読み上げはありません。読み上げると、ここに自動で保存されます。" : "見つかりませんでした")
                    .font(.system(size: 15)).foregroundColor(Palette.muted)
            }
            ForEach(shown) { entry in
                Button { play(entry) } label: { row(entry) }
                    .contextMenu { actions(entry) }
                    .swipeActions(edge: .trailing) {
                        Button(role: .destructive) { deleting = entry } label: { Label("削除", systemImage: "trash") }
                    }
            }
        }
        .listStyle(.insetGrouped)
        .searchable(text: $query, prompt: "題名と本文を検索")
        .navigationTitle("ライブラリ")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { ToolbarItem(placement: .navigationBarTrailing) { Button("閉じる") { dismiss() } } }
        .onAppear { model.refreshLibrary() }
        .alert("名前を変更", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
            TextField("", text: $newTitle)
            Button("キャンセル", role: .cancel) { renaming = nil }
            Button("変更") { if let renaming { model.renameEntry(renaming.id, to: newTitle) }; renaming = nil }
        }
        .confirmationDialog(deleting.map { "「\($0.title)」を削除しますか？" } ?? "", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
                            titleVisibility: .visible) {
            Button("削除", role: .destructive) { if let deleting { model.deleteEntry(deleting.id) }; deleting = nil }
            Button("キャンセル", role: .cancel) { deleting = nil }
        } message: { Text("音声・本文・しおりを削除します。元に戻せません。") }
        .sheet(item: $sharing) { ActivityView(url: $0.url) }
        .fileExporter(isPresented: $exporting, document: document, contentType: .wav, defaultFilename: exportName) { result in
            if case .success = result { message = "保存しました" } else { message = "保存できませんでした" }
        }
    }

    private var summary: String {
        let mb = Double(model.libraryBytes) / 1_000_000
        return "\(model.libraryEntries.count)件・合計 \(clock(model.librarySeconds))・\(String(format: "%.1f", mb)) MB"
    }

    private func row(_ entry: ReadingLibrary.Entry) -> some View {
        HStack(spacing: 12) {
            Image(systemName: entry.id == model.currentEntryId ? "speaker.wave.2.fill" : "play.circle.fill")
                .font(.system(size: 28)).foregroundColor(Palette.primary)
            VStack(alignment: .leading, spacing: 3) {
                Text(entry.title).font(.system(size: 16, weight: .semibold)).foregroundColor(Palette.ink).lineLimit(2)
                HStack(spacing: 6) {
                    Text(Self.date(entry.created))
                    Text(clock(Double(entry.durationMs) / 1000))
                    if entry.later { Text("あとで聞く").foregroundColor(Palette.accent) }
                    if !entry.bookmarks.isEmpty { Label("\(entry.bookmarks.count)", systemImage: "bookmark.fill").labelStyle(.titleAndIcon) }
                }
                .font(.system(size: 12)).foregroundColor(Palette.muted)
            }
            Spacer(minLength: 0)
        }
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder private func actions(_ entry: ReadingLibrary.Entry) -> some View {
        Button { play(entry) } label: { Label("再生する", systemImage: "play") }
        Button { newTitle = entry.title; renaming = entry } label: { Label("名前を変更", systemImage: "pencil") }
        Button { model.setLater(entry.id, !entry.later) } label: {
            Label(entry.later ? "「あとで聞く」を外す" : "あとで聞く", systemImage: entry.later ? "clock.badge.xmark" : "clock")
        }
        Button { share(entry) } label: { Label("共有（WAV）", systemImage: "square.and.arrow.up") }
        Button { save(entry) } label: { Label("ファイルに保存（WAV）", systemImage: "square.and.arrow.down") }
        Button(role: .destructive) { deleting = entry } label: { Label("削除", systemImage: "trash") }
    }

    private func play(_ entry: ReadingLibrary.Entry) {
        model.openEntry(entry)
        if model.currentEntryId == entry.id {
            dismiss()
            // the player opens once this sheet has gone
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { openPlayer() }
        } else { message = model.status }
    }

    private func share(_ entry: ReadingLibrary.Entry) {
        Task { if let url = await model.exportWav(entry: entry) { sharing = PreparedFile(url: url) } }
    }

    private func save(_ entry: ReadingLibrary.Entry) {
        Task {
            guard let url = await model.exportWav(entry: entry), let data = try? Data(contentsOf: url) else { message = "音声を読み込めませんでした"; return }
            document = WavDocument(data: data)
            exportName = url.lastPathComponent
            exporting = true
        }
    }

    static func date(_ ms: Int64) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "ja_JP")
        formatter.dateFormat = "M/d H:mm"
        return formatter.string(from: Date(timeIntervalSince1970: Double(ms) / 1000))
    }
}
