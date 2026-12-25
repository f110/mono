import SiftLibrary
import SwiftUI

/// Selects the source of the photos and the conditions of the search.
struct SidebarView: View {
    @Bindable var model: BrowserModel

    @State private var renamedAlbum: SmartAlbum?
    @State private var newName = ""

    var body: some View {
        Form {
            sources
            ranges
            location
            sun
            ForEach([Facet.rating, .label, .body, .lens, .keyword, .tag], id: \.self) { facet in
                FacetSection(model: model, facet: facet)
            }
            TagConditionSection(model: model)
        }
        .formStyle(.grouped)
        .controlSize(.small)
        .alert("スマートアルバムの名前を変更", isPresented: Binding(get: { renamedAlbum != nil }, set: { if !$0 { renamedAlbum = nil } })) {
            TextField("名前", text: $newName)
            Button("変更") {
                if let renamedAlbum, !newName.isEmpty {
                    model.renameAlbum(renamedAlbum, name: newName)
                }
            }
            Button("キャンセル", role: .cancel) {}
        }
    }

    @ViewBuilder private var sources: some View {
        Section("ライブラリ") {
            source("すべての写真", "photo.on.rectangle", isSelected: model.query.isEmpty, identifier: "source-all") {
                model.query = SearchQuery()
            }
            ForEach(model.folders) { folder in
                let name = model.name(of: folder)
                let isOffline = model.library.resolver.mountPoint(of: folder.location.volume) == nil
                source(
                    name, isOffline ? "externaldrive.badge.xmark" : "folder", isSelected: model.query.folder == folder.location,
                    identifier: "folder-\(name)"
                ) {
                    model.query.folder = model.query.folder == folder.location ? nil : folder.location
                }
                .help(isOffline ? "ボリュームが接続されていません" : folder.location.path)
            }
        }
        if !model.albums.isEmpty {
            Section("スマートアルバム") {
                ForEach(model.albums) { album in
                    source(
                        album.name, "gearshape", isSelected: model.query == album.query && model.order == album.order, identifier: "album-\(album.name)"
                    ) {
                        model.open(album)
                    }
                    .contextMenu {
                        Button("名前を変更…") {
                            newName = album.name
                            renamedAlbum = album
                        }
                        Button("削除") { model.removeAlbum(album) }
                    }
                }
            }
        }
    }

    private func source(_ title: String, _ image: String, isSelected: Bool, identifier: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: image)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(isSelected ? AnyShapeStyle(.tint) : AnyShapeStyle(.primary))
        .accessibilityIdentifier(identifier)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private var ranges: some View {
        Section("撮影条件") {
            range("焦点距離", .focalLength, "mm")
            range("絞り", .aperture, "F")
            RangeField(title: "シャッター", prompt: "1/250", identifier: "shutterSpeed", bounds: bounds(.shutterSpeed)) {
                Format.shutterSpeed($0)
            } parse: { text, _ in
                Format.parseShutterSpeed(text)
            }
            range("ISO", .iso, "")
            RangeField(
                title: "日付", prompt: "年/月/日", identifier: "capturedAt", bounds: bounds(.capturedAt), hasCalendar: true, format: Format.date,
                parse: Format.parseDate)
            RangeField(title: "時刻", prompt: "時:分", identifier: "timeOfDay", bounds: bounds(.timeOfDay), format: Format.timeOfDay) { text, _ in
                Format.parseTimeOfDay(text)
            }
        }
    }

    private var location: some View {
        Section("場所") {
            let isInRegion = model.query.region != nil
            Picker("位置情報", selection: $model.query.location) {
                Text(isInRegion ? "地図の範囲内" : "すべて").tag(SearchQuery.LocationFilter.any)
                if !isInRegion || model.query.location == .located {
                    Text("位置あり").tag(SearchQuery.LocationFilter.located)
                }
                Text(isInRegion ? "範囲内の精度高" : "精度高").tag(SearchQuery.LocationFilter.accurate)
                Text(isInRegion ? "範囲内の精度低" : "精度低").tag(SearchQuery.LocationFilter.inaccurate)
                if !isInRegion || model.query.location == .missing {
                    Text("位置なし").tag(SearchQuery.LocationFilter.missing)
                }
            }
            .accessibilityIdentifier("location")
            if isInRegion {
                Button("地図の範囲を解除") { model.query.region = nil }
                    .accessibilityIdentifier("clear-region")
            }
        }
    }

    private var sun: some View {
        Section("太陽") {
            range("高度", .sunAltitude, "°")
            range("方位", .sunAzimuth, "°")
        }
    }

    private func range(_ title: String, _ field: SearchQuery.Field, _ prompt: String) -> some View {
        RangeField(title: title, prompt: prompt, identifier: field.rawValue, bounds: bounds(field), format: Format.number) { text, _ in
            Format.parseNumber(text)
        }
    }

    private func bounds(_ field: SearchQuery.Field) -> Binding<Bounds> {
        Binding(get: { model.query.ranges[field] ?? Bounds() }, set: { model.setRange($0, of: field) })
    }
}

/// The pair of the text fields to input the minimum and the maximum. The value is applied when the editing ends.
struct RangeField: View {
    let title: String
    let prompt: String
    let identifier: String
    @Binding var bounds: Bounds
    var hasCalendar = false
    let format: (Double) -> String
    let parse: (_ text: String, _ isMaximum: Bool) -> Double?

    @State private var minText = ""
    @State private var maxText = ""
    @State private var showsCalendar = false
    @FocusState private var focus: Int?

    var body: some View {
        LabeledContent(title) {
            HStack(spacing: hasCalendar ? 3 : 4) {
                if hasCalendar {
                    Button("カレンダーで選択", systemImage: "calendar") { showsCalendar.toggle() }
                        .labelStyle(.iconOnly)
                        .buttonStyle(.plain)
                        .help("カレンダーで選択")
                        .accessibilityIdentifier("\(identifier)-calendar")
                        .popover(isPresented: $showsCalendar, arrowEdge: .trailing) {
                            VStack(spacing: 8) {
                                CalendarView(bounds: $bounds).fixedSize()
                                Text("ドラッグか⇧クリックで範囲を選択").font(.caption).foregroundStyle(.secondary)
                            }
                            .padding(12)
                        }
                }
                field($minText, index: 0, suffix: "min")
                Text("–")
                field($maxText, index: 1, suffix: "max")
            }
        }
        .onAppear(perform: load)
        .onChange(of: bounds) { load() }
        .onChange(of: focus) { commit() }
    }

    private func field(_ text: Binding<String>, index: Int, suffix: String) -> some View {
        TextField("", text: text, prompt: Text(prompt))
            .labelsHidden()
            .textFieldStyle(.roundedBorder)
            .multilineTextAlignment(.trailing)
            // The field would grow with the date and be wrapped under the title.
            .frame(width: hasCalendar ? 72 : nil)
            .focused($focus, equals: index)
            .onSubmit(commit)
            .accessibilityIdentifier("\(identifier)-\(suffix)")
            .accessibilityLabel("\(title) \(suffix == "min" ? "最小" : "最大")")
    }

    private func load() {
        minText = bounds.min.map(format) ?? ""
        maxText = bounds.max.map(format) ?? ""
    }

    private func commit() {
        var result = bounds
        // The value is kept when the text isn't edited because the text is rounded.
        if minText != bounds.min.map(format) ?? "" {
            result.min = parse(minText, false)
        }
        if maxText != bounds.max.map(format) ?? "" {
            result.max = parse(maxText, true)
        }
        if result == bounds {
            load()
        } else {
            bounds = result
        }
    }
}

private struct FacetSection: View {
    let model: BrowserModel
    let facet: Facet

    @State private var showsAll = false

    private static let limit = 8

    var body: some View {
        let values = values
        if !values.isEmpty {
            Section(title) {
                ForEach(showsAll ? values[...] : values.prefix(Self.limit), id: \.value) { value in
                    Toggle(isOn: Binding(get: { isSelected(value) }, set: { _ in model.toggle(value.value, of: facet) })) {
                        HStack {
                            if facet == .label {
                                Circle().fill(Color(nsColor: Format.color(ofLabel: value.value))).frame(width: 8, height: 8)
                            }
                            Text(name(value.value)).lineLimit(1).truncationMode(.middle)
                            Spacer()
                            Text("\(value.count)").foregroundStyle(.secondary).monospacedDigit()
                        }
                    }
                    .toggleStyle(.checkbox)
                    .accessibilityIdentifier("facet-\(facet.rawValue)-\(value.value)")
                    .accessibilityLabel("\(name(value.value)) \(value.count)")
                }
                if values.count > Self.limit {
                    Button(showsAll ? "一部を表示" : "すべて表示 (\(values.count))") { showsAll.toggle() }
                        .buttonStyle(.link)
                }
            }
        }
    }

    /// The selected values are always shown to be able to clear them even if no photo has them.
    private var values: [FacetValue] {
        let values = model.facets[facet] ?? []
        let missing = (model.query.facets[facet] ?? []).subtracting(values.map(\.value))
        return missing.sorted().map { FacetValue(value: $0, count: 0) } + values
    }

    private func isSelected(_ value: FacetValue) -> Bool {
        model.query.facets[facet]?.contains(value.value) == true
    }

    private var title: String {
        switch facet {
        case .body: "ボディ"
        case .lens: "レンズ"
        case .rating: "レーティング"
        case .label: "ラベル"
        case .keyword: "キーワード"
        case .tag: "タグ"
        }
    }

    private func name(_ value: String) -> String {
        switch facet {
        case .rating: Format.title(ofRating: Int(value) ?? 0)
        case .label: Format.title(ofLabel: value)
        default: value
        }
    }
}

/// The conditions for the value of the tags.
private struct TagConditionSection: View {
    @Bindable var model: BrowserModel

    var body: some View {
        if !model.query.tags.isEmpty || !model.tagConditions.isEmpty {
            Section("タグの値") {
                ForEach(Array(model.query.tags.enumerated()), id: \.offset) { index, tag in
                    HStack {
                        condition(index, tag)
                        Button("条件を削除", systemImage: "minus.circle") { model.query.tags.remove(at: index) }
                            .labelStyle(.iconOnly)
                            .buttonStyle(.plain)
                    }
                }
                Menu("条件を追加") {
                    ForEach(model.tagConditions, id: \.self) { tag in
                        let isUnique = model.tagConditions.count { $0.name == tag.name } == 1
                        Button(isUnique ? tag.name : "\(tag.name) (\(Format.title(of: tag.kind)))") { model.query.tags.append(tag) }
                    }
                }
                .accessibilityIdentifier("add-tag-condition")
            }
        }
    }

    @ViewBuilder private func condition(_ index: Int, _ tag: SearchQuery.TagCondition) -> some View {
        switch tag.kind {
        case .text:
            TextField(
                tag.isExact ? "\(tag.name) (完全一致)" : tag.name,
                text: Binding(
                    get: { tag.text ?? "" },
                    set: { text in
                        guard text != tag.text ?? "" else { return }
                        (model.query.tags[index].text, model.query.tags[index].isExact) = (text, false)
                    })
            )
            .accessibilityIdentifier("tag-\(tag.name)")
        case .number:
            RangeField(title: tag.name, prompt: "", identifier: "tag-\(tag.name)", bounds: $model.query.tags[index].bounds, format: Format.number) {
                text, _ in Format.parseNumber(text)
            }
        case .date:
            RangeField(
                title: tag.name, prompt: "年/月/日", identifier: "tag-\(tag.name)", bounds: $model.query.tags[index].bounds, hasCalendar: true,
                format: Format.date, parse: Format.parseDate)
        }
    }
}
