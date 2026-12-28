import Foundation

/// Reader of the TIFF structure. It is the container of NEF and also the format of EXIF and the maker note.
struct TIFF {
    struct Entry {
        let type: UInt16
        let count: Int
        let data: Data
        /// Position of the value from the beginning of the byte source.
        let offset: Int
        let bigEndian: Bool

        var integers: [Int] {
            switch type {
            case 1, 6, 7:
                return data.map { Int($0) }
            case 3, 8:
                return (0..<count).map { Int(data.uint16($0 * 2, bigEndian: bigEndian)) }
            case 4, 9, 13:
                return (0..<count).map { Int(data.uint32($0 * 4, bigEndian: bigEndian)) }
            default:
                return []
            }
        }

        var integer: Int? { integers.first }

        var rationals: [Double] {
            guard type == 5 || type == 10 else { return integers.map(Double.init) }
            return (0..<count).map { index in
                let numerator = data.uint32(index * 8, bigEndian: bigEndian)
                let denominator = data.uint32(index * 8 + 4, bigEndian: bigEndian)
                if type == 10 {
                    return Double(Int32(bitPattern: numerator)) / Double(Int32(bitPattern: denominator))
                }
                return Double(numerator) / Double(denominator)
            }
        }

        var string: String {
            String(decoding: data.prefix { $0 != 0 }, as: UTF8.self).trimmingCharacters(in: .whitespaces)
        }
    }

    typealias Directory = [UInt16: Entry]

    enum Tag {
        static let stripOffsets: UInt16 = 0x0111
        static let stripByteCounts: UInt16 = 0x0117
        static let tileOffsets: UInt16 = 0x0144
        static let tileByteCounts: UInt16 = 0x0145
        static let subIFDs: UInt16 = 0x014a
        static let jpegOffset: UInt16 = 0x0201
        static let jpegLength: UInt16 = 0x0202
        static let exifIFD: UInt16 = 0x8769
        static let gpsIFD: UInt16 = 0x8825
        static let makerNote: UInt16 = 0x927c
    }

    let bigEndian: Bool
    private let source: any ByteSource
    private let base: Int
    private let firstDirectory: Int

    /// Reads the header at the base. All offsets in the structure are relative to the base.
    init(_ source: any ByteSource, base: Int = 0) throws {
        let header = try source.read(at: base, count: 8)
        bigEndian = try Self.isBigEndian(header.ascii(0, 2))
        guard header.uint16(2, bigEndian: bigEndian) == 42 else { throw ImageFormatError("not TIFF") }
        self.source = source
        self.base = base
        firstDirectory = Int(header.uint32(4, bigEndian: bigEndian))
    }

    /// Reads the structure which doesn't have the header of TIFF. All offsets in the structure are relative to the base.
    init(_ source: any ByteSource, base: Int, byteOrder: String, firstDirectory: Int) throws {
        bigEndian = try Self.isBigEndian(byteOrder)
        self.source = source
        self.base = base
        self.firstDirectory = firstDirectory
    }

    private static func isBigEndian(_ byteOrder: String) throws -> Bool {
        switch byteOrder {
        case "MM": return true
        case "II": return false
        default: throw ImageFormatError("not TIFF")
        }
    }

    /// The directories which are chained from the header and their descendants.
    func directories() throws -> [Directory] {
        var result: [Directory] = []
        var visited: Set<Int> = []
        var queue = [firstDirectory]
        while !queue.isEmpty, result.count < 64 {
            let offset = queue.removeFirst()
            guard offset != 0, visited.insert(offset).inserted else { continue }
            let (directory, next) = try self.directory(at: offset)
            result.append(directory)
            queue.append(contentsOf: directory[Tag.subIFDs]?.integers ?? [])
            queue.append(next)
        }
        return result
    }

    func directory(at offset: Int) throws -> (Directory, next: Int) {
        let count = Int(try source.read(at: base + offset, count: 2).uint16(0, bigEndian: bigEndian))
        let bytes = try source.read(at: base + offset + 2, count: count * 12)
        var directory: Directory = [:]
        for index in 0..<count {
            let position = index * 12
            let type = bytes.uint16(position + 2, bigEndian: bigEndian)
            let valueCount = Int(bytes.uint32(position + 4, bigEndian: bigEndian))
            guard let size = Self.sizes[type] else { continue }
            let length = size * valueCount
            var valueOffset = base + offset + 2 + position + 8
            if length > 4 {
                valueOffset = base + Int(bytes.uint32(position + 8, bigEndian: bigEndian))
            }
            guard let data = try ignoringFormatError({ try source.read(at: valueOffset, count: length) }) else { continue }
            directory[bytes.uint16(position, bigEndian: bigEndian)] = Entry(
                type: type, count: valueCount, data: data, offset: valueOffset, bigEndian: bigEndian)
        }
        let next = try ignoringFormatError { try source.read(at: base + offset + 2 + count * 12, count: 4).uint32(0, bigEndian: bigEndian) }
        return (directory, Int(next ?? 0))
    }

    private static let sizes: [UInt16: Int] = [1: 1, 2: 1, 3: 2, 4: 4, 5: 8, 6: 1, 7: 1, 8: 2, 9: 4, 10: 8, 11: 4, 12: 8, 13: 4]
}
