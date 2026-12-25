import AppKit
import SiftLibrary
import SwiftUI

/// Selects the day by the click, or the range by the drag or the click with the shift key.
struct CalendarView: NSViewRepresentable {
    @Binding var bounds: Bounds

    @MainActor
    final class Coordinator: NSObject {
        var bounds: Binding<Bounds>

        init(bounds: Binding<Bounds>) {
            self.bounds = bounds
        }

        @objc func rangeDidChange(_ picker: NSDatePicker) {
            let start = picker.dateValue.timeIntervalSince1970
            let range = Bounds(min: Format.day(of: start).min, max: Format.day(of: start + picker.timeInterval).max)
            if bounds.wrappedValue != range {
                bounds.wrappedValue = range
            }
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(bounds: $bounds)
    }

    func makeNSView(context: Context) -> NSDatePicker {
        let picker = NSDatePicker()
        picker.datePickerStyle = .clockAndCalendar
        picker.datePickerElements = .yearMonthDay
        picker.datePickerMode = .range
        picker.isBordered = false
        // The dates are the clock of the camera, which is handled as UTC.
        var calendar = Calendar(identifier: .gregorian)
        calendar.locale = .current
        calendar.timeZone = .gmt
        picker.calendar = calendar
        picker.timeZone = .gmt
        picker.dateValue = Date().addingTimeInterval(Double(TimeZone.current.secondsFromGMT()))
        picker.target = context.coordinator
        picker.action = #selector(Coordinator.rangeDidChange(_:))
        return picker
    }

    func updateNSView(_ picker: NSDatePicker, context: Context) {
        context.coordinator.bounds = $bounds
        guard let start = bounds.min ?? bounds.max.map({ Format.day(of: $0).min ?? $0 }) else { return }
        let days = (((bounds.max ?? start) - start) / 86400).rounded(.down)
        // The month which is shown is changed by the assignment.
        if picker.dateValue.timeIntervalSince1970 != start || picker.timeInterval != max(days, 0) * 86400 {
            picker.dateValue = Date(timeIntervalSince1970: start)
            picker.timeInterval = max(days, 0) * 86400
        }
    }
}
