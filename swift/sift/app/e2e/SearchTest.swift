import AppKit
import SiftLibrary
import SiftXMP
import XCTest

/// Narrows the photos by the conditions.
@MainActor
final class SearchTest: ScenarioTestCase {
    func testTextSearch() throws {
        try launch()
        try driver.input("京都", to: "search")
        try driver.waitForNames(["wide.NEF"])
        try driver.input("", to: "search")
        try driver.waitForNames(["tele.NEF", "wide.NEF", "night.JPG", "old.JPG"])
    }

    func testNoPhotoMatches() throws {
        try launch()
        XCTAssertNil(driver.element("empty-title"))
        try driver.input("存在しない", to: "search")
        try driver.wait("the reason is not shown") { driver.element("empty-title")?.value == "検索条件に合う写真がありません" }
        XCTAssertNil(driver.element("empty-add-folder"))
        driver.pump(0.3)
        driver.attachScreenshot("no-match")
        try driver.press("clear-conditions")
        try driver.waitForNames(["tele.NEF", "wide.NEF", "night.JPG", "old.JPG"])
        try driver.wait("the reason remains") { driver.element("empty-title") == nil }
    }

    func testRangeSearch() throws {
        try launch()
        try driver.input("400", to: "focalLength-min")
        try driver.waitForNames(["tele.NEF"])
        try driver.press("source-all")
        try driver.waitForNames(["tele.NEF", "wide.NEF", "night.JPG", "old.JPG"])
        XCTAssertEqual(try driver.find("focalLength-min").value, "")

        try driver.input("1/30", to: "shutterSpeed-min")
        try driver.waitForNames(["tele.NEF"])
        try driver.press("source-all")
        try driver.input("2025", to: "capturedAt-max")
        try driver.waitForNames(["night.JPG", "old.JPG"])
        try driver.press("source-all")
        try driver.input("22:00", to: "timeOfDay-min")
        try driver.input("7:00", to: "timeOfDay-max")
        try driver.waitForNames(["wide.NEF", "night.JPG", "old.JPG"])
    }

    func testCalendar() throws {
        try launch()
        try driver.input("2025/06/15", to: "capturedAt-min")
        try driver.waitForNames(["tele.NEF", "wide.NEF"])
        try driver.press("capturedAt-calendar")
        // The calendar shows the month of the text.
        try driver.clickCalendar(day: 1) { driver.model.query.ranges[.capturedAt]?.max != nil }
        try driver.waitForNames(["night.JPG"])
        XCTAssertEqual(try driver.find("capturedAt-min").value, "2025/06/01")
        XCTAssertEqual(try driver.find("capturedAt-max").value, "2025/06/01")
        XCTAssertEqual(
            try driver.find("capturedAt-min").frame.midY, try driver.find("capturedAt-calendar").frame.midY, accuracy: 4, "the row is wrapped")
        driver.attachScreenshot("calendar")
        try driver.clickCalendar(day: 20, modifiers: .shift) { driver.element("capturedAt-max")?.value == "2025/06/20" }
        XCTAssertEqual(try driver.find("capturedAt-min").value, "2025/06/01")

        try driver.input("2026", to: "capturedAt-max")
        try driver.waitForNames(["tele.NEF", "wide.NEF", "night.JPG"])
        XCTAssertEqual(try driver.find("capturedAt-min").value, "2025/06/01")
    }

    /// The conditions are shown above the photos. The folder isn't one of them because it is the source of the photos.
    func testConditionBar() throws {
        try launch()
        XCTAssertNil(driver.element("conditions"))
        try driver.press("folder-trip")
        try driver.waitForNames(["tele.NEF", "wide.NEF"])
        XCTAssertNil(driver.element("conditions"))

        try driver.input("400", to: "focalLength-min")
        try driver.input("tele", to: "search")
        try driver.waitForNames(["tele.NEF"])
        XCTAssertEqual(try driver.find("conditions").value, "「tele」  ·  焦点距離: 400 mm–")
        driver.pump(0.3)
        driver.attachScreenshot("conditions")
        let bar = driver.window.convertFromScreen(try driver.find("conditions").frame)
        let photo = try XCTUnwrap(driver.grid.visibleItems().first?.view)
        XCTAssertGreaterThanOrEqual(bar.minY, photo.convert(photo.bounds, to: nil).maxY, "the photo is under the bar")
        let scrollView = try XCTUnwrap(driver.grid.enclosingScrollView)
        let button = driver.window.convertFromScreen(try driver.find("clear-conditions").frame)
        XCTAssertEqual(button.maxX, scrollView.convert(scrollView.bounds, to: nil).maxX, accuracy: 20, "the button is not at the right end")

        try driver.menu("表示", "地図")
        try driver.wait("the bar is shown over the map") { driver.element("conditions") == nil }
        try driver.menu("表示", "一覧")
        driver.click(try driver.position(of: "tele.NEF"), count: 2)
        try driver.wait("the bar is shown over the photo") { driver.element("viewer") != nil && driver.element("conditions") == nil }
        driver.key("\u{1b}", code: 53)

        try driver.press("clear-conditions")
        try driver.waitForNames(["tele.NEF", "wide.NEF"])
        try driver.wait("the bar remains") { driver.element("conditions") == nil }
        XCTAssertEqual(try driver.find("focalLength-min").value, "")
        XCTAssertEqual(try driver.find("search").value ?? "", "")
        let first = try XCTUnwrap(driver.grid.visibleItems().first?.view)
        XCTAssertLessThanOrEqual(first.convert(first.bounds, to: nil).maxY, driver.window.contentLayoutRect.maxY, "the photo is under the toolbar")
    }

    /// The folder isn't the condition of the search, so that it doesn't change the title.
    func testWindowTitle() throws {
        func waitForTitle(_ title: String, line: UInt = #line) throws {
            try driver.wait("the title is not \(title)", timeout: 5, line: line) { driver.window.title == title }
        }
        try launch()
        XCTAssertEqual(driver.window.title, "Sift")
        try driver.press("folder-trip")
        try driver.waitForNames(["tele.NEF", "wide.NEF"])
        try select("tele.NEF")
        driver.pump(0.3)
        XCTAssertEqual(driver.window.title, "Sift")
        driver.click(try driver.position(of: "tele.NEF"), count: 2)
        try waitForTitle("tele.NEF")
        driver.key("\u{1b}", code: 53)
        try waitForTitle("Sift")

        driver.model.selection = []
        try driver.input("24", to: "focalLength-min")
        try driver.input("NEF", to: "search")
        try waitForTitle("「NEF」  ·  焦点距離: 24 mm–")
        try driver.waitForNames(["tele.NEF", "wide.NEF"])
        try select("tele.NEF")
        try waitForTitle("「NEF」  ·  焦点距離: 24 mm– - tele.NEF")
        driver.pump(0.3)
        driver.attachScreenshot("title-search")
        driver.click(try driver.position(of: "wide.NEF"), modifiers: .command)
        try waitForTitle("「NEF」  ·  焦点距離: 24 mm–")

        driver.click(try driver.position(of: "tele.NEF"), count: 2)
        try waitForTitle("tele.NEF")
        driver.pump(0.3)
        driver.attachScreenshot("title-viewer")
        driver.arrow(NSRightArrowFunctionKey, code: 124)
        try waitForTitle("wide.NEF")
        driver.key("\u{1b}", code: 53)
        try waitForTitle("「NEF」  ·  焦点距離: 24 mm– - wide.NEF")

        try driver.press("clear-conditions")
        try waitForTitle("Sift")
    }

    /// The text which isn't applied yet would become the condition when the field loses the focus.
    func testUnfinishedInputIsDiscardedWithConditions() throws {
        try launch()
        driver.model.saveAlbum(name: "all")
        for button in ["clear-conditions", "source-all", "album-all"] {
            try driver.input("tele", to: "search")
            try driver.waitForNames(["tele.NEF"])
            try driver.input("300", to: "focalLength-min", submits: false)
            XCTAssertTrue(driver.model.query.ranges.isEmpty)
            try driver.press(button)
            try driver.waitForNames(["tele.NEF", "wide.NEF", "night.JPG", "old.JPG"])
            XCTAssertEqual(try driver.find("focalLength-min").value ?? "", "", button)
            driver.click(try driver.position(of: "wide.NEF"))
            driver.pump(0.3)
            XCTAssertTrue(driver.model.query.isEmpty, button)
        }

        driver.model.query.tags = [.init(name: "点数", kind: .number), .init(name: "作品", kind: .number, bounds: Bounds(min: 1))]
        try driver.waitForNames([])
        try driver.input("300", to: "tag-点数-min", submits: false)
        try driver.press("clear-conditions")
        try driver.waitForNames(["tele.NEF", "wide.NEF", "night.JPG", "old.JPG"])
        driver.click(try driver.position(of: "wide.NEF"))
        driver.pump(0.3)
        XCTAssertTrue(driver.model.query.isEmpty)
    }

    func testFacetSearch() throws {
        try launch()
        try driver.press("facet-body-NIKON Z 8")
        try driver.waitForNames(["night.JPG"])
        XCTAssertTrue(try driver.find("facet-body-NIKON Z 8").isOn)
        try driver.press("facet-body-NIKON Z 9")
        try driver.waitForNames(["tele.NEF", "wide.NEF", "night.JPG", "old.JPG"])
        try driver.press("facet-body-NIKON Z 8")
        try driver.press("facet-lens-Nikkor Z 600mm f/4 TC VR S")
        try driver.waitForNames(["tele.NEF"])
    }

    func testHierarchicalKeywords() throws {
        try launch()
        for (name, keywords) in [("wide.NEF", ["旅行|京都|東寺"]), ("tele.NEF", ["旅行|札幌"]), ("night.JPG", ["夜景"])] {
            try select(name)
            driver.model.edit(SidecarEdit(addedKeywords: keywords))
        }
        try driver.wait("the photos of the parent are not counted") { driver.element("facet-keyword-旅行")?.label == "旅行 2" }
        _ = try driver.find("facet-keyword-夜景")
        XCTAssertNil(driver.element("facet-keyword-旅行|京都"), "the children are shown before the parent is expanded")
        XCTAssertNil(driver.element("expand-keyword-夜景"))

        try driver.press("expand-keyword-旅行")
        XCTAssertEqual(try driver.find("facet-keyword-旅行|京都").label, "京都 1")
        XCTAssertNil(driver.element("facet-keyword-旅行|京都|東寺"))
        try driver.press("expand-keyword-旅行|京都")
        driver.scrollToVisible(try driver.find("facet-keyword-旅行|京都|東寺"), in: driver.window)
        driver.pump(0.3)
        driver.attachScreenshot("keywords")
        try driver.press("facet-keyword-旅行")
        try driver.waitForNames(["tele.NEF", "wide.NEF"])
        XCTAssertEqual(try driver.find("conditions").value, "キーワード: 旅行")
        try driver.press("facet-keyword-旅行")
        try driver.press("facet-keyword-旅行|札幌")
        try driver.waitForNames(["tele.NEF"])
        XCTAssertEqual(try driver.find("conditions").value, "キーワード: 旅行 › 札幌")
        XCTAssertTrue(try driver.find("facet-keyword-旅行").isMixed)
        XCTAssertFalse(try driver.find("facet-keyword-旅行|京都").isMixed)
        driver.attachScreenshot("keyword-mixed")

        try driver.press("expand-keyword-旅行")
        try driver.wait("the parent isn't collapsed") { driver.element("facet-keyword-旅行|京都") == nil }
        // The selected keyword is shown even if its parents were collapsed or no photo has it.
        for keyword in ["旅行|京都|東寺", "旅行|奈良|東大寺"] {
            driver.model.query.facets[.keyword] = [keyword]
            try driver.wait("\(keyword) is not shown") { driver.element("facet-keyword-\(keyword)")?.isOn == true }
            XCTAssertTrue(try driver.find("facet-keyword-旅行").isMixed)
        }
    }

    func testPeriods() throws {
        try launch()
        XCTAssertEqual(try driver.find("period-2026").label, "2026年 2")
        XCTAssertEqual(try driver.find("period-2026/06").label, "6月 1")
        XCTAssertEqual(try driver.find("period-2026/01").label, "1月 1")
        XCTAssertEqual(try driver.find("period-2025").label, "2025年 1")
        XCTAssertNil(driver.element("period-2025/06"), "the year other than the latest is expanded")
        driver.pump(0.3)
        driver.attachScreenshot("periods")

        try driver.press("period-2025")
        try driver.waitForNames(["night.JPG"])
        XCTAssertTrue(try driver.find("period-2025").isOn)
        XCTAssertEqual(try driver.find("capturedAt-min").value, "2025/01/01")
        XCTAssertEqual(try driver.find("capturedAt-max").value, "2025/12/31")
        XCTAssertEqual(try driver.find("conditions").value, "日付: 2025/01/01–2025/12/31")
        XCTAssertEqual(try driver.find("period-2026").label, "2026年 2", "the other years are not counted")

        try driver.press("expand-period-2025")
        try driver.press("period-2025/06")
        try driver.wait("the month isn't selected") { driver.element("capturedAt-max")?.value == "2025/06/30" }
        XCTAssertEqual(try driver.find("capturedAt-min").value, "2025/06/01")
        XCTAssertTrue(try driver.find("period-2025").isMixed)
        XCTAssertFalse(try driver.find("period-2026").isMixed)
        driver.attachScreenshot("period-mixed")
        // The mixed year is selected by the click instead of the month.
        let year = driver.window.convertFromScreen(try driver.find("period-2025").frame)
        driver.click(NSPoint(x: year.minX + 7, y: year.midY))
        try driver.wait("the year isn't selected") { driver.element("capturedAt-max")?.value == "2025/12/31" }
        XCTAssertTrue(try driver.find("period-2025").isOn)
        try driver.press("period-2025/06")
        try driver.wait("the month isn't selected again") { driver.element("capturedAt-max")?.value == "2025/06/30" }
        try driver.press("period-2025/06")
        try driver.waitForNames(["tele.NEF", "wide.NEF", "night.JPG", "old.JPG"])
        XCTAssertTrue(driver.model.query.isEmpty)

        try driver.press("expand-period-2026")
        try driver.wait("the latest year isn't collapsed") { driver.element("period-2026/06") == nil }
        // The selected month is shown even if its year was collapsed or no photo was taken in it.
        for period in ["2026/06", "2024/06", "2023/02"] {
            try driver.input(period, to: "capturedAt-min")
            try driver.input(period, to: "capturedAt-max")
            try driver.wait("\(period) is not shown") { driver.element("period-\(period)")?.isOn == true }
        }
        XCTAssertEqual(try driver.find("period-2023").label, "2023年 0")
    }

    /// The arrow is turned by the click, but the same position has to respond again.
    func testArrowRespondsToRepeatedClicks() throws {
        try launch()
        let arrow = driver.window.convertFromScreen(try driver.find("expand-period-2026").frame)
        for (x, y) in [(0.0, 0.0), (-8, -12), (8, 12)] {
            for isExpanded in [false, true, false, true] {
                driver.click(NSPoint(x: arrow.midX + x, y: arrow.midY + y))
                try driver.wait("the click at (\(x), \(y)) is ignored", timeout: 2) { (driver.element("period-2026/06") != nil) == isExpanded }
            }
        }
        XCTAssertTrue(driver.model.query.isEmpty, "the click on the arrow selects the year")
        driver.pump(0.3)
        driver.attachScreenshot("arrow")
    }

    /// Some software writes the year 1 when the date is unknown. It can't be input as the range of the date.
    func testPeriodOutOfRangeIsNotShown() throws {
        try launch()
        try driver.fixture.write("home/unknown.JPG") {
            $0.color = [0.5, 0.5, 0.5]
            $0.dateTime = "0001:01:01 00:00:00"
        }
        try driver.waitForNames(["tele.NEF", "wide.NEF", "night.JPG", "old.JPG", "unknown.JPG"])
        try driver.wait("the photo isn't counted") { driver.element("facet-rating-0")?.label == "レーティングなし 5" }
        _ = try driver.find("period-2024")
        XCTAssertNil(driver.element("period-0001"))
    }

    func testFilterByValueOfPhoto() throws {
        try launch()
        try select("wide.NEF")
        try driver.press("filter-日時")
        try driver.waitForNames(["wide.NEF"])
        XCTAssertEqual(try driver.find("capturedAt-min").value, "2026/01/01")
        XCTAssertEqual(try driver.find("capturedAt-max").value, "2026/01/01")
        driver.attachScreenshot("filter")
        try driver.press("filter-ボディ")
        try driver.press("filter-日時")
        try driver.waitForNames(["tele.NEF", "wide.NEF", "old.JPG"])
        XCTAssertEqual(driver.model.selectedPhotos.map(\.name), ["wide.NEF"])
        try driver.press("filter-ボディ")

        driver.model.edit(SidecarEdit(addedKeywords: ["旅行"]))
        driver.model.setTag(name: "点数", value: .number(80))
        driver.model.setTag(name: "現像日", value: .date(1_767_225_600))
        for name in ["日時", "ボディ", "レンズ", "焦点距離", "絞り", "シャッター", "ISO", "地名", "太陽の高度", "太陽の方位", "tag-点数", "tag-現像日"] {
            try driver.press("filter-\(name)")
            try driver.wait("\(name) doesn't change the condition") { !driver.model.query.isEmpty }
            try driver.wait("\(name) excludes the photo itself") { driver.visibleNames.contains("wide.NEF") }
            if ["レンズ", "焦点距離", "地名", "太陽の方位", "tag-点数", "tag-現像日"].contains(name) {
                try driver.waitForNames(["wide.NEF"])
            }
            try driver.press("filter-\(name)")
            XCTAssertTrue(driver.model.query.isEmpty, name)
            try driver.waitForNames(["tele.NEF", "wide.NEF", "night.JPG", "old.JPG"])
        }
        try driver.chooseFromContextMenu("「旅行」で絞り込む", of: "keyword-旅行")
        try driver.waitForNames(["wide.NEF"])
        try driver.chooseFromContextMenu("「旅行」の絞り込みを解除", of: "keyword-旅行")
        try driver.waitForNames(["tele.NEF", "wide.NEF", "night.JPG", "old.JPG"])
        XCTAssertNil(driver.element("filter-名前"))
    }

    func testFilterByPlaceWhileSearching() throws {
        try launch()
        try driver.input("wide", to: "search")
        try driver.waitForNames(["wide.NEF"])
        try select("wide.NEF")
        try driver.menu("編集", "検索")
        try driver.press("filter-地名")
        try driver.wait("the place isn't shown in the search field") { driver.element("search")?.value?.contains("京都") == true }
        try driver.press("filter-地名")
        try driver.wait("the place remains in the search field") { driver.element("search")?.value == "wide" }
    }

    /// The text which is input matches a part of the value unlike the value of the photo.
    func testFilterByTextTag() throws {
        try launch()
        for (name, value) in [("tele.NEF", "初夏"), ("wide.NEF", "夏")] {
            try select(name)
            driver.model.setTag(name: "季節", value: .text(value))
        }
        try driver.press("filter-tag-季節")
        try driver.waitForNames(["wide.NEF"])
        XCTAssertEqual(try driver.find("tag-季節").value, "夏")
        try driver.input("初", to: "tag-季節")
        try driver.waitForNames(["tele.NEF"])
        try driver.input("夏", to: "tag-季節")
        try driver.waitForNames(["tele.NEF", "wide.NEF"])
        try select("wide.NEF")
        try driver.press("filter-tag-季節")
        try driver.waitForNames(["wide.NEF"])
        try driver.press("filter-tag-季節")
        try driver.waitForNames(["tele.NEF", "wide.NEF", "night.JPG", "old.JPG"])
    }

    func testFolderAndLocation() throws {
        try launch()
        try driver.press("folder-home")
        try driver.waitForNames(["night.JPG", "old.JPG"])
        try driver.press("source-all")
        try driver.choose("位置なし", from: "location")
        try driver.waitForNames(["night.JPG", "old.JPG"])
    }

    func testSmartAlbum() throws {
        try launch()
        try driver.input("400", to: "focalLength-min")
        try driver.waitForNames(["tele.NEF"])
        try driver.menu("ファイル", "スマートアルバムとして保存…")
        try driver.input("超望遠", to: "album-name", submits: false)
        try driver.press("save-album-ok")
        let album = try driver.find("album-超望遠")
        try driver.press("source-all")
        try driver.waitForNames(["tele.NEF", "wide.NEF", "night.JPG", "old.JPG"])
        XCTAssertTrue(album.press())
        try driver.waitForNames(["tele.NEF"])
    }

    func testEditSmartAlbum() throws {
        try launch()
        driver.model.saveAlbum(name: "旧名")
        _ = try driver.find("album-旧名")
        let album = try XCTUnwrap(driver.model.albums.first)
        driver.model.renameAlbum(album, name: "新名")
        _ = try driver.find("album-新名")
        XCTAssertNil(driver.element("album-旧名"))

        try driver.chooseFromContextMenu("削除", of: "album-新名")
        let text = try driver.answerAlert("キャンセル")
        XCTAssertTrue(text.contains("「新名」"), text)
        XCTAssertNotNil(driver.element("album-新名"))

        try driver.chooseFromContextMenu("削除", of: "album-新名")
        _ = try driver.answerAlert("削除")
        try driver.wait("the album isn't removed") { driver.element("album-新名") == nil }
    }

    func testTagValue() throws {
        try launch()
        for (name, value) in [("wide.NEF", 80.0), ("tele.NEF", 40)] {
            try select(name)
            driver.model.setTag(name: "点数", value: .number(value))
        }
        try driver.choose("点数", from: "add-tag-condition")
        try driver.waitForNames(["tele.NEF", "wide.NEF"])
        try driver.input("60", to: "tag-点数-min")
        try driver.waitForNames(["wide.NEF"])
    }

    func testTagsOfSameName() throws {
        try launch()
        for (name, value) in [("wide.NEF", TagValue.text("海")), ("tele.NEF", .number(40))] {
            try select(name)
            driver.model.setTag(name: "作品", value: value)
        }
        for (title, name) in [("作品 (文字列)", "wide.NEF"), ("作品 (数値)", "tele.NEF")] {
            try driver.choose(title, from: "add-tag-condition")
            try driver.waitForNames([name])
            try driver.press("source-all")
        }
    }
}
