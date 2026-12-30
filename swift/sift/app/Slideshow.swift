import AppKit
import SiftLibrary
import SwiftUI

/// The effect which replaces the photo with the next one.
enum SlideshowTransition: String, CaseIterable {
    case dissolve
    case slide
    case wipe
    case fadeToBlack

    var title: String {
        switch self {
        case .dissolve: "ディゾルブ"
        case .slide: "スライド"
        case .wipe: "ワイプ"
        case .fadeToBlack: "黒にフェード"
        }
    }
}

@MainActor
struct SlideshowSettings {
    static let intervalRange = 1...60

    /// The seconds for which each photo is shown. The duration of the transition isn't included.
    var interval = 5
    var transition = SlideshowTransition.dissolve

    init(defaults: UserDefaults) {
        if let value = defaults.object(forKey: AppConfiguration.slideshowIntervalKey) as? Int {
            interval = min(max(value, Self.intervalRange.lowerBound), Self.intervalRange.upperBound)
        }
        if let transition = defaults.string(forKey: AppConfiguration.slideshowTransitionKey).flatMap(SlideshowTransition.init) {
            self.transition = transition
        }
    }

    func save(to defaults: UserDefaults) {
        defaults.set(interval, forKey: AppConfiguration.slideshowIntervalKey)
        defaults.set(transition.rawValue, forKey: AppConfiguration.slideshowTransitionKey)
    }
}

/// Decides the settings before the slideshow. The settings are saved only when the slideshow is started.
struct SlideshowDialog: View {
    let defaults: UserDefaults
    let finish: (NSApplication.ModalResponse) -> Void

    @State private var settings: SlideshowSettings

    init(defaults: UserDefaults, finish: @escaping (NSApplication.ModalResponse) -> Void) {
        self.defaults = defaults
        self.finish = finish
        _settings = State(initialValue: SlideshowSettings(defaults: defaults))
    }

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section("スライドショー") {
                    Stepper(value: $settings.interval, in: SlideshowSettings.intervalRange) {
                        LabeledContent("表示時間", value: "\(settings.interval)秒")
                    }
                    .accessibilityIdentifier("slideshow-interval")
                    Picker("トランジション", selection: $settings.transition) {
                        ForEach(SlideshowTransition.allCases, id: \.self) { Text($0.title).tag($0) }
                    }
                    .accessibilityIdentifier("slideshow-transition")
                }
            }
            .formStyle(.grouped)
            HStack {
                Spacer()
                Button("キャンセル", role: .cancel) { finish(.cancel) }
                    .keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("slideshow-cancel")
                Button("開始") {
                    settings.save(to: defaults)
                    finish(.OK)
                }
                .keyboardShortcut(.defaultAction)
                .accessibilityIdentifier("slideshow-start")
            }
            .padding()
        }
        .frame(width: 400, height: 200)
    }
}

/// Shows the photos in the full screen in the order of the IDs. It is closed after the last photo or when the user moves to the other window.
@MainActor
final class SlideshowController: NSObject, NSWindowDelegate {
    private final class Window: NSWindow {
        var onKey: ((NSEvent) -> Void)?

        override var canBecomeKey: Bool { true }
        /// The items of the menu must not edit the photos in the window behind the slideshow.
        override var canBecomeMain: Bool { true }

        override func keyDown(with event: NSEvent) {
            onKey?(event)
        }
    }

    private struct Slide: Sendable {
        let index: Int
        let name: String
        let image: CGImage
    }

    private static let pauseCheckInterval = Duration.milliseconds(100)

    private let library: Library
    private let ids: [Int64]
    private let settings: SlideshowSettings
    private let second: Duration
    private let onClose: (_ hasNoReadablePhoto: Bool) -> Void
    private let window: Window
    private let slideView: SlideView
    private let maxPixelSize: Int
    private var activity: (any NSObjectProtocol)?
    private var task: Task<Void, Never>?
    private var loading: Task<Slide?, Never>?
    private var hasShownPhoto = false
    private var isPaused = false

    init(library: Library, ids: [Int64], settings: SlideshowSettings, second: Duration, screen: NSScreen, onClose: @escaping (_ hasNoReadablePhoto: Bool) -> Void) {
        self.library = library
        self.ids = ids
        self.settings = settings
        self.second = second
        self.onClose = onClose
        maxPixelSize = Int(max(screen.frame.width, screen.frame.height) * screen.backingScaleFactor)
        window = Window(contentRect: screen.frame, styleMask: .borderless, backing: .buffered, defer: false)
        slideView = SlideView(frame: NSRect(origin: .zero, size: screen.frame.size), topInset: screen.safeAreaInsets.top, transitionDuration: second)
        super.init()
        window.isReleasedWhenClosed = false
        window.animationBehavior = .none
        window.backgroundColor = .black
        window.level = NSWindow.Level(rawValue: NSWindow.Level.mainMenu.rawValue + 1)
        window.collectionBehavior = .fullScreenAuxiliary
        window.contentView = slideView
        window.delegate = self
        window.onKey = { [weak self] in self?.handle($0) }
    }

    func start(from index: Int) {
        activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .idleDisplaySleepDisabled], reason: "Slideshow")
        window.makeKeyAndOrderFront(nil)
        NSCursor.setHiddenUntilMouseMoves(true)
        task = Task { await run(from: index) }
    }

    private func close(hasNoReadablePhoto: Bool = false) {
        guard let task else { return }
        self.task = nil
        task.cancel()
        loading?.cancel()
        activity.map(ProcessInfo.processInfo.endActivity)
        window.delegate = nil
        window.close()
        onClose(hasNoReadablePhoto)
    }

    func windowDidResignKey(_ notification: Notification) {
        close()
    }

    private func handle(_ event: NSEvent) {
        if event.keyCode == 53 {
            close()
        } else if event.charactersIgnoringModifiers == " ", !event.isARepeat {
            isPaused.toggle()
        }
    }

    private func run(from index: Int) async {
        load(from: index)
        while let slide = await nextSlide(), !Task.isCancelled {
            load(from: slide.index + 1)
            let transition = hasShownPhoto ? settings.transition : nil
            hasShownPhoto = true
            slideView.show(slide.image, name: slide.name, transition: transition)
            await wait(for: second * settings.interval + (transition == nil ? .zero : slideView.transitionDuration))
        }
        if !Task.isCancelled {
            close(hasNoReadablePhoto: !hasShownPhoto)
        }
    }

    /// Waits for the photo which is being loaded. The shown photo stays while the slideshow is paused even if the next one is already loaded.
    private func nextSlide() async -> Slide? {
        let slide = await loading?.value
        while isPaused, hasShownPhoto, !Task.isCancelled {
            try? await Task.sleep(for: Self.pauseCheckInterval)
        }
        return slide
    }

    /// Loads the first readable photo at the index or after it.
    private func load(from index: Int) {
        loading = Task.detached(priority: .userInitiated) { [library, ids, maxPixelSize] in
            for index in ids.indices.dropFirst(index) {
                guard !Task.isCancelled else { return nil }
                guard let photo = try? library.catalog.photos([ids[index]]).first,
                    let image = ImageLoader.preview(of: photo, maxPixelSize: maxPixelSize, library: library)
                else { continue }
                return Slide(index: index, name: photo.name, image: image)
            }
            return nil
        }
    }

    /// The time while the slideshow is paused isn't counted.
    private func wait(for duration: Duration) async {
        let clock = ContinuousClock()
        var remaining = duration
        while remaining > .zero, !Task.isCancelled {
            let start = clock.now
            try? await Task.sleep(for: min(remaining, Self.pauseCheckInterval))
            if !isPaused {
                remaining -= start.duration(to: clock.now)
            }
        }
    }
}

/// Draws the photo and the transition from the previous one.
private final class SlideView: NSView {
    let transitionDuration: Duration

    /// The height of the area which is hidden by the housing of the camera.
    private let topInset: CGFloat
    private var current: CALayer?

    init(frame: NSRect, topInset: CGFloat, transitionDuration: Duration) {
        self.topInset = topInset
        self.transitionDuration = transitionDuration
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = .black
        setAccessibilityElement(true)
        setAccessibilityRole(.image)
        setAccessibilityIdentifier("slideshow")
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    /// The photo is replaced immediately when the transition is nil.
    func show(_ image: CGImage, name: String, transition: SlideshowTransition?) {
        setAccessibilityLabel(name)
        let (incoming, outgoing) = (makeSlide(image), current)
        current = incoming
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        CATransaction.setCompletionBlock {
            outgoing?.removeFromSuperlayer()
            incoming.mask = nil
        }
        layer?.addSublayer(incoming)
        if let outgoing, let transition {
            animate(transition, from: outgoing, to: incoming)
        }
        CATransaction.commit()
    }

    /// The slide covers the whole view, so that the previous photo isn't seen around the photo.
    private func makeSlide(_ image: CGImage) -> CALayer {
        let slide = CALayer()
        slide.frame = bounds
        slide.backgroundColor = .black
        let photo = CALayer()
        photo.frame = CGRect(x: 0, y: 0, width: bounds.width, height: bounds.height - topInset)
        photo.contentsGravity = .resizeAspect
        photo.contents = image
        slide.addSublayer(photo)
        return slide
    }

    private func animate(_ transition: SlideshowTransition, from outgoing: CALayer, to incoming: CALayer) {
        let (left, center, right) = (bounds.midX - bounds.width, bounds.midX, bounds.midX + bounds.width)
        switch transition {
        case .dissolve:
            animate(incoming, "opacity", [0, 1])
        case .slide:
            animate(incoming, "position.x", [right, center])
            animate(outgoing, "position.x", [center, left])
        case .wipe:
            let mask = CALayer()
            mask.frame = bounds
            mask.backgroundColor = .black
            incoming.mask = mask
            animate(mask, "position.x", [right, center])
        case .fadeToBlack:
            animate(outgoing, "opacity", [1, 0, 0])
            animate(incoming, "opacity", [0, 0, 1])
        }
    }

    private func animate(_ layer: CALayer, _ keyPath: String, _ values: [CGFloat]) {
        let animation = CAKeyframeAnimation(keyPath: keyPath)
        animation.values = values
        animation.duration = transitionDuration / .seconds(1)
        animation.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        // The photo would be shown without the effect in the frame which is drawn before the animation begins.
        animation.fillMode = .backwards
        layer.add(animation, forKey: keyPath)
    }
}
