import Foundation

/// Reader of the item structure of HEIF which is stored in the meta box.
struct HEIF {
    struct Item {
        let type: String
        var extents: [Range<Int>]
    }

    let items: [Item]

    init(_ source: any ByteSource) throws {
        guard let meta = try Self.boxes(source, 0..<source.count).first(where: { $0.type == "meta" }) else {
            throw ImageFormatError("no meta box")
        }
        var types: [Int: String] = [:]
        var extents: [Int: [Range<Int>]] = [:]
        for box in try Self.boxes(source, meta.body.dropFirst(4)) {
            switch box.type {
            case "iinf":
                types = try Self.itemTypes(source, box.body)
            case "iloc":
                extents = try Self.itemExtents(try source.read(at: box.body.lowerBound, count: box.body.count))
            default:
                break
            }
        }
        items = types.keys.sorted().map { Item(type: types[$0]!, extents: extents[$0] ?? []) }
    }

    private static func boxes(_ source: any ByteSource, _ range: Range<Int>) throws -> [(type: String, body: Range<Int>)] {
        var result: [(String, Range<Int>)] = []
        var offset = range.lowerBound
        while offset + 8 <= range.upperBound {
            let header = try source.read(at: offset, count: min(16, range.upperBound - offset))
            var size = Int(header.uint32(0))
            var headerSize = 8
            if size == 1, header.count == 16 {
                size = Int(header.uint32(8)) << 32 | Int(header.uint32(12))
                headerSize = 16
            } else if size == 0 {
                size = range.upperBound - offset
            }
            guard size >= headerSize, size <= range.upperBound - offset else { break }
            result.append((header.ascii(4, 4), offset + headerSize..<offset + size))
            offset += size
        }
        return result
    }

    private static func itemTypes(_ source: any ByteSource, _ body: Range<Int>) throws -> [Int: String] {
        let version = try source.read(at: body.lowerBound, count: 4).uint8(0)
        var result: [Int: String] = [:]
        for box in try boxes(source, body.dropFirst(version == 0 ? 6 : 8)) where box.type == "infe" {
            let data = try source.read(at: box.body.lowerBound, count: min(16, box.body.count))
            switch data.first {
            case 2 where data.count >= 12:
                result[Int(data.uint16(4))] = data.ascii(8, 4)
            case 3 where data.count >= 14:
                result[Int(data.uint32(4))] = data.ascii(10, 4)
            default:
                break
            }
        }
        return result
    }

    private static func itemExtents(_ data: Data) throws -> [Int: [Range<Int>]] {
        var position = 0
        func next(_ size: Int) throws -> Int {
            guard position + size <= data.count else { throw ImageFormatError("broken iloc") }
            defer { position += size }
            return (0..<size).reduce(0) { $0 << 8 | Int(data.uint8(position + $1)) }
        }
        let version = try next(1)
        _ = try next(3)
        let sizes = try next(2)
        let offsetSize = sizes >> 12 & 0xf
        let lengthSize = sizes >> 8 & 0xf
        let baseOffsetSize = sizes >> 4 & 0xf
        let indexSize = version == 0 ? 0 : sizes & 0xf
        let itemCount = try next(version < 2 ? 2 : 4)
        var result: [Int: [Range<Int>]] = [:]
        for _ in 0..<itemCount {
            let id = try next(version < 2 ? 2 : 4)
            let constructionMethod = version == 0 ? 0 : try next(2) & 0xf
            _ = try next(2)
            let baseOffset = try next(baseOffsetSize)
            let extentCount = try next(2)
            for _ in 0..<extentCount {
                _ = try next(indexSize)
                let offset = try next(offsetSize)
                let length = try next(lengthSize)
                let limit = 1 << 48
                guard (0..<limit).contains(baseOffset), (0..<limit).contains(offset), (0..<limit).contains(length) else {
                    throw ImageFormatError("broken iloc")
                }
                if constructionMethod == 0 {
                    result[id, default: []].append(baseOffset + offset..<baseOffset + offset + length)
                }
            }
        }
        return result
    }
}
