import SwiftUI
import CoreLocation

// MARK: - Divert (v5.1)

/// "Where do I go instead?", answered in two taps and no typing: tap a field to see it, tap the big
/// button to go there. An in-flight surface, so it reads the cockpit theme and takes its sizes from
/// `CockpitType` and `CockpitTarget`, never the ground's: a diversion is when the pilot has the least
/// attention to spare. (review UX11-11)
///
/// It changes where the aircraft is navigating to and nothing else. The plan stays as planned, so
/// "Resume route" is one tap, and nothing administrative (tasks, reminders, the flight thread) moves
/// until the ground. Tapping the destination is "direct to", not a diversion.
struct DivertSheet: View {
    let onClose: () -> Void
    /// An aerodrome to open expanded, when the sheet was reached from the map.
    var preselectedIdent: String?

    @Environment(\.cockpitTheme) private var theme
    @EnvironmentObject var flightPlanManager: FlightPlanManager
    @EnvironmentObject var airportDataService: AirportDataService
    @EnvironmentObject var locationManager: LocationManager
    @EnvironmentObject var threadManager: FlightThreadManager
    @Environment(AppState.self) private var appState

    @State private var sections: DivertPlanner.Sections?
    @State private var expanded: String?
    @ObservedObject private var noteStore = AerodromeNoteStore.shared
    /// "Fly on" tapped: the stop to fly on to, asked once. (6.6.0, t3 A)
    @State private var flyingOnTo: LaterStop?

    /// A later stop of the trip: the leg whose destination it is, the field, and the legs joined to get there.
    struct LaterStop: Identifiable {
        let number: Int
        let ident: String
        let legs: [FlightThread]
        var id: Int { number }
    }

    /// The leg in the air, when the flight follows one of a trip's.
    private var flyingLeg: FlightThread? { plan.flatMap { threadManager.thread(forPlanId: $0.id) } }

    private var laterStops: [LaterStop] {
        guard let leg = flyingLeg else { return [] }
        return FlightCreator.laterStops(afterFlying: leg.id, threads: threadManager, plans: flightPlanManager)
            .map { LaterStop(number: $0.number, ident: $0.ident, legs: $0.through) }
    }

    private var plan: FlightPlan? { flightPlanManager.activeFlightPlan }

    var body: some View {
        VStack(spacing: 0) {
            header
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    if let diversion = plan?.diversion {
                        resumeCard(diversion)
                    }
                    // A trip's later stops first: on past the stop, without landing. (6.6.0, t3 A)
                    if plan?.diversion == nil, case let stops = laterStops, !stops.isEmpty {
                        laterStopsGroup(stops)
                    }
                    if let sections {
                        content(sections)
                    } else {
                        ProgressView().frame(maxWidth: .infinity).padding(40)
                    }
                    Text(L10n.Trip.notListed)
                        .font(.aero(size: CockpitType.label))
                        .foregroundColor(theme.textDim)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.top, 4)
                }
                .padding(16)
            }
        }
        .background(theme.background.ignoresSafeArea())
        .task { await load() }
    }

    // MARK: - Flying on past the stop (6.6.0, t3 and t6)

    /// The stop the route ends at now: the one flown past.
    private var stopIdent: String { plan?.waypoints.last?.name ?? "" }

    private func laterStopsGroup(_ stops: [LaterStop]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(L10n.Trip.laterStops.uppercased())
                .font(.aero(size: CockpitType.label, weight: .semibold))
                .tracking(0.8)
                .foregroundColor(theme.textDim)
                .fixedSize(horizontal: false, vertical: true)
            VStack(spacing: 0) {
                ForEach(Array(stops.enumerated()), id: \.element.id) { index, stop in
                    laterStopRow(stop)
                    if index < stops.count - 1 { Divider().overlay(theme.panelStroke) }
                }
            }
            .background(RoundedRectangle(cornerRadius: 12).fill(theme.card))
            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(theme.panelStroke, lineWidth: 1))
        }
    }

    private func laterStopRow(_ stop: LaterStop) -> some View {
        let airport = airportDataService.findAirport(byIdent: stop.ident)
        let distance: Double? = {
            guard let here = locationManager.currentLocation, let airport else { return nil }
            return here.distance(from: CLLocation(latitude: airport.latitude, longitude: airport.longitude)) / 1852
        }()
        let words = VStack(alignment: .leading, spacing: 2) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Text(stop.ident)
                    .font(.aero(size: CockpitType.response, weight: .bold, design: .monospaced))
                    .foregroundColor(theme.textPrimary)
                    .fixedSize()
                if let distance {
                    Text(String(format: "%.0f NM", distance))
                        .font(.aero(size: CockpitType.row, weight: .semibold, design: .monospaced))
                        .foregroundColor(theme.textPrimary)
                        .fixedSize()
                }
            }
            Text([airport?.name, L10n.Trip.legDestination(stop.number)].compactMap { $0 }.joined(separator: " · "))
                .font(.aero(size: CockpitType.label))
                .foregroundColor(theme.textSecondary)
                .lineLimit(3)
        }
        let button = Button { flyingOnTo = stop } label: {
            Text(L10n.Trip.flyOn.uppercased())
                .font(.aero(size: CockpitType.label, weight: .bold))
                .lineLimit(1)
                .fixedSize()
                .padding(.horizontal, 14)
                .frame(maxWidth: CockpitScale.current == .phone ? .infinity : nil, minHeight: CockpitTarget.row)
                .foregroundColor(theme.actionText)
                .background(RoundedRectangle(cornerRadius: 10).fill(theme.action))
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("divert.flyOn.\(stop.ident)")
        // On the button, so the iPad's popover points at the row tapped.
        .confirmationDialog(L10n.Trip.flyOnTitle(stop.ident, stopIdent),
                            isPresented: Binding(get: { flyingOnTo?.id == stop.id },
                                                 set: { if !$0 { flyingOnTo = nil } }),
                            titleVisibility: .visible) {
            Button(L10n.Trip.flyOnConfirm(stop.ident)) { flyOn(to: stop) }
            Button(L10n.Trip.keepStop, role: .cancel) {}
        } message: {
            Text(flyOnMessage(stop))
        }
        return Group {
            // Under the stop on the phone: WEITERFLIEGEN beside an ident and a distance is wider than the sheet.
            if CockpitScale.current == .phone {
                VStack(alignment: .leading, spacing: 10) { words; button }
            } else {
                HStack(spacing: 10) { words; Spacer(minLength: 8); button }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
    }

    /// What flying on means, and the filed plans it leaves to deal with: reminded, never changed (t6 A).
    private func flyOnMessage(_ stop: LaterStop) -> String {
        var lines = [L10n.Trip.flyOnMessage(stopIdent)]
        if flyingLeg?.flightPlanFiledAt != nil { lines.append(L10n.Trip.tellFISNewDestination(stopIdent, stop.ident)) }
        let filed = FlightCreator.filedPlans(skipping: stop.legs)
        if !filed.isEmpty { lines.append(L10n.Trip.cancelFiledLater(filed.joined(separator: ", "))) }
        return lines.joined(separator: "\n\n")
    }

    private func flyOn(to stop: LaterStop) {
        guard let leg = flyingLeg else { return }
        FlightCreator.flyOn(leg.id, skipping: stop.legs, plans: flightPlanManager, threads: threadManager,
                            logbookPlanIds: Set(appState.flights.compactMap(\.flightPlanId)))
        onClose()
    }

    // MARK: - Pieces

    /// Close on the left, as every sheet with nothing to confirm (Apple's sheets guidance; the author's A, 25 Oct 2026), the title centred.
    private var header: some View {
        VStack(spacing: 2) {
            ZStack {
                Text(L10n.Trip.divert)
                    .font(.aero(size: CockpitType.row, weight: .bold))
                    .foregroundColor(theme.textPrimary)
                HStack {
                    Button { onClose() } label: {
                        Text(L10n.Button.close)
                            .font(.aero(size: CockpitType.label, weight: .semibold))
                            .foregroundColor(theme.action)
                            .frame(minWidth: CockpitTarget.row, minHeight: CockpitTarget.row, alignment: .leading)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("divert.close")
                    Spacer()
                }
            }
            Text(metaLine)
                .font(.aero(size: CockpitType.label, design: .monospaced))
                .foregroundColor(theme.textSecondary)
                .lineLimit(1)
                .minimumScaleFactor(0.85)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 16)
        .padding(.top, 8)
        .padding(.bottom, 4)
    }

    private var metaLine: String {
        var parts = [String(format: "GS %d kt", Int(locationManager.currentSpeedKnots.rounded()))]
        if let track = locationManager.currentCourseDegrees { parts.append(String(format: "TRK %03d°", Int(track.rounded()) % 360)) }
        if let location = locationManager.currentLocation {
            parts.append(String(format: "%d ft", Int((location.altitude * 3.28084).rounded())))
        }
        // One line: the phone has no room for the clock, which its status bar shows.
        if CockpitScale.current != .phone { parts.append(Date().formatted(date: .omitted, time: .shortened)) }
        return parts.joined(separator: " · ")
    }

    @ViewBuilder
    private func content(_ sections: DivertPlanner.Sections) -> some View {
        if let destination = sections.destination {
            group(L10n.Trip.destination, [destination], isDestination: true)
        }
        if let alternate = sections.alternate {
            group(L10n.Trip.alternate, [alternate])
        }
        if !sections.ahead.isEmpty {
            group(L10n.Trip.ahead, sections.ahead)
        }
        if !sections.behind.isEmpty {
            group(L10n.Trip.behind, sections.behind)
        }
        if sections.ahead.isEmpty && sections.behind.isEmpty {
            Text(L10n.Trip.noAerodromes)
                .font(.aero(size: CockpitType.label))
                .foregroundColor(theme.textSecondary)
        }
    }

    private func group(_ title: String, _ options: [DivertPlanner.Option], isDestination: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title.uppercased())
                .font(.aero(size: CockpitType.label, weight: .semibold))
                .tracking(0.8)
                .foregroundColor(theme.textDim)
                .fixedSize(horizontal: false, vertical: true)
            VStack(spacing: 0) {
                ForEach(Array(options.enumerated()), id: \.element.aerodrome.ident) { index, option in
                    row(option, isDestination: isDestination)
                    if index < options.count - 1 {
                        Divider().overlay(theme.panelStroke)
                    }
                }
            }
            .background(RoundedRectangle(cornerRadius: 12).fill(theme.card))
            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(theme.panelStroke, lineWidth: 1))
        }
    }

    private func row(_ option: DivertPlanner.Option, isDestination: Bool) -> some View {
        let ident = option.aerodrome.ident
        let isExpanded = expanded == ident
        // The pilot's note on the field: a mark on the row, its Arrival part once opened (n3 A). (6.7.0)
        let note = noteStore.note(for: AerodromeRef(ident: ident, name: option.aerodrome.name,
                                                    latitude: option.aerodrome.latitude,
                                                    longitude: option.aerodrome.longitude))
        return VStack(alignment: .leading, spacing: 10) {
            Button {
                expanded = isExpanded ? nil : ident
            } label: {
                DivertRowLabel(option: option, hasNote: note?.hasArrival == true)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if isExpanded {
                VStack(alignment: .leading, spacing: 10) {
                    Text(detailLine(option))
                        .font(.aero(size: CockpitType.label, design: .monospaced))
                        .foregroundColor(theme.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                    if option.aerodrome.frequency == nil {
                        Text(L10n.Trip.checkChart)
                            .font(.aero(size: CockpitType.label))
                            .foregroundColor(theme.warning)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if let note, note.hasArrival {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(L10n.AerodromeNotes.yourNoteArrival.uppercased())
                                .font(.aero(size: CockpitType.label, weight: .bold))
                                .tracking(1)
                                .foregroundColor(theme.textSecondary)
                            Text(AerodromeNoteText.attributed(AerodromeNote.trimmed(note.arrival)))
                                .font(.aero(size: CockpitType.row))
                                .foregroundColor(theme.textPrimary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .accessibilityElement(children: .combine)
                        .accessibilityIdentifier("divert.aerodromeNote")
                    }
                    // The field's official chart, in the browser. (6.2.0)
                    OfficialChartLinkButton(icao: ident, type: option.aerodrome.type, minHeight: CockpitTarget.row)
                    Button {
                        go(to: option, isDestination: isDestination)
                    } label: {
                        Text(isDestination ? L10n.Trip.directTo(ident) : L10n.Trip.divertTo(ident))
                            .font(.aero(size: CockpitType.response, weight: .bold))
                            .tracking(0.6)
                            .lineLimit(2)
                            .minimumScaleFactor(0.85)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 10)
                            .frame(maxWidth: .infinity, minHeight: CockpitTarget.thumb)
                            .foregroundColor(theme.actionText)
                            .background(RoundedRectangle(cornerRadius: 12).fill(theme.action))
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("divert.go")
                }
                .padding(.bottom, 6)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 6)
        .background(isExpanded ? theme.panel : Color.clear)
    }

    private func resumeCard(_ diversion: Diversion) -> some View {
        let words = VStack(alignment: .leading, spacing: 2) {
            Text(L10n.Trip.divertingTo(diversion.ident))
                .font(.aero(size: CockpitType.row, weight: .semibold))
                .foregroundColor(theme.textPrimary)
            Text(diversion.name)
                .font(.aero(size: CockpitType.label))
                .foregroundColor(theme.textSecondary)
        }
        let resume = Button {
            flightPlanManager.resumeRoute()
            onClose()
        } label: {
            Text(L10n.Trip.resumeRoute)
                .font(.aero(size: CockpitType.label, weight: .semibold))
                .padding(.horizontal, 18)
                .frame(maxWidth: CockpitScale.current == .phone ? .infinity : nil, minHeight: CockpitTarget.row)
                .foregroundColor(theme.action)
                .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(theme.action, lineWidth: 1.5))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        return Group {
            if CockpitScale.current == .phone {
                VStack(alignment: .leading, spacing: 10) { words; resume }
            } else {
                HStack(spacing: 12) { words; Spacer(); resume.fixedSize() }
            }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 12).fill(theme.card))
    }

    private func detailLine(_ option: DivertPlanner.Option) -> String {
        var parts: [String] = []
        if let runway = option.aerodrome.runway { parts.append("RWY \(runway)") }
        if let elevation = option.aerodrome.elevationFeet {
            parts.append(String(format: "%d ft", Int(elevation.rounded())))
        }
        if option.minutes.isFinite {
            let eta = Date().addingTimeInterval(option.minutes * 60)
            parts.append("ETA \(eta.formatted(date: .omitted, time: .shortened))")
        }
        return parts.joined(separator: " · ")
    }

    // MARK: - Actions

    private func go(to option: DivertPlanner.Option, isDestination: Bool) {
        if isDestination, let plan {
            flightPlanManager.directTo(waypointAt: plan.waypoints.count - 1)
        } else {
            flightPlanManager.divert(to: option.aerodrome)
        }
        onClose()
    }

    // MARK: - Data

    /// The plan's aircraft's cruise speed as a true airspeed where it flies now (100 kt indicated
    /// without a plan). (6.1)
    private func cruiseTrueAirspeed(atAltitudeFt altitudeFt: Double) -> Double {
        (plan?.planningCalibration.cruise ?? .standard).trueAirspeed(atAltitudeFt: altitudeFt)
    }

    private func load() async {
        await airportDataService.ensureLoaded()
        guard let location = locationManager.currentLocation else { sections = .init(ahead: [], behind: []); return }
        let position = location.coordinate
        let nearby = airportDataService.findNearestAirports(to: position, limit: 40,
                                                            maxDistanceNm: DivertPlanner.rangeNM,
                                                            types: AirportType.fixedWing)
            .filter(AirportDataService.isPlanningLandingSite)
            .map(airportDataService.planningAerodrome)

        func aerodrome(ident: String?) -> TripPlanner.Aerodrome? {
            guard let ident, !ident.isEmpty, let airport = airportDataService.findAirport(byIdent: ident)
            else { return nil }
            return airportDataService.planningAerodrome(airport)
        }
        let destination: TripPlanner.Aerodrome? = plan.flatMap { plan in
            guard let last = plan.waypoints.last else { return nil }
            return aerodrome(ident: last.name)
                ?? airportDataService.nearestAirport(to: last.coordinate, maxDistanceNm: 1).map(airportDataService.planningAerodrome)
        }
        let altitudeFeet = location.altitude * 3.28084
        let wind = FlightPlan.windsAloftProvider?(position, altitudeFeet, Date())
        let countries = CountryBoundaries.shared.countries(near: position, bufferNm: 0)
        sections = DivertPlanner.sections(
            from: position,
            track: locationManager.currentCourseDegrees,
            groundSpeedKt: locationManager.currentSpeedKnots,
            cruiseKt: cruiseTrueAirspeed(atAltitudeFt: altitudeFeet),
            wind: wind,
            aerodromes: nearby,
            destination: destination,
            alternate: aerodrome(ident: plan?.alternateAerodrome),
            pinned: aerodrome(ident: preselectedIdent).flatMap { pinned in
                pinned.ident == destination?.ident || pinned.ident == plan?.alternateAerodrome ? nil : pinned
            },
            country: countries.count == 1 ? countries.first : nil
        )
        if let preselectedIdent { expanded = preselectedIdent }
    }
}

/// A field at a glance: its ident, with what to know before choosing it, and its bearing, distance (NM) and time to go;
/// under them its name and its frequency. In flight sizes: the ident and the figures are what the choice is made on.
/// (review UX11-11)
struct DivertRowLabel: View {
    let option: DivertPlanner.Option
    /// The pilot's note has an Arrival part, the part the row opens on (n1 A).
    let hasNote: Bool
    /// The device's, or the other one's in a test.
    var scale: CockpitScale = .current

    @Environment(\.cockpitTheme) private var theme

    private var field: TripPlanner.Aerodrome { option.aerodrome }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            // The marks beside the ident when there is room, else on a line of their own.
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    ident
                    marks
                    Spacer(minLength: 8)
                    figures
                }
                VStack(alignment: .leading, spacing: 6) {
                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                        ident
                        Spacer(minLength: 8)
                        figures
                    }
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 8) { marks }
                        VStack(alignment: .leading, spacing: 6) { marks }
                    }
                }
            }
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Text(field.name)
                    .font(.aero(size: CockpitType.label(for: scale)))
                    .foregroundColor(theme.textSecondary)
                    .lineLimit(1)
                Spacer(minLength: 0)
                if let frequency = field.frequency {
                    Text(frequency)
                        .font(.aero(size: CockpitType.row(for: scale), weight: .semibold, design: .monospaced))
                        .foregroundColor(theme.textPrimary)
                        .fixedSize()
                }
            }
            if field.frequency == nil {
                Text(L10n.Trip.noFrequency)
                    .font(.aero(size: CockpitType.label(for: scale)))
                    .foregroundColor(theme.warning)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, minHeight: CockpitTarget.row(scale), alignment: .leading)
    }

    private var ident: some View {
        Text(field.ident)
            .font(.aero(size: CockpitType.response(for: scale), weight: .bold, design: .monospaced))
            .foregroundColor(theme.textPrimary)
            .fixedSize()
    }

    private var figures: some View {
        HStack(spacing: 14) {
            Text(String(format: "%03d°", Int(option.bearing.rounded()) % 360))
            Text(String(format: "%.1f", option.distanceNM))
            Text(Self.minutesText(option.minutes))
                .foregroundColor(theme.action)
        }
        .font(.aero(size: CockpitType.row(for: scale), weight: .semibold, design: .monospaced))
        .foregroundColor(theme.textPrimary)
        .fixedSize()
    }

    @ViewBuilder
    private var marks: some View {
        if field.isPPR { mark("PPR", color: theme.warning) }
        // Not gold: in flight gold reads as a caution.
        if hasNote { mark(L10n.AerodromeNotes.yourNote.uppercased(), color: theme.textSecondary) }
        if option.crossesBorder, let country = field.country {
            mark(L10n.Trip.border(country), color: theme.warning)
        }
    }

    private func mark(_ text: String, color: Color) -> some View {
        Text(text)
            .font(.aero(size: CockpitType.label(for: scale), weight: .bold))
            .tracking(0.4)
            .foregroundColor(color)
            .lineLimit(1)
            .fixedSize()
            .padding(.horizontal, 8)
            .padding(.vertical, 2)
            .overlay(RoundedRectangle(cornerRadius: 5).stroke(color, lineWidth: 1.5))
    }

    static func minutesText(_ minutes: Double) -> String {
        guard minutes.isFinite else { return "--" }
        let m = Int(minutes.rounded())
        return m < 60 ? "\(m)′" : String(format: "%d:%02d", m / 60, m % 60)
    }
}
