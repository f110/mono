import MapKit
import SiftImage
import SiftLibrary
import SiftXMP
import SwiftUI

/// Shows and edits the metadata of the selected photos.
struct InspectorView: View {
    let model: BrowserModel

    @State private var tagName = ""
    @State private var tagText = ""
    @State private var tagKind = TagValue.Kind.text
    /// The number of times when the fields were cleared because the text was submitted.
    @State private var submissionCount = 0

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
            .onChange(of: submissionCount) { clearTextHistory() }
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
                if model.commonValues.hasDifferentRatings {
                    Text("複数の値").foregroundStyle(.secondary).accessibilityIdentifier("rating-different")
                }
                Spacer()
                let rejectTitle = rating == -1 ? "除外を解除" : "除外"
                Button(rejectTitle, systemImage: rating == -1 ? "hand.thumbsdown.fill" : "hand.thumbsdown") {
                    model.edit(SidecarEdit(rating: rating == -1 ? 0 : -1))
                }
                .help(rejectTitle)
                .accessibilityIdentifier("rating-reject")
            }
            .labelStyle(.iconOnly)
            .buttonStyle(.plain)
            Picker("ラベル", selection: label) {
                if model.commonValues.hasDifferentLabels {
                    Text("複数の値").tag(SidecarEdit.Label?.none).selectionDisabled()
                }
                Text("なし").tag(SidecarEdit.Label.clear)
                ForEach(Format.labels, id: \.value) { Text($0.title).tag(SidecarEdit.Label.set($0.value)) }
                if let label = model.commonValues.label, !Format.labels.contains(where: { $0.value == label }) {
                    Text(label).tag(SidecarEdit.Label.set(label))
                }
            }
            .accessibilityIdentifier("label")
        }
        Section("キーワード") {
            KeywordField(model: model, loadCount: model.loadCount)
            LabeledContent("追加") {
                let choices = model.keywords.filter { !model.commonValues.keywords.contains($0) }
                Menu("選択") {
                    ForEach(choices, id: \.self) { keyword in
                        Button(Format.title(ofKeyword: keyword)) { model.edit(SidecarEdit(addedKeywords: [keyword])) }
                    }
                }
                .fixedSize()
                .disabled(choices.isEmpty)
                .accessibilityIdentifier("choose-keyword")
            }
        }
    }

    /// It is nil when the photos have the different labels.
    private var label: Binding<SidecarEdit.Label?> {
        Binding(
            get: { model.commonValues.hasDifferentLabels ? nil : model.commonValues.label.map(SidecarEdit.Label.set) ?? .clear },
            set: { label in
                guard let label else { return }
                model.edit(SidecarEdit(label: label))
            })
    }

    // MARK: Tags

    private var tags: some View {
        Section("タグ") {
            ForEach(model.selectedTags.sorted { $0.key < $1.key }, id: \.key) { name, value in
                LabeledContent(name) {
                    Text(text(of: value))
                    FilterButton(model: model, filter: filter(name, value), condition: "\(name) \(text(of: value))", identifier: "tag-\(name)")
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
            TextField("値", text: $tagText, prompt: Text(tagKind == .date ? "年/月/日" : ""))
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
        submissionCount += 1
    }

    /// The edited field has its own history, which is undone before the history of the window. The submitted text would be restored instead of the metadata.
    private func clearTextHistory() {
        // The field is updated after this function returns.
        DispatchQueue.main.async {
            guard let window = NSApp.mainWindow, let undoManager = (window.firstResponder as? NSTextView)?.undoManager, undoManager !== window.undoManager
            else { return }
            undoManager.removeAllActions()
        }
    }

    private func text(of value: TagValue) -> String {
        switch value {
        case .text(let text): text
        case .number(let number): Format.number(number)
        case .date(let date): Format.date(date)
        }
    }

    private func filter(_ name: String, _ value: TagValue) -> ValueFilter {
        switch value {
        case .text(let text): .tag(.init(name: name, kind: .text, text: text, isExact: true))
        case .number(let number): .tag(.init(name: name, kind: .number, bounds: Bounds(min: number, max: number)))
        case .date(let date): .tag(.init(name: name, kind: .date, bounds: Format.day(of: date)))
        }
    }

    // MARK: Details

    @ViewBuilder private func details(_ photo: Photo) -> some View {
        let metadata = photo.metadata
        if let coordinate = metadata.coordinate {
            Section("地図") {
                let region = MKCoordinateRegion(around: coordinate)
                Button {
                    model.showMap(at: coordinate)
                } label: {
                    Map(position: .constant(.region(region))) {
                        Marker(photo.name, systemImage: "camera", coordinate: region.center).tint(Color.accentColor).annotationTitles(.hidden)
                    }
                    .frame(height: 160)
                    .clipShape(RoundedRectangle(cornerRadius: 6))
                    // The map would take the scroll of the inspector.
                    .allowsHitTesting(false)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("地図で表示")
                .accessibilityLabel("地図で表示")
                .accessibilityValue(photo.name)
                .accessibilityIdentifier("detail-map")
            }
        }
        Section("ファイル") {
            row("名前", photo.name)
            row("同時記録", photo.companions.isEmpty ? nil : photo.companions.map(\.name).joined(separator: ", "))
            row("場所", photo.location.path)
            row("サイズ", metadata.width > 0 ? "\(metadata.width) × \(metadata.height)" : nil)
        }
        Section("撮影情報") {
            row(
                "日時", metadata.capturedAt.map(Format.dateTime), filter: metadata.capturedAt.map { .range(.capturedAt, Format.day(of: $0)) },
                condition: metadata.capturedAt.map(Format.date))
            row("ボディ", metadata.model, filter: metadata.model.map { .facet(.body, $0) })
            row("レンズ", photo.lens, filter: photo.lens.map { .facet(.lens, $0) })
            row(
                "焦点距離", Format.focalLength(metadata), filter: metadata.focalLength.map { equal(.focalLength, $0) },
                condition: metadata.focalLength.map { "\(Format.number($0)) mm" })
            row("絞り", metadata.aperture.map { "f/\(Format.number($0))" }, filter: metadata.aperture.map { equal(.aperture, $0) })
            row("シャッター", metadata.shutterSpeed.map(Format.shutterSpeed), filter: metadata.shutterSpeed.map { equal(.shutterSpeed, $0) })
            row(
                "ISO", Format.iso(metadata.iso, isAuto: photo.settings.isAutoISO), filter: metadata.iso.map { equal(.iso, Double($0)) },
                condition: metadata.iso.map { "ISO \($0)" })
            row("露出モード", metadata.exposureProgram.map(Format.title))
            row("測光モード", metadata.meteringMode.map(Format.title))
            row("露出補正", metadata.exposureBias.map(Format.exposureBias))
            row("フォーカスモード", Format.focusMode(photo.settings))
            row("AFエリアモード", photo.settings.afAreaMode.map(Format.title(ofAFAreaMode:)))
            row("ホワイトバランス", photo.settings.whiteBalance.map(Format.title(ofWhiteBalance:)))
            row("色温度", photo.settings.colorTemperature.map { "\($0) K" })
            row("ピクチャーコントロール", photo.settings.pictureControl.map(Format.title(ofPictureControl:)))
            row("イメージコントロール", photo.settings.imageControl.map(Format.title(ofImageControl:)))
            row("手ブレ補正", Format.vibrationReduction(photo.settings))
            row("連写", photo.settings.isContinuous.map(Format.title(ofSwitch:)))
            row("ブラケット", photo.settings.bracketing.map(Format.title))
            row("画質", photo.settings.quality)
        }
        if let coordinate = metadata.coordinate {
            Section("位置") {
                row("地名", photo.place, filter: photo.place.map { .text($0) })
                row("座標", String(format: "%.5f, %.5f", coordinate.latitude, coordinate.longitude))
                row("精度", photo.isPositionInaccurate ? "低 (測位と撮影の時刻が異なる)" : nil)
                row("標高", metadata.altitude.map { "\(Format.number($0.rounded())) m" })
                row("撮影方向", metadata.direction.map { "\(Format.number($0.rounded()))°" })
                sunRow("太陽の高度", photo.sunAltitude, .sunAltitude)
                sunRow("太陽の方位", photo.sunAzimuth, .sunAzimuth)
            }
        }
    }

    private func equal(_ field: SearchQuery.Field, _ value: Double) -> ValueFilter {
        .range(field, Bounds(min: value, max: value))
    }

    /// The position of the sun is never the same, so that the photos of the near position are searched.
    private func sunRow(_ title: String, _ degrees: Double?, _ field: SearchQuery.Field) -> some View {
        let filter = degrees.map { degrees -> ValueFilter in
            let center = (degrees * 10).rounded() / 10
            var bounds = (min: center - 5, max: center + 5)
            if field == .sunAzimuth {
                bounds.min += bounds.min < 0 ? 360 : 0
                bounds.max -= bounds.max >= 360 ? 360 : 0
            }
            return .range(field, Bounds(min: bounds.min, max: bounds.max))
        }
        let text = degrees.map { String(format: "%.1f°", $0) }
        return row(title, text, filter: filter, condition: text.map { "\(title) \($0) ± 5°" })
    }

    /// The value can be used to narrow the photos when it has the filter. The condition describes it when it differs from the value.
    @ViewBuilder private func row(_ title: String, _ value: String?, filter: ValueFilter? = nil, condition: String? = nil) -> some View {
        if let value {
            HStack {
                LabeledContent(title) {
                    Text(value).textSelection(.enabled).multilineTextAlignment(.trailing)
                }
                .accessibilityElement(children: .ignore)
                .accessibilityAddTraits(.isStaticText)
                .accessibilityLabel(title)
                .accessibilityValue(value)
                .accessibilityIdentifier("detail-\(title)")
                if let filter {
                    FilterButton(model: model, filter: filter, condition: condition ?? value, identifier: title)
                }
            }
        }
    }
}

/// Narrows the photos by the value which is shown next to the button.
struct FilterButton: View {
    let model: BrowserModel
    let filter: ValueFilter
    let condition: String
    let identifier: String

    var body: some View {
        let isOn = model.query.contains(filter)
        let title = Self.title(of: condition, isOn: isOn)
        Button(title, systemImage: isOn ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease.circle") {
            model.query.toggle(filter)
        }
        .labelStyle(.iconOnly)
        .buttonStyle(.plain)
        .foregroundStyle(isOn ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
        .help(title)
        .accessibilityIdentifier("filter-\(identifier)")
    }

    static func title(of condition: String, isOn: Bool) -> String {
        isOn ? "「\(condition)」の絞り込みを解除" : "「\(condition)」で絞り込む"
    }
}
