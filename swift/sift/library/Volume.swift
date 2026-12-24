import Foundation

/// The location which doesn't depend on the mount point.
public struct FileLocation: Hashable, Codable, Sendable {
    /// Identifier of the volume.
    public let volume: String
    /// Path from the root of the volume without the leading slash. It is empty for the root.
    public let path: String

    public init(volume: String, path: String) {
        self.volume = volume
        self.path = path
    }

    /// The names which only differ in the normalization are different files in some file systems, though they are equal as String.
    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.volume == rhs.volume && lhs.path.utf8.elementsEqual(rhs.path.utf8)
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(volume)
        var path = path
        path.withUTF8 { hasher.combine(bytes: UnsafeRawBufferPointer($0)) }
    }

    /// Whether the location is this directory or in it.
    func contains(_ other: FileLocation) -> Bool {
        volume == other.volume && (path.isEmpty || self == other || other.path.hasPrefix(path + "/"))
    }
}

/// Converts between the URL and the location of the file.
public protocol VolumeResolver: Sendable {
    /// Returns nil when the volume can't be identified.
    func location(of url: URL) -> FileLocation?
    /// Returns nil when the volume is offline.
    func mountPoint(of volume: String) -> URL?
}

extension VolumeResolver {
    /// Returns nil when the volume is offline.
    public func url(of location: FileLocation) -> URL? {
        guard let mountPoint = mountPoint(of: location.volume) else { return nil }
        return location.path.isEmpty ? mountPoint : mountPoint.appendingPathComponent(location.path)
    }
}

/// Resolves the volumes which are mounted on this machine.
public struct SystemVolumeResolver: VolumeResolver {
    private static let keys: Set<URLResourceKey> = [.volumeUUIDStringKey, .volumeURLKey, .volumeURLForRemountingKey]

    public init() {}

    public func location(of url: URL) -> FileLocation? {
        let url = url.realPath
        guard let values = try? url.resourceValues(forKeys: Self.keys), let root = values.volume, let volume = Self.identifier(values) else { return nil }
        let rootPath = root.path.hasSuffix("/") ? root.path : root.path + "/"
        let path = url.path + "/"
        guard path.hasPrefix(rootPath) else { return nil }
        return FileLocation(volume: volume, path: path.dropFirst(rootPath.count).trimmingCharacters(in: ["/"]))
    }

    public func mountPoint(of volume: String) -> URL? {
        let urls = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: Array(Self.keys), options: []) ?? []
        return urls.first { url in
            (try? url.resourceValues(forKeys: Self.keys)).flatMap(Self.identifier) == volume
        }
    }

    /// The network volumes don't have UUID, so that they are identified by the URL to mount them.
    private static func identifier(_ values: URLResourceValues) -> String? {
        values.volumeUUIDString ?? values.volumeURLForRemounting?.absoluteString
    }
}

extension URL {
    /// The path without the symbolic links. It is the same form as the notifications of FSEvents unlike resolvingSymlinksInPath.
    var realPath: URL {
        guard let resolved = realpath(path, nil) else { return self }
        defer { free(resolved) }
        return URL(fileURLWithPath: String(cString: resolved))
    }
}
