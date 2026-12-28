import Foundation

/// The values which only exist in the maker note.
public struct MakerNote: Equatable, Sendable {
    public struct Size: Equatable, Sendable {
        public var width: Int
        public var height: Int
    }

    public enum ColorSpace: Int, Sendable {
        case sRGB = 1
        case adobeRGB = 2
        case bt2100 = 4
    }

    public var serialNumber: String?
    public var shutterCount: Int?
    /// "Z:<number>" for the lenses of Z mount, or the 8 bytes in hexadecimal which identify the lens of F mount,
    /// or "<series> <model>" in decimal for the lenses of GR.
    public var lensID: String?
    public var lensName: String?
    public var colorSpace: ColorSpace?
    /// Size of the image without the margin of the sensor.
    public var cropSize: Size?
    public var settings = CameraSettings()

    fileprivate enum NikonTag {
        static let quality: UInt16 = 0x0004
        static let whiteBalance: UInt16 = 0x0005
        static let focusMode: UInt16 = 0x0007
        static let serialNumber: UInt16 = 0x001d
        static let colorSpace: UInt16 = 0x001e
        static let vibrationReduction: UInt16 = 0x001f
        static let pictureControl: UInt16 = 0x0023
        static let cropArea: UInt16 = 0x0045
        static let colorTemperature: UInt16 = 0x004f
        static let lensType: UInt16 = 0x0083
        static let shootingMode: UInt16 = 0x0089
        static let lensData: UInt16 = 0x0098
        static let shutterCount: UInt16 = 0x00a7
        static let afInfo: UInt16 = 0x00b7
    }

    /// The tags of GR are common to Pentax.
    fileprivate enum PentaxTag {
        static let focusMode: UInt16 = 0x000d
        static let whiteBalance: UInt16 = 0x0019
        static let lens: UInt16 = 0x003f
        static let imageControl: UInt16 = 0x004f
        static let afInfo: UInt16 = 0x040c
    }

    /// Parses the maker note which begins at the offset. Returns nil when it is not the format of Nikon or GR.
    init?(_ source: any ByteSource, offset: Int, model: String) throws {
        guard let header = try ignoringFormatError({ try source.read(at: offset, count: 10) }) else { return nil }
        if header.ascii(0, 5) == "Nikon", header.uint8(6) == 2 {
            guard let directory = try ignoringFormatError({ try TIFF(source, base: offset + 10).directories().first }) else { return nil }
            self.init(nikon: directory, model: model)
        } else if header.ascii(0, 6) == "RICOH\0" {
            let byteOrder = header.ascii(6, 2)
            guard let directory = try ignoringFormatError({
                try TIFF(source, base: offset, byteOrder: byteOrder, firstDirectory: 8).directories().first
            })
            else { return nil }
            self.init(gr: directory)
        } else {
            return nil
        }
    }

    private init(nikon directory: TIFF.Directory, model: String) {
        settings = CameraSettings(nikon: directory, model: model)
        serialNumber = directory[NikonTag.serialNumber]?.string
        shutterCount = directory[NikonTag.shutterCount]?.integer
        colorSpace = directory[NikonTag.colorSpace]?.integer.flatMap(ColorSpace.init)
        if let area = directory[NikonTag.cropArea]?.integers, area.count == 4, area[2] > 0, area[3] > 0 {
            cropSize = Size(width: area[2], height: area[3])
        }
        guard let lensData = directory[NikonTag.lensData]?.data, lensData.count > 4 else { return }
        let lensType = UInt8(truncatingIfNeeded: directory[NikonTag.lensType]?.integer ?? 0)
        lensID = lensID(from: lensData, lensType: lensType, model: model)
        lensName = lensID.flatMap(LensTable.name)
    }

    private init(gr directory: TIFF.Directory) {
        settings = CameraSettings(gr: directory)
        guard let lens = directory[PentaxTag.lens]?.data, lens.count >= 2 else { return }
        lensID = "\(lens.uint8(0)) \(lens.uint8(1))"
        lensName = lensID.flatMap(LensTable.name)
    }

    private func lensID(from lensData: Data, lensType: UInt8, model: String) -> String? {
        let version = lensData.ascii(0, 4)
        var data = lensData
        if version >= "0200" {
            guard let shutterCount else { return nil }
            data = Self.decrypt(lensData, from: 4, serial: Self.serialKey(serialNumber, model: model), count: UInt32(truncatingIfNeeded: shutterCount))
        }
        let start: Int
        switch version {
        case "0100":
            start = 0x06
        case "0101", "0201", "0202", "0203":
            start = 0x0b
        case "0204":
            start = 0x0c
        case "0800", "0801", "0802":
            if data.count >= 0x32 {
                let id = data.uint16(0x30, bigEndian: false)
                if id != 0 {
                    return "Z:\(id)"
                }
            }
            start = 0x0d
        default:
            return nil
        }
        guard data.count >= start + 7 else { return nil }
        let bytes = data[data.startIndex + start..<data.startIndex + start + 7]
        guard bytes.contains(where: { $0 != 0 }) else { return nil }
        return (bytes + [lensType]).map { String(format: "%02X", $0) }.joined(separator: " ")
    }

    /// The key is the serial number, or the fixed value for the models which don't have the number.
    private static func serialKey(_ serialNumber: String?, model: String) -> UInt32 {
        if let serialNumber, let value = UInt64(serialNumber) {
            return UInt32(truncatingIfNeeded: value)
        }
        return model.hasSuffix("D50") ? 0x22 : 0x60
    }

    /// Decrypts the data of Nikon. The cipher is XOR with a key stream, so that this function also encrypts.
    public static func decrypt(_ data: Data, from start: Int, serial: UInt32, count: UInt32) -> Data {
        let key = UInt8(truncatingIfNeeded: count ^ count >> 8 ^ count >> 16 ^ count >> 24)
        let ci = xlat0[Int(serial & 0xff)]
        var cj = xlat1[Int(key)]
        var ck: UInt8 = 0x60
        var result = data
        for index in result.indices.dropFirst(start) {
            cj = cj &+ ci &* ck
            ck = ck &+ 1
            result[index] ^= cj
        }
        return result
    }
}

/// The settings of the camera when the photo was taken. The names are the strings which Nikon records, or the names of ExifTool when the
/// camera records the numbers.
public struct CameraSettings: Codable, Equatable, Sendable {
    public enum VibrationReduction: String, Codable, Sendable {
        case off
        /// The mode isn't recorded.
        case on
        case normal
        case sport
    }

    public enum VibrationReductionType: String, Codable, Sendable {
        case body
        case bodyAndLens
    }

    public enum Bracketing: String, Codable, Sendable {
        case off
        case exposure
        case whiteBalance
        case activeDLighting
    }

    public var focusMode: String?
    public var isMacro = false
    public var afAreaMode: String?
    public var whiteBalance: String?
    /// The color temperature in kelvin.
    public var colorTemperature: Int?
    public var pictureControl: String?
    /// The equivalent of the picture control in GR.
    public var imageControl: String?
    public var vibrationReduction: VibrationReduction?
    public var vibrationReductionType: VibrationReductionType?
    public var isContinuous: Bool?
    public var bracketing: Bracketing?
    public var isAutoISO: Bool?
    public var quality: String?

    public init() {}

    init(nikon directory: TIFF.Directory, model: String) {
        typealias Tag = MakerNote.NikonTag
        quality = directory[Tag.quality].flatMap(Self.text)
        whiteBalance = directory[Tag.whiteBalance].flatMap(Self.text)
        focusMode = directory[Tag.focusMode].flatMap(Self.text)
        colorTemperature = directory[Tag.colorTemperature]?.integer.flatMap { $0 > 0 ? $0 : nil }
        if let data = directory[Tag.vibrationReduction]?.data, data.count > 4 {
            switch (data.uint8(4), data.count > 6 && model.hasPrefix("NIKON Z") ? data.uint8(6) : 0) {
            case (1, 1): vibrationReduction = .normal
            case (1, 3): vibrationReduction = .sport
            case (1, _): vibrationReduction = .on
            case (2, _): vibrationReduction = .off
            default: break
            }
            if data.count > 8 {
                vibrationReductionType = [2: .body, 3: .bodyAndLens][data.uint8(8)]
            }
        }
        if let data = directory[Tag.pictureControl]?.data, data.count >= 4 {
            let offset = data.ascii(0, 2) == "03" ? 8 : 4
            if ["01", "02", "03"].contains(data.ascii(0, 2)), data.count >= offset + 20 {
                let name = data.ascii(offset, 20).prefix { $0 != "\0" }.trimmingCharacters(in: .whitespaces)
                pictureControl = name.isEmpty ? nil : name
            }
        }
        if let mode = directory[Tag.shootingMode]?.integer {
            isContinuous = mode & 1 << 0 != 0
            // The bit has another meaning in D70.
            isAutoISO = model.hasSuffix("D70") ? nil : mode & 1 << 5 != 0
            // The bit of the exposure is also set in the other bracketing.
            if mode & 1 << 6 != 0 {
                bracketing = .whiteBalance
            } else if mode & 1 << 8 != 0 {
                bracketing = .activeDLighting
            } else {
                bracketing = mode & 1 << 4 != 0 ? .exposure : .off
            }
        }
        if let data = directory[Tag.afInfo]?.data, data.count > 5, ["0100", "0101", "0300", "0301", "0400", "0401", "0402"].contains(data.ascii(0, 4)) {
            let mode = data.uint8(5)
            // The meaning of the smaller numbers depends on whether the phase detection of the viewfinder is used.
            afAreaMode = (data.uint8(4) == 0 && mode < 192 ? Self.nikonViewfinderAreaModes : Self.nikonAreaModes)[mode]
        }
    }

    init(gr directory: TIFF.Directory) {
        typealias Tag = MakerNote.PentaxTag
        if let mode = directory[Tag.focusMode]?.integer, let name = Self.grFocusModes[mode & 0x7fff] {
            focusMode = name
            isMacro = mode & 0x8000 != 0
        }
        if let info = directory[Tag.afInfo], info.data.count >= 4 {
            afAreaMode = Self.grAreaModes[info.data.uint16(2, bigEndian: info.bigEndian)]
        }
        whiteBalance = directory[Tag.whiteBalance]?.integer.flatMap { Self.grWhiteBalances[$0] }
        imageControl = directory[Tag.imageControl]?.integer.flatMap { Self.grImageControls[$0] }
    }

    private static func text(_ entry: TIFF.Entry) -> String? {
        entry.string.isEmpty ? nil : entry.string
    }

    private static let nikonViewfinderAreaModes: [UInt8: String] = [
        0: "Single", 1: "Dynamic", 4: "Dynamic (9 points)", 5: "Dynamic (21 points)", 6: "Dynamic (51 points)",
        7: "Dynamic (51 points, 3D-tracking)", 8: "Auto", 9: "3D-tracking", 13: "Group", 14: "Dynamic (25 points)", 15: "Dynamic (72 points)",
        16: "Group (HL)", 17: "Group (VL)", 18: "Dynamic (49 points)",
    ]

    private static let nikonAreaModes: [UInt8: String] = [
        1: "Normal", 2: "Wide", 3: "Face", 4: "Subject tracking", 192: "Pinpoint", 193: "Single", 194: "Dynamic", 195: "Wide (S)", 196: "Wide (L)",
        197: "Auto", 198: "Auto (People)", 199: "Auto (Animal)", 200: "Normal", 201: "Wide", 202: "Face", 203: "Subject tracking",
        204: "Dynamic (S)", 205: "Dynamic (M)", 206: "Dynamic (L)", 207: "3D-tracking", 208: "Wide (C1/C2)",
    ]

    private static let grFocusModes: [Int: String] = [
        2: "Infinity", 3: "Manual", 6: "Auto-area", 7: "Zone Select", 8: "Select", 9: "Pinpoint", 10: "Tracking", 11: "Continuous", 12: "Snap",
    ]

    private static let grAreaModes: [UInt16: String] = [
        0x2001: "Auto", 0x2002: "Select", 0x2003: "Pinpoint", 0x2004: "Tracking", 0x2005: "Continuous", 0x2006: "Face", 0x200a: "Zone Select",
    ]

    private static let grWhiteBalances: [Int: String] = [
        0: "Auto", 1: "Daylight", 2: "Shade", 4: "Tungsten", 5: "Manual", 6: "Daylight Fluorescent", 7: "Day White Fluorescent",
        8: "White Fluorescent", 10: "Cloudy", 11: "Warm White Fluorescent", 14: "Multi Auto", 15: "Color Temperature Enhancement", 17: "Kelvin",
    ]

    private static let grImageControls: [Int: String] = [
        256: "Standard", 257: "Vivid", 258: "Monotone", 259: "Soft Monotone", 260: "Hard Monotone", 261: "Hi-contrast B&W", 262: "Positive Film",
        263: "Bleach Bypass", 264: "Retro", 265: "HDR Tone", 266: "Cross Processing", 267: "Negative Film",
    ]
}

enum LensTable {
    private static let names: [String: String] = {
        var result: [String: String] = [:]
        for line in lensTableText.split(separator: "\n") {
            let columns = line.split(separator: "\t", maxSplits: 1).map(String.init)
            guard columns.count == 2 else { continue }
            let id = columns[0].split(separator: ".")[0]
            result[String(id)] = result[String(id)].map { "\($0) or \(columns[1])" } ?? columns[1]
        }
        return result
    }()

    static func name(_ id: String) -> String? {
        names[id]
    }
}

private let xlat0: [UInt8] = [
    0xc1, 0xbf, 0x6d, 0x0d, 0x59, 0xc5, 0x13, 0x9d, 0x83, 0x61, 0x6b, 0x4f, 0xc7, 0x7f, 0x3d, 0x3d,
    0x53, 0x59, 0xe3, 0xc7, 0xe9, 0x2f, 0x95, 0xa7, 0x95, 0x1f, 0xdf, 0x7f, 0x2b, 0x29, 0xc7, 0x0d,
    0xdf, 0x07, 0xef, 0x71, 0x89, 0x3d, 0x13, 0x3d, 0x3b, 0x13, 0xfb, 0x0d, 0x89, 0xc1, 0x65, 0x1f,
    0xb3, 0x0d, 0x6b, 0x29, 0xe3, 0xfb, 0xef, 0xa3, 0x6b, 0x47, 0x7f, 0x95, 0x35, 0xa7, 0x47, 0x4f,
    0xc7, 0xf1, 0x59, 0x95, 0x35, 0x11, 0x29, 0x61, 0xf1, 0x3d, 0xb3, 0x2b, 0x0d, 0x43, 0x89, 0xc1,
    0x9d, 0x9d, 0x89, 0x65, 0xf1, 0xe9, 0xdf, 0xbf, 0x3d, 0x7f, 0x53, 0x97, 0xe5, 0xe9, 0x95, 0x17,
    0x1d, 0x3d, 0x8b, 0xfb, 0xc7, 0xe3, 0x67, 0xa7, 0x07, 0xf1, 0x71, 0xa7, 0x53, 0xb5, 0x29, 0x89,
    0xe5, 0x2b, 0xa7, 0x17, 0x29, 0xe9, 0x4f, 0xc5, 0x65, 0x6d, 0x6b, 0xef, 0x0d, 0x89, 0x49, 0x2f,
    0xb3, 0x43, 0x53, 0x65, 0x1d, 0x49, 0xa3, 0x13, 0x89, 0x59, 0xef, 0x6b, 0xef, 0x65, 0x1d, 0x0b,
    0x59, 0x13, 0xe3, 0x4f, 0x9d, 0xb3, 0x29, 0x43, 0x2b, 0x07, 0x1d, 0x95, 0x59, 0x59, 0x47, 0xfb,
    0xe5, 0xe9, 0x61, 0x47, 0x2f, 0x35, 0x7f, 0x17, 0x7f, 0xef, 0x7f, 0x95, 0x95, 0x71, 0xd3, 0xa3,
    0x0b, 0x71, 0xa3, 0xad, 0x0b, 0x3b, 0xb5, 0xfb, 0xa3, 0xbf, 0x4f, 0x83, 0x1d, 0xad, 0xe9, 0x2f,
    0x71, 0x65, 0xa3, 0xe5, 0x07, 0x35, 0x3d, 0x0d, 0xb5, 0xe9, 0xe5, 0x47, 0x3b, 0x9d, 0xef, 0x35,
    0xa3, 0xbf, 0xb3, 0xdf, 0x53, 0xd3, 0x97, 0x53, 0x49, 0x71, 0x07, 0x35, 0x61, 0x71, 0x2f, 0x43,
    0x2f, 0x11, 0xdf, 0x17, 0x97, 0xfb, 0x95, 0x3b, 0x7f, 0x6b, 0xd3, 0x25, 0xbf, 0xad, 0xc7, 0xc5,
    0xc5, 0xb5, 0x8b, 0xef, 0x2f, 0xd3, 0x07, 0x6b, 0x25, 0x49, 0x95, 0x25, 0x49, 0x6d, 0x71, 0xc7,
]

private let xlat1: [UInt8] = [
    0xa7, 0xbc, 0xc9, 0xad, 0x91, 0xdf, 0x85, 0xe5, 0xd4, 0x78, 0xd5, 0x17, 0x46, 0x7c, 0x29, 0x4c,
    0x4d, 0x03, 0xe9, 0x25, 0x68, 0x11, 0x86, 0xb3, 0xbd, 0xf7, 0x6f, 0x61, 0x22, 0xa2, 0x26, 0x34,
    0x2a, 0xbe, 0x1e, 0x46, 0x14, 0x68, 0x9d, 0x44, 0x18, 0xc2, 0x40, 0xf4, 0x7e, 0x5f, 0x1b, 0xad,
    0x0b, 0x94, 0xb6, 0x67, 0xb4, 0x0b, 0xe1, 0xea, 0x95, 0x9c, 0x66, 0xdc, 0xe7, 0x5d, 0x6c, 0x05,
    0xda, 0xd5, 0xdf, 0x7a, 0xef, 0xf6, 0xdb, 0x1f, 0x82, 0x4c, 0xc0, 0x68, 0x47, 0xa1, 0xbd, 0xee,
    0x39, 0x50, 0x56, 0x4a, 0xdd, 0xdf, 0xa5, 0xf8, 0xc6, 0xda, 0xca, 0x90, 0xca, 0x01, 0x42, 0x9d,
    0x8b, 0x0c, 0x73, 0x43, 0x75, 0x05, 0x94, 0xde, 0x24, 0xb3, 0x80, 0x34, 0xe5, 0x2c, 0xdc, 0x9b,
    0x3f, 0xca, 0x33, 0x45, 0xd0, 0xdb, 0x5f, 0xf5, 0x52, 0xc3, 0x21, 0xda, 0xe2, 0x22, 0x72, 0x6b,
    0x3e, 0xd0, 0x5b, 0xa8, 0x87, 0x8c, 0x06, 0x5d, 0x0f, 0xdd, 0x09, 0x19, 0x93, 0xd0, 0xb9, 0xfc,
    0x8b, 0x0f, 0x84, 0x60, 0x33, 0x1c, 0x9b, 0x45, 0xf1, 0xf0, 0xa3, 0x94, 0x3a, 0x12, 0x77, 0x33,
    0x4d, 0x44, 0x78, 0x28, 0x3c, 0x9e, 0xfd, 0x65, 0x57, 0x16, 0x94, 0x6b, 0xfb, 0x59, 0xd0, 0xc8,
    0x22, 0x36, 0xdb, 0xd2, 0x63, 0x98, 0x43, 0xa1, 0x04, 0x87, 0x86, 0xf7, 0xa6, 0x26, 0xbb, 0xd6,
    0x59, 0x4d, 0xbf, 0x6a, 0x2e, 0xaa, 0x2b, 0xef, 0xe6, 0x78, 0xb6, 0x4e, 0xe0, 0x2f, 0xdc, 0x7c,
    0xbe, 0x57, 0x19, 0x32, 0x7e, 0x2a, 0xd0, 0xb8, 0xba, 0x29, 0x00, 0x3c, 0x52, 0x7d, 0xa8, 0x49,
    0x3b, 0x2d, 0xeb, 0x25, 0x49, 0xfa, 0xa3, 0xaa, 0x39, 0xa7, 0xc5, 0xa7, 0x50, 0x11, 0x36, 0xfb,
    0xc6, 0x67, 0x4a, 0xf5, 0xa5, 0x12, 0x65, 0x7e, 0xb0, 0xdf, 0xaf, 0x4e, 0xb3, 0x61, 0x7f, 0x2f,
]
