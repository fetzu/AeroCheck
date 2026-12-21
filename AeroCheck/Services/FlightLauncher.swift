import CoreLocation
import Foundation

/// The single, shared flight-start sequence used by **every** entry point — the home-screen
/// START / START CIRCUITS buttons, the home-screen widget, and `aerocheck://start-flight` deep
/// links. Centralising it guarantees each launch resolves the checklist, loads airport data,
/// configures the flight-event detector, passes the safety guards, and only then begins GPS
/// tracking. A widget- or deep-link-launched flight therefore can never be missing its checklist
/// (ARCH-01) or its GPS track (UX-08), nor silently overwrite a running flight (UX-06), start an
/// unowned premium aircraft (UX-07), or record nothing because location was denied (UX-13).
@MainActor
struct FlightLauncher {
    let appState: AppState
    let locationManager: LocationManager
    let aircraftDataService: AircraftDataService
    let airportDataService: AirportDataService
    let flightEventDetector: FlightEventDetector
    let flightPlanManager: FlightPlanManager
    /// Optional so the guard sequence above stays independent of the Flight Thread feature: a launch
    /// with no manager behaves exactly as it always did. Used only AFTER a successful start, never
    /// as a condition of one — linking a followed flight is a consequence of departing, not a
    /// permission to depart. (v5.x)
    var threadManager: FlightThreadManager?
    /// Whether a dry run is under way: no real flight starts under its Cockpit (the widget, a link). (6.4.0)
    var isDryRunning: @MainActor () -> Bool = { DryRunCenter.shared.isRunning }

    /// The outcome of a launch attempt, so a caller can present the right follow-up.
    enum Outcome: Equatable {
        case started
        case blockedActiveFlight        // a flight is already running (UX-06)
        case blockedUnowned             // premium aircraft not owned → present paywall (UX-07)
        case blockedChecklistUnresolved // premium checklist failed to load (ARCH-01)
        case blockedLocationDenied      // location off, no companion fix: the pilot is asked (UX-13, 6.3.2)
        case blockedAcquiringGPS        // permitted but no usable fix yet — transient, retry (shared-GPS)
    }

    /// Pure guard evaluation, factored out so each branch is unit-testable without real services.
    /// The order defines which block wins when several conditions hold at once: an active flight
    /// first (never overwrite), then ownership (so an unowned aircraft shows the paywall rather
    /// than a misleading "checklist not ready"), then checklist resolution, then location/GPS.
    ///
    /// `hasOwnFix` / `hasPeerFix` are whether THIS device, or a connected companion, currently has a
    /// usable GPS fix. The shared-GPS guard requires at least one before starting, so a flight never
    /// begins blind — and so a GPS-less device (e.g. a Wi-Fi iPad) can still launch off a companion's
    /// GPS. They default to "own fix present, no peer", the pre-shared-GPS assumption. (shared-GPS)
    ///
    /// `startsWithoutLocation` is the pilot's answer to "Location is off": fly anyway, the checklists
    /// without a position. Location off was a dead end until 6.3.2, which left the checklists out of
    /// reach of anyone who had said no; App Review asks for a way on (guideline 5.1.1(iv)).
    static func evaluate(isFlightActive: Bool,
                         isOwned: Bool,
                         isChecklistResolved: Bool,
                         authorization: CLAuthorizationStatus,
                         hasOwnFix: Bool = true,
                         hasPeerFix: Bool = false,
                         startsWithoutLocation: Bool = false) -> Outcome {
        if isFlightActive { return .blockedActiveFlight }
        if !isOwned { return .blockedUnowned }
        if !isChecklistResolved { return .blockedChecklistUnresolved }

        // Own location denied/restricted: the flight can still run off a companion's borrowed GPS. With
        // neither own nor peer fix it records nothing, so it only starts once the pilot has said so.
        // (UX-13, extended for shared-GPS; 6.3.2)
        if authorization == .denied || authorization == .restricted {
            return hasPeerFix || startsWithoutLocation ? .started : .blockedLocationDenied
        }

        // Permission granted or still to be asked: require at least one usable fix before starting so the
        // flight never begins blind (option b). While permission is still `.notDetermined` the prompt
        // hasn't been answered, so a fix can't exist yet — defer to startTracking (which requests it)
        // rather than nag "Acquiring GPS…".
        if hasOwnFix || hasPeerFix { return .started }
        if authorization == .notDetermined { return .started }
        return .blockedAcquiringGPS
    }

    /// How long a start waits for GPS that was not running to give a fix, before it says so.
    static let gpsWarmUp: Duration = .seconds(5)

    /// Whether `condition` holds within `limit`, looked at every 100 ms: true as soon as it does.
    static func waitFor(upTo limit: Duration, _ condition: () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + limit
        while !condition() {
            guard ContinuousClock.now < deadline else { return false }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return true
    }

    /// Resolve the checklist, run the guards, start the flight, and begin GPS tracking.
    /// Returns the outcome; side effects (paywall request / error alert) are set on `appState`.
    /// `followedFlightId` is set when the pilot pressed START FLIGHT inside a followed flight, which
    /// names it exactly. Every other entry point leaves it nil and relies on the armed plan.
    /// `withoutLocation` is set only by the "Location is off" alert, replaying a start it held.
    @discardableResult
    func begin(circuitMode: Bool, followedFlightId: UUID? = nil, unplanned: Bool = false,
               withoutLocation: Bool = false) async -> Outcome {
        // UX-06: never overwrite a running flight. Checked first so we don't reload the active
        // checklist out from under a flight already in progress. Nor start one during a dry run. (6.4.0)
        guard !appState.isFlightActive, !isDryRunning() else { return .blockedActiveFlight }
        // A pilot who never planned a flight: here, and not after the start, over the checklist. (6.9.0)
        await FirstFlightPermissions.shared.askBeforeStart()

        // UX-07: refuse an unowned premium aircraft up-front, and say why: AéroCheck Pro isn't active
        // (never bought, or lapsed). The alert offers the plans and a restore; it used to open the
        // paywall with no word of explanation, or fail later as "check your connection".
        // (on-device review #4, point 1)
        guard isSelectedAircraftOwned else {
            appState.flightStartNeedsPro = selectedRegistration ?? ""
            return .blockedUnowned
        }

        // Resolve the checklist for the current selection (premium, or a language-specific
        // bundled checklist). This is the load every entry point previously skipped (UX-08/11).
        await appState.loadRemoteChecklistIfNeeded(aircraftDataService: aircraftDataService)

        // ARCH-01: a premium aircraft whose checklist failed to load must not start — it would
        // otherwise present an empty or wrong checklist.
        guard appState.isPremiumChecklistResolved else {
            // The load says which: the server (or this device) says Pro isn't active, or the
            // checklist couldn't be reached and there's no copy here.
            if aircraftDataService.checklistUnavailableReason == .proNotActive {
                appState.flightStartNeedsPro = selectedRegistration ?? ""
            } else {
                appState.flightStartError = L10n.Alert.checklistUnreachable(selectedRegistration ?? "")
            }
            return .blockedChecklistUnresolved
        }

        // Airport data backs the FREQ panel and automatic flight-event detection.
        await airportDataService.ensureLoaded()

        // Configure the event detector with this aircraft's speeds before tracking starts.
        configureFlightEventDetector()

        // UX-13 + shared-GPS: the flight needs a usable GPS fix to record anything — its own device fix,
        // or a companion's borrowed over Wi-Fi Aware. The first three guards have already passed, so
        // evaluate() here reduces to the location/GPS decision.
        let authorization = locationManager.authorizationStatus
        // GPS that isn't running yet gets a moment to come up before the start is refused. Today warms it
        // up when it appears, but leaving a map stops it again (`stopLocationUpdates`), and on the iPad,
        // where Today stays on screen after a flight, nothing started it again: the first START FLIGHT
        // almost always bounced off "Waiting for a GPS fix" and the second, a moment later, went through.
        // (6.1.0 device check)
        if authorization == .authorizedWhenInUse || authorization == .authorizedAlways,
           !locationManager.hasRecentUsableFix, !CompanionConnectivityManager.shared.hasUsablePeerFix {
            locationManager.startLocationUpdates()
            _ = await Self.waitFor(upTo: Self.gpsWarmUp) { [locationManager] in
                locationManager.hasRecentUsableFix || CompanionConnectivityManager.shared.hasUsablePeerFix
            }
        }
        // Use the lenient start-fix check (valid position + GPS active), NOT ownFixIsLive's tight few-second
        // window — a stationary aircraft on the ramp stops producing fresh fixes but its position is valid.
        let hasOwnFix = locationManager.hasRecentUsableFix
        let hasPeerFix = CompanionConnectivityManager.shared.hasUsablePeerFix
        // Re-read rather than passing `false`: the entry guard ran BEFORE two suspension points
        // (the checklist fetch and `ensureLoaded`), so a second launch that started during either
        // one is already running by now. Hardcoding false here let both callers through, and the
        // second `startFlight` would replace `currentFlight` and orphan the first. (review F5)
        switch FlightLauncher.evaluate(isFlightActive: appState.isFlightActive, isOwned: true,
                                       isChecklistResolved: true,
                                       authorization: authorization, hasOwnFix: hasOwnFix, hasPeerFix: hasPeerFix,
                                       startsWithoutLocation: withoutLocation) {
        case .blockedActiveFlight:
            return .blockedActiveFlight
        case .blockedLocationDenied:
            // Not a refusal: the pilot chooses between flying without a position and Settings, and the
            // same start is replayed if they fly. (6.3.2)
            appState.flightStartWithoutLocation = LocationOffFlightStart(
                circuitMode: circuitMode, followedFlightId: followedFlightId, unplanned: unplanned)
            return .blockedLocationDenied
        case .blockedAcquiringGPS:
            // Transient: permission is granted but no fix has locked yet. Kick the GPS pipeline (no-op if
            // already running) so a fix arrives, tell the pilot to retry, and don't start a blind flight.
            locationManager.startLocationUpdates()
            // If companion mode is on, also make sure the link is being set up, so a GPS-less master can
            // pull a peer fix to retry with. (shared-GPS)
            if appState.settings.enableCompanionMode {
                CompanionConnectivityManager.shared.autoConnectIfReady()
            }
            appState.flightStartError = L10n.Alert.acquiringGPS
            return .blockedAcquiringGPS
        default:
            // .started: proceed. A `.notDetermined` defer also lands here (startTracking prompts), and
            // so does a flight without location, whose tracking waits for a permission that may come
            // mid-flight (`LocationManager.startTracking`).
            break
        }

        // A flight plan applies to a normal flight only, not to circuit training — and not to a
        // flight the pilot deliberately started WITHOUT their plan. `unplanned` has to be here and
        // not only on `AppState.flightIsUnplanned`: leaving the plan attached lets `threadToAttach`
        // resolve the followed thread BY PLAN, and `threadToCloseOut`'s first branch then matches it
        // by `flightId` — closing out the very flight the pilot stepped around, which is the guard
        // on the third branch being bypassed rather than applied. (cumulative review F1)
        let flightPlanId = (circuitMode || unplanned) ? nil : flightPlanManager.activeFlightPlan?.id
        appState.startFlight(
            withAircraft: appState.settings.defaultAirplane,
            aircraftRegistration: selectedRegistration,
            aircraftType: selectedAircraftType,
            checklistVersion: selectedVersion,
            flightPlanId: flightPlanId,
            circuitMode: circuitMode,
            unplanned: unplanned
        )

        // startFlight() is the authoritative guard and may still have refused the start (e.g. a
        // race on the unresolved-checklist state). Only begin tracking if it actually started.
        guard appState.isFlightActive else { return .blockedChecklistUnresolved }

        // The flight is real: tell the followed flight it is under way, so it shows FLY rather than
        // sitting in PREPARE until landing, and stops offering to start a flight already running.
        // Only ever on an exact signal — see `threadToAttach`. (v5.x)
        var followed: FlightThread?
        if let threadManager, let startedFlightId = appState.currentFlight?.id,
           let threadId = threadManager.threadToAttach(explicitThreadId: followedFlightId,
                                                       planId: flightPlanId) {
            // Read before it is attached: the sheet kept is the one of the flight being prepared.
            followed = threadManager.thread(withId: threadId)
            threadManager.attachFlight(startedFlightId, toThreadId: threadId)
        }
        // The mass and balance sheet as it stands, kept with the flight. Never asked for and never
        // a condition of the start: a flight with no sheet starts the same. (6.11.0, m12 and m13)
        if let registration = appState.currentFlight?.aircraftRegistration, !registration.isEmpty,
           let record = MassBalanceFlight.record(
               thread: followed, registration: registration,
               shipped: aircraftDataService.massBalance(forRegistration: registration),
               setup: appState.settings.massBalance[registration],
               plan: flightPlanId.flatMap { id in flightPlanManager.flightPlans.first { $0.id == id } }) {
            appState.keepMassBalance(record)
            // That load has flown: for the aircraft's own sheet and the next flight it is last time's
            // load from now on, whatever the day. (the author's d7, review UX11-07)
            var setup = appState.settings.massBalance[registration]
            setup.markLoadFlown(at: FlightClock.now)
            if setup != appState.settings.massBalance[registration] {
                appState.settings.massBalance[registration] = setup
                appState.saveSettings()
            }
        }

        locationManager.startTracking(
            appState: appState,
            interval: appState.settings.gpsRecordingInterval,
            airportDataService: airportDataService,
            flightEventDetector: flightEventDetector,
            flightPlanManager: flightPlanManager,
            activeChecklist: appState.activeChecklist
        )
        // The day's bulletin before the wheels turn, kept for the flight (6.9.0).
        Task { await ActivationService.shared.refreshIfNeeded(force: true) }
        // The NOTAMs too, the last time before the air: the aerodrome card reads this copy. Still on the ground here.
        let route = RouteDataCalculator.countries(crossing: flightPlanManager.activeFlightPlan?.waypoints.map(\.coordinate) ?? [])
        Task { await NotamService.shared.refreshIfNeeded(countries: route, onGround: true) }
        return .started
    }

    // MARK: - Selection helpers

    /// Metadata for the currently selected remote aircraft (nil for a bundled selection or when
    /// the aircraft list hasn't loaded yet).
    private var selectedRemoteMetadata: RemoteAircraftMetadata? {
        guard let remoteId = appState.settings.selectedRemoteAircraftId else { return nil }
        return aircraftDataService.availableAircraft.first(where: { $0.id == remoteId })
    }

    /// Whether the selected aircraft can be flown. Bundled aircraft always can. A premium aircraft
    /// can while AéroCheck Pro is active on both sides (`AircraftDataService.canFly`); if the
    /// metadata hasn't loaded yet we allow the start to proceed and let the checklist-resolution
    /// guard decide. (UX-07; on-device review #4, point 1)
    private var isSelectedAircraftOwned: Bool {
        guard appState.settings.selectedRemoteAircraftId != nil else { return true }
        guard let meta = selectedRemoteMetadata else { return true }
        return aircraftDataService.canFly(meta)
    }

    private var selectedRegistration: String? {
        selectedRemoteMetadata?.registration ?? appState.settings.selectedAircraft.registration
    }

    private var selectedAircraftType: String? {
        selectedRemoteMetadata?.aircraftType ?? appState.settings.selectedAircraft.rawValue
    }

    private var selectedVersion: String? {
        selectedRemoteMetadata?.version ?? appState.settings.selectedAircraft.checklistVersion
    }

    /// Configure the flight-event detector with the current aircraft's speed data.
    private func configureFlightEventDetector() {
        let checklist = appState.activeChecklist
        flightEventDetector.configure(speeds: checklist.speeds, stallSpeed: checklist.stallSpeed)
    }
}

/// A START FLIGHT held by `FlightLauncher` because location is off for the app, kept so the "Location
/// is off" alert can replay it exactly if the pilot flies without a position. (6.3.2)
struct LocationOffFlightStart: Equatable {
    let circuitMode: Bool
    let followedFlightId: UUID?
    let unplanned: Bool
}

/// END FLIGHT's sequence: the track's times, the aerodromes, the plan flown settled and let go, the flight into
/// the logbook, its followed flight into close-out (or the circuits' light close-out offered), and the
/// post-flight reconciliation. The Cockpit's END FLIGHT runs it, and the dry run's story on its way to a later
/// part, on its world's objects. (6.4.0: moved from `FlightView.performEndFlight`, unchanged.)
@MainActor
struct FlightEnder {
    let appState: AppState
    let locationManager: LocationManager
    let airportDataService: AirportDataService
    let flightPlanManager: FlightPlanManager
    let threadManager: FlightThreadManager

    func end() {
        let endedFlightId = appState.currentFlight?.id
        let checklist = appState.activeChecklist
        locationManager.stopTracking()
        // Block off, take-off and block on from the whole track, before the plan's times over
        // and the thread read them. (v5.2)
        appState.refineTimingFromTrack()
        // Then a departure or an arrival the live detection missed (or an arrival it left on an
        // earlier stop), from those measured positions, before the plan reads where it landed. (v6.1)
        appState.settleAerodromesAtEndOfFlight(nearestAerodrome: { airportDataService.aerodromeIdent(at: $0) })
        // The plan this flight flew gets its times (and, landed elsewhere, the diversion), is attached
        // to it and ends its activation. Only the plan the flight was started with: one left armed
        // through circuits or a flight started without it is left as it was, still armed. (v5.1, v6.0.1)
        // Its landings are counted against the home aerodrome: the airport data is loaded at flight start.
        let flownPlan = appState.currentFlight.flatMap { flight in
            flightPlanManager.settleFlownPlan(flight, takeoff: appState.lineUpTime, landing: appState.landingTime,
                                              landedAt: landedAerodrome(flight),
                                              landings: airportDataService.landingTally(
                                                for: flight, home: appState.settings.homeAerodromeIdent))
        }
        let plannedDestination = flownPlan?.waypoints.last?.name
        let landedDiversion = flownPlan?.diversion
        // v5.0.0: resolve the followed thread BEFORE the plan is deactivated — afterwards
        // there is no plan left to resolve it from. A flight with no thread resolves to nil
        // and nothing below changes, which is what "start a flight without a thread" means.
        // Circuits can be left or taken up in flight (6.3.0): the close-out goes by how the flight began,
        // the light circuits close-out by whether circuits were flown at the end of it.
        let wasCircuits = appState.isCircuitMode || appState.startedAsCircuits
        let closingThreadId = threadManager.threadToCloseOut(
            flightId: endedFlightId,
            planId: flightPlanManager.activeFlightPlan?.id,
            isCircuitMode: appState.startedAsCircuits,
            isUnplanned: appState.flightIsUnplanned
        )
        appState.endFlight(withFlightPlan: flownPlan)
        if flownPlan != nil { flightPlanManager.deactivateFlightPlan() }

        // Move the thread into close-out. This is what raises the open-flight-plan banner and
        // arms the reminder, so it must run after the flight is actually over.
        if let closingThreadId {
            // Landed elsewhere: the thread says so first, so the banner and the reminder name
            // the aerodrome the aircraft is actually at. (v5.1)
            if let landedDiversion, let plannedDestination {
                threadManager.recordLanding(threadId: closingThreadId, plannedIdent: plannedDestination,
                                            landedIdent: landedDiversion.ident,
                                            landedName: landedDiversion.name)
            }
            threadManager.beginCloseOut(threadId: closingThreadId, flightId: endedFlightId)
            // One landing fee task per aerodrome landed at, from the flight's own track. (6.11.0)
            if let endedFlightId, let flown = appState.flights.first(where: { $0.id == endedFlightId }) {
                let visits = LandingFeeLines.visits(for: flown) { latitude, longitude in
                    airportDataService.aerodromeIdent(at: CLLocationCoordinate2D(latitude: latitude, longitude: longitude))
                }
                threadManager.recordLandedAerodromes(threadId: closingThreadId, idents: visits.map(\.icao), plan: flownPlan)
            }
        } else if wasCircuits, let endedFlightId,
                  let flown = appState.flights.first(where: { $0.id == endedFlightId }) {
            // Circuits resolve to no thread by design — they cannot be planned. Offer the
            // light close-out rather than leaving the session with no logbook line. (v5.x)
            threadManager.offerCircuitCloseOut(
                flightId: endedFlightId,
                departureIdent: flown.departureAirportIdent,
                aircraftRegistration: flown.aircraftRegistration
            )
        }

        // Post-flight reconciliation (D2): re-segment the saved track offline and
        // build the review diff. Shown only when it would change EVENTS; a pure
        // block-time back-fill (additive) is applied without ceremony.
        if let endedFlightId,
           let flight = appState.flights.first(where: { $0.id == endedFlightId }) {
            let result = FlightReconciliation.analyze(
                flight: flight,
                speeds: checklist.speeds,
                stallSpeed: checklist.stallSpeed,
                nearbyAirports: { coordinate in
                    airportDataService.findNearestAirports(
                        to: coordinate, limit: 3, maxDistanceNm: 5.0,
                        types: AirportType.fixedWing
                    )
                }
            )
            if result.hasEventDiff {
                appState.pendingReconciliation = result
            } else {
                appState.backfillBlockTimes(result)
            }
        }
    }

    private func landedAerodrome(_ flight: Flight) -> TripPlanner.Aerodrome? {
        if let ident = flight.arrivalAirportIdent, let airport = airportDataService.findAirport(byIdent: ident) {
            return airportDataService.planningAerodrome(airport)
        }
        guard let last = flight.gpsTrack.last else { return nil }
        return airportDataService.nearestAirport(to: last.coordinate, maxDistanceNm: 3, types: AirportType.fixedWing)
            .map(airportDataService.planningAerodrome)
    }
}
