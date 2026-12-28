import AppKit
import Quartz
import SiftLibrary
import SiftLibraryTest
import XCTest

/// Adds the folders and browses the photos.
@MainActor
final class GridTest: ScenarioTestCase {
    // MARK: Folder

    func testAddFolder() throws {
        driver = try Driver { try $0.write("a.NEF") }
        try driver.wait("the window is not shown") { driver.window.isVisible }
        XCTAssertEqual(driver.visibleNames, [])

        try driver.menu("Sift", "設定…")
        try driver.press("add-folder")
        try driver.waitForNames(["a.NEF"])
        XCTAssertNotNil(try driver.find("folder-disk"))

        try driver.press("remove-folder-disk")
        let text = try driver.answerAlert("キャンセル")
        XCTAssertTrue(text.contains("「disk」"), text)
        XCTAssertTrue(text.contains("元のファイルは削除されません"), text)
        XCTAssertNotNil(driver.element("remove-folder-disk"))
        XCTAssertEqual(driver.visibleNames, ["a.NEF"])

        try driver.press("remove-folder-disk")
        _ = try driver.answerAlert("削除")
        try driver.waitForNames([])
        XCTAssertNil(driver.element("remove-folder-disk"))
    }

    func testAddFolderFromEmptyGrid() throws {
        driver = try Driver { try $0.write("a.NEF") }
        try driver.wait("the reason is not shown") { driver.element("empty-title")?.value == "フォルダが登録されていません" }
        driver.pump(0.3)
        driver.attachScreenshot("no-folder")
        let button = driver.window.convertFromScreen(try driver.find("empty-add-folder").frame)
        driver.click(NSPoint(x: button.midX, y: button.midY))
        try driver.waitForNames(["a.NEF"])
        try driver.wait("the reason remains") { driver.element("empty-title") == nil && driver.element("empty-add-folder") == nil }
        try select("a.NEF")

        driver.model.removeFolder(try XCTUnwrap(driver.model.folders.first))
        try driver.wait("the reason is not shown again") { driver.element("empty-title")?.value == "フォルダが登録されていません" }
    }

    /// The registered folders are loaded after the window is shown.
    func testFolderIsNotMissingBeforeLoaded() throws {
        driver = try Driver { fixture in
            try fixture.write("a.NEF")
            try fixture.library.userStore.addFolder(FileLocation(volume: "disk", path: ""))
        }
        XCTAssertTrue(driver.model.folders.isEmpty)
        XCTAssertNil(driver.model.emptyReason)
        try driver.waitForNames(["a.NEF"])
    }

    func testNewPhotoAppears() throws {
        try launch()
        try driver.fixture.write("home/new.JPG") { $0.dateTime = "2026:12:01 00:00:00" }
        try driver.waitForNames(["new.JPG", "tele.NEF", "wide.NEF", "night.JPG", "old.JPG"])
    }

    func testProgressIsShown() throws {
        let count = 300
        driver = try Driver { fixture in
            for index in 0..<count {
                try fixture.write("\(index).JPG") { $0.seed = UInt8(truncatingIfNeeded: index) }
            }
            try fixture.library.userStore.addFolder(FileLocation(volume: "disk", path: ""))
        }
        try driver.wait("the progress is not shown") {
            driver.element("progress")?.value?.wholeMatch(of: /.+ \d+\/300枚完了/) != nil && driver.element("progress-bar") != nil
        }
        let width = try XCTUnwrap(driver.element("progress-bar")).frame.width
        XCTAssertGreaterThan(width, try driver.grid.visibleRect.width * 0.95)
        driver.attachScreenshot("progress")
        try driver.wait("the progress remains", timeout: 30) { driver.model.progress == .idle && driver.element("progress") == nil }
        XCTAssertNil(driver.element("progress-bar"))
        try driver.wait("the number of the photos is not shown") { driver.element("count")?.value == "300枚" }
    }

    // MARK: Grid

    func testThumbnailsAreShown() throws {
        try launch()
        try driver.wait("the thumbnails are not loaded") {
            (try? driver.grid.visibleItems().allSatisfy { $0.view.accessibilityValue() as? String == "loaded" }) == true
        }
        driver.attachScreenshot("grid")
        XCTAssertEqual(try driver.find("count").value, "4枚")
    }

    func testValueOfOrderIsShown() throws {
        try launch()
        func wait(for text: String) throws {
            try driver.wait("\(text) is not shown") { label(of: "wide.NEF") == text }
        }
        try wait(for: "wide.NEF 2026/01/01 06:30:00")
        try select("wide.NEF")
        try driver.press("rating-5")
        try wait(for: "wide.NEF 2026/01/01 06:30:00 ★★★★★")
        driver.pump(0.3)
        driver.attachScreenshot("order-capturedAt")
        driver.model.thumbnailWidth = 100
        driver.pump(0.5)
        driver.attachScreenshot("order-narrow")
        for (key, value) in [
            ("焦点距離", "24 mm "), ("絞り", "f/2.8 "), ("シャッター速度", "1/250 "), ("ISO", "ISO 400 "), ("ボディ", "NIKON Z 9 "),
            ("レンズ", "Nikkor Z 24-70mm f/2.8 S "), ("ファイル名", ""), ("レーティング", ""),
        ] {
            try driver.choose(key, from: "order")
            try wait(for: "wide.NEF \(value)★★★★★")
        }
        // The lens is not recorded in the photo.
        try driver.choose("レンズ", from: "order")
        try driver.wait("the value of the other photo is shown") { label(of: "old.JPG") == "old.JPG" }
        try driver.choose("太陽の高度", from: "order")
        try driver.wait("the altitude is not shown") { label(of: "wide.NEF")?.wholeMatch(of: /wide\.NEF -?\d+\.\d° ★★★★★/) != nil }
    }

    /// Launches the application with 60 photos whose names are the positions in the grid. ISO of the photos in the set is 6400.
    private func launchManyPhotos(highISO: Set<Int> = []) throws {
        driver = try Driver { fixture in
            for index in 0..<60 {
                try fixture.write(String(format: "%02d.JPG", index)) {
                    ($0.width, $0.height, $0.seed) = (60, 40, UInt8(index))
                    $0.dateTime = String(format: "2026:01:01 00:%02d:00", 59 - index)
                    $0.iso = highISO.contains(index) ? 6400 : 100
                }
            }
            try fixture.library.userStore.addFolder(FileLocation(volume: "disk", path: ""))
        }
        try driver.wait("the photos are not imported") { driver.model.progress == .idle && driver.model.ids.count == 60 && !driver.visibleNames.isEmpty }
    }

    private func label(of name: String) -> String? {
        try? driver.grid.visibleItems().first { $0.view.accessibilityIdentifier() == "photo-\(name)" }?.view.accessibilityLabel()
    }

    private var selectedNames: [String] {
        let photos = try? driver.model.library.catalog.photos(driver.model.ids.filter(driver.model.selection.contains))
        return photos?.map(\.name) ?? []
    }

    /// The expected values are the selection of NSTableView by the same operations.
    func testSelectionByClicksWithModifiers() throws {
        try launchManyPhotos()
        let cases: [(steps: String, expected: [Int])] = [
            ("5 ⇧8", [5, 6, 7, 8]),
            ("5 ⇧8 ⇧6", [5, 6]),
            ("5 ⇧8 ⇧2", [2, 3, 4, 5]),
            ("⇧4", [0, 1, 2, 3, 4]),
            ("2 ⌘6", [2, 6]),
            ("2 ⌘6 ⌘6", [2]),
            ("2 ⌘6 ⇧8", [2, 6, 7, 8]),
            ("2 ⌘6 ⇧8 ⇧7", [2, 6, 7]),
            ("2 ⌘6 ⇧4", [2, 4, 5, 6]),
            ("2 ⌘6 ⌘6 ⇧8", [2, 3, 4, 5, 6, 7, 8]),
            ("2 ⌘6 ⌘⇧9", [2, 6, 9]),
            ("2 ⇧6 ⌘4", [2, 3, 5, 6]),
            ("2 ⇧6 ⌘4 ⇧8", [2, 3, 5, 6, 7, 8]),
            ("2 ⇧6 ⌘4 ⇧1", [1, 2, 3, 4, 5]),
            ("2 ⇧6 ⌘4 ⇧3", [3, 4, 5]),
            ("2 ⇧6 ⌘6 ⇧8", [5, 6, 7, 8]),
            ("2 ⌘6 ⌘9 ⌘6 ⇧4", [2, 4, 5, 6, 7, 8, 9]),
            ("2 ⌘6 →", [7]),
            ("2 ⌘6 ⇧→", [2, 6, 7]),
            ("2 ⇧6 ⌘4 →", [7]),
        ]
        for (steps, expected) in cases {
            driver.model.selection = []
            driver.pump(0.1)
            for step in steps.split(separator: " ") {
                var modifiers: NSEvent.ModifierFlags = step.contains("⇧") ? .shift : []
                if step.contains("⌘") {
                    modifiers.insert(.command)
                }
                if step.hasSuffix("→") {
                    driver.arrow(NSRightArrowFunctionKey, code: 124, modifiers: modifiers)
                } else {
                    let index = try XCTUnwrap(Int(step.filter(\.isNumber)))
                    driver.click(try driver.position(of: String(format: "%02d.JPG", index)), modifiers: modifiers)
                }
            }
            XCTAssertEqual(selectedNames, expected.map { String(format: "%02d.JPG", $0) }, steps)
            XCTAssertEqual(try driver.grid.selectionIndexPaths, Set(expected.map { IndexPath(item: $0, section: 0) }), steps)
        }
    }

    func testExtendSelectionAfterSelectedPhotoDisappears() throws {
        try launchManyPhotos(highISO: Set(0..<10))
        driver.model.selection = [driver.model.ids[30]]
        driver.pump(0.1)
        driver.model.query.ranges[.iso] = Bounds(min: 6400)
        try driver.wait("the photos are not narrowed") { driver.visibleNames.count == 10 }
        driver.arrow(NSRightArrowFunctionKey, code: 124, modifiers: .shift)
        XCTAssertEqual(selectedNames, ["00.JPG"])
        driver.arrow(NSRightArrowFunctionKey, code: 124, modifiers: .shift)
        XCTAssertEqual(selectedNames, ["00.JPG", "01.JPG"])
    }

    func testExtendSelectionAfterEndsOfSelectionDisappear() throws {
        try launchManyPhotos(highISO: [0, 1, 2, 10, 20, 30, 53, 54, 55, 56])
        driver.model.selection = [driver.model.ids[52]]
        driver.pump(0.1)
        for _ in 0..<49 {
            driver.arrow(NSLeftArrowFunctionKey, code: 123, modifiers: .shift, wait: 0)
        }
        XCTAssertEqual(driver.model.selection.count, 50)
        driver.model.query.ranges[.iso] = Bounds(min: 6400)
        try driver.wait("the photos are not narrowed") { driver.visibleNames.count == 10 }
        XCTAssertEqual(selectedNames, ["10.JPG", "20.JPG", "30.JPG"])
        // The selection was extended to the left, so that it shrinks from the left.
        driver.arrow(NSRightArrowFunctionKey, code: 124, modifiers: .shift)
        XCTAssertEqual(selectedNames, ["20.JPG", "30.JPG"])
    }

    func testNewPhotoDoesNotScroll() throws {
        try launchManyPhotos()
        driver.click(try driver.position(of: "00.JPG"))
        let scrollView = try XCTUnwrap(try driver.grid.enclosingScrollView)
        scrollView.contentView.scroll(to: NSPoint(x: 0, y: 1500))
        scrollView.reflectScrolledClipView(scrollView.contentView)
        try driver.fixture.write("new.JPG") { $0.dateTime = "2025:01:01 00:00:00" }
        try driver.wait("the photo is not added") { (try? driver.grid.numberOfItems(inSection: 0)) == 61 }
        driver.pump(0.2)
        XCTAssertEqual(scrollView.contentView.bounds.minY, 1500)
        XCTAssertEqual(try driver.grid.selectionIndexPaths, [IndexPath(item: 0, section: 0)])
        XCTAssertEqual(selectedNames, ["00.JPG"])
    }

    func testChangeOfConditionScrollsToTop() throws {
        try launchManyPhotos(highISO: Set(0..<55))
        let clipView = try XCTUnwrap(try driver.grid.enclosingScrollView).contentView
        let model = driver.model
        let changes: [(name: String, count: Int, change: () -> Void)] = [
            ("narrowed", 55, { model.query.ranges[.iso] = Bounds(min: 6400) }),
            ("the same photos", 55, { model.query.ranges[.iso] = Bounds(min: 6000) }),
            ("cleared", 60, { model.clearConditions() }),
        ]
        for (name, count, change) in changes {
            clipView.scroll(to: NSPoint(x: 0, y: 1000))
            clipView.enclosingScrollView?.reflectScrolledClipView(clipView)
            driver.pump(0.1)
            XCTAssertEqual(clipView.bounds.minY, 1000, name)
            change()
            try driver.wait("the grid isn't scrolled: \(name)", timeout: 5) { clipView.bounds.minY == -clipView.contentInsets.top }
            driver.pump(0.3)
            XCTAssertEqual(clipView.bounds.minY, -clipView.contentInsets.top, name)
            XCTAssertEqual(try driver.grid.numberOfItems(inSection: 0), count, name)
        }
    }

    func testUpperLeftPhotoIsKeptWhenThumbnailWidthChanges() throws {
        try launchManyPhotos()
        let grid = try driver.grid
        let clipView = try XCTUnwrap(grid.enclosingScrollView).contentView
        func top(of index: Int) throws -> Double {
            let frame = try XCTUnwrap(grid.layoutAttributesForItem(at: IndexPath(item: index, section: 0))).frame
            return frame.minY - 8 - clipView.contentInsets.top
        }
        func change(to width: Double) {
            driver.model.thumbnailWidth = width
            driver.pump(0.2)
        }

        let start = clipView.bounds.minY
        change(to: 300)
        XCTAssertEqual(clipView.bounds.minY, start)
        change(to: 180)
        XCTAssertEqual(clipView.bounds.minY, start)

        for (index, hidden) in [(12, 0.0), (20, 60)] {
            let position = try top(of: index) + hidden
            clipView.scroll(to: NSPoint(x: 0, y: position))
            grid.enclosingScrollView?.reflectScrolledClipView(clipView)
            driver.pump(0.1)
            for width in [130.0, 300, 480] {
                change(to: width)
                let offset = try clipView.bounds.minY - top(of: index)
                if hidden == 0 {
                    XCTAssertEqual(offset, 0, "\(index) at \(width)")
                } else {
                    let height = try XCTUnwrap(grid.layoutAttributesForItem(at: IndexPath(item: index, section: 0))).frame.height
                    XCTAssertGreaterThan(offset, 0, "\(index) at \(width)")
                    XCTAssertLessThan(offset, height, "\(index) at \(width)")
                }
            }
            change(to: 180)
            XCTAssertEqual(clipView.bounds.minY, position, "\(index)")
        }

        // The rest of the photos doesn't fill the grid from the row of the photo.
        let position = try top(of: 36)
        clipView.scroll(to: NSPoint(x: 0, y: position))
        driver.pump(0.1)
        change(to: 100)
        XCTAssertLessThan(clipView.bounds.minY, try top(of: 36))
        driver.attachScreenshot("thumbnail-width-end")
        change(to: 180)
        XCTAssertEqual(clipView.bounds.minY, position)
        driver.attachScreenshot("thumbnail-width")

        // The size can be changed while the photo is opened.
        clipView.scroll(to: NSPoint(x: 0, y: try top(of: 12)))
        driver.pump(0.1)
        driver.model.open(driver.model.ids[12])
        _ = try driver.find("viewer")
        change(to: 300)
        driver.model.openedID = nil
        try driver.wait("the grid is not shown") { grid.window != nil }
        driver.pump(0.2)
        XCTAssertEqual(clipView.bounds.minY, try top(of: 12))
    }

    func testSelectionByMouseAndKeyboard() throws {
        try launch()
        try select("wide.NEF")
        XCTAssertEqual(try driver.find("detail-レンズ").value, "Nikkor Z 24-70mm f/2.8 S")
        XCTAssertNil(driver.element("detail-レンズID"))
        driver.attachScreenshot("inspector")

        driver.arrow(NSRightArrowFunctionKey, code: 124)
        try driver.wait("the next photo is not selected") { driver.model.selectedPhotos.map(\.name) == ["night.JPG"] }
        driver.arrow(NSRightArrowFunctionKey, code: 124, modifiers: .shift)
        try driver.wait("the selection is not extended") { driver.model.selection.count == 2 }
        driver.click(try driver.position(of: "tele.NEF"), modifiers: .command)
        try driver.wait("the photo is not added to the selection") { driver.model.selection.count == 3 }
        XCTAssertEqual(try driver.find("selection-count").value, "3枚を選択")
        try driver.menu("編集", "すべてを選択")
        try driver.wait("all photos are not selected") { driver.model.selection.count == 4 }
    }

    func testOrderIsRestored() throws {
        let order = PhotoOrder(key: .fileName, ascending: true)
        driver = try Driver(defaults: ["order": try JSONEncoder().encode(order)]) { fixture in
            try fixture.write("a.NEF") { $0.dateTime = "2026:01:01 00:00:00" }
            try fixture.write("b.NEF") { ($0.dateTime, $0.color) = ("2026:01:02 00:00:00", [1, 0, 0]) }
            try fixture.library.userStore.addFolder(FileLocation(volume: "disk", path: ""))
        }
        try driver.waitForNames(["a.NEF", "b.NEF"])
        try driver.choose("降順", from: "order")
        try driver.waitForNames(["b.NEF", "a.NEF"])
        try driver.wait("the order is not stored") {
            driver.defaults.data(forKey: "order").flatMap { try? JSONDecoder().decode(PhotoOrder.self, from: $0) } == PhotoOrder(key: .fileName, ascending: false)
        }
    }

    func testThumbnailWidthSliderIsSeparated() throws {
        try launch()
        let slider = try driver.find("thumbnail-width").frame
        let small = try driver.find("thumbnail-width-small").frame
        let large = try driver.find("thumbnail-width-large").frame
        driver.attachScreenshot("thumbnail-width-slider")
        XCTAssertLessThanOrEqual(small.maxX, slider.minX)
        XCTAssertGreaterThanOrEqual(large.minX, slider.maxX)
        XCTAssertLessThan(small.width, large.width)
        let items = try XCTUnwrap(driver.window.toolbar).items.map(\.itemIdentifier)
        let index = try XCTUnwrap(items.firstIndex { $0.rawValue == "thumbnailWidth" })
        XCTAssertEqual(items[index - 1], .space, "the slider is in the group of the other items")
    }

    func testThumbnailWidthIsRestored() throws {
        try launch()
        XCTAssertEqual(driver.model.thumbnailWidth, 180)
        driver.model.thumbnailWidth = 320
        driver.pump(0.1)
        driver.relaunch()
        try driver.waitForNames(["tele.NEF", "wide.NEF", "night.JPG", "old.JPG"])
        XCTAssertEqual(driver.model.thumbnailWidth, 320)
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(try driver.grid.visibleItems().first).view.frame.width, 320)
    }

    func testLayoutOfPanesIsRestored() throws {
        driver = try Driver(savesWindowLayout: true) { _ in }
        func split() throws -> NSSplitViewController {
            try XCTUnwrap(driver.window.contentViewController as? NSSplitViewController)
        }
        driver.pump(0.2)
        try split().splitView.setPosition(350, ofDividerAt: 0)
        try split().splitViewItems[2].isCollapsed = true
        driver.pump(0.5)
        let width = try split().splitViewItems[0].viewController.view.frame.width
        XCTAssertEqual(width, 350, accuracy: 20)

        driver.relaunch()
        driver.pump(0.5)
        driver.attachScreenshot("layout")
        XCTAssertEqual(try split().splitViewItems[0].viewController.view.frame.width, width, accuracy: 1)
        XCTAssertEqual(try split().splitViewItems.map(\.isCollapsed), [false, false, true])
    }

    func testToggleInspectorByShortcut() throws {
        try launch()
        try select("wide.NEF")
        let split = try XCTUnwrap(driver.window.contentViewController as? NSSplitViewController)
        let inspector = split.splitViewItems[2]
        XCTAssertFalse(inspector.isCollapsed)
        driver.key("i", code: 34, modifiers: [.command, .option])
        try driver.wait("the inspector is not hidden") { inspector.isCollapsed }
        driver.key("i", code: 34, modifiers: [.command, .option])
        try driver.wait("the inspector is not shown") { !inspector.isCollapsed }

        driver.click(try driver.position(of: "wide.NEF"), count: 2)
        _ = try driver.find("viewer")
        driver.key("i", code: 34, modifiers: .command)
        driver.pump(0.5)
        XCTAssertFalse(inspector.isCollapsed)
        XCTAssertEqual(driver.model.infoOverlay.rawValue, 0)
    }

    // MARK: Group

    /// The names of the groups and the photos on the screen from the top. It is empty until all photos on the screen are loaded.
    private var visibleGroups: [String] {
        guard let grid = try? driver.grid else { return [] }
        let headers = grid.visibleSupplementaryViews(ofKind: NSCollectionView.elementKindSectionHeader).map { view in
            (frame: view.frame, text: "[\((view.subviews.first as? NSTextField)?.stringValue ?? "")]")
        }
        let photos = grid.visibleItems().map { (frame: $0.view.frame, text: $0.view.accessibilityIdentifier().replacingOccurrences(of: "photo-", with: "")) }
        guard photos.allSatisfy({ !$0.text.isEmpty }) else { return [] }
        return (headers + photos).sorted { ($0.frame.minY, $0.frame.minX) < ($1.frame.minY, $1.frame.minX) }.map(\.text)
    }

    private func waitForGroups(_ groups: [String], file: StaticString = #filePath, line: UInt = #line) throws {
        try driver.wait("the groups are not \(groups)", timeout: 5, file: file, line: line) { visibleGroups == groups }
    }

    func testGroups() throws {
        try launch()
        func clickToggle() throws {
            let frame = driver.window.convertFromScreen(try driver.find("group").frame)
            driver.click(NSPoint(x: frame.midX, y: frame.midY))
        }
        try waitForGroups(["tele.NEF", "wide.NEF", "night.JPG", "old.JPG"])
        try clickToggle()
        try waitForGroups(["[2026年6月]", "tele.NEF", "[2026年1月]", "wide.NEF", "[2025年6月]", "night.JPG", "[2024年6月]", "old.JPG"])
        driver.pump(0.3)
        driver.attachScreenshot("groups-month")
        for (key, groups) in [
            ("ボディ", ["[NIKON Z 9]", "old.JPG", "wide.NEF", "tele.NEF", "[NIKON Z 8]", "night.JPG"]),
            ("ISO", ["[ISO 12800]", "night.JPG", "[ISO 400]", "old.JPG", "wide.NEF", "tele.NEF"]),
            ("レンズ", ["[Nikkor Z 600mm f/4 TC VR S]", "tele.NEF", "[Nikkor Z 24-70mm f/2.8 S]", "wide.NEF", "[なし]", "old.JPG", "night.JPG"]),
        ] {
            try driver.choose(key, from: "order")
            // The order of the photos with the same value is the order of the import.
            try driver.wait("the photos are not grouped by \(key)", timeout: 5) { visibleGroups.filter { $0.hasPrefix("[") } == groups.filter { $0.hasPrefix("[") } }
            for (actual, expected) in zip(visibleGroups.split { $0.hasPrefix("[") }, groups.split { $0.hasPrefix("[") }) {
                XCTAssertEqual(Set(actual), Set(expected), key)
            }
        }
        driver.attachScreenshot("groups-lens")
        // Almost every photo has the different value.
        for key in ["ファイル名", "太陽の高度"] {
            try driver.choose(key, from: "order")
            try driver.wait("the photos are grouped by \(key)", timeout: 5) { visibleGroups.count == 4 }
            XCTAssertEqual(try driver.find("group").isEnabled, false, key)
        }
        driver.attachScreenshot("groups-disabled")
        try driver.choose("撮影日時", from: "order")
        try driver.wait("the photos are not grouped again") { visibleGroups.first == "[2026年6月]" }
        try clickToggle()
        try waitForGroups(["tele.NEF", "wide.NEF", "night.JPG", "old.JPG"])
    }

    func testGroupFollowsEdit() throws {
        try launch()
        try driver.press("group")
        try driver.choose("レーティング", from: "order")
        try driver.wait("the photos are not grouped", timeout: 5) { visibleGroups.first == "[レーティングなし]" && visibleGroups.count == 5 }
        // The order of the photos doesn't change by the rating of the first photo.
        let first = visibleGroups[1]
        try select(first)
        try driver.press("rating-3")
        try driver.wait("the photo is not moved to the other group") { Array(visibleGroups.prefix(3)) == ["[★★★]", first, "[レーティングなし]"] }
        XCTAssertEqual(selectedNames, [first])
        XCTAssertEqual(try driver.grid.selectionIndexPaths, [IndexPath(item: 0, section: 0)])
    }

    func testGroupingIsRestored() throws {
        try launch()
        XCTAssertFalse(driver.model.isGrouped)
        try driver.press("group")
        driver.pump(0.1)
        driver.relaunch()
        try driver.wait("the photos are not grouped") { visibleGroups.first == "[2026年6月]" }
    }

    /// The groups of the months have 7, 3 and 50 photos.
    private func launchGroups() throws {
        driver = try Driver(defaults: ["grouped": true]) { fixture in
            for index in 0..<60 {
                try fixture.write(String(format: "%02d.JPG", index)) {
                    ($0.width, $0.height, $0.seed) = (60, 40, UInt8(index))
                    $0.dateTime = String(format: "2026:%02d:01 00:%02d:00", index < 7 ? 3 : index < 10 ? 2 : 1, 59 - index)
                }
            }
            try fixture.library.userStore.addFolder(FileLocation(volume: "disk", path: ""))
        }
        try driver.wait("the photos are not grouped") { driver.model.progress == .idle && driver.model.groups.map(\.count) == [7, 3, 50] && !visibleGroups.isEmpty }
    }

    func testMoveBetweenGroups() throws {
        try launchGroups()
        let grid = try driver.grid
        func move(from index: Int, _ key: Int, _ code: UInt16) throws -> Int? {
            driver.model.selection = [driver.model.ids[index]]
            driver.pump(0.1)
            driver.arrow(key, code: code)
            return grid.selectionIndexPaths.first?.item
        }
        func down(_ index: Int) throws -> Int? { try move(from: index, NSDownArrowFunctionKey, 125) }
        func up(_ index: Int) throws -> Int? { try move(from: index, NSUpArrowFunctionKey, 126) }
        // The width is chosen so that the grid has 4 columns.
        driver.model.thumbnailWidth = (grid.bounds.width - 8) / 4 - 12
        driver.pump(0.3)
        let rows = Dictionary(grouping: (0..<7).compactMap { grid.layoutAttributesForItem(at: IndexPath(item: $0, section: 0))?.frame.minY }, by: { $0 })
        XCTAssertEqual(rows.values.map(\.count).sorted(), [3, 4])
        for (from, to) in [(0, 4), (3, 6), (4, 7), (6, 9), (7, 10), (9, 12), (10, 14)] {
            XCTAssertEqual(try down(from), to, "down from \(from)")
        }
        for (from, to) in [(14, 10), (13, 9), (12, 9), (10, 7), (9, 6), (7, 4), (6, 2), (0, 0)] {
            XCTAssertEqual(try up(from), to, "up from \(from)")
        }
        XCTAssertEqual(try move(from: 6, NSRightArrowFunctionKey, 124), 7)

        // The name of the group appears with the photo under it.
        let clipView = try XCTUnwrap(grid.enclosingScrollView).contentView
        clipView.scroll(to: NSPoint(x: 0, y: 700))
        driver.pump(0.1)
        XCTAssertEqual(try up(4), 0)
        XCTAssertEqual(clipView.bounds.minY, -clipView.contentInsets.top)
    }

    func testPositionIsKeptWhenGroupingChanges() throws {
        try launchGroups()
        let grid = try driver.grid
        let clipView = try XCTUnwrap(grid.enclosingScrollView).contentView
        func top(of index: Int) throws -> Double {
            try XCTUnwrap(grid.layoutAttributesForItem(at: IndexPath(item: index, section: 0))).frame.minY - 8 - clipView.contentInsets.top
        }
        func scroll(to position: Double) {
            clipView.scroll(to: NSPoint(x: 0, y: position))
            grid.enclosingScrollView?.reflectScrolledClipView(clipView)
            driver.pump(0.1)
        }
        func toggle() throws {
            let isGrouped = driver.model.groups.isEmpty
            try driver.press("group")
            try driver.wait("the grouping doesn't change") { driver.model.groups.isEmpty != isGrouped }
            driver.pump(0.2)
        }
        let start = clipView.bounds.minY
        try toggle()
        XCTAssertEqual(clipView.bounds.minY, start)
        try toggle()
        XCTAssertEqual(clipView.bounds.minY, start)

        // The upper left photo is the first one of the row in the last group.
        let columns = try XCTUnwrap((11..<60).first { try top(of: $0) != top(of: 10) }) - 10
        let index = 10 + columns * 2
        scroll(to: try top(of: index))
        let position = clipView.bounds.minY
        for count in 1...3 {
            try toggle()
            XCTAssertLessThanOrEqual(try top(of: index), clipView.bounds.minY, "\(count)")
            XCTAssertGreaterThan(try top(of: index + columns), clipView.bounds.minY, "\(count)")
            // The size of the cells changes between them too.
            driver.model.thumbnailWidth = 225
            driver.pump(0.2)
            driver.model.thumbnailWidth = 180
            driver.pump(0.2)
            try toggle()
            XCTAssertEqual(clipView.bounds.minY, position, "\(count)")
        }

        // The size of the cells changes while the name of the group is at the top.
        let header = try top(of: 10) - 20
        scroll(to: header)
        for width in [300.0, 130, 180] {
            driver.model.thumbnailWidth = width
            driver.pump(0.2)
            XCTAssertEqual(clipView.bounds.minY, try top(of: 10) - 20, "\(width)")
        }
        XCTAssertEqual(clipView.bounds.minY, header)
        driver.attachScreenshot("groups-many")
    }

    func testOrder() throws {
        try launch()
        try driver.choose("ファイル名", from: "order")
        try driver.waitForNames(["wide.NEF", "tele.NEF", "old.JPG", "night.JPG"])
        try driver.choose("昇順", from: "order")
        try driver.waitForNames(["night.JPG", "old.JPG", "tele.NEF", "wide.NEF"])
    }

    func testOrderFromMenuBar() throws {
        try launch()
        XCTAssertEqual(try driver.checkedTitles("表示", "並べ替え"), ["撮影日時", "降順"])
        try driver.menu("表示", "並べ替え", "ファイル名")
        try driver.waitForNames(["wide.NEF", "tele.NEF", "old.JPG", "night.JPG"])
        XCTAssertEqual(try driver.checkedTitles("表示", "並べ替え"), ["ファイル名", "降順"])
        try driver.wait("the key isn't shown in the toolbar") { driver.element("order")?.title == "ファイル名 ↓" }
        try driver.menu("表示", "並べ替え", "昇順")
        try driver.waitForNames(["night.JPG", "old.JPG", "tele.NEF", "wide.NEF"])
        try driver.wait("the direction isn't shown in the toolbar") { driver.element("order")?.title == "ファイル名 ↑" }
        driver.attachScreenshot("order-menu-bar")

        try driver.choose("撮影日時", from: "order")
        try driver.choose("降順", from: "order")
        try driver.waitForNames(["tele.NEF", "wide.NEF", "night.JPG", "old.JPG"])
        XCTAssertEqual(try driver.checkedTitles("表示", "並べ替え"), ["撮影日時", "降順"])
    }

    func testGroupFromMenuBar() throws {
        try launch()
        let title = "グループに分ける"
        XCTAssertFalse(try driver.checkedTitles("表示").contains(title))
        try driver.menu("表示", title)
        try driver.wait("the photos are not grouped") { visibleGroups.first == "[2026年6月]" }
        XCTAssertTrue(try driver.checkedTitles("表示").contains(title))
        try driver.wait("the button isn't on") { driver.element("group")?.isOn == true }
        driver.key("0", code: 29, modifiers: [.command, .control])
        try waitForGroups(["tele.NEF", "wide.NEF", "night.JPG", "old.JPG"])
        XCTAssertFalse(try driver.checkedTitles("表示").contains(title))
        try driver.wait("the button isn't off") { driver.element("group")?.isOn == false }

        try driver.press("group")
        try driver.wait("the photos are not grouped by the button") { visibleGroups.first == "[2026年6月]" }
        XCTAssertTrue(try driver.checkedTitles("表示").contains(title))
        for key in ["ファイル名", "太陽の高度"] {
            try driver.menu("表示", "並べ替え", key)
            XCTAssertFalse(try driver.isEnabled("表示", title), key)
        }
        try driver.menu("表示", "並べ替え", "撮影日時")
        XCTAssertTrue(try driver.isEnabled("表示", title))
    }

    func testThumbnailWidthFromMenuBar() throws {
        try launch()
        func waitForSlider(_ width: Double) throws {
            try driver.wait("the slider isn't at \(width)") { driver.element("thumbnail-width")?.value.flatMap(Double.init) == width }
        }
        let width = driver.model.thumbnailWidth
        try waitForSlider(width)
        try driver.menu("表示", "サムネイルを拡大")
        XCTAssertGreaterThan(driver.model.thumbnailWidth, width)
        try waitForSlider(driver.model.thumbnailWidth)
        try driver.menu("表示", "サムネイルを縮小")
        XCTAssertEqual(driver.model.thumbnailWidth, width)
        try waitForSlider(width)

        for (title, opposite, limit) in [("サムネイルを拡大", "サムネイルを縮小", 480.0), ("サムネイルを縮小", "サムネイルを拡大", 100)] {
            for _ in 0..<20 where try driver.isEnabled("表示", title) {
                try driver.menu("表示", title)
            }
            XCTAssertEqual(driver.model.thumbnailWidth, limit)
            XCTAssertFalse(try driver.isEnabled("表示", title))
            XCTAssertTrue(try driver.isEnabled("表示", opposite))
            try waitForSlider(limit)
        }
    }

    func testThumbnailWidthByPinch() throws {
        try launch()
        let grid = try driver.grid
        let photo = try driver.position(of: "tele.NEF")
        let clipView = try XCTUnwrap(grid.enclosingScrollView).contentView
        let blank = clipView.convert(NSPoint(x: clipView.bounds.midX, y: clipView.bounds.maxY - 20), to: nil)
        for point in [photo, blank] {
            driver.model.thumbnailWidth = 200
            driver.pump(0.1)
            try driver.magnify(by: 0.25, at: point)
            XCTAssertEqual(driver.model.thumbnailWidth, 250, accuracy: 0.001)
            try driver.magnify(by: -0.2, at: point)
            XCTAssertEqual(driver.model.thumbnailWidth, 200, accuracy: 0.001)
        }
        for (magnification, limit) in [(0.5, 480.0), (-0.5, 100)] {
            for _ in 0..<5 {
                try driver.magnify(by: magnification, at: blank)
            }
            XCTAssertEqual(driver.model.thumbnailWidth, limit)
        }
        XCTAssertNil(driver.model.openedID)
        XCTAssertNil(driver.model.zoom)
    }

    func testOrderIsSeparatedInToolbar() throws {
        try launch()
        let glasses: [NSGlassEffectView] = Driver.subviews(of: try XCTUnwrap(driver.window.contentView?.superview))
        func glass(of identifier: String) throws -> NSGlassEffectView {
            let frame = driver.window.convertFromScreen(try driver.find(identifier).frame)
            return try XCTUnwrap(glasses.first { $0.convert($0.bounds, to: nil).contains(NSPoint(x: frame.midX, y: frame.midY)) }, identifier)
        }
        driver.attachScreenshot("toolbar")
        XCTAssertNotIdentical(try glass(of: "order"), try glass(of: "mode"))
        XCTAssertNotIdentical(try glass(of: "order"), try glass(of: "group"))
        XCTAssertNotIdentical(try glass(of: "group"), try glass(of: "thumbnail-width"))
    }

    /// The photo in the viewer is the only one to edit.
    func testOpenPhotoFromMenu() throws {
        try launch()
        try driver.menu("編集", "すべてを選択")
        try driver.wait("all photos are not selected") { driver.model.selection.count == 4 }
        try driver.menu("写真", "写真を開く")
        XCTAssertEqual(try driver.find("viewer").label, "tele.NEF")
        XCTAssertEqual(selectedNames, ["tele.NEF"])
    }

    func testOpenPhoto() throws {
        try launch()
        driver.click(try driver.position(of: "tele.NEF"), count: 2)
        let viewer = try driver.find("viewer")
        XCTAssertEqual(viewer.label, "tele.NEF")
        try driver.wait("the preview is not decoded") { driver.element("viewer")?.value == "600x400" }
        driver.attachScreenshot("viewer")
        driver.arrow(NSRightArrowFunctionKey, code: 124)
        try driver.wait("the next photo is not shown") { driver.element("viewer")?.label == "wide.NEF" }
        driver.arrow(NSLeftArrowFunctionKey, code: 123)
        try driver.wait("the previous photo is not shown") { driver.element("viewer")?.label == "tele.NEF" }
        driver.key("\u{1b}", code: 53)
        try driver.waitForNames(["tele.NEF", "wide.NEF", "night.JPG", "old.JPG"])
        XCTAssertEqual(driver.model.selectedPhotos.map(\.name), ["tele.NEF"])
    }

    func testOpenPhotoWithDevelopedImage() throws {
        driver = try Driver {
            try $0.write("a.NEF")
            try $0.write("a.JPG") { ($0.width, $0.height) = (900, 600) }
            try $0.write("b.NEF") { ($0.seed, $0.dateTime) = (2, "2025:01:01 00:00:00") }
            try $0.write("b.JPG") { ($0.width, $0.height) = (300, 200) }
            try $0.library.userStore.addFolder(FileLocation(volume: "disk", path: ""))
        }
        try driver.waitForNames(["a.NEF", "b.NEF"])
        try driver.wait("the photos are not indexed") {
            (try? driver.grid.visibleItems().allSatisfy { $0.view.accessibilityValue() as? String == "loaded" }) == true
        }
        driver.click(try driver.position(of: "a.NEF"), count: 2)
        try driver.wait("the developed image is not shown") { driver.element("viewer")?.value == "900x600" }
        driver.arrow(NSRightArrowFunctionKey, code: 124)
        try driver.wait("the small developed image is used") {
            driver.element("viewer")?.label == "b.NEF" && driver.element("viewer")?.value == "600x400"
        }
    }

    private func percentage() -> Int? {
        driver.element("zoom-percentage")?.value.flatMap { Int($0.dropLast()) }
    }

    private func waitForZoom(_ message: String, file: StaticString = #filePath, line: UInt = #line, until condition: (Int) -> Bool) throws {
        try driver.wait("\(message): \(percentage() ?? -1)%", file: file, line: line) { percentage().map(condition) == true }
    }

    func testZoom() throws {
        try launch()
        XCTAssertFalse(try driver.isEnabled("表示", "写真を拡大"))
        XCTAssertNil(driver.element("zoom"))
        driver.click(try driver.position(of: "tele.NEF"), count: 2)
        try driver.wait("the preview is not decoded") { driver.element("viewer")?.value == "600x400" }
        let viewer = try imageView().safeAreaRect
        let pixels = driver.window.backingScaleFactor
        let fit = Int((min(viewer.width / 600, viewer.height / 400) * pixels * 100).rounded())
        try waitForZoom("the photo doesn't fit") { $0 == fit }
        XCTAssertFalse(try driver.find("zoom-fit").isEnabled)
        driver.attachScreenshot("zoom-fit")

        try driver.press("zoom-actual")
        try waitForZoom("the photo isn't shown in the actual size") { $0 == 100 }
        XCTAssertFalse(try driver.find("zoom-actual").isEnabled)
        try driver.wait("the slider isn't at the actual size") { driver.element("zoom")?.value.flatMap(Double.init) == 0 }
        XCTAssertEqual(try imageFrame().size, NSSize(width: 600 / pixels, height: 400 / pixels))
        driver.attachScreenshot("zoom-actual")

        // AppKit replaces the key without the shift key according to the layout of the keyboard.
        let menu = try XCTUnwrap(NSApp.mainMenu?.items.first { $0.submenu?.title == "表示" }?.submenu)
        let keys = menu.items.filter { $0.title == "写真を拡大" }.map(\.keyEquivalent)
        XCTAssertEqual(keys.count, 2)
        for key in keys {
            driver.key(key, modifiers: .command)
            try waitForZoom("the photo isn't enlarged by \(key)") { $0 == 125 }
            driver.key("-", modifiers: .command)
            try waitForZoom("the photo isn't shrunk") { $0 == 100 }
        }
        XCTAssertFalse(try driver.isEnabled("表示", "写真を縮小"))
        for _ in 0..<20 where try driver.isEnabled("表示", "写真を拡大") {
            try driver.menu("表示", "写真を拡大")
        }
        try waitForZoom("the photo isn't enlarged to the limit") { $0 == 1600 }

        driver.arrow(NSRightArrowFunctionKey, code: 124)
        try driver.wait("the next photo is not shown") { driver.element("viewer")?.label == "wide.NEF" }
        XCTAssertEqual(percentage(), 1600)

        try driver.press("zoom-fit")
        try waitForZoom("the photo doesn't fit") { $0 == fit }
        let (frame, bounds) = (try imageFrame(), try imageView().safeAreaRect)
        XCTAssertEqual(max(frame.width / bounds.width, frame.height / bounds.height), 1, accuracy: 0.001)

        try driver.press("zoom-actual")
        try waitForZoom("the photo isn't shown in the actual size") { $0 == 100 }
        driver.key("0", code: 29, modifiers: .command)
        try waitForZoom("the photo doesn't fit by the shortcut") { $0 == fit }
        driver.key("\u{1b}", code: 53)
        try driver.wait("the zoom is shown over the grid") { driver.element("zoom") == nil && driver.element("zoom-percentage") == nil }
    }

    private func imageView() throws -> NSView {
        let views: [NSView] = Driver.subviews(of: driver.window.contentView!)
        return try XCTUnwrap(views.first { $0.accessibilityIdentifier() == "viewer" })
    }

    private func imageFrame() throws -> NSRect {
        try XCTUnwrap(imageView().layer?.sublayers?.first).frame
    }

    func testZoomByScroll() throws {
        try launch()
        driver.click(try driver.position(of: "tele.NEF"), count: 2)
        try driver.press("zoom-actual")
        for _ in 0..<8 {
            driver.key("+", modifiers: .command)
        }
        let view = try imageView()
        try driver.wait("the photo isn't larger than the window") { (try? imageFrame().contains(view.bounds)) == true }

        // The part of the photo under the cursor stays there.
        let cursor = NSPoint(x: view.bounds.width * 0.75, y: view.bounds.height * 0.25)
        func ratio() throws -> NSPoint {
            let frame = try imageFrame()
            return NSPoint(x: (cursor.x - frame.minX) / frame.width, y: (cursor.y - frame.minY) / frame.height)
        }
        let (before, zoom) = (try ratio(), try XCTUnwrap(percentage()))
        let point = view.convert(cursor, to: nil)
        try driver.scroll(deltaY: 20, at: point, modifiers: .command)
        try waitForZoom("the photo isn't enlarged") { $0 > zoom }
        XCTAssertEqual(try ratio().x, before.x, accuracy: 0.002)
        XCTAssertEqual(try ratio().y, before.y, accuracy: 0.002)
        try driver.scroll(deltaY: -20, at: point, modifiers: .command)
        try waitForZoom("the photo isn't shrunk") { $0 == zoom }

        let frame = try imageFrame()
        try driver.scroll(deltaY: -30, at: point)
        XCTAssertEqual(try imageFrame().minY, frame.minY + 30, accuracy: 1)
        XCTAssertEqual(percentage(), zoom)
        driver.drag(from: point, to: NSPoint(x: point.x + 40, y: point.y - 30))
        XCTAssertEqual(try imageFrame().minX, frame.minX + 40, accuracy: 1)
        XCTAssertEqual(try imageFrame().minY, frame.minY, accuracy: 1)
        driver.drag(from: point, to: NSPoint(x: point.x + 10000, y: point.y))
        XCTAssertEqual(try imageFrame().minX, 0, "the outside of the photo is shown")
        driver.attachScreenshot("zoom-edge")
    }

    func testZoomByPinch() throws {
        try launch()
        driver.click(try driver.position(of: "tele.NEF"), count: 2)
        try driver.wait("the preview is not decoded") { driver.element("viewer")?.value == "600x400" }
        let fit = try XCTUnwrap(percentage())
        let view = try imageView()
        let center = view.convert(NSPoint(x: view.safeAreaRect.midX, y: view.safeAreaRect.midY), to: nil)
        for _ in 0..<2 {
            try driver.magnify(by: 0.5, at: center)
        }
        try driver.wait("the photo isn't larger than the window") { (try? imageFrame().contains(view.bounds)) == true }

        // The part of the photo under the cursor stays there.
        let cursor = NSPoint(x: view.bounds.width * 0.75, y: view.bounds.height * 0.25)
        func ratio() throws -> NSPoint {
            let frame = try imageFrame()
            return NSPoint(x: (cursor.x - frame.minX) / frame.width, y: (cursor.y - frame.minY) / frame.height)
        }
        let (before, zoom) = (try ratio(), try XCTUnwrap(driver.model.zoom))
        let point = view.convert(cursor, to: nil)
        try driver.magnify(by: 0.25, at: point)
        XCTAssertEqual(try XCTUnwrap(driver.model.zoom), zoom * 1.25, accuracy: 0.001)
        XCTAssertEqual(try ratio().x, before.x, accuracy: 0.002)
        XCTAssertEqual(try ratio().y, before.y, accuracy: 0.002)
        try driver.magnify(by: -0.2, at: point)
        XCTAssertEqual(try XCTUnwrap(driver.model.zoom), zoom, accuracy: 0.001)

        for _ in 0..<20 {
            try driver.magnify(by: 0.5, at: point)
        }
        try waitForZoom("the photo isn't enlarged to the limit") { $0 == 1600 }
        for _ in 0..<20 {
            try driver.magnify(by: -0.5, at: point)
        }
        try waitForZoom("the photo isn't shrunk to the limit") { $0 == min(fit, 100) }
        XCTAssertNotNil(driver.model.openedID)
    }

    func testPhotoIsNotHiddenByToolbar() throws {
        driver = try Driver { fixture in
            try fixture.write("a.NEF") { ($0.width, $0.height) = (400, 600) }
            try fixture.library.userStore.addFolder(FileLocation(volume: "disk", path: ""))
        }
        try driver.waitForNames(["a.NEF"])
        // The bar of the conditions disappears when the photo is opened.
        try driver.input("a", to: "search")
        _ = try driver.find("conditions")
        driver.click(try driver.position(of: "a.NEF"), count: 2)
        let view = try imageView()
        XCTAssertLessThan(view.safeAreaRect.maxY, view.bounds.maxY)
        try driver.wait("the photo doesn't fit in the visible area") {
            guard let frame = try? imageFrame() else { return false }
            return abs(frame.maxY - view.safeAreaRect.maxY) < 1 && abs(frame.minY - view.safeAreaRect.minY) < 1
        }
        driver.attachScreenshot("zoom-portrait")
        for _ in 0..<5 {
            driver.key("+", modifiers: .command)
        }
        try driver.wait("the photo isn't enlarged") { (try? imageFrame().height > view.bounds.height * 2) == true }
        let center = view.convert(NSPoint(x: view.bounds.midX, y: view.bounds.midY), to: nil)
        driver.drag(from: center, to: NSPoint(x: center.x, y: center.y - 10000))
        XCTAssertEqual(try imageFrame().maxY, view.safeAreaRect.maxY, accuracy: 1)
    }

    func testEnlargedPhotoIsDecodedInOriginalSize() throws {
        let screen = try XCTUnwrap(NSScreen.main)
        let width = Int(max(screen.frame.width, screen.frame.height) * screen.backingScaleFactor) + 1000
        driver = try Driver { fixture in
            try fixture.write("a.JPG") { ($0.width, $0.height) = (width, width / 2) }
            try fixture.write("b.NEF") { ($0.width, $0.height, $0.dateTime) = (width, width / 2, "2025:01:01 00:00:00") }
            try fixture.library.userStore.addFolder(FileLocation(volume: "disk", path: ""))
        }
        try driver.waitForNames(["a.JPG", "b.NEF"])
        try driver.wait("the photos are not indexed") { driver.model.progress == .idle }
        driver.click(try driver.position(of: "a.JPG"), count: 2)
        try driver.wait("the preview is not decoded") { driver.element("viewer")?.value == "\(width - 1000)x\(width / 2 - 500)" }

        try driver.press("zoom-actual")
        try driver.wait("the original image is not shown") { driver.element("viewer")?.value == "\(width)x\(width / 2)" }
        XCTAssertEqual(try imageFrame().width, CGFloat(width) / driver.window.backingScaleFactor)
        driver.arrow(NSRightArrowFunctionKey, code: 124)
        try driver.wait("the original image of the next photo is not shown") {
            driver.element("viewer")?.label == "b.NEF" && driver.element("viewer")?.value == "\(width)x\(width / 2)"
        }
        try driver.press("zoom-fit")
        try driver.wait("the preview is not shown again") { driver.element("viewer")?.value == "\(width - 1000)x\(width / 2 - 500)" }
    }

    func testZoomByMouseInNarrowWindow() throws {
        try launch()
        driver.window.setContentSize(driver.window.minSize)
        driver.click(try driver.position(of: "tele.NEF"), count: 2)
        func click(_ identifier: String, at ratio: Double = 0.5) throws {
            let frame = driver.window.convertFromScreen(try driver.find(identifier).frame)
            driver.click(NSPoint(x: frame.minX + frame.width * ratio, y: frame.midY))
        }
        for _ in 0..<2 {
            try click("zoom-actual")
            try waitForZoom("the photo isn't shown in the actual size") { $0 == 100 }
            try click("zoom", at: 0.75)
            try waitForZoom("the slider doesn't change the zoom") { (600...1000).contains($0) }
            try click("zoom-fit")
            try driver.wait("the photo doesn't fit") { driver.model.zoom == nil }
        }
        driver.attachScreenshot("zoom-narrow")
        let count = try driver.find("count").frame
        XCTAssertLessThanOrEqual(count.maxX, try driver.find("zoom-fit").frame.minX)
        driver.arrow(NSRightArrowFunctionKey, code: 124)
        try driver.wait("the next photo is not shown") { driver.element("viewer")?.label == "wide.NEF" }
    }

    func testStatusIsNotTruncatedByZoom() throws {
        try launch()
        driver.window.setContentSize(driver.window.minSize)
        try select("tele.NEF")
        driver.fixture.volumes.unmount("disk")
        driver.key("3", modifiers: .command)
        _ = try driver.find("pending-writes")
        let identifiers = ["count", "pending-writes"]
        let widths = try identifiers.map { try driver.find($0).frame.width }
        driver.click(try driver.position(of: "tele.NEF"), count: 2)
        _ = try driver.find("zoom")
        driver.attachScreenshot("zoom-status")
        XCTAssertEqual(try identifiers.map { try driver.find($0).frame.width }, widths)
    }

    func testZoomIsRestored() throws {
        try launch()
        driver.click(try driver.position(of: "tele.NEF"), count: 2)
        try driver.press("zoom-actual")
        try waitForZoom("the photo isn't shown in the actual size") { $0 == 100 }
        driver.relaunch()
        try driver.waitForNames(["tele.NEF", "wide.NEF", "night.JPG", "old.JPG"])
        driver.click(try driver.position(of: "tele.NEF"), count: 2)
        try waitForZoom("the zoom isn't restored") { $0 == 100 }
        try driver.press("zoom-fit")
        try waitForZoom("the photo doesn't fit") { $0 != 100 }
        XCTAssertNil(driver.defaults.object(forKey: "zoom"))
    }

    /// The event of the gesture can't be created by the public API.
    private final class SwipeEvent: NSEvent {
        private var delta = 0.0

        convenience init(delta: Double) {
            self.init()
            self.delta = delta
        }

        override var type: NSEvent.EventType { .swipe }
        override var deltaX: CGFloat { delta }
    }

    func testGoBackByMouse() throws {
        try launch()
        func open() throws -> NSPoint {
            driver.click(try driver.position(of: "wide.NEF"), count: 2)
            let frame = driver.window.convertFromScreen(try driver.find("viewer").frame)
            return NSPoint(x: frame.midX, y: frame.midY)
        }
        func waitForGrid() throws {
            try driver.wait("the grid is not shown") { driver.model.openedID == nil && driver.visibleNames.count == 4 }
            XCTAssertEqual(selectedNames, ["wide.NEF"])
        }

        let center = try open()
        try driver.pressMouseButton(2, at: center)
        try driver.pressMouseButton(4, at: center)
        XCTAssertNotNil(driver.model.openedID)
        try driver.pressMouseButton(3, at: center)
        try waitForGrid()

        _ = try open()
        let inspector = driver.window.convertFromScreen(try driver.find("rating-1").frame)
        try driver.pressMouseButton(3, at: NSPoint(x: inspector.midX, y: inspector.midY))
        try waitForGrid()

        _ = try open()
        driver.window.firstResponder?.swipe(with: SwipeEvent(delta: -1))
        XCTAssertNotNil(driver.model.openedID)
        driver.window.firstResponder?.swipe(with: SwipeEvent(delta: 1))
        driver.pump(0.05)
        try waitForGrid()

        _ = try open()
        driver.key("[", code: 33, modifiers: .command)
        try waitForGrid()
    }

    func testInfoOverlay() throws {
        try launch()
        driver.click(try driver.position(of: "wide.NEF"), count: 2)
        _ = try driver.find("viewer")
        XCTAssertNil(driver.element("info-overlay"))
        driver.key("i", code: 34)
        XCTAssertEqual(try driver.find("info-overlay").value, "wide.NEF\n2026/01/01 06:30:00\n600 × 400")
        driver.key("i", code: 34)
        XCTAssertEqual(try driver.find("info-overlay").value, "wide.NEF\n1/250 秒、f/2.8、ISO 400\n24 mm (Nikkor Z 24-70mm f/2.8 S)")
        XCTAssertEqual(driver.defaults.integer(forKey: "infoOverlay"), 2)
        try driver.wait("the preview is not decoded") { driver.element("viewer")?.value == "600x400" }
        driver.attachScreenshot("info-overlay")
        // The lens isn't recorded in the photo.
        driver.arrow(NSRightArrowFunctionKey, code: 124)
        try driver.wait("the overlay isn't updated") { driver.element("info-overlay")?.value == "night.JPG\n1/250 秒、f/2.8、ISO 12800\n50 mm" }
        driver.key("i", code: 34)
        XCTAssertNil(driver.element("info-overlay"))

        try driver.menu("表示", "情報オーバーレイ", "情報1 (撮影日時、サイズ)")
        let overlay = try driver.find("info-overlay").frame
        driver.click(driver.window.convertPoint(fromScreen: NSPoint(x: overlay.midX, y: overlay.midY)), count: 2)
        try driver.waitForNames(["tele.NEF", "wide.NEF", "night.JPG", "old.JPG"])
    }

    func testFocalLengthIn35mm() throws {
        driver = try Driver { fixture in
            try fixture.write("compact.JPG") { ($0.model, $0.focalLength, $0.focalLength35mm) = ("RICOH GR IIIx", 26, 40) }
            try fixture.write("full.NEF") { ($0.focalLength, $0.focalLength35mm, $0.dateTime) = (50, 50, "2026:03:04 05:00:00") }
            try fixture.library.userStore.addFolder(FileLocation(volume: "disk", path: ""))
        }
        try driver.waitForNames(["compact.JPG", "full.NEF"])
        try select("full.NEF")
        try driver.wait("the focal length isn't shown") { driver.element("detail-焦点距離")?.value == "50 mm" }
        try select("compact.JPG")
        try driver.wait("the equivalent isn't shown") { driver.element("detail-焦点距離")?.value == "26 mm (35mm換算: 40 mm)" }
        try driver.choose("焦点距離", from: "order")
        try driver.wait("the equivalent isn't shown in the grid") { label(of: "compact.JPG") == "compact.JPG 26 mm (35mm換算: 40 mm)" }
        XCTAssertEqual(label(of: "full.NEF"), "full.NEF 50 mm")
        driver.attachScreenshot("focal-length-details")

        driver.click(try driver.position(of: "compact.JPG"), count: 2)
        driver.key("i", code: 34)
        driver.key("i", code: 34)
        XCTAssertEqual(try driver.find("info-overlay").value, "compact.JPG\n1/250 秒、f/2.8、ISO 400\n26 mm (35mm換算: 40 mm)")
        try driver.wait("the preview is not decoded") { driver.element("viewer")?.value == "600x400" }
        driver.attachScreenshot("focal-length-overlay")
    }

    func testSettingsOfCamera() throws {
        driver = try Driver { fixture in
            try fixture.write("nikon.NEF") {
                ($0.exposureProgram, $0.meteringMode, $0.exposureBias) = (1, 5, -0.7)
                $0.makerNoteValues = [
                    0x0004: .ascii("RAW    "), 0x0005: .ascii("NATURAL AUTO"), 0x0007: .ascii("AF-C  "), 0x004f: .short(5260), 0x0089: .short(33),
                    0x001f: .undefined(Array("0200".utf8) + [1, 0, 3, 0, 3]), 0x00b7: .undefined(Array("0400".utf8) + [2, 195]),
                    0x0023: .undefined(Array("0310".utf8) + [0, 0, 0, 0] + Array("VIVID".utf8) + [UInt8](repeating: 0, count: 35)),
                ]
            }
            try fixture.write("gr.JPG") {
                ($0.model, $0.grLensID, $0.dateTime) = ("RICOH GR IIIx", [31, 4], "2026:03:04 05:00:00")
                $0.makerNoteValues = [
                    0x000d: .short(0x8006), 0x0019: .short(14), 0x004f: .short(262), 0x040c: .undefined([2, 0, 0x01, 0x20]),
                ]
            }
            try fixture.library.userStore.addFolder(FileLocation(volume: "disk", path: ""))
        }
        try driver.waitForNames(["nikon.NEF", "gr.JPG"])
        let names = [
            "ISO", "露出モード", "測光モード", "露出補正", "フォーカスモード", "AFエリアモード", "ホワイトバランス", "色温度", "ピクチャーコントロール",
            "イメージコントロール", "手ブレ補正", "連写", "ブラケット", "画質",
        ]
        for (name, values) in [
            (
                "nikon.NEF",
                [
                    "400 (オート)", "マニュアル", "マルチパターン", "-0.7 EV", "AF-C", "ワイドエリア (S)", "自然光オート", "5260 K", "ビビッド", nil,
                    "スポーツ (ボディ内とレンズ)", "オン", "オフ", "RAW",
                ]
            ),
            (
                "gr.JPG",
                [
                    "400", nil, nil, nil, "オートエリアAF (マクロ)", "オートエリア", "マルチパターンオート", nil, nil, "ポジフィルム調", nil, nil, nil, nil,
                ]
            ),
        ] as [(String, [String?])] {
            try select(name)
            try driver.wait("the settings of \(name) are not shown") { names.map { driver.element("detail-\($0)")?.value } == values }
            driver.scrollToVisible(try driver.find(name == "gr.JPG" ? "detail-イメージコントロール" : "detail-画質"), in: driver.window)
            driver.pump(0.2)
            driver.attachScreenshot("settings-\(name)")
        }
        XCTAssertNil(driver.element("filter-露出モード"))
    }

    func testInfoOverlayIsRestored() throws {
        driver = try Driver(defaults: ["infoOverlay": 1]) { fixture in
            try fixture.write("a.NEF") { ($0.width, $0.height, $0.color) = (600, 560, [1, 1, 1]) }
            try fixture.library.userStore.addFolder(FileLocation(volume: "disk", path: ""))
        }
        try driver.waitForNames(["a.NEF"])
        driver.click(try driver.position(of: "a.NEF"), count: 2)
        XCTAssertTrue(try driver.find("info-overlay").value?.hasPrefix("a.NEF\n") == true)
        try driver.wait("the preview is not decoded") { driver.element("viewer")?.value == "600x560" }
        driver.attachScreenshot("info-overlay-bright")
    }

    func testKeysOfUserAreIgnored() throws {
        try launch()
        try select("wide.NEF")
        let number = driver.window.windowNumber
        let postReturn = { @MainActor in
            for type in [NSEvent.EventType.keyDown, .keyUp] {
                let event = NSEvent.keyEvent(
                    with: type, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: number,
                    context: nil, characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36)!
                NSApp.postEvent(event, atStart: false)
            }
        }
        postReturn()
        driver.pump(0.1)
        XCTAssertNil(driver.model.openedID)

        // The menu takes the events from the queue by itself while it is open.
        var isPosted = false
        let observer = NotificationCenter.default.addObserver(forName: NSMenu.didBeginTrackingNotification, object: nil, queue: nil) { _ in
            RunLoop.main.perform(inModes: [.eventTracking]) {
                MainActor.assumeIsolated {
                    guard !isPosted else { return }
                    isPosted = true
                    postReturn()
                }
            }
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        for title in ["ファイル名", "焦点距離", "レーティング", "撮影日時", "ファイル名", "焦点距離"] {
            isPosted = false
            try driver.choose(title, from: "order")
            XCTAssertTrue(isPosted)
            XCTAssertNil(driver.model.openedID, title)
        }
    }

    func testOpenInOtherApplications() throws {
        try launch()
        try select("wide.NEF")
        try driver.menu("写真", "外部エディタで開く")
        XCTAssertEqual(driver.openedFiles.map { $0.urls.map(\.lastPathComponent) }, [["wide.NEF"]])
        XCTAssertNil(driver.openedFiles[0].application)
        try driver.menu("写真", "Finderで表示")
        XCTAssertEqual(driver.revealedFiles.map(\.lastPathComponent), ["wide.NEF"])

        let grid = try driver.grid
        let index = try XCTUnwrap(grid.selectionIndexPaths.first)
        let writer = grid.delegate?.collectionView?(grid, pasteboardWriterForItemAt: index) as? NSURL
        XCTAssertEqual(writer?.lastPathComponent, "wide.NEF")
    }

    func testRevealManyPhotos() throws {
        // The photos are kept because the folder is not registered.
        driver = try Driver { try LargeLibrary.fill($0.library.catalog, $0.library.userStore, count: 230) }
        try driver.wait("the photos are not shown") { !driver.visibleNames.isEmpty }
        try driver.menu("編集", "すべてを選択")
        try driver.wait("the details are not loaded") { !driver.model.selectedPhotos.isEmpty }
        try driver.menu("写真", "Finderで表示")
        XCTAssertEqual(Set(driver.revealedFiles.map(\.lastPathComponent)), Set((0..<230).map { "DSC_\($0).NEF" }))
        driver.fixture.volumes.unmount("disk")
        XCTAssertFalse(try contextMenu(of: "DSC_229.NEF").items.contains { $0.title == "Finderで表示" }, "the photos in the offline volume are revealed")
    }

    // MARK: Menu

    func testMainMenu() throws {
        driver = try Driver { _ in }
        let menu = try XCTUnwrap(NSApp.mainMenu)
        XCTAssertEqual(menu.items.map { $0.submenu?.title }, ["Sift", "ファイル", "編集", "表示", "写真", "ウインドウ", "ヘルプ"])
        XCTAssertEqual(NSApp.servicesMenu?.title, "サービス")
        XCTAssertEqual(NSApp.windowsMenu?.title, "ウインドウ")
        XCTAssertEqual(NSApp.helpMenu?.title, "ヘルプ")

        let items: [(menu: String, title: String, action: Selector?, key: String, modifiers: NSEvent.ModifierFlags)] = [
            ("Sift", "サービス", nil, "", .command),
            ("Sift", "Siftを非表示", #selector(NSApplication.hide(_:)), "h", .command),
            ("Sift", "ほかを非表示", #selector(NSApplication.hideOtherApplications(_:)), "h", [.command, .option]),
            ("Sift", "すべてを表示", #selector(NSApplication.unhideAllApplications(_:)), "", .command),
            ("ウインドウ", "しまう", #selector(NSWindow.performMiniaturize(_:)), "m", .command),
            ("ウインドウ", "拡大/縮小", #selector(NSWindow.performZoom(_:)), "", .command),
            ("ウインドウ", "すべてを手前に移動", #selector(NSApplication.arrangeInFront(_:)), "", .command),
        ]
        for expected in items {
            let submenu = try XCTUnwrap(menu.items.first { $0.submenu?.title == expected.menu }?.submenu)
            let item = try XCTUnwrap(submenu.items.first { $0.title == expected.title }, expected.title)
            if let action = expected.action {
                XCTAssertEqual(item.action, action, expected.title)
            }
            XCTAssertEqual(item.keyEquivalent, expected.key, expected.title)
            XCTAssertEqual(item.keyEquivalentModifierMask, expected.modifiers, expected.title)
        }
    }

    private func contextMenu(of name: String) throws -> NSMenu {
        let point = try driver.position(of: name)
        let event = try XCTUnwrap(
            NSEvent.mouseEvent(
                with: .rightMouseDown, location: point, modifierFlags: [], timestamp: 0, windowNumber: driver.window.windowNumber, context: nil, eventNumber: 0,
                clickCount: 1, pressure: 1))
        return try XCTUnwrap(driver.grid.menu(for: event))
    }

    /// The menu is validated before the details of the photo are loaded.
    func testContextMenuOfUnselectedPhoto() throws {
        try launch()
        let controller = try XCTUnwrap(driver.delegate.windowController)
        for name in ["old.JPG", "wide.NEF"] {
            let menu = try contextMenu(of: name)
            for title in ["外部エディタで開く", "Finderで表示"] {
                let item = try XCTUnwrap(menu.items.first { $0.title == title })
                XCTAssertTrue(controller.validateMenuItem(item), "\(title) of \(name) is disabled")
                XCTAssertTrue(NSApp.sendAction(item.action!, to: controller, from: item))
            }
        }
        XCTAssertEqual(driver.openedFiles.map { $0.urls.map(\.lastPathComponent) }, [["old.JPG"], ["wide.NEF"]])
        XCTAssertEqual(driver.revealedFiles.map(\.lastPathComponent), ["old.JPG", "wide.NEF"])
    }

    func testContextMenu() throws {
        try launch()
        try select("tele.NEF")
        let menu = try contextMenu(of: "old.JPG")
        XCTAssertEqual(menu.items.map(\.title).filter { !$0.isEmpty }, ["写真を開く", "外部エディタで開く", "Finderで表示", "Google Photosにアップロード…", "レーティング", "ラベル"])
        let items = menu.items + menu.items.flatMap { $0.submenu?.items ?? [] }
        XCTAssertEqual(items.filter { !$0.keyEquivalent.isEmpty }.map(\.title), [], "the shortcuts are shown")
        try driver.wait("the photo under the cursor is not selected") { driver.model.selectedPhotos.map(\.name) == ["old.JPG"] }
    }

    func testContextMenuOfOfflinePhoto() throws {
        try launch()
        driver.fixture.volumes.unmount("disk")
        let menu = try contextMenu(of: "old.JPG")
        XCTAssertEqual(menu.items.map(\.title).filter { !$0.isEmpty }, ["写真を開く", "Google Photosにアップロード…", "レーティング", "ラベル"])

        let photoMenu = try XCTUnwrap(NSApp.mainMenu?.items.first { $0.submenu?.title == "写真" }?.submenu)
        for title in ["外部エディタで開く", "Finderで表示"] {
            let item = try XCTUnwrap(photoMenu.items.first { $0.title == title })
            XCTAssertFalse(try XCTUnwrap(driver.delegate.windowController).validateMenuItem(item), "\(title) is enabled")
        }
    }

    func testQuickLook() throws {
        try launch()
        try select("wide.NEF")
        driver.key(" ", code: 49)
        let panel = try XCTUnwrap(QLPreviewPanel.shared())
        try driver.wait("the panel is not shown") { panel.isVisible && (panel.currentPreviewItem?.previewItemURL)??.lastPathComponent == "wide.NEF" }
        driver.key(" ", code: 49)
        try driver.wait("the panel is not closed") { !panel.isVisible }
    }
}
