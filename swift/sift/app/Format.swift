import AppKit
import SiftImage
import SiftLibrary

/// Conversion between the values of the metadata and the text which is shown.
enum Format {
    /// The names of the labels are the same as the other tools because they are written in XMP.
    static let labels: [(value: String, title: String, color: NSColor)] = [
        ("Red", "レッド", .systemRed), ("Yellow", "イエロー", .systemYellow), ("Green", "グリーン", .systemGreen), ("Blue", "ブルー", .systemBlue),
        ("Purple", "パープル", .systemPurple),
    ]

    static func color(ofLabel label: String) -> NSColor {
        labels.first { $0.value == label }?.color ?? .systemGray
    }

    static func title(ofLabel label: String) -> String {
        labels.first { $0.value == label }?.title ?? label
    }

    static func stars(_ rating: Int) -> String {
        rating < 0 ? "除外" : String(repeating: "★", count: rating)
    }

    static func title(ofRating rating: Int) -> String {
        rating == 0 ? "レーティングなし" : stars(rating)
    }

    static func title(ofKeyword keyword: String) -> String {
        keyword.replacingOccurrences(of: "|", with: " › ")
    }

    static func title(of kind: TagValue.Kind) -> String {
        switch kind {
        case .text: "文字列"
        case .number: "数値"
        case .date: "日付"
        }
    }

    static func title(of field: SearchQuery.Field) -> String {
        switch field {
        case .focalLength: "焦点距離"
        case .aperture: "絞り"
        case .shutterSpeed: "シャッター"
        case .iso: "ISO"
        case .capturedAt: "日付"
        case .timeOfDay: "時刻"
        case .rating: "レーティング"
        case .sunAzimuth: "太陽の方位"
        case .sunAltitude: "太陽の高度"
        }
    }

    static func title(of facet: Facet) -> String {
        switch facet {
        case .body: "ボディ"
        case .lens: "レンズ"
        case .rating: "レーティング"
        case .label: "ラベル"
        case .keyword: "キーワード"
        case .tag: "タグ"
        }
    }

    static func title(of key: PhotoOrder.Key) -> String {
        switch key {
        case .capturedAt: "撮影日時"
        case .fileName: "ファイル名"
        case .focalLength: "焦点距離"
        case .aperture: "絞り"
        case .shutterSpeed: "シャッター速度"
        case .iso: "ISO"
        case .rating: "レーティング"
        case .body: "ボディ"
        case .lens: "レンズ"
        case .sunAltitude: "太陽の高度"
        }
    }

    static func title(ofAscending ascending: Bool) -> String {
        ascending ? "昇順" : "降順"
    }

    static func title(of value: String, in facet: Facet) -> String {
        switch facet {
        case .rating: title(ofRating: Int(value) ?? 0)
        case .label: title(ofLabel: value)
        case .keyword: title(ofKeyword: value)
        default: value
        }
    }

    static func title(ofGroup value: String?, by key: PhotoOrder.Key) -> String {
        guard let value else { return "なし" }
        switch key {
        case .capturedAt: return "\(value.prefix(4))年\(Int(value.suffix(2)) ?? 0)月"
        case .focalLength: return "\(number(Double(value) ?? 0)) mm"
        case .aperture: return "f/\(number(Double(value) ?? 0))"
        case .shutterSpeed: return shutterSpeed(Double(value) ?? 0)
        case .iso: return "ISO \(value)"
        case .rating: return title(ofRating: Int(value) ?? 0)
        case .fileName, .body, .lens, .sunAltitude: return value
        }
    }

    static func title(of location: SearchQuery.LocationFilter, isInRegion: Bool) -> String {
        switch location {
        case .any: isInRegion ? "地図の範囲内" : "すべて"
        case .located: "位置あり"
        case .accurate: isInRegion ? "範囲内の精度高" : "精度高"
        case .inaccurate: isInRegion ? "範囲内の精度低" : "精度低"
        case .missing: "位置なし"
        }
    }

    static func shutterSpeed(_ seconds: Double) -> String {
        if seconds >= 0.3 {
            return "\(number(seconds))\""
        }
        return "1/\(number((1 / seconds).rounded()))"
    }

    /// Adds the 35mm equivalent when the image doesn't cover the full frame. The size of the sensor isn't recorded in EXIF and the
    /// equivalent is an integer, so that the difference of less than 1 mm is the rounding.
    static func focalLength(_ metadata: BasicMetadata) -> String? {
        guard let focalLength = metadata.focalLength else { return nil }
        let text = "\(number(focalLength)) mm"
        guard let equivalent = metadata.focalLength35mm, abs(equivalent - focalLength) >= 1 else { return text }
        return "\(text) (35mm換算: \(number(equivalent)) mm)"
    }

    static func number(_ value: Double) -> String {
        value.formatted(.number.precision(.fractionLength(0...2)).grouping(.never).locale(Locale(identifier: "en_US_POSIX")))
    }

    /// The time is the clock of the camera, so that it is formatted in UTC.
    static func dateTime(_ time: Double) -> String {
        Date(timeIntervalSince1970: time).formatted(
            Date.VerbatimFormatStyle(
                format: "\(year: .padded(4))/\(month: .twoDigits)/\(day: .twoDigits) \(hour: .twoDigits(clock: .twentyFourHour, hourCycle: .zeroBased)):\(minute: .twoDigits):\(second: .twoDigits)",
                timeZone: .gmt, calendar: Calendar(identifier: .gregorian)))
    }

    static func date(_ time: Double) -> String {
        String(dateTime(time).prefix(10))
    }

    /// Returns the same range as the one when the date is input.
    static func day(of time: Double) -> Bounds {
        bounds(ofPeriod: date(time))
    }

    /// Returns the range from the beginning to the end of "2026/03/04", "2026/03" or "2026".
    static func bounds(ofPeriod text: String) -> Bounds {
        Bounds(min: parseDate(text, end: false), max: parseDate(text, end: true))
    }

    /// Returns the year such as "2026" or the month such as "2026/03" when the range is the whole of it.
    static func period(of bounds: Bounds?) -> String? {
        guard let bounds, let text = bounds.min.map(date) else { return nil }
        return [4, 7].map { String(text.prefix($0)) }.first { self.bounds(ofPeriod: $0) == bounds }
    }

    static func timeOfDay(_ minutes: Double) -> String {
        let minutes = Int(minutes)
        return String(format: "%02d:%02d", minutes / 60, minutes % 60)
    }

    // MARK: Conditions

    /// Describes each condition in the order of the sidebar. The folder isn't included because it is the source of the photos.
    static func conditions(of query: SearchQuery) -> [String] {
        var result: [String] = []
        let words = query.text.split(whereSeparator: \.isWhitespace)
        if !words.isEmpty {
            result.append("「\(words.joined(separator: " "))」")
        }
        for field in SearchQuery.Field.allCases {
            guard let bounds = query.ranges[field] else { continue }
            let text = range(bounds) { value in
                switch field {
                case .focalLength: "\(number(value)) mm"
                case .aperture: "f/\(number(value))"
                case .shutterSpeed: shutterSpeed(value)
                case .iso, .rating: number(value)
                case .capturedAt: date(value)
                case .timeOfDay: timeOfDay(value)
                case .sunAzimuth, .sunAltitude: "\(number(value))°"
                }
            }
            result.append("\(title(of: field)): \(text)")
        }
        if query.region != nil || query.location != .any {
            result.append("位置情報: \(title(of: query.location, isInRegion: query.region != nil))")
        }
        for facet in Facet.sidebarOrder {
            guard let values = query.facets[facet], !values.isEmpty else { continue }
            result.append("\(title(of: facet)): \(values.sorted().map { title(of: $0, in: facet) }.joined(separator: "、"))")
        }
        for tag in query.tags {
            if let text = tag.text, !text.isEmpty {
                result.append("\(tag.name)\(tag.isExact ? " (完全一致)" : ""): \(text)")
            } else if !tag.bounds.isEmpty {
                result.append("\(tag.name): \(range(tag.bounds, format: tag.kind == .date ? date : number))")
            } else {
                result.append("タグ: \(tag.name)")
            }
        }
        return result
    }

    private static func range(_ bounds: Bounds, format: (Double) -> String) -> String {
        let (min, max) = (bounds.min.map(format), bounds.max.map(format))
        return min == max ? min ?? "" : "\(min ?? "")–\(max ?? "")"
    }

    // MARK: Parse

    /// Parses "1/250", "0.5" and "2\"".
    static func parseShutterSpeed(_ text: String) -> Double? {
        let text = text.replacingOccurrences(of: "\"", with: "").replacingOccurrences(of: "s", with: "")
        let parts = text.split(separator: "/").compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }
        switch parts.count {
        case 1 where parts[0] > 0 && !text.contains("/"): return parts[0]
        case 2 where parts[1] > 0: return parts[0] / parts[1]
        default: return nil
        }
    }

    static func parseNumber(_ text: String) -> Double? {
        Double(text.trimmingCharacters(in: .whitespaces))
    }

    /// Parses "2026/03/04", "2026/03" and "2026" as the beginning of the period or the end of the period.
    static func parseDate(_ text: String, end: Bool) -> Double? {
        let parts = text.split(whereSeparator: { "-/.".contains($0) }).compactMap { Int($0.trimmingCharacters(in: .whitespaces)) }
        guard (1...3).contains(parts.count), parts[0] >= 1000 else { return nil }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        let components = DateComponents(year: parts[0], month: parts.count > 1 ? parts[1] : 1, day: parts.count > 2 ? parts[2] : 1)
        guard components.isValidDate(in: calendar), let start = calendar.date(from: components) else { return nil }
        guard end else { return start.timeIntervalSince1970 }
        let unit: Calendar.Component = [.year, .month, .day][parts.count - 1]
        return calendar.date(byAdding: unit, value: 1, to: start).map { $0.timeIntervalSince1970 - 0.001 }
    }

    static func parseTimeOfDay(_ text: String) -> Double? {
        let parts = text.split(separator: ":").compactMap { Int($0.trimmingCharacters(in: .whitespaces)) }
        guard (1...2).contains(parts.count), (0...24).contains(parts[0]) else { return nil }
        let minutes = parts.count == 2 ? parts[1] : 0
        guard (0..<60).contains(minutes) else { return nil }
        return Double(parts[0] * 60 + minutes)
    }
}

extension Facet {
    static let sidebarOrder: [Facet] = [.rating, .label, .body, .lens, .keyword, .tag]
}
