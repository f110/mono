import AppKit
import SiftLibrary
import SiftLibraryTest
import SiftXMP
import XCTest

/// Measures the response of the window with 100,000 photos.
@MainActor
final class PerformanceTest: ScenarioTestCase {
    private static let count = 100_000

    private func launchLargeLibrary() throws {
        driver = try Driver { fixture in
            let hashes = try LargeLibrary.storeThumbnails(fixture.library.thumbnails, count: 100)
            try LargeLibrary.fill(fixture.library.catalog, fixture.library.userStore, count: Self.count, contentHashes: hashes)
            try fixture.library.userStore.addFolder(FileLocation(volume: "disk", path: ""))
            // The photos are kept because the volume is offline.
            fixture.volumes.unmount("disk")
        }
        try driver.wait("the photos are not shown") { driver.model.ids.count == Self.count && isLoaded }
    }

    private var isLoaded: Bool {
        let items = (try? driver.grid.visibleItems()) ?? []
        return !items.isEmpty && items.allSatisfy { $0.view.accessibilityValue() as? String == "loaded" }
    }

    private func report(_ name: String, _ times: [Duration], limit: Duration) {
        let times = times.sorted()
        let percentile = times[times.count * 95 / 100]
        print("\(name): median \(times[times.count / 2]), 95% \(percentile), max \(times.last!)")
        XCTAssertLessThan(percentile, limit, name)
    }

    func testScroll() throws {
        try launchLargeLibrary()
        let grid = try driver.grid
        let scrollView = try XCTUnwrap(grid.enclosingScrollView)
        for (name, distance, isGrouped) in [
            ("scroll", 60.0, false), ("fast scroll", 1500, false), ("scroll of groups", 60, true), ("fast scroll of groups", 1500, true),
        ] {
            driver.model.isGrouped = isGrouped
            try driver.wait("the grouping doesn't change") { driver.model.groups.isEmpty != isGrouped }
            driver.pump(0.2)
            let times = (0..<200).map { _ in
                let time = ContinuousClock().measure {
                    scrollView.contentView.scroll(to: NSPoint(x: 0, y: scrollView.contentView.bounds.minY + distance))
                    scrollView.reflectScrolledClipView(scrollView.contentView)
                    driver.window.contentView!.layoutSubtreeIfNeeded()
                    driver.window.displayIfNeeded()
                    CATransaction.flush()
                }
                driver.pump(0.008)
                return time
            }
            report(name, times, limit: .milliseconds(16))
        }
        let time = try ContinuousClock().measure { try driver.wait("the thumbnails are not loaded") { isLoaded } }
        print("thumbnails after scroll: \(time)")
    }

    func testSearch() throws {
        try launchLargeLibrary()
        let queries: [(inout SearchQuery) -> Void] = [
            { $0.ranges[.focalLength] = Bounds(min: 400) }, { $0.text = "京都" }, { $0.facets[.body] = ["NIKON Z 8"] }, { $0 = SearchQuery() },
        ]
        let times = try (0..<20).map { index in
            let ids = driver.model.ids
            return try ContinuousClock().measure {
                queries[index % queries.count](&driver.model.query)
                try driver.wait("the result doesn't change") { driver.model.ids != ids }
            }
        }
        report("search", times, limit: .milliseconds(100))
    }

    func testOpenNextPhoto() throws {
        try launchLargeLibrary()
        try driver.click(driver.position(of: try XCTUnwrap(driver.visibleNames.first)), count: 2)
        var name = try driver.find("viewer").label
        let times = try (0..<40).map { _ in
            let time = try ContinuousClock().measure {
                driver.arrow(NSRightArrowFunctionKey, code: 124, wait: 0)
                try driver.wait("the next photo is not shown") {
                    let view = driver.window.firstResponder as? NSView
                    return view?.accessibilityLabel() != name && view?.accessibilityValue() as? String != "loading"
                }
            }
            name = (driver.window.firstResponder as? NSView)?.accessibilityLabel()
            return time
        }
        report("next photo", times, limit: .milliseconds(60))
    }

    func testEditAllPhotos() throws {
        try launchLargeLibrary()
        driver.model.selection = Set(driver.model.ids)
        let clock = ContinuousClock()
        var stalls: [Duration] = []
        func measureStall(_ body: () -> Void) {
            let time = clock.measure(body)
            stalls.append(time)
        }
        var query = SearchQuery()
        query.facets[.rating] = ["4"]
        query.tags = [.init(name: "点数", kind: .number, bounds: Bounds(min: 4))]
        let initialCount = try driver.model.library.catalog.count(query)
        func waitForCount(_ expected: Int) throws {
            let deadline = Date().addingTimeInterval(60)
            var checkedAt = clock.now
            while Date() < deadline {
                measureStall { driver.pump(0) }
                guard clock.now - checkedAt > .milliseconds(500) else { continue }
                checkedAt = clock.now
                if try driver.model.library.catalog.count(query) == expected { break }
            }
            XCTAssertEqual(try driver.model.library.catalog.count(query), expected)
        }
        measureStall { driver.model.edit(SidecarEdit(rating: 4)) }
        measureStall { driver.model.setTag(name: "点数", value: .number(4)) }
        try waitForCount(Self.count)
        for _ in 0..<2 {
            measureStall { driver.key("z", modifiers: .command) }
        }
        try waitForCount(initialCount)
        print("edit: the longest stall \(stalls.max()!), \(stalls.sorted().suffix(8))")
        XCTAssertLessThan(try XCTUnwrap(stalls.max()), .milliseconds(500))
    }

    func testMap() throws {
        try launchLargeLibrary()
        try driver.menu("表示", "地図")
        let time = try ContinuousClock().measure {
            try driver.wait("the photos are not on the map") { driver.element("map")?.first { $0.label?.hasSuffix("枚") == true } != nil }
        }
        print("map: \(time)")
        driver.pump(1)
        driver.attachScreenshot("heat map")
    }
}
