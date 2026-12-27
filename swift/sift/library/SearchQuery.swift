import Foundation
import SiftSQLite

/// The inclusive range. The side of nil is unlimited.
public struct Bounds: Hashable, Codable, Sendable {
    public var min: Double?
    public var max: Double?

    public init(min: Double? = nil, max: Double? = nil) {
        self.min = min
        self.max = max
    }

    public var isEmpty: Bool { min == nil && max == nil }
}

public struct Region: Hashable, Codable, Sendable {
    public var south: Double
    public var north: Double
    public var west: Double
    /// It is less than west when the region crosses the antimeridian.
    public var east: Double

    public init(south: Double, north: Double, west: Double, east: Double) {
        self.south = south
        self.north = north
        self.west = west
        self.east = east
    }
}

public enum Facet: String, CaseIterable, Codable, CodingKeyRepresentable, Sendable {
    case body
    case lens
    case rating
    case label
    case keyword
    case tag
}

public struct FacetValue: Hashable, Sendable {
    public let value: String
    public let count: Int

    public init(value: String, count: Int) {
        self.value = value
        self.count = count
    }
}

/// The conditions to search. All conditions have to be satisfied.
public struct SearchQuery: Hashable, Codable, Sendable {
    /// The fields which can be limited by the range.
    public enum Field: String, CaseIterable, Codable, CodingKeyRepresentable, Sendable {
        case focalLength
        case aperture
        /// Seconds
        case shutterSpeed
        case iso
        /// The seconds from the epoch as if the time zone was UTC.
        case capturedAt
        /// Minutes from the midnight. The range wraps around when min is larger than max.
        case timeOfDay
        case rating
        /// Degrees from the north. The range wraps around when min is larger than max.
        case sunAzimuth
        case sunAltitude

        var column: String {
            switch self {
            case .focalLength: "focal_length"
            case .aperture: "aperture"
            case .shutterSpeed: "shutter_speed"
            case .iso: "iso"
            case .capturedAt: "captured_at"
            case .timeOfDay: "time_of_day"
            case .rating: "rating"
            case .sunAzimuth: "sun_azimuth"
            case .sunAltitude: "sun_altitude"
            }
        }

        var isCyclic: Bool {
            self == .timeOfDay || self == .sunAzimuth
        }
    }

    public enum LocationFilter: String, CaseIterable, Codable, Sendable {
        case any
        case located
        /// The position was fixed at the time when the photo was taken.
        case accurate
        case inaccurate
        case missing
    }

    public struct TagCondition: Hashable, Codable, Sendable {
        public var name: String
        public var kind: TagValue.Kind
        /// The text which is contained in the value of the tag.
        public var text: String?
        /// Whether the text has to be the same as the value of the tag.
        public var isExact: Bool
        public var bounds: Bounds

        public init(name: String, kind: TagValue.Kind, text: String? = nil, isExact: Bool = false, bounds: Bounds = Bounds()) {
            self.name = name
            self.kind = kind
            self.text = text
            self.isExact = isExact
            self.bounds = bounds
        }

        /// The key may be missing for the same reason as the query.
        public init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            name = try container.decode(String.self, forKey: .name)
            kind = try container.decode(TagValue.Kind.self, forKey: .kind)
            text = try container.decodeIfPresent(String.self, forKey: .text)
            isExact = try container.decodeIfPresent(Bool.self, forKey: .isExact) ?? false
            bounds = try container.decode(Bounds.self, forKey: .bounds)
        }
    }

    /// The words which are separated by the white space. They match the file name, the keywords and the name of the place.
    public var text = ""
    public var ranges: [Field: Bounds] = [:]
    /// The photo has to have one of the values of each facet.
    public var facets: [Facet: Set<String>] = [:]
    public var tags: [TagCondition] = []
    public var region: Region?
    public var location = LocationFilter.any
    public var folder: FileLocation?

    public init() {}

    /// The keys may be missing because the queries of the smart albums were saved by the older version.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        text = try container.decodeIfPresent(String.self, forKey: .text) ?? text
        ranges = try container.decodeIfPresent([Field: Bounds].self, forKey: .ranges) ?? ranges
        facets = try container.decodeIfPresent([Facet: Set<String>].self, forKey: .facets) ?? facets
        tags = try container.decodeIfPresent([TagCondition].self, forKey: .tags) ?? tags
        region = try container.decodeIfPresent(Region.self, forKey: .region)
        location = try container.decodeIfPresent(LocationFilter.self, forKey: .location) ?? location
        folder = try container.decodeIfPresent(FileLocation.self, forKey: .folder)
    }

    /// Whether the query matches all photos.
    public var isEmpty: Bool { self == SearchQuery() }

    /// Builds the condition for the table photos.
    func condition(excluding excluded: Facet? = nil) -> (sql: String, parameters: [any ValueConvertible]) {
        var terms = ["photos.primary_id IS NULL"]
        var parameters: [any ValueConvertible] = []

        let words = text.split(whereSeparator: \.isWhitespace).map { TextIndex.match(String($0)) }
        if !words.isEmpty {
            terms.append("photos.id IN (SELECT rowid FROM photos_text WHERE photos_text MATCH ?)")
            parameters.append(words.joined(separator: " AND "))
        }

        for (field, bounds) in ranges.sorted(by: { $0.key.rawValue < $1.key.rawValue }) {
            if field.isCyclic, let min = bounds.min, let max = bounds.max, min > max {
                terms.append("(photos.\(field.column) >= ? OR photos.\(field.column) <= ?)")
                parameters += [min, max]
                continue
            }
            // The rationals of EXIF such as 1/30 may be rounded. The tolerance is smaller than the step of the setting of the camera.
            let tolerance = [.focalLength, .aperture, .shutterSpeed].contains(field) ? 1e-3 : 0
            if let min = bounds.min {
                terms.append("photos.\(field.column) >= ?")
                parameters.append(min - abs(min) * tolerance)
            }
            if let max = bounds.max {
                terms.append("photos.\(field.column) <= ?")
                parameters.append(max + abs(max) * tolerance)
            }
        }

        for (facet, values) in facets.sorted(by: { $0.key.rawValue < $1.key.rawValue }) where facet != excluded && !values.isEmpty {
            let placeholders = Array(repeating: "?", count: values.count).joined(separator: ", ")
            switch facet {
            case .body, .lens, .label:
                terms.append("photos.\(facet.rawValue) IN (\(placeholders))")
            case .rating:
                terms.append("photos.rating IN (\(placeholders))")
                parameters += values.sorted().map { Int($0) ?? 0 }
                continue
            case .keyword:
                // The keywords under the value match too. "}" is the next character of "|".
                let conditions = values.sorted().map { value in
                    parameters += [value, value + "|", value + "}"]
                    return "keyword = ? OR (keyword >= ? AND keyword < ?)"
                }
                terms.append("photos.id IN (SELECT photo_id FROM keywords WHERE \(conditions.joined(separator: " OR ")))")
                continue
            case .tag:
                terms.append("photos.id IN (SELECT file_id FROM user.tags WHERE name IN (\(placeholders)))")
                parameters += values.map(\.precomposedStringWithCanonicalMapping).sorted()
                continue
            }
            parameters += values.sorted()
        }

        for tag in tags {
            var tagTerms = ["name = ?", "kind = ?"]
            parameters += [tag.name.precomposedStringWithCanonicalMapping, tag.kind.rawValue]
            if let text = tag.text, !text.isEmpty {
                tagTerms.append(tag.isExact ? "value = ?" : "instr(lower(value), lower(?)) > 0")
                parameters.append(text)
            }
            if let min = tag.bounds.min {
                tagTerms.append("value >= ?")
                parameters.append(min)
            }
            if let max = tag.bounds.max {
                tagTerms.append("value <= ?")
                parameters.append(max)
            }
            terms.append("photos.id IN (SELECT file_id FROM user.tags WHERE \(tagTerms.joined(separator: " AND ")))")
        }

        if let region {
            // The coordinates in the R*Tree are rounded to 32 bits, so that they are compared again with the exact value.
            let longitudes: [(Double, Double)] = region.west <= region.east ? [(region.west, region.east)] : [(region.west, 180), (-180, region.east)]
            let conditions = longitudes.map { (west: Double, east: Double) -> String in
                parameters += [region.north, region.south, east, west, region.south, region.north, west, east]
                return """
                    (photos.id IN (
                        SELECT id FROM photos_position
                        WHERE min_latitude <= ? AND max_latitude >= ? AND min_longitude <= ? AND max_longitude >= ?
                    ) AND photos.latitude BETWEEN ? AND ? AND photos.longitude BETWEEN ? AND ?)
                    """
            }
            terms.append("(\(conditions.joined(separator: " OR ")))")
        }

        switch location {
        case .any: break
        case .located: terms.append("photos.latitude IS NOT NULL")
        case .accurate: terms.append("photos.latitude IS NOT NULL AND photos.is_position_inaccurate = 0")
        case .inaccurate: terms.append("photos.latitude IS NOT NULL AND photos.is_position_inaccurate = 1")
        case .missing: terms.append("photos.latitude IS NULL")
        }

        if let folder {
            terms.append("photos.volume = ?")
            parameters.append(folder.volume)
            if !folder.path.isEmpty {
                // "0" is the next character of "/".
                terms.append("photos.path >= ? AND photos.path < ?")
                parameters += [folder.path + "/", folder.path + "0"]
            }
        }
        return (terms.joined(separator: " AND "), parameters)
    }
}

/// The condition which is made from a value of the photo to find the photos of the same value.
public enum ValueFilter: Hashable, Sendable {
    case range(SearchQuery.Field, Bounds)
    case facet(Facet, String)
    /// All of the words have to match.
    case text(String)
    case tag(SearchQuery.TagCondition)
}

extension SearchQuery {
    public func contains(_ filter: ValueFilter) -> Bool {
        switch filter {
        case .range(let field, let bounds): ranges[field] == bounds
        case .facet(let facet, let value): facets[facet] == [value]
        case .text(let text): Set(text.split(whereSeparator: \.isWhitespace)).isSubset(of: self.text.split(whereSeparator: \.isWhitespace))
        case .tag(let condition): tags.contains(condition)
        }
    }

    /// Removes the condition if the query has it. Otherwise it replaces the condition of the same item.
    public mutating func toggle(_ filter: ValueFilter) {
        let isOn = !contains(filter)
        switch filter {
        case .range(let field, let bounds):
            ranges[field] = isOn ? bounds : nil
        case .facet(let facet, let value):
            facets[facet] = isOn ? [value] : nil
        case .text(let text):
            let words = text.split(whereSeparator: \.isWhitespace)
            let others = self.text.split(whereSeparator: \.isWhitespace).filter { !words.contains($0) }
            self.text = (isOn ? others + words : others).joined(separator: " ")
        case .tag(let condition):
            tags.removeAll { $0.name == condition.name }
            if isOn {
                tags.append(condition)
            }
        }
    }
}

public struct PhotoOrder: Hashable, Codable, Sendable {
    public enum Key: String, CaseIterable, Codable, Sendable {
        case capturedAt
        case fileName
        case focalLength
        case aperture
        case shutterSpeed
        case iso
        case rating
        case body
        case lens
        case sunAltitude

        var expression: String {
            switch self {
            case .capturedAt: "captured_at"
            case .fileName: "name COLLATE NOCASE"
            case .focalLength: "focal_length"
            case .aperture: "aperture"
            case .shutterSpeed: "shutter_speed"
            case .iso: "iso"
            case .rating: "rating"
            case .body: "body"
            case .lens: "lens"
            case .sunAltitude: "sun_altitude"
            }
        }

        /// Whether the photos can be grouped by the value. It isn't useful when almost every photo has the different value.
        public var isGroupable: Bool { groupExpression != nil }

        var groupExpression: String? {
            switch self {
            case .capturedAt: "strftime('%Y/%m', photos.captured_at, 'unixepoch')"
            case .fileName, .sunAltitude: nil
            case .focalLength, .aperture, .shutterSpeed, .iso, .rating, .body, .lens: "photos.\(expression)"
            }
        }
    }

    public var key: Key
    public var ascending: Bool

    public init(key: Key = .capturedAt, ascending: Bool = false) {
        self.key = key
        self.ascending = ascending
    }

    /// The photos without the value are always at the end.
    var clause: String {
        let direction = ascending ? "ASC" : "DESC"
        return "photos.\(key.expression) \(direction) NULLS LAST, photos.id \(direction)"
    }
}

/// FTS5 can't find the words of Japanese which are shorter than 3 characters with the built-in tokenizers,
/// so that the text is indexed as the sequence of the pairs of the characters.
enum TextIndex {
    /// Converts the text to the tokens which are separated by the space.
    static func tokens(_ text: String) -> String {
        text.split(whereSeparator: \.isWhitespace).map { word in
            let characters = Array(normalize(word))
            return (0..<characters.count).map { index in
                encode(characters[index...min(index + 1, characters.count - 1)])
            }.joined(separator: " ")
        }.joined(separator: " \(separator) ")
    }

    /// Builds the expression of FTS5 which matches the text containing the word.
    static func match(_ word: String) -> String {
        let characters = Array(normalize(word[...]))
        guard characters.count > 1 else { return "\"\(encode(characters[...]))\"*" }
        let pairs = (0..<characters.count - 1).map { encode(characters[$0...$0 + 1]) }
        return "\"\(pairs.joined(separator: " "))\""
    }

    private static let separator = "zz"

    private static func normalize(_ text: Substring) -> String {
        text.precomposedStringWithCompatibilityMapping.lowercased()
    }

    /// Encodes the characters in hexadecimal because the tokenizer removes the symbols. "z" terminates each code point.
    private static func encode(_ characters: ArraySlice<Character>) -> String {
        characters.flatMap(\.unicodeScalars).map { String($0.value, radix: 16) + "z" }.joined()
    }
}
