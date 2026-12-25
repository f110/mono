import XCTest

@testable import SiftApp

final class FormatTest: XCTestCase {
    func testShutterSpeed() {
        for (seconds, text) in [(1.0 / 250, "1/250"), (1.0 / 3200, "1/3200"), (0.5, "0.5\""), (30, "30\""), (1.3, "1.3\"")] {
            XCTAssertEqual(Format.shutterSpeed(seconds), text)
            XCTAssertEqual(Format.parseShutterSpeed(text) ?? 0, seconds, accuracy: 1e-9)
        }
        for text in ["", "a", "1/", "/250", "1/0", "0", "1/2/3"] {
            XCTAssertNil(Format.parseShutterSpeed(text), text)
        }
    }

    func testNumber() {
        XCTAssertEqual(Format.number(2.8), "2.8")
        XCTAssertEqual(Format.number(12800), "12800")
        XCTAssertEqual(Format.parseNumber(" 5.6 "), 5.6)
        XCTAssertNil(Format.parseNumber("f"))
    }

    func testDate() throws {
        for (text, first, last) in [
            ("2026-03-04", "2026/03/04 00:00:00", "2026/03/04 23:59:59"), ("2026/2", "2026/02/01 00:00:00", "2026/02/28 23:59:59"),
            ("2026", "2026/01/01 00:00:00", "2026/12/31 23:59:59"),
        ] {
            XCTAssertEqual(Format.dateTime(try XCTUnwrap(Format.parseDate(text, end: false))), first)
            XCTAssertEqual(Format.dateTime(try XCTUnwrap(Format.parseDate(text, end: true))), last)
        }
        for text in ["", "26", "2026-13", "2026-02-30", "2026-1-1-1", "today"] {
            XCTAssertNil(Format.parseDate(text, end: false), text)
        }
    }

    func testTimeOfDay() {
        XCTAssertEqual(Format.timeOfDay(390), "06:30")
        XCTAssertEqual(Format.parseTimeOfDay("6:30"), 390)
        XCTAssertEqual(Format.parseTimeOfDay("18"), 1080)
        for text in ["", "25:00", "6:60", "a:b", "1:2:3"] {
            XCTAssertNil(Format.parseTimeOfDay(text), text)
        }
    }

    func testRatingAndLabel() {
        XCTAssertEqual([-1, 0, 3].map(Format.title(ofRating:)), ["除外", "レーティングなし", "★★★"])
        XCTAssertEqual(["Red", "Custom"].map(Format.title(ofLabel:)), ["レッド", "Custom"])
    }
}
