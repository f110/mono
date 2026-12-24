import Foundation
import SiftGeo
import SiftSQLite
import XCTest

final class GeoTest: XCTestCase {
    private func date(_ text: String) throws -> Date {
        try Date(text, strategy: .iso8601)
    }

    // The altitude at noon of the solstices is 90 - |latitude| + 23.44. The sun sets in the west at the equinoxes.
    func testSunPosition() throws {
        let noon = SunPosition(at: try date("2026-06-21T02:43:00Z"), latitude: 35.6812, longitude: 139.7671)
        XCTAssertEqual(noon.azimuth, 180, accuracy: 1)
        XCTAssertEqual(noon.altitude, 77.75, accuracy: 0.1)

        // The geometric altitude is -0.833 when the upper limb of the sun touches the horizon.
        let sunset = SunPosition(at: try date("2026-03-20T08:52:10Z"), latitude: 35.6812, longitude: 139.7671)
        XCTAssertEqual(sunset.azimuth, 270.5, accuracy: 0.5)
        XCTAssertEqual(sunset.altitude, -0.44, accuracy: 0.05)

        let southern = SunPosition(at: try date("2026-12-21T01:50:00Z"), latitude: -33.8688, longitude: 151.2093)
        XCTAssertEqual(southern.altitude, 79.5, accuracy: 0.3)

        let midnight = SunPosition(at: try date("2026-06-21T14:43:00Z"), latitude: 35.6812, longitude: 139.7671)
        XCTAssertLessThan(midnight.altitude, -25)
    }

    func testMorningIsEastAndEveningIsWest() throws {
        let morning = SunPosition(at: try date("2026-09-23T00:00:00Z"), latitude: 35, longitude: 135)
        let evening = SunPosition(at: try date("2026-09-23T07:00:00Z"), latitude: 35, longitude: 135)
        XCTAssertTrue((90..<180).contains(morning.azimuth))
        XCTAssertTrue((180..<270).contains(evening.azimuth))
    }

    func testReverseGeocode() throws {
        let path = try XCTUnwrap(Bundle(for: Self.self).path(forResource: "places", ofType: "sqlite"))
        let geocoder = try ReverseGeocoder(path: path)
        XCTAssertEqual(try geocoder.name(latitude: 35.681236, longitude: 139.767125), "日本 東京都 千代田区 丸の内一丁目")
        XCTAssertTrue(try XCTUnwrap(geocoder.name(latitude: 34.9949, longitude: 135.7850)).hasPrefix("日本 京都府 京都市東山区"))
        XCTAssertTrue(try XCTUnwrap(geocoder.name(latitude: 48.8584, longitude: 2.2945)).hasPrefix("フランス "))
        XCTAssertNil(try geocoder.name(latitude: 30, longitude: -150))
    }

    func testReverseGeocodeAcrossAntimeridian() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let database = try Database(path: url.path)
        try database.execute(
            """
            CREATE VIRTUAL TABLE places USING rtree(
                id, min_latitude, max_latitude, min_longitude, max_longitude, +latitude REAL, +longitude REAL, +name TEXT, +country TEXT)
            """)
        try database.execute("INSERT INTO places VALUES (1, -16.8, -16.8, 179.99, 179.99, -16.8, 179.99, 'East', 'FJ')")
        let geocoder = try ReverseGeocoder(path: url.path)
        XCTAssertEqual(try geocoder.name(latitude: -16.8, longitude: -179.99), "フィジー East")
    }
}
