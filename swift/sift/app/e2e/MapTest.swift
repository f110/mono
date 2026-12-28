import AppKit
import MapKit
import SiftImage
import SiftLibrary
import SiftLibraryTest
import XCTest

/// Shows the photos on the map and the statistics of them.
@MainActor
final class MapTest: ScenarioTestCase {
    // MARK: Map and statistics

    func testMap() throws {
        try launch()
        try driver.choose("位置あり", from: "location")
        try driver.menu("表示", "地図")
        _ = try driver.find("draw-region")
        driver.pump(1)
        driver.attachScreenshot("map")
        let map = try driver.find("map").frame
        let frame = driver.window.convertFromScreen(map)
        let center = NSPoint(x: frame.midX, y: frame.midY)
        try driver.press("draw-region")
        // The photo in Hokkaido is in the upper right of the map which contains both of the photos.
        driver.drag(from: center, to: NSPoint(x: frame.maxX - 10, y: frame.maxY - 80))
        try driver.waitForNames(["tele.NEF"])
        try driver.wait("the region isn't shown in the sidebar") { driver.element("location")?.value == "地図の範囲内" }
        driver.attachScreenshot("region")

        try driver.menu("表示", "地図")
        try driver.press("draw-region")
        try driver.wait("the previous region is not cleared") { driver.model.query.region == nil && driver.model.ids.count == 4 }
        driver.drag(from: center, to: NSPoint(x: frame.minX + 10, y: frame.minY + 10))
        try driver.waitForNames(["wide.NEF"])
        try driver.press("clear-region")
        try driver.waitForNames(["tele.NEF", "wide.NEF", "night.JPG", "old.JPG"])
        XCTAssertEqual(driver.element("location")?.value, "すべて")
    }

    func testMapIsRestored() throws {
        try launch()
        try driver.menu("表示", "地図")
        _ = try driver.find("map")
        driver.pump(0.5)
        let region = MKCoordinateRegion(
            center: CLLocationCoordinate2D(latitude: 43, longitude: 141), span: MKCoordinateSpan(latitudeDelta: 2, longitudeDelta: 2))
        try driver.map.setRegion(region, animated: false)
        driver.pump(0.5)
        let expected = try driver.map.visibleMapRect
        // The error would be accumulated by each launch.
        for _ in 0..<3 {
            driver.relaunch()
            XCTAssertEqual(driver.model.mode, .map)
            _ = try driver.find("map")
            driver.pump(0.5)
            let actual = try driver.map.visibleMapRect
            XCTAssertEqual(actual.midX, expected.midX, accuracy: expected.width * 0.001)
            XCTAssertEqual(actual.midY, expected.midY, accuracy: expected.height * 0.001)
            XCTAssertEqual(actual.width, expected.width, accuracy: expected.width * 0.001)
            XCTAssertEqual(actual.height, expected.height, accuracy: expected.height * 0.001)
        }
        driver.attachScreenshot("restored map")
    }

    func testPositionOfSelectedPhoto() throws {
        try launch()
        for name in ["wide.NEF", "tele.NEF"] {
            try select(name)
            try driver.wait("the position of \(name) is not shown") { driver.element("detail-map")?.value == name }
            driver.pump(1)
            driver.attachScreenshot("position-\(name)")
            XCTAssertTrue(driver.window.frame.contains(try driver.find("detail-map").frame))
        }
        try select("night.JPG")
        XCTAssertNil(driver.element("detail-map"))
    }

    /// Clicks the small map in the inspector and waits until the map shows the position.
    private func openMap(at coordinate: Coordinate) throws {
        let frame = driver.window.convertFromScreen(try driver.find("detail-map").frame)
        driver.click(NSPoint(x: frame.midX, y: frame.midY))
        try driver.wait("the map is not shown") { driver.model.mode == .map && driver.model.openedID == nil }
        try driver.wait("the map doesn't show the position") {
            guard let region = try? driver.map.region else { return false }
            return abs(region.center.latitude - coordinate.latitude) < 0.001 && abs(region.center.longitude - coordinate.longitude) < 0.001
                && region.span.latitudeDelta < 0.1
        }
    }

    func testMapIsOpenedFromInspector() throws {
        let (wide, tele) = (Coordinate(latitude: 35, longitude: 135.77), Coordinate(latitude: 43.06, longitude: 141.35))
        try launch()
        try select("tele.NEF")
        let id = try XCTUnwrap(driver.model.selection.first)
        try select("wide.NEF")
        try openMap(at: wide)
        driver.pump(1)
        driver.attachScreenshot("map from inspector")

        driver.model.selection = [id]
        try driver.wait("the photo is not selected") { driver.model.selectedPhotos.map(\.name) == ["tele.NEF"] }
        try openMap(at: tele)

        try driver.menu("表示", "一覧")
        driver.click(try driver.position(of: "wide.NEF"), count: 2)
        try driver.wait("the photo is not opened") { driver.model.openedID != nil && driver.model.selectedPhotos.map(\.name) == ["wide.NEF"] }
        try openMap(at: wide)
    }

    func testInspectorScrollsOverMap() throws {
        try launch()
        try select("wide.NEF")
        let position = try driver.find("detail-map").frame
        let frame = driver.window.convertFromScreen(position)
        let root = try XCTUnwrap(driver.window.contentView?.superview)
        let view = try XCTUnwrap(root.hitTest(NSPoint(x: frame.midX, y: frame.midY)))
        let event = try XCTUnwrap(CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: -30, wheel2: 0, wheel3: 0))
        view.scrollWheel(with: try XCTUnwrap(NSEvent(cgEvent: event)))
        try driver.wait("the inspector doesn't scroll") { driver.element("detail-map").map { $0.frame.minY > position.minY } == true }
    }

    /// Launches the application and shows the map of the small photos which were taken in each position.
    private func launchMap(_ positions: [(coordinate: Coordinate, count: Int)]) throws {
        driver = try Driver { fixture in
            for (position, (coordinate, count)) in positions.enumerated() {
                for index in 0..<count {
                    try fixture.write("\(position)-\(index).NEF") {
                        ($0.width, $0.height, $0.seed, $0.coordinate) = (60, 40, UInt8(position * 128 + index), coordinate)
                    }
                }
            }
            try fixture.library.userStore.addFolder(FileLocation(volume: "disk", path: ""))
        }
        let count = positions.map(\.count).reduce(0, +)
        try driver.wait("the photos are not imported") { driver.model.progress == .idle && driver.model.ids.count == count }
        try driver.menu("表示", "地図")
    }

    /// Clicks the marker whose title has the suffix until the photos are selected because the click may only zoom the map.
    private func clickMarker(_ title: String, until condition: () -> Bool) throws {
        try driver.wait("the photos of \(title) are not selected") {
            if let marker = driver.element("map")?.first(where: { $0.label?.hasSuffix(title) == true }) {
                let frame = driver.window.convertFromScreen(marker.frame)
                driver.click(NSPoint(x: frame.midX, y: frame.midY))
                driver.pump(0.5)
            }
            return condition()
        }
    }

    func testPhotosAtSamePosition() throws {
        try launchMap([(Coordinate(latitude: 35, longitude: 135.77), 100), (Coordinate(latitude: 43.06, longitude: 141.35), 3)])
        try clickMarker("3枚") { driver.model.selection.count == 3 }
        try clickMarker("100枚") { driver.model.selection.count == 100 }
        try driver.wait("the inspector doesn't show the photos") { driver.element("selection-count")?.value == "100枚を選択" }
        driver.attachScreenshot("same position")
    }

    /// The markers overlap each other even if the map is zoomed to the limit.
    func testPhotosAtNearPosition() throws {
        try launchMap([(Coordinate(latitude: 35, longitude: 135.77), 1), (Coordinate(latitude: 35, longitude: 135.77001), 1)])
        // The title of the cluster is the one of the photo in it.
        try clickMarker("枚") { driver.model.selection.count == 2 }
    }

    func testStatistics() throws {
        try launch()
        try driver.menu("表示", "統計")
        _ = try driver.find("histogram-focalLength")
        _ = try driver.find("histogram-lens")
        driver.pump(0.5)
        driver.attachScreenshot("statistics")
    }

    /// The labels of the axis are not the elements of the accessibility, so that they are found in the image.
    func testNamesOfLensesAreNextToBars() throws {
        driver = try Driver { try LargeLibrary.fill($0.library.catalog, $0.library.userStore, count: 230) }
        try driver.menu("表示", "統計")
        let chart = try driver.find("histogram-lens")
        driver.pump(0.5)
        driver.attachScreenshot("lenses")
        for name in ["NIKKOR Z 180-600mm f/5.6-6.3 VR", "NIKKOR Z 24-70mm f/2.8 S", "NIKKOR Z 35mm f/1.8 S", "NIKKOR Z 50mm f/1.8 S"] {
            let row = try XCTUnwrap(chart.first { $0.label == name }, name).frame
            let names = NSRect(x: row.minX - 150, y: row.minY, width: 100, height: row.height)
            XCTAssertTrue(try driver.isDrawn(in: names.insetBy(dx: 0, dy: row.height / 2 - 1)), "\(name) is not at the center of the bar")
            XCTAssertFalse(try driver.isDrawn(in: names.offsetBy(dx: 0, dy: row.height / 2).insetBy(dx: 0, dy: row.height / 2 - 1)), "\(name) is between the bars")
        }
    }
}
