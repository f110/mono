import Foundation
import SiftImage
import SiftXMP
import XCTest

@testable import SiftLibrary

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
        try! fill(catalog, userStore)
    }

    override class func tearDown() {
        catalog = nil
        try? FileManager.default.removeItem(at: directory)
    }

    private static func fill(_ catalog: Catalog, _ userStore: UserStore) throws {
        let lenses = ["NIKKOR Z 24-70mm f/2.8 S", "NIKKOR Z 180-600mm f/5.6-6.3 VR", "NIKKOR Z 50mm f/1.8 S", "NIKKOR Z 35mm f/1.8 S"]
        let focalLengths = [24.0, 35, 50, 70, 180, 400, 600]
        let places = ["日本 京都府 京都市東山区 清水一丁目", "日本 東京都 千代田区 丸の内一丁目", "日本 北海道 札幌市中央区 大通西一丁目"]
        try userStore.database.transaction {
            for index in 0..<count {
                _ = try userStore.fileID(at: FileLocation(volume: "disk", path: "\(index / 1000)/DSC_\(index).NEF"))
                if index % 50 == 0 {
                    try userStore.setTag("点数", .number(Double(index % 100)), of: [Int64(index + 1)])
                }
            }
        }
        try catalog.transaction {
            for index in 0..<count {
                var metadata = BasicMetadata()
                metadata.width = 8256
                metadata.height = 5504
                metadata.capturedAt = 1_500_000_000 + Double(index) * 2_500
                metadata.model = index % 5 == 0 ? "NIKON Z 8" : "NIKON Z 9"
                metadata.lensModel = lenses[index % lenses.count]
                metadata.focalLength = focalLengths[index % focalLengths.count]
                metadata.aperture = [1.8, 2.8, 4, 5.6, 8][index % 5]
                metadata.shutterSpeed = 1 / pow(2, Double(index % 12))
                metadata.iso = 100 << (index % 8)
                if index % 3 != 0 {
                    metadata.coordinate = Coordinate(latitude: 30 + Double(index % 1511) / 100, longitude: 130 + Double(index % 1409) / 100)
                }
                var values = SidecarValues()
                values.rating = index % 10 == 0 ? index % 6 : 0
                values.label = index % 7 == 0 ? "Red" : nil
                values.keywords = index % 4 == 0 ? ["海", "旅行\(index % 200)"] : []
                let id = Int64(index + 1)
                try catalog.store(
                    Catalog.FileState(id: id, size: 1, modifiedAt: 1), location: FileLocation(volume: "disk", path: "\(index / 1000)/DSC_\(index).NEF"),
                    kind: .raw, metadata: metadata, isPositionInaccurate: false, values: values, error: nil)
                try catalog.finishDerived(id: id, sunAzimuth: Double(index % 360), sunAltitude: Double(index % 120) - 60, place: places[index % places.count])
            }
        }
        try catalog.optimize()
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
    }

    func testPhotos() throws {
        let catalog = Self.catalog!
        let ids = Array(try catalog.search(SearchQuery()).prefix(100))
        try measureMedian("details of 100 photos", limit: .milliseconds(16)) { try catalog.photos(ids).count }
    }
}
