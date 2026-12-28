import CoreGraphics
import CryptoKit
import Foundation
import ImageIO

public enum ImageKind: String, Sendable {
    case raw
    case jpeg
    case heif

    /// Returns nil when the file is not supported.
    public init?(pathExtension: String) {
        switch pathExtension.lowercased() {
        case "nef", "nrw", "dng", "arw", "cr2": self = .raw
        case "jpg", "jpeg": self = .jpeg
        case "heic", "heif", "hif": self = .heif
        default: return nil
        }
    }
}

public struct ImageHashes: Equatable, Sendable {
    /// SHA-256 of the whole file.
    public let content: Data
    /// SHA-256 of the image data without the metadata.
    public let image: Data
}

public struct Coordinate: Equatable, Sendable {
    public var latitude: Double
    public var longitude: Double

    public init(latitude: Double, longitude: Double) {
        self.latitude = latitude
        self.longitude = longitude
    }
}

/// The values are the same as EXIF.
public enum ExposureProgram: Int, Sendable {
    case manual = 1
    case program = 2
    case aperturePriority = 3
    case shutterPriority = 4
}

/// The values are the same as EXIF.
public enum MeteringMode: Int, Sendable {
    case average = 1
    case centerWeighted = 2
    case spot = 3
    case multiSpot = 4
    case pattern = 5
    case partial = 6
}

/// The metadata of the standard EXIF.
public struct BasicMetadata: Equatable, Sendable {
    /// Size after the orientation is applied.
    public var width = 0
    public var height = 0
    /// The wall clock of the camera as the seconds from the epoch, as if the time zone was UTC.
    public var capturedAt: Double?
    /// Seconds from UTC of the wall clock of the camera.
    public var utcOffset: Int?
    public var make: String?
    public var model: String?
    public var lensModel: String?
    public var focalLength: Double?
    public var focalLength35mm: Double?
    public var aperture: Double?
    /// Exposure time in seconds.
    public var shutterSpeed: Double?
    public var iso: Int?
    public var exposureProgram: ExposureProgram?
    public var meteringMode: MeteringMode?
    /// The compensation of the exposure in EV.
    public var exposureBias: Double?
    public var coordinate: Coordinate?
    public var altitude: Double?
    /// Direction of the camera in degrees from the true north. It is nil when the direction is recorded from the magnetic north
    /// because the declination is unknown.
    public var direction: Double?
    /// Time of the positioning in UTC.
    public var gpsTime: Double?

    public init() {}
}

/// A photo file. It never writes to the file.
public struct ImageFile: Sendable {
    public let url: URL
    public let kind: ImageKind

    /// Returns nil when the extension is not supported.
    public init?(url: URL) {
        guard let kind = ImageKind(pathExtension: url.pathExtension) else { return nil }
        self.url = url
        self.kind = kind
    }

    public func basicMetadata() throws -> BasicMetadata {
        if kind == .raw {
            return try rawMetadata()
        }
        let properties = try decode { CGImageSourceCopyPropertiesAtIndex($0, 0, nil) as? [CFString: Any] }
        let exif = properties[kCGImagePropertyExifDictionary] as? [CFString: Any] ?? [:]
        let tiff = properties[kCGImagePropertyTIFFDictionary] as? [CFString: Any] ?? [:]
        let gps = properties[kCGImagePropertyGPSDictionary] as? [CFString: Any] ?? [:]

        var result = BasicMetadata()
        result.width = properties[kCGImagePropertyPixelWidth] as? Int ?? 0
        result.height = properties[kCGImagePropertyPixelHeight] as? Int ?? 0
        if let orientation = properties[kCGImagePropertyOrientation] as? Int, orientation >= 5 {
            swap(&result.width, &result.height)
        }
        if let text = exif[kCGImagePropertyExifDateTimeOriginal] as? String ?? tiff[kCGImagePropertyTIFFDateTime] as? String {
            result.capturedAt = Self.parseTime(text, fraction: exif[kCGImagePropertyExifSubsecTimeOriginal] as? String)
        }
        let offset = exif[kCGImagePropertyExifOffsetTimeOriginal] ?? exif[kCGImagePropertyExifOffsetTime]
        result.utcOffset = (offset as? String).flatMap(Self.parseOffset)
        result.make = Self.text(tiff[kCGImagePropertyTIFFMake])
        result.model = Self.text(tiff[kCGImagePropertyTIFFModel])
        result.lensModel = Self.text(exif[kCGImagePropertyExifLensModel])
        result.focalLength = Self.positive(exif[kCGImagePropertyExifFocalLength])
        result.focalLength35mm = Self.positive(exif[kCGImagePropertyExifFocalLenIn35mmFilm])
        result.aperture = Self.positive(exif[kCGImagePropertyExifFNumber])
        result.shutterSpeed = Self.positive(exif[kCGImagePropertyExifExposureTime])
        result.iso = Self.iso(
            (exif[kCGImagePropertyExifISOSpeedRatings] as? [Int])?.first, sensitivity: exif[kCGImagePropertyExifRecommendedExposureIndex] as? Int)
        result.exposureProgram = (exif[kCGImagePropertyExifExposureProgram] as? Int).flatMap(ExposureProgram.init)
        result.meteringMode = (exif[kCGImagePropertyExifMeteringMode] as? Int).flatMap(MeteringMode.init)
        result.exposureBias = Self.finite(exif[kCGImagePropertyExifExposureBiasValue])

        if let latitude = gps[kCGImagePropertyGPSLatitude] as? Double, let longitude = gps[kCGImagePropertyGPSLongitude] as? Double {
            result.coordinate = Self.coordinate(
                latitude: latitude, latitudeRef: gps[kCGImagePropertyGPSLatitudeRef] as? String,
                longitude: longitude, longitudeRef: gps[kCGImagePropertyGPSLongitudeRef] as? String)
        }
        if let altitude = gps[kCGImagePropertyGPSAltitude] as? Double {
            result.altitude = gps[kCGImagePropertyGPSAltitudeRef] as? Int == 1 ? -altitude : altitude
        }
        result.direction = Self.direction(gps[kCGImagePropertyGPSImgDirection] as? Double, ref: gps[kCGImagePropertyGPSImgDirectionRef] as? String)
        if let date = gps[kCGImagePropertyGPSDateStamp] as? String, let time = gps[kCGImagePropertyGPSTimeStamp] as? String {
            result.gpsTime = Self.parseTime("\(date) \(time)")
        }
        return result
    }

    /// Returns nil when the file doesn't have the maker note of the known format.
    public func makerNote() throws -> MakerNote? {
        let source = try FileSource(url: url)
        let exifSource: any ByteSource
        switch kind {
        case .raw:
            exifSource = source
        case .jpeg:
            guard let data = try JPEG(source).exif else { return nil }
            exifSource = DataSource(data)
        case .heif:
            guard let extent = try HEIF(source).items.first(where: { $0.type == "Exif" })?.extents.first, extent.count > 4 else { return nil }
            let data = try source.read(at: extent.lowerBound, count: extent.count)
            let header = 4 + Int(data.uint32(0))
            guard header < data.count else { return nil }
            exifSource = DataSource(data.dropFirst(header))
        }
        let tiff = try TIFF(exifSource)
        guard let main = try tiff.directories().first, let exifOffset = main[TIFF.Tag.exifIFD]?.integer,
            let makerNote = try tiff.directory(at: exifOffset).0[TIFF.Tag.makerNote]
        else { return nil }
        return try MakerNote(exifSource, offset: makerNote.offset, model: main[0x0110]?.string ?? "")
    }

    /// Calculates both hashes by reading the file once.
    public func hashes() throws -> ImageHashes {
        let source = try FileSource(url: url)
        let ranges = (try ignoringFormatError { try imageDataRanges(source) } ?? [])
            .map { $0.clamped(to: 0..<source.count) }
            .filter { !$0.isEmpty }
            .sorted { $0.lowerBound < $1.lowerBound }
        var content = SHA256()
        var image = SHA256()
        let chunkSize = 4 << 20
        var next = 0
        for offset in stride(from: 0, to: source.count, by: chunkSize) {
            let chunk = offset..<min(offset + chunkSize, source.count)
            let data = try source.read(at: chunk.lowerBound, count: chunk.count)
            content.update(data: data)
            while next < ranges.count, ranges[next].upperBound <= chunk.lowerBound {
                next += 1
            }
            for range in ranges[next...].prefix(while: { $0.lowerBound < chunk.upperBound }) {
                let part = range.clamped(to: chunk)
                image.update(data: data[part.lowerBound - offset..<part.upperBound - offset])
            }
        }
        let contentHash = Data(content.finalize())
        return ImageHashes(content: contentHash, image: ranges.isEmpty ? contentHash : Data(image.finalize()))
    }

    /// Decodes the image which fits in the square of the size. RAW files are not developed when they have the embedded preview.
    public func preview(maxPixelSize: Int) throws -> CGImage {
        if kind == .raw, let image = try ignoringFormatError({ try embeddedPreview(maxPixelSize: maxPixelSize) }) {
            return image
        }
        return try decode { Self.thumbnail($0, maxPixelSize: maxPixelSize) }
    }

    /// ImageIO doesn't tell the reason of the failure, so that the file is read again to throw the error of the I/O.
    private func decode<T>(_ body: (CGImageSource) -> T?) throws -> T {
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        if let source = CGImageSourceCreateWithURL(url as CFURL, options), let result = body(source) {
            return result
        }
        let file = try FileSource(url: url)
        guard let source = CGImageSourceCreateWithData(try file.read(at: 0, count: file.count) as CFData, options), let result = body(source) else {
            throw ImageFormatError("ImageIO can't read \(url.lastPathComponent)")
        }
        return result
    }

    /// ImageIO doesn't return the metadata of the RAW files of unknown compression, so that they are read from the structure.
    private func rawMetadata() throws -> BasicMetadata {
        let tiff = try TIFF(try FileSource(url: url))
        let directories = try tiff.directories()
        let main = directories.first ?? [:]
        let exif = try main[TIFF.Tag.exifIFD]?.integer.map { try tiff.directory(at: $0).0 } ?? [:]
        let gps = try main[TIFF.Tag.gpsIFD]?.integer.map { try tiff.directory(at: $0).0 } ?? [:]

        var result = BasicMetadata()
        let sizes = directories.map { ($0[0x0100]?.integer ?? 0, $0[0x0101]?.integer ?? 0) }
        (result.width, result.height) = sizes.max { Double($0.0) * Double($0.1) < Double($1.0) * Double($1.1) } ?? (0, 0)
        if let size = try ignoringFormatError({ try makerNote() })?.cropSize {
            (result.width, result.height) = (size.width, size.height)
        }
        if let orientation = main[0x0112]?.integer, orientation >= 5 {
            swap(&result.width, &result.height)
        }
        result.capturedAt = (exif[0x9003] ?? main[0x0132]).flatMap { Self.parseTime($0.string, fraction: exif[0x9291]?.string) }
        result.utcOffset = (exif[0x9011] ?? exif[0x9010]).flatMap { Self.parseOffset($0.string) }
        result.make = Self.text(main[0x010f]?.string)
        result.model = Self.text(main[0x0110]?.string)
        result.lensModel = Self.text(exif[0xa434]?.string)
        result.focalLength = Self.positive(exif[0x920a]?.rationals.first)
        result.focalLength35mm = Self.positive(exif[0xa405]?.rationals.first)
        result.aperture = Self.positive(exif[0x829d]?.rationals.first)
        result.shutterSpeed = Self.positive(exif[0x829a]?.rationals.first)
        result.iso = Self.iso(exif[0x8827]?.integer, sensitivity: exif[0x8832]?.integer)
        result.exposureProgram = exif[0x8822]?.integer.flatMap(ExposureProgram.init)
        result.meteringMode = exif[0x9207]?.integer.flatMap(MeteringMode.init)
        result.exposureBias = Self.finite(exif[0x9204]?.rationals.first)

        func sexagesimal(_ tag: UInt16) -> Double? {
            guard let values = gps[tag]?.rationals, values.count == 3, values.allSatisfy(\.isFinite) else { return nil }
            return values[0] + values[1] / 60 + values[2] / 3600
        }
        if let latitude = sexagesimal(0x0002), let longitude = sexagesimal(0x0004) {
            result.coordinate = Self.coordinate(
                latitude: latitude, latitudeRef: gps[0x0001]?.string, longitude: longitude, longitudeRef: gps[0x0003]?.string)
        }
        if let altitude = gps[0x0006]?.rationals.first, altitude.isFinite {
            result.altitude = gps[0x0005]?.integer == 1 ? -altitude : altitude
        }
        result.direction = Self.direction(gps[0x0011]?.rationals.first, ref: gps[0x0010]?.string)
        if let date = gps[0x001d]?.string, let time = sexagesimal(0x0007) {
            result.gpsTime = Self.parseTime("\(date) 00:00:00").map { $0 + time * 3600 }
        }
        return result
    }

    /// The tag of ISO, which has 16 bits, is saturated in the high sensitivity.
    private static func iso(_ value: Int?, sensitivity: Int?) -> Int? {
        value == 65535 ? sensitivity ?? value : value
    }

    private static func direction(_ value: Double?, ref: String?) -> Double? {
        guard let value, value.isFinite, ref != "M" else { return nil }
        return value.truncatingRemainder(dividingBy: 360)
    }

    private static func coordinate(latitude: Double, latitudeRef: String?, longitude: Double, longitudeRef: String?) -> Coordinate? {
        let result = Coordinate(
            latitude: latitudeRef == "S" ? -abs(latitude) : latitude, longitude: longitudeRef == "W" ? -abs(longitude) : longitude)
        guard (-90...90).contains(result.latitude), (-180...180).contains(result.longitude) else { return nil }
        // The cameras record zero when the position isn't fixed.
        return result == Coordinate(latitude: 0, longitude: 0) ? nil : result
    }

    private func embeddedPreview(maxPixelSize: Int) throws -> CGImage? {
        let source = try FileSource(url: url)
        let directories = try TIFF(source).directories()
        let previews = directories.compactMap { directory -> Range<Int>? in
            guard let offset = directory[TIFF.Tag.jpegOffset]?.integer, let length = directory[TIFF.Tag.jpegLength]?.integer, length > 0 else { return nil }
            return offset..<offset + length
        }.sorted { $0.count < $1.count }
        for (index, range) in previews.enumerated() {
            let data = try source.read(at: range.lowerBound, count: range.count)
            guard let imageSource = CGImageSourceCreateWithData(data as CFData, nil),
                let properties = CGImageSourceCopyPropertiesAtIndex(imageSource, 0, nil) as? [CFString: Any],
                let width = properties[kCGImagePropertyPixelWidth] as? Int, let height = properties[kCGImagePropertyPixelHeight] as? Int,
                index == previews.count - 1 || max(width, height) >= maxPixelSize,
                var image = Self.thumbnail(imageSource, maxPixelSize: maxPixelSize)
            else { continue }
            // The preview of Nikon doesn't have the profile even if it is recorded in Adobe RGB.
            if try !JPEG(DataSource(data)).hasProfile, try ignoringFormatError({ try makerNote() })?.colorSpace == .adobeRGB,
                let colorSpace = CGColorSpace(name: CGColorSpace.adobeRGB1998), let converted = image.copy(colorSpace: colorSpace)
            {
                image = converted
            }
            guard properties[kCGImagePropertyOrientation] == nil, let orientation = directories.first?[0x0112]?.integer, orientation > 1 else {
                return image
            }
            return Self.apply(orientation: orientation, to: image)
        }
        return nil
    }

    private func imageDataRanges(_ source: any ByteSource) throws -> [Range<Int>] {
        switch kind {
        case .raw:
            let candidates = try TIFF(source).directories().map { directory -> [Range<Int>] in
                let offsets = (directory[TIFF.Tag.stripOffsets] ?? directory[TIFF.Tag.tileOffsets])?.integers ?? []
                let counts = (directory[TIFF.Tag.stripByteCounts] ?? directory[TIFF.Tag.tileByteCounts])?.integers ?? []
                return zip(offsets, counts).map { $0..<$0 + $1 }
            }
            return candidates.max { $0.reduce(0) { $0 + $1.count } < $1.reduce(0) { $0 + $1.count } } ?? []
        case .jpeg:
            return [try JPEG(source).scan]
        case .heif:
            return try HEIF(source).items.filter { $0.type != "Exif" && $0.type != "mime" }.flatMap(\.extents)
        }
    }

    private static func thumbnail(_ source: CGImageSource, maxPixelSize: Int) -> CGImage? {
        CGImageSourceCreateThumbnailAtIndex(
            source, 0,
            [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
            ] as CFDictionary)
    }

    private static func apply(orientation: Int, to image: CGImage) -> CGImage? {
        let width = CGFloat(image.width)
        let height = CGFloat(image.height)
        let transform: CGAffineTransform
        switch orientation {
        case 2: transform = CGAffineTransform(a: -1, b: 0, c: 0, d: 1, tx: width, ty: 0)
        case 3: transform = CGAffineTransform(a: -1, b: 0, c: 0, d: -1, tx: width, ty: height)
        case 4: transform = CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: height)
        case 5: transform = CGAffineTransform(a: 0, b: -1, c: -1, d: 0, tx: height, ty: width)
        case 6: transform = CGAffineTransform(a: 0, b: -1, c: 1, d: 0, tx: 0, ty: width)
        case 7: transform = CGAffineTransform(a: 0, b: 1, c: 1, d: 0, tx: 0, ty: 0)
        case 8: transform = CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: height, ty: 0)
        default: return image
        }
        let size = orientation >= 5 ? (image.height, image.width) : (image.width, image.height)
        let colorSpace = image.colorSpace.flatMap { $0.supportsOutput ? $0 : nil } ?? CGColorSpace(name: CGColorSpace.sRGB)!
        guard let context = CGContext(
            data: nil, width: size.0, height: size.1, bitsPerComponent: 8, bytesPerRow: 0, space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        else { return nil }
        context.concatenate(transform)
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage()
    }

    private static func text(_ value: Any?) -> String? {
        guard let text = (value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines.union(.controlCharacters)), !text.isEmpty else { return nil }
        return text
    }

    private static func finite(_ value: Any?) -> Double? {
        guard let value = value as? Double, value.isFinite else { return nil }
        return value
    }

    private static func positive(_ value: Any?) -> Double? {
        guard let value = finite(value), value > 0 else { return nil }
        return value
    }

    /// Parses "2026:01:02 03:04:05" or "2026:01:02 03:04:05.67".
    /// The fraction is the digits after the decimal point of the seconds. It is ignored when it has other characters.
    private static func parseTime(_ text: String, fraction: String? = nil) -> Double? {
        let parts = text.split(whereSeparator: { $0 == ":" || $0 == " " || $0 == "-" || $0 == "T" })
        guard parts.count >= 6 else { return nil }
        let numbers = parts.prefix(5).compactMap { Int($0) }
        guard numbers.count == 5, var seconds = Double(parts[5]), (1...9999).contains(numbers[0]), (1...12).contains(numbers[1]),
            (1...31).contains(numbers[2]), (0...23).contains(numbers[3]), (0...59).contains(numbers[4]), (0..<61).contains(seconds)
        else { return nil }
        let digits = fraction?.trimmingCharacters(in: .whitespaces) ?? ""
        if digits.allSatisfy({ ("0"..."9").contains($0) }) {
            seconds += Double("0.\(digits)") ?? 0
        }
        // http://howardhinnant.github.io/date_algorithms.html#days_from_civil
        let y = numbers[1] <= 2 ? numbers[0] - 1 : numbers[0]
        let era = y / 400
        let yearOfEra = y - era * 400
        let dayOfYear = (153 * (numbers[1] + (numbers[1] > 2 ? -3 : 9)) + 2) / 5 + numbers[2] - 1
        let days = era * 146097 + yearOfEra * 365 + yearOfEra / 4 - yearOfEra / 100 + dayOfYear - 719468
        return Double(days * 86400 + numbers[3] * 3600 + numbers[4] * 60) + seconds
    }

    private static func parseOffset(_ text: String) -> Int? {
        if text == "Z" { return 0 }
        guard let sign = text.first, sign == "+" || sign == "-" else { return nil }
        let parts = text.dropFirst().split(separator: ":").compactMap { Int($0) }
        guard parts.count == 2, (0...23).contains(parts[0]), (0...59).contains(parts[1]) else { return nil }
        return (sign == "-" ? -1 : 1) * (parts[0] * 3600 + parts[1] * 60)
    }
}

/// The segments of JPEG until the image data.
struct JPEG {
    /// The TIFF structure in the APP1 segment.
    private(set) var exif: Data?
    private(set) var hasProfile = false
    /// From the first SOS marker to the end of the file.
    let scan: Range<Int>

    init(_ source: any ByteSource) throws {
        guard try source.read(at: 0, count: 2) == Data([0xff, 0xd8]) else { throw ImageFormatError("not JPEG") }
        var offset = 2
        while true {
            let header = try source.read(at: offset, count: 4)
            guard header.uint8(0) == 0xff else { throw ImageFormatError("broken JPEG") }
            let marker = header.uint8(1)
            if marker == 0xff {
                offset += 1
                continue
            }
            if marker == 0xda {
                scan = offset..<source.count
                return
            }
            let length = Int(header.uint16(2))
            if marker == 0xe1, exif == nil, length > 8 {
                let segment = try source.read(at: offset + 4, count: length - 2)
                if segment.ascii(0, 4) == "Exif" {
                    exif = Data(segment.dropFirst(6))
                }
            }
            if marker == 0xe2, length > 14, try source.read(at: offset + 4, count: 11).ascii(0, 11) == "ICC_PROFILE" {
                hasProfile = true
            }
            offset += 2 + length
        }
    }
}
