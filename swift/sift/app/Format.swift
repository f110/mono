import AppKit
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

    static func title(of kind: TagValue.Kind) -> String {
        switch kind {
        case .text: "文字列"
        case .number: "数値"
        case .date: "日付"
        }
    }

    static func shutterSpeed(_ seconds: Double) -> String {
        if seconds >= 0.3 {
            return "\(number(seconds))\""
        }
        return "1/\(number((1 / seconds).rounded()))"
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
        let text = date(time)
        return Bounds(min: parseDate(text, end: false), max: parseDate(text, end: true))
    }

    static func timeOfDay(_ minutes: Double) -> String {
        let minutes = Int(minutes)
        return String(format: "%02d:%02d", minutes / 60, minutes % 60)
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
