import CoreGraphics
import CryptoKit
import Foundation
import SiftImage
import SiftXMP

@testable import SiftLibrary

/// Fills the databases with a lot of photos whose files don't exist.
public enum LargeLibrary {
    public static func fill(_ catalog: Catalog, _ userStore: UserStore, count: Int, contentHashes: [Data] = []) throws {
        let lenses = ["NIKKOR Z 24-70mm f/2.8 S", "NIKKOR Z 180-600mm f/5.6-6.3 VR", "NIKKOR Z 50mm f/1.8 S", "NIKKOR Z 35mm f/1.8 S"]
        let focalLengths = [24.0, 35, 50, 70, 180, 400, 600]
        let places = ["日本 京都府 京都市東山区 清水一丁目", "日本 東京都 千代田区 丸の内一丁目", "日本 北海道 札幌市中央区 大通西一丁目"]
        try userStore.database.transaction {
            for index in 0..<count {
                _ = try userStore.fileID(at: FileLocation(volume: "disk", path: "\(index / 1000)/DSC_\(index).NEF"))
                if index % 50 == 0 {
                    try userStore.setTag("点数", .number(Double(index % 100)), of: [Int64(index + 1)])
                }
            }
        }
        try catalog.transaction {
            for index in 0..<count {
                var metadata = BasicMetadata()
                metadata.width = 8256
                metadata.height = 5504
                metadata.capturedAt = 1_500_000_000 + Double(index) * 2_500
                metadata.model = index % 5 == 0 ? "NIKON Z 8" : "NIKON Z 9"
                metadata.lensModel = lenses[index % lenses.count]
                metadata.focalLength = focalLengths[index % focalLengths.count]
                metadata.aperture = [1.8, 2.8, 4, 5.6, 8][index % 5]
                metadata.shutterSpeed = 1 / pow(2, Double(index % 12))
                metadata.iso = 100 << (index % 8)
                if index % 3 != 0 {
                    metadata.coordinate = Coordinate(latitude: 30 + Double(index % 1511) / 100, longitude: 130 + Double(index % 1409) / 100)
                }
                var values = SidecarValues()
                values.rating = index % 10 == 0 ? index % 6 : 0
                values.label = index % 7 == 0 ? "Red" : nil
                values.keywords = index % 4 == 0 ? ["海"] : []
                values.hierarchicalKeywords = index % 4 == 0 ? ["旅行|旅行\(index % 200)"] : []
                let id = Int64(index + 1)
                try catalog.store(
                    Catalog.FileState(id: id, size: 1, modifiedAt: 1), location: FileLocation(volume: "disk", path: "\(index / 1000)/DSC_\(index).NEF"),
                    kind: .raw, metadata: metadata, isPositionInaccurate: false, values: values, error: nil)
                if !contentHashes.isEmpty {
                    try catalog.finishThumbnail(id: id, contentHash: contentHashes[index % contentHashes.count], error: nil)
                }
                try catalog.finishDerived(id: id, sunAzimuth: Double(index % 360), sunAltitude: Double(index % 120) - 60, place: places[index % places.count])
            }
        }
        try catalog.optimize()
    }

    /// Stores the different thumbnails and returns the hashes of them.
    public static func storeThumbnails(_ thumbnails: ThumbnailStore, count: Int) throws -> [Data] {
        try (0..<count).map { index in
            let context = CGContext(
                data: nil, width: 1024, height: 683, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
            var generator = SystemRandomNumberGenerator()
            // The image has the details like the photo because the time to decode depends on them.
            for _ in 0..<3000 {
                context.setFillColor(red: .random(in: 0...1, using: &generator), green: .random(in: 0...1, using: &generator), blue: Double(index) / Double(count), alpha: 0.5)
                context.fillEllipse(in: CGRect(x: .random(in: 0...1024), y: .random(in: 0...683), width: .random(in: 2...80), height: .random(in: 2...80)))
            }
            let hash = Data(SHA256.hash(data: Data("\(index)".utf8)))
            try thumbnails.store(context.makeImage()!, for: hash)
            return hash
        }
    }
}
