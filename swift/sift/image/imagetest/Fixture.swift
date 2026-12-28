import CoreGraphics
import Foundation
import ImageIO
import SiftImage
import UniformTypeIdentifiers

public enum MakerNoteValue: Sendable {
    case ascii(String)
    case short(Int)
    case undefined([UInt8])
}

/// Describes the photo which is generated for the tests.
public struct PhotoFixture: Sendable {
    public var width = 600
    public var height = 400
    /// Red, green and blue of the whole image.
    public var color: [Double] = [0.2, 0.4, 0.8]
    public var orientation = 1
    public var dateTime: String? = "2026:03:04 05:06:07"
    public var offset: String? = "+09:00"
    public var fraction: String?
    public var model = "NIKON Z 9"
    public var lensModel: String?
    public var focalLength = 50.0
    public var focalLength35mm: Int?
    public var aperture = 2.8
    public var shutterSpeed = 1.0 / 250
    /// The sensitivity which doesn't fit in 16 bits is recorded in another tag like the cameras.
    public var iso = 400
    /// The value of EXIF such as 1, which is the manual exposure.
    public var exposureProgram: Int?
    /// The value of EXIF such as 5, which is the pattern metering.
    public var meteringMode: Int?
    public var exposureBias: Double?
    public var coordinate: Coordinate?
    public var direction: Double?
    /// "T" is the true north and "M" is the magnetic north.
    public var directionRef: String?
    public var gpsDate: String?
    public var gpsTime: String?
    public var serialNumber = "2001234"
    public var shutterCount = 98765
    /// The number which identifies the lens of Z mount.
    public var zLensID: UInt16 = 0
    /// The first 7 bytes of the identifier of the lens of F mount.
    public var fLensID: [UInt8] = []
    public var lensType: UInt8 = 0
    /// The 2 bytes which identify the lens of GR. The maker note is the format of GR when it is set.
    public var grLensID: [UInt8] = []
    public var nikonColorSpace: UInt16 = 1
    /// The other tags of the maker note.
    public var makerNoteValues: [UInt16: MakerNoteValue] = [:]
    /// The content of the raw data. The photos which have the same seed are the same image.
    public var seed: UInt8 = 1

    public init() {}

    public func write(to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        switch ImageKind(pathExtension: url.pathExtension) {
        case .raw: try nef().write(to: url)
        case .jpeg: try (grLensID.isEmpty ? encoded(.jpeg) : jpegWithMakerNote()).write(to: url)
        case .heif: try encoded(.heic).write(to: url)
        case nil: throw CocoaError(.fileWriteUnsupportedScheme)
        }
    }

    public func image(width: Int, height: Int, colorSpace: CGColorSpace = CGColorSpace(name: CGColorSpace.sRGB)!) -> CGImage {
        let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        context.setFillColor(CGColor(srgbRed: color[0], green: color[1], blue: color[2], alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        // The mark at the upper left corner shows the direction of the image.
        context.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: height * 3 / 4, width: width / 4, height: height / 4))
        return context.makeImage()!
    }

    /// Encodes the image with the metadata by ImageIO.
    public func encoded(_ type: UTType) throws -> Data {
        var exif: [CFString: Any] = [
            kCGImagePropertyExifFocalLength: focalLength,
            kCGImagePropertyExifFNumber: aperture,
            kCGImagePropertyExifExposureTime: shutterSpeed,
            kCGImagePropertyExifISOSpeedRatings: [min(iso, 65535)],
        ]
        if iso > 65535 {
            exif[kCGImagePropertyExifRecommendedExposureIndex] = iso
        }
        exif[kCGImagePropertyExifDateTimeOriginal] = dateTime
        exif[kCGImagePropertyExifOffsetTimeOriginal] = offset
        exif[kCGImagePropertyExifSubsecTimeOriginal] = fraction
        exif[kCGImagePropertyExifLensModel] = lensModel
        exif[kCGImagePropertyExifFocalLenIn35mmFilm] = focalLength35mm
        exif[kCGImagePropertyExifExposureProgram] = exposureProgram
        exif[kCGImagePropertyExifMeteringMode] = meteringMode
        exif[kCGImagePropertyExifExposureBiasValue] = exposureBias
        var gps: [CFString: Any] = [:]
        if let coordinate {
            gps[kCGImagePropertyGPSLatitude] = abs(coordinate.latitude)
            gps[kCGImagePropertyGPSLatitudeRef] = coordinate.latitude < 0 ? "S" : "N"
            gps[kCGImagePropertyGPSLongitude] = abs(coordinate.longitude)
            gps[kCGImagePropertyGPSLongitudeRef] = coordinate.longitude < 0 ? "W" : "E"
        }
        gps[kCGImagePropertyGPSImgDirection] = direction
        gps[kCGImagePropertyGPSImgDirectionRef] = directionRef
        gps[kCGImagePropertyGPSDateStamp] = gpsDate
        gps[kCGImagePropertyGPSTimeStamp] = gpsTime
        let properties: [CFString: Any] = [
            kCGImagePropertyOrientation: orientation,
            kCGImagePropertyExifDictionary: exif,
            kCGImagePropertyGPSDictionary: gps,
            kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFMake: "NIKON CORPORATION", kCGImagePropertyTIFFModel: model],
        ]
        return try encode(image(width: width, height: height), type: type, properties: properties)
    }

    /// Builds the segment of EXIF because ImageIO doesn't write the maker note.
    public func jpegWithMakerNote() throws -> Data {
        var tiff = TIFFWriter()
        let main = tiff.directory(metadataEntries(&tiff))
        let exif = Data("Exif\0\0".utf8) + tiff.finish(first: main)
        let length = exif.count + 2
        let jpeg = try encode(image(width: width, height: height), type: .jpeg, properties: [:])
        return jpeg.prefix(2) + Data([0xff, 0xe1, UInt8(length >> 8), UInt8(length & 0xff)]) + exif + jpeg.dropFirst(2)
    }

    /// Builds the TIFF structure which has the same layout as NEF. The raw data can't be developed.
    public func nef() throws -> Data {
        var tiff = TIFFWriter()
        let small = try encode(image(width: 160, height: 120, colorSpace: CGColorSpaceCreateDeviceRGB()), type: .jpeg, properties: [:])
        let large = try encode(image(width: width, height: height, colorSpace: CGColorSpaceCreateDeviceRGB()), type: .jpeg, properties: [:])
        let raw = Data((0..<4096).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ Int(seed) &* 7) })

        let previewIFD = tiff.directory([
            .init(0x0103, short: [6]), .init(0x0201, long: [tiff.append(large)]), .init(0x0202, long: [large.count]),
        ])
        let rawIFD = tiff.directory([
            .init(0x00fe, long: [0]), .init(0x0100, long: [width + 24]), .init(0x0101, long: [height + 16]), .init(0x0102, short: [14]),
            .init(0x0103, short: [34713]), .init(0x0106, short: [32803]), .init(0x0111, long: [tiff.append(raw)]),
            .init(0x0115, short: [1]), .init(0x0116, long: [height]), .init(0x0117, long: [raw.count]),
        ])

        let main: [TIFFWriter.Entry] = [
            .init(0x00fe, long: [1]), .init(0x0100, long: [160]), .init(0x0101, long: [120]), .init(0x0102, short: [8, 8, 8]),
            .init(0x0103, short: [6]), .init(0x0106, short: [6]), .init(0x0201, long: [tiff.append(small)]), .init(0x0202, long: [small.count]),
            .init(0x014a, long: [previewIFD, rawIFD]),
        ]
        let metadata = metadataEntries(&tiff)
        let mainIFD = tiff.directory(main + metadata)
        return tiff.finish(first: mainIFD)
    }

    /// The entries of the main directory. The directories of EXIF and GPS are appended to the structure.
    private func metadataEntries(_ tiff: inout TIFFWriter) -> [TIFFWriter.Entry] {
        var exif: [TIFFWriter.Entry] = [
            .init(0x829a, rational: [shutterSpeed]), .init(0x829d, rational: [aperture]), .init(0x8827, short: [min(iso, 65535)]),
            .init(0x920a, rational: [focalLength]), .init(0x927c, undefined: makerNote()),
        ]
        if let exposureProgram { exif.append(.init(0x8822, short: [exposureProgram])) }
        if iso > 65535 { exif.append(.init(0x8832, long: [iso])) }
        if let dateTime { exif.append(.init(0x9003, ascii: dateTime)) }
        if let offset { exif.append(.init(0x9011, ascii: offset)) }
        if let exposureBias { exif.append(.init(0x9204, signedRational: [exposureBias])) }
        if let meteringMode { exif.append(.init(0x9207, short: [meteringMode])) }
        if let fraction { exif.append(.init(0x9291, ascii: fraction)) }
        if let focalLength35mm { exif.append(.init(0xa405, short: [focalLength35mm])) }
        if let lensModel { exif.append(.init(0xa434, ascii: lensModel)) }
        var entries: [TIFFWriter.Entry] = [
            .init(0x010f, ascii: "NIKON CORPORATION"), .init(0x0110, ascii: model), .init(0x0112, short: [orientation]),
            .init(0x8769, long: [tiff.directory(exif)]),
        ]
        if coordinate != nil || direction != nil {
            entries.append(.init(0x8825, long: [tiff.directory(gpsEntries())]))
        }
        return entries
    }

    private func gpsEntries() -> [TIFFWriter.Entry] {
        func degrees(_ value: Double) -> [Double] {
            let value = abs(value)
            let minutes = (value - value.rounded(.down)) * 60
            return [value.rounded(.down), minutes.rounded(.down), (minutes - minutes.rounded(.down)) * 60]
        }
        var entries: [TIFFWriter.Entry] = [.init(0x0000, byte: [2, 3, 0, 0])]
        if let coordinate {
            entries.append(.init(0x0001, ascii: coordinate.latitude < 0 ? "S" : "N"))
            entries.append(.init(0x0002, rational: degrees(coordinate.latitude)))
            entries.append(.init(0x0003, ascii: coordinate.longitude < 0 ? "W" : "E"))
            entries.append(.init(0x0004, rational: degrees(coordinate.longitude)))
        }
        if let gpsTime {
            entries.append(.init(0x0007, rational: gpsTime.split(separator: ":").compactMap { Double($0) }))
        }
        if let direction {
            if let directionRef { entries.append(.init(0x0010, ascii: directionRef)) }
            entries.append(.init(0x0011, rational: [direction]))
        }
        if let gpsDate {
            entries.append(.init(0x001d, ascii: gpsDate))
        }
        return entries
    }

    private func makerNote() -> Data {
        let entries = makerNoteValues.map { tag, value -> TIFFWriter.Entry in
            switch value {
            case .ascii(let text): .init(tag, ascii: text)
            case .short(let number): .init(tag, short: [number])
            case .undefined(let bytes): .init(tag, undefined: Data(bytes))
            }
        }
        if !grLensID.isEmpty {
            // The values have to be inline, so that the directory begins just after the header.
            var tiff = TIFFWriter()
            let directory = tiff.directory([.init(0x003f, byte: grLensID + [0, 0])] + entries)
            return Data("RICOH\0II".utf8) + tiff.finish(first: directory).dropFirst(8)
        }
        var lensData = Data("0800".utf8) + Data(count: 0x60)
        for (index, byte) in fLensID.enumerated() {
            lensData[0x0d + index] = byte
        }
        lensData[0x30] = UInt8(zLensID & 0xff)
        lensData[0x31] = UInt8(zLensID >> 8)
        lensData = MakerNote.decrypt(lensData, from: 4, serial: UInt32(serialNumber) ?? 0x60, count: UInt32(shutterCount))
        var tiff = TIFFWriter()
        let directory = tiff.directory([
            .init(0x001d, ascii: serialNumber), .init(0x001e, short: [Int(nikonColorSpace)]), .init(0x0045, short: [12, 8, width, height]),
            .init(0x0083, byte: [lensType]),
            .init(0x0098, undefined: lensData), .init(0x00a7, long: [shutterCount]),
        ] + entries)
        return Data("Nikon\0".utf8) + Data([2, 0x11, 0, 0]) + tiff.finish(first: directory)
    }

    private func encode(_ image: CGImage, type: UTType, properties: [CFString: Any]) throws -> Data {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil) else {
            throw CocoaError(.fileWriteUnsupportedScheme)
        }
        CGImageDestinationAddImage(destination, image, properties as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { throw CocoaError(.fileWriteUnknown) }
        return data as Data
    }
}

struct TIFFWriter {
    struct Entry {
        let tag: UInt16
        let type: UInt16
        let count: Int
        let data: Data

        init(_ tag: UInt16, short values: [Int]) {
            self.init(tag, type: 3, count: values.count, data: values.reduce(into: Data()) { $0.append(uint16: $1) })
        }

        init(_ tag: UInt16, long values: [Int]) {
            self.init(tag, type: 4, count: values.count, data: values.reduce(into: Data()) { $0.append(uint32: $1) })
        }

        init(_ tag: UInt16, rational values: [Double]) {
            let data = values.reduce(into: Data()) { data, value in
                let denominator = value < 1 ? 1_000_000 : 10_000
                data.append(uint32: Int((value * Double(denominator)).rounded()))
                data.append(uint32: denominator)
            }
            self.init(tag, type: 5, count: values.count, data: data)
        }

        init(_ tag: UInt16, signedRational values: [Double]) {
            let data = values.reduce(into: Data()) { data, value in
                data.append(uint32: Int((value * 1_000_000).rounded()))
                data.append(uint32: 1_000_000)
            }
            self.init(tag, type: 10, count: values.count, data: data)
        }

        init(_ tag: UInt16, ascii value: String) {
            self.init(tag, type: 2, count: value.utf8.count + 1, data: Data(value.utf8) + [0])
        }

        init(_ tag: UInt16, byte values: [UInt8]) {
            self.init(tag, type: 1, count: values.count, data: Data(values))
        }

        init(_ tag: UInt16, undefined data: Data) {
            self.init(tag, type: 7, count: data.count, data: data)
        }

        private init(_ tag: UInt16, type: UInt16, count: Int, data: Data) {
            self.tag = tag
            self.type = type
            self.count = count
            self.data = data
        }
    }

    private var body = Data(count: 8)

    mutating func append(_ data: Data) -> Int {
        if body.count % 2 == 1 {
            body.append(0)
        }
        defer { body.append(data) }
        return body.count
    }

    mutating func directory(_ entries: [Entry]) -> Int {
        var table = Data()
        table.append(uint16: entries.count)
        for entry in entries.sorted(by: { $0.tag < $1.tag }) {
            table.append(uint16: Int(entry.tag))
            table.append(uint16: Int(entry.type))
            table.append(uint32: entry.count)
            if entry.data.count <= 4 {
                table.append(entry.data + Data(count: 4 - entry.data.count))
            } else {
                table.append(uint32: append(entry.data))
            }
        }
        table.append(uint32: 0)
        return append(table)
    }

    func finish(first: Int) -> Data {
        var header = Data("II".utf8)
        header.append(uint16: 42)
        header.append(uint32: first)
        return header + body.dropFirst(8)
    }
}

extension Data {
    fileprivate mutating func append(uint16 value: Int) {
        append(contentsOf: [UInt8(value & 0xff), UInt8(value >> 8 & 0xff)])
    }

    fileprivate mutating func append(uint32 value: Int) {
        append(contentsOf: (0..<4).map { UInt8(value >> ($0 * 8) & 0xff) })
    }
}
