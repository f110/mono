import Foundation
import SiftSQLite
import SiftXMP

public struct LibraryError: Error, CustomStringConvertible, LocalizedError {
    public let description: String

    public var errorDescription: String? { description }
}

public struct Folder: Hashable, Identifiable, Sendable {
    public let id: Int64
    public let location: FileLocation

    public var name: String {
        location.path.split(separator: "/").last.map(String.init) ?? "/"
    }
}

public struct SmartAlbum: Hashable, Identifiable, Sendable {
    public let id: Int64
    public var name: String
    public var query: SearchQuery
    public var order: PhotoOrder

    public init(id: Int64, name: String, query: SearchQuery, order: PhotoOrder) {
        self.id = id
        self.name = name
        self.query = query
        self.order = order
    }
}

/// The value of the tag which has no corresponding property in XMP.
public enum TagValue: Hashable, Codable, Sendable {
    case text(String)
    case number(Double)
    /// The seconds from the epoch as if the time zone was UTC.
    case date(Double)

    public enum Kind: String, CaseIterable, Codable, Sendable {
        case text
        case number
        case date
    }

    public var kind: Kind {
        switch self {
        case .text: .text
        case .number: .number
        case .date: .date
        }
    }
}

public struct PendingWrite: Sendable {
    let sequence: Int64
    public let photoID: Int64
    public let edit: SidecarEdit
}

/// The data which only exist in this database. It must not be initialized unlike the catalog.
///
/// The changes of the schema are applied by appending the statements to the migrations.
public final class UserStore: Sendable {
    let database: Database

    private static let migrations = [
        """
        CREATE TABLE folders (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            volume TEXT NOT NULL,
            path TEXT NOT NULL,
            UNIQUE (volume, path)
        );
        CREATE TABLE files (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            volume TEXT NOT NULL,
            path TEXT NOT NULL,
            image_hash BLOB,
            is_missing INTEGER NOT NULL DEFAULT 0,
            UNIQUE (volume, path)
        );
        CREATE INDEX files_image_hash ON files (image_hash);
        CREATE TABLE tags (
            file_id INTEGER NOT NULL REFERENCES files (id),
            name TEXT NOT NULL,
            kind TEXT NOT NULL,
            value ANY NOT NULL,
            PRIMARY KEY (file_id, name)
        ) STRICT, WITHOUT ROWID;
        CREATE INDEX tags_value ON tags (name, kind, value);
        CREATE TABLE pending_writes (
            sequence INTEGER PRIMARY KEY AUTOINCREMENT,
            file_id INTEGER NOT NULL REFERENCES files (id),
            edit TEXT NOT NULL
        );
        CREATE INDEX pending_writes_file ON pending_writes (file_id);
        CREATE TABLE smart_albums (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            name TEXT NOT NULL,
            query TEXT NOT NULL,
            sort_order TEXT NOT NULL
        );
        """,
        """
        CREATE TABLE uploads (
            image_hash BLOB PRIMARY KEY,
            media_item_id TEXT NOT NULL
        ) STRICT, WITHOUT ROWID;
        """,
    ]

    public init(path: String) throws {
        database = try Database(path: path)
        try database.transaction {
            let version = try database.userVersion
            guard version <= Self.migrations.count else {
                throw LibraryError(description: "the database was created by the newer version")
            }
            for migration in Self.migrations[version...] {
                try database.executeScript(migration)
            }
            try database.execute("PRAGMA user_version = \(Self.migrations.count)")
        }
    }

    // MARK: Folders

    public func folders() throws -> [Folder] {
        try database.query("SELECT id, volume, path FROM folders ORDER BY path") {
            Folder(id: $0.int64(0), location: FileLocation(volume: $0.string(1), path: $0.string(2)))
        }
    }

    public func addFolder(_ location: FileLocation) throws {
        try database.execute("INSERT INTO folders (volume, path) VALUES (?, ?) ON CONFLICT DO NOTHING", [location.volume, location.path])
    }

    public func removeFolder(id: Int64) throws {
        try database.execute("DELETE FROM folders WHERE id = ?", [id])
    }

    // MARK: Identity of the files

    /// Returns the library ID of the file. The ID is assigned when the location is new.
    func fileID(at location: FileLocation) throws -> Int64 {
        try database.queryOne(
            """
            INSERT INTO files (volume, path) VALUES (?, ?)
            ON CONFLICT (volume, path) DO UPDATE SET is_missing = 0
            RETURNING id
            """,
            [location.volume, location.path]
        ) { $0.int64(0) }!
    }

    /// Returns nil when the file disappeared.
    func location(of id: Int64) throws -> FileLocation? {
        try database.queryOne("SELECT volume, path FROM files WHERE id = ? AND is_missing = 0", [id]) {
            FileLocation(volume: $0.string(0), path: $0.string(1))
        }
    }

    /// Marks that the file disappeared. The ID is kept because the file may appear in another place.
    func markMissing(id: Int64) throws {
        try database.execute("UPDATE files SET is_missing = 1 WHERE id = ?", [id])
    }

    /// Records the hash of the image data and returns the ID which the file inherits from the missing file with the same image.
    func identify(id: Int64, imageHash: Data) throws -> Int64 {
        try database.transaction {
            try database.execute("UPDATE files SET image_hash = ? WHERE id = ?", [imageHash, id])
            let inherited = try database.queryOne(
                "SELECT id FROM files WHERE image_hash = ? AND is_missing = 1 AND id < ? ORDER BY id LIMIT 1", [imageHash, id]
            ) { $0.int64(0) }
            guard let inherited, try !hasUserData(id: id) else { return id }
            try move(from: id, to: inherited)
            return inherited
        }
    }

    /// Returns the ID of the file which appeared before the file of the ID disappeared.
    /// The volumes are different or the notifications were in the reverse order in this case.
    func successor(ofMissing id: Int64) throws -> Int64? {
        try database.transaction {
            let successor = try database.queryOne(
                """
                SELECT a.id FROM files a JOIN files b ON a.image_hash = b.image_hash
                WHERE b.id = ? AND b.is_missing = 1 AND a.id > b.id AND a.is_missing = 0 ORDER BY a.id LIMIT 1
                """, [id]
            ) { $0.int64(0) }
            guard let successor, try !hasUserData(id: successor) else { return nil }
            try move(from: successor, to: id)
            return successor
        }
    }

    private func hasUserData(id: Int64) throws -> Bool {
        try database.queryOne(
            "SELECT EXISTS (SELECT 1 FROM tags WHERE file_id = ?) OR EXISTS (SELECT 1 FROM pending_writes WHERE file_id = ?)", [id, id]
        ) { $0.bool(0) }!
    }

    private func move(from source: Int64, to destination: Int64) throws {
        let location = try database.queryOne("SELECT volume, path FROM files WHERE id = ?", [source]) { ($0.string(0), $0.string(1)) }!
        try database.execute("DELETE FROM files WHERE id = ?", [source])
        try database.execute("UPDATE files SET volume = ?, path = ?, is_missing = 0 WHERE id = ?", [location.0, location.1, destination])
    }

    // MARK: Tags

    public func tags(of id: Int64) throws -> [String: TagValue] {
        let rows = try database.query("SELECT name, kind, value FROM tags WHERE file_id = ?", [id]) { ($0.string(0), Self.tagValue($0, at: 1)) }
        return Dictionary(uniqueKeysWithValues: rows)
    }

    /// Names of all tags with the types.
    public func tagNames() throws -> [(name: String, kind: TagValue.Kind)] {
        try database.query("SELECT DISTINCT name, kind FROM tags ORDER BY name, kind") {
            ($0.string(0), TagValue.Kind(rawValue: $0.string(1)) ?? .text)
        }
    }

    /// Sets the tag to the files. The tag is removed from the files of nil. The files which don't exist anymore are skipped.
    /// The name is normalized because the names which only differ in the normalization look the same.
    /// Returns the previous values of the files whose value is changed.
    @discardableResult
    public func setTag(_ name: String, _ values: [TagValue?: [Int64]]) throws -> [TagValue?: [Int64]] {
        let name = name.precomposedStringWithCanonicalMapping
        var previous: [TagValue?: [Int64]] = [:]
        try database.transaction {
            for (value, ids) in values {
                for id in ids {
                    let old = try database.queryOne("SELECT kind, value FROM tags WHERE file_id = ? AND name = ?", [id, name]) { Self.tagValue($0, at: 0) }
                    guard old != value else { continue }
                    previous[old, default: []].append(id)
                    guard let value else {
                        try database.execute("DELETE FROM tags WHERE file_id = ? AND name = ?", [id, name])
                        continue
                    }
                    let column: Value
                    switch value {
                    case .text(let text): column = .text(text)
                    case .number(let number), .date(let number): column = .real(number)
                    }
                    try database.execute(
                        "INSERT OR REPLACE INTO tags (file_id, name, kind, value) SELECT id, ?, ?, ? FROM files WHERE id = ?",
                        [name, value.kind.rawValue, column, id])
                }
            }
        }
        return previous
    }

    /// Reads the type and the value from the column and the next one.
    private static func tagValue(_ row: Row, at column: Int) -> TagValue {
        switch TagValue.Kind(rawValue: row.string(column)) {
        case .number: .number(row.double(column + 1))
        case .date: .date(row.double(column + 1))
        case .text, nil: .text(row.string(column + 1))
        }
    }

    // MARK: Pending writes

    /// The files which don't exist anymore are skipped.
    func enqueue(_ edits: [SidecarEdit: [Int64]]) throws {
        try database.transaction {
            for (edit, ids) in edits {
                let text = String(decoding: try JSONEncoder().encode(edit), as: UTF8.self)
                for id in ids {
                    try database.execute("INSERT INTO pending_writes (file_id, edit) SELECT id, ? FROM files WHERE id = ?", [text, id])
                }
            }
        }
    }

    public func pendingWrites(of id: Int64? = nil) throws -> [PendingWrite] {
        let condition = id == nil ? "" : "WHERE file_id = ?"
        return try database.query(
            "SELECT sequence, file_id, edit FROM pending_writes \(condition) ORDER BY sequence", id.map { [$0] } ?? []
        ) {
            PendingWrite(sequence: $0.int64(0), photoID: $0.int64(1), edit: try JSONDecoder().decode(SidecarEdit.self, from: Data($0.string(2).utf8)))
        }
    }

    public func pendingWriteCount() throws -> Int {
        try database.queryOne("SELECT count(DISTINCT file_id) FROM pending_writes") { $0.int(0) } ?? 0
    }

    func removePendingWrites(_ writes: [PendingWrite]) throws {
        try database.transaction {
            for write in writes {
                try database.execute("DELETE FROM pending_writes WHERE sequence = ?", [write.sequence])
            }
        }
    }

    // MARK: Uploads

    /// Records the photo in Google Photos by the hash of the image data, so that the file which is moved or copied is known to be uploaded.
    func addUpload(imageHash: Data, mediaItemID: String) throws {
        try database.execute("INSERT OR REPLACE INTO uploads (image_hash, media_item_id) VALUES (?, ?)", [imageHash, mediaItemID])
    }

    // MARK: Smart albums

    public func smartAlbums() throws -> [SmartAlbum] {
        try database.query("SELECT id, name, query, sort_order FROM smart_albums ORDER BY name, id") {
            SmartAlbum(
                id: $0.int64(0), name: $0.string(1),
                query: try JSONDecoder().decode(SearchQuery.self, from: Data($0.string(2).utf8)),
                order: try JSONDecoder().decode(PhotoOrder.self, from: Data($0.string(3).utf8)))
        }
    }

    @discardableResult
    public func addSmartAlbum(name: String, query: SearchQuery, order: PhotoOrder) throws -> Int64 {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        try database.execute(
            "INSERT INTO smart_albums (name, query, sort_order) VALUES (?, ?, ?)",
            [name, String(decoding: try encoder.encode(query), as: UTF8.self), String(decoding: try encoder.encode(order), as: UTF8.self)])
        return database.lastInsertRowID
    }

    public func renameSmartAlbum(id: Int64, name: String) throws {
        try database.execute("UPDATE smart_albums SET name = ? WHERE id = ?", [name, id])
    }

    public func removeSmartAlbum(id: Int64) throws {
        try database.execute("DELETE FROM smart_albums WHERE id = ?", [id])
    }
}
