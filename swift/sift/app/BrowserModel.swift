import AppKit
import MapKit
import Observation
import SiftImage
import SiftLibrary
import SiftXMP

/// The state of the window which is shared by the views.
@MainActor
@Observable
public final class BrowserModel {
    public enum Mode: Int, CaseIterable {
        case grid
        case map
        case statistics

        var title: String {
            switch self {
            case .grid: "一覧"
            case .map: "地図"
            case .statistics: "統計"
            }
        }

        var symbolName: String {
            switch self {
            case .grid: "square.grid.3x3"
            case .map: "map"
            case .statistics: "chart.bar"
            }
        }
    }

    /// The metadata which is shown over the opened photo. The contents are the same as the default of Lightroom Classic.
    public enum InfoOverlay: Int, CaseIterable {
        case none
        case file
        case exposure

        var title: String {
            switch self {
            case .none: "表示しない"
            case .file: "情報1 (撮影日時、サイズ)"
            case .exposure: "情報2 (露出、レンズ)"
            }
        }

        var next: InfoOverlay {
            InfoOverlay(rawValue: rawValue + 1) ?? .none
        }
    }

    /// Why the grid has no photo.
    public enum EmptyReason {
        case noFolder
        case noMatch
    }

    /// The content of the alert.
    public struct ErrorMessage: Equatable, Sendable {
        /// What failed.
        public let title: String
        public let details: String

        public init(title: String, details: String) {
            self.title = title
            self.details = details
        }
    }

    /// The photos which are next to each other in the grid under the same title.
    public struct Group: Hashable, Sendable {
        public let title: String
        public var count: Int
    }

    public let library: Library

    public var query = SearchQuery() {
        didSet { if query != oldValue { search() } }
    }
    /// The number of times when the whole query was replaced. The input which isn't applied yet is discarded then.
    public private(set) var replacementCount = 0
    public var order = PhotoOrder() {
        didSet { if order != oldValue { search() } }
    }
    /// Whether the photos are grouped by the item of the order.
    public var isGrouped = false {
        didSet { if isGrouped != oldValue { search() } }
    }
    public var mode = Mode.grid
    /// Width of the cell of the grid.
    public var thumbnailWidth = 180.0
    static let thumbnailWidthRange = 100.0...480
    /// The visible area of the map. It is nil until the map is opened for the first time.
    public var mapRect: MKMapRect?
    /// The position which the map has to show. It is nil after the map shows it.
    var requestedCoordinate: Coordinate?

    /// IDs of the photos which match the query.
    public private(set) var ids: [Int64] = []
    /// The groups in the order of the IDs. It is empty when the photos aren't grouped.
    public private(set) var groups: [Group] = []
    /// The query which the IDs are the result of. It is behind the query while the photos are searched.
    public private(set) var searchedQuery = SearchQuery()
    /// It changes when the photos may have to be drawn again.
    public private(set) var revision = 0
    public private(set) var facets: [Facet: [FacetValue]] = [:]
    /// The numbers of the photos by the month from the latest. The months which can't be the range of the date are not included.
    public private(set) var months: [FacetValue] = []
    public private(set) var folders: [Folder] = []
    /// The folders are empty until they are loaded even if some of them are registered.
    private var hasLoadedFolders = false
    /// It is nil when the grid has the photos or the reason isn't known.
    public var emptyReason: EmptyReason? {
        guard ids.isEmpty, hasLoadedFolders else { return nil }
        if folders.isEmpty { return .noFolder }
        return Format.conditions(of: searchedQuery).isEmpty ? nil : .noMatch
    }
    public private(set) var albums: [SmartAlbum] = []
    /// The conditions without the value for all tags.
    public private(set) var tagConditions: [SearchQuery.TagCondition] = []
    /// All keywords in the library regardless of the query.
    public private(set) var keywords: [String] = []
    public private(set) var progress = Library.Progress.idle
    public private(set) var pendingWriteCount = 0
    /// The errors which are not shown yet in the order of the occurrence. The next one may occur before the previous one is shown.
    public var errorMessages: [ErrorMessage] = []

    public var selection: Set<Int64> = [] {
        didSet { if selection != oldValue { loadSelection() } }
    }
    /// The details of the selected photos in the order of the IDs. It is limited to keep the inspector responsive.
    public private(set) var selectedPhotos: [Photo] = []
    /// The values which all of the selected photos have.
    public private(set) var commonValues = CommonValues()
    public private(set) var selectedTags: [String: TagValue] = [:]
    /// The number of times when the values of the selected photos were loaded.
    private(set) var loadCount = 0
    /// The photo which is shown in the whole window. It stays opened when it doesn't match the query anymore.
    public var openedID: Int64? {
        didSet {
            if openedID == nil {
                selection.formIntersection(ids)
            }
        }
    }
    public var infoOverlay = InfoOverlay.none
    /// The number of the pixels of the screen for a pixel of the opened photo. The photo fits in the window when it is nil.
    public var zoom: Double?
    /// The zoom at which the opened photo fits in the window.
    var fitZoom = 1.0
    /// The upper limit is the same as Lightroom Classic.
    var zoomRange: ClosedRange<Double> { min(fitZoom, 1)...max(fitZoom, 16) }
    /// The zoom of the previous photo may be out of the range of the opened photo.
    var currentZoom: Double { zoom.map { min(max($0, zoomRange.lowerBound), zoomRange.upperBound) } ?? fitZoom }
    /// Whether the grid shows the icon on the photos in Google Photos.
    public var showsUploadIcon = true

    private nonisolated static let maximumDetails = 200

    @ObservationIgnored private var searchTask: Task<Void, Never>?
    @ObservationIgnored private var sourcesTask: Task<Void, Never>?
    @ObservationIgnored private var selectionTask: Task<Void, Never>?
    @ObservationIgnored private var eventTask: Task<Void, Never>?
    @ObservationIgnored private var refreshTask: Task<Void, Never>?
    /// The number of the photos before the opened photo while it is not in the IDs.
    @ObservationIgnored private var openedPosition = 0
    /// The edits take a long time when a lot of photos are selected. They are applied in the order.
    private let editQueue = DispatchQueue(label: "dev.f110.sift.edit", qos: .userInitiated)
    /// The edits of the metadata and the text of the window are undone in the order.
    let undoManager = UndoManager()

    public init(library: Library) {
        self.library = library
        let events = library.events()
        eventTask = Task { [weak self] in
            for await event in events {
                self?.handle(event)
            }
        }
        reloadSources()
        search()
    }

    /// Waits for the edits because they would be lost when the process exits.
    public func close() {
        for task in [searchTask, sourcesTask, selectionTask, eventTask, refreshTask] {
            task?.cancel()
        }
        editQueue.sync {}
    }

    // MARK: Search

    public func search() {
        searchTask?.cancel()
        let (catalog, query, order, openedID) = (library.catalog, query, order, openedID)
        let isGrouped = isGrouped && order.key.isGroupable
        searchTask = Task {
            do {
                let (ids, groups, removedID) = try await Self.background {
                    var (ids, groups): ([Int64], [Group]) = ([], [])
                    if isGrouped {
                        for group in try catalog.groups(query, order: order) {
                            ids += group.ids
                            let title = Format.title(ofGroup: group.value, by: order.key)
                            // The different values such as 1/250 and 1/251.2 may have the same title.
                            if groups.last?.title == title {
                                groups[groups.count - 1].count += group.ids.count
                            } else {
                                groups.append(Group(title: title, count: group.ids.count))
                            }
                        }
                    } else {
                        ids = try catalog.search(query, order: order)
                    }
                    return (ids, groups, try openedID.flatMap { try catalog.photos([$0]).isEmpty ? $0 : nil })
                }
                guard !Task.isCancelled else { return }
                update(ids, groups, of: query, removedID: removedID)
                async let months = Self.background { try catalog.months(in: query) }
                let facets = try await withThrowingTaskGroup(of: (Facet, [FacetValue]).self) { group in
                    for facet in Facet.allCases {
                        group.addTask { (facet, try catalog.values(of: facet, in: query)) }
                    }
                    var facets: [Facet: [FacetValue]] = [:]
                    for try await (facet, values) in group {
                        facets[facet] = values
                    }
                    return facets
                }
                let newMonths = try await months.filter { !Format.bounds(ofPeriod: $0.value).isEmpty }
                guard !Task.isCancelled else { return }
                (self.facets, self.months) = (facets, newMonths)
            } catch {
                guard !Task.isCancelled else { return }
                errorMessages.append(ErrorMessage(title: "写真を検索できません", details: error.localizedDescription))
            }
        }
    }

    private func update(_ newIDs: [Int64], _ newGroups: [Group], of newQuery: SearchQuery, removedID: Int64?) {
        lazy var matched = Set(newIDs)
        if let openedID, !newIDs.contains(openedID) {
            let previous = ids[..<(ids.firstIndex(of: openedID) ?? openedPosition)].last { matched.contains($0) }
            openedPosition = previous.flatMap(newIDs.firstIndex(of:)).map { $0 + 1 } ?? 0
        }
        (ids, groups) = (newIDs, newGroups)
        searchedQuery = newQuery
        revision += 1
        if !selection.isEmpty {
            selection = selection.filter { matched.contains($0) || ($0 == openedID && $0 != removedID) }
            loadSelection()
        }
    }

    public func toggle(_ value: String, of facet: Facet) {
        var values = query.facets[facet] ?? []
        if values.remove(value) == nil {
            values.insert(value)
        }
        query.facets[facet] = values.isEmpty ? nil : values
    }

    public func setRange(_ bounds: Bounds, of field: SearchQuery.Field) {
        query.ranges[field] = bounds.isEmpty ? nil : bounds
    }

    public func replaceQuery(_ newQuery: SearchQuery) {
        query = newQuery
        replacementCount += 1
    }

    /// The folder is kept because it is the source of the photos.
    public func clearConditions() {
        var empty = SearchQuery()
        empty.folder = query.folder
        replaceQuery(empty)
    }

    private func handle(_ event: Library.Event) {
        switch event {
        case .changed:
            guard refreshTask == nil else { return }
            refreshTask = Task {
                // The changes are notified for each batch of the background work.
                try? await Task.sleep(for: .milliseconds(200))
                refreshTask = nil
                guard !Task.isCancelled else { return }
                reloadSources()
                search()
            }
        case .progress(let progress):
            self.progress = progress
        case .failed(let title, let details):
            errorMessages.append(ErrorMessage(title: title, details: details))
        }
    }

    private func reloadSources() {
        sourcesTask?.cancel()
        let (catalog, userStore) = (library.catalog, library.userStore)
        sourcesTask = Task {
            do {
                let result = try await Self.background {
                    (
                        try userStore.folders(), try userStore.smartAlbums(),
                        try userStore.tagNames().map { SearchQuery.TagCondition(name: $0.name, kind: $0.kind) },
                        try catalog.keywords().sorted { $0.localizedStandardCompare($1) == .orderedAscending },
                        try userStore.pendingWriteCount()
                    )
                }
                guard !Task.isCancelled else { return }
                (folders, albums, tagConditions, keywords, pendingWriteCount) = result
                hasLoadedFolders = true
            } catch {
                guard !Task.isCancelled else { return }
                errorMessages.append(ErrorMessage(title: "サイドバーの項目を読み込めません", details: error.localizedDescription))
            }
        }
    }

    // MARK: Selection

    private func loadSelection() {
        selectionTask?.cancel()
        let library = library
        let ids = selection.sorted()
        selectionTask = Task {
            do {
                let result = try await Self.background {
                    (
                        try library.catalog.photos(Array(ids.prefix(Self.maximumDetails))), try library.catalog.commonValues(of: ids),
                        ids.count == 1 ? try library.userStore.tags(of: ids[0]) : [:]
                    )
                }
                guard !Task.isCancelled else { return }
                (selectedPhotos, commonValues, selectedTags) = result
                loadCount += 1
            } catch {
                guard !Task.isCancelled else { return }
                errorMessages.append(ErrorMessage(title: "選択した写真の情報を読み込めません", details: error.localizedDescription))
            }
        }
    }

    /// Shows the photo in the whole window. Only this photo is edited while it is shown.
    public func open(_ id: Int64) {
        selection = [id]
        openedID = id
    }

    /// Shows the photo next to the opened photo. The photo which isn't in the IDs anymore is between the photos around its former position.
    public func openNeighbor(offset: Int) {
        guard let openedID else { return }
        let index = ids.firstIndex(of: openedID).map { $0 + offset } ?? (offset > 0 ? openedPosition + offset - 1 : openedPosition + offset)
        guard ids.indices.contains(index) else { return }
        open(ids[index])
    }

    func showMap(at coordinate: Coordinate) {
        requestedCoordinate = coordinate
        openedID = nil
        mode = .map
    }

    func setZoom(_ value: Double) {
        let value = min(max(value, zoomRange.lowerBound), zoomRange.upperBound)
        // The photo which fits in the window follows the size of the window. The value from the slider has the error of the logarithm.
        zoom = abs(value / fitZoom - 1) < 1e-6 ? nil : value
    }

    func setThumbnailWidth(_ value: Double) {
        thumbnailWidth = min(max(value, Self.thumbnailWidthRange.lowerBound), Self.thumbnailWidthRange.upperBound)
    }

    // MARK: Editing

    public func edit(_ edit: SidecarEdit) {
        let name = edit.rating != nil ? "レーティング" : edit.label != nil ? "ラベル" : "キーワード"
        performEdit(name) { .values([edit: $0]) }
    }

    public func setTag(name: String, value: TagValue?) {
        performEdit("タグ") { .tag(name: name, values: [value: $0]) }
    }

    private func performEdit(_ name: String, _ change: @escaping @Sendable ([Int64]) -> MetadataChange) {
        guard !selection.isEmpty else { return }
        apply(name) { [selection] in change(selection.sorted()) }
    }

    /// Applies the change so that it can be undone. The change is made in the queue because the undone one is known after the previous edits are applied.
    private func apply(_ name: String, _ change: @escaping @Sendable () -> MetadataChange?) {
        let record = UndoRecord()
        undoManager.registerUndo(withTarget: record) { [weak self, record] _ in
            self?.apply(name) { record.change }
        }
        undoManager.setActionName(name)
        editQueue.async { [weak self, library] in
            do {
                record.change = try change().map(library.apply)
            } catch {
                Task { @MainActor in self?.errorMessages.append(ErrorMessage(title: "\(name)を変更できません", details: error.localizedDescription)) }
            }
            if record.change?.isEmpty != false {
                Task { @MainActor in self?.undoManager.removeAllActions(withTarget: record) }
            }
        }
    }

    // MARK: Sources

    public func addFolders(_ urls: [URL]) {
        perform("フォルダを追加できません") {
            for url in urls {
                try library.addFolder(url)
            }
        }
        reloadSources()
    }

    /// The root of the volume is shown by the name of the volume.
    func name(of folder: Folder) -> String {
        guard folder.location.path.isEmpty else { return folder.name }
        return library.resolver.mountPoint(of: folder.location.volume)?.lastPathComponent ?? "未接続のボリューム"
    }

    public func removeFolder(_ folder: Folder) {
        perform("フォルダを削除できません") { try library.removeFolder(folder) }
        if query.folder == folder.location {
            query.folder = nil
        }
        reloadSources()
    }

    public func saveAlbum(name: String) {
        perform("スマートアルバムを保存できません") { try library.userStore.addSmartAlbum(name: name, query: query, order: order) }
        reloadSources()
    }

    public func renameAlbum(_ album: SmartAlbum, name: String) {
        perform("スマートアルバムの名前を変更できません") { try library.userStore.renameSmartAlbum(id: album.id, name: name) }
        reloadSources()
    }

    public func removeAlbum(_ album: SmartAlbum) {
        perform("スマートアルバムを削除できません") { try library.userStore.removeSmartAlbum(id: album.id) }
        reloadSources()
    }

    public func open(_ album: SmartAlbum) {
        replaceQuery(album.query)
        order = album.order
    }

    private func perform(_ title: String, _ body: () throws -> Void) {
        do {
            try body()
        } catch {
            errorMessages.append(ErrorMessage(title: title, details: error.localizedDescription))
        }
    }

    private nonisolated static func background<T: Sendable>(_ body: @escaping @Sendable () throws -> T) async throws -> T {
        try await Task.detached(priority: .userInitiated, operation: body).value
    }
}

/// The change which restores the values before the edit. It is only accessed in the queue of the edits, and nil until the edit is applied.
private final class UndoRecord: @unchecked Sendable {
    var change: MetadataChange?
}

/// Calls the closure now and every time the observed properties change.
@MainActor
func trackChanges(_ body: @escaping @MainActor () -> Void) {
    withObservationTracking {
        body()
    } onChange: {
        DispatchQueue.main.async { trackChanges(body) }
    }
}
