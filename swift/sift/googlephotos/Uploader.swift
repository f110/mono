import Foundation
import SiftImage
import SiftLibrary

/// Decides the album from the time when the photo was taken.
public struct AlbumRule: Equatable, Sendable {
    public static let placeholders = ["{YYYY}", "{MM}", "{DD}"]

    /// The name of the album which may have the placeholders.
    public var template: String

    public init(template: String = "{YYYY}{MM}") {
        self.template = template
    }

    /// Returns nil when the photo isn't added to the album. The time is the wall clock of the camera as the seconds from the epoch, as if the time zone was UTC.
    public func title(capturedAt: Double?) -> String? {
        let template = template.trimmingCharacters(in: .whitespaces)
        guard !template.isEmpty else { return nil }
        guard Self.placeholders.contains(where: template.contains) else { return template }
        guard let capturedAt else { return nil }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        let date = calendar.dateComponents([.year, .month, .day], from: Date(timeIntervalSince1970: capturedAt))
        let values = [String(format: "%04d", date.year!), String(format: "%02d", date.month!), String(format: "%02d", date.day!)]
        return zip(Self.placeholders, values).reduce(template) { $0.replacingOccurrences(of: $1.0, with: $1.1) }
    }
}

/// The files to upload from the selected photos. Only JPEG is uploaded.
public struct UploadPlan: Equatable, Sendable {
    public struct File: Equatable, Sendable {
        public let url: URL
        public let capturedAt: Double?
    }

    /// The files in the order of the time when they were taken.
    public private(set) var files: [File] = []
    public private(set) var uploadedCount = 0
    public private(set) var offlineCount = 0
    /// The number of the photos which don't have JPEG.
    public private(set) var unsupportedCount = 0

    public init(library: Library, ids: [Int64]) throws {
        let jpegs = try library.catalog.jpegs(of: ids)
        let mountPoints = Dictionary(uniqueKeysWithValues: Set(jpegs.map(\.location.volume)).map { ($0, library.resolver.mountPoint(of: $0)) })
        for jpeg in jpegs {
            if jpeg.isUploaded {
                uploadedCount += 1
            } else if let mountPoint = mountPoints[jpeg.location.volume] ?? nil {
                files.append(File(url: mountPoint.appendingPathComponent(jpeg.location.path, isDirectory: false), capturedAt: jpeg.capturedAt))
            } else {
                offlineCount += 1
            }
        }
        unsupportedCount = Set(ids).subtracting(jpegs.map(\.photoID)).count
    }

    /// Groups the files by the album in the order of the title. The files without the album are the last.
    public func albums(_ rule: AlbumRule) -> [(title: String?, files: [File])] {
        Dictionary(grouping: files) { rule.title(capturedAt: $0.capturedAt) }.map { (title: $0.key, files: $0.value) }.sorted {
            guard let lhs = $0.title, let rhs = $1.title else { return $0.title != nil }
            return lhs < rhs
        }
    }
}

/// Uploads the photos to Google Photos and records them in the library.
public struct Uploader: Sendable {
    public struct Failure: Sendable {
        public let name: String
        public let message: String
    }

    /// The uploaded bytes are lost when the application quits before the items are created, so that the items are created little by little.
    private static let batchSize = 10
    private static let concurrency = 3

    private let library: Library
    private let client: Client

    public init(library: Library, client: Client) {
        self.library = library
        self.client = client
    }

    /// Returns the files which can't be uploaded. The error which isn't specific to the file is thrown.
    public func upload(_ plan: UploadPlan, rule: AlbumRule, advance: @escaping @Sendable () async -> Void) async throws -> [Failure] {
        let groups = plan.albums(rule)
        var albums = groups.contains { $0.title != nil } ? try await client.albums() : []
        var failures: [Failure] = []
        for (title, files) in groups {
            var albumID: String?
            if let title {
                if !albums.contains(where: { $0.title == title }) {
                    albums.append(try await client.createAlbum(title: title))
                }
                albumID = albums.first { $0.title == title }?.id
            }
            for start in stride(from: 0, to: files.count, by: Self.batchSize) {
                failures += try await upload(Array(files[start..<min(start + Self.batchSize, files.count)]), albumID: albumID, advance: advance)
            }
        }
        return failures
    }

    private func upload(_ files: [UploadPlan.File], albumID: String?, advance: @escaping @Sendable () async -> Void) async throws -> [Failure] {
        typealias Uploaded = (token: String, imageHash: Data)
        let results = try await withThrowingTaskGroup(of: (Int, Result<Uploaded, any Error>).self) { group in
            var results = [Result<Uploaded, any Error>?](repeating: nil, count: files.count)
            for index in files.indices {
                if index >= Self.concurrency, let (finished, result) = try await group.next() {
                    results[finished] = result
                }
                group.addTask {
                    let result = try await send(files[index].url)
                    await advance()
                    return (index, result)
                }
            }
            for try await (finished, result) in group {
                results[finished] = result
            }
            return results.map { $0! }
        }
        var failures: [Failure] = []
        var uploads: [(name: String, uploaded: Uploaded)] = []
        for (file, result) in zip(files, results) {
            switch result {
            case .success(let uploaded): uploads.append((file.url.lastPathComponent, uploaded))
            case .failure(let error): failures.append(Failure(name: file.url.lastPathComponent, message: error.localizedDescription))
            }
        }
        guard !uploads.isEmpty else { return failures }
        let items = try await client.createItems(uploads.map { (token: $0.uploaded.token, fileName: $0.name) }, albumID: albumID)
        for (upload, item) in zip(uploads, items) {
            switch item {
            case .success(let id): try library.recordUpload(imageHash: upload.uploaded.imageHash, mediaItemID: id)
            case .failure(let error): failures.append(Failure(name: upload.name, message: error.localizedDescription))
            }
        }
        return failures
    }

    private func send(_ url: URL) async throws -> Result<(token: String, imageHash: Data), any Error> {
        let (data, imageHash): (Data, Data)
        do {
            guard let file = ImageFile(url: url) else { throw CocoaError(.fileReadUnsupportedScheme) }
            (data, imageHash) = (try Data(contentsOf: url), try file.hashes().image)
        } catch {
            return .failure(error)
        }
        do {
            return .success((try await client.upload(data), imageHash))
        } catch let error as GooglePhotosError where error.status == 400 || error.status == 413 {
            return .failure(error)
        }
    }
}
