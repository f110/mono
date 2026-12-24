import Charts
import SiftLibrary
import SwiftUI

/// Shows how the equipment and the settings are used in the photos which match the query.
struct StatisticsView: View {
    let model: BrowserModel

    @State private var histograms: [SearchQuery.Field: [HistogramBin]] = [:]
    @State private var lenses: [HistogramBin] = []

    private nonisolated static let fields: [(field: SearchQuery.Field, title: String, unit: String)] = [
        (.focalLength, "焦点距離", "mm"), (.aperture, "絞り", ""), (.shutterSpeed, "シャッター速度", "秒"), (.iso, "ISO", ""), (.timeOfDay, "時間帯", "時"),
        (.capturedAt, "年", "年"),
    ]
    private nonisolated static let maximumLenses = 12

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                if !lenses.isEmpty {
                    LensChart(bins: lenses)
                }
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 360), spacing: 16)], spacing: 16) {
                    ForEach(Self.fields, id: \.field) { field, title, unit in
                        if let bins = histograms[field], !bins.isEmpty {
                            Histogram(title: title, unit: unit, bins: bins).accessibilityIdentifier("histogram-\(field.rawValue)")
                        }
                    }
                }
            }
            .padding(16)
        }
        .overlay {
            if model.ids.isEmpty {
                ContentUnavailableView("写真がありません", systemImage: "chart.bar")
            }
        }
        .accessibilityIdentifier("statistics")
        .task(id: model.revision) { await load() }
    }

    private func load() async {
        let (catalog, query) = (model.library.catalog, model.query)
        let result = await Task.detached(priority: .userInitiated) {
            var histograms: [SearchQuery.Field: [HistogramBin]] = [:]
            for (field, _, _) in Self.fields {
                histograms[field] = try? catalog.histogram(of: field, in: query)
            }
            var unselected = query
            unselected.facets[.lens] = nil
            let selected = query.facets[.lens] ?? []
            let lenses = ((try? catalog.values(of: .lens, in: unselected)) ?? []).filter { selected.isEmpty || selected.contains($0.value) }
            return (histograms, lenses.map { HistogramBin(label: $0.value, count: $0.count) })
        }.value
        guard !Task.isCancelled else { return }
        histograms = result.0
        lenses = Array(result.1.prefix(Self.maximumLenses))
        if result.1.count > Self.maximumLenses {
            lenses.append(HistogramBin(label: "その他", count: result.1.dropFirst(Self.maximumLenses).reduce(0) { $0 + $1.count }))
        }
    }
}

private struct Histogram: View {
    let title: String
    let unit: String
    let bins: [HistogramBin]

    @State private var hovered: String?

    var body: some View {
        ChartCard(title: title, detail: hovered.flatMap { label in bins.first { $0.label == label } }.map { "\($0.label)\(unit): \($0.count)枚" }) {
            Chart(bins, id: \.label) { bin in
                BarMark(x: .value(title, bin.label), y: .value("枚数", bin.count), width: bins.count < 12 ? .fixed(24) : .inset(1))
                    .cornerRadius(4)
                    .foregroundStyle(barColor.opacity(hovered == nil || hovered == bin.label ? 1 : 0.5))
                    .accessibilityLabel("\(bin.label)\(unit)")
                    .accessibilityValue("\(bin.count)枚")
            }
            .chartXSelection(value: $hovered)
            .chartXAxis { AxisMarks { AxisValueLabel(collisionResolution: .greedy) } }
            .chartYAxis { AxisMarks(values: .automatic(desiredCount: 4)) }
            .onContinuousHover { phase in
                if case .ended = phase { hovered = nil }
            }
            .chartOverlay { proxy in
                GeometryReader { geometry in
                    Color.clear.contentShape(Rectangle()).onContinuousHover { phase in
                        guard case .active(let location) = phase, let frame = proxy.plotFrame else {
                            hovered = nil
                            return
                        }
                        hovered = proxy.value(atX: location.x - geometry[frame].minX)
                    }
                }
            }
            .frame(height: 180)
        }
    }
}

/// The names are placed out of the chart because the labels of the vertical axis are drawn at the edges of the rows, not at the centers.
private struct LensChart: View {
    let bins: [HistogramBin]
    private let rowHeight = 24.0

    var body: some View {
        ChartCard(title: "レンズ", detail: nil) {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(bins, id: \.label) { Text($0.label).lineLimit(1).frame(height: rowHeight) }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
                Chart(bins, id: \.label) { bin in
                    BarMark(x: .value("枚数", bin.count), y: .value("レンズ", bin.label), height: .fixed(14))
                        .cornerRadius(4)
                        .foregroundStyle(barColor)
                        .annotation(position: .trailing) { Text("\(bin.count)").font(.caption).foregroundStyle(.secondary) }
                        .accessibilityLabel(bin.label)
                        .accessibilityValue("\(bin.count)枚")
                }
                .chartXAxis(.hidden)
                .chartYAxis(.hidden)
                .frame(height: Double(bins.count) * rowHeight)
            }
        }
        .accessibilityIdentifier("histogram-lens")
    }
}

private struct ChartCard<Content: View>: View {
    let title: String
    let detail: String?
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(title).font(.headline)
                Spacer()
                Text(detail ?? " ").font(.caption).foregroundStyle(.secondary).monospacedDigit()
            }
            content
        }
        .padding(12)
        .background(.background, in: RoundedRectangle(cornerRadius: 8))
        .accessibilityElement(children: .contain)
    }
}

private let barColor = Color(
    nsColor: NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            ? NSColor(srgbRed: 0x33 / 255, green: 0x8c / 255, blue: 0xed / 255, alpha: 1)
            : NSColor(srgbRed: 0x25 / 255, green: 0x7d / 255, blue: 0xe0 / 255, alpha: 1)
    })
