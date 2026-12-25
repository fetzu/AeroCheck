import MapKit
import MapLibre
import UIKit

// MARK: - The map's markers on MapLibre (6.8.0)

/// `AeroMapView`'s markers drawn by MapLibre (the plan's PR 7): the aircraft, aerodromes, navaids, reporting points,
/// obstacles, the route's waypoints, the route builder's pins, and the procedures' labels (a circuit's altitude, a sector's letter, a
/// route's name, the approach view's runway numbers), each with what a tap on it does: the aerodrome's card, a callout
/// with its "+" for the route being planned, a procedure's callout, a waypoint's time over.
///
/// As with the lines (`PilotMapShapes`), nothing here decides a look. A marker is the annotation the MapKit view would
/// add (`AirportAnnotation`, `VFRProcedureAnnotation`…), wrapped for MapLibre, drawn with the image the MapKit view
/// draws (`AeroMarkerImages`, `VFRMapLayer.labelImage`), and its callout holds the same content (`AerodromeCardView`,
/// `VFRProcedureCallout.detailView`, the reporting point's detail). The markers are views, as MapKit's are, so a pill
/// turns along its downwind and a callout's buttons answer as before.
@MainActor
final class PilotMapMarkers {
    /// The route being planned: its "+" and its pins' selection (`PlannedRouteLayer`).
    private(set) lazy var plannedRoute = PlannedRouteLayer()
    private var markers: [String: PilotMarker] = [:]
    private var signature: Int?
    private var palette: VFRMapPalette = .day
    /// The map's heading the pills were turned for, and the zoom they were stacked at.
    private var pillsFor: (heading: Double, zoom: Double)?
    /// The aircraft: one marker, moved in place, above every other as on MapKit.
    private let aircraft = PilotAircraftMarker()
    private var aircraftShown = false
    /// While the map follows the aircraft, its marker rides the camera's centre at every frame of the glide between
    /// two fixes (`PilotMapView.Coordinator.follow`), instead of jumping to each fix ahead of the map (6.10.0, the
    /// author's device check f-1: "the plane icon moving a step, and THEN the map refresh underneath it").
    private(set) var ridesCentre = false
    /// Where the drive puts the marker while it eases onto the aircraft's place (the pilot asked to follow again);
    /// nil once it is there: the camera's centre.
    private var drivenPlace: CLLocationCoordinate2D?
    /// The drive turns the icon too, to the aircraft's course where it is drawn.
    private var drivenCourse = false
    /// The track vector: a view on the aircraft's place, under the markers (`syncVector`).
    private let vector = PilotTrackVectorView()
    /// Its lines as the map last gave them, kept through a transient empty (a GPS gap, under 5 kt).
    private var vectorLines: [MKPolyline] = []
    /// MapLibre's own view of the markers' views: the vector goes right under it.
    private weak var markersContainer: UIView?
    /// The airspace's tags on the map, and when they were last placed.
    private var tags: [String: PilotMarker] = [:]
    private var tagsPlaced = Date.distantPast
    private var tagsZoom = 0.0
    /// What the tags were last placed for (`tagKey`): nothing to build while it holds and the interval runs.
    private var tagsKey: Int?
    private var tagKeepOut: [CGRect] = []
    private var tagRings: [AirspaceTagContent: [CLLocationCoordinate2D]] = [:]
    private var tagBeside: [AirspaceTagContent: NotamMapContent.Item] = [:]
    /// Once in this long at most, or when the tags themselves change: a tag stays where it is between.
    private static let tagInterval: TimeInterval = 2

    nonisolated init() {}

    // MARK: Sync

    /// The markers `map` shows, added and removed by key: nothing while they are the ones on the map.
    func sync(_ map: AeroMapView, on mapView: MLNMapView) {
        plannedRoute.route = map.shownPlannedRoute
        syncAircraft(map, on: mapView)
        syncVector(map, on: mapView)
        syncTags(map, on: mapView)
        let content = map.shownProcedures
        let plan = map.features.contains(.waypointPins) ? map.shownPlan : nil
        let planned = map.shownPlannedRoute
        let revision = ReportingPointAnnotation.labelRevision
        let wanted = Self.wanted(map: map, content: content, plan: plan, planned: planned, revision: revision)
        let signature = PilotMapShapes.hash(wanted.map(\.key).sorted(), content.palette.rawValue)
        guard signature != self.signature else { return }
        self.signature = signature
        let paletteChanged = palette != content.palette
        palette = content.palette

        let keys = Set(wanted.map(\.key))
        let stale = markers.filter { !keys.contains($0.key) || (paletteChanged && $0.value.isProcedure) }
        if !stale.isEmpty {
            mapView.removeAnnotations(Array(stale.values))
            for key in stale.keys { markers[key] = nil }
        }
        let added = wanted.filter { markers[$0.key] == nil }.map { PilotMarker(base: $0.make(), key: $0.key) }
        for marker in added { markers[marker.key] = marker }
        if !added.isEmpty { mapView.addAnnotations(added) }
        pillsFor = nil
        layout(on: mapView, atRest: true)
    }

    /// The tags the map should show, placed where they fit. Kept where they are while that holds (`AirspaceTagPlacer`).
    private func syncTags(_ map: AeroMapView, on mapView: MLNMapView) {
        let wanted = map.shownAirspaceTags
        // The NOTAM areas' after the airspace's: what the pilot is flying through keeps its place. A circle too small on
        // the screen to take a tag stays a circle, and a tap still reads it.
        let picked = Self.notamTagItems(map.shownNotams, on: mapView)
        // Changed or not, from ids alone: the rings and the tags' contents were built at every pass, before this guard,
        // a tenth of the map's main thread on the author's iPad with the NOTAM layer on (device pass, 9 Nov 2026).
        let key = Self.tagKey(wanted, picked)
        // A new zoom moves a small circle's tag beside it: at once, or it stays where the last zoom left it.
        let rezoomed = !picked.isEmpty && abs(mapView.zoomLevel - tagsZoom) > 0.2
        guard key != tagsKey || rezoomed || Date().timeIntervalSince(tagsPlaced) >= Self.tagInterval else { return }
        tagsKey = key
        tagsPlaced = Date()
        tagsZoom = mapView.zoomLevel
        let notams = Self.notamTags(picked)
        let contents = wanted.map(AirspaceTagContent.init) + notams.map(\.content)
        tagKeepOut = map.airspaceTagKeepOut
        tagRings = Dictionary(zip(contents, wanted.map(\.airspace.polygonCoordinates) + notams.map(\.ring)),
                              uniquingKeysWith: { first, _ in first })
        tagBeside = Dictionary(notams.compactMap { tag in tag.beside.map { (tag.content, $0) } }, uniquingKeysWith: { first, _ in first })
        placeTags(contents, map: map, on: mapView)
    }

    private func placeTags(_ contents: [AirspaceTagContent], map: AeroMapView, on mapView: MLNMapView) {
        let toScreen = { (c: CLLocationCoordinate2D) in mapView.convert(c, toPointTo: mapView) }
        let k = CockpitType.label(for: .current) / 20
        let requests = contents.compactMap { content -> AirspaceTagPlacer.Request? in
            guard let ring = tagRings[content] else { return nil }
            let size = AirspaceTagImage.size(content, scale: k)
            return AirspaceTagPlacer.Request(id: content.id, ring: ring.map(toScreen), size: size,
                                             previous: tags[content.id].map { toScreen($0.coordinate) },
                                             around: tagBeside[content].map { Self.sides(of: $0, size: size, on: mapView) })
        }
        var keepOut = tagKeepOut
        let square = { (point: CGPoint, side: CGFloat) in
            CGRect(x: point.x - side / 2, y: point.y - side / 2, width: side, height: side)
        }
        if let aircraft = map.shownAircraft { keepOut.append(square(toScreen(aircraft.coordinate), 92)) }
        if let plan = map.shownPlan, let first = plan.waypoints.first, let last = plan.waypoints.last {
            keepOut.append(square(toScreen(first.coordinate), 80))
            keepOut.append(square(toScreen(last.coordinate), 80))
        }
        let placed = AirspaceTagPlacer.place(requests, in: mapView.bounds, keepOut: keepOut)
        for (id, marker) in tags {
            let same = (marker.base as? AirspaceTagAnnotation).map { old in contents.contains(old.content) } ?? false
            guard let point = placed[id], same,
                  hypot(toScreen(marker.coordinate).x - point.x, toScreen(marker.coordinate).y - point.y) < 1 else {
                mapView.removeAnnotation(marker)
                tags[id] = nil
                continue
            }
        }
        for content in contents where tags[content.id] == nil {
            guard let point = placed[content.id] else { continue }
            let coordinate = mapView.convert(point, toCoordinateFrom: mapView)
            let marker = PilotMarker(base: AirspaceTagAnnotation(content: content, coordinate: coordinate),
                                     key: "tag|\(content.id)")
            tags[content.id] = marker
            mapView.addAnnotation(marker)
        }
    }

    /// A circle's radius on the screen from which it takes a tag, and from which the tag fits inside without hiding it.
    private static let notamTagRadius: CGFloat = 14
    private static let notamTagInsideRadius: CGFloat = 90
    /// The tags a NOTAM area may take at a time: the nearest to the map's middle come first.
    private static let maxNotamTags = 8

    /// What takes a tag, and its circle: inside when the tag fits, else `placeTags` puts it beside, so a small circle stays
    /// seen.
    /// The circles that take a tag, and whether it fits inside: cheap, at every pass.
    static func notamTagItems(_ items: [NotamMapContent.Item], on mapView: MLNMapView) -> [(item: NotamMapContent.Item, inside: Bool)] {
        notamTagItems(items, metersPerPoint: mapView.metersPerPoint(atLatitude: mapView.centerCoordinate.latitude))
    }

    static func notamTagItems(_ items: [NotamMapContent.Item], metersPerPoint: Double) -> [(item: NotamMapContent.Item, inside: Bool)] {
        guard metersPerPoint > 0 else { return [] }
        let picked = items.compactMap { item -> (item: NotamMapContent.Item, inside: Bool)? in
            guard case .area(let radius) = item.shape else { return nil }
            let onScreen = CGFloat(radius * 1852 / metersPerPoint)
            guard onScreen >= notamTagRadius else { return nil }
            return (item, onScreen >= notamTagInsideRadius)
        }
        return Array(picked.prefix(maxNotamTags))
    }

    /// Their tags and rings, built when the tags are placed.
    private static func notamTags(_ picked: [(item: NotamMapContent.Item, inside: Bool)])
        -> [(content: AirspaceTagContent, ring: [CLLocationCoordinate2D], beside: NotamMapContent.Item?)] {
        picked.compactMap { pick in
            guard case .area(let radius) = pick.item.shape else { return nil }
            return (AirspaceTagContent(notam: pick.item.notam),
                    NotamMapContent.ring(centre: pick.item.coordinate, radiusNm: radius, points: 24), pick.inside ? nil : pick.item)
        }
    }

    /// What decides a tag's content and place: an airspace by its id and its shape (its texts come from the airspace),
    /// a NOTAM circle by its NOTAM and whether its tag fits inside.
    static func tagKey(_ wanted: [AirspaceRelevantTag], _ picked: [(item: NotamMapContent.Item, inside: Bool)]) -> Int {
        var hasher = Hasher()
        for tag in wanted {
            hasher.combine(tag.airspace.id)
            switch tag.kind {
            case .atLevel: hasher.combine(0)
            case .floor: hasher.combine(1)
            case .ceiling: hasher.combine(2)
            }
        }
        hasher.combine(-1)
        for pick in picked {
            hasher.combine(pick.item.id)
            hasher.combine(pick.inside)
        }
        return hasher.finalize()
    }

    /// The four sides of a circle where a tag of `size` touches it, north first.
    private static func sides(of item: NotamMapContent.Item, size: CGSize, on mapView: MLNMapView) -> [CGPoint] {
        guard case .area(let radius) = item.shape else { return [] }
        let centre = mapView.convert(item.coordinate, toPointTo: mapView)
        let reach = CGFloat(radius * 1852 / mapView.metersPerPoint(atLatitude: item.latitude)) + 6
        let (x, y) = (reach + size.width / 2, reach + size.height / 2)
        return [CGPoint(x: centre.x, y: centre.y - y), CGPoint(x: centre.x + x, y: centre.y),
                CGPoint(x: centre.x, y: centre.y + y), CGPoint(x: centre.x - x, y: centre.y)]
    }

    /// The aircraft on its cached course (it survives GPS gaps), moved rather than replaced so it doesn't blink.
    private func syncAircraft(_ map: AeroMapView, on mapView: MLNMapView) {
        guard let location = map.shownAircraft else {
            if aircraftShown { mapView.removeAnnotation(aircraft); aircraftShown = false }
            return
        }
        if !map.isFollowingAircraft {
            ridesCentre = false
            drivenPlace = nil
        }
        // Riding the centre, the drive turns it as it moves it.
        if !(ridesCentre && drivenCourse) {
            drivenCourse = false
            aircraft.heading = map.cachedHeading ?? (location.course >= 0 ? location.course : 0)
        }
        // Riding the centre, the glide brings it to the fix with the map.
        if !ridesCentre { place(at: location.coordinate) }
        if !aircraftShown { mapView.addAnnotation(aircraft); aircraftShown = true }
        if aircraft.isOld != map.aircraftIsOld {
            aircraft.isOld = map.aircraftIsOld
            (mapView.view(for: aircraft) as? PilotMarkerView)?.show(aircraft.image, shadow: !aircraft.isOld)
        }
        turnAircraft(on: mapView)
    }

    // MARK: The track vector

    /// The track vector (the line ahead of the aircraft, its dark edge, its marks at 1, 2 and 5 minutes) is a view on
    /// the aircraft's place, not lines sent to MapLibre. As lines it was sent again at each fix, its speed and track
    /// estimated anew, and MapLibre drew two frames each time for a map that hadn't moved: a third of the frames
    /// drawn zoomed out in cruise (the review of 11 Nov, finding 10). As a view it costs the map nothing, starts on
    /// the icon wherever the follow draws it, and its marks stay the same distance ahead.
    /// Kept through a transient empty (a GPS gap, under 5 kt), gone when off or with no aircraft.
    private func syncVector(_ map: AeroMapView, on mapView: MLNMapView) {
        guard map.shownTrackVector, aircraftShown else {
            vectorLines = []
            vector.removeFromSuperview()
            return
        }
        let lines = map.trackVectorOverlays
        if !lines.isEmpty {
            vectorLines = lines
            vector.paint(casing: Self.vectorPaint(lines, casing: true, layerType: map.layerType),
                         core: Self.vectorPaint(lines, casing: false, layerType: map.layerType), traits: mapView.traitCollection)
        }
        layoutVector(on: mapView)
    }

    /// The vector's paint, as the map's line renderer has it (`AeroMapView.lineRenderer`): nothing here decides a look.
    static func vectorPaint(_ lines: [MKPolyline], casing: Bool, layerType: MapLayerType) -> PilotMapShapes.Paint? {
        lines.first { ($0 is TrackVectorCasingPolyline) == casing }
            .flatMap { PilotMapShapes.Paint(AeroMapView.lineRenderer(for: $0, layerType: layerType)) }
    }

    /// The vector on the aircraft as drawn, its lines as far as they show on the map: at every move of the map, of
    /// the aircraft or of the vector itself.
    func layoutVector(on mapView: MLNMapView) {
        guard aircraftShown, let first = vectorLines.first, first.pointCount > 0 else {
            vector.removeFromSuperview()
            return
        }
        // Under every marker, the aircraft's first, and over the map, as the lines it replaces were: MapLibre keeps
        // the markers' views in one view inside its drawing view, and the vector goes right under that one. (Put on
        // the map view itself it was drawn over the aircraft: the author, 11 Nov.)
        if markersContainer?.superview == nil {
            // The aircraft's own view when it has one, else any marker's (the aircraft off the map).
            markersContainer = mapView.view(for: aircraft)?.superview
                ?? markers.values.lazy.compactMap { mapView.view(for: $0)?.superview }.first
        }
        guard let container = markersContainer, let host = container.superview else {
            vector.removeFromSuperview()
            return
        }
        let under = host.subviews.firstIndex(of: container).map { $0 - 1 }
        if vector.superview !== host || host.subviews.firstIndex(of: vector) != under {
            host.insertSubview(vector, belowSubview: container)
        }
        let at = mapView.convert(aircraft.coordinate, toPointTo: mapView)
        // The lines are built from the latest fix; drawn from the aircraft's place, each point as far from it as it
        // is from that fix on the map.
        let origin = mapView.convert(first.points()[0].coordinate, toPointTo: mapView)
        let lines = vectorLines.map { line -> (casing: Bool, points: [CGPoint]) in
            let points = (0..<line.pointCount).map { i -> CGPoint in
                let p = mapView.convert(line.points()[i].coordinate, toPointTo: mapView)
                return CGPoint(x: p.x - origin.x, y: p.y - origin.y)
            }
            return (line is TrackVectorCasingPolyline, points)
        }
        // Only what shows: five minutes of flight are thousands of points long when zoomed in.
        let shown = mapView.bounds.insetBy(dx: -PilotTrackVectorView.margin, dy: -PilotTrackVectorView.margin)
            .offsetBy(dx: -at.x, dy: -at.y)
        vector.show(casing: Self.vectorPath(lines.filter(\.casing).map(\.points), within: shown),
                    core: Self.vectorPath(lines.filter { !$0.casing }.map(\.points), within: shown),
                    at: mapView.convert(at, to: host))
    }

    /// The lines' path, each stretch cut to `rect`.
    static func vectorPath(_ lines: [[CGPoint]], within rect: CGRect) -> CGPath {
        let path = CGMutablePath()
        for line in lines {
            for (a, b) in zip(line, line.dropFirst()) {
                guard let (from, to) = clipped(a, b, to: rect) else { continue }
                path.move(to: from)
                path.addLine(to: to)
            }
        }
        return path
    }

    /// The part of the stretch from `a` to `b` inside `rect`; nil when none of it is.
    static func clipped(_ a: CGPoint, _ b: CGPoint, to rect: CGRect) -> (CGPoint, CGPoint)? {
        let (dx, dy) = (b.x - a.x, b.y - a.y)
        var (enter, leave) = (CGFloat(0), CGFloat(1))
        for (p, q) in [(-dx, a.x - rect.minX), (dx, rect.maxX - a.x), (-dy, a.y - rect.minY), (dy, rect.maxY - a.y)] {
            if p == 0 {
                if q < 0 { return nil }
            } else if p < 0 {
                enter = max(enter, q / p)
            } else {
                leave = min(leave, q / p)
            }
        }
        guard enter <= leave else { return nil }
        return (CGPoint(x: a.x + dx * enter, y: a.y + dy * enter), CGPoint(x: a.x + dx * leave, y: a.y + dy * leave))
    }

    /// Exactly there, and nothing when it is: a marker moved, even onto its own place, has the map draw a frame.
    private func put(at coordinate: CLLocationCoordinate2D) {
        if aircraft.coordinate.latitude != coordinate.latitude || aircraft.coordinate.longitude != coordinate.longitude {
            aircraft.coordinate = coordinate
        }
    }

    private func place(at coordinate: CLLocationCoordinate2D) {
        let moved = abs(aircraft.coordinate.latitude - coordinate.latitude) > 0.00001
            || abs(aircraft.coordinate.longitude - coordinate.longitude) > 0.00001
        if moved { aircraft.coordinate = coordinate }
    }

    /// The marker is the drive's from now on: at `place` while it eases onto the aircraft's place, then (nil) on the
    /// camera's centre, where the follow keeps the aircraft.
    func ride(at place: CLLocationCoordinate2D?, course: Double? = nil, on mapView: MLNMapView) {
        ridesCentre = true
        drivenPlace = place
        if let course {
            drivenCourse = true
            aircraft.heading = course
        }
        if aircraftShown { put(at: place ?? mapView.centerCoordinate) }
    }

    /// Where the marker is now: nil when it isn't on the map.
    var aircraftCoordinate: CLLocationCoordinate2D? { aircraftShown ? aircraft.coordinate : nil }

    /// Back on its own fix: a finger, the legs panel, a fit or a long jump took the camera.
    func leaveCentre(at fix: CLLocationCoordinate2D?) {
        guard ridesCentre else { return }
        ridesCentre = false
        drivenPlace = nil
        drivenCourse = false
        if let fix { place(at: fix) }
    }

    /// How far the marker is from the map's centre, in points: nil when it isn't on the map.
    func aircraftOffset(on mapView: MLNMapView) -> CGFloat? {
        guard aircraftShown else { return nil }
        let point = mapView.convert(aircraft.coordinate, toPointTo: mapView)
        let centre = CGPoint(x: mapView.bounds.midX, y: mapView.bounds.midY)
        return hypot(point.x - centre.x, point.y - centre.y)
    }

    /// The ownship turned to its heading on screen: its view stays upright with the map, so a track-up map's turn
    /// comes off. The symbol points east.
    func turnAircraft(on mapView: MLNMapView) {
        guard aircraftShown, let view = mapView.view(for: aircraft) else { return }
        view.transform = CGAffineTransform(rotationAngle: CGFloat((aircraft.heading - mapView.direction - 90) * .pi / 180))
    }

    /// One marker the map should show: its key, and how to make it (only when it is new).
    struct Wanted {
        let key: String
        let make: () -> MKAnnotation
    }

    static func wanted(map: AeroMapView, content: VFRMapContent, plan: FlightPlan?, planned: PlannedRoute,
                       revision: Int) -> [Wanted] {
        var out: [Wanted] = []
        for airport in map.shownAirports {
            let lines = map.airportFrequencyLines[airport.ident]
            out.append(Wanted(key: "apt|\(airport.id)") { AirportAnnotation(airport: airport, frequencyLines: lines) })
        }
        for navaid in map.shownNavaids {
            out.append(Wanted(key: "nav|\(navaid.id)") { NavaidAnnotation(navaid: navaid) })
        }
        for obstacle in map.shownObstacles {
            out.append(Wanted(key: "obs|\(obstacle.id)") { ObstacleAnnotation(obstacle: obstacle) })
        }
        for item in map.shownNotams where item.shape == .obstacle {
            out.append(Wanted(key: "notam|\(item.id)") { NotamMarkerAnnotation(item: item) })
        }
        // A label's revision in the key: a point renamed is a new marker. (6.0.1)
        for point in map.shownReportingPoints {
            out.append(Wanted(key: "rp|\(point.id)|\(revision)") { ReportingPointAnnotation(point: point) })
        }
        if let plan, plan.waypoints.count >= 2 {
            let current = plan.currentWaypointIndex
            for (index, waypoint) in plan.waypoints.enumerated() {
                let name = waypoint.name.isEmpty ? "WPT\(index + 1)" : waypoint.name
                let state = index == current ? "c" : index < current ? "d" : "f"
                out.append(Wanted(key: "wpt|\(index)|\(state)|\(waypoint.latitude),\(waypoint.longitude)|\(name)") {
                    FlightPlanWaypointAnnotation(coordinate: waypoint.coordinate, name: name, index: index, currentIndex: current)
                })
            }
        }
        for (index, waypoint) in planned.waypoints.enumerated() {
            let conflict = planned.conflictLegs.contains(index)
            out.append(Wanted(key: "pin|\(index)|\(waypoint.latitude),\(waypoint.longitude)|\(conflict)|\(waypoint.name)") {
                let pin = RouteWaypointAnnotation(coordinate: waypoint.coordinate, index: index, name: waypoint.name)
                pin.hasConflict = conflict
                return pin
            })
        }
        if content.showsLabels {
            for item in content.items {
                out.append(Wanted(key: "vfr|\(item.labelKey)") { VFRProcedureAnnotation(item: item) })
            }
        }
        for annotation in content.approach.flatMap(VFRApproachAnnotation.annotations(for:)) {
            out.append(Wanted(key: "app|\(annotation.labelKey)") { annotation })
        }
        return out
    }

    // MARK: Views

    /// The aircraft's view: the ownship, with its shadow, above the other markers.
    func view(for aircraft: PilotAircraftMarker, on mapView: MLNMapView) -> MLNAnnotationView {
        let view = PilotMarkerView(reuseIdentifier: nil)
        view.annotation = aircraft
        view.show(aircraft.image, shadow: !aircraft.isOld)
        view.layer.shadowRadius = 3
        view.layer.zPosition = 1000
        view.isEnabled = false
        view.accessibilityLabel = nil
        view.isAccessibilityElement = false
        view.transform = CGAffineTransform(rotationAngle: CGFloat((aircraft.heading - mapView.direction - 90) * .pi / 180))
        return view
    }

    func view(for marker: PilotMarker, on mapView: MLNMapView, inFlight: Bool) -> MLNAnnotationView {
        let view = (mapView.dequeueReusableAnnotationView(withIdentifier: PilotMarkerView.reuseIdentifier) as? PilotMarkerView)
            ?? PilotMarkerView(reuseIdentifier: PilotMarkerView.reuseIdentifier)
        view.annotation = marker
        view.accessibilityLabel = Self.accessibilityLabel(for: marker.base)
        view.layer.zPosition = 0   // a reused view may have been a route pin's (raised below)
        view.isHidden = false      // or the moved waypoint's (`hideWaypointMarker`)
        view.isUserInteractionEnabled = (marker.base as? AirspaceTagAnnotation).map { $0.content.notamId != nil } ?? true
        switch marker.base {
        case let tag as AirspaceTagAnnotation:
            view.show(AirspaceTagImage.image(tag.content, scale: CockpitType.label(for: .current) / 20))
            view.layer.zPosition = 400
        case let airport as AirportAnnotation:
            view.show(AeroMarkerImages.airport(airport.airport))
        case is NavaidAnnotation:
            view.show(AeroMarkerImages.navaid)
        case is ObstacleAnnotation:
            view.show(AeroMarkerImages.obstacle)
        case is NotamMarkerAnnotation:
            view.show(NotamMapStyle.obstacleImage)
        case let point as ReportingPointAnnotation:
            view.show(AeroMarkerImages.reportingPoint(compulsory: point.point.compulsory))
        case let waypoint as FlightPlanWaypointAnnotation:
            view.show(AeroMarkerImages.waypoint(waypoint), shadow: true)
            view.onLongPress = { [weak self] in self?.onWaypointLongPress?(waypoint.waypointIndex) }
        case let pin as RouteWaypointAnnotation:
            // The disc centred on the waypoint, above the aerodrome or navaid marker it sits on (its number would
            // otherwise be hidden under it), below the aircraft.
            view.show(Self.pinImage(number: pin.index + 1, conflict: pin.hasConflict))
            view.layer.zPosition = 500
        case let label as VFRProcedureAnnotation:
            if case .altitude = label.item.labelStyle {
                view.show(VFRProcedureLabelImage.pillImage(text: label.item.labelText, palette: palette))
            } else {
                view.show(VFRMapLayer.labelImage(for: label, palette: palette))
            }
            view.accessibilityLabel = VFRProcedureCallout.summary(for: label.item)
        case let approach as VFRApproachAnnotation:
            let (image, spoken) = VFRMapLayer.approachImage(for: approach, palette: palette)
            view.show(image)
            view.accessibilityLabel = spoken
        default:
            view.show(nil)
        }
        if marker.base is VFRProcedureAnnotation { pillsFor = nil }
        return view
    }

    /// A tap or a long press on a waypoint in flight: its time over (`AeroMapView.atoTap`).
    var onWaypointLongPress: ((Int) -> Void)?

    static func accessibilityLabel(for annotation: MKAnnotation) -> String? {
        [annotation.title ?? nil, annotation.subtitle ?? nil].compactMap { $0 }.joined(separator: ", ")
    }

    /// The route builder's numbered pin: a disc centred on the waypoint, the route's line through its middle, in
    /// navigation magenta, amber where the leg from it has a conflict (the author's pick, marker C, 30 Oct 2026; the
    /// balloon before it left an empty lens between its circle and its tip, device check pm-13).
    /// Hides the marker of the waypoint at `index` while its lifted copy is dragged, and shows every other; nil shows
    /// them all. (6.8.0, the author's device check fix2-11)
    static func hideWaypointMarker(index: Int?, on mapView: MLNMapView) {
        for annotation in mapView.annotations ?? [] {
            guard let marker = annotation as? PilotMarker, let view = mapView.view(for: marker) else { continue }
            let waypointIndex: Int
            switch marker.base {
            case let pin as RouteWaypointAnnotation: waypointIndex = pin.index
            case let waypoint as FlightPlanWaypointAnnotation: waypointIndex = waypoint.waypointIndex
            default: continue
            }
            view.isHidden = waypointIndex == index
        }
    }

    static func pinImage(number: Int, conflict: Bool) -> UIImage {
        let size = CGSize(width: 38, height: 38)
        return UIGraphicsImageRenderer(size: size).image { _ in
            drawDisc(in: CGRect(x: 3, y: 3, width: 32, height: 32), label: "\(number)", tint: pinTint(conflict: conflict),
                     fontSize: 17)
        }
    }

    /// The pin while a finger drags it: lifted above the finger, a little larger, on a stem to a dot on the exact
    /// point where it will land (the author's answer to question 16). `dotOffset` puts that dot on the coordinate.
    static func liftedPinImage(label: String) -> (image: UIImage, dotOffset: CGVector) {
        let size = CGSize(width: 48, height: 100)
        let dot = CGPoint(x: 24, y: 92)
        let image = UIGraphicsImageRenderer(size: size).image { _ in
            let stem = UIBezierPath()
            stem.move(to: CGPoint(x: dot.x, y: 44))
            stem.addLine(to: dot)
            UIColor.white.setStroke(); stem.lineWidth = 5; stem.stroke()
            pinTint(conflict: false).setStroke(); stem.lineWidth = 2; stem.stroke()
            let ring = UIBezierPath(ovalIn: CGRect(x: dot.x - 4, y: dot.y - 4, width: 8, height: 8))
            UIColor.white.setFill(); ring.fill()
            pinTint(conflict: false).setStroke(); ring.lineWidth = 2.5; ring.stroke()
            drawDisc(in: CGRect(x: 4, y: 4, width: 40, height: 40), label: label, tint: pinTint(conflict: false), fontSize: 20)
        }
        return (image, CGVector(dx: 0, dy: -(dot.y - size.height / 2)))
    }

    private static func pinTint(conflict: Bool) -> UIColor {
        conflict ? UIColor(red: 1.0, green: 0.75, blue: 0.0, alpha: 1) : UIColor(red: 1.0, green: 0.0, blue: 0.8, alpha: 1)
    }

    private static func drawDisc(in rect: CGRect, label: String, tint: UIColor, fontSize: CGFloat) {
        let disc = UIBezierPath(ovalIn: rect)
        tint.setFill(); disc.fill()
        UIColor.white.setStroke(); disc.lineWidth = 3; disc.stroke()
        let text = label as NSString
        let attributes: [NSAttributedString.Key: Any] = [.font: UIFont.aero(size: fontSize, weight: .bold),
                                                         .foregroundColor: UIColor.white]
        let textSize = text.size(withAttributes: attributes)
        text.draw(at: CGPoint(x: rect.midX - textSize.width / 2, y: rect.midY - textSize.height / 2), withAttributes: attributes)
    }

    // MARK: Layout

    /// As the map moves: the circuits' pills turned along their downwind and stacked (`VFRMapLayer.pillSlots`), the
    /// callout over its marker; `atRest`, also the routes' names that would cover a marker or another name hidden
    /// (MapKit's collision), which waits for the map to stop.
    func layout(on mapView: MLNMapView, atRest: Bool) {
        // Each frame of a glide: the aircraft where the camera is now.
        if ridesCentre, aircraftShown { put(at: drivenPlace ?? mapView.centerCoordinate) }
        layoutVector(on: mapView)
        let labels = markers.values.filter { $0.base is VFRProcedureAnnotation }
        let heading = mapView.direction
        if !labels.isEmpty, pillsFor.map({ abs($0.heading - heading) > 0.5 || abs($0.zoom - mapView.zoomLevel) > 0.05 }) ?? true {
            pillsFor = (heading, mapView.zoomLevel)
            let annotations = labels.compactMap { $0.base as? VFRProcedureAnnotation }
            let slots = VFRMapLayer.pillSlots(for: annotations, heading: heading) { mapView.convert($0, toPointTo: mapView) }
            for marker in labels {
                guard let label = marker.base as? VFRProcedureAnnotation,
                      case .altitude(let leg, let outsideLeft) = label.item.labelStyle, leg.count == 2,
                      let view = mapView.view(for: marker) as? PilotMarkerView else { continue }
                let turn = VFRMapLayer.labelTurn(leg: leg, outsideLeft: outsideLeft, heading: heading)
                let slot = slots[label.labelKey] ?? .level(0)
                let level: Int
                if case .level(let n) = slot { level = n } else { level = 0 }
                let offset = VFRPill.offset(size: VFRProcedureLabelImage.pillBox(text: label.item.labelText), level: level,
                                            gap: VFRProcedureLabelImage.sideGap, angle: turn.angle, above: turn.above)
                view.showPill(VFRProcedureLabelImage.pillImage(text: label.item.labelText, palette: palette), angle: turn.angle,
                              offset: offset, duplicate: slot == .duplicate)
            }
        }
        if atRest { hideCollidingNames(on: mapView) }
        turnAircraft(on: mapView)
        (selectedCallout(on: mapView))?.place(on: mapView, moving: false)
    }

    /// Routes' names give way to every other marker and to each other, as MapKit's lower display priority did.
    private func hideCollidingNames(on mapView: MLNMapView) {
        var taken: [CGRect] = []
        var names: [(PilotMarkerView, CGRect)] = []
        for marker in markers.values {
            guard let view = mapView.view(for: marker) as? PilotMarkerView, view.superview != nil else { continue }
            let frame = view.convert(view.bounds, to: mapView)
            if let label = marker.base as? VFRProcedureAnnotation, case .name = label.item.labelStyle {
                names.append((view, frame))
            } else if !view.isHidden {
                taken.append(view.drawnFrame(in: mapView))
            }
        }
        for (view, frame) in names.sorted(by: { ($0.0.annotation as? PilotMarker)?.key ?? "" < ($1.0.annotation as? PilotMarker)?.key ?? "" }) {
            let drawn = view.drawnFrame(in: mapView)
            let hidden = taken.contains { $0.intersects(drawn) }
            view.isHidden = hidden
            if !hidden { taken.append(frame) }
        }
    }

    // MARK: Callouts

    /// What a marker's tap opens: its card or callout, or nothing (a runway number; a waypoint, whose tap is its time
    /// over).
    static func hasCallout(_ annotation: MKAnnotation) -> Bool {
        !(annotation is VFRApproachAnnotation || annotation is FlightPlanWaypointAnnotation
          || annotation is NotamMarkerAnnotation || annotation is AirspaceTagAnnotation)
    }

    private weak var callout: PilotMarkerCallout?

    func selectedCallout(on mapView: MLNMapView) -> PilotMarkerCallout? {
        guard let callout, callout.superview != nil else { return nil }
        return callout
    }

    /// The marker's card (an aerodrome) or callout (the rest), its actions wired to `map`.
    func callout(for marker: PilotMarker, map: AeroMapView, on mapView: MLNMapView,
                 close: @escaping () -> Void) -> PilotMarkerCallout {
        let metrics = CalloutMetrics.metrics(inFlight: map.isInFlight)
        let content: UIView
        switch marker.base {
        case let airport as AirportAnnotation:
            let ref = AerodromeRef(airport.airport)
            let card = AerodromeCardContent.make(
                airport: airport.airport, frequencyLines: airport.frequencyLines,
                note: map.features.contains(.noteCallout) ? AerodromeNoteStore.shared.note(for: ref) : nil,
                inFlight: map.isInFlight,
                chart: map.chartOpener == nil ? nil : OfficialChartService.shared.link(for: airport.airport),
                canOpenNote: map.noteOpener != nil,
                canDivert: map.activeFlightPlan != nil && map.divertHandler != nil,
                canAddToRoute: plannedRoute.canAdd(airport),
                facts: map.aerodromeFacts?(airport.airport) ?? AerodromeFacts(),
                isDiverting: map.activeFlightPlan?.diversion != nil)
            let area = PilotMarkerCallout.area(of: mapView)
            let width = min(AerodromeCardView.maxWidth(metrics: metrics), max(area.width, 240))
            let ident = airport.airport.ident
            let openNotams: (() -> Void)? = card.notamRow == nil ? nil : {
                close()
                map.notamReader?(card.facts.notams, ident)
            }
            content = AerodromeCardView(content: card, metrics: metrics, tint: palette.action, width: width,
                                        onNotams: openNotams) { [weak self] action in
                close()
                switch action {
                case .chart(let link): map.chartOpener?(link.url)
                case .note: map.noteOpener?(ref)
                case .divert: map.divertHandler?(airport.airport.ident)
                case .addToRoute: self?.plannedRoute.add(airport)
                case .fees(let url), .briefing(let url): map.chartOpener?(url)
                }
            }
        case let label as VFRProcedureAnnotation:
            content = PilotMarkerBubble(title: label.title, subtitle: nil,
                                        detail: VFRProcedureCallout.detailView(for: label.item, at: label.coordinate,
                                                                              palette: palette, metrics: metrics,
                                                                              openChart: map.chartOpener),
                                        add: nil)
        default:
            let base = marker.base
            let detail = (base as? ReportingPointAnnotation)?.calloutDetailView()
            let add: (() -> Void)? = plannedRoute.canAdd(base) && !(base is AirportAnnotation)
                ? { [weak self] in close(); self?.plannedRoute.add(base) } : nil
            content = PilotMarkerBubble(title: base.title ?? nil, subtitle: detail == nil ? base.subtitle ?? nil : nil,
                                        detail: detail, add: add)
        }
        let callout = PilotMarkerCallout(marker: marker, content: content)
        // A map following the aircraft comes back at the next fix, and the callout would go with it off the top.
        callout.movesMap = !map.isFollowingAircraft
        self.callout = callout
        return callout
    }

    /// A search's aerodrome: its card, once the camera has arrived (`AirfieldSearch.hasArrived`) and its marker is on
    /// the map.
    func openPendingCallout(on mapView: MLNMapView, mapState: SharedMapState, now: Date = Date()) {
        guard let pending = mapState.pendingCallout else { return }
        guard now < pending.until else {
            mapState.pendingCallout = nil
            // Its card never opened: the searched aerodrome's own marker goes too. (6.8.0)
            if mapState.searchedAerodrome?.ident == pending.ident { mapState.searchedAerodrome = nil; mapState.objectWillChange.send() }
            return
        }
        let bounds = mapView.visibleCoordinateBounds
        let span = MKCoordinateSpan(latitudeDelta: abs(bounds.ne.latitude - bounds.sw.latitude),
                                    longitudeDelta: abs(bounds.ne.longitude - bounds.sw.longitude))
        guard AirfieldSearch.hasArrived(at: pending, center: mapView.centerCoordinate, span: span),
              let marker = markers.values.first(where: { ($0.base as? AirportAnnotation)?.airport.ident == pending.ident })
        else { return }
        mapView.selectAnnotation(marker, animated: true, completionHandler: nil)
        mapState.pendingCallout = nil
    }
}

// MARK: - A marker

/// A MapKit annotation on MapLibre: the same object the MapKit view adds, so every helper that reads one (the route's
/// "+", the card's content) reads this.
final class PilotMarker: NSObject, MLNAnnotation {
    let base: MKAnnotation
    let key: String

    init(base: MKAnnotation, key: String) {
        self.base = base
        self.key = key
    }

    var coordinate: CLLocationCoordinate2D { base.coordinate }
    var title: String? { base.title ?? nil }
    var subtitle: String? { base.subtitle ?? nil }
    var isProcedure: Bool { base is VFRProcedureAnnotation || base is VFRApproachAnnotation }
}

/// The track vector's view: two stroked paths, the dark edge under the line, around the aircraft's place. It takes no
/// touch and says nothing to VoiceOver, as the lines it replaces.
final class PilotTrackVectorView: UIView {
    /// How far past the map's edge the lines are kept, so their round ends never show there.
    static let margin: CGFloat = 16
    private let casing = CAShapeLayer()
    private let core = CAShapeLayer()

    init() {
        super.init(frame: .zero)
        isUserInteractionEnabled = false
        isAccessibilityElement = false
        for line in [casing, core] {
            line.fillColor = nil
            line.lineCap = .round
            line.lineJoin = .round
            // Never eased: the lines are where the map is, at once.
            line.actions = ["path": NSNull(), "strokeColor": NSNull(), "lineWidth": NSNull(), "position": NSNull()]
            layer.addSublayer(line)
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    func paint(casing casingPaint: PilotMapShapes.Paint?, core corePaint: PilotMapShapes.Paint?, traits: UITraitCollection) {
        for (line, paint) in [(casing, casingPaint), (core, corePaint)] {
            line.strokeColor = paint?.stroke?.resolvedColor(with: traits).cgColor
            line.lineWidth = CGFloat(paint?.width ?? 0)
            line.lineCap = paint?.cap == .butt ? .butt : paint?.cap == .square ? .square : .round
        }
    }

    /// The paths, in points from the aircraft's place, and that place in the map's view.
    func show(casing casingPath: CGPath, core corePath: CGPath, at place: CGPoint) {
        casing.path = casingPath
        core.path = corePath
        if center != place { center = place }
    }
}

/// The aircraft's marker: its position moves in place (MapLibre follows `coordinate`), its heading turns its view.
final class PilotAircraftMarker: NSObject, MLNAnnotation {
    @objc dynamic var coordinate = CLLocationCoordinate2D()
    var heading: Double = 0
    /// Drawn where it was last known (`AeroMapView.aircraftIsOld`).
    var isOld = false
    var image: UIImage? { isOld ? AeroMapView.oldOwnshipImage : AeroMapView.ownshipImage }
}

/// A marker's view: its image on the coordinate (or off it by `offset`), or a circuit's altitude pill turned along its
/// downwind beside the line, only the pill taking a tap (`VFRPillTap`).
final class PilotMarkerView: MLNAnnotationView {
    static let reuseIdentifier = "PilotMarker"
    private let imageView = UIImageView()
    private var angle: CGFloat = 0
    private var pillSize: CGSize?
    private var isDuplicate = false
    var onLongPress: (() -> Void)? {
        didSet { longPress.isEnabled = onLongPress != nil }
    }
    /// A tap selects the marker through its map: MapLibre's own hit-testing of view markers missed them (7.0.0-pre2),
    /// and a marker's own recognizer, deeper than the map's, wins over the map's tap.
    private lazy var tap: UITapGestureRecognizer = {
        let tap = UITapGestureRecognizer(target: self, action: #selector(tapped))
        addGestureRecognizer(tap)
        return tap
    }()
    private lazy var longPress: UILongPressGestureRecognizer = {
        let press = UILongPressGestureRecognizer(target: self, action: #selector(pressed(_:)))
        press.minimumPressDuration = 1.0
        addGestureRecognizer(press)
        return press
    }()

    override init(reuseIdentifier: String?) {
        super.init(reuseIdentifier: reuseIdentifier)
        imageView.isUserInteractionEnabled = false
        addSubview(imageView)
        _ = tap
        isAccessibilityElement = true
        accessibilityTraits = .button
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func prepareForReuse() {
        super.prepareForReuse()
        onLongPress = nil
        isHidden = false
        layer.shadowOpacity = 0
    }

    /// `image` centred on the coordinate, moved by `offset`.
    func show(_ image: UIImage?, offset: CGVector = .zero, shadow: Bool = false) {
        imageView.transform = .identity
        imageView.image = image
        let size = image?.size ?? .zero
        // At least a finger's width to tap, the image in the middle.
        bounds = CGRect(x: 0, y: 0, width: max(size.width, 30), height: max(size.height, 30))
        imageView.bounds = CGRect(origin: .zero, size: size)
        imageView.center = CGPoint(x: bounds.midX, y: bounds.midY)
        centerOffset = offset
        angle = 0
        pillSize = nil
        isDuplicate = false
        imageView.isHidden = false
        if shadow {
            layer.shadowColor = UIColor.black.cgColor
            layer.shadowOffset = CGSize(width: 0, height: 2)
            layer.shadowOpacity = 0.5
            layer.shadowRadius = 2
        }
    }

    /// A circuit's altitude pill, turned by `angle`, its centre `offset` from the anchor (`VFRPill.offset`).
    func showPill(_ pill: UIImage, angle: CGFloat, offset: CGPoint, duplicate: Bool) {
        imageView.transform = .identity
        imageView.image = pill
        imageView.bounds = CGRect(origin: .zero, size: pill.size)
        imageView.transform = CGAffineTransform(rotationAngle: angle)
        let tap = VFRPillTap.tapSize(pill.size)
        let (c, s) = (abs(cos(angle)), abs(sin(angle)))
        bounds = CGRect(x: 0, y: 0, width: ceil(tap.width * c + tap.height * s), height: ceil(tap.width * s + tap.height * c))
        imageView.center = CGPoint(x: bounds.midX, y: bounds.midY)
        centerOffset = CGVector(dx: offset.x, dy: offset.y)
        self.angle = angle
        pillSize = pill.size
        isDuplicate = duplicate
        imageView.isHidden = duplicate
    }

    /// What is drawn, in `view`: the image (a pill: its turned box), not the larger tap area.
    func drawnFrame(in view: UIView) -> CGRect {
        imageView.convert(imageView.bounds, to: view)
    }

    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        guard !isDuplicate else { return false }
        guard let pillSize else { return super.point(inside: point, with: event) }
        let dx = point.x - bounds.midX, dy = point.y - bounds.midY
        let (c, s) = (cos(angle), sin(angle))
        let tap = VFRPillTap.tapSize(pillSize)
        return abs(dx * c + dy * s) <= tap.width / 2 && abs(-dx * s + dy * c) <= tap.height / 2
    }

    @objc private func tapped() {
        guard let annotation, let mapView = sequence(first: superview, next: { $0?.superview }).lazy
                .compactMap({ $0 as? MLNMapView }).first else { return }
        if mapView.selectedAnnotations.contains(where: { $0 === annotation }) { return }
        mapView.selectAnnotation(annotation, animated: true, completionHandler: nil)
    }

    override func accessibilityActivate() -> Bool {
        tapped()
        return true
    }

    @objc private func pressed(_ gesture: UILongPressGestureRecognizer) {
        guard gesture.state == .began else { return }
        onLongPress?()
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
    }
}

// MARK: - Callouts

/// A marker's card or callout on MapLibre (`MLNCalloutView`): MapLibre adds it when the marker is selected and takes
/// it away when it is not, and a touch on it is the callout's, not the map's. It sits over its marker with its tail on
/// it, sideways inside the map (`CalloutPlacement`); `PilotMapMarkers.layout` moves it with the map.
final class PilotMarkerCallout: UIView, MLNCalloutView {
    var representedObject: MLNAnnotation
    var leftAccessoryView = UIView()
    var rightAccessoryView = UIView()
    weak var delegate: MLNCalloutViewDelegate?
    let content: UIView
    /// Whether the map may move to make room. If not, the callout stays inside it, over its marker if it must.
    var movesMap = true

    var dismissesAutomatically: Bool { false }

    init(marker: PilotMarker, content: UIView) {
        representedObject = marker
        self.content = content
        let size = content.bounds.size == .zero
            ? content.systemLayoutSizeFitting(UIView.layoutFittingCompressedSize)
            : content.bounds.size
        super.init(frame: CGRect(origin: .zero, size: size))
        content.frame = bounds
        content.translatesAutoresizingMaskIntoConstraints = true
        content.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        addSubview(content)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    /// Where a callout may sit: the map inside its safe area, a margin from every side.
    static func area(of mapView: UIView) -> CGRect {
        mapView.bounds.inset(by: mapView.safeAreaInsets).insetBy(dx: CalloutPlacement.edge, dy: CalloutPlacement.edge)
    }

    func presentCallout(from rect: CGRect, in view: UIView, constrainedTo constrainedRect: CGRect, animated: Bool) {
        view.addSubview(self)
        // MapLibre hands over a view of its own inside the map: the map is up the tree.
        if let mapView = sequence(first: view as UIView?, next: { $0?.superview }).lazy.compactMap({ $0 as? MLNMapView }).first {
            place(on: mapView, moving: false)
            // Selected right after a camera move (a search), the marker is placed a turn later: the callout follows, and
            // only then may the map move for it.
            DispatchQueue.main.async { [weak self, weak mapView] in
                guard let self, let mapView, self.superview != nil else { return }
                self.place(on: mapView, moving: true)
            }
        } else {
            frame = CalloutPlacement.frame(for: bounds.size, over: CGPoint(x: rect.midX, y: rect.minY), in: Self.area(of: view))
        }
        UIAccessibility.post(notification: .layoutChanged, argument: content)
    }

    func dismissCallout(animated: Bool) {
        removeFromSuperview()
    }

    /// Over the marker's drawn top, its tail on it. With `moving`, a callout that would leave the map at the top moves
    /// the map down until it fits, as MapKit's bubble did.
    func place(on mapView: MLNMapView, moving: Bool) {
        guard let superview, let marker = representedObject as? PilotMarker else { return }
        let top: CGPoint
        if let view = mapView.view(for: marker) as? PilotMarkerView {
            let drawn = view.drawnFrame(in: mapView)
            top = CGPoint(x: drawn.midX, y: drawn.minY)
        } else {
            top = mapView.convert(marker.coordinate, toPointTo: mapView)
        }
        let area = Self.area(of: mapView)
        let frame = CalloutPlacement.frame(for: bounds.size, over: top, in: area)
        (content as? AerodromeCardView)?.tailX = top.x - frame.minX
        (content as? PilotMarkerBubble)?.tailX = top.x - frame.minX
        self.frame = superview.convert(movesMap ? frame : CalloutPlacement.kept(frame, in: area), from: mapView)
        let shortfall = CalloutPlacement.shortfall(of: frame, anchor: top, in: area)
        guard moving, movesMap, shortfall > 0 else { return }
        let center = CGPoint(x: mapView.bounds.midX, y: mapView.bounds.midY - shortfall)
        mapView.setCenter(mapView.convert(center, toCoordinateFrom: mapView), animated: true)
    }
}

/// The callout of a marker that isn't an aerodrome: its name, a line under it or its detail (a reporting point's
/// note, a procedure's summary and buttons), and the route's "+" while a route is being planned. MapKit's callout,
/// drawn by the app: a rounded box with a tail, in the system's colours.
final class PilotMarkerBubble: UIView {
    private let shape = CAShapeLayer()
    private let stack = UIStackView()
    private let onAdd: (() -> Void)?
    static let tailHeight: CGFloat = 10
    var tailX: CGFloat = 0 { didSet { setNeedsLayout() } }

    init(title: String?, subtitle: String?, detail: UIView?, add: (() -> Void)?) {
        onAdd = add
        super.init(frame: .zero)
        layer.addSublayer(shape)
        shape.fillColor = UIColor.secondarySystemBackground.cgColor
        layer.shadowColor = UIColor.black.cgColor
        layer.shadowOpacity = 0.25
        layer.shadowRadius = 8
        layer.shadowOffset = CGSize(width: 0, height: 2)

        let text = UIStackView()
        text.axis = .vertical
        text.spacing = 3
        text.alignment = .leading
        if let title, !title.isEmpty {
            let label = UILabel()
            label.text = title
            label.font = UIFont.aero(size: 17, weight: .semibold)
            label.numberOfLines = 2
            text.addArrangedSubview(label)
        }
        if let subtitle, !subtitle.isEmpty {
            let label = UILabel()
            label.text = subtitle
            label.font = UIFont.aero(size: 13)
            label.textColor = .secondaryLabel
            label.numberOfLines = 3
            text.addArrangedSubview(label)
        }
        if let detail { text.addArrangedSubview(detail) }

        stack.axis = .horizontal
        stack.spacing = 12
        stack.alignment = .center
        stack.addArrangedSubview(text)
        if add != nil {
            let button = AddToRouteButton(type: .contactAdd)
            button.accessibilityLabel = L10n.Nav.addToRoute
            button.addAction(UIAction { [weak self] _ in self?.onAdd?() }, for: .touchUpInside)
            stack.addArrangedSubview(button)
        }
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: topAnchor, constant: 12),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 14),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -14),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -12 - Self.tailHeight),
            widthAnchor.constraint(lessThanOrEqualToConstant: 340),
        ])
        let size = systemLayoutSizeFitting(CGSize(width: 340, height: UIView.layoutFittingCompressedSize.height),
                                           withHorizontalFittingPriority: .fittingSizeLevel,
                                           verticalFittingPriority: .fittingSizeLevel)
        frame = CGRect(origin: .zero, size: CGSize(width: max(size.width, 120), height: size.height))
        tailX = bounds.midX
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func layoutSubviews() {
        super.layoutSubviews()
        let box = CGRect(x: 0, y: 0, width: bounds.width, height: bounds.height - Self.tailHeight)
        let path = UIBezierPath(roundedRect: box, cornerRadius: 12)
        let x = min(max(tailX, 18), bounds.width - 18)
        path.move(to: CGPoint(x: x - 9, y: box.maxY))
        path.addLine(to: CGPoint(x: x, y: bounds.height))
        path.addLine(to: CGPoint(x: x + 9, y: box.maxY))
        path.close()
        shape.path = path.cgPath
        shape.fillColor = UIColor.secondarySystemBackground.resolvedColor(with: traitCollection).cgColor
        layer.shadowPath = path.cgPath
    }
}
