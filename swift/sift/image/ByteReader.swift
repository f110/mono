import Foundation

public struct ImageFormatError: Error, CustomStringConvertible, LocalizedError {
    public let description: String

    public var errorDescription: String? { description }

    init(_ description: String) {
        self.description = description
    }
}

/// Returns nil when the content is broken. The errors of the I/O are thrown because the file may be readable later.
func ignoringFormatError<T>(_ body: () throws -> T?) throws -> T? {
    do {
        return try body()
    } catch is ImageFormatError {
        return nil
    }
}

/// Random access to bytes. The structures of the image files are parsed without loading the whole file.
protocol ByteSource {
    var count: Int { get }
    func read(at offset: Int, count: Int) throws -> Data
}

struct DataSource: ByteSource {
    private let data: Data

    init(_ data: Data) {
        self.data = data
    }

    var count: Int { data.count }

    func read(at offset: Int, count: Int) throws -> Data {
        guard offset >= 0, count >= 0, offset <= data.count, count <= data.count - offset else {
            throw ImageFormatError("out of range: \(offset)+\(count) of \(data.count)")
        }
        return Data(data[data.startIndex + offset..<data.startIndex + offset + count])
    }
}

final class FileSource: ByteSource {
    let count: Int
    private let descriptor: Int32

    init(url: URL) throws {
        descriptor = open(url.path, O_RDONLY | O_CLOEXEC)
        guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        var info = stat()
        guard fstat(descriptor, &info) == 0 else {
            let code = errno
            close(descriptor)
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
        count = Int(info.st_size)
    }

    deinit {
        close(descriptor)
    }

    func read(at offset: Int, count: Int) throws -> Data {
        guard offset >= 0, count >= 0, offset <= self.count, count <= self.count - offset else {
            throw ImageFormatError("out of range: \(offset)+\(count) of \(self.count)")
        }
        guard count > 0 else { return Data() }
        var data = Data(count: count)
        var done = 0
        try data.withUnsafeMutableBytes { buffer in
            while done < count {
                let n = pread(descriptor, buffer.baseAddress! + done, count - done, off_t(offset + done))
                if n < 0, errno == EINTR { continue }
                guard n > 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
                done += n
            }
        }
        return data
    }
}

extension Data {
    func uint8(_ offset: Int) -> UInt8 {
        self[startIndex + offset]
    }

    func uint16(_ offset: Int, bigEndian: Bool = true) -> UInt16 {
        let a = UInt16(uint8(offset))
        let b = UInt16(uint8(offset + 1))
        return bigEndian ? a << 8 | b : b << 8 | a
    }

    func uint32(_ offset: Int, bigEndian: Bool = true) -> UInt32 {
        let a = UInt32(uint16(offset, bigEndian: bigEndian))
        let b = UInt32(uint16(offset + 2, bigEndian: bigEndian))
        return bigEndian ? a << 16 | b : b << 16 | a
    }

    func ascii(_ offset: Int, _ length: Int) -> String {
        String(decoding: self[startIndex + offset..<startIndex + offset + length], as: UTF8.self)
    }
}
