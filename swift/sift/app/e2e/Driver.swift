import AppKit
import MapKit
import SiftApp
import SiftGooglePhotosTest
import SiftImage
import SiftImageTest
import SiftLibrary
import SiftLibraryTest
import SiftXMP
import XCTest

/// Launches the application in the process of the test and operates it like the user.
///
/// The elements are found by the client API of the accessibility for the own process, which doesn't need the permission.
/// The events of the mouse and the keyboard are sent to the window directly.
@MainActor
final class Driver {
    let fixture: LibraryFixture
    private(set) var delegate: AppDelegate
    let defaults: UserDefaults
    let googlePhotos = FakeGooglePhotos()

    var openedFiles: [(urls: [URL], application: URL?)] { recorder.openedFiles }
    var revealedFiles: [URL] { recorder.revealedFiles }
    var errors: [BrowserModel.ErrorMessage] { recorder.errors }

    private final class Recorder {
        var openedFiles: [(urls: [URL], application: URL?)] = []
        var revealedFiles: [URL] = []
        var errors: [BrowserModel.ErrorMessage] = []
    }

    private struct Timeout: Error {}

    /// The accessibility isn't available until the launch is finished.
    private static let application: NSApplication = {
        let application = NSApplication.shared
        application.setActivationPolicy(.accessory)
        application.finishLaunching()
        // The window can't stay the key window in the inactive application, but the activation takes the focus from the user.
        swap(NSApplication.self, #selector(getter: NSApplication.isActive), #selector(getter: NSApplication.isAlwaysActive))
        swap(NSApplication.self, #selector(getter: NSApplication.mainWindow), #selector(getter: NSApplication.visibleMainWindow))
        return application
    }()

    private let recorder = Recorder()
    private let windowLayoutName = "dev.f110.sift.e2e.\(UUID().uuidString)"
    private let configuration: AppConfiguration
    private var keyMonitor: Any?

    private static func swap(_ type: AnyClass, _ original: Selector, _ replacement: Selector) {
        method_exchangeImplementations(class_getInstanceMethod(type, original)!, class_getInstanceMethod(type, replacement)!)
    }

    /// The photos have to be written before the launch or in the directory of the fixture.
    init(defaults values: [String: Any] = [:], savesWindowLayout: Bool = false, prepare: (LibraryFixture) throws -> Void) throws {
        let fixture = try LibraryFixture()
        self.fixture = fixture
        // The suite in ~/Library/Preferences leaves the empty file even if the domain is removed.
        defaults = UserDefaults(suiteName: fixture.root.appendingPathComponent("defaults").path)!
        for (key, value) in values {
            defaults.set(value, forKey: key)
        }
        try prepare(fixture)
        // The application opens the library by itself.
        fixture.library.stop()

        let recorder = recorder
        var configuration = AppConfiguration()
        configuration.libraryDirectory = fixture.libraryDirectory
        configuration.placesPath = Bundle(for: Driver.self).path(forResource: "places", ofType: "sqlite")
        configuration.resolver = fixture.volumes
        configuration.defaults = defaults
        configuration.windowLayoutName = savesWindowLayout ? windowLayoutName : nil
        configuration.chooseFolders = { [fixture.disk] }
        configuration.chooseApplication = { URL(fileURLWithPath: "/Applications/Editor.app") }
        configuration.openFiles = { recorder.openedFiles.append(($0, $1)) }
        configuration.revealInFinder = { recorder.revealedFiles += $0 }
        configuration.showError = { message, _ in recorder.errors.append(message) }
        configuration.transport = googlePhotos
        configuration.tokenStore = MemoryTokenStore()
        configuration.authenticate = { [googlePhotos] in try googlePhotos.authenticate($0, scheme: $1) }
        self.configuration = configuration
        _ = Self.application
        // The menu takes the focus of the keyboard while it is open even if the application isn't active, so that the keys which the user typed for the other
        // application come to the queue. key() isn't affected because it sends the event to the window directly.
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp]) { _ in nil }
        delegate = AppDelegate(configuration: configuration)
        launch()
    }

    private func launch() {
        // The delegate isn't set to NSApplication because it calls the delegate again for the first window.
        delegate.applicationDidFinishLaunching(Notification(name: NSApplication.didFinishLaunchingNotification))
    }

    private func terminate() {
        for window in NSApp.windows where window.isVisible {
            window.orderOut(nil)
        }
        delegate.applicationWillTerminate(Notification(name: NSApplication.willTerminateNotification))
        // The process doesn't exit, so that the work has to finish before the files are removed.
        model.library.stop()
    }

    func relaunch() {
        terminate()
        delegate = AppDelegate(configuration: configuration)
        launch()
    }

    func quit() {
        terminate()
        keyMonitor.map(NSEvent.removeMonitor)
        // The standard defaults are shared with the tests which run in parallel.
        for key in UserDefaults.standard.dictionaryRepresentation().keys where key.contains(windowLayoutName) {
            UserDefaults.standard.removeObject(forKey: key)
        }
        fixture.close()
    }

    var window: NSWindow { delegate.windowController!.window! }

    var model: BrowserModel { delegate.windowController!.model }

    // MARK: Wait

    /// Processes the events until the condition is satisfied.
    func wait(_ message: String, timeout: TimeInterval = 15, file: StaticString = #filePath, line: UInt = #line, until condition: () -> Bool) throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            guard Date() < deadline else {
                attachScreenshot(message)
                XCTFail("timeout: \(message), errors: \(errors), first responder: \(String(describing: window.firstResponder))", file: file, line: line)
                throw Timeout()
            }
            pump(0.005)
        }
    }

    /// Processes the events for the duration. The updates of the views which are already in the main queue are finished even if an event takes longer.
    func pump(_ duration: TimeInterval) {
        let deadline = Date().addingTimeInterval(duration)
        var isUpdated = false
        DispatchQueue.main.async { isUpdated = true }
        repeat {
            autoreleasepool {
                if let event = NSApp.nextEvent(matching: .any, until: Date().addingTimeInterval(0.005), inMode: .default, dequeue: true) {
                    NSApp.sendEvent(event)
                }
            }
        } while !isUpdated || Date() < deadline
    }

    // MARK: Elements

    func element(_ identifier: String) -> Element? {
        Element.application.first { $0.identifier == identifier }
    }

    func find(_ identifier: String, file: StaticString = #filePath, line: UInt = #line) throws -> Element {
        var result: Element?
        try wait("\(identifier) is not found", timeout: 8, file: file, line: line) {
            result = element(identifier)
            return result != nil
        }
        return try XCTUnwrap(result, identifier, file: file, line: line)
    }

    /// Presses the element by the action of the accessibility.
    func press(_ identifier: String, file: StaticString = #filePath, line: UInt = #line) throws {
        let element = try find(identifier, file: file, line: line)
        XCTAssertTrue(element.press(), "\(identifier) can't be pressed", file: file, line: line)
        pump(0.05)
    }

    /// Replaces the text of the field and presses the return key.
    func input(_ text: String, to identifier: String, submits: Bool = true, file: StaticString = #filePath, line: UInt = #line) throws {
        var element = try find(identifier, file: file, line: line)
        var window = self.window
        var editor: NSTextView!
        try wait("\(identifier) isn't editable", file: file, line: line) {
            // The element may be moved or replaced by the update of the view.
            guard let current = self.element(identifier), let owner = NSApp.windows.first(where: { $0.isVisible && current.isIn($0) }) else { return false }
            (element, window) = (current, owner)
            scrollToVisible(element, in: window)
            let frame = window.convertFromScreen(element.frame)
            // The click is ignored while the text input is being initialized.
            click(NSPoint(x: frame.midX, y: frame.midY), window: window)
            pump(0.1)
            editor = window.firstResponder as? NSTextView
            return editor != nil
        }
        editor.selectAll(nil)
        editor.insertText(text, replacementRange: editor.selectedRange())
        try wait("the text of \(identifier) isn't \(text)", timeout: 3, file: file, line: line) { (element.value ?? "") == text }
        if submits {
            key("\r", code: 36, window: window)
        }
        pump(0.05)
    }

    func scrollToVisible(_ element: Element, in window: NSWindow) {
        let frame = window.convertFromScreen(element.frame)
        for scrollView: NSScrollView in Self.subviews(of: window.contentView!) {
            let visible = scrollView.convert(scrollView.bounds, to: nil)
            guard let document = scrollView.documentView, visible.minX <= frame.minX, frame.maxX <= visible.maxX, !visible.contains(frame) else { continue }
            document.scrollToVisible(document.convert(frame, from: nil))
            pump(0.1)
        }
    }

    /// Selects the item of the pop up button.
    func choose(_ title: String, from identifier: String, file: StaticString = #filePath, line: UInt = #line) throws {
        var element = try find(identifier, file: file, line: line)
        // The menu blocks the thread until it is closed.
        var isChosen = false
        let timer = Timer(timeInterval: 0.05, repeats: true) { _ in
            MainActor.assumeIsolated {
                guard !isChosen, let item = element.first(where: { $0.role == "AXMenuItem" && $0.title == title }) else { return }
                isChosen = item.press()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        try wait("\(title) of \(identifier) is not chosen", timeout: 5, file: file, line: line) {
            // The element may be replaced by the update of the view, and the menu may be closed by the other application before the item is pressed.
            if !isChosen, let current = self.element(identifier) {
                element = current
                _ = element.press()
            }
            return isChosen
        }
        timer.invalidate()
        pump(0.1)
    }

    /// Opens the context menu of the element by the right click and selects the item.
    func chooseFromContextMenu(_ title: String, of identifier: String, file: StaticString = #filePath, line: UInt = #line) throws {
        try chooseFromContextMenu(title, name: identifier, file: file, line: line) { self.element(identifier) }
    }

    private func chooseFromContextMenu(_ title: String, name: String, file: StaticString, line: UInt, find: @escaping () -> Element?) throws {
        var titles: [String] = []
        // The menu blocks the thread until it is closed, and it isn't the element of the accessibility.
        let observer = NotificationCenter.default.addObserver(forName: NSMenu.didBeginTrackingNotification, object: nil, queue: nil) { notification in
            nonisolated(unsafe) let menu = notification.object as! NSMenu
            RunLoop.main.perform(inModes: [.common]) {
                MainActor.assumeIsolated {
                    titles = menu.items.map(\.title)
                    menu.cancelTrackingWithoutAnimation()
                    if let index = titles.firstIndex(of: title) { menu.performActionForItem(at: index) }
                }
            }
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        try wait("the context menu of \(name) is not opened", timeout: 5, file: file, line: line) {
            guard titles.isEmpty, let element = find() else { return !titles.isEmpty }
            scrollToVisible(element, in: window)
            let frame = window.convertFromScreen(element.frame)
            window.sendEvent(mouse(.rightMouseDown, NSPoint(x: frame.midX, y: frame.midY), count: 1))
            pump(0.1)
            return !titles.isEmpty
        }
        XCTAssertTrue(titles.contains(title), "\(title) is not in \(titles)", file: file, line: line)
    }

    /// Presses the button of the alert and waits until it is closed. Returns the texts of the alert.
    func answerAlert(_ button: String, file: StaticString = #filePath, line: UInt = #line) throws -> String {
        var texts: [String] = []
        try wait("the alert is not closed by \(button)", timeout: 8, file: file, line: line) {
            guard let sheet = Element.application.first(where: { $0.role == "AXSheet" }) else { return !texts.isEmpty }
            guard let element = sheet.first(where: { $0.role == "AXButton" && $0.label == button }) else { return false }
            texts = sheet.children.filter { $0.role == "AXStaticText" }.compactMap(\.value)
            // The result isn't reliable because the element disappears with the alert.
            _ = element.press()
            return false
        }
        return texts.joined(separator: "\n")
    }

    /// Opens the menu of the button and closes it without choosing the item.
    func menuTitles(of identifier: String, file: StaticString = #filePath, line: UInt = #line) throws -> [String] {
        var element = try find(identifier, file: file, line: line)
        var titles: [String] = []
        // The menu blocks the thread until it is closed.
        let timer = Timer(timeInterval: 0.05, repeats: true) { _ in
            MainActor.assumeIsolated {
                guard titles.isEmpty else { return }
                _ = element.first { item in
                    if item.role == "AXMenuItem", let title = item.title { titles.append(title) }
                    return false
                }
                if !titles.isEmpty { _ = element.first { $0.role == "AXMenu" }?.cancel() }
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        try wait("the menu of \(identifier) is not opened", timeout: 5, file: file, line: line) {
            if titles.isEmpty, let current = self.element(identifier) {
                element = current
                _ = element.press()
            }
            return !titles.isEmpty
        }
        timer.invalidate()
        pump(0.1)
        return titles
    }

    // MARK: Keywords

    /// The titles of the tokens.
    var keywords: [String] { element("keywords")?.children.compactMap(\.value) ?? [] }

    /// Moves the insertion point to the end of the tokens and types the text.
    func typeKeyword(_ text: String, file: StaticString = #filePath, line: UInt = #line) throws {
        var editor: NSTextView?
        try wait("the keywords aren't editable", file: file, line: line) {
            guard let element = element("keywords") else { return false }
            scrollToVisible(element, in: window)
            let frame = window.convertFromScreen(element.frame)
            click(NSPoint(x: frame.maxX - 4, y: frame.midY))
            pump(0.1)
            editor = window.firstResponder as? NSTextView
            return editor?.isFieldEditor == true
        }
        let end = try XCTUnwrap(editor, file: file, line: line)
        end.setSelectedRange(NSRange(location: (end.string as NSString).length, length: 0))
        end.insertText(text, replacementRange: end.selectedRange())
        pump(0.05)
    }

    func addKeyword(_ text: String, file: StaticString = #filePath, line: UInt = #line) throws {
        try typeKeyword(text, file: file, line: line)
        key("\r", code: 36)
    }

    /// Types the text, double-clicks the first item of the completions and presses the return key, which makes the chosen text the token.
    func completeKeyword(_ text: String, file: StaticString = #filePath, line: UInt = #line) throws {
        // The list blocks the thread until it is closed.
        var isShown = false
        let timer = Timer(timeInterval: 0.3, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, let list = NSApp.windows.first(where: { $0.isVisible && $0.className == "NSTextViewCompletionWindow" }) else { return }
                if !isShown { self.attachScreenshot("completion-\(text)", window: list) }
                isShown = true
                let point = NSPoint(x: list.frame.width / 2, y: list.frame.height - 12)
                for count in 1...2 {
                    for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                        NSApp.postEvent(self.mouse(type, point, count: count, window: list), atStart: false)
                    }
                }
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        defer { timer.invalidate() }
        try typeKeyword(text, file: file, line: line)
        try wait("the completions of \(text) are not shown", timeout: 5, file: file, line: line) { isShown }
        key("\r", code: 36)
    }

    func chooseFromContextMenu(_ title: String, ofKeyword keyword: String, file: StaticString = #filePath, line: UInt = #line) throws {
        try chooseFromContextMenu(title, name: keyword, file: file, line: line) { self.element("keywords")?.children.first { $0.value == keyword } }
    }

    // MARK: Events

    func key(_ characters: String, code: UInt16 = 0, modifiers: NSEvent.ModifierFlags = [], window: NSWindow? = nil, wait: TimeInterval = 0.05) {
        let window = window ?? self.window
        if modifiers.contains(.command), let item = item(for: characters, modifiers: modifiers, in: NSApp.mainMenu!) {
            _ = perform(item)
            pump(0.05)
            return
        }
        for type in [NSEvent.EventType.keyDown, .keyUp] {
            let event = NSEvent.keyEvent(
                with: type, location: .zero, modifierFlags: modifiers, timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code)!
            window.sendEvent(event)
        }
        pump(wait)
    }

    func arrow(_ key: Int, code: UInt16, modifiers: NSEvent.ModifierFlags = [], wait: TimeInterval = 0.05) {
        self.key(String(UnicodeScalar(key)!), code: code, modifiers: modifiers.union([.numericPad, .function]), wait: wait)
    }

    func click(_ point: NSPoint, count: Int = 1, modifiers: NSEvent.ModifierFlags = [], window: NSWindow? = nil) {
        let window = window ?? self.window
        for number in 1...count {
            // The view tracks the mouse until the button is released.
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                NSApp.postEvent(mouse(type, point, count: number, modifiers: modifiers, window: window), atStart: false)
            }
            // The press is sent through the queue too. AppKit finds the pressed button there, and would cancel the click by the timer which
            // was started by the previous release.
            while let event = NSApp.nextEvent(matching: [.leftMouseDown, .leftMouseUp], until: nil, inMode: .default, dequeue: true) {
                // The first click is ignored unless the window is the key window. The window may resign it while the event is taken from the queue.
                if event.type == .leftMouseDown, !window.isKeyWindow {
                    window.makeKey()
                }
                NSApp.sendEvent(event)
            }
        }
        pump(0.05)
    }

    /// Clicks the day of the month which is shown by the calendar until the condition is satisfied. The days are not the elements of the accessibility.
    func clickCalendar(
        day: Int, modifiers: NSEvent.ModifierFlags = [], file: StaticString = #filePath, line: UInt = #line, until condition: () -> Bool
    ) throws {
        try wait("the day \(day) isn't selected", timeout: 8, file: file, line: line) {
            let pickers: [NSDatePicker] = NSApp.windows.filter(\.isVisible).compactMap(\.contentView).flatMap { Self.subviews(of: $0) }
            guard let picker = pickers.first, let window = picker.window, let calendar = picker.calendar else { return false }
            let first = calendar.date(from: calendar.dateComponents([.year, .month], from: picker.dateValue))!
            let cell = (calendar.component(.weekday, from: first) - calendar.firstWeekday + 7) % 7 + day - 1
            let column = (picker.bounds.width - 6) / 7
            let point = NSPoint(x: 2 + (CGFloat(cell % 7) + 0.5) * column, y: 38 + (CGFloat(cell / 7) + 0.5) * 18)
            click(picker.convert(picker.isFlipped ? point : NSPoint(x: point.x, y: picker.bounds.height - point.y), to: nil), modifiers: modifiers, window: window)
            pump(0.2)
            guard condition() else { return false }
            attachScreenshot("calendar-\(day)", window: window)
            return true
        }
    }

    func drag(from start: NSPoint, to end: NSPoint) {
        window.sendEvent(mouse(.leftMouseDown, start, count: 1))
        for step in 1...5 {
            let ratio = Double(step) / 5
            window.sendEvent(mouse(.leftMouseDragged, NSPoint(x: start.x + (end.x - start.x) * ratio, y: start.y + (end.y - start.y) * ratio), count: 1))
        }
        window.sendEvent(mouse(.leftMouseUp, end, count: 1))
        pump(0.05)
    }

    /// Presses the button of the mouse other than the left one and the right one. The first of them is 2.
    func pressMouseButton(_ number: Int64, at point: NSPoint) throws {
        // The position of the event without the window is the one on the screen whose origin is the upper left.
        let position = CGPoint(x: point.x, y: try XCTUnwrap(NSScreen.screens.first).frame.height - point.y)
        for type in [CGEventType.otherMouseDown, .otherMouseUp] {
            let event = try XCTUnwrap(CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: position, mouseButton: .center))
            event.setIntegerValueField(.mouseEventButtonNumber, value: number)
            window.sendEvent(try XCTUnwrap(NSEvent(cgEvent: event)))
        }
        pump(0.05)
    }

    /// Scrolls by the points like the trackpad. The content moves down when the delta is positive.
    func scroll(deltaY: Int32, at point: NSPoint, modifiers: NSEvent.ModifierFlags = []) throws {
        let event = try XCTUnwrap(CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: deltaY, wheel2: 0, wheel3: 0))
        // The position of the event without the window is the one on the screen whose origin is the upper left.
        event.location = CGPoint(x: point.x, y: try XCTUnwrap(NSScreen.screens.first).frame.height - point.y)
        event.flags = CGEventFlags(rawValue: UInt64(modifiers.rawValue))
        window.sendEvent(try XCTUnwrap(NSEvent(cgEvent: event)))
        pump(0.05)
    }

    /// The event of the gesture can't be created by the public API.
    private final class MagnifyEvent: NSEvent {
        private var amount = 0.0
        private var point = NSPoint.zero

        convenience init(magnification: Double, at point: NSPoint) {
            self.init()
            (amount, self.point) = (magnification, point)
        }

        override var type: NSEvent.EventType { .magnify }
        override var magnification: CGFloat { amount }
        override var locationInWindow: NSPoint { point }
    }

    /// Pinches out when the magnification is positive.
    func magnify(by magnification: Double, at point: NSPoint, file: StaticString = #filePath, line: UInt = #line) throws {
        let view = try XCTUnwrap(window.contentView?.superview?.hitTest(point), file: file, line: line)
        view.magnify(with: MagnifyEvent(magnification: magnification, at: point))
        pump(0.05)
    }

    private func mouse(_ type: NSEvent.EventType, _ point: NSPoint, count: Int, modifiers: NSEvent.ModifierFlags = [], window: NSWindow? = nil) -> NSEvent {
        NSEvent.mouseEvent(
            with: type, location: point, modifierFlags: modifiers, timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: (window ?? self.window).windowNumber,
            context: nil, eventNumber: 0, clickCount: count, pressure: 1)!
    }

    /// Selects the item of the main menu.
    func menu(_ path: String..., file: StaticString = #filePath, line: UInt = #line) throws {
        let item = try menuItem(path, file: file, line: line)
        XCTAssertTrue(perform(item), "\(item.title) is disabled", file: file, line: line)
        pump(0.05)
    }

    /// The titles of the checked items in the submenu of the main menu.
    func checkedTitles(_ path: String..., file: StaticString = #filePath, line: UInt = #line) throws -> [String] {
        let submenu = try XCTUnwrap(try menuItem(path, file: file, line: line).submenu, file: file, line: line)
        return submenu.items.filter { validate($0) && $0.state == .on }.map(\.title)
    }

    func isEnabled(_ path: String..., file: StaticString = #filePath, line: UInt = #line) throws -> Bool {
        validate(try menuItem(path, file: file, line: line))
    }

    private func menuItem(_ path: [String], file: StaticString, line: UInt) throws -> NSMenuItem {
        var menu = try XCTUnwrap(NSApp.mainMenu, file: file, line: line)
        for title in path.dropLast() {
            menu = try XCTUnwrap(menu.items.first { $0.submenu?.title == title }?.submenu, title, file: file, line: line)
        }
        return try XCTUnwrap(menu.items.first { $0.title == path.last }, path.joined(separator: "/"), file: file, line: line)
    }

    private func perform(_ item: NSMenuItem) -> Bool {
        guard validate(item), let target = target(of: item) else { return false }
        return NSApp.sendAction(item.action!, to: target, from: item)
    }

    /// Updates the state of the item and returns whether it is enabled.
    private func validate(_ item: NSMenuItem) -> Bool {
        guard let target = target(of: item) else { return false }
        return (target as? NSMenuItemValidation)?.validateMenuItem(item) ?? true
    }

    /// Finds the target from the responders of the window. NSApplication finds them only when the window is the key window.
    private func target(of item: NSMenuItem) -> NSObject? {
        var responders: [NSResponder] = []
        var next = window.firstResponder
        while let responder = next {
            responders.append(responder)
            next = responder.nextResponder
        }
        let targets: [NSObject] = responders + [NSApp, delegate]
        return targets.first { $0.responds(to: item.action) }
    }

    private func item(for characters: String, modifiers: NSEvent.ModifierFlags, in menu: NSMenu) -> NSMenuItem? {
        for item in menu.items {
            if item.action != nil, item.keyEquivalent == characters, item.keyEquivalentModifierMask == modifiers { return item }
            if let submenu = item.submenu, let item = self.item(for: characters, modifiers: modifiers, in: submenu) { return item }
        }
        return nil
    }

    // MARK: Grid

    var grid: NSCollectionView {
        get throws { try XCTUnwrap(Self.subviews(of: window.contentView!).first) }
    }

    var map: MKMapView {
        get throws { try XCTUnwrap(Self.subviews(of: window.contentView!).first { $0.accessibilityIdentifier() == "map" }) }
    }

    /// The names of the photos on the screen in the order of the position.
    var visibleNames: [String] {
        guard let grid = try? grid else { return [] }
        return grid.indexPathsForVisibleItems().sorted().compactMap { indexPath in
            guard let identifier = grid.item(at: indexPath)?.view.accessibilityIdentifier(), identifier.hasPrefix("photo-") else { return nil }
            return String(identifier.dropFirst("photo-".count))
        }
    }

    func waitForNames(_ names: [String], file: StaticString = #filePath, line: UInt = #line) throws {
        try wait("the photos are not \(names)", timeout: 15, file: file, line: line) { visibleNames == names }
    }

    /// The center of the photo in the window.
    func position(of name: String, file: StaticString = #filePath, line: UInt = #line) throws -> NSPoint {
        let grid = try grid
        let view = try XCTUnwrap(
            grid.visibleItems().first { $0.view.accessibilityIdentifier() == "photo-\(name)" }?.view, "\(name) is not visible", file: file, line: line)
        return view.convert(NSPoint(x: view.bounds.midX, y: view.bounds.midY), to: nil)
    }

    static func subviews<T: NSView>(of view: NSView) -> [T] {
        [view as? T].compactMap { $0 } + view.subviews.flatMap { subviews(of: $0) }
    }

    // MARK: Screenshot

    /// Saves the image of the window in the directory of the outputs of Bazel.
    func attachScreenshot(_ name: String, window: NSWindow? = nil) {
        guard let directory = ProcessInfo.processInfo.environment["TEST_UNDECLARED_OUTPUTS_DIR"], let bitmap = capture(window ?? self.window) else { return }
        let fileName = name.replacingOccurrences(of: "/", with: "_").prefix(80) + ".png"
        try? bitmap.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: directory).appendingPathComponent(String(fileName)))
    }

    /// Whether something is drawn on the background in the rectangle of the screen.
    func isDrawn(in rect: NSRect, file: StaticString = #filePath, line: UInt = #line) throws -> Bool {
        let bitmap = try XCTUnwrap(capture(window), file: file, line: line)
        let scale = Double(bitmap.pixelsWide) / window.frame.width
        var brightness: [CGFloat] = []
        for y in Int((window.frame.maxY - rect.maxY) * scale)..<Int((window.frame.maxY - rect.minY) * scale) {
            for x in Int((rect.minX - window.frame.minX) * scale)..<Int((rect.maxX - window.frame.minX) * scale) {
                brightness.append(try XCTUnwrap(bitmap.colorAt(x: x, y: y)?.usingColorSpace(.deviceGray)?.whiteComponent, file: file, line: line))
            }
        }
        return try XCTUnwrap(brightness.max(), file: file, line: line) - XCTUnwrap(brightness.min(), file: file, line: line) > 0.2
    }

    /// The image contains the content of the other processes such as the map unlike cacheDisplay. The function is hidden in the SDK, but it doesn't need
    /// the permission for the own windows.
    private func capture(_ window: NSWindow) -> NSBitmapImageRep? {
        typealias Capture = @convention(c) (CGRect, UInt32, UInt32, UInt32) -> Unmanaged<CGImage>?
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CGWindowListCreateImage"),
            let image = unsafeBitCast(symbol, to: Capture.self)(.null, CGWindowListOption.optionIncludingWindow.rawValue, UInt32(window.windowNumber), 1)
        else { return nil }
        return NSBitmapImageRep(cgImage: image.takeRetainedValue())
    }
}

extension NSApplication {
    @objc fileprivate var isAlwaysActive: Bool { true }

    /// Quick Look finds the photos from the main window.
    @objc fileprivate var visibleMainWindow: NSWindow? { windows.first { $0.isVisible && $0.canBecomeMain } }
}

/// The element of the accessibility.
@MainActor
struct Element {
    private let reference: AXUIElement

    static var application: Element { Element(reference: AXUIElementCreateApplication(getpid())) }

    var identifier: String? { attribute(kAXIdentifierAttribute) as? String }
    var role: String? { attribute(kAXRoleAttribute) as? String }
    var title: String? { attribute(kAXTitleAttribute) as? String }
    var label: String? { attribute(kAXDescriptionAttribute) as? String }
    var toolTip: String? { attribute(kAXHelpAttribute) as? String }
    /// The text or the state of the element.
    var value: String? { attribute(kAXValueAttribute).map { "\($0)" } }
    var isOn: Bool { value == "1" }
    var isMixed: Bool { value == "2" }
    var isEnabled: Bool { attribute(kAXEnabledAttribute) as? Bool == true }

    /// The frame in the coordinates of AppKit.
    var frame: NSRect {
        var origin = CGPoint.zero
        var size = CGSize.zero
        guard let position = attribute(kAXPositionAttribute), let dimension = attribute(kAXSizeAttribute) else { return .zero }
        AXValueGetValue(position as! AXValue, .cgPoint, &origin)
        AXValueGetValue(dimension as! AXValue, .cgSize, &size)
        let height = NSScreen.screens.first?.frame.height ?? 0
        return NSRect(x: origin.x, y: height - origin.y - size.height, width: size.width, height: size.height)
    }

    var children: [Element] {
        (attribute(kAXChildrenAttribute) as? [AXUIElement] ?? []).map(Element.init)
    }

    func first(where predicate: (Element) -> Bool) -> Element? {
        if predicate(self) { return self }
        // The menu bar has a lot of the elements which are not the target.
        guard role != "AXMenuBar" else { return nil }
        for child in children {
            if let element = child.first(where: predicate) { return element }
        }
        return nil
    }

    func press() -> Bool {
        AXUIElementPerformAction(reference, kAXPressAction as CFString) == .success
    }

    func cancel() -> Bool {
        AXUIElementPerformAction(reference, kAXCancelAction as CFString) == .success
    }

    func isIn(_ window: NSWindow) -> Bool {
        guard let parent = attribute(kAXTopLevelUIElementAttribute) else { return false }
        return Element(reference: parent as! AXUIElement).frame == window.frame
    }

    private func attribute(_ name: String) -> CFTypeRef? {
        var value: CFTypeRef?
        return AXUIElementCopyAttributeValue(reference, name as CFString, &value) == .success ? value : nil
    }
}

/// The base class of the scenarios.
@MainActor
class ScenarioTestCase: XCTestCase {
    var driver: Driver!

    override func tearDown() async throws {
        driver?.quit()
        driver = nil
    }

    /// Launches the application with 4 photos whose folders are already registered.
    func launch(defaults: [String: Any] = [:]) throws {
        driver = try Driver(defaults: defaults) { fixture in
            try fixture.write("trip/wide.NEF") {
                $0.focalLength = 24
                $0.zLensID = 13
                $0.dateTime = "2026:01:01 06:30:00"
                $0.coordinate = Coordinate(latitude: 35.0, longitude: 135.77)
                $0.gpsDate = "2025:12:31"
                $0.gpsTime = "21:30:10"
                $0.direction = 90
                $0.color = [0.9, 0.5, 0.2]
            }
            try fixture.write("trip/wide.JPG")
            try fixture.write("trip/tele.NEF") {
                $0.seed = 2
                $0.focalLength = 600
                $0.zLensID = 37
                $0.shutterSpeed = 1.0 / 30
                $0.dateTime = "2026:06:01 18:30:00"
                $0.coordinate = Coordinate(latitude: 43.06, longitude: 141.35)
                $0.color = [0.1, 0.6, 0.3]
            }
            try fixture.write("home/night.JPG") {
                $0.color = [0.05, 0.05, 0.2]
                $0.iso = 12800
                $0.model = "NIKON Z 8"
                $0.dateTime = "2025:06:01 23:30:00"
            }
            try fixture.write("home/old.JPG") {
                $0.color = [0.8, 0.8, 0.1]
                $0.dateTime = "2024:06:01 01:00:00"
            }
            try fixture.library.userStore.addFolder(FileLocation(volume: "disk", path: "trip"))
            try fixture.library.userStore.addFolder(FileLocation(volume: "disk", path: "home"))
        }
        try driver.waitForNames(["tele.NEF", "wide.NEF", "night.JPG", "old.JPG"])
        try driver.wait("the background work doesn't finish") { driver.model.progress == .idle && driver.model.ids.count == 4 }
    }

    func sidecar(_ path: String) throws -> SidecarValues {
        try Sidecar(data: Data(contentsOf: driver.fixture.disk.appendingPathComponent(path + ".xmp"))).values
    }

    func select(_ name: String) throws {
        driver.click(try driver.position(of: name))
        try driver.wait("\(name) is not selected") { driver.model.selectedPhotos.map(\.name) == [name] }
    }
}
