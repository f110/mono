import AppKit
import SiftLibrary

/// Shows a photo in the whole area of the content.
final class PhotoViewController: NSViewController {
    private final class ImageView: NSView {
        var onKey: ((NSEvent) -> Bool)?
        var onDoubleClick: (() -> Void)?
        var onScroll: ((NSEvent) -> Void)?
        /// Passes the distance of the movement of the mouse.
        var onDrag: ((CGSize) -> Void)?

        private var dragPoint = NSPoint.zero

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
            dragPoint = event.locationInWindow
        }

        override func mouseDragged(with event: NSEvent) {
            let point = event.locationInWindow
            onDrag?(CGSize(width: point.x - dragPoint.x, height: point.y - dragPoint.y))
            dragPoint = point
        }

        override func scrollWheel(with event: NSEvent) {
            onScroll?(event)
        }

        override func viewDidChangeBackingProperties() {
            super.viewDidChangeBackingProperties()
            needsLayout = true
        }
    }

    /// The events of the mouse are handled by the image under the text.
    private final class OverlayField: NSTextField {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }

    private let model: BrowserModel
    private let loader: ImageLoader
    private let imageLayer = CALayer()
    private let overlayField = OverlayField(labelWithString: "")
    private var shownPhoto: Photo?
    private var originalSize: CGSize?
    /// The image in the size of the screen. It is the thumbnail until the image is decoded.
    private var preview: CGImage?
    private var isPreviewDecoded = false
    /// The image in the original size. It is loaded when the preview is too small for the zoom.
    private var original: CGImage?
    private var isOriginalRequested = false
    /// The position in the photo which is shown at the center of the view. The size of the photo is 1.
    private var center = CGPoint(x: 0.5, y: 0.5)
    private var isZoomingByScroll = false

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
        imageView.clipsToBounds = true
        imageView.layer?.backgroundColor = NSColor.black.cgColor
        imageLayer.contentsGravity = .resizeAspect
        imageLayer.actions = ["contents": NSNull(), "bounds": NSNull(), "position": NSNull()]
        imageView.layer?.addSublayer(imageLayer)
        imageView.setAccessibilityElement(true)
        imageView.setAccessibilityRole(.image)
        imageView.setAccessibilityIdentifier("viewer")
        imageView.onKey = { [weak self] in self?.handle($0) ?? false }
        imageView.onDoubleClick = { [weak self] in self?.model.openedID = nil }
        imageView.onScroll = { [weak self] in self?.scroll($0) }
        imageView.onDrag = { [weak self] in self?.move(by: $0) }
        view = imageView

        overlayField.wantsLayer = true
        overlayField.maximumNumberOfLines = 3
        overlayField.setAccessibilityIdentifier("info-overlay")
        overlayField.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(overlayField)
        NSLayoutConstraint.activate([
            overlayField.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 16),
            overlayField.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 20),
            overlayField.trailingAnchor.constraint(lessThanOrEqualTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -20),
        ])
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        trackChanges { [weak self] in
            guard let self else { return }
            show(model.openedID)
        }
        trackChanges { [weak self] in
            guard let self else { return }
            updateOverlay(model.infoOverlay)
        }
        trackChanges { [weak self] in
            guard let self else { return }
            // The change has to be tracked even if no photo is shown yet.
            _ = model.currentZoom
            layoutImage()
        }
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        imageLayer.contentsScale = view.window?.backingScaleFactor ?? 2
        layoutImage()
    }

    override func magnify(with event: NSEvent) {
        zoom(by: 1 + event.magnification, at: event)
    }

    private func layoutImage() {
        // The toolbar covers the rest of the view.
        let bounds = view.safeAreaRect
        guard let size = originalSize, !bounds.isEmpty else {
            imageLayer.frame = bounds
            updateImage()
            return
        }
        let pixels = view.window?.backingScaleFactor ?? 2
        let fitZoom = min(bounds.width / size.width, bounds.height / size.height) * pixels
        if model.fitZoom != fitZoom {
            model.fitZoom = fitZoom
        }
        let width = size.width * model.currentZoom / pixels
        let height = size.height * model.currentZoom / pixels
        // The outside of the photo is shown only when the photo is smaller than the view.
        let margin = CGSize(width: min(bounds.width / width / 2, 0.5), height: min(bounds.height / height / 2, 0.5))
        center.x = min(max(center.x, margin.width), 1 - margin.width)
        center.y = min(max(center.y, margin.height), 1 - margin.height)
        // The photo is blurred when its pixels are between the ones of the screen.
        imageLayer.frame = CGRect(
            x: ((bounds.midX - width * center.x) * pixels).rounded() / pixels, y: ((bounds.midY - height * center.y) * pixels).rounded() / pixels,
            width: width, height: height)
        updateImage()
    }

    private func updateImage() {
        guard let preview else {
            imageLayer.contents = nil
            view.setAccessibilityValue("loading")
            return
        }
        let shownSize = max(imageLayer.frame.width, imageLayer.frame.height) * (view.window?.backingScaleFactor ?? 2)
        let isEnlarged = shownSize > CGFloat(maxPixelSize)
        // The original image would be jagged when it is shrunk.
        let image = isEnlarged ? original ?? preview : preview
        if imageLayer.contents as AnyObject? !== image {
            imageLayer.contents = image
        }
        view.setAccessibilityValue(image === original || isPreviewDecoded ? "\(image.width)x\(image.height)" : "thumbnail")

        guard isEnlarged, !isOriginalRequested, let photo = shownPhoto, let size = originalSize,
            max(size.width, size.height) > CGFloat(maxPixelSize)
        else { return }
        isOriginalRequested = true
        loader.loadOriginal(of: photo, maxPixelSize: maxPixelSize) { [weak self] image in
            guard let self, shownPhoto?.id == photo.id else { return }
            original = image
            updateImage()
        }
    }

    private func move(by distance: CGSize) {
        center.x -= distance.width / imageLayer.frame.width
        center.y -= distance.height / imageLayer.frame.height
        layoutImage()
    }

    private func scroll(_ event: NSEvent) {
        // The inertia continues after the key is released.
        if event.momentumPhase.isEmpty {
            isZoomingByScroll = event.modifierFlags.contains(.command)
        }
        // The wheel of the mouse sends the number of the lines.
        let unit = event.hasPreciseScrollingDeltas ? 1.0 : 10
        guard isZoomingByScroll else {
            move(by: CGSize(width: event.scrollingDeltaX * unit, height: -event.scrollingDeltaY * unit))
            return
        }
        guard event.momentumPhase.isEmpty else { return }
        zoom(by: exp(event.scrollingDeltaY * unit * 0.01), at: event)
    }

    private func zoom(by scale: Double, at event: NSEvent) {
        let cursor = view.convert(event.locationInWindow, from: nil)
        let frame = imageLayer.frame
        let previous = model.currentZoom
        model.setZoom(previous * scale)
        // The part of the photo under the cursor stays there.
        let ratio = model.currentZoom / previous
        center.x = (cursor.x - frame.minX) / frame.width + (view.safeAreaRect.midX - cursor.x) / (frame.width * ratio)
        center.y = (cursor.y - frame.minY) / frame.height + (view.safeAreaRect.midY - cursor.y) / (frame.height * ratio)
        layoutImage()
    }

    private func show(_ id: Int64?) {
        guard id != shownPhoto?.id else { return }
        guard let id, let index = model.ids.firstIndex(of: id) else {
            shownPhoto = nil
            clearImages()
            updateImage()
            center = CGPoint(x: 0.5, y: 0.5)
            view.setAccessibilityLabel(nil)
            return
        }
        // The next photo is loaded first because it is opened more often than the previous one.
        let neighbors = [index, index + 1, index - 1, index + 2].filter(model.ids.indices.contains).map { model.ids[$0] }
        guard let photos = try? model.library.catalog.photos(neighbors), let photo = photos.first, photo.id == id else { return }
        shownPhoto = photo
        clearImages()
        originalSize = ImageLoader.originalSize(of: photo, maxPixelSize: maxPixelSize)
        layoutImage()
        updateOverlay(model.infoOverlay)
        view.setAccessibilityLabel(photo.name)
        loader.cancelPendingPreviews()
        loader.loadPreview(of: photo, maxPixelSize: maxPixelSize) { [weak self] image in
            guard let self, shownPhoto?.id == id else { return }
            (preview, isPreviewDecoded) = (image, true)
            updateImage()
        }
        if preview == nil {
            preview = ImageLoader.storedPreview(of: photo, maxPixelSize: maxPixelSize, library: model.library)
            updateImage()
        }
        loader.prefetchPreviews(of: Array(photos.dropFirst()), maxPixelSize: maxPixelSize)
    }

    private func clearImages() {
        (preview, original) = (nil, nil)
        (isPreviewDecoded, isOriginalRequested) = (false, false)
    }

    private func updateOverlay(_ overlay: BrowserModel.InfoOverlay) {
        guard let photo = shownPhoto, overlay != .none else {
            overlayField.isHidden = true
            return
        }
        let metadata = photo.metadata
        let details: [String?]
        switch overlay {
        case .none:
            details = []
        case .file:
            details = [metadata.capturedAt.map(Format.dateTime), metadata.width > 0 ? "\(metadata.width) × \(metadata.height)" : nil]
        case .exposure:
            let exposure = [
                metadata.shutterSpeed.map { "\(Format.shutterSpeed($0).replacingOccurrences(of: "\"", with: "")) 秒" },
                metadata.aperture.map { "f/\(Format.number($0))" }, metadata.iso.map { "ISO \($0)" },
            ].compactMap { $0 }
            let lens = [Format.focalLength(metadata), photo.lens.map { "(\($0))" }].compactMap { $0 }
            details = [exposure.joined(separator: "、"), lens.joined(separator: " ")]
        }

        // The text has to be readable on the white photos too. The shadow of the text is not enough by itself.
        let shadow = NSShadow()
        shadow.shadowColor = .black
        shadow.shadowBlurRadius = 3
        overlayField.shadow = shadow
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byTruncatingTail
        style.lineSpacing = 2
        let attributes: [NSAttributedString.Key: Any] = [.foregroundColor: NSColor.white, .shadow: shadow, .paragraphStyle: style]
        let text = NSMutableAttributedString(string: photo.name, attributes: attributes.merging([.font: NSFont.systemFont(ofSize: 22, weight: .semibold)]) { $1 })
        for line in details.compactMap({ $0 }) where !line.isEmpty {
            text.append(NSAttributedString(string: "\n\(line)", attributes: attributes.merging([.font: NSFont.systemFont(ofSize: 14, weight: .medium)]) { $1 }))
        }
        overlayField.attributedStringValue = text
        overlayField.isHidden = false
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
            if event.charactersIgnoringModifiers?.lowercased() == "i", !event.modifierFlags.contains(.command) {
                model.infoOverlay = model.infoOverlay.next
                return true
            }
            // The drivers of the mouse may send Command-[ to go back.
            let isBack = event.charactersIgnoringModifiers == "[" && event.modifierFlags.contains(.command)
            guard isBack || event.charactersIgnoringModifiers == " " || event.keyCode == 53 else { return false }
            model.openedID = nil
        }
        return true
    }
}
