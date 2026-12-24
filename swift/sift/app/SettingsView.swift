import AppKit
import SiftLibrary
import SwiftUI

struct SettingsView: View {
    let model: BrowserModel
    let configuration: AppConfiguration

    @AppStorage private var editor: String

    init(model: BrowserModel, configuration: AppConfiguration) {
        self.model = model
        self.configuration = configuration
        _editor = AppStorage(wrappedValue: "", AppConfiguration.editorKey, store: configuration.defaults)
    }

    var body: some View {
        Form {
            Section("フォルダ") {
                ForEach(model.folders) { folder in
                    let name = model.name(of: folder)
                    LabeledContent(name) {
                        Text(folder.location.path).lineLimit(1).truncationMode(.head)
                        Button("\(name)を削除", systemImage: "minus.circle") { model.removeFolder(folder) }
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
        }
        .formStyle(.grouped)
        .frame(width: 520)
        .frame(minHeight: 300)
    }
}
