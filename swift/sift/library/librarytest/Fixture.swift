import Foundation
import SiftImageTest
import SiftLibrary
import os

/// Handles the directories as the volumes which can be unmounted.
public final class FakeVolumes: VolumeResolver {
    private let mounted = OSAllocatedUnfairLock<[String: URL]>(initialState: [:])
    private let condition = NSCondition()
    private nonisolated(unsafe) var isSuspended = false
    private nonisolated(unsafe) var waitingCount = 0

    public init() {}

    public func mount(_ volume: String, at url: URL) {
        mounted.withLock { $0[volume] = Self.realPath(url) }
    }

    public func unmount(_ volume: String) {
        mounted.withLock { $0[volume] = nil }
    }

    /// Makes the accesses from the background threads wait like the disk which doesn't respond.
    public func suspend() {
        condition.withLock { isSuspended = true }
    }

    public func resume() {
        condition.withLock {
            isSuspended = false
            condition.broadcast()
        }
    }

    public var isAccessWaiting: Bool {
        condition.withLock { waitingCount > 0 }
    }

    public func location(of url: URL) -> FileLocation? {
        let path = Self.realPath(url).path
        return mounted.withLock { mounted in
            for (volume, root) in mounted {
                if path == root.path {
                    return FileLocation(volume: volume, path: "")
                }
                if path.hasPrefix(root.path + "/") {
                    return FileLocation(volume: volume, path: String(path.dropFirst(root.path.count + 1)))
                }
            }
            return nil
        }
    }

    public func mountPoint(of volume: String) -> URL? {
        if !Thread.isMainThread {
            condition.withLock {
                waitingCount += 1
                while isSuspended {
                    condition.wait()
                }
                waitingCount -= 1
            }
        }
        return mounted.withLock { $0[volume] }
    }

    private static func realPath(_ url: URL) -> URL {
        guard let path = realpath(url.path, nil) else { return url }
        defer { free(path) }
        return URL(fileURLWithPath: String(cString: path))
    }
}

/// The temporary library and the directory of the photos.
public final class LibraryFixture {
    public let root: URL
    /// The root of the volume "disk".
    public let disk: URL
    public let volumes = FakeVolumes()
    public private(set) var library: Library!

    public init() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("sift-\(UUID().uuidString)")
        disk = root.appendingPathComponent("disk")
        try FileManager.default.createDirectory(at: disk, withIntermediateDirectories: true)
        volumes.mount("disk", at: disk)
        try open()
    }

    public var libraryDirectory: URL { root.appendingPathComponent("library") }

    /// Opens the library again like the next launch of the application.
    public func reopen(deletingCatalog: Bool = false) throws {
        library.stop()
        library = nil
        if deletingCatalog {
            for suffix in ["", "-wal", "-shm"] {
                try? FileManager.default.removeItem(at: libraryDirectory.appendingPathComponent("catalog.sqlite" + suffix))
            }
        }
        try open()
    }

    public func close() {
        library?.stop()
        library = nil
        try? FileManager.default.removeItem(at: root)
    }

    public func write(_ path: String, _ edit: (inout PhotoFixture) -> Void = { _ in }) throws {
        var fixture = PhotoFixture()
        edit(&fixture)
        try fixture.write(to: disk.appendingPathComponent(path))
    }

    /// Scans all folders and waits for the background work.
    public func index() async throws {
        try library.volumesDidChange()
        await library.waitUntilIdle()
    }

    public func photos(_ query: SearchQuery = SearchQuery(), order: PhotoOrder = PhotoOrder(key: .fileName, ascending: true)) throws -> [Photo] {
        try library.catalog.photos(try library.catalog.search(query, order: order))
    }

    public func names(_ edit: (inout SearchQuery) -> Void = { _ in }) throws -> [String] {
        var query = SearchQuery()
        edit(&query)
        return try photos(query).map(\.name)
    }

    private func open() throws {
        library = try Library(directory: libraryDirectory, placesPath: Self.placesPath, resolver: volumes)
    }

    /// The database is bundled with the test as the resource.
    private static let placesPath: String? = Bundle.allBundles.lazy.compactMap { $0.path(forResource: "places", ofType: "sqlite") }.first
}
