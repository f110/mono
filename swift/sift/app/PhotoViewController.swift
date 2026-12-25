import AppKit
import SiftLibrary

/// Shows a photo in the whole area of the content.
final class PhotoViewController: NSViewController {
    private final class ImageView: NSView {
        var onKey: ((NSEvent) -> Bool)?
        var onDoubleClick: (() -> Void)?

        override var acceptsFirstResponder: Bool { true }

        override func keyDown(with event: NSEvent) {
            if onKey?(event) != true {
                super.keyDown(with: event)
            }
        }

        override func mouseDown(with event: NSEvent) {
            if event.clickCount == 2 {
                onDoubleClick?()
            }
        }
    }

    private let model: BrowserModel
    private let loader: ImageLoader
    private let imageLayer = CALayer()
    private var shownID: Int64?

    init(model: BrowserModel, loader: ImageLoader) {
        self.model = model
        self.loader = loader
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override func loadView() {
        let imageView = ImageView()
        imageView.wantsLayer = true
        imageView.layer?.backgroundColor = NSColor.black.cgColor
        imageLayer.contentsGravity = .resizeAspect
        imageLayer.actions = ["contents": NSNull(), "bounds": NSNull(), "position": NSNull()]
        imageView.layer?.addSublayer(imageLayer)
        imageView.setAccessibilityElement(true)
        imageView.setAccessibilityRole(.image)
        imageView.setAccessibilityIdentifier("viewer")
        imageView.onKey = { [weak self] in self?.handle($0) ?? false }
        imageView.onDoubleClick = { [weak self] in self?.model.openedID = nil }
        view = imageView
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        trackChanges { [weak self] in
            guard let self else { return }
            show(model.openedID)
        }
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        imageLayer.frame = view.bounds
        imageLayer.contentsScale = view.window?.backingScaleFactor ?? 2
    }

    private func show(_ id: Int64?) {
        guard id != shownID else { return }
        shownID = id
        guard let id, let index = model.ids.firstIndex(of: id) else {
            imageLayer.contents = nil
            view.setAccessibilityLabel(nil)
            return
        }
        // The next photo is loaded first because it is opened more often than the previous one.
        let neighbors = [index, index + 1, index - 1, index + 2].filter(model.ids.indices.contains).map { model.ids[$0] }
        guard let photos = try? model.library.catalog.photos(neighbors), let photo = photos.first, photo.id == id else { return }
        view.setAccessibilityLabel(photo.name)
        loader.cancelPendingPreviews()
        var isLoaded = false
        loader.loadPreview(of: photo, maxPixelSize: maxPixelSize) { [weak self] image in
            guard let self, shownID == id else { return }
            isLoaded = true
            imageLayer.contents = image
            view.setAccessibilityValue("\(image.width)x\(image.height)")
        }
        if !isLoaded {
            // The thumbnail is shown until the preview is decoded.
            imageLayer.contents = ImageLoader.storedPreview(of: photo, maxPixelSize: maxPixelSize, library: model.library)
            view.setAccessibilityValue(imageLayer.contents == nil ? "loading" : "thumbnail")
        }
        loader.prefetchPreviews(of: Array(photos.dropFirst()), maxPixelSize: maxPixelSize)
    }

    /// The images are decoded in the size of the screen, so that they don't have to be decoded again when the window is resized.
    private var maxPixelSize: Int {
        let screen = view.window?.screen ?? NSScreen.main
        let size = screen?.frame.size ?? NSSize(width: 1920, height: 1080)
        return Int(max(size.width, size.height) * (screen?.backingScaleFactor ?? 2))
    }

    private func handle(_ event: NSEvent) -> Bool {
        switch event.specialKey {
        case .leftArrow, .upArrow:
            model.openNeighbor(offset: -1)
        case .rightArrow, .downArrow:
            model.openNeighbor(offset: 1)
        case .carriageReturn, .enter:
            model.openedID = nil
        default:
            guard event.charactersIgnoringModifiers == " " || event.keyCode == 53 else { return false }
            model.openedID = nil
        }
        return true
    }
}
