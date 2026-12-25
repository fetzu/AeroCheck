import CoreLocation
import MapKit
import SwiftUI

// The screen of a guest who looks: a passenger's, not a pilot's. (6.12.0, the author's answers of 25 Dec 2026)
//
// Where we are, what that is down there, and when we land: a large map with the two nearest names, the arrival, and
// three figures. The pilot's pages are one tap away ("Pilot's view"). Nothing here takes the pilot's eyes or time, and
// every block keeps its place through the flight.

struct PassengerScreen: View {
    @ObservedObject var flight: FollowedFlight
    /// The flight as heard so far.
    let record: PassengerRecord
    /// The figures as this device can still say them (`positioned`).
    let data: CompanionFlightData?
    let snapshot: CompanionFlightPlanSnapshot?
    let onPilotView: () -> Void
    /// The pilot lets this guest work along, and the pilot's safety notice isn't accepted here yet.
    var onWorkAlong: (() -> Void)? = nil

    @Environment(\.cockpitTheme) private var theme
    @StateObject private var around = PassengerSurroundings()
    /// Feet and knots first. This device's choice, a tap on any figure.
    @AppStorage("passenger.pilotUnitsFirst") private var pilotUnitsFirst = false

    var body: some View {
        // Each second: the minutes go on between two updates, and over a lost link.
        TimelineView(.periodic(from: .now, by: 1)) { context in
            content(now: context.date)
        }
        .task(id: around.key(for: data)) { await around.update(data) }
        .task(id: snapshot?.planId) { await around.loadPlaces(of: snapshot) }
    }

    private func content(now: Date) -> some View {
        let nav = CompanionNav(flightData: data, snapshot: snapshot)
        let arrival = PassengerArrival(nav: nav, flownNM: record.distanceMetres / 1852, now: now)
        let moment = PassengerMoment(phaseRawValue: data?.currentPhaseRawValue ?? 0, lineUp: data?.lineUpTime,
                                     landing: data?.landingTime, speedMPS: data?.speedMPS, now: now)
        return GeometryReader { geometry in
            let isSideBySide = geometry.size.width > geometry.size.height
            VStack(spacing: 0) {
                title(arrival: arrival, moment: moment)
                if isSideBySide {
                    HStack(spacing: 0) {
                        map(moment)
                        ScrollView { panel(arrival: arrival, moment: moment, now: now) }
                            .frame(width: min(380, geometry.size.width * 0.42))
                            .background(theme.panel)
                    }
                } else {
                    map(moment)
                    panel(arrival: arrival, moment: moment, now: now)
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("passenger.screen")
    }

    // MARK: Where from, where to, what is happening

    private func title(arrival: PassengerArrival?, moment: PassengerMoment) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            if let route = around.route(snapshot, to: arrival?.ident) {
                Text(route)
                    .font(.aero(size: CockpitType.response, weight: .bold))
                    .foregroundColor(theme.textPrimary)
                    .accessibilityIdentifier("passenger.route")
            }
            // One line in every phase: asking for quiet takes the phase's place, and nothing moves.
            Text(arrival?.isDiversion == true && !moment.asksForQuiet
                 ? L10n.Passenger.newDestination(around.placeName(arrival?.ident ?? "")) : L10n.Passenger.moment(moment))
                .font(.aero(size: CockpitType.label))
                .foregroundColor(moment.asksForQuiet ? theme.action : theme.textPrimary)
                .accessibilityIdentifier("passenger.moment")
        }
        .lineLimit(1)
        .minimumScaleFactor(0.6)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 12)
        .padding(.bottom, 10)
    }

    // MARK: The map and the names

    private func map(_ moment: PassengerMoment) -> some View {
        PassengerMap(location: flight.location, plan: flight.plans.activeFlightPlan, track: record.points,
                     isOld: flight.position == .frozen)
            .overlay(alignment: .bottom) { names(shown: flight.position != .frozen && !moment.isOnTheGround) }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .clipped()
    }

    private func names(shown: Bool) -> some View {
        VStack(spacing: 6) {
            ForEach(shown ? around.names : [], id: \.name) { name in
                HStack(spacing: 9) {
                    Image(systemName: Self.symbol(name.kind)).foregroundColor(theme.textSecondary).accessibilityHidden(true)
                    Text(name.name).font(.aero(size: CockpitType.label, weight: .bold)).foregroundColor(theme.textPrimary)
                    Spacer(minLength: 8)
                    Text(L10n.Passenger.place(name)).font(.aero(size: CockpitType.label)).foregroundColor(theme.textPrimary)
                        .layoutPriority(1)
                }
                .lineLimit(1)
                .minimumScaleFactor(0.7)
                .padding(.horizontal, 12)
                .frame(minHeight: 40)
                .background(RoundedRectangle(cornerRadius: 12).fill(theme.panel.opacity(0.95)))
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("passenger.name")
            }
        }
        .frame(maxWidth: 560)
        .padding(10)
        .allowsHitTesting(false)
    }

    private static func symbol(_ kind: MapName.Kind) -> String {
        switch kind {
        case .peak: return "triangle.fill"
        case .town: return "building.2.fill"
        case .lake: return "water.waves"
        }
    }

    // MARK: The arrival and the figures

    private func panel(arrival: PassengerArrival?, moment: PassengerMoment, now: Date) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            if moment.isBeforeTakeOff {
                beforeTakeOff
                PassengerMapOffer(route: snapshot.map { $0.waypoints.map { CLLocationCoordinate2D(latitude: $0.latitude, longitude: $0.longitude) } } ?? [],
                                  here: flight.location.currentLocation?.coordinate)
            } else {
                arrivalLine(arrival, moment: moment, now: now)
                progress(arrival)
            }
            figures
            Button(action: onWorkAlong ?? onPilotView) {
                Text(onWorkAlong == nil ? L10n.Passenger.pilotView : L10n.Passenger.workAlong)
                    .font(.aero(size: CockpitType.label, weight: .semibold))
                    .foregroundColor(theme.action)
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("passenger.pilotView")
        }
        .padding(.horizontal, 12)
        .padding(.top, 12)
        .padding(.bottom, 4)
        .background { theme.panel.ignoresSafeArea(edges: .bottom) }
    }

    private var beforeTakeOff: some View {
        let minutes = snapshot.map { Int(($0.totalEET / 60).rounded()) }.flatMap { $0 > 0 ? $0 : nil }
        return big(minutes.map(Self.duration) ?? L10n.Passenger.takeOffSoon, unit: "",
                   caption: minutes == nil ? "" : L10n.Passenger.plannedFlight, value: minutes == nil ? "" : L10n.Passenger.takeOffSoon)
    }

    @ViewBuilder
    private func arrivalLine(_ arrival: PassengerArrival?, moment: PassengerMoment, now: Date) -> some View {
        if moment == .landed {
            big(L10n.Passenger.onTheGround, unit: "", caption: "", value: "")
        } else if let arrival {
            big(arrival.minutes.map(Self.duration) ?? PassengerFigure.unknown, unit: L10n.Passenger.toGo,
                caption: L10n.Passenger.landing(around.placeName(arrival.ident)),
                value: arrival.time.map { L10n.Passenger.about(Self.clock($0)) } ?? PassengerFigure.unknown)
        } else {
            // No route: nobody knows when, so it says how long already.
            big(data?.lineUpTime.map { Self.duration(max(0, Int(now.timeIntervalSince($0) / 60))) } ?? PassengerFigure.unknown,
                unit: "", caption: L10n.Passenger.sinceTakeOff, value: "")
        }
    }

    private func big(_ figure: String, unit: String, caption: String, value: String) -> some View {
        HStack(alignment: .lastTextBaseline, spacing: 8) {
            Text(figure).font(.aero(size: CockpitType.value, weight: .bold)).foregroundColor(theme.textPrimary)
            Text(unit).font(.aero(size: CockpitType.label, weight: .bold)).foregroundColor(theme.textPrimary)
            Spacer(minLength: 8)
            VStack(alignment: .trailing, spacing: 1) {
                // A space keeps the line: the block is as tall in every phase.
                Text(caption.isEmpty ? " " : caption).font(.aero(size: CockpitType.label)).foregroundColor(theme.textSecondary)
                Text(value.isEmpty ? " " : value).font(.aero(size: CockpitType.row, weight: .bold)).foregroundColor(theme.textPrimary)
            }
        }
        .lineLimit(1)
        .minimumScaleFactor(0.6)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("passenger.arrival")
    }

    private func progress(_ arrival: PassengerArrival?) -> some View {
        GeometryReader { geometry in
            let share = CGFloat(arrival?.progress ?? 0), width = geometry.size.width
            ZStack(alignment: .leading) {
                Capsule().fill(theme.panelStroke).frame(height: 6)
                Capsule().fill(theme.route).frame(width: width * share, height: 6)
                Image(systemName: "airplane")
                    .font(.system(size: 20, weight: .bold))
                    .foregroundColor(theme.textPrimary)
                    .offset(x: (width - 24) * share)
            }
            .frame(maxHeight: .infinity)
        }
        .frame(height: 24)
        .opacity(arrival?.progress == nil ? 0 : 1)
        .accessibilityHidden(true)
    }

    private var figures: some View {
        let ground = around.groundFeet
        let above = data?.altitudeFeet.flatMap { altitude in ground.map { max(0, altitude - $0) } }
        return HStack(spacing: 8) {
            figure(L10n.Passenger.altitude, .height(feet: data?.altitudeFeet, pilotFirst: pilotUnitsFirst))
            // Without the map on this device there is no ground to measure from, and no empty box for it.
            if ground != nil {
                figure(L10n.Passenger.aboveGround, .height(feet: above, pilotFirst: pilotUnitsFirst))
            }
            figure(L10n.Passenger.speed, .speed(metresPerSecond: data?.speedMPS, pilotFirst: pilotUnitsFirst))
        }
    }

    private func figure(_ label: String, _ value: PassengerFigure) -> some View {
        Button { pilotUnitsFirst.toggle() } label: {
            VStack(alignment: .leading, spacing: 2) {
                // Its own height: a label shrunk to fit doesn't lift its figure out of the row.
                Text(label).font(.aero(size: CockpitType.label)).foregroundColor(theme.textSecondary)
                    .frame(height: CockpitType.label * 1.3)
                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    Text(value.first).font(.aero(size: CockpitType.response, weight: .bold)).foregroundColor(theme.textPrimary)
                    Text(value.firstUnit).font(.aero(size: CockpitType.label)).foregroundColor(theme.textSecondary)
                }
                Text("\(value.second) \(value.secondUnit)").font(.aero(size: CockpitType.label)).foregroundColor(theme.textSecondary)
            }
            .lineLimit(1)
            .minimumScaleFactor(0.6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(RoundedRectangle(cornerRadius: 12).fill(theme.card))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityHint(L10n.Passenger.swapUnits)
        .accessibilityIdentifier("passenger.figure")
    }

    /// "19 min", "1h05".
    static func duration(_ minutes: Int) -> String {
        minutes < 60 ? "\(minutes) min" : "\(minutes / 60)h" + String(format: "%02d", minutes % 60)
    }

    /// The time on this device's own clock: a passenger's watch, never UTC.
    static func clock(_ date: Date) -> String { date.formatted(date: .omitted, time: .shortened) }
}

// MARK: - The map

/// The app's own map, the flight on it, and one button to come back to the aircraft.
struct PassengerMap: View {
    @ObservedObject var location: LocationManager
    let plan: FlightPlan?
    let track: [GPSPoint]
    var isOld = false

    @Environment(\.cockpitTheme) private var theme
    @StateObject private var mapState = PassengerMap.startingState()
    @State private var isFollowing = true

    var body: some View {
        AeroMapView(layerType: .standard, mapState: mapState, currentLocation: location.currentLocation, gpsTrack: track,
                    isFollowingAircraft: $isFollowing, forceICAOLayer: false, activeFlightPlan: plan,
                    currentWaypointIndex: plan?.currentWaypointIndex ?? 0, cachedHeading: location.currentCourseDegrees,
                    features: .passenger, aircraftIsOld: isOld)
            .overlay(alignment: .topTrailing) {
                if !isFollowing {
                    Button { centre() } label: {
                        Image(systemName: "location")
                            .font(.system(size: 22, weight: .semibold))
                            .foregroundColor(theme.action)
                            .frame(width: CockpitTarget.control, height: CockpitTarget.control)
                            .background(RoundedRectangle(cornerRadius: 12).fill(theme.panel.opacity(0.95)))
                    }
                    .buttonStyle(.plain)
                    .padding(10)
                    .accessibilityLabel(L10n.Passenger.backToAircraft)
                    .accessibilityIdentifier("passenger.centre")
                }
            }
            .onChange(of: location.currentLocation, initial: true) { if isFollowing { centre() } }
    }

    private func centre() {
        guard let here = location.currentLocation else { return }
        isFollowing = true
        mapState.updateFromRegion(MKCoordinateRegion(center: here.coordinate, span: mapState.region.span))
    }

    /// Some 40 km across a phone: the names a passenger can see out of the window.
    private static func startingState() -> SharedMapState {
        let state = SharedMapState()
        state.cameraDistance = 70_000
        return state
    }
}

/// The names around the aircraft, the ground under it and the aerodromes' own names, looked up off the main thread.
@MainActor
final class PassengerSurroundings: ObservableObject {
    @Published private(set) var names: [NearbyName] = []
    @Published private(set) var groundFeet: Double?
    @Published private var places: [String: String] = [:]

    /// Every five seconds of flight: the names don't flicker, and the reader rests.
    func key(for data: CompanionFlightData?) -> Int {
        guard data?.latitude != nil else { return 0 }
        return Int(Date().timeIntervalSinceReferenceDate / 5)
    }

    func update(_ data: CompanionFlightData?) async {
        guard let latitude = data?.latitude, let longitude = data?.longitude else {
            (names, groundFeet) = ([], nil)
            return
        }
        let reader = MapSurroundings.shared
        let found = NearbyName.around(latitude: latitude, longitude: longitude, course: data?.courseDegrees,
                                      names: await reader.names(latitude: latitude, longitude: longitude))
        let ground = await reader.groundMetres(latitude: latitude, longitude: longitude)
        guard !Task.isCancelled else { return }
        if found != names { names = found }
        groundFeet = ground.map { $0 * CompanionNav.feetPerMetre }
    }

    /// "LSZB" is "Bern" to a passenger: the names bundled with the app, so without a network.
    func loadPlaces(of snapshot: CompanionFlightPlanSnapshot?, and others: [String?] = []) async {
        let idents = Set((snapshot?.waypoints.map(\.name) ?? []) + ([snapshot?.diversion?.name] + others).compactMap { $0 })
        guard !idents.isEmpty else { return }
        places = await Task.detached(priority: .utility) {
            Dictionary(BundledAerodromes.all.filter { idents.contains($0.ident) }
                .map { ($0.ident, ShareCardFigures.shortAerodromeName($0.name)) }, uniquingKeysWith: { a, _ in a })
        }.value
    }

    func placeName(_ ident: String) -> String { places[ident] ?? ident }

    /// "Bressaucourt → Bern"; a flight that comes back says where it is.
    func route(_ snapshot: CompanionFlightPlanSnapshot?, to destination: String?) -> String? {
        guard let first = snapshot?.waypoints.first?.name, let last = destination ?? snapshot?.waypoints.last?.name else { return nil }
        return first == last ? placeName(first) : "\(placeName(first)) → \(placeName(last))"
    }
}

// MARK: - The map for this flight

/// Before the take-off, while the phone still has a network: the map of the regions flown over, one tap, with its size.
/// (g5 A)
struct PassengerMapOffer: View {
    let route: [CLLocationCoordinate2D]
    let here: CLLocationCoordinate2D?
    /// Before either is known, the country this device is set to, where one map covers it: named, since it is a guess.
    var country: String? = nil

    @ObservedObject private var downloads = PilotMapDownloads.shared
    @Environment(\.cockpitTheme) private var theme
    /// Those offered: kept, so what is on its way stays shown until all of it is there.
    @State private var offered: [PilotMapRegion] = []

    var body: some View {
        // A stack, not a Group: an empty Group has nothing to hang the task on, and never looked.
        VStack(spacing: 0) {
            if !offered.isEmpty { offer }
        }
        .task {
            look()   // what the list on this device says already, before the network answers
            await downloads.refreshIndex()
            look()
        }
        .onChange(of: route.count) { look() }
        .onChange(of: here == nil) { look() }
    }

    private func look() {
        let missing = Self.missing(route: route, here: here, country: country, downloads: downloads)
        for region in missing where !offered.contains(where: { $0.id == region.id }) { offered.append(region) }
    }

    /// The route's regions, or the one this device is in before there is a route.
    static func missing(route: [CLLocationCoordinate2D], here: CLLocationCoordinate2D?, country: String?,
                        downloads: PilotMapDownloads) -> [PilotMapRegion] {
        if route.count >= 2 { return downloads.missingRegions(along: route) }
        if let here { return downloads.missingRegion(at: here).map { [$0] } ?? [] }
        let have = Set(downloads.downloaded.map(\.id))
        return ofCountry(country, in: downloads.regions).filter { !have.contains($0.id) }
    }

    /// The country's one map. None where it is several: which one is flown over isn't known yet.
    static func ofCountry(_ country: String?, in regions: [PilotMapRegion]) -> [PilotMapRegion] {
        let of = regions.filter { $0.country != nil && $0.country?.uppercased() == country?.uppercased() }
        return of.count == 1 ? of : []
    }

    /// "for this flight" once the route or the place is known; else the country's name.
    private func getTheMap(_ size: String) -> String {
        guard route.count < 2, here == nil, let region = offered.first else { return L10n.Passenger.getTheMap(size) }
        return L10n.Passenger.getTheMapOf(region.displayName, size)
    }

    @ViewBuilder
    private var offer: some View {
        let states = offered.map { downloads.state(of: $0.id) }
        let shares = states.map { state -> Double in
            switch state {
            case .downloading(let share): return share
            case .downloaded, .updateAvailable: return 1
            case .notDownloaded, .failed: return 0
            }
        }
        let isRunning = states.contains { if case .downloading = $0 { return true } else { return false } }
        let isDone = shares.allSatisfy { $0 >= 1 }
        let left = offered.filter { [.notDownloaded, .failed].contains(downloads.state(of: $0.id)) }
        let bytes = left.reduce(0) { $0 + downloads.bytesToFetch($1) }
        Button { left.forEach(downloads.download) } label: {
            VStack(spacing: 3) {
                Text(isDone ? L10n.Passenger.mapReady
                     : isRunning ? L10n.Passenger.mapComing(Int(shares.reduce(0, +) / Double(shares.count) * 100))
                     : getTheMap(ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)))
                    .font(.aero(size: CockpitType.label, weight: .bold))
                if states.contains(.failed), !isRunning {
                    Text(L10n.Passenger.mapFailed).font(.aero(size: CockpitType.label))
                }
            }
            .foregroundColor(isDone || isRunning ? theme.textPrimary : theme.actionText)
            .multilineTextAlignment(.center)
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .frame(maxWidth: 560, minHeight: CockpitTarget.control)
            .background(RoundedRectangle(cornerRadius: 14).fill(isDone || isRunning ? theme.card : theme.action))
            .frame(maxWidth: .infinity)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(isDone || isRunning)
        .accessibilityIdentifier("passenger.getMap")
    }
}

// MARK: - The flight over

/// The flight just flown, until it is closed. Nothing of it is stored; a picture only where the pilot let this device
/// keep the flight. (g7 B)
struct PassengerClosing: View {
    let record: PassengerRecord
    let onClose: () -> Void

    @Environment(AppState.self) private var appState
    @Environment(\.cockpitTheme) private var theme
    @AppStorage("passenger.pilotUnitsFirst") private var pilotUnitsFirst = false
    @StateObject private var around = PassengerSurroundings()
    @State private var showsPicture = false
    @State private var showsKeep = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                Text(title)
                    .font(.aero(size: CockpitType.button, weight: .bold))
                    .foregroundColor(theme.textPrimary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("passenger.closing")
                if record.line.count >= 2 {
                    PassengerFlownMap(track: record.line)
                        // The whole line can come a moment after the screen: framed again.
                        .id(record.review?.line?.path)
                        .frame(height: CockpitType.size(kneeboard: 360, phone: 210))
                        .clipShape(RoundedRectangle(cornerRadius: 18))
                        .accessibilityHidden(true)
                }
                LazyVGrid(columns: [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)], spacing: 8) {
                    if let minutes = record.minutesInTheAir { cell(L10n.Passenger.inTheAir, PassengerScreen.duration(minutes)) }
                    // Each only of the whole flight: a part's would be said as the whole's.
                    if let metres = record.wholeDistanceMetres { cell(L10n.Passenger.distance, distance(metres)) }
                    if let metres = record.wholeHighestMetres {
                        let highest = PassengerFigure.height(feet: metres * CompanionNav.feetPerMetre, pilotFirst: pilotUnitsFirst)
                        cell(L10n.Passenger.highest, "\(highest.first) \(highest.firstUnit)")
                    }
                    if let speed = record.wholeFastestMPS {
                        let fastest = PassengerFigure.speed(metresPerSecond: speed, pilotFirst: pilotUnitsFirst)
                        cell(L10n.Passenger.fastest, "\(fastest.first) \(fastest.firstUnit)")
                    }
                }
                if record.offersPicture {
                    button(L10n.Passenger.makePicture, filled: true) { showsPicture = true }
                        .accessibilityIdentifier("passenger.picture")
                }
                if let summary = record.summary { keepLine(summary) }
                button(L10n.Button.close, filled: false, action: onClose)
                    .accessibilityIdentifier("passenger.close")
            }
            .frame(maxWidth: 560)
            .padding(20)
            .frame(maxWidth: .infinity)
        }
        .scrollBounceBehavior(.basedOnSize)
        .background(theme.background)
        .task(id: record.summary?.to) { await around.loadPlaces(of: record.plan, and: [record.summary?.from, record.summary?.to]) }
        .sheet(isPresented: $showsKeep) {
            if let summary = record.summary {
                PassengerKeepSheet(summary: summary, onDone: { showsKeep = false })
            }
        }
        .sheet(isPresented: $showsPicture) {
            // Its title says where from and where to; without the airports the line under it isn't there to say it twice.
            ShareCardCustomizationView(flight: record.flight(name: around.route(record.plan, to: destination) ?? ""), appState: appState)
        }
    }

    private var title: String {
        destination.map { L10n.Passenger.landedIn(around.placeName($0)) } ?? L10n.Passenger.landedTitle
    }

    private var destination: String? { record.destination }

    /// For whoever flew along as a pilot; a passenger leaves it.
    private func keepLine(_ summary: CompanionFlightSummary) -> some View {
        let isKept = appState.hasKept(summary)
        return VStack(alignment: .leading, spacing: 6) {
            button(isKept ? L10n.Passenger.inTheLogbook : L10n.Passenger.addToLogbook, filled: false) { showsKeep = true }
                .disabled(isKept)
                .opacity(isKept ? 0.6 : 1)
                .accessibilityIdentifier("passenger.keep")
            Text(L10n.Passenger.keepHint)
                .font(.aero(size: CockpitType.label))
                .foregroundColor(theme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func distance(_ metres: Double) -> String {
        let kilometres = metres / 1000
        return pilotUnitsFirst ? "\(PassengerFigure.grouped((kilometres / 1.852).rounded())) NM"
            : "\(PassengerFigure.grouped(kilometres.rounded())) km"
    }

    private func cell(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label).font(.aero(size: CockpitType.label)).foregroundColor(theme.textSecondary)
            Text(value).font(.aero(size: CockpitType.response, weight: .bold)).foregroundColor(theme.textPrimary)
        }
        .lineLimit(1)
        .minimumScaleFactor(0.6)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 12).fill(theme.panel))
        .accessibilityElement(children: .combine)
    }

    private func button(_ title: String, filled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.aero(size: CockpitType.label, weight: .semibold))
                .foregroundColor(filled ? theme.actionText : theme.action)
                .frame(maxWidth: .infinity, minHeight: CockpitTarget.row)
                .background(RoundedRectangle(cornerRadius: 14).fill(filled ? theme.action : theme.action.opacity(0.12)))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

/// The logbook line, read before it is kept, and the one thing the pilot's device can't know: what this guest did on the
/// flight. (t6 B)
struct PassengerKeepSheet: View {
    let summary: CompanionFlightSummary
    let onDone: () -> Void

    @Environment(AppState.self) private var appState
    @Environment(\.cockpitTheme) private var theme
    @State private var role: LogbookFunction?
    @State private var pilotInCommand = ""
    @State private var hasFailed = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                Text(L10n.Passenger.addToLogbook)
                    .font(.aero(size: CockpitType.response, weight: .bold))
                    .foregroundColor(theme.textPrimary)
                VStack(spacing: 0) {
                    ForEach(rows, id: \.0) { row in
                        HStack(alignment: .firstTextBaseline) {
                            Text(row.0).foregroundColor(theme.textSecondary)
                            Spacer(minLength: 12)
                            Text(row.1).foregroundColor(theme.textPrimary).multilineTextAlignment(.trailing)
                        }
                        .font(.aero(size: CockpitType.label))
                        .padding(.vertical, 8)
                        .accessibilityElement(children: .combine)
                    }
                    Text(L10n.Passenger.timesAreUTC)
                        .font(.aero(size: CockpitType.label)).foregroundColor(theme.textSecondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.top, 4)
                }
                .padding(12)
                .background(RoundedRectangle(cornerRadius: 12).fill(theme.panel))
                Text(L10n.Passenger.yourRole)
                    .font(.aero(size: CockpitType.label, weight: .bold))
                    .foregroundColor(theme.textPrimary)
                LazyVGrid(columns: [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)], spacing: 8) {
                    ForEach([LogbookFunction.coPilot, .instructor, .dual, .pic], id: \.self) { choice in
                        CompanionChoiceButton(title: LogbookLineBuilder.label(for: choice), look: role == choice ? .selected : .plain) {
                            role = choice
                            if choice == .dual, pilotInCommand.isEmpty { pilotInCommand = appState.settings.instructorName }
                        }
                        .accessibilityIdentifier("passenger.role.\(choice.rawValue)")
                    }
                }
                if role?.namesAnotherPilot == true {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(L10n.Logbook.picName).font(.aero(size: CockpitType.label)).foregroundColor(theme.textSecondary)
                        TextField(L10n.Logbook.picName, text: $pilotInCommand)
                            .font(.aero(size: CockpitType.label))
                            .foregroundColor(theme.textPrimary)
                            .textContentType(.name)
                            .submitLabel(.done)
                            .padding(12)
                            .background(RoundedRectangle(cornerRadius: 10).fill(theme.card))
                            .accessibilityIdentifier("passenger.pic")
                    }
                }
                if hasFailed {
                    Text(L10n.Passenger.keepFailed)
                        .font(.aero(size: CockpitType.label)).foregroundColor(theme.warning)
                        .fixedSize(horizontal: false, vertical: true)
                }
                CompanionChoiceButton(title: L10n.Passenger.addToLogbook, look: canKeep ? .selected : .plain) { keep() }
                    .disabled(!canKeep)
                    .accessibilityIdentifier("passenger.keepNow")
                CompanionChoiceButton(title: L10n.Button.cancel, action: onDone)
            }
            .frame(maxWidth: 560)
            .padding(20)
            .frame(maxWidth: .infinity)
        }
        .scrollDismissesKeyboard(.interactively)
        .background(theme.background)
        .preferredColorScheme(.dark)
        .onAppear {
            // The pilot said so in Settings; for anyone else nothing is assumed.
            guard role == nil, appState.settings.isStudentPilot else { return }
            role = .dual
            pilotInCommand = appState.settings.instructorName
        }
    }

    /// The name of whoever was in command, where it wasn't this pilot: without it the line would name them.
    private var canKeep: Bool {
        guard let role else { return false }
        return !role.namesAnotherPilot || !pilotInCommand.trimmingCharacters(in: .whitespaces).isEmpty
    }

    private func keep() {
        guard let role else { return }
        hasFailed = !appState.keepFollowedFlight(summary, as: role, pilotInCommand: pilotInCommand)
        if !hasFailed { onDone() }
    }

    private var rows: [(String, String)] {
        let time = LogbookLineBuilder.formatTimeUTC
        let aircraft = [summary.registration, summary.type].filter { !$0.isEmpty }.joined(separator: " · ")
        return [(L10n.Passenger.date, LogbookLineBuilder.formatDate(summary.blockOff ?? summary.date)),
                (L10n.Passenger.aircraft, aircraft.isEmpty ? PassengerFigure.unknown : aircraft),
                (L10n.Passenger.fromTo, "\(summary.from ?? "?") → \(summary.to ?? "?")"),
                (L10n.FlightDetail.blockOff, summary.blockOff.map { time($0) } ?? PassengerFigure.unknown),
                (L10n.FlightDetail.takeoff, summary.takeOff.map { time($0) } ?? PassengerFigure.unknown),
                (L10n.FlightDetail.landing, summary.landing.map { time($0) } ?? PassengerFigure.unknown),
                (L10n.FlightDetail.blockOn, summary.blockOn.map { time($0) } ?? PassengerFigure.unknown),
                (L10n.Passenger.landings, "\(summary.landings)")]
    }
}

/// The flight's line on the app's map, framed whole.
private struct PassengerFlownMap: View {
    let track: [GPSPoint]
    @StateObject private var mapState = SharedMapState()

    var body: some View {
        AeroMapView(layerType: .standard, mapState: mapState, currentLocation: nil, gpsTrack: track,
                    isFollowingAircraft: .constant(false), forceICAOLayer: false, features: [.track])
            .allowsHitTesting(false)
            .task {
                mapState.pendingFitPadding = UIEdgeInsets(top: 30, left: 30, bottom: 30, right: 30)
                mapState.pendingFitCoordinates = track.map(\.coordinate)
                // Appearing, the map has no size yet and keeps the fit pending: nudged until it has taken it.
                for _ in 0..<20 where mapState.pendingFitCoordinates != nil {
                    mapState.objectWillChange.send()
                    try? await Task.sleep(for: .milliseconds(150))
                }
            }
    }
}
