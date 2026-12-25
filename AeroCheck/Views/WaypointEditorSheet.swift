import SwiftUI
import MapKit

/// Sheet for editing a single waypoint's details
struct WaypointEditorSheet: View {
    @Environment(\.dismiss) var dismiss

    @State private var waypoint: FlightPlanWaypoint
    let aircraftTypeId: String
    /// The true airspeed the leg leaving this waypoint takes when none is typed: the aircraft's cruise
    /// speed at the leg's level (`FlightPlan.cruiseAirspeed(ofLegFrom:)`). Shown as the placeholder. (6.1)
    let cruiseAirspeed: Int
    let onSave: (FlightPlanWaypoint) -> Void
    let onDelete: (() -> Void)?
    /// The aerodrome's ident when the waypoint can be the route's usual stop: an aerodrome between a saved
    /// route's ends. Nil hides "When this route is flown". (6.6.0, t1)
    let stopAerodrome: String?

    private let elevationService = ElevationService()

    init(waypoint: FlightPlanWaypoint, aircraftType aircraftTypeId: String,
         cruiseAirspeed: Int = Int(CruiseSpeedModel.standardKIAS), stopAerodrome: String? = nil,
         onSave: @escaping (FlightPlanWaypoint) -> Void, onDelete: (() -> Void)? = nil) {
        _waypoint = State(initialValue: waypoint)
        _stopover = State(initialValue: waypoint.stopover)
        self.aircraftTypeId = aircraftTypeId
        self.cruiseAirspeed = cruiseAirspeed
        self.stopAerodrome = stopAerodrome
        self.onSave = onSave
        self.onDelete = onDelete
    }

    /// The route's usual stop here, as edited.
    @State private var stopover: Stopover?

    @State private var showingDeleteConfirmation = false
    /// Message shown when the entered coordinates/altitude were rejected. (SEC-C20)
    ///
    /// A plain `Bool` + `String` pair rather than a computed `Binding<Bool>` over an optional:
    /// this view body is already at the Swift type-checker's budget, and the computed binding
    /// tipped it over.
    @State private var invalidFieldMessage: String = ""
    @State private var showingInvalidValue = false

    // Local state for form fields
    @State private var name: String = ""
    @State private var latitudeString: String = ""
    @State private var longitudeString: String = ""
    @State private var altitudeString: String = ""
    @State private var frequency: String = ""
    @State private var callSign: String = ""
    @State private var remarks: String = ""
    @State private var groundSpeedString: String = ""
    @State private var windDirectionString: String = ""
    @State private var windSpeedString: String = ""

    @State private var showingMapPicker = false
    @State private var groundElevationMeters: Double?
    @State private var isLoadingElevation = false

    private let tint: Color = .altimeterBlue

    var body: some View {
        NavigationStack {
            SettingsPage {
                // Location section
                SettingsGroup(title: L10n.Nav.location, tint: tint, footer: L10n.Nav.coordinatesHelp) {
                    fieldRow(L10n.Nav.waypointName, icon: "mappin.and.ellipse") {
                        TextField(L10n.Nav.waypointNamePlaceholder, text: $name)
                            .foregroundColor(.primaryText)
                    }

                    WaypointReportingPointRows(waypoint: waypoint, tint: tint)

                    HStack {
                        CoordinateField(label: L10n.Nav.latitude, placeholder: "46.0000", text: $latitudeString,
                                        identifier: "waypoint.latitude")

                        CoordinateField(label: L10n.Nav.longitude, placeholder: "7.0000", text: $longitudeString,
                                        identifier: "waypoint.longitude")
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)

                    SettingsButtonRow(icon: "map", title: L10n.Nav.selectOnMap, tint: tint, showsChevron: false) {
                        showingMapPicker = true
                    }

                    // Mini map preview
                    if let lat = CoordinateEntry.degrees(latitudeString), let lon = CoordinateEntry.degrees(longitudeString) {
                        MiniMapPreview(coordinate: CLLocationCoordinate2D(latitude: lat, longitude: lon))
                            .frame(height: 150)
                            .clipShape(RoundedRectangle(cornerRadius: 8))
                            .padding(.horizontal, 14)
                            .padding(.vertical, 10)
                    }
                }

                // Altitude section
                SettingsGroup(title: L10n.Nav.altitude, tint: tint, footer: groundElevationMeters != nil ? L10n.Nav.defaultAGL : nil) {
                    HStack {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(L10n.Nav.plannedAltitude)
                                .scaledFont(size: 11, relativeTo: .caption2)
                                .foregroundColor(.secondaryText)
                            TextField("5000", text: $altitudeString)
                                .keyboardType(.numberPad)
                                .scaledFont(size: 14, design: .monospaced, relativeTo: .subheadline)
                                .foregroundColor(.primaryText)
                        }

                        Text(L10n.Unit.ft)
                            .foregroundColor(.secondaryText)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)

                    // Ground level display
                    HStack {
                        if isLoadingElevation {
                            ProgressView()
                                .scaleEffect(0.8)
                            Text(L10n.Nav.loadingElevation)
                                .foregroundColor(.secondaryText)
                                .scaledFont(size: 12, relativeTo: .caption)
                        } else if let groundElevation = groundElevationMeters {
                            let groundFeet = groundElevation * 3.28084
                            Text(L10n.Nav.groundLevel(Int(groundFeet)))
                                .foregroundColor(.dimText)
                                .scaledFont(size: 12, relativeTo: .caption)
                        } else {
                            Text(L10n.Nav.groundLevelNA)
                                .foregroundColor(.dimText)
                                .scaledFont(size: 12, relativeTo: .caption)
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                }

                if let stopAerodrome { usualStopGroup(stopAerodrome) }

                // Navigation section
                SettingsGroup(title: L10n.Nav.navigation, tint: tint, footer: L10n.Nav.navigationHelp) {
                    HStack {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(L10n.Nav.groundSpeed)
                                .scaledFont(size: 11, relativeTo: .caption2)
                                .foregroundColor(.secondaryText)
                            TextField("\(cruiseAirspeed)", text: $groundSpeedString)
                                .keyboardType(.numberPad)
                                .scaledFont(size: 14, design: .monospaced, relativeTo: .subheadline)
                                .foregroundColor(.primaryText)
                            // Empty is an answer: the aircraft's cruise, which follows what it learns.
                            Text(L10n.Nav.airspeedFromAircraft)
                                .scaledFont(size: 11, relativeTo: .caption2)
                                .foregroundColor(.dimText)
                                .fixedSize(horizontal: false, vertical: true)
                        }

                        Text(L10n.Unit.kt)
                            .foregroundColor(.secondaryText)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)

                    HStack {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(L10n.Nav.windDirection)
                                .scaledFont(size: 11, relativeTo: .caption2)
                                .foregroundColor(.secondaryText)
                            TextField("270", text: $windDirectionString)
                                .keyboardType(.numberPad)
                                .scaledFont(size: 14, design: .monospaced, relativeTo: .subheadline)
                                .foregroundColor(.primaryText)
                        }

                        Text("°")
                            .foregroundColor(.secondaryText)

                        VStack(alignment: .leading, spacing: 4) {
                            Text(L10n.Nav.windSpeed)
                                .scaledFont(size: 11, relativeTo: .caption2)
                                .foregroundColor(.secondaryText)
                            TextField("10", text: $windSpeedString)
                                .keyboardType(.numberPad)
                                .scaledFont(size: 14, design: .monospaced, relativeTo: .subheadline)
                                .foregroundColor(.primaryText)
                        }

                        Text(L10n.Unit.kt)
                            .foregroundColor(.secondaryText)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)

                    // Computed values (read-only)
                    if let mc = waypoint.formattedMagneticCourse {
                        SettingsValueRow(title: L10n.Nav.magneticCourse, tint: tint, value: mc)
                    }

                    if let distance = waypoint.distance {
                        SettingsValueRow(title: L10n.Nav.distanceToNext, tint: tint, value: String(format: "%.1f NM", distance))
                    }
                }

                // Radio section
                SettingsGroup(title: L10n.Nav.radio, tint: tint) {
                    fieldRow(L10n.Nav.frequency, icon: "antenna.radiowaves.left.and.right") {
                        TextField("118.100", text: $frequency)
                            .keyboardType(.decimalPad)
                            .scaledFont(size: 14, design: .monospaced, relativeTo: .subheadline)
                            .foregroundColor(.primaryText)
                    }

                    fieldRow(L10n.Nav.callsign) {
                        TextField("e.g., PORRENTRUY INFO", text: $callSign)
                            .scaledFont(size: 14, relativeTo: .subheadline)
                            .foregroundColor(.primaryText)
                    }
                }

                // Remarks section
                SettingsGroup(title: L10n.Nav.remarks, tint: tint) {
                    TextEditor(text: $remarks)
                        .frame(minHeight: 80)
                        .scaledFont(size: 14, relativeTo: .subheadline)
                        .foregroundColor(.primaryText)
                        .scrollContentBackground(.hidden)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                }

                // Timing section (read-only computed values)
                if waypoint.estimatedElapsedTime != nil || waypoint.estimatedTimeOver != nil {
                    SettingsGroup(title: L10n.Nav.timing, tint: tint) {
                        if let eet = waypoint.formattedEET {
                            SettingsValueRow(icon: "clock", title: L10n.Nav.eetFromDeparture, tint: tint, value: eet)
                        }

                        if let eto = waypoint.formattedETO {
                            SettingsValueRow(title: L10n.Nav.eto, tint: tint, value: eto)
                        }

                        if let ato = waypoint.formattedATO {
                            SettingsValueRow(title: L10n.Nav.atoRecorded, tint: tint, value: ato, valueColor: .aviationGreen)
                        }
                    }
                }

                // Delete section - only shown when onDelete callback is provided
                if onDelete != nil {
                    SettingsGroup(tint: tint) {
                        SettingsButtonRow(icon: "trash", title: L10n.Nav.deleteWaypoint, tint: tint, showsChevron: false, destructive: true) {
                            showingDeleteConfirmation = true
                        }
                    }
                }
            }
            .confirmationDialog(
                L10n.Nav.deleteWaypoint,
                isPresented: $showingDeleteConfirmation,
                titleVisibility: .visible
            ) {
                Button(L10n.Button.delete, role: .destructive) {
                    onDelete?()
                    dismiss()
                }
                Button(L10n.Button.cancel, role: .cancel) {}
            } message: {
                Text(L10n.Nav.deleteWaypointConfirmation)
            }
            .modifier(InvalidValueAlert(isPresented: $showingInvalidValue, message: invalidFieldMessage))
            .navigationTitle(L10n.Nav.editWaypoint)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(L10n.Button.cancel) { dismiss() }
                }

                ToolbarItem(placement: .confirmationAction) {
                    Button(L10n.Button.done) {
                        saveWaypoint()
                    }
                    .disabled(latitudeString.isEmpty || longitudeString.isEmpty)
                }
            }
            .onAppear {
                loadWaypointData()
            }
            .task {
                await fetchGroundElevation()
            }
            .onChange(of: latitudeString) { _, _ in
                Task { await fetchGroundElevation() }
            }
            .onChange(of: longitudeString) { _, _ in
                Task { await fetchGroundElevation() }
            }
            .sheet(isPresented: $showingMapPicker) {
                CoordinatePickerView(
                    initialCoordinate: CLLocationCoordinate2D(
                        latitude: CoordinateEntry.degrees(latitudeString) ?? 47.0,
                        longitude: CoordinateEntry.degrees(longitudeString) ?? 7.0
                    )
                ) { coordinate in
                    latitudeString = String(format: "%.6f", coordinate.latitude)
                    longitudeString = String(format: "%.6f", coordinate.longitude)
                }
            }
        }
        .preferredColorScheme(.dark)
    }

    /// "When this route is flown": Land here, then the time on the ground and the refuel. Its own view, out of
    /// a body already at the type-checker's budget. (6.6.0, t1)
    private func usualStopGroup(_ ident: String) -> some View {
        SettingsGroup(title: L10n.Nav.whenRouteIsFlown, tint: tint) {
            SettingsToggleRow(icon: "airplane.arrival", title: L10n.PlanFlight.landHere,
                              subtitle: L10n.Nav.usualStopHint, tint: tint,
                              isOn: Binding(get: { stopover != nil },
                                            set: { stopover = $0 ? (stopover ?? Stopover()) : nil }))
            if let stopover {
                StopoverRow(label: L10n.PlanFlight.onTheGroundAt(ident), stopover: stopover, indent: 14,
                            stepperFill: .cockpitBackground,
                            onChange: { self.stopover = $0 })
                    .padding(.trailing, 14)
                    .padding(.vertical, 4)
            }
        }
    }

    /// Houses a text-input control on a cockpit settings card: an optional tinted label row above the
    /// field, both padded to match the kit's row insets.
    @ViewBuilder
    private func fieldRow<Field: View>(_ label: String, icon: String? = nil, @ViewBuilder field: () -> Field) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            SettingsRowLabel(icon: icon, title: label, tint: tint)
            field()
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    private func loadWaypointData() {
        name = waypoint.name
        latitudeString = String(format: "%.6f", waypoint.latitude)
        longitudeString = String(format: "%.6f", waypoint.longitude)
        altitudeString = waypoint.altitude.map { String(format: "%.0f", $0) } ?? ""
        frequency = waypoint.frequency ?? ""
        callSign = waypoint.callSign ?? ""
        remarks = waypoint.remarks
        // Only the pilot's own figure: an empty field leaves the leg to the aircraft's cruise speed. It
        // used to be filled with 100, which saving then stored as if the pilot had typed it. (6.1)
        groundSpeedString = waypoint.plannedGroundSpeed.map { "\($0)" } ?? ""
        windDirectionString = waypoint.windDirection.map { String(format: "%.0f", $0) } ?? ""
        windSpeedString = waypoint.windSpeed.map { String(format: "%.0f", $0) } ?? ""
    }

    private func fetchGroundElevation() async {
        guard let lat = CoordinateEntry.degrees(latitudeString),
              let lon = CoordinateEntry.degrees(longitudeString) else {
            groundElevationMeters = nil
            return
        }

        let coordinate = CLLocationCoordinate2D(latitude: lat, longitude: lon)

        // Only fetch if within Switzerland
        guard await elevationService.isInSwitzerland(coordinate) else {
            groundElevationMeters = nil
            return
        }

        isLoadingElevation = true

        if let elevation = await elevationService.fetchElevation(at: coordinate) {
            groundElevationMeters = elevation

            // If altitude is not set, default to ground level + 3000 ft AGL
            if altitudeString.isEmpty {
                let defaultAltitude = (elevation * 3.28084) + 3000 // Convert meters to feet and add 3000
                altitudeString = String(format: "%.0f", defaultAltitude)
            }
        } else {
            groundElevationMeters = nil
        }

        isLoadingElevation = false
    }

    private func saveWaypoint() {
        // SEC-C20: `Double("nan")` and `Double("inf")` PARSE SUCCESSFULLY, so a mistyped or pasted
        // value silently produced a waypoint that persisted, synced to iCloud, and exported as the
        // literal string `nan` into the GPX/XLSX/PDF handed to a Dynon/Garmin. Both file-import
        // paths validated these exact fields; the editor — the far likelier source — did not.
        guard let lat = CoordinateEntry.degrees(latitudeString),
              let lon = CoordinateEntry.degrees(longitudeString),
              GeoValidation.isValidLatLon(lat, lon) else {
            invalidFieldMessage = L10n.Nav.invalidCoordinatesMessage
            showingInvalidValue = true
            return
        }

        // An altitude that is present but implausible is rejected outright rather than silently
        // dropped: the pilot typed something, and quietly discarding it would be worse than saying
        // so. (An EMPTY field still legitimately means "no planned altitude".)
        let parsedAltitude = altitudeString.trimmingCharacters(in: .whitespaces).isEmpty
            ? nil
            : Double(altitudeString)
        if !altitudeString.trimmingCharacters(in: .whitespaces).isEmpty {
            guard let alt = parsedAltitude,
                  PlausibleRange.isPlausible(alt, in: PlausibleRange.altitudeFeet) else {
                invalidFieldMessage = L10n.Nav.invalidAltitudeMessage
                showingInvalidValue = true
                return
            }
        }

        // A typed speed or wind reaches the same `Int` conversions as an imported one (a speed near
        // Int.max trapped the leg calculation), so it gets the same bounds, and is refused out loud
        // like the altitude above. An empty field still means "not set". (S9-07)
        let speedText = groundSpeedString.trimmingCharacters(in: .whitespaces)
        let parsedSpeed = speedText.isEmpty ? nil : Int(speedText)
        if !speedText.isEmpty {
            guard let speed = parsedSpeed, PlausibleRange.plannedAirspeedKnots.contains(Double(speed)) else {
                invalidFieldMessage = L10n.Nav.invalidGroundSpeedMessage
                showingInvalidValue = true
                return
            }
        }
        let directionText = windDirectionString.trimmingCharacters(in: .whitespaces)
        let windSpeedText = windSpeedString.trimmingCharacters(in: .whitespaces)
        let parsedDirection = directionText.isEmpty ? nil : Double(directionText)
        let parsedWindSpeed = windSpeedText.isEmpty ? nil : Double(windSpeedText)
        let directionIsValid = directionText.isEmpty
            || parsedDirection.map { PlausibleRange.isPlausible($0, in: PlausibleRange.courseDegrees) } == true
        let windSpeedIsValid = windSpeedText.isEmpty
            || parsedWindSpeed.map { PlausibleRange.isPlausible($0, in: PlausibleRange.windSpeedKnots) } == true
        guard directionIsValid, windSpeedIsValid else {
            invalidFieldMessage = L10n.Nav.invalidWindMessage
            showingInvalidValue = true
            return
        }

        var updatedWaypoint = waypoint
        updatedWaypoint.name = name
        updatedWaypoint.latitude = lat
        updatedWaypoint.longitude = lon
        updatedWaypoint.altitude = parsedAltitude
        updatedWaypoint.frequency = frequency.isEmpty ? nil : frequency
        updatedWaypoint.callSign = callSign.isEmpty ? nil : callSign
        updatedWaypoint.remarks = remarks
        updatedWaypoint.plannedGroundSpeed = parsedSpeed
        updatedWaypoint.windDirection = parsedDirection
        updatedWaypoint.windSpeed = parsedWindSpeed
        if stopAerodrome != nil { updatedWaypoint.stopover = stopover }
        // Moved off the aerodrome, navaid or reporting point it was (more than 100 m): the pilot's
        // own point now, so that point's ident no longer names it in the GPX. (6.0.1)
        if updatedWaypoint.pointKind != nil,
           CLLocation(latitude: lat, longitude: lon)
            .distance(from: CLLocation(latitude: waypoint.latitude, longitude: waypoint.longitude)) > 100 {
            updatedWaypoint.pointKind = .user
            updatedWaypoint.sourceId = nil
            updatedWaypoint.code = nil
            updatedWaypoint.aerodromeICAO = nil
            // No longer the aerodrome, so no longer its stop.
            updatedWaypoint.stopover = nil
        }

        onSave(updatedWaypoint)
        dismiss()
    }
}

// MARK: - Reporting point rows (6.0.1)

/// For a waypoint made from a reporting point: whose point it is ("LSGC Les Eplatures") and the ident
/// an OpenAIP remark gives it ("ELESE"), labelled unofficial. The only place the ident shows. Nothing
/// for any other waypoint.
struct WaypointReportingPointRows: View {
    let waypoint: FlightPlanWaypoint
    let tint: Color

    var body: some View {
        if waypoint.pointKind == .vrp {
            let aerodrome = waypoint.sourceId.flatMap { ReportingPointCatalog.shared.aerodrome(forSourceId: $0) }
            SettingsValueRow(icon: "triangle", title: String(localized: "Reporting point"), tint: tint,
                             value: aerodrome?.displayLine ?? waypoint.aerodromeICAO ?? "—")
            if let code = waypoint.code, !code.isEmpty {
                SettingsValueRow(title: L10n.Nav.pointIdent, tint: tint, value: code)
            }
        }
    }
}

// MARK: - Mini Map Preview

struct MiniMapPreview: View {
    let coordinate: CLLocationCoordinate2D

    var body: some View {
        Map(position: .constant(.region(MKCoordinateRegion(
            center: coordinate,
            span: MKCoordinateSpan(latitudeDelta: 0.1, longitudeDelta: 0.1)
        ))), interactionModes: []) {
            Marker("", coordinate: coordinate)
                .tint(Color.aviationGold)
        }
    }
}

// MARK: - Coordinate Picker View

struct CoordinatePickerView: View {
    @Environment(\.dismiss) var dismiss
    @Environment(AppState.self) private var appState
    /// The downloaded charts, for the one chart policy ("Force ICAO chart", offline). (6.7.0)
    @EnvironmentObject var offlineMapManager: OfflineMapManager

    let initialCoordinate: CLLocationCoordinate2D
    let onSelect: (CLLocationCoordinate2D) -> Void

    /// The picker's own camera, as every map keeps it (`AeroMapView`). (6.7.0)
    @StateObject private var mapState: SharedMapState
    @State private var isFollowingAircraft = false
    private var region: MKCoordinateRegion { mapState.region }
    /// The device's one chart, as every map has it since 6.5.0 (it was Apple's map here, whatever the others showed).
    private var selectedLayer: Binding<WaypointPickerMapLayer> {
        Binding(get: { WaypointPickerMapLayer(appState.navigationMapState.selectedLayer) },
                set: { appState.selectMapLayer($0.mapLayerType) })
    }

    init(initialCoordinate: CLLocationCoordinate2D, onSelect: @escaping (CLLocationCoordinate2D) -> Void) {
        self.initialCoordinate = initialCoordinate
        self.onSelect = onSelect
        let initialRegion = MKCoordinateRegion(
            center: initialCoordinate,
            span: MKCoordinateSpan(latitudeDelta: 0.2, longitudeDelta: 0.2)
        )
        _mapState = StateObject(wrappedValue: {
            let state = SharedMapState()
            state.region = initialRegion
            state.cameraDistance = 30_000   // about the 0.2° span, which the map then fits
            return state
        }())
    }

    var body: some View {
        NavigationStack {
            ZStack {
                // The one map every surface draws with, the chart only. (6.7.0)
                let policy = ChartPolicy.current(settings: appState.settings, offline: offlineMapManager)
                AeroMapView(
                    layerType: policy.layer(for: appState.navigationMapState.selectedLayer.shown(over: region)),
                    mapState: mapState,
                    currentLocation: nil,
                    gpsTrack: [],
                    isFollowingAircraft: $isFollowingAircraft,
                    forceICAOLayer: policy.forceICAO,
                    isStrictOfflineMode: policy.strictOffline,
                    hasSegelflugCache: policy.segelflugCache,
                    features: .picker
                )
                .ignoresSafeArea()

                // Crosshair
                VStack {
                    Spacer()
                    HStack {
                        Spacer()
                        Image(systemName: "plus")
                            .scaledFont(size: 30, weight: .light, relativeTo: .largeTitle)
                            .foregroundColor(.aviationGold)
                            .shadow(color: .black, radius: 2)
                        Spacer()
                    }
                    Spacer()
                }

                // Layer selector at top-right
                VStack {
                    HStack {
                        Spacer()
                        Picker(L10n.Nav.layer, selection: selectedLayer) {
                            ForEach(WaypointPickerMapLayer.allCases) { layer in
                                Label(layer.title, systemImage: layer.icon)
                                    .tag(layer)
                            }
                        }
                        .pickerStyle(.menu)
                        .padding(8)
                        .background(Color.panelBackground.opacity(0.9))
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                        .padding()
                    }
                    Spacer()
                }

                // Coordinate display
                VStack {
                    Spacer()

                    VStack(spacing: 8) {
                        Text(L10n.Nav.selectedCoordinates)
                            .scaledFont(size: 12, relativeTo: .caption)
                            .foregroundColor(.secondaryText)

                        HStack(spacing: 16) {
                            VStack {
                                Text("LAT")
                                    .scaledFont(size: 10, relativeTo: .caption2)
                                    .foregroundColor(.dimText)
                                Text(String(format: "%.6f", region.center.latitude))
                                    .scaledFont(size: 14, weight: .medium, design: .monospaced, relativeTo: .subheadline)
                            }

                            VStack {
                                Text("LON")
                                    .scaledFont(size: 10, relativeTo: .caption2)
                                    .foregroundColor(.dimText)
                                Text(String(format: "%.6f", region.center.longitude))
                                    .scaledFont(size: 14, weight: .medium, design: .monospaced, relativeTo: .subheadline)
                            }
                        }

                        Button(action: {
                            onSelect(region.center)
                            dismiss()
                        }) {
                            Text(L10n.Nav.useThisLocation)
                                .scaledFont(size: 16, weight: .semibold, relativeTo: .body)
                                .foregroundColor(.black)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 12)
                                .background(
                                    RoundedRectangle(cornerRadius: 10)
                                        .fill(Color.aviationGold)
                                )
                        }
                    }
                    .padding()
                    .background(Color.panelBackground.opacity(0.95))
                    .clipShape(RoundedRectangle(cornerRadius: 12))
                    .padding()
                }
            }
            .navigationTitle(L10n.Nav.selectLocation)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(L10n.Button.cancel) { dismiss() }
                }
            }
        }
        .preferredColorScheme(.dark)
    }
}

// MARK: - Preview

#Preview {
    WaypointEditorSheet(
        waypoint: FlightPlanWaypoint(
            name: "LSZQ",
            coordinate: CLLocationCoordinate2D(latitude: 47.1, longitude: 7.1),
            altitude: 5000
        ),
        aircraftType: "WT9",
        onSave: { _ in },
        onDelete: { }
    )
}

/// Alert shown when a waypoint's coordinates or altitude are rejected. (SEC-C20)
///
/// Extracted into a `ViewModifier` purely for compile time: `WaypointEditorSheet`'s body is a long
/// modifier chain that the Swift type-checker could not resolve within its budget once one more
/// `.alert` was appended inline.
private struct InvalidValueAlert: ViewModifier {
    @Binding var isPresented: Bool
    let message: String

    func body(content: Content) -> some View {
        content.alert(L10n.Nav.invalidValueTitle, isPresented: $isPresented) {
            Button(L10n.Subscription.ok, role: .cancel) {}
        } message: {
            Text(message)
        }
    }
}

/// The latitude or the longitude of a waypoint. A tap selects the figure, so what is typed replaces it, as in the mass
/// and balance boxes; a second tap places the cursor. (device check of 6.11.2, w2-2)
///
/// The keyboard with digits and punctuation: an iPhone's number pad has no minus, so a longitude west of Greenwich or
/// a latitude south of the equator couldn't be typed. (walk of 6.11.2)
private struct CoordinateField: View {
    let label: String
    let placeholder: String
    @Binding var text: String
    let identifier: String
    @FocusState private var focused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label)
                .scaledFont(size: 11, relativeTo: .caption2)
                .foregroundColor(.secondaryText)
            TextField(placeholder, text: $text)
                .keyboardType(.numbersAndPunctuation)
                .autocorrectionDisabled()
                .scaledFont(size: 14, design: .monospaced, relativeTo: .subheadline)
                .foregroundColor(.primaryText)
                .focused($focused)
                .selectsFigure(whenFocused: focused, keepingSign: true)
                .onChange(of: text) { _, new in text = CoordinateEntry.withOneSign(new) }
                .accessibilityLabel(label)
                .accessibilityIdentifier(identifier)
        }
    }
}

/// A latitude or a longitude as typed: "46.5" or "46,5". A French-region keyboard's decimal pad has a comma and no
/// dot, so "46,5" read as nothing: Done refused "invalid coordinates", and the map picker opened at 47, 7. The
/// fuel, fee, cost, mass and plan boxes already took the comma. (review ST11-40)
enum CoordinateEntry {
    /// "--1.55" as "-1.55": a coordinate typed or pasted with its own minus after the one the box kept. Any dash in
    /// front counts as the minus: the keyboard can turn two typed in a row into one long dash.
    static func withOneSign(_ text: String) -> String {
        let figure = text.drop { "-\u{2212}\u{2013}\u{2014}".contains($0) }
        return figure.count == text.count ? text : "-" + figure
    }

    static func degrees(_ text: String) -> Double? {
        let cleaned = text.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ",", with: ".")
        guard !cleaned.isEmpty, let value = Double(cleaned), value.isFinite else { return nil }
        return value
    }
}
