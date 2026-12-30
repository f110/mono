import AppKit
import SiftApp
import SiftLibrary
import XCTest

/// Shows the photos in the full screen one after another.
@MainActor
final class SlideshowTest: ScenarioTestCase {
    private var dialog: NSWindow? { driver.window.attachedSheet }
    private var slideshow: NSWindow? { NSApp.windows.first { $0.isVisible && $0.contentView?.accessibilityIdentifier() == "slideshow" } }
    private var shownName: String? { slideshow?.contentView?.accessibilityLabel() }

    private func openDialog() throws {
        try driver.menu("表示", "スライドショー…")
        _ = try driver.find("slideshow-start")
    }

    private func start() throws {
        try driver.press("slideshow-start")
        try driver.wait("the slideshow is not started") { shownName != nil }
    }

    func testSlideshowFromSelection() throws {
        try launch(defaults: ["slideshowInterval": 3])
        try select("wide.NEF")
        try openDialog()
        driver.attachScreenshot("dialog", window: dialog)
        try start()
        XCTAssertEqual(shownName, "wide.NEF")
        XCTAssertEqual(slideshow?.frame, driver.window.screen?.frame)
        try driver.wait("the next photo is not shown") { shownName == "night.JPG" }

        driver.key(" ", code: 49, window: slideshow)
        driver.pump(1.2)
        XCTAssertEqual(shownName, "night.JPG")
        driver.key(" ", code: 49, window: slideshow)
        try driver.wait("the slideshow is not resumed") { shownName == "old.JPG" }
        try driver.wait("the slideshow is not finished") { slideshow == nil }
        XCTAssertEqual(driver.errors, [])
    }

    /// The buttons which don't fit in the toolbar are not found.
    private func toolbarButton(_ label: String) -> Element? {
        Element.application.first { $0.role == "AXButton" && [$0.label, $0.title].contains(label) }
    }

    func testToolbar() throws {
        try launch()
        let button = try XCTUnwrap(driver.window.toolbar?.items.first { $0.label == "スライドショー" })
        try driver.wait("the button is not enabled", timeout: 3) { button.isEnabled }
        driver.pump(0.3)
        driver.attachScreenshot("toolbar")
        XCTAssertNotNil(toolbarButton("スマートアルバムとして保存"))
        XCTAssertTrue(try XCTUnwrap(toolbarButton("スライドショー")).press())
        try driver.press("slideshow-cancel")
        try driver.wait("the dialog is not closed") { dialog == nil }

        driver.model.query.text = "nothing"
        try driver.wait("the photos are not filtered") { driver.model.ids.isEmpty }
        try driver.wait("the button is not disabled", timeout: 3) { !button.isEnabled }
    }

    func testSettings() throws {
        try launch()
        try openDialog()
        XCTAssertEqual(try driver.find("slideshow-transition").value, "ディゾルブ")
        try driver.choose("ワイプ", from: "slideshow-transition")
        try driver.press("slideshow-cancel")
        try driver.wait("the dialog is not closed") { dialog == nil }
        XCTAssertNil(slideshow)

        try openDialog()
        XCTAssertEqual(try driver.find("slideshow-transition").value, "ディゾルブ")
        try driver.choose("スライド", from: "slideshow-transition")
        try start()
        XCTAssertEqual(shownName, "tele.NEF")
        driver.key("\u{1b}", code: 53, window: slideshow)
        try driver.wait("the slideshow is not closed") { slideshow == nil }

        try openDialog()
        XCTAssertEqual(try driver.find("slideshow-transition").value, "スライド")
        try driver.press("slideshow-cancel")
    }

    func testTransitions() throws {
        try launch(defaults: ["slideshowInterval": 2])
        for title in ["ディゾルブ", "スライド", "ワイプ", "黒にフェード"] {
            try openDialog()
            try driver.choose(title, from: "slideshow-transition")
            try start()
            try driver.wait("the next photo is not shown by \(title)") { shownName == "wide.NEF" }
            driver.pump(0.05)
            driver.attachScreenshot("transition-\(title)", window: slideshow)
            driver.pump(0.2)
            driver.attachScreenshot("finished-\(title)", window: slideshow)
            driver.key("\u{1b}", code: 53, window: slideshow)
            try driver.wait("the slideshow is not closed") { slideshow == nil }
        }
    }

    /// Makes the photos unreadable by removing both of the volume and the thumbnails.
    private func removeImages(except name: String? = nil) throws {
        driver.fixture.volumes.unmount("disk")
        let photos = try driver.model.library.catalog.photos(driver.model.ids)
        let keptHash = photos.first { $0.name == name }?.contentHash?.map { String(format: "%02x", $0) }.joined()
        let directory = driver.fixture.libraryDirectory.appendingPathComponent("thumbnails")
        for case let url as URL in try XCTUnwrap(FileManager.default.enumerator(at: directory, includingPropertiesForKeys: nil)) where url.pathExtension == "jpg" {
            guard keptHash.map(url.lastPathComponent.hasPrefix) != true else { continue }
            try FileManager.default.removeItem(at: url)
        }
    }

    func testUnreadablePhotosAreSkipped() throws {
        try launch()
        try removeImages(except: "old.JPG")
        try openDialog()
        try start()
        XCTAssertEqual(shownName, "old.JPG")
        driver.key("\u{1b}", code: 53, window: slideshow)
        try driver.wait("the slideshow is not closed") { slideshow == nil }
        XCTAssertEqual(driver.errors, [])
    }

    func testNoReadablePhoto() throws {
        try launch()
        try removeImages()
        try openDialog()
        try driver.press("slideshow-start")
        try driver.wait("the error is not shown") { driver.errors.map(\.title) == ["スライドショーを表示できません"] }
        XCTAssertNil(slideshow)
    }

    func testCloseWhileFirstPhotoIsLoaded() throws {
        try launch()
        driver.fixture.volumes.suspend()
        defer { driver.fixture.volumes.resume() }
        try openDialog()
        try driver.press("slideshow-start")
        try driver.wait("the photo is not being loaded") { slideshow != nil && driver.fixture.volumes.isAccessWaiting }
        XCTAssertNil(shownName)
        driver.key("\u{1b}", code: 53, window: slideshow)
        try driver.wait("the slideshow is not closed") { slideshow == nil }
        driver.pump(0.2)
        XCTAssertEqual(driver.errors, [])
    }

    /// Pauses the slideshow after the time of the photo passed and before the next photo is loaded. Returns the name of the shown photo.
    private func pauseWhileNextPhotoIsLoaded() throws -> String {
        try launch(defaults: ["slideshowInterval": 2])
        try openDialog()
        try start()
        driver.fixture.volumes.suspend()
        try driver.wait("the next photo is not being loaded") { driver.fixture.volumes.isAccessWaiting }
        driver.pump(1)
        driver.key(" ", code: 49, window: slideshow)
        return try XCTUnwrap(shownName)
    }

    func testPauseWhileNextPhotoIsLoaded() throws {
        defer { driver.fixture.volumes.resume() }
        let name = try pauseWhileNextPhotoIsLoaded()
        driver.fixture.volumes.resume()
        driver.pump(0.5)
        XCTAssertEqual(shownName, name)
        driver.key(" ", code: 49, window: slideshow)
        try driver.wait("the slideshow is not resumed") { shownName != name }
    }

    func testPauseWhileRestIsUnreadable() throws {
        defer { driver.fixture.volumes.resume() }
        let name = try pauseWhileNextPhotoIsLoaded()
        try removeImages()
        driver.fixture.volumes.resume()
        driver.pump(0.5)
        XCTAssertEqual(shownName, name)
        driver.key(" ", code: 49, window: slideshow)
        try driver.wait("the slideshow is not finished") { slideshow == nil }
        XCTAssertEqual(driver.errors, [])
    }

    /// The next photo must not be shown for a moment before the transition.
    func testTransitionDoesNotFlicker() throws {
        let count = 12
        driver = try Driver(defaults: ["slideshowInterval": 1]) { fixture in
            for index in 0..<count {
                try fixture.write("trip/\(index).JPG") {
                    $0.seed = UInt8(index + 1)
                    $0.color = index % 2 == 0 ? [0.1, 0.1, 0.1] : [0.9, 0.9, 0.9]
                    $0.dateTime = String(format: "2026:01:01 06:%02d:00", index)
                }
            }
            try fixture.library.userStore.addFolder(FileLocation(volume: "disk", path: "trip"))
        }
        try driver.wait("the photos are not imported") { driver.model.progress == .idle && driver.model.ids.count == count }
        try openDialog()
        try start()
        let recorder = BrightnessRecorder(window: try XCTUnwrap(slideshow))
        try driver.wait("the slideshow is not finished") { slideshow == nil }
        // The dark photos and the bright photos are shown by turns.
        var changes: [Bool] = []
        for brightness in recorder.stop() where brightness < 0.2 || brightness > 0.8 {
            if changes.last != (brightness > 0.8) { changes.append(brightness > 0.8) }
        }
        XCTAssertGreaterThan(changes.count, count / 2)
        XCTAssertLessThanOrEqual(changes.count, count)
    }
}

/// Records the brightness of the center of the window as fast as possible in the background. The flicker lasts for only one frame.
private final class BrightnessRecorder: @unchecked Sendable {
    private typealias Capture = @convention(c) (CGRect, UInt32, UInt32, UInt32) -> Unmanaged<CGImage>?

    private let lock = NSLock()
    private let finished = DispatchSemaphore(value: 0)
    private var isStopped = false
    private var values: [Double] = []

    @MainActor
    init(window: NSWindow) {
        // The position is the one on the screen whose origin is the upper left.
        let height = NSScreen.screens.first?.frame.height ?? 0
        let rect = CGRect(x: window.frame.midX, y: height - window.frame.midY, width: 4, height: 4)
        let number = UInt32(window.windowNumber)
        Thread.detachNewThread { [self] in
            // The function is hidden in the SDK, but it doesn't need the permission for the own windows.
            let capture = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CGWindowListCreateImage").map { unsafeBitCast($0, to: Capture.self) }
            while !lock.withLock({ isStopped }) {
                autoreleasepool {
                    guard let image = capture?(rect, CGWindowListOption.optionIncludingWindow.rawValue, number, 1)?.takeRetainedValue(),
                        let brightness = NSBitmapImageRep(cgImage: image).colorAt(x: 0, y: 0)?.usingColorSpace(.deviceGray)?.whiteComponent
                    else { return }
                    lock.withLock { values.append(brightness) }
                }
            }
            finished.signal()
        }
    }

    func stop() -> [Double] {
        lock.withLock { isStopped = true }
        finished.wait()
        return values
    }
}
