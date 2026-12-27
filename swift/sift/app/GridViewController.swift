import AppKit
import Quartz
import SiftLibrary
import SiftXMP
import SwiftUI

/// The layout of the cells with the same size. The position is calculated from the index, so that it doesn't depend on the number of the photos.
final class GridLayout: NSCollectionViewLayout {
    static let spacing = 8.0

    /// The vertical position which doesn't depend on the size of the cells. The fraction is the ratio to the height of the row.
    struct Anchor {
        let index: Int
        let fraction: Double
    }

    var itemWidth = 180.0 {
        didSet { if itemWidth != oldValue { invalidateLayout() } }
    }

    private(set) var columns = 1
    private var itemSize = NSSize.zero
    private var count = 0
    private var width = 0.0

    override func prepare() {
        guard let collectionView else { return }
        width = Double((collectionView.enclosingScrollView?.contentSize ?? collectionView.bounds.size).width)
        count = collectionView.numberOfSections > 0 ? collectionView.numberOfItems(inSection: 0) : 0
        columns = max(1, Int((width - Self.spacing) / (itemWidth + Self.spacing)))
        let actualWidth = ((width - Self.spacing) / Double(columns) - Self.spacing).rounded(.down)
        itemSize = NSSize(width: actualWidth, height: (actualWidth * 0.75).rounded() + PhotoCell.captionHeight)
    }

    override var collectionViewContentSize: NSSize {
        let rows = (count + columns - 1) / columns
        return NSSize(width: width, height: Double(rows) * (itemSize.height + Self.spacing) + Self.spacing)
    }

    override func layoutAttributesForElements(in rect: NSRect) -> [NSCollectionViewLayoutAttributes] {
        guard count > 0, rect.maxY > 0 else { return [] }
        let rowHeight = itemSize.height + Self.spacing
        let first = max(0, Int((rect.minY - Self.spacing) / rowHeight)) * columns
        let last = min(count, (Int(rect.maxY / rowHeight) + 1) * columns)
        guard first < last else { return [] }
        return (first..<last).map { attributes(at: $0) }
    }

    override func layoutAttributesForItem(at indexPath: IndexPath) -> NSCollectionViewLayoutAttributes? {
        indexPath.item < count ? attributes(at: indexPath.item) : nil
    }

    override func shouldInvalidateLayout(forBoundsChange newBounds: NSRect) -> Bool {
        collectionView?.enclosingScrollView.map { Double($0.contentSize.width) != width } ?? false
    }

    /// Returns the anchor of the first photo in the row at the position.
    func anchor(at y: Double) -> Anchor {
        let row = max(0, y) / (itemSize.height + Self.spacing)
        return Anchor(index: Int(row) * columns, fraction: row - row.rounded(.down))
    }

    func position(of anchor: Anchor) -> Double {
        ((Double(anchor.index / columns) + anchor.fraction) * (itemSize.height + Self.spacing)).rounded()
    }

    private func attributes(at index: Int) -> NSCollectionViewLayoutAttributes {
        let result = NSCollectionViewLayoutAttributes(forItemWith: IndexPath(item: index, section: 0))
        result.frame = NSRect(
            x: Self.spacing + Double(index % columns) * (itemSize.width + Self.spacing),
            y: Self.spacing + Double(index / columns) * (itemSize.height + Self.spacing), width: itemSize.width, height: itemSize.height)
        return result
    }
}

/// The view of the photo in the grid. The layers are updated directly to keep scrolling smooth.
final class PhotoCell: NSView {
    static let captionHeight = 34.0

    private let imageLayer = CALayer()
    private let labelLayer = CALayer()
    private let nameField = NSTextField(labelWithString: "")
    private let valueField = NSTextField(labelWithString: "")
    private let ratingField = NSTextField(labelWithString: "")
    private let uploadIcon = NSImageView()

    var isSelected = false {
        didSet { needsDisplay = true }
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = 6
        imageLayer.contentsGravity = .resizeAspect
        imageLayer.actions = ["contents": NSNull(), "bounds": NSNull(), "position": NSNull()]
        labelLayer.cornerRadius = 4
        labelLayer.actions = ["backgroundColor": NSNull(), "position": NSNull(), "bounds": NSNull(), "hidden": NSNull()]
        layer?.addSublayer(imageLayer)
        layer?.addSublayer(labelLayer)
        for field in [nameField, valueField, ratingField] {
            field.font = .systemFont(ofSize: 11)
            field.lineBreakMode = .byTruncatingMiddle
            addSubview(field)
        }
        valueField.lineBreakMode = .byTruncatingTail
        ratingField.lineBreakMode = .byClipping
        uploadIcon.image = NSImage(systemSymbolName: "checkmark.icloud.fill", accessibilityDescription: nil)
        uploadIcon.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 11, weight: .regular)
        uploadIcon.isHidden = true
        addSubview(uploadIcon)
        setAccessibilityElement(true)
        setAccessibilityRole(.image)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        layer?.backgroundColor = isSelected ? NSColor.selectedContentBackgroundColor.cgColor : nil
        imageLayer.backgroundColor = imageLayer.contents == nil ? NSColor.quaternarySystemFill.cgColor : nil
        nameField.textColor = isSelected ? .alternateSelectedControlTextColor : .labelColor
        for field in [valueField, ratingField] {
            field.textColor = isSelected ? .alternateSelectedControlTextColor : .secondaryLabelColor
        }
        uploadIcon.contentTintColor = isSelected ? .alternateSelectedControlTextColor : .secondaryLabelColor
    }

    override func layout() {
        super.layout()
        let caption = Self.captionHeight
        imageLayer.frame = NSRect(x: 4, y: caption, width: bounds.width - 8, height: bounds.height - caption - 4)
        uploadIcon.frame = NSRect(x: bounds.width - 34, y: 17, width: 18, height: 14)
        nameField.frame = NSRect(x: 4, y: 17, width: (uploadIcon.isHidden ? bounds.width - 16 : uploadIcon.frame.minX) - 4, height: 15)
        ratingField.sizeToFit()
        let ratingWidth = ratingField.stringValue.isEmpty ? 0 : ratingField.frame.width
        ratingField.frame = NSRect(x: bounds.width - 4 - ratingWidth, y: 2, width: ratingWidth, height: 15)
        valueField.frame = NSRect(x: 4, y: 2, width: ratingField.frame.minX - 4, height: 15)
        labelLayer.frame = NSRect(x: bounds.width - 14, y: 20, width: 8, height: 8)
        imageLayer.contentsScale = window?.backingScaleFactor ?? 2
    }

    func clear() {
        imageLayer.contents = nil
        labelLayer.isHidden = true
        uploadIcon.isHidden = true
        nameField.stringValue = ""
        valueField.stringValue = ""
        ratingField.stringValue = ""
        setAccessibilityIdentifier(nil)
    }

    /// Shows the value by which the photos are sorted because there is no room for the other metadata.
    func show(_ photo: Photo, _ image: CGImage?, key: PhotoOrder.Key, showsUploadIcon: Bool) {
        let metadata = photo.metadata
        let value: String? =
            switch key {
            case .capturedAt: metadata.capturedAt.map(Format.dateTime)
            case .focalLength: Format.focalLength(metadata)
            case .aperture: metadata.aperture.map { "f/\(Format.number($0))" }
            case .shutterSpeed: metadata.shutterSpeed.map(Format.shutterSpeed)
            case .iso: metadata.iso.map { "ISO \($0)" }
            case .body: metadata.model
            case .lens: photo.lens
            case .sunAltitude: photo.sunAltitude.map { String(format: "%.1f°", $0) }
            // They are always shown.
            case .fileName, .rating: nil
            }
        imageLayer.contents = image
        nameField.stringValue = photo.companions.isEmpty ? photo.name : "\(photo.name) + \(photo.companions.count)"
        valueField.stringValue = value ?? ""
        ratingField.stringValue = Format.stars(photo.values.rating)
        labelLayer.isHidden = photo.values.label == nil
        labelLayer.backgroundColor = photo.values.label.map { Format.color(ofLabel: $0).cgColor }
        uploadIcon.isHidden = !showsUploadIcon || !photo.isUploaded
        setAccessibilityIdentifier("photo-\(photo.name)")
        let texts = [photo.name, valueField.stringValue, ratingField.stringValue, uploadIcon.isHidden ? "" : "アップロード済み"]
        setAccessibilityLabel(texts.filter { !$0.isEmpty }.joined(separator: " "))
        setAccessibilityValue(image == nil ? "loading" : "loaded")
        needsDisplay = true
        needsLayout = true
    }
}

final class PhotoItem: NSCollectionViewItem {
    static let identifier = NSUserInterfaceItemIdentifier("PhotoItem")

    private var operation: Operation?

    var cell: PhotoCell { view as! PhotoCell }

    override func loadView() {
        view = PhotoCell()
    }

    override var isSelected: Bool {
        didSet { cell.isSelected = isSelected }
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        operation?.cancel()
        operation = nil
        cell.clear()
    }

    /// The current image is kept until the new image is loaded.
    func load(_ id: Int64, size: ThumbnailStore.Size, key: PhotoOrder.Key, showsUploadIcon: Bool, loader: ImageLoader) {
        operation?.cancel()
        operation = loader.loadThumbnail(of: id, size: size) { [weak self] photo, image in
            self?.cell.show(photo, image, key: key, showsUploadIcon: showsUploadIcon)
        }
    }
}

final class PhotoCollectionView: NSCollectionView {
    var onOpen: ((_ index: Int) -> Void)?
    var onQuickLook: (() -> Void)?
    var onMove: ((_ columns: Int, _ rows: Int, _ extends: Bool) -> Void)?
    var onExtend: ((_ index: Int) -> Void)?
    var menuForItem: ((IndexPath) -> NSMenu?)?

    override func keyDown(with event: NSEvent) {
        let extends = event.modifierFlags.contains(.shift)
        switch event.specialKey {
        case .leftArrow: onMove?(-1, 0, extends)
        case .rightArrow: onMove?(1, 0, extends)
        case .upArrow: onMove?(0, -1, extends)
        case .downArrow: onMove?(0, 1, extends)
        case .carriageReturn, .enter: selectionIndexPaths.map(\.item).min().map { onOpen?($0) }
        default:
            if event.charactersIgnoringModifiers == " " {
                onQuickLook?()
                return
            }
            super.keyDown(with: event)
        }
    }

    override func mouseDown(with event: NSEvent) {
        let indexPath = indexPathForItem(at: convert(event.locationInWindow, from: nil))
        // The collection view would only toggle the item.
        if let indexPath, event.modifierFlags.intersection([.shift, .command, .control]) == .shift {
            window?.makeFirstResponder(self)
            onExtend?(indexPath.item)
            return
        }
        super.mouseDown(with: event)
        if event.clickCount == 2, let indexPath {
            onOpen?(indexPath.item)
        }
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        guard let indexPath = indexPathForItem(at: convert(event.locationInWindow, from: nil)) else { return nil }
        return menuForItem?(indexPath)
    }
}

/// Shows the photos in the virtualized grid.
final class GridViewController: NSViewController, NSCollectionViewDataSource, NSCollectionViewDelegate, @preconcurrency QLPreviewPanelDataSource,
    @preconcurrency QLPreviewPanelDelegate
{
    let collectionView = PhotoCollectionView()

    private let model: BrowserModel
    private let loader: ImageLoader
    private let configuration: AppConfiguration
    private let layout = GridLayout()
    private var ids: [Int64] = []
    private var query = SearchQuery()
    /// The position from which the selection is extended.
    private var anchor = 0
    private var cursor = 0
    /// The photo at the upper left when the size of the cells was changed. It is kept until the grid is scrolled because the photo may not be at the left
    /// end anymore, so that the position would shift little by little while the slider is dragged.
    private var scrollAnchor: GridLayout.Anchor?
    private var previewURLs: [URL] = []

    init(model: BrowserModel, loader: ImageLoader, configuration: AppConfiguration) {
        self.model = model
        self.loader = loader
        self.configuration = configuration
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override func loadView() {
        collectionView.collectionViewLayout = layout
        collectionView.register(PhotoItem.self, forItemWithIdentifier: PhotoItem.identifier)
        collectionView.dataSource = self
        collectionView.delegate = self
        collectionView.isSelectable = true
        collectionView.allowsMultipleSelection = true
        collectionView.backgroundColors = [.underPageBackgroundColor]
        collectionView.setDraggingSourceOperationMask(.copy, forLocal: false)
        collectionView.setAccessibilityIdentifier("grid")
        // The selection is updated too because the collection view updates it after the event of the mouse is handled.
        collectionView.onOpen = { [weak self] index in self.map { $0.model.open($0.ids[index]) } }
        collectionView.onQuickLook = { [weak self] in self?.toggleQuickLook() }
        collectionView.onMove = { [weak self] in self?.move(columns: $0, rows: $1, extends: $2) }
        collectionView.onExtend = { [weak self] in self?.extendSelection(to: $0) }
        collectionView.menuForItem = { [weak self] in self?.menu(for: $0) }
        let scrollView = NSScrollView()
        scrollView.documentView = collectionView
        scrollView.hasVerticalScroller = true
        let emptyView = NSHostingView(rootView: EmptyGridView(model: model, configuration: configuration))
        emptyView.sizingOptions = []
        view = NSView()
        for subview in [scrollView, emptyView] {
            subview.frame = view.bounds
            subview.autoresizingMask = [.width, .height]
            view.addSubview(subview)
        }
        trackChanges { [model] in
            // The view would receive the events of the mouse instead of the grid.
            emptyView.isHidden = model.emptyReason == nil
        }
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        trackChanges { [weak self] in
            guard let self else { return }
            _ = model.revision
            _ = model.showsUploadIcon
            if layout.itemWidth != model.thumbnailWidth, let scrollView = collectionView.enclosingScrollView {
                let clipView = scrollView.contentView
                let anchor =
                    scrollAnchor.flatMap { scrollOrigin(of: $0, in: clipView) == clipView.bounds.origin ? $0 : nil }
                    ?? layout.anchor(at: clipView.bounds.minY + clipView.contentInsets.top)
                scrollAnchor = anchor
                layout.itemWidth = model.thumbnailWidth
                collectionView.layoutSubtreeIfNeeded()
                clipView.scroll(to: scrollOrigin(of: anchor, in: clipView))
                scrollView.reflectScrolledClipView(clipView)
            }
            update(model.ids, of: model.searchedQuery)
        }
        trackChanges { [weak self] in
            guard let self else { return }
            show(selection: model.selection)
        }
    }

    private func update(_ newIDs: [Int64], of newQuery: SearchQuery) {
        loader.invalidateThumbnails()
        if newQuery != query {
            query = newQuery
            collectionView.scroll(NSPoint(x: 0, y: -(collectionView.enclosingScrollView?.contentInsets.top ?? 0)))
        }
        if newIDs == ids {
            for indexPath in collectionView.indexPathsForVisibleItems() {
                (collectionView.item(at: indexPath) as? PhotoItem).map { load($0, at: indexPath) }
            }
            return
        }
        let ends = [anchor, cursor].map { ids.indices.contains($0) ? ids[$0] : nil }
        ids = newIDs
        scrollAnchor = nil
        collectionView.reloadData()
        // The grid isn't scrolled because the selection doesn't change.
        let indexPaths = indexPaths(of: model.selection)
        collectionView.selectionIndexPaths = indexPaths
        // The end of the selection whose photo disappeared is moved to the rest of the selection.
        let (first, last) = (indexPaths.min()?.item ?? 0, indexPaths.max()?.item ?? 0)
        let isForward = anchor <= cursor
        anchor = ends[0].flatMap(ids.firstIndex(of:)) ?? (isForward ? first : last)
        cursor = ends[1].flatMap(ids.firstIndex(of:)) ?? (isForward ? last : first)
    }

    private func scrollOrigin(of anchor: GridLayout.Anchor, in clipView: NSClipView) -> NSPoint {
        var bounds = clipView.bounds
        bounds.origin.y = layout.position(of: anchor) - clipView.contentInsets.top
        return clipView.constrainBoundsRect(bounds).origin
    }

    private func indexPaths(of selection: Set<Int64>) -> Set<IndexPath> {
        selection.isEmpty ? [] : Set(ids.indices.filter { selection.contains(ids[$0]) }.map { IndexPath(item: $0, section: 0) })
    }

    private func load(_ item: PhotoItem, at indexPath: IndexPath) {
        item.load(ids[indexPath.item], size: thumbnailSize, key: model.order.key, showsUploadIcon: model.showsUploadIcon, loader: loader)
    }

    private var thumbnailSize: ThumbnailStore.Size {
        let pixels = model.thumbnailWidth * (view.window?.backingScaleFactor ?? 2)
        return pixels > Double(ThumbnailStore.Size.small.rawValue) * 1.5 ? .large : .small
    }

    // MARK: Selection

    private func show(selection: Set<Int64>) {
        let current = Set(collectionView.selectionIndexPaths.compactMap { ids.indices.contains($0.item) ? ids[$0.item] : nil })
        guard current != selection else { return }
        let indexPaths = indexPaths(of: selection)
        collectionView.selectionIndexPaths = indexPaths
        anchor = indexPaths.min()?.item ?? 0
        cursor = indexPaths.max()?.item ?? 0
        if indexPaths.count == 1, let index = indexPaths.first?.item {
            collectionView.scrollToItems(at: indexPaths, scrollPosition: .nearestHorizontalEdge)
            scrollToVisible(index)
        }
    }

    private func scrollToVisible(_ index: Int) {
        guard let frame = layout.layoutAttributesForItem(at: IndexPath(item: index, section: 0))?.frame else { return }
        collectionView.scrollToVisible(frame.insetBy(dx: 0, dy: -GridLayout.spacing))
    }

    private func selectionDidChange() {
        let indexPaths = collectionView.selectionIndexPaths
        if indexPaths.count == 1, let index = indexPaths.first?.item {
            anchor = index
            cursor = index
        }
        model.selection = Set(indexPaths.map { ids[$0.item] })
        if QLPreviewPanel.sharedPreviewPanelExists(), QLPreviewPanel.shared().isVisible {
            reloadQuickLook()
        }
    }

    private func move(columns: Int, rows: Int, extends: Bool) {
        guard !ids.isEmpty else { return }
        let next = collectionView.selectionIndexPaths.isEmpty ? 0 : cursor + columns + rows * layout.columns
        guard ids.indices.contains(next) else { return }
        if extends {
            extendSelection(to: next)
        } else {
            collectionView.selectionIndexPaths = [IndexPath(item: next, section: 0)]
            selectionDidChange()
        }
        scrollToVisible(next)
    }

    /// Selects the photos from the anchor to the index. The groups of the adjacent photos which have either of them are replaced like NSTableView.
    private func extendSelection(to index: Int) {
        var selection = IndexSet(collectionView.selectionIndexPaths.map(\.item))
        if selection.isEmpty {
            anchor = 0
        }
        for end in [anchor, index] {
            if let range = selection.rangeView.first(where: { $0.contains(end) }) {
                selection.remove(integersIn: range)
            }
        }
        selection.insert(integersIn: min(anchor, index)...max(anchor, index))
        cursor = index
        collectionView.selectionIndexPaths = Set(selection.map { IndexPath(item: $0, section: 0) })
        selectionDidChange()
    }

    private func menu(for indexPath: IndexPath) -> NSMenu? {
        if !collectionView.selectionIndexPaths.contains(indexPath) {
            collectionView.selectionIndexPaths = [indexPath]
            selectionDidChange()
        }
        guard let validator = view.window?.windowController as? NSMenuItemValidation else { return nil }
        return MainMenu.photoContextMenu(validator: validator)
    }

    // MARK: NSCollectionViewDataSource

    func collectionView(_ collectionView: NSCollectionView, numberOfItemsInSection section: Int) -> Int {
        ids.count
    }

    func collectionView(_ collectionView: NSCollectionView, itemForRepresentedObjectAt indexPath: IndexPath) -> NSCollectionViewItem {
        let item = collectionView.makeItem(withIdentifier: PhotoItem.identifier, for: indexPath) as! PhotoItem
        load(item, at: indexPath)
        return item
    }

    // MARK: NSCollectionViewDelegate

    func collectionView(_ collectionView: NSCollectionView, didSelectItemsAt indexPaths: Set<IndexPath>) {
        anchor = indexPaths.min()?.item ?? anchor
        cursor = indexPaths.max()?.item ?? cursor
        selectionDidChange()
    }

    func collectionView(_ collectionView: NSCollectionView, didDeselectItemsAt indexPaths: Set<IndexPath>) {
        // The selection is extended from the next photo like NSTableView.
        let selection = IndexSet(collectionView.selectionIndexPaths.map(\.item))
        if let removed = indexPaths.max()?.item, let nearest = selection.integerGreaterThan(removed) ?? selection.integerLessThan(removed),
            let range = selection.rangeView.first(where: { $0.contains(nearest) })
        {
            anchor = nearest
            cursor = nearest > removed ? range.upperBound - 1 : range.lowerBound
        }
        selectionDidChange()
    }

    func collectionView(_ collectionView: NSCollectionView, pasteboardWriterForItemAt indexPath: IndexPath) -> (any NSPasteboardWriting)? {
        guard let photo = try? model.library.catalog.photos([ids[indexPath.item]]).first else { return nil }
        return model.library.url(of: photo) as NSURL?
    }

    // MARK: Quick Look

    private func toggleQuickLook() {
        guard let panel = QLPreviewPanel.shared() else { return }
        if panel.isVisible {
            panel.orderOut(nil)
        } else {
            panel.makeKeyAndOrderFront(nil)
        }
    }

    private func reloadQuickLook() {
        let ids = collectionView.selectionIndexPaths.sorted().map { self.ids[$0.item] }
        previewURLs = ((try? model.library.catalog.photos(ids)) ?? []).compactMap(model.library.url(of:))
        QLPreviewPanel.shared().reloadData()
    }

    override func acceptsPreviewPanelControl(_ panel: QLPreviewPanel!) -> Bool {
        true
    }

    override func beginPreviewPanelControl(_ panel: QLPreviewPanel!) {
        MainActor.assumeIsolated {
            let panel = QLPreviewPanel.shared()!
            panel.dataSource = self
            panel.delegate = self
            reloadQuickLook()
        }
    }

    override func endPreviewPanelControl(_ panel: QLPreviewPanel!) {
        MainActor.assumeIsolated { previewURLs = [] }
    }

    func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int {
        previewURLs.count
    }

    func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> (any QLPreviewItem)! {
        previewURLs[index] as NSURL
    }

    func previewPanel(_ panel: QLPreviewPanel!, handle event: NSEvent!) -> Bool {
        guard event.type == .keyDown else { return false }
        collectionView.keyDown(with: event)
        return true
    }
}

/// Shows why the grid has no photo and what to do next.
private struct EmptyGridView: View {
    let model: BrowserModel
    let configuration: AppConfiguration

    var body: some View {
        switch model.emptyReason {
        case .noFolder:
            ContentUnavailableView {
                Label("フォルダが登録されていません", systemImage: "folder").accessibilityIdentifier("empty-title")
            } description: {
                Text("写真が入っているフォルダを追加してください。")
            } actions: {
                Button("フォルダを追加…") { model.addFolders(configuration.chooseFolders()) }
                    .accessibilityIdentifier("empty-add-folder")
            }
        case .noMatch:
            ContentUnavailableView {
                Label("検索条件に合う写真がありません", systemImage: "magnifyingglass").accessibilityIdentifier("empty-title")
            } description: {
                Text("検索条件を変更するか、削除してください。")
            }
        case nil:
            EmptyView()
        }
    }
}
