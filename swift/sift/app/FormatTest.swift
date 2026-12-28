import SiftImage
import SiftLibrary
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

    func testFocalLength() {
        for (focalLength, equivalent, text) in [
            (26, 40, "26 mm (35mm換算: 40 mm)"), (600, 900, "600 mm (35mm換算: 900 mm)"), (50, 50, "50 mm"), (50, nil, "50 mm"),
            // The equivalent is recorded in the integer.
            (27.5, 27, "27.5 mm"), (27.5, 28, "27.5 mm"), (nil, 40, nil),
        ] as [(Double?, Double?, String?)] {
            var metadata = BasicMetadata()
            (metadata.focalLength, metadata.focalLength35mm) = (focalLength, equivalent)
            XCTAssertEqual(Format.focalLength(metadata), text)
        }
    }

    func testISO() {
        for (iso, isAuto, text) in [(400, true, "400 (オート)"), (400, false, "400"), (400, nil, "400"), (nil, true, nil)] as [(Int?, Bool?, String?)] {
            XCTAssertEqual(Format.iso(iso, isAuto: isAuto), text)
        }
    }

    func testExposureBias() {
        for (bias, text) in [(0, "0 EV"), (-1.0 / 3, "-0.3 EV"), (0.7, "+0.7 EV"), (-1, "-1.0 EV"), (0.5, "+0.5 EV")] {
            XCTAssertEqual(Format.exposureBias(bias), text)
        }
    }

    func testFocusMode() {
        for (mode, isMacro, text) in [
            ("AF-C", false, "AF-C"), ("MANUAL", false, "MF"), ("Auto-area", false, "オートエリアAF"), ("Auto-area", true, "オートエリアAF (マクロ)"), (nil, false, nil),
        ] as [(String?, Bool, String?)] {
            var settings = CameraSettings()
            (settings.focusMode, settings.isMacro) = (mode, isMacro)
            XCTAssertEqual(Format.focusMode(settings), text)
        }
    }

    func testVibrationReduction() {
        for (reduction, type, text) in [
            (.sport, .bodyAndLens, "スポーツ (ボディ内とレンズ)"), (.normal, .body, "ノーマル (ボディ内)"), (.on, nil, "オン"), (.off, .body, "オフ"), (nil, nil, nil),
        ] as [(CameraSettings.VibrationReduction?, CameraSettings.VibrationReductionType?, String?)] {
            var settings = CameraSettings()
            (settings.vibrationReduction, settings.vibrationReductionType) = (reduction, type)
            XCTAssertEqual(Format.vibrationReduction(settings), text)
        }
    }

    /// The unknown name is shown as it is because the camera may record the name which the user gave.
    func testNameOfSetting() {
        XCTAssertEqual(Format.title(ofWhiteBalance: "NATURAL AUTO"), "自然光オート")
        XCTAssertEqual(Format.title(ofWhiteBalance: "Multi Auto"), "マルチパターンオート")
        XCTAssertEqual(Format.title(ofPictureControl: "VIVID"), "ビビッド")
        XCTAssertEqual(Format.title(ofPictureControl: "MY FILM"), "MY FILM")
        XCTAssertEqual(Format.title(ofImageControl: "Positive Film"), "ポジフィルム調")
        XCTAssertEqual(Format.title(ofAFAreaMode: "Wide (S)"), "ワイドエリア (S)")
        XCTAssertEqual(Format.title(ofAFAreaMode: "Dynamic (9 points)"), "ダイナミック (9点)")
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

    func testPeriod() {
        for text in ["2026", "2026/02", "2024/12"] {
            XCTAssertEqual(Format.period(of: Format.bounds(ofPeriod: text)), text)
        }
        let year = Format.bounds(ofPeriod: "2026")
        for bounds in [
            nil, Bounds(min: year.min), Bounds(max: year.max), Bounds(min: year.min, max: Format.bounds(ofPeriod: "2027").max),
            Format.bounds(ofPeriod: "2026/01/01"),
        ] {
            XCTAssertNil(Format.period(of: bounds))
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

    func testTitleOfGroup() {
        for (value, key, title) in [
            ("2026/06", .capturedAt, "2026年6月"), ("2025/12", .capturedAt, "2025年12月"), ("26.0", .focalLength, "26 mm"), ("2.8", .aperture, "f/2.8"),
            ("0.004", .shutterSpeed, "1/250"), ("2.0", .shutterSpeed, "2\""), ("12800", .iso, "ISO 12800"), ("0", .rating, "レーティングなし"),
            ("3", .rating, "★★★"), ("-1", .rating, "除外"), ("NIKON Z 9", .body, "NIKON Z 9"), (nil, .lens, "なし"), (nil, .capturedAt, "なし"),
        ] as [(String?, PhotoOrder.Key, String)] {
            XCTAssertEqual(Format.title(ofGroup: value, by: key), title)
        }
    }

    func testConditions() throws {
        let day = Format.day(of: try XCTUnwrap(Format.parseDate("2026/03/04", end: false)))
        let cases: [(expected: [String], change: (inout SearchQuery) -> Void)] = [
            ([], { _ in }),
            ([], { $0.folder = FileLocation(volume: "disk", path: "trip") }),
            ([], { $0.text = " " }),
            (["「京都 夕日」"], { $0.text = " 京都  夕日 " }),
            (["焦点距離: 24 mm–70 mm"], { $0.ranges[.focalLength] = Bounds(min: 24, max: 70) }),
            (["焦点距離: 400 mm–"], { $0.ranges[.focalLength] = Bounds(min: 400) }),
            (["絞り: –f/2.8"], { $0.ranges[.aperture] = Bounds(max: 2.8) }),
            (["シャッター: 1/250"], { $0.ranges[.shutterSpeed] = Bounds(min: 1.0 / 250, max: 1.0 / 250) }),
            (["日付: 2026/03/04"], { $0.ranges[.capturedAt] = day }),
            (["時刻: 22:00–07:00"], { $0.ranges[.timeOfDay] = Bounds(min: 1320, max: 420) }),
            (["太陽の方位: 350°–10°"], { $0.ranges[.sunAzimuth] = Bounds(min: 350, max: 10) }),
            (["位置情報: 地図の範囲内"], { $0.region = Region(south: 30, north: 40, west: 130, east: 140) }),
            (
                ["位置情報: 範囲内の精度高"],
                {
                    $0.region = Region(south: 30, north: 40, west: 130, east: 140)
                    $0.location = .accurate
                }
            ),
            (["位置情報: 位置なし"], { $0.location = .missing }),
            (["レーティング: レーティングなし、★★★"], { $0.facets[.rating] = ["3", "0"] }),
            (["ラベル: レッド"], { $0.facets[.label] = ["Red"] }),
            (["キーワード: 夜景、旅行 › 京都"], { $0.facets[.keyword] = ["旅行|京都", "夜景"] }),
            (["季節 (完全一致): 夏"], { $0.tags = [.init(name: "季節", kind: .text, text: "夏", isExact: true)] }),
            (["季節: 夏"], { $0.tags = [.init(name: "季節", kind: .text, text: "夏")] }),
            (["点数: 60–"], { $0.tags = [.init(name: "点数", kind: .number, bounds: Bounds(min: 60))] }),
            (["展示日: 2026/03/04"], { $0.tags = [.init(name: "展示日", kind: .date, bounds: day)] }),
            (["タグ: 点数"], { $0.tags = [.init(name: "点数", kind: .number)] }),
            (
                ["「wide」", "ISO: 6400–", "ボディ: NIKON Z 8、NIKON Z 9"],
                {
                    $0.facets[.body] = ["NIKON Z 9", "NIKON Z 8"]
                    $0.ranges[.iso] = Bounds(min: 6400)
                    $0.text = "wide"
                }
            ),
        ]
        for (expected, change) in cases {
            var query = SearchQuery()
            change(&query)
            XCTAssertEqual(Format.conditions(of: query), expected)
        }
    }
}
