import Foundation
import SiftLibrary
import SiftLibraryTest
import XCTest

/// Measures the response of the queries with 100,000 photos. The goal is 100 ms for the search and the search in the region.
final class BenchmarkTest: XCTestCase {
    private static let count = 100_000
    nonisolated(unsafe) private static var directory: URL!
    nonisolated(unsafe) private static var catalog: Catalog!

    override class func setUp() {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("sift-benchmark-\(UUID().uuidString)")
        try! FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let userPath = directory.appendingPathComponent("user.sqlite").path
        let userStore = try! UserStore(path: userPath)
        catalog = try! Catalog(path: directory.appendingPathComponent("catalog.sqlite").path, userPath: userPath)
        try! LargeLibrary.fill(catalog, userStore, count: count)
    }

    override class func tearDown() {
        catalog = nil
        try? FileManager.default.removeItem(at: directory)
    }

    /// Returns the median of the time.
    private func measureMedian(_ name: String, limit: Duration = .milliseconds(100), _ body: () throws -> Int) throws {
        var result = 0
        let times = try (0..<7).map { _ in try ContinuousClock().measure { result = try body() } }.sorted()
        print("\(name): \(times[3]) (max \(times[6])), \(result) results")
        XCTAssertGreaterThan(result, 0, name)
        XCTAssertLessThan(times[3], limit, name)
    }

    func testSearch() throws {
        let catalog = Self.catalog!
        try measureMedian("all") { try catalog.search(SearchQuery()).count }

        var sunset = SearchQuery()
        sunset.region = Region(south: 34, north: 36, west: 134, east: 137)
        sunset.ranges = [.sunAltitude: Bounds(min: -5, max: 10), .timeOfDay: Bounds(min: 16 * 60, max: 20 * 60)]
        try measureMedian("region and sun") { try catalog.search(sunset).count }

        var panning = SearchQuery()
        panning.ranges = [.shutterSpeed: Bounds(min: 1.0 / 125, max: 1.0 / 8), .focalLength: Bounds(min: 180, max: 600)]
        panning.facets = [.rating: ["2", "4"], .body: ["NIKON Z 8"]]
        try measureMedian("shutter speed, focal length, rating and body") { try catalog.search(panning).count }

        var text = SearchQuery()
        text.text = "京都 旅行"
        text.facets = [.lens: ["NIKKOR Z 24-70mm f/2.8 S"]]
        try measureMedian("text and lens") { try catalog.search(text, order: PhotoOrder(key: .fileName, ascending: true)).count }

        var tag = SearchQuery()
        tag.tags = [.init(name: "点数", kind: .number, bounds: Bounds(min: 50))]
        tag.ranges = [.iso: Bounds(min: 400)]
        try measureMedian("tag and ISO") { try catalog.search(tag).count }
    }

    func testGroups() throws {
        let catalog = Self.catalog!
        for key in PhotoOrder.Key.allCases where key.isGroupable {
            try measureMedian("groups by \(key.rawValue)") { try catalog.groups(SearchQuery(), order: PhotoOrder(key: key)).count }
        }
    }

    func testMap() throws {
        let catalog = Self.catalog!
        let japan = Region(south: 28, north: 46, west: 128, east: 146)
        try measureMedian("map of all photos") { try catalog.mapCells(SearchQuery(), region: japan, cellSize: 0.5).count }
        let kansai = Region(south: 34, north: 36, west: 134, east: 137)
        try measureMedian("map of the area") { try catalog.mapCells(SearchQuery(), region: kansai, cellSize: 0.05).count }
    }

    func testFacets() throws {
        let catalog = Self.catalog!
        for facet in Facet.allCases {
            try measureMedian("facet \(facet.rawValue)") { try catalog.values(of: facet, in: SearchQuery()).count }
        }
        try measureMedian("months") { try catalog.months(in: SearchQuery()).count }
    }

    func testPhotos() throws {
        let catalog = Self.catalog!
        let ids = Array(try catalog.search(SearchQuery()).prefix(100))
        try measureMedian("details of 100 photos", limit: .milliseconds(16)) { try catalog.photos(ids).count }
    }

    func testCommonValues() throws {
        let catalog = Self.catalog!
        let ids = try catalog.search(SearchQuery())
        try measureMedian("common values of all photos", limit: .milliseconds(500)) {
            _ = try catalog.commonValues(of: ids)
            return ids.count
        }
    }
}
