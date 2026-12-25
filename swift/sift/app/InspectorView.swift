import SiftImage
import SiftLibrary
import SiftXMP
import SwiftUI

/// Shows and edits the metadata of the selected photos.
struct InspectorView: View {
    let model: BrowserModel

    @State private var keyword = ""
    @State private var tagName = ""
    @State private var tagText = ""
    @State private var tagKind = TagValue.Kind.text

    var body: some View {
        if model.selection.isEmpty {
            ContentUnavailableView("写真が選択されていません", systemImage: "photo")
        } else {
            Form {
                if model.selection.count > 1 {
                    Text("\(model.selection.count)枚を選択").accessibilityIdentifier("selection-count")
                }
                edit
                tags
                if let photo = model.selectedPhotos.first, model.selection.count == 1 {
                    details(photo)
                }
            }
            .formStyle(.grouped)
            .controlSize(.small)
        }
    }

    // MARK: Edit

    @ViewBuilder private var edit: some View {
        Section("レーティング") {
            HStack {
                let rating = model.commonValues.rating
                ForEach(1..<6) { value in
                    Button("\(value)", systemImage: value <= rating ?? 0 ? "star.fill" : "star") {
                        model.edit(SidecarEdit(rating: value == rating ? 0 : value))
                    }
                    .accessibilityIdentifier("rating-\(value)")
                }
                Spacer()
                Button("除外", systemImage: rating == -1 ? "xmark.circle.fill" : "xmark.circle") {
                    model.edit(SidecarEdit(rating: rating == -1 ? 0 : -1))
                }
                .accessibilityIdentifier("rating-reject")
            }
            .labelStyle(.iconOnly)
            .buttonStyle(.plain)
            Picker("ラベル", selection: label) {
                Text("なし").tag("")
                ForEach(Format.labels, id: \.value) { Text($0.title).tag($0.value) }
                if let label = model.commonValues.label, !Format.labels.contains(where: { $0.value == label }) {
                    Text(label).tag(label)
                }
            }
            .accessibilityIdentifier("label")
        }
        Section("キーワード") {
            ForEach(model.commonValues.keywords, id: \.self) { keyword in
                HStack {
                    Text(keyword.replacingOccurrences(of: "|", with: " › "))
                    Spacer()
                    Button("\(keyword)を削除", systemImage: "minus.circle") { model.edit(SidecarEdit(removedKeywords: [keyword])) }
                        .labelStyle(.iconOnly)
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("remove-keyword-\(keyword)")
                }
            }
            TextField("追加", text: $keyword, prompt: Text("階層は | で区切る"))
                .onSubmit {
                    let text = keyword.trimmingCharacters(in: .whitespaces)
                    guard !text.isEmpty else { return }
                    model.edit(SidecarEdit(addedKeywords: [text]))
                    keyword = ""
                }
                .accessibilityIdentifier("add-keyword")
        }
    }

    private var label: Binding<String> {
        Binding(
            get: { model.commonValues.label ?? "" },
            set: { model.edit(SidecarEdit(label: $0.isEmpty ? .clear : .set($0))) })
    }

    // MARK: Tags

    private var tags: some View {
        Section("タグ") {
            ForEach(model.selectedTags.sorted { $0.key < $1.key }, id: \.key) { name, value in
                LabeledContent(name) {
                    Text(text(of: value))
                    Button("\(name)を削除", systemImage: "minus.circle") { model.setTag(name: name, value: nil) }
                        .labelStyle(.iconOnly)
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("remove-tag-\(name)")
                }
            }
            TextField("名前", text: $tagName).accessibilityIdentifier("tag-name")
            Picker("型", selection: $tagKind) {
                ForEach(TagValue.Kind.allCases, id: \.self) { Text(Format.title(of: $0)).tag($0) }
            }
            .accessibilityIdentifier("tag-kind")
            TextField("値", text: $tagText, prompt: Text(tagKind == .date ? "年-月-日" : ""))
                .onSubmit(addTag)
                .accessibilityIdentifier("tag-value")
            Button("タグを設定", action: addTag)
                .disabled(tagName.isEmpty || tagValue == nil)
                .accessibilityIdentifier("set-tag")
        }
    }

    private var tagValue: TagValue? {
        guard !tagText.isEmpty else { return nil }
        switch tagKind {
        case .text: return .text(tagText)
        case .number: return Format.parseNumber(tagText).map(TagValue.number)
        case .date: return Format.parseDate(tagText, end: false).map(TagValue.date)
        }
    }

    private func addTag() {
        guard !tagName.isEmpty, let tagValue else { return }
        model.setTag(name: tagName, value: tagValue)
        tagName = ""
        tagText = ""
    }

    private func text(of value: TagValue) -> String {
        switch value {
        case .text(let text): text
        case .number(let number): Format.number(number)
        case .date(let date): Format.date(date)
        }
    }

    // MARK: Details

    @ViewBuilder private func details(_ photo: Photo) -> some View {
        let metadata = photo.metadata
        Section("ファイル") {
            row("名前", photo.name)
            row("同時記録", photo.companions.isEmpty ? nil : photo.companions.map(\.name).joined(separator: ", "))
            row("場所", photo.location.path)
            row("サイズ", metadata.width > 0 ? "\(metadata.width) × \(metadata.height)" : nil)
        }
        Section("撮影情報") {
            row("日時", metadata.capturedAt.map(Format.dateTime))
            row("ボディ", metadata.model)
            row("レンズ", photo.lens)
            row("レンズID", photo.lensID)
            row("焦点距離", metadata.focalLength.map { "\(Format.number($0)) mm" })
            row("絞り", metadata.aperture.map { "f/\(Format.number($0))" })
            row("シャッター", metadata.shutterSpeed.map(Format.shutterSpeed))
            row("ISO", metadata.iso.map(String.init))
        }
        if let coordinate = metadata.coordinate {
            Section("位置") {
                row("地名", photo.place)
                row("座標", String(format: "%.5f, %.5f", coordinate.latitude, coordinate.longitude))
                row("精度", photo.isPositionInaccurate ? "低 (測位と撮影の時刻が異なる)" : nil)
                row("標高", metadata.altitude.map { "\(Format.number($0.rounded())) m" })
                row("撮影方向", metadata.direction.map { "\(Format.number($0.rounded()))°" })
                row("太陽の高度", photo.sunAltitude.map { String(format: "%.1f°", $0) })
                row("太陽の方位", photo.sunAzimuth.map { String(format: "%.1f°", $0) })
            }
        }
    }

    @ViewBuilder private func row(_ title: String, _ value: String?) -> some View {
        if let value {
            LabeledContent(title) {
                Text(value).textSelection(.enabled).multilineTextAlignment(.trailing)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityAddTraits(.isStaticText)
            .accessibilityLabel(title)
            .accessibilityValue(value)
            .accessibilityIdentifier("detail-\(title)")
        }
    }
}
