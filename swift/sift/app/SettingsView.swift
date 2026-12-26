import AppKit
import SiftLibrary
import SwiftUI

struct SettingsView: View {
    @Bindable var model: BrowserModel
    let configuration: AppConfiguration

    @AppStorage private var editor: String
    @AppStorage private var googleClientID: String
    @State private var removedFolder: Folder?

    init(model: BrowserModel, configuration: AppConfiguration) {
        self.model = model
        self.configuration = configuration
        _editor = AppStorage(wrappedValue: "", AppConfiguration.editorKey, store: configuration.defaults)
        _googleClientID = AppStorage(wrappedValue: "", AppConfiguration.googleClientIDKey, store: configuration.defaults)
    }

    var body: some View {
        Form {
            Section("フォルダ") {
                ForEach(model.folders) { folder in
                    let name = model.name(of: folder)
                    LabeledContent(name) {
                        Text(folder.location.path).lineLimit(1).truncationMode(.head)
                        Button("\(name)を削除", systemImage: "minus.circle") { removedFolder = folder }
                            .labelStyle(.iconOnly)
                            .buttonStyle(.plain)
                            .accessibilityIdentifier("remove-folder-\(name)")
                    }
                }
                Button("フォルダを追加…") { model.addFolders(configuration.chooseFolders()) }
                    .accessibilityIdentifier("add-folder")
            }
            Section("外部エディタ") {
                LabeledContent("アプリケーション") {
                    Text(editor.isEmpty ? "ファイルの標準アプリケーション" : URL(fileURLWithPath: editor).deletingPathExtension().lastPathComponent)
                    Button("選択…") {
                        if let url = configuration.chooseApplication() {
                            editor = url.path
                        }
                    }
                    if !editor.isEmpty {
                        Button("標準に戻す") { editor = "" }
                    }
                }
            }
            Section("Google Photos") {
                TextField("OAuthのクライアントID", text: $googleClientID).accessibilityIdentifier("google-client-id")
                Toggle("アップロード済みの写真にアイコンを表示", isOn: $model.showsUploadIcon).accessibilityIdentifier("upload-icon")
            }
        }
        .formStyle(.grouped)
        .frame(width: 520)
        .frame(minHeight: 440)
        .alert("フォルダ「\(removedFolder.map(model.name) ?? "")」を削除しますか？", item: $removedFolder) { folder in
            Button("削除", role: .destructive) { model.removeFolder(folder) }
            Button("キャンセル", role: .cancel) {}
        } message: { _ in
            Text("フォルダの写真がライブラリから消えます。ライブラリに戻すには、フォルダを追加して取り込み直す必要があります。元のファイルは削除されません。")
        }
    }
}
