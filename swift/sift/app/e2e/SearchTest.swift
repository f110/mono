import AppKit
import SiftLibrary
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
        driver.model.removeAlbum(album)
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
