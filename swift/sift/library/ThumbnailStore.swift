import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// The thumbnails which are stored as the files. The key is the hash of the content, so that they survive the rebuild of the catalog.
public struct ThumbnailStore: Sendable {
    public enum Size: Int, CaseIterable, Sendable {
        case small = 256
        /// It is also used to show the photo while the volume is offline.
        case large = 1024
    }

    private let directory: URL

    public init(directory: URL) {
        self.directory = directory
    }

    public func image(for hash: Data, size: Size) -> CGImage? {
        let options = [kCGImageSourceShouldCacheImmediately: true] as CFDictionary
        guard let source = CGImageSourceCreateWithURL(url(for: hash, size: size) as CFURL, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0, options)
    }

    func contains(_ hash: Data) -> Bool {
        Size.allCases.allSatisfy { FileManager.default.fileExists(atPath: url(for: hash, size: $0).path) }
    }

    /// Stores the thumbnails of all sizes. The image has to be larger than the largest size unless the photo is small.
    func store(_ image: CGImage, for hash: Data) throws {
        for size in Size.allCases {
            let url = url(for: hash, size: size)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            let data = NSMutableData()
            guard let destination = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else {
                throw CocoaError(.fileWriteUnknown)
            }
            let options: [CFString: Any] = [
                kCGImageDestinationLossyCompressionQuality: 0.8, kCGImageDestinationImageMaxPixelSize: min(size.rawValue, max(image.width, image.height)),
            ]
            CGImageDestinationAddImage(destination, image, options as CFDictionary)
            guard CGImageDestinationFinalize(destination) else { throw CocoaError(.fileWriteUnknown) }
            try (data as Data).write(to: url, options: .atomic)
        }
    }

    private func url(for hash: Data, size: Size) -> URL {
        let name = hash.map { String(format: "%02x", $0) }.joined()
        return directory.appendingPathComponent(String(name.prefix(2))).appendingPathComponent("\(name)-\(size.rawValue).jpg")
    }
}
