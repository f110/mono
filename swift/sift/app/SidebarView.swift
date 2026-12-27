import SiftLibrary
import SwiftUI

/// Selects the source of the photos and the conditions of the search.
struct SidebarView: View {
    @Bindable var model: BrowserModel

    @State private var renamedAlbum: SmartAlbum?
    @State private var newName = ""
    @State private var removedAlbum: SmartAlbum?
    @State private var expandedKeywords: Set<String> = []
    /// The years which were expanded or collapsed explicitly.
    @State private var expandedYears: [String: Bool] = [:]

    var body: some View {
        Form {
            folders
            PeriodSection(model: model, expandedYears: $expandedYears)
            albums
            ranges
            location
            sun
            ForEach(Facet.sidebarOrder, id: \.self) { facet in
                FacetSection(model: model, facet: facet, expandedKeywords: $expandedKeywords)
            }
            TagConditionSection(model: model)
        }
        .formStyle(.grouped)
        .controlSize(.small)
        .environment(model)
        .onChange(of: model.query.facets[.keyword] ?? []) { old, new in
            expandedKeywords.formUnion(new.subtracting(old).flatMap(KeywordPath.ancestors))
        }
        .onChange(of: Format.period(of: model.query.ranges[.capturedAt])) { _, period in
            if let period, period.count > 4 {
                expandedYears[String(period.prefix(4))] = true
            }
        }
        .alert("スマートアルバムの名前を変更", isPresented: Binding(get: { renamedAlbum != nil }, set: { if !$0 { renamedAlbum = nil } })) {
            TextField("名前", text: $newName)
            Button("変更") {
                if let renamedAlbum, !newName.isEmpty {
                    model.renameAlbum(renamedAlbum, name: newName)
                }
            }
            Button("キャンセル", role: .cancel) {}
        }
        .alert("スマートアルバム「\(removedAlbum?.name ?? "")」を削除しますか？", item: $removedAlbum) { album in
            Button("削除", role: .destructive) { model.removeAlbum(album) }
            Button("キャンセル", role: .cancel) {}
        } message: { _ in
            Text("保存した検索条件が消えます。この操作は取り消せません。写真は削除されません。")
        }
    }

    private var folders: some View {
        Section("ライブラリ") {
            source("すべての写真", "photo.on.rectangle", isSelected: model.query.isEmpty, identifier: "source-all") {
                model.replaceQuery(SearchQuery())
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
    }

    @ViewBuilder private var albums: some View {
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
                        Button("削除") { removedAlbum = album }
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
                Text(Format.title(of: .any, isInRegion: isInRegion)).tag(SearchQuery.LocationFilter.any)
                if !isInRegion || model.query.location == .located {
                    Text(Format.title(of: .located, isInRegion: isInRegion)).tag(SearchQuery.LocationFilter.located)
                }
                Text(Format.title(of: .accurate, isInRegion: isInRegion)).tag(SearchQuery.LocationFilter.accurate)
                Text(Format.title(of: .inaccurate, isInRegion: isInRegion)).tag(SearchQuery.LocationFilter.inaccurate)
                if !isInRegion || model.query.location == .missing {
                    Text(Format.title(of: .missing, isInRegion: isInRegion)).tag(SearchQuery.LocationFilter.missing)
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

    @Environment(BrowserModel.self) private var model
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
        .onChange(of: model.replacementCount) { load() }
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

/// The years and the months when the photos were taken. They are selected as the range of the date.
private struct PeriodSection: View {
    let model: BrowserModel
    /// The latest year is expanded and the others are collapsed unless they are in it.
    @Binding var expandedYears: [String: Bool]

    var body: some View {
        let years = Dictionary(grouping: periods) { String($0.value.prefix(4)) }
        let latest = model.months.first.map { String($0.value.prefix(4)) }
        if !years.isEmpty {
            Section("撮影時期") {
                ForEach(years.keys.sorted(by: >), id: \.self) { year in
                    let months = (years[year] ?? []).filter { $0.value != year }
                    let isExpanded = expandedYears[year] ?? (year == latest)
                    TreeRow(depth: 0, hasChildren: !months.isEmpty, identifier: "period-\(year)", isExpanded: isExpanded) {
                        expandedYears[year] = !isExpanded
                    } content: {
                        toggle(year, title: "\(year)年", count: months.reduce(0) { $0 + $1.count })
                    }
                    if isExpanded {
                        ForEach(months, id: \.value) { month in
                            TreeRow(depth: 1, hasChildren: false, identifier: "period-\(month.value)", isExpanded: false) {
                            } content: {
                                toggle(month.value, title: "\(Int(month.value.suffix(2)) ?? 0)月", count: month.count)
                            }
                        }
                    }
                }
            }
        }
    }

    private func toggle(_ period: String, title: String, count: Int) -> some View {
        let filter = ValueFilter.range(.capturedAt, Format.bounds(ofPeriod: period))
        let selected = Format.period(of: model.query.ranges[.capturedAt])
        return CountToggle(
            title: title, count: count, isMixed: selected != period && selected?.hasPrefix(period) == true,
            isOn: Binding(get: { model.query.contains(filter) }, set: { _ in model.query.toggle(filter) })
        )
        .accessibilityIdentifier("period-\(period)")
    }

    /// The months of the photos. The selected period is always shown to be able to clear it even if it has no photo.
    private var periods: [FacetValue] {
        guard let selected = Format.period(of: model.query.ranges[.capturedAt]), !model.months.contains(where: { $0.value.hasPrefix(selected) }) else {
            return model.months
        }
        return (model.months + [FacetValue(value: selected, count: 0)]).sorted { $0.value > $1.value }
    }
}

private struct FacetSection: View {
    let model: BrowserModel
    let facet: Facet
    @Binding var expandedKeywords: Set<String>

    @State private var showsAll = false

    private static let limit = 8

    private struct Row {
        let value: FacetValue
        let depth: Int
        let hasChildren: Bool
    }

    var body: some View {
        let children = Dictionary(grouping: values) { facet == .keyword ? KeywordPath.parent(of: $0.value) : nil }
        let roots = children[nil] ?? []
        if !roots.isEmpty {
            Section(Format.title(of: facet)) {
                ForEach(rows(of: showsAll ? roots[...] : roots.prefix(Self.limit), depth: 0, in: children), id: \.value.value) { row in
                    let keyword = row.value.value
                    // The check boxes of the same level are aligned when some of them have the children.
                    if children.count > 1 {
                        TreeRow(
                            depth: row.depth, hasChildren: row.hasChildren, identifier: "keyword-\(keyword)", isExpanded: expandedKeywords.contains(keyword)
                        ) {
                            expandedKeywords.formSymmetricDifference([keyword])
                        } content: {
                            toggle(row.value)
                        }
                    } else {
                        toggle(row.value)
                    }
                }
                if roots.count > Self.limit {
                    Button(showsAll ? "一部を表示" : "すべて表示 (\(roots.count))") { showsAll.toggle() }
                        .buttonStyle(.link)
                }
            }
        }
    }

    private func toggle(_ value: FacetValue) -> some View {
        let title = facet == .keyword ? KeywordPath.name(of: value.value) : Format.title(of: value.value, in: facet)
        let hasSelectedChild = facet == .keyword && model.query.facets[facet]?.contains { KeywordPath.ancestors(of: $0).contains(value.value) } == true
        return CountToggle(
            title: title, count: value.count, color: facet == .label ? Format.color(ofLabel: value.value) : nil,
            isMixed: hasSelectedChild && !isSelected(value),
            isOn: Binding(get: { isSelected(value) }, set: { _ in model.toggle(value.value, of: facet) })
        )
        .accessibilityIdentifier("facet-\(facet.rawValue)-\(value.value)")
    }

    /// The children follow the parent while it is expanded.
    private func rows(of values: ArraySlice<FacetValue>, depth: Int, in children: [String?: [FacetValue]]) -> [Row] {
        values.flatMap { value in
            let descendants = expandedKeywords.contains(value.value) ? rows(of: (children[value.value] ?? [])[...], depth: depth + 1, in: children) : []
            return [Row(value: value, depth: depth, hasChildren: children[value.value] != nil)] + descendants
        }
    }

    /// The selected values are always shown to be able to clear them even if no photo has them.
    private var values: [FacetValue] {
        let values = model.facets[facet] ?? []
        var selected = model.query.facets[facet] ?? []
        if facet == .keyword {
            selected.formUnion(selected.flatMap(KeywordPath.ancestors))
        }
        let missing = selected.subtracting(values.map(\.value))
        return missing.sorted().map { FacetValue(value: $0, count: 0) } + values
    }

    private func isSelected(_ value: FacetValue) -> Bool {
        model.query.facets[facet]?.contains(value.value) == true
    }
}

/// The row of the tree with the button to show the children.
private struct TreeRow<Content: View>: View {
    let depth: Int
    let hasChildren: Bool
    let identifier: String
    let isExpanded: Bool
    let toggleExpansion: () -> Void
    @ViewBuilder let content: Content

    var body: some View {
        HStack(spacing: 4) {
            Button(action: toggleExpansion) {
                Label(isExpanded ? "折りたたむ" : "展開", systemImage: "chevron.right")
                    .labelStyle(.iconOnly)
                    .rotationEffect(.degrees(isExpanded ? 90 : 0))
                    // Only the arrow would respond to the click otherwise. The area is as high as the row.
                    .frame(width: 20, height: 32)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .padding(.horizontal, -4)
            .padding(.vertical, -10)
            .foregroundStyle(.secondary)
            .opacity(hasChildren ? 1 : 0)
            .disabled(!hasChildren)
            .accessibilityHidden(!hasChildren)
            .accessibilityIdentifier("expand-\(identifier)")
            content
        }
        .padding(.leading, CGFloat(depth) * 16)
    }
}

/// The check box with the number of the photos.
private struct CountToggle: View {
    let title: String
    let count: Int
    var color: NSColor?
    /// Whether only some of the children are selected.
    var isMixed = false
    @Binding var isOn: Bool

    var body: some View {
        // The toggle is mixed when the sources differ. All of them are turned on by the click.
        Toggle(sources: isMixed ? [$isOn, .constant(true)] : [$isOn], isOn: \.self) {
            HStack {
                if let color {
                    Circle().fill(Color(nsColor: color)).frame(width: 8, height: 8)
                }
                Text(title).lineLimit(1).truncationMode(.middle)
                Spacer()
                Text("\(count)").foregroundStyle(.secondary).monospacedDigit()
            }
        }
        .toggleStyle(.checkbox)
        .accessibilityLabel("\(title) \(count)")
    }
}

/// The keyword whose levels are separated by "|". The empty levels are ignored.
private enum KeywordPath {
    static func name(of keyword: String) -> String {
        keyword.split(separator: "|").last.map(String.init) ?? keyword
    }

    static func parent(of keyword: String) -> String? {
        guard let separator = keyword.lastIndex(of: "|") else { return nil }
        var parent = keyword[..<separator]
        while parent.last == "|" {
            parent.removeLast()
        }
        return parent.isEmpty ? nil : String(parent)
    }

    static func ancestors(of keyword: String) -> [String] {
        Array(sequence(first: keyword, next: parent).dropFirst())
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

    /// The field may be updated once more after the condition was removed.
    private func bounds(_ index: Int, _ tag: SearchQuery.TagCondition) -> Binding<Bounds> {
        Binding(
            get: { tag.bounds },
            set: { bounds in
                guard model.query.tags.indices.contains(index), model.query.tags[index] == tag else { return }
                model.query.tags[index].bounds = bounds
            })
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
            RangeField(title: tag.name, prompt: "", identifier: "tag-\(tag.name)", bounds: bounds(index, tag), format: Format.number) {
                text, _ in Format.parseNumber(text)
            }
        case .date:
            RangeField(
                title: tag.name, prompt: "年/月/日", identifier: "tag-\(tag.name)", bounds: bounds(index, tag), hasCalendar: true,
                format: Format.date, parse: Format.parseDate)
        }
    }
}
