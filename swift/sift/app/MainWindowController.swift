import AppKit
import MapKit
import SiftLibrary
import SiftXMP
import SwiftUI

/// The window to browse the photos.
public final class MainWindowController: NSWindowController, NSWindowDelegate, NSToolbarDelegate, NSToolbarItemValidation, NSMenuItemValidation, NSSearchFieldDelegate, PhotoActions {
    public let model: BrowserModel
    public let uploads: UploadModel

    /// The ratio of the width of the thumbnails which is changed by the menu at once.
    private static let thumbnailScale = 1.25
    /// The ratio of the zoom which is changed by the menu at once.
    private static let zoomScale = 1.25

    private let configuration: AppConfiguration
    private let content: ContentViewController
    private let searchItem = NSSearchToolbarItem(itemIdentifier: .search)
    /// The text which was input to the search field.
    private var typedText = ""
    private var slideshow: SlideshowController?

    init(model: BrowserModel, configuration: AppConfiguration) {
        self.model = model
        self.configuration = configuration
        uploads = UploadModel(model: model, configuration: configuration)
        content = ContentViewController(model: model, uploads: uploads, configuration: configuration)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1400, height: 900), styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered, defer: false)
        super.init(window: window)
        trackChanges { [weak window] in
            let conditions = Format.conditions(of: model.query)
            let fileName = model.selectedPhotos.count == 1 ? model.selectedPhotos[0].name : nil
            window?.title =
                if model.openedID != nil {
                    fileName ?? "Sift"
                } else if conditions.isEmpty {
                    "Sift"
                } else {
                    [conditions.joined(separator: "  ·  "), fileName].compactMap { $0 }.joined(separator: " - ")
                }
        }
        window.isReleasedWhenClosed = false
        window.delegate = self

        // The views have to be made in the restored state.
        let defaults = configuration.defaults
        model.mode = BrowserModel.Mode(rawValue: defaults.integer(forKey: AppConfiguration.modeKey)) ?? .grid
        trackChanges {
            defaults.set(model.mode.rawValue, forKey: AppConfiguration.modeKey)
        }
        if let width = defaults.object(forKey: AppConfiguration.thumbnailWidthKey) as? Double {
            model.thumbnailWidth = width
        }
        trackChanges {
            defaults.set(model.thumbnailWidth, forKey: AppConfiguration.thumbnailWidthKey)
        }
        if let values = defaults.array(forKey: AppConfiguration.mapRectKey) as? [Double], values.count == 4 {
            model.mapRect = MKMapRect(x: values[0], y: values[1], width: values[2], height: values[3])
        }
        trackChanges {
            guard let rect = model.mapRect else { return }
            defaults.set([rect.origin.x, rect.origin.y, rect.width, rect.height], forKey: AppConfiguration.mapRectKey)
        }
        model.infoOverlay = BrowserModel.InfoOverlay(rawValue: defaults.integer(forKey: AppConfiguration.infoOverlayKey)) ?? .none
        trackChanges {
            defaults.set(model.infoOverlay.rawValue, forKey: AppConfiguration.infoOverlayKey)
        }
        model.zoom = defaults.object(forKey: AppConfiguration.zoomKey) as? Double
        trackChanges {
            defaults.set(model.zoom, forKey: AppConfiguration.zoomKey)
        }
        model.showsUploadIcon = defaults.object(forKey: AppConfiguration.uploadIconKey) as? Bool ?? true
        trackChanges {
            defaults.set(model.showsUploadIcon, forKey: AppConfiguration.uploadIconKey)
        }
        if let data = defaults.data(forKey: AppConfiguration.orderKey), let order = try? JSONDecoder().decode(PhotoOrder.self, from: data) {
            model.order = order
        }
        trackChanges {
            defaults.set(try? JSONEncoder().encode(model.order), forKey: AppConfiguration.orderKey)
        }
        model.isGrouped = defaults.bool(forKey: AppConfiguration.groupedKey)
        trackChanges {
            defaults.set(model.isGrouped, forKey: AppConfiguration.groupedKey)
        }

        let split = NSSplitViewController()
        let sidebarController = NSHostingController(rootView: SidebarView(model: model))
        let inspectorController = NSHostingController(rootView: InspectorView(model: model))
        // The size of the window must not follow the size of the content.
        sidebarController.sizingOptions = []
        inspectorController.sizingOptions = []
        let sidebar = NSSplitViewItem(sidebarWithViewController: sidebarController)
        sidebar.minimumThickness = 260
        sidebar.maximumThickness = 400
        let inspector = NSSplitViewItem(inspectorWithViewController: inspectorController)
        inspector.minimumThickness = 260
        inspector.maximumThickness = 400
        let center = NSSplitViewItem(viewController: content)
        center.minimumThickness = 400
        let conditionBar = NSSplitViewItemAccessoryViewController()
        conditionBar.view = NSHostingView(rootView: ConditionBar(model: model))
        center.addTopAlignedAccessoryViewController(conditionBar)
        trackChanges {
            let isHidden = model.mode != .grid || model.openedID != nil || Format.conditions(of: model.query).isEmpty
            conditionBar.isHidden = isHidden
            // The collapsed view would remain in the elements of the accessibility.
            conditionBar.view.isHidden = isHidden
        }
        split.splitViewItems = [sidebar, center, inspector]
        window.contentViewController = split
        window.initialFirstResponder = content.grid.collectionView
        window.setContentSize(NSSize(width: 1400, height: 900))
        window.minSize = NSSize(width: 960, height: 500)
        window.center()
        if let name = configuration.windowLayoutName {
            window.setFrameAutosaveName(name)
            split.splitView.autosaveName = name
        }

        let toolbar = NSToolbar(identifier: "Main")
        toolbar.delegate = self
        toolbar.displayMode = .iconOnly
        window.toolbar = toolbar
        window.toolbarStyle = .unified
        // AppKit may not validate the items until the next event of the user.
        trackChanges { [weak window] in
            _ = model.ids.isEmpty
            window?.toolbar?.validateVisibleItems()
        }

        trackChanges { [weak self] in
            guard let self else { return }
            // The text isn't replaced while the user is typing.
            if searchItem.searchField.stringValue != model.query.text, model.query.text != typedText || searchItem.searchField.currentEditor() == nil {
                searchItem.searchField.stringValue = model.query.text
                typedText = model.query.text
            }
        }
        trackChanges { [weak self] in
            guard let self, !model.errorMessages.isEmpty else { return }
            let messages = model.errorMessages
            model.errorMessages = []
            for message in messages {
                configuration.showError(message, self.window)
            }
        }
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    // MARK: NSWindowDelegate

    public func windowWillReturnUndoManager(_ window: NSWindow) -> UndoManager? {
        model.undoManager
    }

    // MARK: Mouse

    /// The events of the mouse reach here from any view of the window.
    public override func otherMouseDown(with event: NSEvent) {
        guard event.buttonNumber == 3, model.openedID != nil else {
            super.otherMouseDown(with: event)
            return
        }
        model.openedID = nil
    }

    /// Some drivers of the mouse send the gesture instead of the button.
    public override func swipe(with event: NSEvent) {
        guard event.deltaX > 0, model.openedID != nil else {
            super.swipe(with: event)
            return
        }
        model.openedID = nil
    }

    // MARK: PhotoActions

    public func openPhoto(_ sender: Any?) {
        guard let id = model.ids.first(where: model.selection.contains) else { return }
        model.open(id)
    }

    public func openInEditor(_ sender: Any?) {
        configuration.openInEditor(selectedURLs)
    }

    public func revealInFinder(_ sender: Any?) {
        configuration.revealInFinder(selectedURLs)
    }

    public func uploadToGooglePhotos(_ sender: Any?) {
        guard let parent = contentViewController else { return }
        let controller = NSHostingController(
            rootView: UploadView(uploads: uploads, ids: Array(model.selection), defaults: configuration.defaults) { [weak parent] in
                parent?.presentedViewControllers?.forEach { parent?.dismiss($0) }
            })
        parent.presentAsSheet(controller)
    }

    public func setRating(_ sender: NSMenuItem) {
        model.edit(SidecarEdit(rating: sender.tag))
    }

    public func setLabel(_ sender: NSMenuItem) {
        guard let label = sender.representedObject as? String else { return }
        model.edit(SidecarEdit(label: label.isEmpty ? .clear : .set(label)))
    }

    public func showMode(_ sender: NSMenuItem) {
        guard let mode = BrowserModel.Mode(rawValue: sender.tag) else { return }
        model.openedID = nil
        model.mode = mode
    }

    public func startSlideshow(_ sender: Any?) {
        guard let window else { return }
        let defaults = configuration.defaults
        let dialog = SlideshowDialog(defaults: defaults) { [weak window] response in
            guard let window, let sheet = window.attachedSheet else { return }
            window.endSheet(sheet, returnCode: response)
        }
        window.beginSheet(NSWindow(contentViewController: NSHostingController(rootView: dialog))) { [weak self] response in
            guard response == .OK else { return }
            self?.showSlideshow(SlideshowSettings(defaults: defaults))
        }
    }

    private func showSlideshow(_ settings: SlideshowSettings) {
        guard let screen = window?.screen ?? NSScreen.main else { return }
        let controller = SlideshowController(library: model.library, ids: model.ids, settings: settings, second: configuration.slideshowSecond, screen: screen) {
            [weak self] hasNoReadablePhoto in
            self?.slideshow = nil
            if hasNoReadablePhoto {
                self?.model.errorMessages.append(
                    BrowserModel.ErrorMessage(title: "スライドショーを表示できません", details: "読み込める写真がありません。"))
            }
        }
        slideshow = controller
        controller.start(from: model.ids.firstIndex(where: model.selection.contains) ?? 0)
    }

    public func setInfoOverlay(_ sender: NSMenuItem) {
        guard let overlay = BrowserModel.InfoOverlay(rawValue: sender.tag) else { return }
        model.infoOverlay = overlay
    }

    public func showNextInfoOverlay(_ sender: Any?) {
        model.infoOverlay = model.infoOverlay.next
    }

    public func setOrderKey(_ sender: NSMenuItem) {
        guard let key = sender.representedObject as? PhotoOrder.Key else { return }
        model.order.key = key
    }

    public func setOrderDirection(_ sender: NSMenuItem) {
        guard let ascending = sender.representedObject as? Bool else { return }
        model.order.ascending = ascending
    }

    public func toggleGrouping(_ sender: Any?) {
        model.isGrouped.toggle()
    }

    public func enlargeThumbnails(_ sender: Any?) {
        model.setThumbnailWidth(model.thumbnailWidth * Self.thumbnailScale)
    }

    public func shrinkThumbnails(_ sender: Any?) {
        model.setThumbnailWidth(model.thumbnailWidth / Self.thumbnailScale)
    }

    public func zoomIn(_ sender: Any?) {
        model.setZoom(model.currentZoom * Self.zoomScale)
    }

    public func zoomOut(_ sender: Any?) {
        model.setZoom(model.currentZoom / Self.zoomScale)
    }

    public func zoomToFit(_ sender: Any?) {
        model.zoom = nil
    }

    public func zoomToActualSize(_ sender: Any?) {
        model.setZoom(1)
    }

    public func saveSmartAlbum(_ sender: Any?) {
        let alert = NSAlert()
        alert.messageText = "現在の条件をスマートアルバムとして保存"
        alert.addButton(withTitle: "保存").setAccessibilityIdentifier("save-album-ok")
        alert.addButton(withTitle: "キャンセル")
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 240, height: 24))
        field.placeholderString = "名前"
        field.setAccessibilityIdentifier("album-name")
        alert.accessoryView = field
        alert.window.initialFirstResponder = field
        alert.beginSheetModal(for: window!) { [model] response in
            guard response == .alertFirstButtonReturn, !field.stringValue.isEmpty else { return }
            model.saveAlbum(name: field.stringValue)
        }
    }

    public func focusSearch(_ sender: Any?) {
        searchItem.beginSearchInteraction()
    }

    public func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        switch menuItem.action {
        case #selector(openPhoto(_:)), #selector(setRating(_:)), #selector(setLabel(_:)):
            return !model.selection.isEmpty
        case #selector(openInEditor(_:)), #selector(revealInFinder(_:)):
            return (try? model.library.hasOnlinePhoto(Array(model.selection))) == true
        case #selector(uploadToGooglePhotos(_:)):
            return !model.selection.isEmpty && uploads.state == .idle
        case #selector(showMode(_:)):
            menuItem.state = menuItem.tag == model.mode.rawValue ? .on : .off
            return true
        case #selector(startSlideshow(_:)):
            return !model.ids.isEmpty
        case #selector(setInfoOverlay(_:)):
            menuItem.state = menuItem.tag == model.infoOverlay.rawValue ? .on : .off
            return model.openedID != nil
        case #selector(showNextInfoOverlay(_:)):
            return model.openedID != nil
        case #selector(setOrderKey(_:)):
            menuItem.state = menuItem.representedObject as? PhotoOrder.Key == model.order.key ? .on : .off
            return true
        case #selector(setOrderDirection(_:)):
            menuItem.state = menuItem.representedObject as? Bool == model.order.ascending ? .on : .off
            return true
        case #selector(toggleGrouping(_:)):
            menuItem.state = model.isGrouped ? .on : .off
            return model.order.key.isGroupable
        case #selector(enlargeThumbnails(_:)):
            return model.thumbnailWidth < BrowserModel.thumbnailWidthRange.upperBound
        case #selector(shrinkThumbnails(_:)):
            return model.thumbnailWidth > BrowserModel.thumbnailWidthRange.lowerBound
        case #selector(zoomIn(_:)):
            return model.openedID != nil && model.currentZoom < model.zoomRange.upperBound
        case #selector(zoomOut(_:)):
            return model.openedID != nil && model.currentZoom > model.zoomRange.lowerBound
        case #selector(zoomToFit(_:)):
            return model.openedID != nil && model.zoom != nil
        case #selector(zoomToActualSize(_:)):
            return model.openedID != nil && model.currentZoom != 1
        default:
            return true
        }
    }

    public func validateToolbarItem(_ item: NSToolbarItem) -> Bool {
        item.itemIdentifier != .slideshow || !model.ids.isEmpty
    }

    private var selectedURLs: [URL] {
        do {
            return try model.library.urls(of: Array(model.selection))
        } catch {
            model.errorMessages.append(BrowserModel.ErrorMessage(title: "選択した写真のファイルを取得できません", details: error.localizedDescription))
            return []
        }
    }

    // MARK: NSToolbarDelegate

    public func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [.toggleSidebar, .sidebarTrackingSeparator, .mode, .space, .order, .space, .group, .space, .thumbnailWidth, .flexibleSpace, .slideshow, .saveAlbum, .search, .inspectorTrackingSeparator, .toggleInspector]
    }

    public func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarDefaultItemIdentifiers(toolbar)
    }

    public func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier identifier: NSToolbarItem.Identifier, willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        switch identifier {
        case .mode:
            return hostingItem(identifier, "表示", ModePicker(model: model))
        case .order:
            return hostingItem(identifier, "並べ替え", OrderPicker(model: model))
        case .group:
            return hostingItem(identifier, "グループに分ける", GroupToggle(model: model))
        case .thumbnailWidth:
            return hostingItem(identifier, "サムネイルの大きさ", ThumbnailWidthSlider(model: model))
        case .slideshow:
            let item = NSToolbarItem(itemIdentifier: identifier)
            item.label = "スライドショー"
            item.toolTip = item.label
            item.image = NSImage(systemSymbolName: "play.rectangle", accessibilityDescription: item.label)
            item.action = #selector(PhotoActions.startSlideshow(_:))
            return item
        case .saveAlbum:
            let item = NSToolbarItem(itemIdentifier: identifier)
            item.label = "スマートアルバムとして保存"
            item.toolTip = item.label
            item.image = NSImage(systemSymbolName: "rectangle.stack.badge.plus", accessibilityDescription: item.label)
            item.action = #selector(PhotoActions.saveSmartAlbum(_:))
            return item
        case .search:
            searchItem.preferredWidthForSearchField = 220
            searchItem.visibilityPriority = .high
            searchItem.searchField.widthAnchor.constraint(greaterThanOrEqualToConstant: 160).isActive = true
            searchItem.searchField.placeholderString = "ファイル名、キーワード、地名"
            searchItem.searchField.target = self
            searchItem.searchField.action = #selector(searchTextDidChange(_:))
            searchItem.searchField.setAccessibilityIdentifier("search")
            return searchItem
        default:
            return nil
        }
    }

    @objc private func searchTextDidChange(_ sender: NSSearchField) {
        typedText = sender.stringValue
        model.query.text = sender.stringValue
    }

    private func hostingItem(_ identifier: NSToolbarItem.Identifier, _ label: String, _ view: some View) -> NSToolbarItem {
        let item = NSToolbarItem(itemIdentifier: identifier)
        item.label = label
        item.view = NSHostingView(rootView: view)
        return item
    }
}

extension NSToolbarItem.Identifier {
    fileprivate static let mode = Self("mode")
    fileprivate static let order = Self("order")
    fileprivate static let group = Self("group")
    fileprivate static let thumbnailWidth = Self("thumbnailWidth")
    fileprivate static let slideshow = Self("slideshow")
    fileprivate static let saveAlbum = Self("saveAlbum")
    fileprivate static let search = Self("search")
}

private struct ModePicker: View {
    @Bindable var model: BrowserModel

    var body: some View {
        Picker("表示", selection: Binding(get: { model.mode }, set: { mode in
            model.openedID = nil
            model.mode = mode
        })) {
            ForEach(BrowserModel.Mode.allCases, id: \.self) { mode in
                Label(mode.title, systemImage: mode.symbolName).help(mode.title).tag(mode)
            }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .accessibilityIdentifier("mode")
    }
}

private struct OrderPicker: View {
    @Bindable var model: BrowserModel

    var body: some View {
        Menu {
            Picker("項目", selection: $model.order.key) {
                ForEach(PhotoOrder.Key.allCases, id: \.self) { Text(Format.title(of: $0)).tag($0) }
            }
            .pickerStyle(.inline)
            Picker("順序", selection: $model.order.ascending) {
                ForEach([true, false], id: \.self) { Text(Format.title(ofAscending: $0)).tag($0) }
            }
            .pickerStyle(.inline)
        } label: {
            Label("\(Format.title(of: model.order.key)) \(model.order.ascending ? "↑" : "↓")", systemImage: "arrow.up.arrow.down").labelStyle(.titleAndIcon)
        }
        .fixedSize()
        .accessibilityIdentifier("order")
    }
}

private struct GroupToggle: View {
    @Bindable var model: BrowserModel

    var body: some View {
        Toggle("グループに分ける", systemImage: "square.grid.3x1.below.line.grid.1x2", isOn: $model.isGrouped)
            .toggleStyle(.button)
            .labelStyle(.iconOnly)
            .help("グループに分ける")
            .disabled(!model.order.key.isGroupable)
            .accessibilityIdentifier("group")
    }
}

private struct ThumbnailWidthSlider: View {
    @Bindable var model: BrowserModel

    var body: some View {
        Slider(value: $model.thumbnailWidth, in: BrowserModel.thumbnailWidthRange) {
            Text("サムネイルの大きさ")
        } minimumValueLabel: {
            Image(systemName: "photo").imageScale(.small).accessibilityIdentifier("thumbnail-width-small")
        } maximumValueLabel: {
            Image(systemName: "photo").imageScale(.large).accessibilityIdentifier("thumbnail-width-large")
        }
        .labelsHidden()
        .frame(width: 100)
        .controlSize(.small)
        .padding(.horizontal, 8)
        .help("サムネイルの大きさ")
        .accessibilityIdentifier("thumbnail-width")
    }
}

/// Switches the views in the center of the window.
final class ContentViewController: NSViewController {
    let grid: GridViewController
    let viewer: PhotoViewController

    private let model: BrowserModel
    private let uploads: UploadModel
    private lazy var map = MapViewController(model: model)
    private lazy var statistics = {
        let controller = NSHostingController(rootView: StatisticsView(model: model))
        controller.sizingOptions = []
        return controller
    }()
    private let container = NSView()
    private var current: NSViewController?

    init(model: BrowserModel, uploads: UploadModel, configuration: AppConfiguration) {
        self.model = model
        self.uploads = uploads
        let loader = ImageLoader(library: model.library)
        grid = GridViewController(model: model, loader: loader, configuration: configuration)
        viewer = PhotoViewController(model: model, loader: loader)
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override func loadView() {
        view = NSView()
        let statusBar = NSHostingView(rootView: StatusBar(model: model, uploads: uploads))
        statusBar.sizingOptions = [.intrinsicContentSize]
        for subview in [container, statusBar] {
            subview.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(subview)
            subview.leadingAnchor.constraint(equalTo: view.leadingAnchor).isActive = true
            subview.trailingAnchor.constraint(equalTo: view.trailingAnchor).isActive = true
        }
        NSLayoutConstraint.activate([
            container.topAnchor.constraint(equalTo: view.topAnchor), container.bottomAnchor.constraint(equalTo: statusBar.topAnchor),
            statusBar.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        trackChanges { [weak self] in
            guard let self else { return }
            if model.openedID != nil {
                show(viewer)
                return
            }
            switch model.mode {
            case .grid: show(grid)
            case .map: show(map)
            case .statistics: show(statistics)
            }
        }
    }

    private func show(_ controller: NSViewController) {
        guard controller !== current else { return }
        current?.view.removeFromSuperview()
        current?.removeFromParent()
        current = controller
        addChild(controller)
        controller.view.frame = container.bounds
        controller.view.autoresizingMask = [.width, .height]
        container.addSubview(controller.view)
        view.window?.makeFirstResponder(controller === grid ? grid.collectionView : controller.view)
    }
}

/// Changes the zoom of the opened photo.
private struct ZoomControl: View {
    let model: BrowserModel

    var body: some View {
        HStack(spacing: 8) {
            Button("フィット") { model.zoom = nil }
                .fixedSize()
                .disabled(model.zoom == nil)
                .help("画面にフィット")
                .accessibilityIdentifier("zoom-fit")
            Button("等倍") { model.setZoom(1) }
                .fixedSize()
                .disabled(model.currentZoom == 1)
                .help("等倍")
                .accessibilityIdentifier("zoom-actual")
            // The same distance of the slider changes the size at the same ratio.
            Slider(
                value: Binding(get: { log2(model.currentZoom) }, set: { model.setZoom(exp2($0)) }),
                in: log2(model.zoomRange.lowerBound)...log2(model.zoomRange.upperBound)
            ) {
                Text("拡大率")
            }
            .labelsHidden()
            .frame(minWidth: 40, maxWidth: 120)
            .help("拡大率")
            .accessibilityIdentifier("zoom")
            Text(model.currentZoom.formatted(.percent.precision(.fractionLength(0)).grouping(.never)))
                .frame(width: 40, alignment: .trailing)
                .accessibilityIdentifier("zoom-percentage")
        }
        .controlSize(.small)
    }
}

/// Shows the conditions of the search above the grid.
private struct ConditionBar: View {
    let model: BrowserModel

    var body: some View {
        let text = Format.conditions(of: model.query).joined(separator: "  ·  ")
        HStack(spacing: 8) {
            Text(text)
                .lineLimit(1)
                .truncationMode(.tail)
                .help(text)
                .accessibilityIdentifier("conditions")
            Spacer(minLength: 0)
            Button("検索条件を削除", systemImage: "xmark.circle.fill") { model.clearConditions() }
                .labelStyle(.iconOnly)
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .help("検索条件を削除")
                .accessibilityIdentifier("clear-conditions")
        }
        .padding(.horizontal, 4)
        .frame(height: 24)
    }
}

private struct StatusBar: View {
    let model: BrowserModel
    let uploads: UploadModel

    var body: some View {
        VStack(spacing: 2) {
            HStack(spacing: 16) {
                Text(count).accessibilityIdentifier("count").layoutPriority(1)
                Spacer(minLength: 0).layoutPriority(-2)
                if model.pendingWriteCount > 0 {
                    Text("書き込み待ち \(model.pendingWriteCount)枚").accessibilityIdentifier("pending-writes")
                }
                if case .uploading(let completed, let total) = uploads.state {
                    Text("Google Photosにアップロード中 \(completed.formatted())/\(total.formatted())枚完了")
                        .accessibilityIdentifier("upload-progress")
                }
                switch model.progress {
                case .idle:
                    EmptyView()
                case .scanning:
                    Text("フォルダを確認中").accessibilityIdentifier("progress")
                case .working(let work, let completed, let total):
                    Text("\(title(of: work)) \(completed.formatted())/\(total.formatted())枚完了").accessibilityIdentifier("progress")
                }
                if model.openedID != nil {
                    // The slider becomes shorter so that the texts aren't truncated.
                    ZoomControl(model: model).layoutPriority(-1)
                }
            }
            .lineLimit(1)
            if model.progress != .idle {
                ProgressView(value: fraction)
                    .progressViewStyle(.linear)
                    .controlSize(.small)
                    .accessibilityIdentifier("progress-bar")
                    // The bar would show the previous work for a while because the change of the value is animated.
                    .id(work)
            }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .monospacedDigit()
        .padding(.horizontal, 12)
        // The height is constant so that the grid doesn't move when the work starts.
        .frame(height: 36)
        .frame(maxWidth: .infinity)
        .background(.bar)
    }

    /// It is nil while the total isn't known.
    private var fraction: Double? {
        guard case .working(_, let completed, let total) = model.progress else { return nil }
        return Double(completed) / Double(total)
    }

    private var work: Library.Work? {
        guard case .working(let work, _, _) = model.progress else { return nil }
        return work
    }

    private var count: String {
        let total = "\(model.ids.count.formatted())枚"
        return model.selection.isEmpty ? total : "\(total)中 \(model.selection.count.formatted())枚を選択"
    }

    private func title(of work: Library.Work) -> String {
        switch work {
        case .importing: "写真を読み込み中"
        case .thumbnail: "サムネイルを作成中"
        case .makerNote: "メーカーノートを取り込み中"
        case .derived: "地名と太陽の位置を計算中"
        case .writing: "サイドカーに書き込み中"
        }
    }
}
