import AppKit
import Quartz
import SiftLibrary
import SiftXMP
import SwiftUI

/// The layout of the cells with the same size. The position is calculated from the index, so that it doesn't depend on the number of the photos.
final class GridLayout: NSCollectionViewLayout {
    static let spacing = 8.0
    private static let headerHeight = 40.0

    /// The vertical position which doesn't depend on the size of the cells. The fraction is the ratio to the height of the row. It is negative in the
    /// header of the group, and it is the ratio to the height of the header then.
    struct Anchor {
        let index: Int
        let fraction: Double
    }

    private struct Group {
        let range: Range<Int>
        /// The position of the first row.
        let y: Double
        let rows: Int
    }

    var itemWidth = 180.0 {
        didSet { if itemWidth != oldValue { invalidateLayout() } }
    }
    /// The numbers of the photos in the groups. The photos aren't grouped when it is empty.
    var groupCounts: [Int] = [] {
        didSet { if groupCounts != oldValue { invalidateLayout() } }
    }

    private var columns = 1
    private var itemSize = NSSize.zero
    private var width = 0.0
    /// All photos are in one group without the header when the photos aren't grouped.
    private var groups: [Group] = []
    private var headerHeight = 0.0

    private var rowHeight: Double { itemSize.height + Self.spacing }

    override func prepare() {
        guard let collectionView else { return }
        width = Double((collectionView.enclosingScrollView?.contentSize ?? collectionView.bounds.size).width)
        columns = max(1, Int((width - Self.spacing) / (itemWidth + Self.spacing)))
        let actualWidth = ((width - Self.spacing) / Double(columns) - Self.spacing).rounded(.down)
        itemSize = NSSize(width: actualWidth, height: (actualWidth * 0.75).rounded() + PhotoCell.captionHeight)
        headerHeight = groupCounts.isEmpty ? 0 : Self.headerHeight
        var (first, y) = (0, 0.0)
        groups = (groupCounts.isEmpty ? [collectionView.numberOfSections > 0 ? collectionView.numberOfItems(inSection: 0) : 0] : groupCounts).map { count in
            let group = Group(range: first..<first + count, y: y + headerHeight, rows: (count + columns - 1) / columns)
            (first, y) = (group.range.upperBound, group.y + Double(group.rows) * rowHeight)
            return group
        }
    }

    override var collectionViewContentSize: NSSize {
        NSSize(width: width, height: (groups.last.map { $0.y + Double($0.rows) * rowHeight } ?? 0) + Self.spacing)
    }

    override func layoutAttributesForElements(in rect: NSRect) -> [NSCollectionViewLayoutAttributes] {
        guard rect.maxY > 0 else { return [] }
        var result: [NSCollectionViewLayoutAttributes] = []
        for (number, group) in groups.enumerated() {
            let (minY, maxY) = (rect.minY - Self.spacing - group.y, rect.maxY - group.y)
            guard maxY > -headerHeight, minY < Double(group.rows) * rowHeight else { continue }
            if headerHeight > 0 {
                result.append(headerAttributes(at: number))
            }
            let first = max(0, Int(minY / rowHeight)) * columns
            let last = min(group.range.count, (Int(maxY / rowHeight) + 1) * columns)
            if first < last {
                result += (first..<last).map { attributes(at: group.range.lowerBound + $0, in: group) }
            }
        }
        return result
    }

    override func layoutAttributesForItem(at indexPath: IndexPath) -> NSCollectionViewLayoutAttributes? {
        group(of: indexPath.item).map { attributes(at: indexPath.item, in: $0) }
    }

    override func layoutAttributesForSupplementaryView(
        ofKind elementKind: NSCollectionView.SupplementaryElementKind, at indexPath: IndexPath
    ) -> NSCollectionViewLayoutAttributes? {
        headerHeight > 0 && groups.indices.contains(indexPath.item) ? headerAttributes(at: indexPath.item) : nil
    }

    override func shouldInvalidateLayout(forBoundsChange newBounds: NSRect) -> Bool {
        collectionView?.enclosingScrollView.map { Double($0.contentSize.width) != width } ?? false
    }

    /// Returns the anchor of the first photo in the row at the position.
    func anchor(at y: Double) -> Anchor {
        let y = max(0, y)
        guard let group = groups.last(where: { $0.y - headerHeight <= y }) else { return Anchor(index: 0, fraction: 0) }
        guard y >= group.y else { return Anchor(index: group.range.lowerBound, fraction: (y - group.y) / headerHeight) }
        let row = (y - group.y) / rowHeight
        return Anchor(index: group.range.lowerBound + Int(row) * columns, fraction: row - row.rounded(.down))
    }

    func position(of anchor: Anchor) -> Double {
        guard let group = groups.last(where: { $0.range.lowerBound <= anchor.index }) else { return 0 }
        let row = (anchor.index - group.range.lowerBound) / columns
        return (group.y + Double(row) * rowHeight + anchor.fraction * (anchor.fraction < 0 ? headerHeight : rowHeight)).rounded()
    }

    /// Returns the photo in the next row or the previous row. The rows of the other groups may be shorter, so that the photo isn't always in the same
    /// column.
    func neighbor(of index: Int, isBelow: Bool) -> Int? {
        guard let number = groups.firstIndex(where: { $0.range.contains(index) }) else { return nil }
        let range = groups[number].range
        let target = index + (isBelow ? columns : -columns)
        if range.contains(target) {
            return target
        }
        let next = number + (isBelow ? 1 : -1)
        guard groups.indices.contains(next) else { return nil }
        let (row, column) = (index - range.lowerBound).quotientAndRemainder(dividingBy: columns)
        if isBelow, row < groups[number].rows - 1 {
            return range.upperBound - 1
        }
        return min(groups[next].range.lowerBound + (isBelow ? 0 : groups[next].rows - 1) * columns + column, groups[next].range.upperBound - 1)
    }

    /// Returns the frame of the photo with the space around it. The first row has the header too.
    func outerFrame(of index: Int) -> NSRect? {
        guard let group = group(of: index) else { return nil }
        var frame = attributes(at: index, in: group).frame.insetBy(dx: 0, dy: -Self.spacing)
        if index - group.range.lowerBound < columns {
            frame.origin.y -= headerHeight
            frame.size.height += headerHeight
        }
        return frame
    }

    private func group(of index: Int) -> Group? {
        groups.first { $0.range.contains(index) }
    }

    private func attributes(at index: Int, in group: Group) -> NSCollectionViewLayoutAttributes {
        let result = NSCollectionViewLayoutAttributes(forItemWith: IndexPath(item: index, section: 0))
        let (row, column) = (index - group.range.lowerBound).quotientAndRemainder(dividingBy: columns)
        result.frame = NSRect(
            x: Self.spacing + Double(column) * (itemSize.width + Self.spacing), y: Self.spacing + group.y + Double(row) * rowHeight, width: itemSize.width,
            height: itemSize.height)
        return result
    }

    private func headerAttributes(at number: Int) -> NSCollectionViewLayoutAttributes {
        let result = NSCollectionViewLayoutAttributes(
            forSupplementaryViewOfKind: NSCollectionView.elementKindSectionHeader, with: IndexPath(item: number, section: 0))
        result.frame = NSRect(
            x: Self.spacing, y: Self.spacing + groups[number].y - headerHeight, width: width - Self.spacing * 2, height: headerHeight - Self.spacing)
        return result
    }
}

/// The name of the group above the photos.
final class GroupHeader: NSView, NSCollectionViewElement {
    static let identifier = NSUserInterfaceItemIdentifier("GroupHeader")

    private let field = NSTextField(labelWithString: "")

    override init(frame: NSRect) {
        super.init(frame: frame)
        field.font = .systemFont(ofSize: 15, weight: .semibold)
        field.lineBreakMode = .byTruncatingTail
        addSubview(field)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override func layout() {
        super.layout()
        field.frame = NSRect(x: 4, y: 0, width: bounds.width - 8, height: 20)
    }

    func show(_ title: String) {
        field.stringValue = title
        field.setAccessibilityIdentifier("group-\(title)")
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
    private var groups: [BrowserModel.Group] = []
    private var query = SearchQuery()
    /// The position from which the selection is extended.
    private var anchor = 0
    private var cursor = 0
    /// The photo at the upper left when the size of the cells or the groups changed. It is kept until the grid is scrolled because the photo may not be at
    /// the left end anymore, so that the position would shift little by little while the changes are repeated.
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
        collectionView.register(
            GroupHeader.self, forSupplementaryViewOfKind: NSCollectionView.elementKindSectionHeader, withIdentifier: GroupHeader.identifier)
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
            if layout.itemWidth != model.thumbnailWidth, let clipView = collectionView.enclosingScrollView?.contentView {
                let anchor = currentAnchor(in: clipView)
                scrollAnchor = anchor
                layout.itemWidth = model.thumbnailWidth
                scroll(to: anchor, in: clipView)
            }
            update(model.ids, model.groups, of: model.searchedQuery)
        }
        trackChanges { [weak self] in
            guard let self else { return }
            show(selection: model.selection)
        }
    }

    override func magnify(with event: NSEvent) {
        model.setThumbnailWidth(model.thumbnailWidth * (1 + event.magnification))
    }

    private func update(_ newIDs: [Int64], _ newGroups: [BrowserModel.Group], of newQuery: SearchQuery) {
        loader.invalidateThumbnails()
        if newQuery != query {
            query = newQuery
            collectionView.scroll(NSPoint(x: 0, y: -(collectionView.enclosingScrollView?.contentInsets.top ?? 0)))
        }
        if newIDs == ids, newGroups == groups {
            for indexPath in collectionView.indexPathsForVisibleItems() {
                (collectionView.item(at: indexPath) as? PhotoItem).map { load($0, at: indexPath) }
            }
            return
        }
        let ends = [anchor, cursor].map { ids.indices.contains($0) ? ids[$0] : nil }
        // The same photo is kept at the top when only the groups changed. The first header has to appear at the top of the grid.
        let clipView = collectionView.enclosingScrollView?.contentView
        scrollAnchor = clipView.flatMap { newIDs == ids && $0.bounds.minY + $0.contentInsets.top > 0 ? currentAnchor(in: $0) : nil }
        ids = newIDs
        groups = newGroups
        layout.groupCounts = groups.map(\.count)
        collectionView.reloadData()
        if let scrollAnchor, let clipView {
            scroll(to: scrollAnchor, in: clipView)
        }
        // The grid isn't scrolled because the selection doesn't change.
        let indexPaths = indexPaths(of: model.selection)
        collectionView.selectionIndexPaths = indexPaths
        // The end of the selection whose photo disappeared is moved to the rest of the selection.
        let (first, last) = (indexPaths.min()?.item ?? 0, indexPaths.max()?.item ?? 0)
        let isForward = anchor <= cursor
        anchor = ends[0].flatMap(ids.firstIndex(of:)) ?? (isForward ? first : last)
        cursor = ends[1].flatMap(ids.firstIndex(of:)) ?? (isForward ? last : first)
    }

    private func currentAnchor(in clipView: NSClipView) -> GridLayout.Anchor {
        if let scrollAnchor, scrollOrigin(of: scrollAnchor, in: clipView) == clipView.bounds.origin {
            return scrollAnchor
        }
        return layout.anchor(at: clipView.bounds.minY + clipView.contentInsets.top)
    }

    private func scroll(to anchor: GridLayout.Anchor, in clipView: NSClipView) {
        collectionView.layoutSubtreeIfNeeded()
        clipView.scroll(to: scrollOrigin(of: anchor, in: clipView))
        clipView.enclosingScrollView?.reflectScrolledClipView(clipView)
    }

    private func scrollOrigin(of anchor: GridLayout.Anchor, in clipView: NSClipView) -> NSPoint {
        var bounds = clipView.bounds
        bounds.origin.y = layout.position(of: anchor) - clipView.contentInsets.top
        return clipView.constrainBoundsRect(bounds).origin
    }

    private func indexPaths(of selection: Set<Int64>) -> Set<IndexPath> {
        guard selection.count > 1 else { return Set(selection.compactMap(ids.firstIndex(of:)).map { IndexPath(item: $0, section: 0) }) }
        return Set(ids.indices.filter { selection.contains(ids[$0]) }.map { IndexPath(item: $0, section: 0) })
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
        guard let frame = layout.outerFrame(of: index) else { return }
        collectionView.scrollToVisible(frame)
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
        let next = collectionView.selectionIndexPaths.isEmpty ? 0 : rows == 0 ? cursor + columns : layout.neighbor(of: cursor, isBelow: rows > 0)
        guard let next, ids.indices.contains(next) else { return }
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

    func collectionView(
        _ collectionView: NSCollectionView, viewForSupplementaryElementOfKind kind: NSCollectionView.SupplementaryElementKind, at indexPath: IndexPath
    ) -> NSView {
        let header = collectionView.makeSupplementaryView(ofKind: kind, withIdentifier: GroupHeader.identifier, for: indexPath) as! GroupHeader
        header.show(groups[indexPath.item].title)
        return header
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
