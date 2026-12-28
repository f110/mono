import AppKit
import MapKit
import SiftImage
import SiftLibrary

/// Shows the positions of the photos. The photos are grouped by the database because MapKit can't handle hundreds of thousands of the annotations.
final class MapViewController: NSViewController, MKMapViewDelegate {
    /// The cells which have more photos than this value are drawn as the heat map instead of the markers unless zooming in doesn't separate the photos.
    static let heatThreshold = 100

    let mapView = MKMapView()
    let regionButton = NSButton(title: "範囲で絞り込む", target: nil, action: nil)

    private(set) var cells: Set<MapCell> = []

    private let model: BrowserModel
    private let drawingView = RegionDrawingView()
    private var refreshTask: Task<Void, Never>?
    private var selectionTask: Task<Void, Never>?
    private var isRegionFitted = false
    private var dataOverlays: [any MKOverlay] = []
    private var regionOverlay: MKPolygon?

    /// The size of the cell on the screen in points.
    private static let cellSize = 48.0

    init(model: BrowserModel) {
        self.model = model
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override func loadView() {
        view = NSView()
        mapView.delegate = self
        mapView.showsZoomControls = true
        mapView.showsCompass = true
        mapView.isPitchEnabled = false
        mapView.isRotateEnabled = false
        mapView.register(MKMarkerAnnotationView.self, forAnnotationViewWithReuseIdentifier: MKMapViewDefaultAnnotationViewReuseIdentifier)
        mapView.register(MKMarkerAnnotationView.self, forAnnotationViewWithReuseIdentifier: MKMapViewDefaultClusterAnnotationViewReuseIdentifier)
        mapView.setAccessibilityIdentifier("map")
        regionButton.setButtonType(.pushOnPushOff)
        regionButton.bezelStyle = .glass
        regionButton.target = self
        regionButton.action = #selector(toggleDrawing)
        regionButton.setAccessibilityIdentifier("draw-region")
        drawingView.isHidden = true
        drawingView.onFinish = { [weak self] in self?.finishDrawing($0) }
        for subview in [mapView, drawingView, regionButton] {
            subview.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(subview)
        }
        for subview in [mapView, drawingView] {
            NSLayoutConstraint.activate([
                subview.topAnchor.constraint(equalTo: view.topAnchor), subview.bottomAnchor.constraint(equalTo: view.bottomAnchor),
                subview.leadingAnchor.constraint(equalTo: view.leadingAnchor), subview.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            ])
        }
        NSLayoutConstraint.activate([
            regionButton.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 12),
            regionButton.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 12),
        ])
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        fitRegion()
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        trackChanges { [weak self] in
            guard let self else { return }
            _ = (model.revision, model.requestedCoordinate)
            showRegion(model.query.region)
            fitRegion()
            refresh()
        }
    }

    /// Shows the area of the last time. All of the photos are shown when the map is opened for the first time.
    private func fitRegion() {
        guard view.window != nil else { return }
        if let coordinate = model.requestedCoordinate {
            isRegionFitted = true
            model.requestedCoordinate = nil
            mapView.setRegion(MKCoordinateRegion(around: coordinate), animated: false)
            return
        }
        guard !isRegionFitted else { return }
        if let rect = model.mapRect {
            isRegionFitted = true
            mapView.setVisibleMapRect(rect, animated: false)
            return
        }
        guard let region = try? model.library.catalog.boundingRegion(model.query) else { return }
        isRegionFitted = true
        let span = MKCoordinateSpan(
            latitudeDelta: min(150, max(0.02, (region.north - region.south) * 1.3)), longitudeDelta: min(350, max(0.02, (region.east - region.west) * 1.3)))
        let center = CLLocationCoordinate2D(latitude: (region.north + region.south) / 2, longitude: (region.east + region.west) / 2)
        mapView.setRegion(MKCoordinateRegion(center: center, span: span), animated: false)
    }

    // MARK: Photos

    private func refresh() {
        refreshTask?.cancel()
        guard mapView.bounds.width > 0 else { return }
        let region = Region(mapView.region)
        let cellSize = mapView.region.span.longitudeDelta / (mapView.bounds.width / Self.cellSize)
        let (catalog, query) = (model.library.catalog, model.query)
        refreshTask = Task {
            let cells = await Task.detached(priority: .userInitiated) {
                (try? catalog.mapCells(query, region: region, cellSize: cellSize)) ?? []
            }.value
            guard !Task.isCancelled else { return }
            show(Set(cells), cellSize: cellSize)
        }
    }

    private func show(_ newCells: Set<MapCell>, cellSize: Double) {
        cells = newCells
        let isClosest = isClosest
        let markers = newCells.filter { $0.count < Self.heatThreshold || isClosest || $0.isSinglePosition }
        let current = mapView.annotations.compactMap { $0 as? PhotoAnnotation }
        mapView.removeAnnotations(current.filter { !markers.contains($0.cell) })
        mapView.addAnnotations(markers.subtracting(current.map(\.cell)).map(PhotoAnnotation.init))

        mapView.removeOverlays(dataOverlays)
        dataOverlays = []
        let dense = newCells.subtracting(markers)
        if !dense.isEmpty {
            dataOverlays.append(HeatOverlay(cells: Array(dense), radius: cellSize))
        }
        for cell in markers {
            guard let direction = cell.direction else { continue }
            dataOverlays.append(DirectionOverlay.make(latitude: cell.latitude, longitude: cell.longitude, direction: direction, radius: cellSize * 1.2))
        }
        mapView.addOverlays(dataOverlays, level: .aboveRoads)
    }

    private func select(_ cells: [MapCell]) {
        selectionTask?.cancel()
        let (catalog, query) = (model.library.catalog, model.query)
        selectionTask = Task {
            let ids = await Task.detached(priority: .userInitiated) {
                cells.reduce(into: Set<Int64>()) { ids, cell in
                    var query = query
                    query.region = cell.region
                    ids.formUnion((try? catalog.search(query)) ?? [])
                }
            }.value
            guard !Task.isCancelled else { return }
            model.selection = ids
        }
    }

    /// Whether the map can't be zoomed in anymore, so that the photos in the same cell are never separated.
    private var isClosest: Bool {
        mapView.regionThatFits(closerRegion(center: mapView.region.center)).span.longitudeDelta > mapView.region.span.longitudeDelta * 0.9
    }

    private func closerRegion(center: CLLocationCoordinate2D) -> MKCoordinateRegion {
        let span = mapView.region.span
        return MKCoordinateRegion(center: center, span: MKCoordinateSpan(latitudeDelta: span.latitudeDelta / 4, longitudeDelta: span.longitudeDelta / 4))
    }

    // MARK: Region

    @objc private func toggleDrawing() {
        if regionButton.state == .on {
            model.query.region = nil
        }
        drawingView.isHidden = regionButton.state == .off
    }

    private func finishDrawing(_ rect: NSRect) {
        regionButton.state = .off
        drawingView.isHidden = true
        guard rect.width > 4, rect.height > 4 else { return }
        let corners = [NSPoint(x: rect.minX, y: rect.minY), NSPoint(x: rect.maxX, y: rect.maxY)].map {
            mapView.convert(drawingView.convert($0, to: mapView), toCoordinateFrom: mapView)
        }
        var query = model.query
        query.region = Region(
            south: min(corners[0].latitude, corners[1].latitude), north: max(corners[0].latitude, corners[1].latitude), west: corners[0].longitude,
            east: corners[1].longitude)
        // All photos in the region have the position.
        if query.location != .accurate, query.location != .inaccurate {
            query.location = .any
        }
        model.query = query
        model.mode = .grid
    }

    private func showRegion(_ region: Region?) {
        if let regionOverlay {
            mapView.removeOverlay(regionOverlay)
        }
        regionOverlay = region.map { region in
            let coordinates = [
                CLLocationCoordinate2D(latitude: region.south, longitude: region.west), CLLocationCoordinate2D(latitude: region.south, longitude: region.east),
                CLLocationCoordinate2D(latitude: region.north, longitude: region.east), CLLocationCoordinate2D(latitude: region.north, longitude: region.west),
            ]
            return MKPolygon(coordinates: coordinates, count: coordinates.count)
        }
        if let regionOverlay {
            mapView.addOverlay(regionOverlay, level: .aboveLabels)
        }
    }

    // MARK: MKMapViewDelegate

    func mapView(_ mapView: MKMapView, regionDidChangeAnimated animated: Bool) {
        if isRegionFitted {
            model.mapRect = mapView.visibleMapRect
        }
        refresh()
    }

    func mapView(_ mapView: MKMapView, viewFor annotation: any MKAnnotation) -> MKAnnotationView? {
        let count: Int
        let identifier: String
        switch annotation {
        case let photo as PhotoAnnotation:
            count = photo.cell.count
            identifier = MKMapViewDefaultAnnotationViewReuseIdentifier
        case let cluster as MKClusterAnnotation:
            count = cluster.memberAnnotations.reduce(0) { $0 + (($1 as? PhotoAnnotation)?.cell.count ?? 0) }
            identifier = MKMapViewDefaultClusterAnnotationViewReuseIdentifier
        default:
            return nil
        }
        let view = mapView.dequeueReusableAnnotationView(withIdentifier: identifier, for: annotation) as! MKMarkerAnnotationView
        view.clusteringIdentifier = annotation is MKClusterAnnotation ? nil : "photos"
        view.glyphText = count == 1 ? nil : "\(count)"
        view.glyphImage = count == 1 ? NSImage(systemSymbolName: "camera", accessibilityDescription: nil) : nil
        view.markerTintColor = .controlAccentColor
        view.titleVisibility = .hidden
        view.subtitleVisibility = .hidden
        return view
    }

    func mapView(_ mapView: MKMapView, didSelect view: MKAnnotationView) {
        guard let annotation = view.annotation else { return }
        let cells = ((annotation as? MKClusterAnnotation)?.memberAnnotations ?? [annotation]).compactMap { ($0 as? PhotoAnnotation)?.cell }
        if isClosest || cells.count == 1 && cells[0].isSinglePosition {
            select(cells)
            return
        }
        mapView.deselectAnnotation(annotation, animated: false)
        mapView.setRegion(closerRegion(center: annotation.coordinate), animated: true)
    }

    func mapView(_ mapView: MKMapView, rendererFor overlay: any MKOverlay) -> MKOverlayRenderer {
        if let heat = overlay as? HeatOverlay {
            return HeatRenderer(overlay: heat)
        }
        guard let polygon = overlay as? MKPolygon else { return MKOverlayRenderer(overlay: overlay) }
        let renderer = MKPolygonRenderer(polygon: polygon)
        renderer.fillColor = .controlAccentColor.withAlphaComponent(polygon === regionOverlay ? 0.1 : 0.35)
        renderer.strokeColor = .controlAccentColor
        renderer.lineWidth = polygon === regionOverlay ? 2 : 1
        return renderer
    }
}

private final class PhotoAnnotation: NSObject, MKAnnotation {
    let cell: MapCell

    init(cell: MapCell) {
        self.cell = cell
    }

    var coordinate: CLLocationCoordinate2D {
        CLLocationCoordinate2D(latitude: cell.latitude, longitude: cell.longitude)
    }

    var title: String? { "\(cell.count)枚" }
}

/// The sector which shows the direction of the camera.
enum DirectionOverlay {
    private static let angle = 40.0

    static func make(latitude: Double, longitude: Double, direction: Double, radius: Double) -> MKPolygon {
        let center = MKMapPoint(CLLocationCoordinate2D(latitude: latitude, longitude: longitude))
        let length = radius / 360 * MKMapSize.world.width
        let arc = stride(from: -angle / 2, through: angle / 2, by: 5).map { offset -> MKMapPoint in
            let radians = (direction + offset) * .pi / 180
            return MKMapPoint(x: center.x + sin(radians) * length, y: center.y - cos(radians) * length)
        }
        let points = [center] + arc
        return MKPolygon(points: points, count: points.count)
    }
}

private final class HeatOverlay: NSObject, MKOverlay {
    let points: [(point: MKMapPoint, weight: Double)]
    /// Radius of the gradient in the map points.
    let radius: Double

    let coordinate = CLLocationCoordinate2D(latitude: 0, longitude: 0)
    let boundingMapRect: MKMapRect

    init(cells: [MapCell], radius: Double) {
        let maximum = Double(cells.map(\.count).max() ?? 1)
        points = cells.map { cell in
            let point = MKMapPoint(CLLocationCoordinate2D(latitude: cell.latitude, longitude: cell.longitude))
            return (point, 0.35 + 0.5 * log(Double(cell.count)) / log(max(2, maximum)))
        }
        let length = radius / 360 * MKMapSize.world.width
        self.radius = length
        boundingMapRect = points.reduce(MKMapRect.null) { rect, item in
            rect.union(MKMapRect(x: item.point.x - length, y: item.point.y - length, width: length * 2, height: length * 2))
        }
    }
}

private final class HeatRenderer: MKOverlayRenderer {
    override func draw(_ mapRect: MKMapRect, zoomScale: MKZoomScale, in context: CGContext) {
        guard let overlay = overlay as? HeatOverlay else { return }
        let visible = mapRect.insetBy(dx: -overlay.radius, dy: -overlay.radius)
        for (point, weight) in overlay.points where visible.contains(point) {
            let colors = [CGColor(srgbRed: 1, green: 0.25, blue: 0, alpha: weight), CGColor(srgbRed: 1, green: 0.6, blue: 0, alpha: 0)] as CFArray
            guard let gradient = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB), colors: colors, locations: [0, 1]) else { continue }
            let center = self.point(for: point)
            let radius = rect(for: MKMapRect(x: point.x, y: point.y, width: overlay.radius, height: overlay.radius)).width
            context.drawRadialGradient(gradient, startCenter: center, startRadius: 0, endCenter: center, endRadius: radius, options: [])
        }
    }
}

/// Receives the drag to draw the region over the map.
private final class RegionDrawingView: NSView {
    var onFinish: ((NSRect) -> Void)?

    private var start: NSPoint?
    private var rect = NSRect.zero

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .crosshair)
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        start = convert(event.locationInWindow, from: nil)
        rect = .zero
    }

    override func mouseDragged(with event: NSEvent) {
        guard let start else { return }
        let point = convert(event.locationInWindow, from: nil)
        rect = NSRect(x: min(start.x, point.x), y: min(start.y, point.y), width: abs(start.x - point.x), height: abs(start.y - point.y))
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        start = nil
        onFinish?(rect)
        rect = .zero
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard !rect.isEmpty else { return }
        NSColor.controlAccentColor.withAlphaComponent(0.15).setFill()
        rect.fill()
        NSColor.controlAccentColor.setStroke()
        NSBezierPath(rect: rect).stroke()
    }
}

extension MKCoordinateRegion {
    /// The area around the position where the photo was taken.
    init(around coordinate: Coordinate) {
        let center = CLLocationCoordinate2D(latitude: coordinate.latitude, longitude: coordinate.longitude)
        self.init(center: center, latitudinalMeters: 3000, longitudinalMeters: 3000)
    }
}

extension Region {
    init(_ region: MKCoordinateRegion) {
        let latitude = region.span.latitudeDelta / 2
        let longitude = region.span.longitudeDelta / 2
        guard longitude < 180 else {
            self.init(south: -90, north: 90, west: -180, east: 180)
            return
        }
        func normalize(_ value: Double) -> Double {
            value > 180 ? value - 360 : value < -180 ? value + 360 : value
        }
        self.init(
            south: max(-90, region.center.latitude - latitude), north: min(90, region.center.latitude + latitude),
            west: normalize(region.center.longitude - longitude), east: normalize(region.center.longitude + longitude))
    }
}

extension MapCell {
    fileprivate var isSinglePosition: Bool { region.south == region.north && region.west == region.east }
}
