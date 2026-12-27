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

    /// The events of the mouse are handled by the image under the text.
    private final class OverlayField: NSTextField {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }

    private let model: BrowserModel
    private let loader: ImageLoader
    private let imageLayer = CALayer()
    private let overlayField = OverlayField(labelWithString: "")
    private var shownPhoto: Photo?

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
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        imageLayer.frame = view.bounds
        imageLayer.contentsScale = view.window?.backingScaleFactor ?? 2
    }

    private func show(_ id: Int64?) {
        guard id != shownPhoto?.id else { return }
        guard let id, let index = model.ids.firstIndex(of: id) else {
            shownPhoto = nil
            imageLayer.contents = nil
            view.setAccessibilityLabel(nil)
            return
        }
        // The next photo is loaded first because it is opened more often than the previous one.
        let neighbors = [index, index + 1, index - 1, index + 2].filter(model.ids.indices.contains).map { model.ids[$0] }
        guard let photos = try? model.library.catalog.photos(neighbors), let photo = photos.first, photo.id == id else { return }
        shownPhoto = photo
        updateOverlay(model.infoOverlay)
        view.setAccessibilityLabel(photo.name)
        loader.cancelPendingPreviews()
        var isLoaded = false
        loader.loadPreview(of: photo, maxPixelSize: maxPixelSize) { [weak self] image in
            guard let self, shownPhoto?.id == id else { return }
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
