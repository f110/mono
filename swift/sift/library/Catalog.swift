import Foundation
import SiftImage
import SiftSQLite
import SiftXMP

public struct Photo: Identifiable, Equatable, Sendable {
    public struct Companion: Equatable, Sendable {
        public let name: String
        public let width: Int
        public let height: Int
        /// It is nil until the hash is calculated.
        public let contentHash: Data?
    }

    public let id: Int64
    public var location: FileLocation
    public var kind: ImageKind
    /// The other files which are handled as this photo, e.g. JPEG which is recorded with RAW or developed from it.
    public var companions: [Companion] = []
    /// It is nil until the hash is calculated.
    public var contentHash: Data?
    public var metadata: BasicMetadata
    public var lens: String?
    public var lensID: String?
    public var settings = CameraSettings()
    public var isPositionInaccurate = false
    public var values: SidecarValues
    public var sunAzimuth: Double?
    public var sunAltitude: Double?
    public var place: String?
    /// Whether the JPEG of the photo is in Google Photos.
    public var isUploaded = false

    public var name: String {
        location.path.split(separator: "/").last.map(String.init) ?? ""
    }
}

/// The file of JPEG which is the photo itself or the companion of it.
public struct JPEGFile: Equatable, Sendable {
    public let photoID: Int64
    public let location: FileLocation
    /// The time of the photo is used when the file doesn't have it.
    public let capturedAt: Double?
    public let isUploaded: Bool
}

/// The values of the sidecar which are common to the photos.
public struct CommonValues: Equatable, Sendable {
    /// It is nil when the photos have the different ratings.
    public var rating: Int?
    /// It is nil when the photos have the different labels or no label.
    public var label: String?
    public var hasDifferentRatings = false
    /// It is true even when only some of the photos have the label.
    public var hasDifferentLabels = false
    public var keywords: [String] = []

    public init() {}
}

/// The photos in the small area of the map.
public struct MapCell: Hashable, Sendable {
    public let count: Int
    /// The center of the photos.
    public let latitude: Double
    public let longitude: Double
    /// The smallest region which contains the photos.
    public let region: Region
    /// It is only available when the cell has one photo.
    public let direction: Double?
}

/// The photos which have the same value of the order.
public struct PhotoGroup: Hashable, Sendable {
    /// The month such as "2026/03" when the photos are in the order of the date. It is nil when the photos don't have the value.
    public let value: String?
    public var ids: [Int64]
}

public struct HistogramBin: Hashable, Sendable {
    public let label: String
    public let count: Int

    public init(label: String, count: Int) {
        self.label = label
        self.count = count
    }
}

enum Stage: Int, CaseIterable {
    case thumbnail = 1
    case makerNote = 2
    case derived = 3
    case done = 4
}

/// The cache of the metadata. It is always possible to rebuild it from the files.
public final class Catalog: @unchecked Sendable {
    /// Increment this version when the schema or the way to read the metadata changes. The catalog is rebuilt instead of the migration.
    private static let version = 3

    private static let schema = """
        CREATE TABLE photos (
            id INTEGER PRIMARY KEY,
            volume TEXT NOT NULL,
            path TEXT NOT NULL,
            directory TEXT NOT NULL,
            stem TEXT NOT NULL,
            name TEXT NOT NULL,
            kind TEXT NOT NULL,
            size INTEGER NOT NULL,
            modified_at REAL NOT NULL,
            primary_id INTEGER,
            stage INTEGER NOT NULL,
            error TEXT,
            content_hash BLOB,
            sidecar_size INTEGER,
            sidecar_modified_at REAL,
            sidecar_hash BLOB,
            width INTEGER NOT NULL,
            height INTEGER NOT NULL,
            captured_at REAL,
            utc_offset INTEGER,
            time_of_day REAL,
            make TEXT,
            body TEXT,
            lens TEXT,
            lens_id TEXT,
            focal_length REAL,
            focal_length_35mm REAL,
            aperture REAL,
            shutter_speed REAL,
            iso INTEGER,
            exposure_program INTEGER,
            metering_mode INTEGER,
            exposure_bias REAL,
            camera_settings TEXT,
            latitude REAL,
            longitude REAL,
            altitude REAL,
            direction REAL,
            gps_time REAL,
            is_position_inaccurate INTEGER NOT NULL DEFAULT 0,
            rating INTEGER NOT NULL DEFAULT 0,
            label TEXT,
            sidecar_values TEXT,
            sun_azimuth REAL,
            sun_altitude REAL,
            place TEXT,
            UNIQUE (volume, path)
        );
        CREATE INDEX photos_directory ON photos (volume, directory, stem);
        CREATE INDEX photos_stage ON photos (stage, volume) WHERE stage < 4;
        CREATE INDEX photos_companion ON photos (primary_id) WHERE primary_id IS NOT NULL;
        CREATE INDEX photos_captured_at ON photos (captured_at, id) WHERE primary_id IS NULL;
        CREATE INDEX photos_focal_length ON photos (focal_length);
        CREATE INDEX photos_shutter_speed ON photos (shutter_speed);
        CREATE INDEX photos_body ON photos (body);
        CREATE INDEX photos_lens ON photos (lens);
        CREATE INDEX photos_rating ON photos (rating) WHERE rating <> 0;
        CREATE TABLE keywords (
            photo_id INTEGER NOT NULL,
            keyword TEXT NOT NULL,
            PRIMARY KEY (keyword, photo_id)
        ) WITHOUT ROWID;
        CREATE INDEX keywords_photo ON keywords (photo_id);
        CREATE VIRTUAL TABLE photos_text USING fts5(name, keywords, place, content='', contentless_delete=1);
        CREATE VIRTUAL TABLE photos_position USING rtree(id, min_latitude, max_latitude, min_longitude, max_longitude);
        """

    private static let columns = """
        id, volume, path, kind, content_hash, width, height, captured_at, utc_offset, make, body, lens, lens_id, focal_length,
        focal_length_35mm, aperture, shutter_speed, iso, latitude, longitude, altitude, direction, gps_time, is_position_inaccurate,
        rating, label, sidecar_values, sun_azimuth, sun_altitude, place, exposure_program,
        metering_mode, exposure_bias, camera_settings
        """

    /// It is only available for the readers because the user store has to be attached.
    private static let isUploaded = """
        EXISTS (SELECT 1 FROM user.files JOIN user.uploads ON uploads.image_hash = files.image_hash WHERE files.id = photos.id)
        """

    /// The state of the file when it was read.
    struct FileState: Equatable {
        var id: Int64
        var size: Int
        var modifiedAt: Double
        var sidecarSize: Int?
        var sidecarModifiedAt: Double?
        var sidecarHash: Data?
    }

    private let path: String
    private let userPath: String
    private let writer: Database
    private let lock = NSLock()
    private var idleReaders: [Database] = []

    /// Opens the catalog. The file is recreated when it is broken or the version is different.
    public init(path: String, userPath: String) throws {
        self.path = path
        self.userPath = userPath
        if let database = try? Database(path: path), (try? database.userVersion) == Self.version,
            (try? database.queryOne("SELECT count(*) FROM photos") { $0.int(0) }) != nil
        {
            writer = database
            return
        }
        for suffix in ["", "-wal", "-shm"] {
            try? FileManager.default.removeItem(atPath: path + suffix)
        }
        writer = try Database(path: path)
        try writer.transaction {
            try writer.executeScript(Self.schema)
            try writer.execute("PRAGMA user_version = \(Self.version)")
        }
    }

    // MARK: Search

    /// Returns IDs of the photos in the order.
    public func search(_ query: SearchQuery, order: PhotoOrder = PhotoOrder()) throws -> [Int64] {
        let (condition, parameters) = query.condition()
        return try read { try $0.query("SELECT photos.id FROM photos WHERE \(condition) ORDER BY \(order.clause)", parameters) { $0.int64(0) } }
    }

    /// Returns IDs of the photos in the order. All photos are in one group when the order isn't groupable.
    public func groups(_ query: SearchQuery, order: PhotoOrder) throws -> [PhotoGroup] {
        let (condition, parameters) = query.condition()
        let sql = "SELECT photos.id, \(order.key.groupExpression ?? "NULL") FROM photos WHERE \(condition) ORDER BY \(order.clause)"
        var groups: [PhotoGroup] = []
        try read {
            try $0.forEach(sql, parameters) { row in
                let (id, value) = (row.int64(0), row.optionalString(1))
                if groups.isEmpty || groups[groups.count - 1].value != value {
                    groups.append(PhotoGroup(value: value, ids: []))
                }
                groups[groups.count - 1].ids.append(id)
            }
        }
        return groups
    }

    public func count(_ query: SearchQuery) throws -> Int {
        let (condition, parameters) = query.condition()
        return try read { try $0.queryOne("SELECT count(*) FROM photos WHERE \(condition)", parameters) { $0.int(0) } } ?? 0
    }

    /// Counts the photos by the value. The selected values of the same facet are ignored to show the other choices.
    public func values(of facet: Facet, in query: SearchQuery) throws -> [FacetValue] {
        let (condition, parameters) = query.condition(excluding: facet)
        let sql =
            switch facet {
            case .body, .lens, .label:
                """
                SELECT photos.\(facet.rawValue), count(*) FROM photos WHERE \(condition) AND photos.\(facet.rawValue) IS NOT NULL
                GROUP BY 1 ORDER BY 2 DESC, 1
                """
            case .rating:
                "SELECT photos.rating, count(*) FROM photos WHERE \(condition) GROUP BY 1 ORDER BY 1 DESC"
            case .keyword:
                // The parents are counted too. rtrim removes the last level because it stops at the last "|".
                """
                WITH RECURSIVE paths (keyword, path) AS (
                    SELECT DISTINCT keyword, keyword FROM keywords
                    UNION ALL
                    SELECT keyword, rtrim(rtrim(path, replace(path, '|', '')), '|') FROM paths WHERE instr(path, '|') > 0
                )
                SELECT paths.path, count(DISTINCT photos.id) FROM photos JOIN keywords ON keywords.photo_id = photos.id
                JOIN paths ON paths.keyword = keywords.keyword WHERE \(condition) AND paths.path <> ''
                GROUP BY 1 ORDER BY 2 DESC, 1
                """
            case .tag:
                """
                SELECT t.name, count(*) FROM photos JOIN user.tags AS t ON t.file_id = photos.id WHERE \(condition)
                GROUP BY 1 ORDER BY 2 DESC, 1
                """
            }
        return try read { try $0.query(sql, parameters) { FacetValue(value: $0.string(0), count: $0.int(1)) } }
    }

    /// Counts the photos by the month such as "2026/03" from the latest. The range of the date is ignored to show the other choices.
    public func months(in query: SearchQuery) throws -> [FacetValue] {
        var query = query
        query.ranges[.capturedAt] = nil
        let (condition, parameters) = query.condition()
        let sql = """
            SELECT strftime('%Y/%m', photos.captured_at, 'unixepoch'), count(*) FROM photos WHERE \(condition) AND photos.captured_at IS NOT NULL
            GROUP BY 1 ORDER BY 1 DESC
            """
        return try read { try $0.query(sql, parameters) { FacetValue(value: $0.string(0), count: $0.int(1)) } }
    }

    public func keywords() throws -> [String] {
        try read { try $0.query("SELECT DISTINCT keyword FROM keywords") { $0.string(0) } }
    }

    /// Counts the photos by the value of the field.
    public func histogram(of field: SearchQuery.Field, in query: SearchQuery) throws -> [HistogramBin] {
        let (condition, parameters) = query.condition()
        let (bin, label): (String, (Double) -> String) =
            switch field {
            case .focalLength: ("round(photos.focal_length)", { "\(Int($0))" })
            case .aperture: ("round(photos.aperture, 1)", { String(format: "%g", $0) })
            case .shutterSpeed: ("round(log2(photos.shutter_speed))", { exponent in
                    // The nominal values of the camera are different from the power of 2.
                    let nominal = [4: 15, 5: 30, 6: 60, 7: 125, 8: 250, 9: 500, 10: 1000, 11: 2000, 12: 4000, 13: 8000, 14: 16000, 15: 32000]
                    return exponent < 0 ? "1/\(nominal[Int(-exponent)] ?? Int(pow(2, -exponent)))" : "\(Int(pow(2, exponent)))"
                })
            case .iso: ("round(log2(photos.iso / 100.0))", { "\(Int(100 * pow(2, $0)))" })
            case .capturedAt: ("CAST(strftime('%Y', photos.captured_at, 'unixepoch') AS INTEGER)", { "\(Int($0))" })
            case .timeOfDay: ("CAST(photos.time_of_day / 60 AS INTEGER)", { "\(Int($0))" })
            case .rating: ("photos.rating", { "\(Int($0))" })
            case .sunAzimuth: ("CAST(photos.sun_azimuth / 15 AS INTEGER) * 15", { "\(Int($0))" })
            case .sunAltitude: ("floor(photos.sun_altitude / 5) * 5", { "\(Int($0))" })
            }
        return try read {
            try $0.query(
                "SELECT \(bin) AS bin, count(*) FROM photos WHERE \(condition) AND photos.\(field.column) IS NOT NULL GROUP BY bin ORDER BY bin", parameters
            ) { HistogramBin(label: label($0.double(0)), count: $0.int(1)) }
        }
    }

    /// Groups the photos in the region by the grid whose size is the angle.
    public func mapCells(_ query: SearchQuery, region: Region, cellSize: Double) throws -> [MapCell] {
        var visible = query
        visible.region = region
        let (condition, parameters) = visible.condition()
        let selection = query.region.map { selected -> (String, [any ValueConvertible]) in
            var query = SearchQuery()
            query.region = selected
            return query.condition()
        }
        let sql = """
            SELECT count(*), avg(photos.latitude), avg(photos.longitude), max(photos.direction),
                min(photos.latitude), max(photos.latitude), min(photos.longitude), max(photos.longitude)
            FROM photos WHERE \(condition)\(selection.map { " AND \($0.0)" } ?? "")
            GROUP BY CAST(floor(photos.latitude / ?) AS INTEGER), CAST(floor(photos.longitude / ?) AS INTEGER)
            """
        return try read {
            try $0.query(sql, parameters + (selection?.1 ?? []) + [cellSize, cellSize]) { row in
                MapCell(
                    count: row.int(0), latitude: row.double(1), longitude: row.double(2),
                    region: Region(south: row.double(4), north: row.double(5), west: row.double(6), east: row.double(7)),
                    direction: row.int(0) == 1 ? row.optionalDouble(3) : nil)
            }
        }
    }

    /// Returns the smallest region which contains all photos of the query.
    public func boundingRegion(_ query: SearchQuery) throws -> Region? {
        let (condition, parameters) = query.condition()
        return try read {
            try $0.queryOne(
                "SELECT min(latitude), max(latitude), min(longitude), max(longitude) FROM photos WHERE \(condition) AND latitude IS NOT NULL", parameters
            ) { $0.isNull(0) ? nil : Region(south: $0.double(0), north: $0.double(1), west: $0.double(2), east: $0.double(3)) }
        } ?? nil
    }

    /// Returns the photos in the same order as the IDs. The IDs which don't exist are skipped.
    public func photos(_ ids: [Int64]) throws -> [Photo] {
        try read { reader in
            try ids.compactMap { id in
                guard var photo = try reader.queryOne("SELECT \(Self.columns) FROM photos WHERE id = ?", [id], Self.photo) else { return nil }
                photo.companions = try reader.query("SELECT name, width, height, content_hash FROM photos WHERE primary_id = ? ORDER BY name", [id]) {
                    Photo.Companion(name: $0.string(0), width: $0.int(1), height: $0.int(2), contentHash: $0.isNull(3) ? nil : $0.data(3))
                }
                photo.isUploaded = try reader.queryOne(
                    "SELECT count(*) > 0 AND min(\(Self.isUploaded)) FROM photos WHERE kind = 'jpeg' AND (id = ? OR primary_id = ?)", [id, id]
                ) { $0.bool(0) }!
                return photo
            }
        }
    }

    /// Returns the files of JPEG of the photos in the order of the time when they were taken. The photos without JPEG are skipped.
    public func jpegs(of ids: [Int64]) throws -> [JPEGFile] {
        let ids = Self.jsonArray(ids)
        return try read {
            try $0.query(
                """
                SELECT coalesce(photos.primary_id, photos.id), photos.volume, photos.path, coalesce(photos.captured_at, r.captured_at) AS time,
                    \(Self.isUploaded)
                FROM photos LEFT JOIN photos AS r ON r.id = photos.primary_id
                WHERE photos.kind = 'jpeg'
                    AND (photos.id IN (SELECT value FROM json_each(?)) OR photos.primary_id IN (SELECT value FROM json_each(?)))
                ORDER BY time IS NULL, time, photos.path
                """, [ids, ids]
            ) {
                JPEGFile(
                    photoID: $0.int64(0), location: FileLocation(volume: $0.string(1), path: $0.string(2)), capturedAt: $0.optionalDouble(3),
                    isUploaded: $0.bool(4))
            }
        }
    }

    /// Returns the values which all of the photos have. The IDs which don't exist are ignored.
    public func commonValues(of ids: [Int64]) throws -> CommonValues {
        let condition = "IN (SELECT value FROM json_each(?))"
        let parameters = [Self.jsonArray(ids)]
        return try read { reader in
            var values = CommonValues()
            let count = try reader.queryOne(
                """
                SELECT count(*), CASE WHEN min(rating) = max(rating) THEN min(rating) END,
                    CASE WHEN count(label) = count(*) AND min(label) = max(label) THEN min(label) END,
                    min(rating) < max(rating), count(label) > 0 AND (count(label) < count(*) OR min(label) < max(label))
                FROM photos WHERE id \(condition)
                """, parameters
            ) { row in
                (values.rating, values.label) = (row.optionalInt(1), row.optionalString(2))
                (values.hasDifferentRatings, values.hasDifferentLabels) = (row.bool(3), row.bool(4))
                return row.int(0)
            }
            let keywords = try reader.query(
                "SELECT keyword FROM keywords WHERE photo_id \(condition) GROUP BY keyword HAVING count(*) = ?", parameters + [count ?? 0]
            ) { $0.string(0) }
            let first = try reader.queryOne("SELECT \(Self.columns) FROM photos WHERE id \(condition) ORDER BY id LIMIT 1", parameters, Self.photo)
            values.keywords = first?.values.allKeywords.filter(keywords.contains) ?? []
            return values
        }
    }

    /// Returns the locations of the photos in the order of the IDs.
    func locations(of ids: [Int64]) throws -> [FileLocation] {
        try read {
            try $0.query("SELECT volume, path FROM photos WHERE id IN (SELECT value FROM json_each(?)) ORDER BY id", [Self.jsonArray(ids)]) {
                FileLocation(volume: $0.string(0), path: $0.string(1))
            }
        }
    }

    /// Returns the volumes which have the photos.
    func volumes(of ids: [Int64]) throws -> [String] {
        try read {
            try $0.query("SELECT DISTINCT volume FROM photos WHERE id IN (SELECT value FROM json_each(?))", [Self.jsonArray(ids)]) { $0.string(0) }
        }
    }

    // MARK: Files

    /// Returns the states of the files in the directory.
    func files(in directory: FileLocation, recursive: Bool) throws -> [FileLocation: FileState] {
        let sql = "SELECT path, id, size, modified_at, sidecar_size, sidecar_modified_at, sidecar_hash FROM photos WHERE volume = ? AND "
        let (condition, parameters): (String, [any ValueConvertible]) =
            switch (recursive, directory.path.isEmpty) {
            case (true, true): ("1", [])
            case (true, false): ("path >= ? AND path < ?", [directory.path + "/", directory.path + "0"])
            case (false, _): ("directory = ?", [directory.path])
            }
        let rows = try writer.query(sql + condition, [directory.volume] + parameters) {
            (
                FileLocation(volume: directory.volume, path: $0.string(0)),
                FileState(
                    id: $0.int64(1), size: $0.int(2), modifiedAt: $0.double(3), sidecarSize: $0.optionalInt(4), sidecarModifiedAt: $0.optionalDouble(5),
                    sidecarHash: $0.optionalData(6))
            )
        }
        return Dictionary(uniqueKeysWithValues: rows)
    }

    func transaction<T>(_ body: () throws -> T) throws -> T {
        try writer.transaction(body)
    }

    /// Stores the file which was found or changed. The following stages are executed again, so that the values which depend on the position are cleared.
    func store(_ state: FileState, location: FileLocation, kind: ImageKind, metadata: BasicMetadata, isPositionInaccurate: Bool, values: SidecarValues, error: String?) throws {
        let url = URL(fileURLWithPath: "/" + location.path)
        let directory = url.deletingLastPathComponent().path.dropFirst()
        var assignments: [(String, any ValueConvertible)] = [
            ("volume", location.volume), ("path", location.path), ("directory", String(directory)),
            ("stem", url.deletingPathExtension().lastPathComponent.lowercased()), ("name", url.lastPathComponent), ("kind", kind.rawValue),
            ("size", state.size), ("modified_at", state.modifiedAt), ("stage", Stage.thumbnail.rawValue), ("error", error),
            ("sidecar_size", state.sidecarSize), ("sidecar_modified_at", state.sidecarModifiedAt), ("sidecar_hash", state.sidecarHash),
        ]
        assignments += [
            ("width", metadata.width), ("height", metadata.height), ("captured_at", metadata.capturedAt), ("utc_offset", metadata.utcOffset),
            ("time_of_day", metadata.capturedAt.map { ($0 - ($0 / 86400).rounded(.down) * 86400) / 60 }), ("make", metadata.make),
            ("body", metadata.model), ("lens", metadata.lensModel), ("focal_length", metadata.focalLength), ("focal_length_35mm", metadata.focalLength35mm),
            ("aperture", metadata.aperture), ("shutter_speed", metadata.shutterSpeed), ("iso", metadata.iso),
            ("exposure_program", metadata.exposureProgram?.rawValue), ("metering_mode", metadata.meteringMode?.rawValue),
            ("exposure_bias", metadata.exposureBias),
        ]
        assignments += [
            ("latitude", metadata.coordinate?.latitude), ("longitude", metadata.coordinate?.longitude), ("altitude", metadata.altitude),
            ("direction", metadata.direction), ("gps_time", metadata.gpsTime), ("is_position_inaccurate", isPositionInaccurate),
            ("sun_azimuth", Value.null), ("sun_altitude", Value.null), ("place", Value.null),
        ]
        let names = assignments.map(\.0)
        try writer.execute(
            """
            INSERT INTO photos (id, \(names.joined(separator: ", "))) VALUES (?\(String(repeating: ", ?", count: names.count)))
            ON CONFLICT (id) DO UPDATE SET \(names.map { "\($0) = excluded.\($0)" }.joined(separator: ", "))
            """, [state.id] + assignments.map(\.1))
        try writer.execute("DELETE FROM photos_position WHERE id = ?", [state.id])
        if let coordinate = metadata.coordinate {
            try writer.execute(
                "INSERT INTO photos_position VALUES (?, ?, ?, ?, ?)",
                [state.id, coordinate.latitude, coordinate.latitude, coordinate.longitude, coordinate.longitude])
        }
        try setValues(values, of: state.id)
    }

    /// Updates the metadata which is stored in the sidecar.
    func setValues(_ values: SidecarValues, of id: Int64) throws {
        try writer.execute(
            "UPDATE photos SET rating = ?, label = ?, sidecar_values = ? WHERE id = ?",
            [values.rating, values.label, String(decoding: try JSONEncoder().encode(values), as: UTF8.self), id])
        try writer.execute("DELETE FROM keywords WHERE photo_id = ?", [id])
        for keyword in values.allKeywords {
            try writer.execute("INSERT OR IGNORE INTO keywords (photo_id, keyword) VALUES (?, ?)", [id, keyword])
        }
        try updateText(of: id)
    }

    func setSidecar(_ state: FileState) throws {
        try writer.execute(
            "UPDATE photos SET sidecar_size = ?, sidecar_modified_at = ?, sidecar_hash = ? WHERE id = ?",
            [state.sidecarSize, state.sidecarModifiedAt, state.sidecarHash, state.id])
    }

    func remove(id: Int64) throws {
        try writer.execute("DELETE FROM photos WHERE id = ?", [id])
        try writer.execute("DELETE FROM keywords WHERE photo_id = ?", [id])
        try writer.execute("DELETE FROM photos_text WHERE rowid = ?", [id])
        try writer.execute("DELETE FROM photos_position WHERE id = ?", [id])
    }

    /// Changes the ID of the file which turned out to be the moved file.
    func changeID(from source: Int64, to destination: Int64) throws {
        try remove(id: destination)
        try writer.execute("UPDATE photos SET id = ? WHERE id = ?", [destination, source])
        try writer.execute("UPDATE photos SET primary_id = ? WHERE primary_id = ?", [destination, source])
        try writer.execute("UPDATE keywords SET photo_id = ? WHERE photo_id = ?", [destination, source])
        try writer.execute("UPDATE photos_position SET id = ? WHERE id = ?", [destination, source])
        try writer.execute("DELETE FROM photos_text WHERE rowid = ?", [source])
        try updateText(of: destination)
    }

    /// Removes the photos whose IDs don't belong to the files in the user store and returns the locations of the photos which are marked as missing there.
    func removeUnidentified() throws -> [FileLocation] {
        let rows = try read {
            try $0.query(
                """
                SELECT photos.id, photos.volume, photos.directory, photos.path, files.id IS NOT NULL
                FROM photos LEFT JOIN user.files AS files ON files.id = photos.id AND files.volume = photos.volume AND files.path = photos.path
                WHERE files.id IS NULL OR files.is_missing = 1
                """
            ) { (id: $0.int64(0), directory: FileLocation(volume: $0.string(1), path: $0.string(2)), path: $0.string(3), isIdentified: $0.bool(4)) }
        }
        let unidentified = rows.filter { !$0.isIdentified }
        try transaction {
            for row in unidentified {
                try remove(id: row.id)
            }
            for directory in Set(unidentified.map(\.directory)) {
                try updateCompanions(volume: directory.volume, directory: directory.path)
            }
        }
        return rows.filter(\.isIdentified).map { FileLocation(volume: $0.directory.volume, path: $0.path) }
    }

    /// Groups the files which have the same name except for the extension with the RAW file in the directory.
    func updateCompanions(volume: String, directory: String) throws {
        try writer.execute(
            """
            UPDATE photos SET primary_id = (
                SELECT r.id FROM photos AS r
                WHERE r.volume = photos.volume AND r.directory = photos.directory AND r.stem = photos.stem AND r.kind = 'raw' ORDER BY r.id LIMIT 1
            )
            WHERE volume = ? AND directory = ? AND kind <> 'raw'
            """, [volume, directory])
    }

    // MARK: Stages

    /// Returns the photos which wait for the stage. The volumes which are offline are skipped.
    func pending(_ stage: Stage, volumes: [String], limit: Int) throws -> [Photo] {
        try writer.query(
            """
            SELECT \(Self.columns) FROM photos
            WHERE stage = ? AND volume IN (\(volumes.map { _ in "?" }.joined(separator: ", "))) ORDER BY id DESC LIMIT ?
            """, [stage.rawValue] + volumes + [limit], Self.photo)
    }

    /// Counts the photos which haven't finished the stage.
    func pendingCount(_ stage: Stage, volumes: [String]) throws -> Int {
        try writer.queryOne(
            "SELECT count(*) FROM photos WHERE stage < 4 AND stage <= ? AND volume IN (\(volumes.map { _ in "?" }.joined(separator: ", ")))",
            [stage.rawValue] + volumes
        ) { $0.int(0) } ?? 0
    }

    func volumes() throws -> [String] {
        try writer.query("SELECT DISTINCT volume FROM photos") { $0.string(0) }
    }

    func finishThumbnail(id: Int64, contentHash: Data?, error: String?) throws {
        try writer.execute(
            "UPDATE photos SET stage = ?, content_hash = ?, error = coalesce(?, error) WHERE id = ?", [Stage.makerNote.rawValue, contentHash, error, id])
    }

    func finishMakerNote(id: Int64, lens: String?, lensID: String?, settings: CameraSettings?) throws {
        try writer.execute(
            "UPDATE photos SET stage = ?, lens = ?, lens_id = ?, camera_settings = ? WHERE id = ?",
            [Stage.derived.rawValue, lens, lensID, try settings.map { String(decoding: try JSONEncoder().encode($0), as: UTF8.self) }, id])
    }

    func finishDerived(id: Int64, sunAzimuth: Double?, sunAltitude: Double?, place: String?) throws {
        try writer.execute(
            "UPDATE photos SET stage = ?, sun_azimuth = ?, sun_altitude = ?, place = ? WHERE id = ?",
            [Stage.done.rawValue, sunAzimuth, sunAltitude, place, id])
        if place != nil {
            try updateText(of: id)
        }
    }

    /// Finishes the stage of the photo whose file can't be read now. The size is cleared, so that the next scan reads the file again.
    func skip(_ stage: Stage, id: Int64) throws {
        try writer.execute("UPDATE photos SET stage = ?, size = -1 WHERE id = ?", [stage.rawValue + 1, id])
    }

    /// Updates the statistics which are used by the planner of the queries.
    func optimize() throws {
        try writer.execute("PRAGMA analysis_limit = 1000")
        try writer.execute("ANALYZE")
    }

    private func updateText(of id: Int64) throws {
        let text = try writer.queryOne("SELECT name, coalesce(place, '') FROM photos WHERE id = ?", [id]) { ($0.string(0), $0.string(1)) }
        guard let text else { return }
        let keywords = try writer.query("SELECT keyword FROM keywords WHERE photo_id = ?", [id]) { $0.string(0) }
        try writer.execute("DELETE FROM photos_text WHERE rowid = ?", [id])
        try writer.execute(
            "INSERT INTO photos_text (rowid, name, keywords, place) VALUES (?, ?, ?, ?)",
            [id, TextIndex.tokens(text.0), TextIndex.tokens(keywords.joined(separator: " ")), TextIndex.tokens(text.1)])
    }

    /// Each reader has its own connection, so that the readers don't wait for each other and the writer.
    private func read<T>(_ body: (Database) throws -> T) throws -> T {
        let reader: Database
        if let idle = lock.withLock({ idleReaders.popLast() }) {
            reader = idle
        } else {
            reader = try Database(path: path, readOnly: true)
            try reader.execute("ATTACH DATABASE ? AS user", [userPath])
        }
        defer { lock.withLock { idleReaders.append(reader) } }
        return try body(reader)
    }

    /// The IDs are passed as a parameter because the number of the parameters is limited.
    private static func jsonArray(_ ids: [Int64]) -> String {
        "[\(ids.map(String.init).joined(separator: ","))]"
    }

    private static func photo(_ row: Row) throws -> Photo {
        var metadata = BasicMetadata()
        metadata.width = row.int(5)
        metadata.height = row.int(6)
        metadata.capturedAt = row.optionalDouble(7)
        metadata.utcOffset = row.optionalInt(8)
        metadata.make = row.optionalString(9)
        metadata.model = row.optionalString(10)
        metadata.lensModel = row.optionalString(11)
        metadata.focalLength = row.optionalDouble(13)
        metadata.focalLength35mm = row.optionalDouble(14)
        metadata.aperture = row.optionalDouble(15)
        metadata.shutterSpeed = row.optionalDouble(16)
        metadata.iso = row.optionalInt(17)
        if let latitude = row.optionalDouble(18), let longitude = row.optionalDouble(19) {
            metadata.coordinate = Coordinate(latitude: latitude, longitude: longitude)
        }
        metadata.altitude = row.optionalDouble(20)
        metadata.direction = row.optionalDouble(21)
        metadata.gpsTime = row.optionalDouble(22)
        metadata.exposureProgram = row.optionalInt(30).flatMap(ExposureProgram.init)
        metadata.meteringMode = row.optionalInt(31).flatMap(MeteringMode.init)
        metadata.exposureBias = row.optionalDouble(32)
        let values = try row.optionalString(26).map { try JSONDecoder().decode(SidecarValues.self, from: Data($0.utf8)) }
        let settings = try row.optionalString(33).map { try JSONDecoder().decode(CameraSettings.self, from: Data($0.utf8)) }
        return Photo(
            id: row.int64(0), location: FileLocation(volume: row.string(1), path: row.string(2)), kind: ImageKind(rawValue: row.string(3)) ?? .raw,
            contentHash: row.optionalData(4), metadata: metadata, lens: row.optionalString(11), lensID: row.optionalString(12),
            settings: settings ?? CameraSettings(), isPositionInaccurate: row.bool(23), values: values ?? SidecarValues(), sunAzimuth: row.optionalDouble(27),
            sunAltitude: row.optionalDouble(28), place: row.optionalString(29))
    }
}
