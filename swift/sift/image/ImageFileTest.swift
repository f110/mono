import CoreGraphics
import Foundation
import SiftImage
import SiftImageTest
import UniformTypeIdentifiers
import XCTest

final class ImageFileTest: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: directory)
    }

    private func write(_ fixture: PhotoFixture, _ name: String) throws -> ImageFile {
        let url = directory.appendingPathComponent(name)
        try fixture.write(to: url)
        return try XCTUnwrap(ImageFile(url: url))
    }

    func testUnsupportedExtension() {
        XCTAssertNil(ImageFile(url: URL(fileURLWithPath: "/tmp/a.mov")))
        XCTAssertNil(ImageFile(url: URL(fileURLWithPath: "/tmp/DSC_0001.NEF.xmp")))
        XCTAssertEqual(ImageFile(url: URL(fileURLWithPath: "/tmp/a.NEF"))?.kind, .raw)
    }

    func testBasicMetadata() throws {
        var fixture = PhotoFixture()
        fixture.lensModel = "NIKKOR Z 50mm f/1.8 S"
        fixture.fraction = "25"
        fixture.exposureProgram = 3
        fixture.meteringMode = 5
        fixture.exposureBias = -0.7
        fixture.coordinate = Coordinate(latitude: -35.5, longitude: 139.75)
        fixture.direction = 260.5
        fixture.gpsDate = "2026:03:03"
        fixture.gpsTime = "20:06:05"
        for name in ["a.nef", "a.jpg", "a.heic"] {
            let metadata = try write(fixture, name).basicMetadata()
            XCTAssertEqual(metadata.width, 600, name)
            XCTAssertEqual(metadata.height, 400, name)
            XCTAssertEqual(metadata.capturedAt, 1_772_600_767.25, name)
            XCTAssertEqual(metadata.utcOffset, 32400, name)
            XCTAssertEqual(metadata.make, "NIKON CORPORATION", name)
            XCTAssertEqual(metadata.model, "NIKON Z 9", name)
            XCTAssertEqual(metadata.lensModel, "NIKKOR Z 50mm f/1.8 S", name)
            XCTAssertEqual(metadata.focalLength ?? 0, 50, accuracy: 0.001, name)
            XCTAssertEqual(metadata.aperture ?? 0, 2.8, accuracy: 0.001, name)
            XCTAssertEqual(metadata.shutterSpeed ?? 0, 0.004, accuracy: 0.00001, name)
            XCTAssertEqual(metadata.iso, 400, name)
            XCTAssertEqual(metadata.exposureProgram, .aperturePriority, name)
            XCTAssertEqual(metadata.meteringMode, .pattern, name)
            XCTAssertEqual(metadata.exposureBias ?? 0, -0.7, accuracy: 0.0001, name)
            XCTAssertEqual(metadata.coordinate?.latitude ?? 0, -35.5, accuracy: 0.0001, name)
            XCTAssertEqual(metadata.coordinate?.longitude ?? 0, 139.75, accuracy: 0.0001, name)
            XCTAssertEqual(metadata.direction ?? 0, 260.5, accuracy: 0.001, name)
            XCTAssertEqual(metadata.gpsTime, 1_772_568_365, name)
        }
    }

    func testMissingMetadata() throws {
        var fixture = PhotoFixture()
        fixture.dateTime = nil
        fixture.offset = nil
        for name in ["a.nef", "a.jpg", "a.heic"] {
            let metadata = try write(fixture, name).basicMetadata()
            XCTAssertNil(metadata.capturedAt, name)
            XCTAssertNil(metadata.utcOffset, name)
            XCTAssertNil(metadata.exposureProgram, name)
            XCTAssertNil(metadata.meteringMode, name)
            XCTAssertNil(metadata.exposureBias, name)
            XCTAssertNil(metadata.coordinate, name)
            XCTAssertNil(metadata.direction, name)
        }
    }

    func testHighSensitivity() throws {
        var fixture = PhotoFixture()
        fixture.iso = 102400
        for name in ["a.nef", "a.jpg", "a.heic"] {
            XCTAssertEqual(try write(fixture, name).basicMetadata().iso, 102400, name)
        }
    }

    func testDirectionFromMagneticNorthIsIgnored() throws {
        var fixture = PhotoFixture()
        fixture.coordinate = Coordinate(latitude: 35.5, longitude: 139.75)
        fixture.direction = 90
        for name in ["a.nef", "a.jpg", "a.heic"] {
            fixture.directionRef = "T"
            XCTAssertEqual(try write(fixture, name).basicMetadata().direction, 90, name)
            fixture.directionRef = "M"
            XCTAssertNil(try write(fixture, name).basicMetadata().direction, name)
        }
    }

    func testTimeOutOfRange() throws {
        func metadata(_ edit: (inout PhotoFixture) -> Void) throws -> BasicMetadata {
            var fixture = PhotoFixture()
            edit(&fixture)
            // ImageIO replaces the broken values when it writes the other formats.
            return try write(fixture, "a.nef").basicMetadata()
        }
        for time in [
            "2026:01:01 9000000000000000000:00:00", "2026:01:01 00:9000000000000000000:00", "2026:01:01 00:00:1e300", "2026:01:01 00:00:nan",
            "9000000000000000000:01:01 00:00:00", "2026:01:01 24:00:00", "2026:01:01 00:60:00",
        ] {
            XCTAssertNil(try metadata { $0.dateTime = time }.capturedAt, time)
        }
        for offset in ["+9000000000000000000:00", "+00:9000000000000000000", "+24:00", "+00:60", "+-1:00"] {
            XCTAssertNil(try metadata { $0.offset = offset }.utcOffset, offset)
        }
        XCTAssertEqual(try metadata { $0.fraction = "5e999" }.capturedAt, 1_772_600_767)
    }

    func testSizeOutOfRange() throws {
        var data = try PhotoFixture().nef()
        for (tag, value) in [(0x00, 624), (0x01, 416)] as [(UInt8, Int)] {
            let entry = Data([tag, 0x01, 4, 0, 1, 0, 0, 0, UInt8(value & 0xff), UInt8(value >> 8), 0, 0])
            let range = try XCTUnwrap(data.range(of: entry))
            data.replaceSubrange(range.lowerBound + 8..<range.upperBound, with: Data(repeating: 0xff, count: 4))
        }
        let url = directory.appendingPathComponent("a.nef")
        try data.write(to: url)
        // The size of the maker note is used.
        XCTAssertEqual(try XCTUnwrap(ImageFile(url: url)).basicMetadata().width, 600)
    }

    func testEmptyItemOfHEIF() throws {
        var data = try PhotoFixture().encoded(.heic)
        let type = try XCTUnwrap(data.range(of: Data("infe".utf8)))
        data.replaceSubrange(type.lowerBound - 4..<type.lowerBound, with: Data([0, 0, 0, 8]))
        let url = directory.appendingPathComponent("a.heic")
        try data.write(to: url)
        XCTAssertNoThrow(try XCTUnwrap(ImageFile(url: url)).hashes())
    }

    func testMakerNoteOfZLens() throws {
        var fixture = PhotoFixture()
        fixture.zLensID = 9
        let makerNote = try XCTUnwrap(try write(fixture, "a.nef").makerNote())
        XCTAssertEqual(makerNote.serialNumber, "2001234")
        XCTAssertEqual(makerNote.shutterCount, 98765)
        XCTAssertEqual(makerNote.lensID, "Z:9")
        XCTAssertEqual(makerNote.lensName, "Nikkor Z 50mm f/1.8 S")
        XCTAssertEqual(makerNote.colorSpace, .sRGB)
    }

    func testMakerNoteOfFLens() throws {
        var fixture = PhotoFixture()
        fixture.fLensID = [0xa5, 0x4c, 0x44, 0x44, 0x14, 0x14, 0xc0]
        fixture.lensType = 0x06
        let makerNote = try XCTUnwrap(try write(fixture, "a.nef").makerNote())
        XCTAssertEqual(makerNote.lensID, "A5 4C 44 44 14 14 C0 06")
        XCTAssertEqual(makerNote.lensName, "AF-S Nikkor 35mm f/1.8G ED")
    }

    func testLensesWithSameIdentifierAreListed() throws {
        var fixture = PhotoFixture()
        fixture.fLensID = [0x32, 0x54, 0x6a, 0x6a, 0x24, 0x24, 0x35]
        fixture.lensType = 0x02
        let makerNote = try XCTUnwrap(try write(fixture, "a.nef").makerNote())
        XCTAssertEqual(makerNote.lensName, "AF Micro-Nikkor 105mm f/2.8D or Sigma Macro 105mm F2.8 EX DG")
    }

    func testMakerNoteOfGR() throws {
        for (id, name) in [
            ([31, 1], "18.3mm F2.8"), ([31, 4], "26.1mm F2.8"), ([31, 5], "26.1mm F2.8 GT-2 TC"), ([31, 255], nil),
        ] as [([UInt8], String?)] {
            var fixture = PhotoFixture()
            fixture.grLensID = id
            let makerNote = try XCTUnwrap(try write(fixture, "a.jpg").makerNote())
            XCTAssertEqual(makerNote.lensID, "\(id[0]) \(id[1])")
            XCTAssertEqual(makerNote.lensName, name)
        }
    }

    func testSettingsOfNikon() throws {
        func settings(_ model: String, _ values: [UInt16: MakerNoteValue]) throws -> CameraSettings {
            var fixture = PhotoFixture()
            fixture.model = model
            fixture.makerNoteValues = values
            return try XCTUnwrap(try write(fixture, "a.nef").makerNote()).settings
        }
        func name(_ text: String) -> [UInt8] {
            Array(text.utf8) + [UInt8](repeating: 0, count: 20 - text.utf8.count)
        }

        XCTAssertEqual(try settings("NIKON Z 9", [:]), CameraSettings())

        var z9 = CameraSettings()
        (z9.quality, z9.whiteBalance, z9.colorTemperature, z9.focusMode, z9.afAreaMode) = ("RAW", "NATURAL AUTO", 5260, "AF-C", "Wide (S)")
        (z9.vibrationReduction, z9.vibrationReductionType, z9.pictureControl) = (.sport, .bodyAndLens, "AUTO")
        (z9.isContinuous, z9.isAutoISO, z9.bracketing) = (true, true, .off)
        XCTAssertEqual(
            try settings(
                "NIKON Z 9",
                [
                    0x0004: .ascii("RAW    "), 0x0005: .ascii("NATURAL AUTO"), 0x0007: .ascii("AF-C  "), 0x004f: .short(5260), 0x0089: .short(33),
                    0x001f: .undefined(Array("0200".utf8) + [1, 0, 3, 0, 3]), 0x00b7: .undefined(Array("0400".utf8) + [2, 195]),
                    0x0023: .undefined(Array("0310".utf8) + [0, 0, 0, 0] + name("AUTO") + name("AUTO")),
                ]), z9)

        var d800 = CameraSettings()
        (d800.quality, d800.whiteBalance, d800.focusMode, d800.afAreaMode) = ("FINE", "AUTO1", "AF-S", "Single")
        (d800.vibrationReduction, d800.pictureControl) = (.on, "STANDARD")
        (d800.isContinuous, d800.isAutoISO, d800.bracketing) = (false, false, .off)
        XCTAssertEqual(
            try settings(
                "NIKON D800",
                [
                    0x0004: .ascii("FINE   "), 0x0005: .ascii("AUTO1       "), 0x0007: .ascii("AF-S  "), 0x0089: .short(0),
                    0x001f: .undefined(Array("0100".utf8) + [1, 1, 0, 0]), 0x00b7: .undefined(Array("0100".utf8) + [0, 0]),
                    0x0023: .undefined(Array("0100".utf8) + name("STANDARD") + name("STANDARD")),
                ]), d800)

        for (bytes, reduction, type) in [
            ([1, 0, 1, 0, 2], .normal, .body), ([2, 0, 0, 0, 3], .off, .bodyAndLens), ([0, 0, 0, 0, 0], nil, nil), ([1], .on, nil), ([], nil, nil),
        ] as [([UInt8], CameraSettings.VibrationReduction?, CameraSettings.VibrationReductionType?)] {
            let result = try settings("NIKON Z 9", [0x001f: .undefined(Array("0200".utf8) + bytes)])
            XCTAssertEqual(result.vibrationReduction, reduction, "\(bytes)")
            XCTAssertEqual(result.vibrationReductionType, type, "\(bytes)")
        }
        for (method, mode, name) in [
            // The same number has the different meaning in the live view.
            (0, 1, "Dynamic"), (1, 1, "Normal"), (0, 8, "Auto"), (2, 197, "Auto"), (2, 207, "3D-tracking"), (2, 255, nil),
        ] as [(UInt8, UInt8, String?)] {
            let result = try settings("NIKON D800", [0x00b7: .undefined(Array("0100".utf8) + [method, mode])])
            XCTAssertEqual(result.afAreaMode, name, "\(method) \(mode)")
        }
        XCTAssertNil(try settings("NIKON 1 V1", [0x00b7: .undefined(Array("0200".utf8) + [0, 8])]).afAreaMode)
        for (mode, bracketing) in [(0x10, .exposure), (0x50, .whiteBalance), (0x110, .activeDLighting), (0x01, .off)] as [(Int, CameraSettings.Bracketing)] {
            XCTAssertEqual(try settings("NIKON D800", [0x0089: .short(mode)]).bracketing, bracketing, "\(mode)")
        }
        XCTAssertNil(try settings("NIKON Z 9", [0x0023: .undefined(Array("0310".utf8))]).pictureControl)
    }

    func testSettingsOfGR() throws {
        func settings(_ values: [UInt16: MakerNoteValue]) throws -> CameraSettings {
            var fixture = PhotoFixture()
            fixture.grLensID = [31, 4]
            fixture.makerNoteValues = values
            return try XCTUnwrap(try write(fixture, "a.jpg").makerNote()).settings
        }

        XCTAssertEqual(try settings([:]), CameraSettings())

        var macro = CameraSettings()
        (macro.focusMode, macro.isMacro, macro.afAreaMode) = ("Auto-area", true, "Auto")
        (macro.whiteBalance, macro.imageControl) = ("Multi Auto", "Positive Film")
        XCTAssertEqual(
            try settings([0x000d: .short(0x8006), 0x0019: .short(14), 0x004f: .short(262), 0x040c: .undefined([2, 0, 0x01, 0x20])]), macro)

        var manual = CameraSettings()
        (manual.focusMode, manual.whiteBalance, manual.imageControl) = ("Manual", "Daylight", "Standard")
        XCTAssertEqual(try settings([0x000d: .short(3), 0x0019: .short(1), 0x004f: .short(256), 0x040c: .undefined([255, 0, 0, 0])]), manual)

        XCTAssertEqual(
            try settings([0x000d: .short(99), 0x0019: .short(99), 0x004f: .short(99), 0x040c: .undefined([2, 0, 0x0c, 0x20])]), CameraSettings())
    }

    func testMakerNoteIsAbsent() throws {
        XCTAssertNil(try write(PhotoFixture(), "a.jpg").makerNote())
        XCTAssertNil(try write(PhotoFixture(), "a.heic").makerNote())
    }

    func testImageHashIgnoresMetadata() throws {
        for name in ["a.nef", "a.jpg", "a.heic"] {
            let original = try write(PhotoFixture(), name).hashes()
            var edited = PhotoFixture()
            edited.dateTime = "2020:01:01 00:00:00"
            edited.lensModel = "a long name of the lens which moves the position of the image data"
            let changed = try write(edited, name).hashes()
            XCTAssertNotEqual(original.content, changed.content, name)
            XCTAssertEqual(original.image, changed.image, name)
        }
    }

    func testImageHashDependsOnImage() throws {
        for name in ["a.nef", "a.jpg", "a.heic"] {
            let original = try write(PhotoFixture(), name).hashes()
            var other = PhotoFixture()
            other.seed = 2
            other.color = [0.9, 0.1, 0.1]
            XCTAssertNotEqual(original.image, try write(other, name).hashes().image, name)
        }
    }

    func testHashesOfUnparsableFile() throws {
        let url = directory.appendingPathComponent("broken.nef")
        try Data("broken".utf8).write(to: url)
        let hashes = try XCTUnwrap(ImageFile(url: url)).hashes()
        XCTAssertEqual(hashes.content, hashes.image)
    }

    /// The error is different from the one of the broken file because the file may be readable later.
    func testUnreadableFile() throws {
        for name in ["a.NEF", "a.JPG", "a.HIF"] {
            let url = directory.appendingPathComponent(name)
            try PhotoFixture().write(to: url)
            try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: url.path)
            let file = try XCTUnwrap(ImageFile(url: url))
            for read in [{ _ = try file.basicMetadata() }, { _ = try file.makerNote() }, { _ = try file.hashes() }, { _ = try file.preview(maxPixelSize: 256) }] {
                XCTAssertThrowsError(try read(), name) { XCTAssertEqual(($0 as? POSIXError)?.code, .EACCES, "\(name): \($0)") }
            }
        }
    }

    func testPreviewFitsInSize() throws {
        for name in ["a.nef", "a.jpg", "a.heic"] {
            let image = try write(PhotoFixture(), name).preview(maxPixelSize: 300)
            XCTAssertEqual(image.width, 300, name)
            XCTAssertEqual(image.height, 200, name)
        }
    }

    func testPreviewIsRotated() throws {
        // The position of the mark which is at the upper left before the rotation.
        let corners: [Int: (x: Double, y: Double)] = [1: (0.05, 0.05), 3: (0.95, 0.95), 6: (0.95, 0.05), 8: (0.05, 0.95)]
        for (orientation, corner) in corners {
            for name in ["a.nef", "a.jpg"] {
                var fixture = PhotoFixture()
                fixture.orientation = orientation
                let image = try write(fixture, name).preview(maxPixelSize: 300)
                XCTAssertEqual(image.width > image.height, orientation < 5, "\(name) \(orientation)")
                let marked = try pixel(image, x: corner.x, y: corner.y)
                let opposite = try pixel(image, x: 1 - corner.x, y: 1 - corner.y)
                XCTAssertGreaterThan(marked[0], 230, "\(name) \(orientation)")
                XCTAssertLessThan(opposite[0], 100, "\(name) \(orientation)")
            }
        }
    }

    func testPreviewOfAdobeRGB() throws {
        var fixture = PhotoFixture()
        fixture.nikonColorSpace = 2
        let image = try write(fixture, "a.nef").preview(maxPixelSize: 300)
        XCTAssertEqual(image.colorSpace?.name, CGColorSpace.adobeRGB1998)
    }

    func testBrokenFilesDoNotCrash() throws {
        let nef = try PhotoFixture().nef()
        let heic = try PhotoFixture().encoded(.heic)
        var gr = PhotoFixture()
        gr.grLensID = [31, 4]
        var generator = SplitMix64(state: 1)
        for (name, data) in [("a.nef", nef), ("a.heic", heic), ("a.jpg", try gr.jpegWithMakerNote())] {
            for _ in 0..<200 {
                var broken = data
                for _ in 0..<20 {
                    broken[Int.random(in: 0..<min(1024, broken.count), using: &generator)] = .random(in: 0...255, using: &generator)
                }
                if Bool.random(using: &generator) {
                    broken = broken.prefix(.random(in: 0..<broken.count, using: &generator))
                }
                let url = directory.appendingPathComponent(name)
                try broken.write(to: url)
                let file = try XCTUnwrap(ImageFile(url: url))
                _ = try? file.basicMetadata()
                _ = try? file.hashes()
                _ = try? file.makerNote()
            }
        }
    }

    private func pixel(_ image: CGImage, x: Double, y: Double) throws -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: 4)
        let context = try XCTUnwrap(
            CGContext(
                data: &bytes, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        let width = Double(image.width)
        let height = Double(image.height)
        context.draw(image, in: CGRect(x: -(x * width).rounded(), y: -((1 - y) * height).rounded(), width: width, height: height))
        return bytes
    }
}

/// The same broken files are generated for each run to reproduce the failure.
private struct SplitMix64: RandomNumberGenerator {
    var state: UInt64

    mutating func next() -> UInt64 {
        state &+= 0x9e37_79b9_7f4a_7c15
        var z = state
        z = (z ^ (z >> 30)) &* 0xbf58_476d_1ce4_e5b9
        z = (z ^ (z >> 27)) &* 0x94d0_49bb_1331_11eb
        return z ^ (z >> 31)
    }
}
