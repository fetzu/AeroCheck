import SwiftUI

/// Represents an aircraft option for selection in the carousel
enum AircraftOption: Identifiable, Hashable {
    case bundled(AircraftType)
    case remote(RemoteAircraftMetadata)

    var id: String {
        switch self {
        case .bundled(let aircraft):
            return "bundled-\(aircraft.rawValue)"
        case .remote(let metadata):
            return "remote-\(metadata.id)"
        }
    }

    var registration: String {
        switch self {
        case .bundled(let aircraft):
            return aircraft.registration
        case .remote(let metadata):
            return metadata.registration
        }
    }

    var modelName: String {
        switch self {
        case .bundled(let aircraft):
            return aircraft.shortModelName
        case .remote(let metadata):
            return metadata.shortModelName
        }
    }

    var version: String {
        switch self {
        case .bundled(let aircraft):
            return aircraft.checklistVersion
        case .remote(let metadata):
            return metadata.version
        }
    }

    /// Aircraft type identifier (e.g., "WT9", "PA28")
    var aircraftType: String {
        switch self {
        case .bundled(let aircraft):
            return aircraft.rawValue
        case .remote(let metadata):
            return metadata.aircraftType
        }
    }

    var isFree: Bool {
        switch self {
        case .bundled:
            return true
        case .remote(let metadata):
            return metadata.isFree
        }
    }

    var remoteId: String? {
        switch self {
        case .bundled:
            return nil
        case .remote(let metadata):
            return metadata.id
        }
    }

    var bundledType: AircraftType? {
        switch self {
        case .bundled(let aircraft):
            return aircraft
        case .remote:
            return nil
        }
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(id)
    }

    static func == (lhs: AircraftOption, rhs: AircraftOption) -> Bool {
        lhs.id == rhs.id
    }
}

extension AircraftOption {
    /// Every aircraft the pilot can fly, in the order they are offered: the bundled ones (never
    /// hidden), then each premium aircraft they have access to that isn't hidden in Settings, and the
    /// one they picked from Premium aircraft even if it is: the filter tidies the list, it doesn't
    /// forbid an aircraft (the author, 6 Nov 2026). The one list Today's aircraft menu and the Aircraft
    /// tab both show. (on-device review #1, G-06)
    ///
    /// `canFly` is `AircraftDataService.canFly`: Pro active on the server AND on this device. The
    /// default, the server's flag alone, is what the lists used before on-device review #4.
    static func flyable(remote: [RemoteAircraftMetadata], settings: AppSettings,
                        canFly: (RemoteAircraftMetadata) -> Bool = { $0.hasAccess }) -> [AircraftOption] {
        AircraftType.allCases.map { .bundled($0) }
            + remote
                .filter { canFly($0) && !$0.isBundled
                    && (settings.isAircraftVisible(aircraftId: $0.id, aeroclub: $0.aeroclub)
                        || settings.selectedRemoteAircraftId == $0.id) }
                .map { .remote($0) }
    }

    /// The selected premium aircraft when it can't be flown because AéroCheck Pro isn't active. It
    /// stays selected and is shown locked, rather than being swapped for the WT9 without a word:
    /// the pilot sees why, and can't start a flight with another aircraft's checklist by mistake.
    /// nil when the selection is flyable, bundled, or hidden in Settings (hiding is the pilot's
    /// choice, and moves the selection as before). (on-device review #4, point 1)
    static func lockedSelection(remote: [RemoteAircraftMetadata], settings: AppSettings,
                                canFly: (RemoteAircraftMetadata) -> Bool) -> RemoteAircraftMetadata? {
        guard let id = settings.selectedRemoteAircraftId,
              let meta = remote.first(where: { $0.id == id }),
              !meta.isBundled, !canFly(meta),
              settings.isAircraftVisible(aircraftId: meta.id, aeroclub: meta.aeroclub)
        else { return nil }
        return meta
    }

    /// Whether this is the aircraft the settings say the pilot flies.
    func isSelected(in settings: AppSettings) -> Bool {
        switch self {
        case .bundled(let type):
            return settings.selectedRemoteAircraftId == nil && settings.selectedAircraft == type
        case .remote(let metadata):
            return settings.selectedRemoteAircraftId == metadata.id
        }
    }

    /// What `AppState.selectAircraft(id:available:)` resolves this option from.
    var selectionToken: String {
        remoteId ?? bundledType?.rawValue ?? registration
    }

    var checklistLanguages: [String] {
        switch self {
        case .bundled(let type): return type.checklistLanguages
        case .remote(let metadata): return metadata.checklistLanguages
        }
    }
}

/// Home view - main screen when no flight is active
struct HomeView: View {
    @Environment(AppState.self) private var appState
    @EnvironmentObject var locationManager: LocationManager
    @EnvironmentObject var flightPlanManager: FlightPlanManager
    @EnvironmentObject var threadManager: FlightThreadManager
    @EnvironmentObject var aircraftDataService: AircraftDataService
    @EnvironmentObject var subscriptionManager: SubscriptionManager
    @EnvironmentObject var airportDataService: AirportDataService
    @EnvironmentObject var flightEventDetector: FlightEventDetector
    @EnvironmentObject var openAIPDataService: OpenAIPDataService
    @EnvironmentObject var dataStatusManager: DataStatusManager
    /// A dry run's Today (the story's Plan and Close out parts): START FLIGHT starts the dry run's flight, the
    /// Plan sheet opens on its route, its coach rings the controls. Nil for the app's own Today. (6.4.0)
    @Environment(\.dryRunSession) private var dryRunSession
    @State private var selectedAircraftIndex: Int = 0

    /// The thread being viewed. Presented as a cover in BOTH layouts (the `showFlightPlanning`
    /// precedent) rather than a rail overlay: the admin chapters are read sitting down, often on the
    /// phone, and they do not need the rail beside them. (v5.0.0)
    @State private var threadToOpen: UUID?
    /// True while a flight is being created, so a double-tap cannot make two. (review, concurrency)
    @State private var isCreatingFlight = false
    /// The flight being planned. Non-nil presents the one creation sheet. (v5.0.0)
    @State private var planningNewFlight: NewFlightIntent?
    /// The aircraft-request sheet, from the aircraft menu's "Not listed?". (6.3.0)
    @State private var sendingAircraftRequest = false
    /// The aircraft whose mass and balance is opened from Today, without a flight. (6.11.0)
    @State private var massBalanceRegistration: String?
    /// What START FLIGHT needs to ask before it departs. (v5.x)
    @State private var startPrompt: StartPrompt?

    /// The one question START FLIGHT may need answered first.
    ///
    /// There used to be a second case — "arm today's flight plan" — for a saved route that carried a
    /// date. Routes are timeless now, and a flight for today is the hero and arms its own route, so
    /// nothing is left to ask about. (device pass)
    private enum StartPrompt: Identifiable {
        /// A followed flight for today with pre-flight work still open.
        case outstanding(thread: FlightThread, remaining: Int)
        /// The route on the map belongs to a flight planned for another day (or not dated): starting
        /// would fly THAT flight now. (v6.0 review)
        case otherDayFlight(thread: FlightThread)
        /// Today's flight crosses a country where flights are prohibited (Belarus): asked first, as its page holds
        /// START a second (the author's v65-13, 23 Oct 2026). (6.5.0)
        case prohibited(thread: FlightThread, country: String)

        var id: String {
            switch self {
            case .outstanding(let thread, _): return "outstanding-\(thread.id)"
            case .otherDayFlight(let thread): return "other-day-\(thread.id)"
            case .prohibited(let thread, _): return "prohibited-\(thread.id)"
            }
        }
    }
    /// Non-rail (portrait / iPhone): the last-flight strip opens this flight's detail directly, so its
    /// back button returns to Home rather than the Flight Log list. (v4 UI/UX Revamp — feedback round 2)
    @State private var lastFlightForDetail: Flight? = nil

    /// Check if we're on a compact width device (iPhone)
    private func isCompactWidth(_ geometry: GeometryProxy) -> Bool {
        geometry.size.width < 600
    }

    /// Available aircraft options based on subscription status and visibility settings
    private var availableAircraft: [AircraftOption] {
        AircraftOption.flyable(remote: aircraftDataService.availableAircraft, settings: appState.settings,
                               canFly: aircraftDataService.canFly)
    }

    /// The selected aircraft, when AéroCheck Pro isn't active for it. (on-device review #4, point 1)
    private var lockedSelection: RemoteAircraftMetadata? {
        AircraftOption.lockedSelection(remote: aircraftDataService.availableAircraft, settings: appState.settings,
                                       canFly: aircraftDataService.canFly)
    }

    /// Currently selected aircraft option
    private var selectedAircraft: AircraftOption? {
        guard selectedAircraftIndex >= 0 && selectedAircraftIndex < availableAircraft.count else {
            return availableAircraft.first
        }
        return availableAircraft[selectedAircraftIndex]
    }

    var body: some View {
        GeometryReader { geometry in
            let isCompact = isCompactWidth(geometry)
            ZStack {
                Color.cockpitBackground.ignoresSafeArea()
                ScrollView {
                    todayColumn(isCompact: isCompact)
                        .frame(maxWidth: heroWidth)
                        .padding(.horizontal, isCompact ? 16 : 32)
                        .padding(.vertical, isCompact ? 12 : 24)
                        .frame(maxWidth: .infinity)
                }
            }
        }
        // Derived binding rather than `item:` — UUID is not Identifiable, and a retroactive
        // conformance on a stdlib type is not worth it for one presentation. (Same shape as
        // ContentView's reconciliation sheet.)
        .fullScreenCover(isPresented: Binding(
            get: { threadToOpen != nil },
            set: { if !$0 { threadToOpen = nil } }
        )) {
            if let id = threadToOpen {
                FlightThreadView(threadId: id,
                                 onClose: { threadToOpen = nil },
                                 onStartFlight: { circuits in
                                     threadToOpen = nil
                                     // Through `launch`, not `beginFlight`. The hero's button armed
                                     // the flight's route and this one did not, so a flight started
                                     // from its own screen flew with an empty map — the one place a
                                     // pilot has most reason to expect the route to be there.
                                     // Circuits still bypass it: they drop the plan by design.
                                     // (device pass)
                                     if circuits {
                                         beginFlight(circuitMode: true, followedFlightId: id)
                                     } else if let thread = threadManager.thread(withId: id) {
                                         launch(thread)
                                     } else {
                                         beginFlight(circuitMode: false, followedFlightId: id)
                                     }
                                 },
                                 onOpenLeg: { threadToOpen = $0 })
                    .environmentObject(threadManager)
                    .environmentObject(flightPlanManager)
                    .environment(\.dryRunSession, dryRunSession)
                    .dryRunCoachScreen(.flightPage)
            }
        }
        .sheet(isPresented: $sendingAircraftRequest) { AircraftRequestSheet() }
        // A check of the aircraft alone: no flight's load is read or written. (6.11.0, the author's m11)
        .sheet(isPresented: Binding(get: { massBalanceRegistration != nil },
                                    set: { if !$0 { massBalanceRegistration = nil } })) {
            if let registration = massBalanceRegistration {
                MassBalanceEntryView(registration: registration, onClose: { massBalanceRegistration = nil })
                    .environmentObject(aircraftDataService)
            }
        }
        #if DEBUG
        // The dry run's DEBUG autopilot, in place of a tap: Plan new flight, the flight's page. (6.4.0)
        .dryRunAutopilotTap { tap in
            guard dryRunSession != nil else { return }
            switch tap {
            case .open(.planSheet): beginPlanningNewFlight()
            case .open(.flightPage): threadToOpen = dryRunSession?.storyThread?.id
            default: break
            }
        }
        #endif
        // Derived binding rather than `item:` — NewFlightIntent is a value the sheet edits, and
        // presenting on `item:` would rebuild the sheet on every keystroke it reports back.
        .sheet(isPresented: Binding(
            get: { planningNewFlight != nil },
            set: { if !$0 { planningNewFlight = nil } }
        )) {
            if let seed = planningNewFlight {
                PlanNewFlightView(
                    intent: seed,
                    aircraft: availableAircraft,
                    savedRoutes: RouteLibrary.activeRoutes(flightPlanManager.flightPlans, threads: threadManager.threads),
                    homeAerodrome: appState.settings.homeAerodromeIdent,
                    // A dry run's: its route chosen, the flight due in ten minutes. (6.4.0)
                    preselectedRoute: dryRunSession?.setup.plan.flatMap { route in
                        flightPlanManager.flightPlans.first { $0.id == route.id }
                    },
                    onCreate: { planned in
                        planningNewFlight = nil
                        createFlight(planned)
                    },
                    onCancel: { planningNewFlight = nil }
                )
                .environment(\.dryRunSession, dryRunSession)
                .dryRunCoachScreen(.planSheet)
            }
        }
        // Last-flight detail opened straight from the Home strip (non-rail layouts) — its back button
        // returns to Home, not the Flight Log list. (v4 UI/UX Revamp — feedback round 2)
        .fullScreenCover(item: $lastFlightForDetail) { flight in
            NavigationStack {
                FlightDetailView(flight: flight)
                    .navigationTitle(flight.title)
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        // The same title, read as a route rather than as its glyphs. (v6.1)
                        ToolbarItem(placement: .principal) {
                            Text(flight.title)
                                .font(.aero(size: 17, weight: .bold))   // the bar's own title font
                                .foregroundColor(.primaryText)
                                .lineLimit(1)
                                .accessibilityLabel(flight.spokenTitle)
                                .accessibilityAddTraits(.isHeader)
                        }
                        ToolbarItem(placement: .topBarLeading) {
                            Button { lastFlightForDetail = nil } label: {
                                Image(systemName: "chevron.left")
                                    .fontWeight(.semibold)
                            }
                            .accessibilityLabel(L10n.Button.close)
                        }
                    }
            }
            .environment(appState)
            .environmentObject(flightPlanManager)
            .environmentObject(airportDataService)
            .environmentObject(openAIPDataService)
        }
        .onAppear {
            syncSelectedAircraftIndex()
            // Refresh the data-currency status: a download made during onboarding (or in the data hub)
            // happens without a scenePhase change, so the Home indicator would otherwise stay stale. (bug)
            dataStatusManager.recompute()
            // Warm up GPS on the pre-flight screen so the FIRST flight-start tap already has a fix and
            // doesn't bounce off "Acquiring GPS…". No-op until authorized (startTracking still prompts).
            // (v4.1 — fixes the systematic first-try GPS warning)
            if locationManager.authorizationStatus == .authorizedWhenInUse
                || locationManager.authorizationStatus == .authorizedAlways {
                locationManager.startWarmUp()
            }
        }
        .onChange(of: aircraftDataService.availableAircraft) { _, _ in
            syncSelectedAircraftIndex()
        }
        .onChange(of: subscriptionManager.subscriptionStatus) { oldValue, newValue in
            // Re-fetch aircraft list when subscription becomes active to fix race condition
            // where the initial fetch completed before the server-side subscription was verified
            if newValue.isSubscribed && !oldValue.isSubscribed {
                Task {
                    // Bounded retry: the server entitlement write can lag the StoreKit confirmation, so
                    // a single fetch may still come back locked. (premium reliability)
                    await aircraftDataService.refetchUntilPremiumUnlocked()
                }
            }
        }
        .onChange(of: aircraftDataService.checklistUpdateCount) { _, _ in
            // A checklist was updated in the background - reload active checklist if needed
            Task {
                await appState.loadRemoteChecklistIfNeeded(aircraftDataService: aircraftDataService)
            }
        }
        .onChange(of: selectedAircraftIndex) { _, newIndex in
            updateAppStateAircraft(index: newIndex)
        }
        // The aircraft is chosen in the Aircraft tab now; follow it. (v6.0 · P1)
        .onChange(of: appState.settings.selectedRemoteAircraftId) { _, _ in syncSelectedAircraftIndex() }
        .onChange(of: appState.settings.selectedAircraft) { _, _ in syncSelectedAircraftIndex() }
        .onChange(of: appState.settings.hiddenAircraftIds) { _, _ in
            dropHiddenSelection()
            syncSelectedAircraftIndex()
        }
        .onChange(of: appState.settings.hiddenAeroclubs) { _, _ in
            dropHiddenSelection()
            syncSelectedAircraftIndex()
        }
    }

    /// Hiding the selected aircraft in Settings moves the selection, as it always did. Picking a hidden one doesn't get
    /// here: only a change of the filter does.
    private func dropHiddenSelection() {
        guard let id = appState.settings.selectedRemoteAircraftId,
              let meta = aircraftDataService.availableAircraft.first(where: { $0.id == id }),
              !appState.settings.isAircraftVisible(aircraftId: meta.id, aeroclub: meta.aeroclub) else { return }
        appState.settings.selectedRemoteAircraftId = nil
        appState.saveSettings()
    }

    /// Sync the selected index with the current app state aircraft selection
    private func syncSelectedAircraftIndex() {
        let aircraft = availableAircraft

        // Find the index of the currently selected aircraft in app state
        if let remoteId = appState.settings.selectedRemoteAircraftId {
            // Remote aircraft selected
            if let index = aircraft.firstIndex(where: { $0.remoteId == remoteId }) {
                if selectedAircraftIndex != index {
                    selectedAircraftIndex = index
                }
                return
            }
            // Locked (Pro not active): keep it selected, Today and the Aircraft tab show why.
            if lockedSelection != nil { return }
            // Selected remote aircraft is hidden - fall back to first available (bundled)
            if !aircraft.isEmpty {
                selectedAircraftIndex = 0
                // Update app state to clear the hidden selection
                appState.settings.selectedRemoteAircraftId = nil
                appState.saveSettings()
            }
            return
        }

        // Bundled aircraft selected
        let bundledType = appState.settings.selectedAircraft
        if let index = aircraft.firstIndex(where: { $0.bundledType == bundledType }) {
            if selectedAircraftIndex != index {
                selectedAircraftIndex = index
            }
        }
    }

    /// Update app state when user swipes to a different aircraft
    private func updateAppStateAircraft(index: Int) {
        guard index >= 0 && index < availableAircraft.count else { return }

        let option = availableAircraft[index]
        // Delegate the actual selection to AppState's shared selector so every entry point
        // (carousel, deep link, widget) resolves aircraft the same way. (Task 3, step 1)
        guard appState.selectAircraft(id: option.selectionToken, available: aircraftDataService.availableAircraft) else { return }

        // For a remote aircraft, pre-load the checklist in the background so the item count and
        // speed reference are ready before the flight starts.
        if option.remoteId != nil {
            Task {
                await appState.loadRemoteChecklistIfNeeded(aircraftDataService: aircraftDataService)
            }
        }
    }
    
    private var startPromptTitle: String {
        switch startPrompt {
        case .outstanding: return L10n.Home.outstandingTitle
        case .otherDayFlight: return L10n.Home.otherDayTitle
        case .prohibited(_, let country): return L10n.Thread.prohibitedTitle(OpenAIPConfig.countryName(for: country))
        case nil: return ""
        }
    }

    // MARK: - Today (v6.0 · P1, A2)
    //
    // The same slots in the same places every day, filled or showing their empty state: the flight
    // you are preparing, START, the two other ways to fly, then the aircraft and the last flight.
    // Home used to change shape with the state of your flights: three layouts, START in three places
    // (520, 572 and 695 pt on an iPad in portrait) under two labels, and "Plan new flight" only when
    // nothing was planned. Muscle memory can't form around a button that moves.

    private func todayColumn(isCompact: Bool) -> some View {
        VStack(alignment: .leading, spacing: isCompact ? 14 : 20) {
            brandHeader(isCompact: isCompact)
                .padding(.bottom, isCompact ? 4 : 8)
            sectionLabel(L10n.Ground.nextFlight, isCompact: isCompact)
            nextFlightSlot(isCompact: isCompact)
            startFlightButton(isCompact: isCompact)
            HStack(spacing: isCompact ? 10 : 14) {
                // Always offered: circuits are how a student flies most. It used to hide behind a
                // setting. (v6.0 · P7)
                circuitsButton(isCompact: isCompact)
                // A flight is planned: the other way is to fly without it. Nothing planned: plan one.
                if heroFlight != nil {
                    unplannedButton(isCompact: isCompact)
                } else {
                    planFlightButton(isCompact: isCompact)
                        .coachTarget(.planNewFlight)
                }
            }
            // After the 6.8.0 onboarding, the dry run among its rows; never in a dry run's own Today.
            if dryRunSession == nil {
                GettingStartedCard(isCompact: isCompact)
            }
            sectionLabel(L10n.Ground.recent, isCompact: isCompact)
                .padding(.top, isCompact ? 4 : 8)
            aircraftStrip(fillsHeight: false)
            lastFlightStrip(fillsHeight: false)
            // Only a route already on the map is shown here, so the badge states it, in the green and
            // the words of Plan › Routes' "On the map". It said SHOW ON MAP, the action already taken.
            // (found by the 6.0 manual)
            if heroFlight == nil, homeThread == nil, let active = flightPlanManager.activeFlightPlan {
                flightPlanStripCard(title: planRoute(active),
                                    detail: armedDetail(active),
                                    accent: .aviationGreen,
                                    badge: L10n.Nav.activeFlightPlan.uppercased(),
                                    showsRail: false,
                                    fillsHeight: false)
            }
        }
    }

    private func sectionLabel(_ text: String, isCompact: Bool) -> some View {
        Text(text.uppercased())
            .scaledFont(size: isCompact ? 12 : 14, weight: .semibold, relativeTo: .caption)
            .tracking(1)
            .foregroundColor(.secondaryText)
            .accessibilityAddTraits(.isHeader)
    }

    /// Today's flight, else the flight being followed (or closed out), else an offer to plan one. A
    /// leg of a trip shows the trip: its legs, where the pilot is in it, what is next. (6.1 · M3)
    @ViewBuilder
    private func nextFlightSlot(isCompact: Bool) -> some View {
        if let flight = heroFlight {
            if let trip = tripOverview(for: flight) {
                tripCard(trip, leg: flight, isCompact: isCompact)
            } else {
                flightHeroCard(flight, isCompact: isCompact)
                    .coachTarget(.flightCard)
            }
        } else if let thread = homeThread {
            VStack(spacing: 10) {
                if let trip = tripOverview(for: thread) {
                    tripCard(trip, leg: thread, isCompact: isCompact)
                } else {
                    flightThreadStripCard(thread, fillsHeight: false)
                        .coachTarget(.flightCard)
                }
                // Landed elsewhere: the flight page's offer, on Today too, under the close-out (6.6.0, t2 A).
                landedElsewhereOffer(thread)
            }
        } else {
            planNewFlightStripCard(fillsHeight: false)
                .coachTarget(.planNewFlight)
        }
    }

    @ViewBuilder
    private func landedElsewhereOffer(_ thread: FlightThread) -> some View {
        if let landed = thread.landedElsewhere, !landed.offerDismissed, !landed.continued {
            LandedElsewhereOffer(
                landed: landed,
                laterLegs: FlightCreator.laterLegs(after: thread.id, threads: threadManager)
                    .map { L10n.Trip.cancelConfirmLeg($0.number, $0.leg.displayName) },
                onContinue: {
                    _ = FlightCreator.continueAfterDiversion(from: thread.id, plans: flightPlanManager,
                                                             threads: threadManager, airports: airportDataService)
                },
                onFinish: { cancelling in
                    FlightCreator.finishHere(thread.id, cancellingLaterLegs: cancelling, plans: flightPlanManager,
                                             threads: threadManager,
                                             logbookPlanIds: Set(appState.flights.compactMap(\.flightPlanId)))
                },
                skip: FlightCreator.skippableLegs(afterLanding: thread.id, threads: threadManager, plans: flightPlanManager)
                    .map { ($0.number, $0.stop) },
                onSkip: {
                    FlightCreator.skipStop(afterLanding: thread.id, plans: flightPlanManager, threads: threadManager,
                                           logbookPlanIds: Set(appState.flights.compactMap(\.flightPlanId)))
                })
        }
        if let plans = thread.skippedStop?.filedPlanToCancel {
            SkippedPlanReminder(plans: plans) {
                threadManager.recordSkippedStop(thread.skippedStop.map { SkippedStop(ident: $0.ident) }, threadId: thread.id)
            }
        }
    }

    /// START, always here. It starts today's flight when there is one (asking first if its preparation
    /// isn't finished), a flight with the selected aircraft otherwise. For a trip's leg it names the
    /// leg, under the action: "LEG 1 · LSZQ → LSGE". (6.1 · M3)
    private func startFlightButton(isCompact: Bool) -> some View {
        let label = StartFlightLabel.make(hero: heroFlight, trip: heroFlight.flatMap(tripOverview(for:)))
        return Button(action: startFlight) {
            VStack(spacing: 2) {
                HStack(spacing: isCompact ? 10 : 14) {
                    Image(systemName: "play.fill")
                        .scaledFont(size: isCompact ? 20 : 26, relativeTo: .title2)
                    Text(label.title)
                        .scaledFont(size: isCompact ? 20 : 26, weight: .bold, relativeTo: .title2)
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                }
                if let leg = label.leg {
                    Text(leg)
                        .scaledFont(size: isCompact ? 12 : 14, weight: .bold, design: .monospaced, relativeTo: .caption)
                        .tracking(0.6)
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                        .opacity(0.8)
                }
            }
            .frame(maxWidth: .infinity)
            .frame(height: isCompact ? 56 : 76)
        }
        .buttonStyle(PrimaryButtonStyle(color: .aviationGreen))
        .accessibilityIdentifier("home.startFlight")
        .accessibilityLabel([label.title, label.leg].compactMap { $0 }.joined(separator: ", "))
        .accessibilityHint(heroFlight?.displayName ?? "")
        // On the button, so the iPad's popover points at START, not at the flight card 250 pt above it.
        // (review UX11-53)
        .confirmationDialog(
            startPromptTitle,
            isPresented: Binding(
                get: { startPrompt != nil },
                set: { if !$0 { startPrompt = nil } }
            ),
            titleVisibility: .visible
        ) {
            switch startPrompt {
            case .outstanding(let thread, _):
                // "Start anyway" is not a warning to be dismissed — an outstanding item may be a
                // briefing nobody did, so the pilot gets a way to go and look before departing.
                Button(L10n.Home.reviewFlightFirst) {
                    let id = thread.id
                    startPrompt = nil
                    threadToOpen = id
                }
                Button(L10n.Home.startAnyway) {
                    startPrompt = nil
                    launch(thread)
                }
                Button(L10n.Button.cancel, role: .cancel) { startPrompt = nil }

            case .prohibited(let thread, _):
                Button(L10n.Home.reviewFlightFirst) {
                    let id = thread.id
                    startPrompt = nil
                    threadToOpen = id
                }
                Button(L10n.Home.startAnyway, role: .destructive) {
                    startPrompt = nil
                    launch(thread)
                }
                Button(L10n.Button.cancel, role: .cancel) { startPrompt = nil }

            case .otherDayFlight(let thread):
                Button(L10n.Home.flyItNow) {
                    startPrompt = nil
                    launch(thread)
                }
                Button(L10n.Home.startSeparateFlight) {
                    startPrompt = nil
                    startUnplannedFlight()
                }
                Button(L10n.Button.cancel, role: .cancel) { startPrompt = nil }

            case nil:
                EmptyView()
            }
        } message: {
            switch startPrompt {
            case .outstanding(let thread, _):
                Text(outstandingMessage(thread))
            case .prohibited:
                Text(L10n.Thread.prohibitedHint)
            case .otherDayFlight(let thread):
                if let departure = thread.scheduledDeparture {
                    Text(L10n.Home.otherDayMessage(
                        thread.displayName,
                        departure.formatted(.dateTime.weekday(.abbreviated).day().month(.abbreviated).hour().minute())))
                } else {
                    Text(L10n.Home.undatedMessage(thread.displayName))
                }
            case nil:
                EmptyView()
            }
        }
    }

    /// What is still open on a flight, by name, for START's question. (review UX11-53)
    private func outstandingMessage(_ thread: FlightThread) -> String {
        FlightPageSummary.outstandingMessage(route: thread.displayName, items: summary(thread).items.map(\.words))
    }

    // MARK: - A trip on Today (6.1 · M3)

    /// The trip `thread` is a leg of, as Today shows it, with that leg in focus. Nil for a flight that
    /// is not in a trip, which keeps its own card.
    private func tripOverview(for thread: FlightThread) -> TripOverview? {
        guard thread.tripId != nil, let trip = threadManager.trip(forThreadId: thread.id) else { return nil }
        let plans = flightPlanManager.flightPlans
        return TripOverview(trip: trip, legs: threadManager.legs(of: trip), focus: thread.id) { leg in
            leg.flightPlanId.flatMap { id in plans.first { $0.id == id } }
        }
    }

    /// The trip card in the next-flight slot. Its own view, so Today's body stays small.
    private func tripCard(_ trip: TripOverview, leg: FlightThread, isCompact: Bool) -> some View {
        let isCloseOut = leg.state == .closeOut
        // The strip's colours: the flight plan still open after landing is red, close-out amber, a
        // flight in the air blue, the rest gold.
        let accent: Color = leg.hasOpenFlightPlan && isCloseOut ? .aviationRed
            : isCloseOut ? .aviationAmber
            : leg.state == .flying ? .altimeterBlue : .aviationGold
        return TodayTripCard(trip: trip,
                             line: heroDetail(summary(leg)),
                             when: tripWhen(leg, trip),
                             registration: leg.aircraftRegistration,
                             accent: accent,
                             isCompact: isCompact,
                             onOpen: { threadToOpen = leg.id })
    }

    /// The card's time: "TODAY 10:00", "TODAY ≈ 10:53" for a later leg, "WED 30 SEP 10:00", or the
    /// leg's state once it has left.
    private func tripWhen(_ leg: FlightThread, _ trip: TripOverview) -> String {
        if leg.state == .flying || leg.state == .closeOut { return threadBadge(leg).uppercased() }
        guard let focus = trip.focus, let departure = focus.departure else {
            return L10n.FlightsPage.notScheduled.uppercased()
        }
        let day = departure.formatted(.dateTime.weekday(.abbreviated).day().month(.abbreviated)).uppercased()
        if UpcomingOrder.isPassed(departure) {
            return L10n.FlightsPage.datePassed.uppercased() + " · " + day
        }
        let time = (focus.departureIsEstimate ? "≈ " : "") + departure.formatted(date: .omitted, time: .shortened)
        if Calendar.current.isDateInToday(departure) { return "\(L10n.Home.today.uppercased()) \(time)" }
        return "\(day) \(time)"
    }

    private func planFlightButton(isCompact: Bool) -> some View {
        Button { beginPlanningNewFlight() } label: {
            HStack(spacing: 8) {
                Image(systemName: "calendar.badge.plus")
                    .scaledFont(size: isCompact ? 13 : 15, relativeTo: .subheadline)
                Text(L10n.Flights.planNewFlight)
                    .scaledFont(size: isCompact ? 13 : 15, weight: .semibold, relativeTo: .subheadline)
                    .lineLimit(1)
                    .minimumScaleFactor(0.6)
            }
            .frame(maxWidth: .infinity)
            .frame(height: Self.shortcutLabelHeight)
        }
        .buttonStyle(SecondaryButtonStyle(color: .aviationGold, isLarge: false))
    }

    /// Today's flight: how ready it is and what is left. The whole card opens it; START is the button
    /// below, in the same place whether or not a flight is planned.
    private func flightHeroCard(_ thread: FlightThread, isCompact: Bool) -> some View {
        let summary = summary(thread)
        let progress = summary.page.progress
        let inFlight = thread.state == .flying
        let accent: Color = inFlight ? .altimeterBlue : .aviationGold

        return Button { threadToOpen = thread.id } label: {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 12) {
                    threadReadinessRing(progress: progress, accent: accent)
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 8) {
                            Text(inFlight ? L10n.Thread.stateFlying.uppercased() : heroWhen(thread))
                                .scaledFont(size: isCompact ? 11 : 14, weight: .bold, design: .monospaced, relativeTo: .caption2)
                                .foregroundColor(accent)
                                .padding(.horizontal, 6).padding(.vertical, 2)
                                .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(accent.opacity(0.55), lineWidth: 1))
                            if let registration = thread.aircraftRegistration, !registration.isEmpty {
                                Text(registration)
                                    .scaledFont(size: isCompact ? 12 : 15, design: .monospaced, relativeTo: .caption)
                                    .foregroundColor(.secondaryText)
                            }
                        }
                        Text(thread.displayName)
                            .scaledFont(size: isCompact ? 22 : 30, weight: .bold, design: .monospaced, relativeTo: .title2)
                            .foregroundColor(.primaryText)
                            .lineLimit(1)
                            .minimumScaleFactor(0.6)
                    }
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.right")
                        .scaledFont(size: isCompact ? 14 : 17, weight: .semibold, relativeTo: .body)
                        .foregroundColor(.dimText)
                }
                Text(heroDetail(summary))
                    .scaledFont(size: isCompact ? 13 : 16, relativeTo: .footnote)
                    .foregroundColor(.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
                    .multilineTextAlignment(.leading)
                // The mass and balance sheet's last state, once there is one to show. START never
                // asks and never blocks on it. (6.11.0, the author's m12)
                if !inFlight, let state = massBalanceState(thread), state != .notDone {
                    // Each language its own colon: French writes a space before it. (UX11-42)
                    Label(L10n.MassBalance.labelled(L10n.MassBalance.title,
                                                    MassBalanceWords.stateLine(state, yourFigures: massBalanceIsPilots(thread))),
                          systemImage: MassBalanceWords.stateSymbol(state))
                        .scaledFont(size: isCompact ? 13 : 16, weight: .semibold, relativeTo: .footnote)
                        .foregroundColor(state.tint)
                        .fixedSize(horizontal: false, vertical: true)
                        .multilineTextAlignment(.leading)
                        .accessibilityIdentifier("home.massBalance.state")
                }
            }
            .padding(isCompact ? 14 : 20)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 16)
                    .fill(Color.cardBackground)
                    .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(accent.opacity(0.45), lineWidth: 1))
                    .overlay(alignment: .leading) {
                        UnevenRoundedRectangle(topLeadingRadius: 16, bottomLeadingRadius: 16)
                            .fill(accent)
                            .frame(width: 4)
                    }
            )
        }
        .buttonStyle(.plain)
        .accessibilityHint(L10n.Home.reviewFlight)
    }

    // MARK: - Flight-first hero (v5.x)

    /// The flight that owns the hero slot: one you can start today, including one already in FLY.
    ///
    /// Today ONLY. A flight on Saturday is not what this screen is about on Tuesday, and it stays a
    /// strip. A flight awaiting close-out stays a strip too — the red banner above already carries
    /// the one piece of close-out that is urgent.
    private var heroFlight: FlightThread? { threadManager.startableFlightToday }

    private func heroWhen(_ thread: FlightThread) -> String {
        guard let departure = thread.scheduledDeparture else { return L10n.Home.today.uppercased() }
        return "\(L10n.Home.today.uppercased()) \(departure.formatted(date: .omitted, time: .shortened))"
    }

    /// The flight page's status line, its words and its count in blocks (f9 A): "4 left: weather, NOTAMs and airspace,
    /// the flight plan by 13:30, the border". (6.6.0)
    private func summary(_ thread: FlightThread) -> FlightPageSummary.Summary {
        FlightPageSummary.make(thread, trips: threadManager.trips, plans: flightPlanManager.flightPlans,
                               flights: appState.flights, currentFlight: appState.currentFlight,
                               registry: BriefingRegistryService.shared.registry)
    }

    private func massBalanceIsPilots(_ thread: FlightThread) -> Bool {
        guard let registration = thread.aircraftRegistration, !registration.isEmpty else { return false }
        return MassBalanceFlight.isPilotsFigures(for: thread, shipped: aircraftDataService.massBalance(forRegistration: registration),
                                                 setup: appState.settings.massBalance[registration])
    }

    private func massBalanceState(_ thread: FlightThread) -> MassBalanceFlightState? {
        guard let registration = thread.aircraftRegistration, !registration.isEmpty,
              thread.tasks.contains(where: { $0.key == .massAndBalance && $0.state != .notApplicable }) else { return nil }
        _ = aircraftDataService.massBalanceChangeCount
        return MassBalanceFlight.state(for: thread, shipped: aircraftDataService.massBalance(forRegistration: registration),
                                       setup: appState.settings.massBalance[registration],
                                       plan: thread.flightPlanId.flatMap { id in flightPlanManager.flightPlans.first { $0.id == id } })
    }

    private func heroDetail(_ summary: FlightPageSummary.Summary) -> String {
        switch summary.status {
        case .before where summary.status.isReady: return L10n.Home.readyToFly
        case .flying: return summary.title
        default: return summary.detail.isEmpty ? summary.title : summary.detail
        }
    }

    /// Label height for the shortcut row. Shorter than the hero's 46/52, and paired with the
    /// compact style metrics, so the whole row sits visibly lower than the hero's.
    private static let shortcutLabelHeight: CGFloat = 40

    /// Green with the play icon, like the hero's own button: this still STARTS A FLIGHT, and a grey
    /// button with no icon read as a settings row rather than a departure. It stays demoted by being
    /// an outline rather than a fill, by the opacity, and by the shorter row. (device pass)
    private func unplannedButton(isCompact: Bool) -> some View {
        Button(action: startUnplannedFlight) {
            HStack(spacing: 8) {
                Image(systemName: "play.fill")
                    .scaledFont(size: isCompact ? 12 : 13, relativeTo: .subheadline)
                Text(L10n.Home.flyWithoutAPlan)
                    .scaledFont(size: isCompact ? 13 : 14, weight: .semibold, relativeTo: .subheadline)
                    .lineLimit(1)
                    .minimumScaleFactor(0.6)
            }
            .frame(maxWidth: .infinity)
            .frame(height: Self.shortcutLabelHeight)
        }
        .buttonStyle(SecondaryButtonStyle(color: .aviationGreen, isLarge: false))
        .opacity(0.75)
        .accessibilityIdentifier("home.flyWithoutPlan")
    }

    private func circuitsButton(isCompact: Bool) -> some View {
        Button(action: startCircuits) {
            HStack(spacing: 6) {
                Image(systemName: "arrow.triangle.2.circlepath")
                    .scaledFont(size: 13, relativeTo: .subheadline)
                Text(L10n.Button.circuits)
                    .scaledFont(size: isCompact ? 12 : 13, weight: .semibold, relativeTo: .subheadline)
                    .lineLimit(1)
                    .minimumScaleFactor(0.6)
            }
            .frame(maxWidth: .infinity)
            .frame(height: Self.shortcutLabelHeight)
        }
        .buttonStyle(SecondaryButtonStyle(color: .aviationAmber, isLarge: false))
        .accessibilityIdentifier("home.circuits")
    }

    /// The aircraft, in the strip the flight vacated. Taps into the carousel's own screen.
    private func aircraftStrip(fillsHeight: Bool) -> some View {
        let option = selectedAircraft
        let locked = lockedSelection
        // A menu: switch aircraft right here, as the carousel used to allow, or go to its speeds and
        // details in the Aircraft tab. (on-device review #1, G-06)
        return Menu {
            ForEach(Array(availableAircraft.enumerated()), id: \.element.id) { index, candidate in
                Button {
                    // With a locked Pro aircraft selected, the index already points at the WT9 (the
                    // sync keeps it there), so setting it again changed nothing and `onChange` never
                    // fired: the one way out on Today did nothing. Select directly in that case.
                    // (v6.0 review)
                    if selectedAircraftIndex == index {
                        updateAppStateAircraft(index: index)
                    } else {
                        selectedAircraftIndex = index
                    }
                } label: {
                    Label("\(candidate.registration) · \(candidate.modelName)",
                          systemImage: candidate.isSelected(in: appState.settings) ? "checkmark" : "airplane")
                }
            }
            Divider()
            Button { appState.groundTab = .aircraft } label: {
                Label(L10n.Ground.aircraftDetails, systemImage: "speedometer")
            }
            // Not while Pro is not active for the selected aircraft: the sheet would be another aircraft's.
            if locked == nil, dryRunSession == nil {
                Button { massBalanceRegistration = option?.registration ?? appState.settings.selectedAircraft.registration } label: {
                    Label(L10n.MassBalance.title, systemImage: "scalemass")
                }
            }
            // Not from a dry run's Today: a request leaves the app. (6.4.0)
            if dryRunSession == nil {
                Button { sendingAircraftRequest = true } label: {
                    Label(L10n.AircraftRequests.menuItem, systemImage: "paperplane")
                }
            }
        } label: {
            HStack(spacing: 10) {
                Image(systemName: "airplane")
                    .scaledFont(size: 15, weight: .semibold, relativeTo: .subheadline)
                    .foregroundColor(.aviationGold)
                VStack(alignment: .leading, spacing: 2) {
                    Text(L10n.Nav.aircraft)
                        .scaledFont(size: 10, weight: .semibold, relativeTo: .caption2).tracking(0.5)
                        .foregroundColor(.dimText)
                    Text(locked?.registration ?? option?.registration ?? appState.settings.selectedAircraft.registration)
                        .scaledFont(size: 15, weight: .semibold, design: .monospaced, relativeTo: .subheadline)
                        .foregroundColor(.primaryText)
                        .lineLimit(1)
                }
                Spacer(minLength: 6)
                if locked != nil {
                    // Pro isn't active for the selected aircraft: say so where the pilot looks.
                    Label(L10n.Ground.proNotActiveShort, systemImage: "lock.fill")
                        .scaledFont(size: 11, weight: .semibold, relativeTo: .caption2)
                        .foregroundColor(.aviationAmber)
                        .lineLimit(1)
                } else {
                    Text(option?.modelName ?? appState.settings.selectedAircraft.modelName)
                        .scaledFont(size: 11, relativeTo: .caption2)
                        .foregroundColor(.dimText)
                        .lineLimit(1)
                }
                Image(systemName: "chevron.up.chevron.down")
                    .scaledFont(size: 13, weight: .semibold, relativeTo: .caption)
                    .foregroundColor(.dimText)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .homeStripHeight(fills: fillsHeight)
            .background(
                RoundedRectangle(cornerRadius: 12)
                    .fill(Color.cardBackground)
                    .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder((AmbientPalette.hairline ?? Color.white.opacity(0.06)), lineWidth: 1))
            )
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .accessibilityHint(L10n.Ground.switchAircraft)
    }

    /// Shared width for the hero card, the Start/Circuits line, and the last-flight strip. (v4 UI/UX Revamp)
    private var heroWidth: CGFloat { 620 }

    /// Brand mark for the portrait header (no gear — Settings lives in the tab bar now). (v4 UI/UX Revamp)
    private func brandHeader(isCompact: Bool) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: isCompact ? 6 : 10) {
                    Image(systemName: "airplane")
                        .scaledFont(size: isCompact ? 22 : 28, relativeTo: .title2)
                        .foregroundColor(.aviationGold)
                        .contentShape(Rectangle())
                        .onTapGesture(count: 5) { AmbientController.shared.engage() }
                    Text("AéroCheck")
                        .scaledFont(size: isCompact ? 20 : 26, weight: .bold, relativeTo: .title2)
                        .foregroundColor(.primaryText)
                        .tracking(isCompact ? 1 : 2)
                }
                Text(L10n.App.tagline)
                    .scaledFont(size: isCompact ? 10 : 12, relativeTo: .caption)
                    .foregroundColor(.secondaryText)
            }
            Spacer()
            // GPS + data-currency status for portrait / iPhone (landscape shows them in the rail foot). (v4 UI/UX Revamp)
            HStack(spacing: isCompact ? 8 : 12) {
                dataStatusIndicator(isCompact: isCompact)
                gpsStatusIndicator(isCompact: isCompact)
            }
        }
    }

    /// Compact "last flight" strip surfaced on the console — taps into the Flight Log. (v4 UI/UX Revamp)
    @ViewBuilder
    private func lastFlightStrip(fillsHeight: Bool) -> some View {
        if let last = appState.flights.max(by: { ($0.startTime ?? .distantPast) < ($1.startTime ?? .distantPast) }) {
            // iPad rail (landscape): open the 2-column Flight Log with this flight in the right pane.
            // Otherwise (portrait / iPhone): open its detail directly so back returns to Home, not the
            // Flight Log list. (v4 UI/UX Revamp — feedback round 2)
            Button {
                lastFlightForDetail = last
            } label: {
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 2) {
                        // The flight's own name rides on the label line, above the route, as in the
                        // Logbook row. (v6.1)
                        HStack(spacing: 4) {
                            Text(L10n.Home.lastFlight)
                                .scaledFont(size: 10, weight: .semibold, relativeTo: .caption2).tracking(0.5)
                                .foregroundColor(.dimText)
                                .layoutPriority(1)   // the name gives way first
                            if let eyebrow = last.titleEyebrow {
                                Text(verbatim: "· \(eyebrow)")
                                    .scaledFont(size: 10, relativeTo: .caption2)
                                    .foregroundColor(.dimText)
                            }
                        }
                        .lineLimit(1)
                        Text(last.title)
                            .scaledFont(size: 15, weight: .semibold, design: .monospaced, relativeTo: .subheadline)
                            .foregroundColor(.primaryText)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 6)
                    VStack(alignment: .trailing, spacing: 2) {
                        Text(last.formattedDuration)
                            .scaledFont(size: 15, weight: .bold, design: .monospaced, relativeTo: .subheadline)
                            .foregroundColor(.aviationGreen)
                        if let when = lastFlightWhen(last) {
                            Text(when).scaledFont(size: 11, relativeTo: .caption2).foregroundColor(.dimText)
                        }
                    }
                    Image(systemName: "chevron.right")
                        .scaledFont(size: 13, weight: .semibold, relativeTo: .caption)
                        .foregroundColor(.dimText)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 12)
                .homeStripHeight(fills: fillsHeight)
                .background(
                    RoundedRectangle(cornerRadius: 12)
                        .fill(Color.cardBackground)
                        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder((AmbientPalette.hairline ?? Color.white.opacity(0.06)), lineWidth: 1))
                )
            }
            .buttonStyle(.plain)
            .accessibilityLabel("\(L10n.Home.lastFlight), \(last.spokenTitleWithName), \(last.formattedDuration)")
        }
    }

    /// The teaching state, and the only door to following a flight that does not require already
    /// having a flight plan.
    private func planNewFlightStripCard(fillsHeight: Bool) -> some View {
        Button { beginPlanningNewFlight() } label: {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    Image(systemName: "calendar.badge.plus")
                        .scaledFont(size: 14, weight: .semibold, relativeTo: .subheadline)
                        .foregroundColor(.aviationGold)
                    Text(L10n.Flights.planNewFlight)
                        .scaledFont(size: 15, weight: .semibold, relativeTo: .subheadline)
                        .foregroundColor(.primaryText)
                    Spacer(minLength: 0)
                }
                Text(L10n.Flights.homeExplainer)
                    .scaledFont(size: 12, relativeTo: .caption)
                    .foregroundColor(.dimText)
                    .fixedSize(horizontal: false, vertical: true)
                    .multilineTextAlignment(.leading)
                if !flightPlanManager.flightPlans.isEmpty {
                    Text(L10n.Flights.savedPlans(flightPlanManager.flightPlans.count))
                        .scaledFont(size: 11, relativeTo: .caption2)
                        .foregroundColor(.secondaryText)
                }
            }
            .frame(maxWidth: .infinity, alignment: .topLeading)
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .background(
                RoundedRectangle(cornerRadius: 12)
                    .fill(Color.cardBackground)
                    .overlay(
                        RoundedRectangle(cornerRadius: 12)
                            .strokeBorder(Color.aviationGold.opacity(0.35), lineWidth: 1)
                    )
            )
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(L10n.Flights.planNewFlight). \(L10n.Flights.homeExplainer)")
    }

    /// Detail line for an armed plan, longest-first. `ViewThatFits` in the card picks one.
    ///
    /// Needed because the strip is NARROWER on iPad than on iPhone: landscape puts the last-flight and
    /// flight-plan strips side by side inside a 620 pt hero, so each gets ~300 pt, where an iPhone
    /// stacks them full-width. The big screen has less room here, not more.
    private func armedDetail(_ plan: FlightPlan) -> [String] {
        let waypoints = L10n.Home.flightPlanWaypointCount(plan.waypoints.count)
        // "NM" is an ICAO abbreviation and deliberately untranslated, like the rest of the app.
        let distance = plan.totalDistance > 0 ? "\(Int(plan.totalDistance.rounded())) NM" : nil
        let time = plan.totalEET > 0 ? formattedEET(plan.totalEET) : nil
        return [
            [waypoints, distance, time].compactMap { $0 }.joined(separator: " · "),
            [waypoints, distance].compactMap { $0 }.joined(separator: " · "),
            waypoints
        ]
    }

    private func formattedEET(_ interval: TimeInterval) -> String {
        let minutes = Int(interval / 60)
        return String(format: "%d:%02d", minutes / 60, minutes % 60)
    }

    /// The soonest flight plan whose planned departure falls today — surfaced on the strip so an
    /// imminent flight is one tap away instead of buried behind the generic list. (v4 UI/UX Revamp)

    /// `detail` is a longest-first list of candidate strings; the widest that fits is used. A single
    /// string is just a one-element list. `badge` and `showsRail` mark the armed state.
    private func flightPlanStripCard(title: String, detail: [String], accent: Color,
                                     badge: String? = nil, showsRail: Bool = false,
                                     fillsHeight: Bool = false) -> some View {
        // The route is under Plan › Routes: the strip used to open Plan at whatever section it was
        // last on, usually Flights, where the route isn't. (iPhone pass)
        Button {
            appState.pendingPlanSection = .routes
            appState.groundTab = .plan
        } label: {
            HStack(spacing: 10) {
                Image(systemName: "point.topleft.down.to.point.bottomright.curvepath")
                    .scaledFont(size: 17, relativeTo: .body)
                    .foregroundColor(accent)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(L10n.Home.flightPlan)
                            .scaledFont(size: 10, weight: .semibold, relativeTo: .caption2).tracking(0.5)
                            .foregroundColor(badge == nil ? .dimText : accent)
                        if let badge {
                            Text(badge)
                                .scaledFont(size: 8.5, weight: .bold, relativeTo: .caption2).tracking(0.8)
                                .foregroundColor(accent)
                                .padding(.horizontal, 5).padding(.vertical, 2)
                                .background(
                                    RoundedRectangle(cornerRadius: 3)
                                        .fill(accent.opacity(0.18))
                                        .overlay(RoundedRectangle(cornerRadius: 3)
                                            .strokeBorder(accent.opacity(0.55), lineWidth: 0.5))
                                )
                        }
                    }
                    HStack(spacing: 6) {
                        Text(title)
                            .scaledFont(size: 14, weight: .semibold, design: .monospaced, relativeTo: .subheadline)
                            .foregroundColor(.primaryText)
                            .lineLimit(1)
                        // Longest detail that fits. See `armedDetail` — the iPad's side-by-side strip
                        // is narrower than the iPhone's full-width one.
                        ViewThatFits(in: .horizontal) {
                            detailCandidate(detail, 0, prefix: "· ")
                            detailCandidate(detail, 1, prefix: "· ")
                            detailCandidate(detail, 2, prefix: "· ")
                        }
                    }
                }
                Spacer(minLength: 6)
                Image(systemName: "chevron.right")
                    .scaledFont(size: 13, weight: .semibold, relativeTo: .caption)
                    .foregroundColor(.dimText)
            }
            .padding(.leading, showsRail ? 11 : 14)
            .padding(.trailing, 14)
            .padding(.vertical, 12)
            .homeStripHeight(fills: fillsHeight)
            .background(
                RoundedRectangle(cornerRadius: 12)
                    .fill(Color.cardBackground)
                    .overlay(RoundedRectangle(cornerRadius: 12)
                        .strokeBorder(accent.opacity(showsRail ? 0.4 : 0.22), lineWidth: 1))
                    .overlay(alignment: .leading) {
                        if showsRail {
                            UnevenRoundedRectangle(topLeadingRadius: 12, bottomLeadingRadius: 12)
                                .fill(accent)
                                .frame(width: 3)
                        }
                    }
            )
        }
        .buttonStyle(.plain)
        .accessibilityLabel(
            [L10n.Home.flightPlan, badge, title, detail.first].compactMap { $0 }.joined(separator: ", ")
        )
        .accessibilityIdentifier("today.route")
    }

    /// Overload keeping the single-detail call sites unchanged.
    private func flightPlanStripCard(title: String, detail: String?, accent: Color,
                                     fillsHeight: Bool = false) -> some View {
        flightPlanStripCard(title: title, detail: [detail].compactMap { $0 }, accent: accent,
                            fillsHeight: fillsHeight)
    }

    // MARK: - Flight thread strip (v5.0.0)

    /// The thread Home advertises: close-out work first because it is already overdue (a filed flight
    /// plan may still be open), otherwise the next flight, in the order Plan › Flights lists them.
    /// It used to be the flight last created or opened: plan Saturday, then Wednesday, and Today
    /// showed Wednesday on Thursday. (v6.0 review)
    private var homeThread: FlightThread? {
        if let closing = threadManager.threadAwaitingCloseOut { return closing }
        let open = threadManager.threads.filter { !$0.isFinished }
        switch UpcomingOrder.entries(threads: open, trips: threadManager.trips).first {
        case .flight(let thread): return thread
        case .trip(let trip): return threadManager.legs(of: trip).first { !$0.isFinished && $0.state != .closeOut }
        case nil: return nil
        }
    }

    /// When the strip's flight is planned: "SAT 3 OCT 10:00", "TODAY 10:00", or that its day has gone.
    private func stripWhen(_ thread: FlightThread) -> String? {
        guard thread.state != .closeOut, let departure = thread.scheduledDeparture else { return nil }
        if UpcomingOrder.isPassed(departure) {
            return L10n.FlightsPage.datePassed.uppercased() + " · "
                + departure.formatted(.dateTime.weekday(.abbreviated).day().month(.abbreviated)).uppercased()
        }
        if Calendar.current.isDateInToday(departure) { return heroWhen(thread) }
        return departure.formatted(.dateTime.weekday(.abbreviated).day().month(.abbreviated).hour().minute()).uppercased()
    }

    /// Replaces the flight-plan strip while a flight is being followed: route, readiness, and the one
    /// thing to do next. Taps into the thread.
    private func flightThreadStripCard(_ thread: FlightThread, fillsHeight: Bool) -> some View {
        let isCloseOut = thread.state == .closeOut
        // Urgency belongs to an OPEN plan AFTER the flight, not before it. A filed plan sitting
        // there the day before departure is the normal state of a well-prepared flight; painting
        // Home red for it teaches the pilot to ignore the colour that matters after landing.
        let urgent = thread.hasOpenFlightPlan && isCloseOut
        let accent: Color = urgent ? .aviationRed : (isCloseOut ? .aviationAmber : .aviationGold)
        let progress = summary(thread).page.progress

        return Button { threadToOpen = thread.id } label: {
            HStack(spacing: 10) {
                threadReadinessRing(progress: progress, accent: accent)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(L10n.Thread.title)
                            .scaledFont(size: 10, weight: .semibold, relativeTo: .caption2).tracking(0.5)
                            .foregroundColor(accent)
                        Text(threadBadge(thread))
                            .scaledFont(size: 8.5, weight: .bold, relativeTo: .caption2).tracking(0.8)
                            .foregroundColor(accent)
                            .padding(.horizontal, 5).padding(.vertical, 2)
                            .background(
                                RoundedRectangle(cornerRadius: 3)
                                    .fill(accent.opacity(0.18))
                                    .overlay(RoundedRectangle(cornerRadius: 3)
                                        .strokeBorder(accent.opacity(0.55), lineWidth: 0.5))
                            )
                        if let when = stripWhen(thread) {
                            Text(when)
                                .scaledFont(size: 10, weight: .semibold, design: .monospaced, relativeTo: .caption2)
                                .foregroundColor(.secondaryText)
                                .lineLimit(1)
                        }
                    }
                    Text(thread.displayName)
                        .scaledFont(size: 14, weight: .semibold, design: .monospaced, relativeTo: .subheadline)
                        .foregroundColor(.primaryText)
                        .lineLimit(1)
                    // Same longest-first ladder as the plan strip: this card is narrower on iPad than
                    // on iPhone, so the next-task line has to be able to shrink.
                    ViewThatFits(in: .horizontal) {
                        detailCandidate(threadDetail(thread), 0)
                        detailCandidate(threadDetail(thread), 1)
                        detailCandidate(threadDetail(thread), 2)
                    }
                }
                Spacer(minLength: 6)
                Image(systemName: "chevron.right")
                    .scaledFont(size: 13, weight: .semibold, relativeTo: .caption)
                    .foregroundColor(.dimText)
            }
            .padding(.leading, 11)
            .padding(.trailing, 14)
            .padding(.vertical, 12)
            .homeStripHeight(fills: fillsHeight)
            .background(
                RoundedRectangle(cornerRadius: 12)
                    .fill(Color.cardBackground)
                    .overlay(RoundedRectangle(cornerRadius: 12)
                        .strokeBorder(accent.opacity(0.4), lineWidth: 1))
                    .overlay(alignment: .leading) {
                        UnevenRoundedRectangle(topLeadingRadius: 12, bottomLeadingRadius: 12)
                            .fill(accent)
                            .frame(width: 3)
                    }
            )
        }
        .buttonStyle(.plain)
        .accessibilityLabel(
            [L10n.Thread.title, threadBadge(thread), thread.displayName, threadDetail(thread).first]
                .compactMap { $0 }.joined(separator: ", ")
        )
    }

    private func threadReadinessRing(progress: (done: Int, total: Int), accent: Color) -> some View {
        let fraction = progress.total > 0 ? Double(progress.done) / Double(progress.total) : 0
        return ZStack {
            Circle().stroke(Color.white.opacity(0.12), lineWidth: 3)
            Circle()
                .trim(from: 0, to: fraction)
                .stroke(fraction >= 1 ? Color.aviationGreen : accent,
                        style: StrokeStyle(lineWidth: 3, lineCap: .round))
                .rotationEffect(.degrees(-90))
            Text("\(progress.done)/\(progress.total)")
                .scaledFont(size: 8.5, weight: .semibold, design: .monospaced, relativeTo: .caption2)
                .foregroundColor(.primaryText)
        }
        .frame(width: 32, height: 32)
        .accessibilityHidden(true)
    }

    private func threadBadge(_ thread: FlightThread) -> String {
        // Same rule as the accent: only shout about an open plan once the flight is over.
        if thread.hasOpenFlightPlan && thread.state == .closeOut {
            return L10n.Thread.openFlightPlanBanner
        }
        switch thread.state {
        case .planned:  return L10n.Thread.statePlanned
        case .ready:    return L10n.Thread.stateReady
        case .flying:   return L10n.Thread.stateFlying
        case .closeOut: return L10n.Thread.stateCloseOut
        case .done:     return L10n.Thread.stateDone
        }
    }

    /// One rung of a longest-first detail ladder, for `ViewThatFits`.
    ///
    /// `ViewThatFits` needs a STATIC child list. A `ForEach` inside it makes SwiftUI's size-fitting
    /// pass trap in `SizeFittingState.applyChildren` — and `ForEach(…, id: \.self)` over a ladder
    /// whose rungs can repeat (two identical "all done" lines; a plan with no distance or time yet,
    /// where all three rungs collapse to the waypoint count) hands it duplicate ids, which is the
    /// reliable way to hit that trap. Three fixed slots, each clamped to what the ladder actually
    /// has, keep the longest-first behaviour with no dynamic list and no duplicate identity.
    @ViewBuilder
    private func detailCandidate(_ candidates: [String], _ index: Int, prefix: String = "") -> some View {
        let text = candidates.isEmpty ? "" : candidates[min(index, candidates.count - 1)]
        Text(prefix + text)
            .scaledFont(size: 12, relativeTo: .caption)
            .foregroundColor(.dimText)
            .lineLimit(1)
            .fixedSize()
    }

    /// Longest-first detail candidates: the flight page's status line, then its count in blocks. (6.6.0, f9 A)
    private func threadDetail(_ thread: FlightThread) -> [String] {
        let summary = summary(thread)
        let progress = summary.page.progress
        guard summary.left > 0 else { return [L10n.Thread.allDone] }
        let count = L10n.Thread.readiness(progress.done, progress.total)
        return [summary.detail, L10n.FlightPage.leftCount(summary.left), count]
    }

    /// Departure → destination from a plan's first/last waypoint, else the plan name.
    private func planRoute(_ plan: FlightPlan) -> String {
        let names = plan.waypoints.map(\.name).filter { !$0.isEmpty }
        if names.count >= 2, let first = names.first, let last = names.last {
            return "\(first) → \(last)"
        }
        return plan.name.isEmpty ? (names.first ?? L10n.Nav.flightPlan) : plan.name
    }


    private func lastFlightWhen(_ flight: Flight) -> String? {
        guard let date = flight.startTime else { return nil }
        return L10n.Time.relative(date)
    }

    // MARK: - GPS Status Indicator

    /// Ambient data-currency dot beside GPS: quiet green when fresh, amber/red when stale; tap opens the
    /// Data & Storage hub. Per-state SF Symbols read the state without relying on colour. (v4.1.0)
    /// A small status chip — a tinted capsule with a state icon + short label, both in the state colour.
    /// Shared look for the Home GPS + data-currency indicators. (v4.1.0)
    private func statusChip(icon: String, label: String, tint: Color, isCompact: Bool) -> some View {
        HStack(spacing: isCompact ? 4 : 5) {
            Image(systemName: icon)
                .scaledFont(size: isCompact ? 10 : 11, weight: .semibold, relativeTo: .caption2)
            Text(label)
                .scaledFont(size: isCompact ? 11 : 12, weight: .medium, relativeTo: .caption)
                .lineLimit(1)
        }
        .foregroundColor(tint)
        .padding(.horizontal, isCompact ? 7 : 9)
        .padding(.vertical, isCompact ? 3 : 4)
        .background(Capsule().fill(tint.opacity(0.16)))
    }

    private func dataStatusIndicator(isCompact: Bool) -> some View {
        let health = dataStatusManager.overallHealth
        return Button {
            appState.pendingSettingsSection = .dataStorage
            appState.groundTab = .settings
        } label: {
            statusChip(icon: dataStatusIcon(health), label: dataStatusLabel(health),
                       tint: dataStatusColor(health), isCompact: isCompact)
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(L10n.DataStorage.title)
        .accessibilityValue(dataStatusAccessibilityValue(health))
        .accessibilityHint(L10n.DataStorage.subtitle)
    }

    private func dataStatusIcon(_ health: DataHealth) -> String {
        switch health {
        case .noData: return "externaldrive.badge.xmark"
        case .ok: return "checkmark.seal.fill"
        case .attention: return "exclamationmark.triangle.fill"
        case .urgent: return "exclamationmark.octagon.fill"
        }
    }

    private func dataStatusColor(_ health: DataHealth) -> Color {
        switch health {
        case .noData: return .secondaryText   // neutral grey — nothing downloaded
        case .ok: return .aviationGreen
        case .attention: return .aviationYellow
        case .urgent: return .aviationRed
        }
    }

    /// Short chip label. Only the "no data" case overrides the generic "Data" label — colour carries
    /// fresh/aging/stale, while "No data" replaces the previously-misleading green "OK". (v4.1.0)
    private func dataStatusLabel(_ health: DataHealth) -> String {
        switch health {
        case .noData: return L10n.DataStorage.statusNoData
        case .ok, .attention, .urgent: return L10n.DataStorage.homeLabel
        }
    }

    private func dataStatusAccessibilityValue(_ health: DataHealth) -> String {
        switch health {
        case .noData: return L10n.DataStorage.statusNoData
        case .ok: return L10n.DataStorage.statusFresh
        case .attention: return L10n.DataStorage.statusAging
        case .urgent: return L10n.DataStorage.statusStale
        }
    }

    private func gpsStatusIndicator(isCompact: Bool) -> some View {
        statusChip(icon: locationStatusIcon, label: locationStatusText,
                   tint: locationStatusColor, isCompact: isCompact)
    }
    
    // MARK: - Helpers

    private var locationStatusIcon: String {
        switch locationManager.authorizationStatus {
        case .authorizedWhenInUse, .authorizedAlways:
            return "location.fill"
        case .denied, .restricted:
            return "location.slash.fill"
        default:
            return "location"
        }
    }
    
    private var locationStatusColor: Color {
        switch locationManager.authorizationStatus {
        case .authorizedWhenInUse, .authorizedAlways:
            return .aviationGreen
        case .denied, .restricted:
            return .aviationRedText   // the chip's 12 pt text (review UX11-31)
        default:
            return .dimText
        }
    }
    
    private var locationStatusText: String {
        switch locationManager.authorizationStatus {
        case .authorizedWhenInUse, .authorizedAlways:
            return L10n.GPS.ready
        case .denied:
            return L10n.GPS.denied
        case .restricted:
            return L10n.GPS.restricted
        default:
            return L10n.GPS.notSet
        }
    }
    
    // MARK: - Planning a flight (v5.0.0)

    /// Open the one creation sheet, seeded from the aircraft already selected on this screen.
    /// `seed` is supplied by "Plan this again"; nil starts from scratch.
    private func beginPlanningNewFlight(_ seed: NewFlightIntent? = nil) {
        if let seed {
            planningNewFlight = seed
            return
        }
        let aircraft = lockedSelection.map { AircraftOption.remote($0) } ?? selectedAircraft
        planningNewFlight = NewFlightIntent(
            departureIdent: "",
            arrivalIdent: "",
            // A dry run's flight is due now, so START FLIGHT is offered on its page. (6.4.0)
            departureTime: dryRunSession == nil ? nil : FlightClock.now.addingTimeInterval(10 * 60),
            aircraftTypeId: aircraft?.aircraftType ?? appState.settings.selectedAircraft.rawValue,
            aircraftRegistration: aircraft?.registration ?? appState.settings.selectedAircraft.registration,
            aircraftModelName: aircraft?.modelName ?? appState.settings.selectedAircraft.modelName,
            kind: .crossCountry
        )
    }

    /// Turn what Plan new flight asked for into plans and the flights that follow them
    /// (`FlightCreator.create(_:)`, shared with the Flights tab).
    ///
    /// The airport layer is loaded on demand rather than at launch, so the creator awaits it before
    /// resolving idents — otherwise a flight created on a cold start would silently get no waypoints,
    /// and with no coordinates there is no country detection and therefore no customs, DABS or GAFOR.
    private func createFlight(_ planned: PlannedFlight) {
        // The creation awaits `ensureLoaded()` and the notification prompt, and the sheet stays
        // hit-testable through its dismissal animation — so a double-tap ran this body twice and
        // produced two plans and two threads, breaking the one-thread-per-plan invariant that
        // `thread(forPlanId:)` and close-out both depend on. (review, concurrency)
        guard !isCreatingFlight else { return }
        isCreatingFlight = true
        Task { @MainActor in
            defer { isCreatingFlight = false }
            threadToOpen = await FlightCreator.create(planned, plans: flightPlanManager,
                                                      threads: threadManager, airports: airportDataService)
        }
    }

    /// START FLIGHT.
    ///
    /// A followed flight for today is what this press is ABOUT, so it answers first — including one
    /// left in FLY, which is a session the pilot abandoned and is coming back to. Everything else
    /// departs straight away: there is no route to offer, because a route without a flight has no
    /// date and is not "today's".
    private func startFlight() {
        // A followed flight for today is what this press is ABOUT, so it answers first — including
        // one left in FLY, which is a session the pilot abandoned and is coming back to. Asking
        // about tomorrow's plan while today's flight sits half-flown was the confusing case.
        if let followed = threadManager.startableFlightToday {
            let briefing = ThreadBriefing(registry: BriefingRegistryService.shared.registry, countries: followed.countries ?? [])
            if let country = briefing.prohibited.first?.country {
                startPrompt = .prohibited(thread: followed, country: country)
                return
            }
            // Counted in blocks, as the flight's page and Today count (f9 A). (6.6.0)
            let remaining = summary(followed).left
            if remaining > 0 {
                startPrompt = .outstanding(thread: followed, remaining: remaining)
                return
            }
            launch(followed)
            return
        }
        // The route on the map may be a flight's own, for another day (one tap on "Show on map" in
        // its route editor arms it). Starting then attached THAT flight by its plan: Saturday's
        // flight went to FLY, lost its reminder and would close out with today's, with nothing on
        // Today to warn about it. Ask which flight this is. (v6.0 review)
        if let planId = flightPlanManager.activeFlightPlan?.id,
           let owner = threadManager.thread(forPlanId: planId),
           owner.state != .flying, owner.state != .closeOut {
            startPrompt = .otherDayFlight(thread: owner)
            return
        }
        beginFlight(circuitMode: false)
    }

    /// Depart on a followed flight: arm its route if it has one and nothing is armed yet, then start.
    ///
    /// Arming here is what the pilot means by pressing START FLIGHT on a flight they planned — the
    /// route, the leg timing and the waypoint sequencing are the reason they built it.
    private func launch(_ thread: FlightThread) {
        // The aircraft the flight was PLANNED with, not whatever the carousel was left on. Without
        // this the hero card names HB-PFA while the flight starts on the WT9's checklist, with the
        // WT9's speeds in the event detector, logged under the wrong registration — and the thread,
        // its mass & balance and its cost ledger all disagree with the flight. `selectAircraft`
        // resolves a registration and leaves the selection untouched if it cannot. (review F19)
        if let registration = thread.aircraftRegistration, !registration.isEmpty {
            _ = appState.selectAircraft(id: registration,
                                        available: aircraftDataService.availableAircraft)
        }
        if let planId = thread.flightPlanId,
           flightPlanManager.activeFlightPlan?.id != planId,
           let plan = flightPlanManager.flightPlans.first(where: { $0.id == planId }),
           !plan.waypoints.isEmpty {
            flightPlanManager.activateFlightPlan(plan)
        }
        // A planned circuits session is still circuits. Hardcoding false here started it as a
        // 16-phase cross-country from the hero while its own screen started it correctly, so one
        // thread produced two different flights depending on which button was pressed. (review F20)
        beginFlight(circuitMode: thread.profile == .local, followedFlightId: thread.id)
    }

    private func startCircuits() { beginFlight(circuitMode: true) }

    /// Unified flight-start path. Every entry point — these buttons, the widget, and deep links —
    /// goes through the shared `FlightLauncher`, which resolves the checklist, runs the ARCH-01 /
    /// entitlement / permission / active-flight guards, configures the event detector, starts the
    /// flight and begins GPS tracking in one place. (Task 2/3)
    /// The demoted shortcut: a flight that is deliberately not the one on the hero.
    private func startUnplannedFlight() { beginFlight(circuitMode: false, unplanned: true) }

    private func beginFlight(circuitMode: Bool, followedFlightId: UUID? = nil, unplanned: Bool = false) {
        // A dry run's Today starts the dry run's flight, never a real one (`FlightLauncher` refuses any during
        // a dry run). (6.4.0)
        if let dryRunSession {
            dryRunSession.startFlightFromGround()
            return
        }
        let launcher = FlightLauncher(
            appState: appState,
            locationManager: locationManager,
            aircraftDataService: aircraftDataService,
            airportDataService: airportDataService,
            flightEventDetector: flightEventDetector,
            flightPlanManager: flightPlanManager,
            threadManager: threadManager
        )
        Task { await launcher.begin(circuitMode: circuitMode, followedFlightId: followedFlightId, unplanned: unplanned) }
    }
}

// MARK: - A trip on Today (6.1 · M3)

/// Today's next-flight card when that flight is a leg of a trip: "Trip", how many legs, when, the
/// whole route, one chip per leg (the one in focus highlighted, the flown ones ticked) and what is
/// next. The whole card opens the leg in focus, as the single flight's card does; that page's own
/// leg strip goes to the others.
///
/// A struct rather than a HomeView helper: Today's body is already the next one nearest the device's
/// 1 MB main-thread stack, and a separate view keeps this tree out of it.
private struct TodayTripCard: View {
    let trip: TripOverview
    /// The focused leg's status line, as its page says it (f9 A). (6.6.0)
    let line: String
    let when: String
    let registration: String?
    let accent: Color
    let isCompact: Bool
    let onOpen: () -> Void

    var body: some View {
        Button(action: onOpen) {
            VStack(alignment: .leading, spacing: isCompact ? 10 : 12) {
                // The registration gives way first on a narrow card: the date is what tells trips apart.
                ViewThatFits(in: .horizontal) {
                    header(showsRegistration: true)
                    header(showsRegistration: false)
                }
                title
                FlowLayout(spacing: 8) {
                    ForEach(trip.legs) { leg in
                        chip(leg)
                    }
                }
                Text(line)
                    .scaledFont(size: isCompact ? 13 : 16, relativeTo: .footnote)
                    .foregroundColor(.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
                    .multilineTextAlignment(.leading)
            }
            .padding(isCompact ? 14 : 20)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 16)
                    .fill(Color.cardBackground)
                    .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(accent.opacity(0.45), lineWidth: 1))
                    .overlay(alignment: .leading) {
                        UnevenRoundedRectangle(topLeadingRadius: 16, bottomLeadingRadius: 16)
                            .fill(accent)
                            .frame(width: 4)
                    }
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityText)
        .accessibilityAddTraits(.isButton)
        .accessibilityHint(L10n.Home.reviewFlight)
    }

    private func header(showsRegistration: Bool) -> some View {
        HStack(spacing: 8) {
            Text(L10n.TripCard.kind)
                .scaledFont(size: isCompact ? 15 : 17, weight: .bold, relativeTo: .headline)
                .foregroundColor(accent)
            Text(L10n.Flights.legCount(trip.legCount).uppercased())
                .scaledFont(size: isCompact ? 11 : 12, weight: .bold, design: .monospaced, relativeTo: .caption2)
                .foregroundColor(accent)
                .padding(.horizontal, 6).padding(.vertical, 2)
                .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(accent.opacity(0.7), lineWidth: 1))
            Text(when)
                .scaledFont(size: isCompact ? 12 : 14, weight: .semibold, design: .monospaced, relativeTo: .caption)
                .foregroundColor(.secondaryText)
            Spacer(minLength: 4)
            if showsRegistration, let registration, !registration.isEmpty {
                Text(registration)
                    .scaledFont(size: isCompact ? 12 : 15, design: .monospaced, relativeTo: .caption)
                    .foregroundColor(.secondaryText)
            }
            Image(systemName: "chevron.right")
                .scaledFont(size: isCompact ? 14 : 17, weight: .semibold, relativeTo: .body)
                .foregroundColor(.dimText)
        }
        .lineLimit(1)
    }

    /// The whole route, or the trip's name with the route under it.
    @ViewBuilder
    private var title: some View {
        if let name = trip.name {
            VStack(alignment: .leading, spacing: 2) {
                Text(name)
                    .scaledFont(size: isCompact ? 20 : 26, weight: .bold, relativeTo: .title2)
                    .foregroundColor(.primaryText)
                    .lineLimit(2)
                Text(trip.chain)
                    .scaledFont(size: isCompact ? 13 : 15, design: .monospaced, relativeTo: .subheadline)
                    .foregroundColor(.secondaryText)
                    .lineLimit(2)
            }
        } else {
            Text(trip.chain)
                .scaledFont(size: isCompact ? 20 : 26, weight: .bold, design: .monospaced, relativeTo: .title2)
                .foregroundColor(.primaryText)
                .lineLimit(2)
                .minimumScaleFactor(0.7)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    /// "1 LSZQ → LSGE 10:00": the leg in focus in the card's colour, a flown leg ticked. Sized so
    /// three legs sit on one line in the iPad's 620 pt column; more wrap.
    private func chip(_ leg: TripOverview.Leg) -> some View {
        let isFocus = leg.id == trip.focusId
        return HStack(spacing: 6) {
            Text("\(leg.number)")
                .scaledFont(size: isCompact ? 12 : 13, weight: .bold, design: .monospaced, relativeTo: .caption)
                .foregroundColor(accent)
            Text(leg.route)
                .scaledFont(size: isCompact ? 12 : 13, weight: isFocus ? .bold : .regular, design: .monospaced, relativeTo: .caption)
                .foregroundColor(isFocus ? .primaryText : .secondaryText)
            if leg.isFlown {
                Image(systemName: "checkmark")
                    .scaledFont(size: isCompact ? 11 : 12, weight: .bold, relativeTo: .caption)
                    .foregroundColor(.aviationGreen)
            } else if let time = chipTime(leg) {
                Text(time)
                    .scaledFont(size: isCompact ? 12 : 13, design: .monospaced, relativeTo: .caption)
                    .foregroundColor(.dimText)
            }
        }
        .lineLimit(1)
        .padding(.horizontal, isCompact ? 10 : 9)
        .padding(.vertical, 6)
        .background(Capsule().fill(isFocus ? accent.opacity(0.16) : Color.cockpitBackground))
        .overlay(Capsule().strokeBorder(isFocus ? accent.opacity(0.6) : Color.clear, lineWidth: 1))
    }

    private func chipTime(_ leg: TripOverview.Leg) -> String? {
        guard let departure = leg.departure else { return nil }
        return (leg.departureIsEstimate ? "≈ " : "") + departure.formatted(date: .omitted, time: .shortened)
    }

    /// One sentence, in reading order: the chips are read as legs, not as a row of numbers.
    private var accessibilityText: String {
        var parts = [L10n.TripCard.kind, L10n.Flights.legCount(trip.legCount), when]
        if let name = trip.name { parts.append(name) }
        for leg in trip.legs {
            var line = L10n.Flights.legOf(leg.number, trip.legCount) + ", " + leg.route
            if leg.isFlown {
                line += ", " + L10n.TripCard.flown
            } else if let time = chipTime(leg) {
                line += ", " + time
            }
            if leg.id == trip.focusId, !leg.isFlown { line += ", " + L10n.TripCard.nextLeg }
            parts.append(line)
        }
        parts.append(line)
        return parts.joined(separator: ". ")
    }
}

// MARK: - Preview

#Preview {
    let subManager = SubscriptionManager()
    return HomeView()
        .environment(AppState())
        .environmentObject(LocationManager())
        .environmentObject(OfflineMapManager())
        .environmentObject(FlightPlanManager())
        .environmentObject(AircraftDataService(subscriptionManager: subManager))
        .environmentObject(subManager)
        .environmentObject(DataStatusManager(providers: [], networkMonitor: NetworkMonitor(stub: .disconnected)))
}

// MARK: - Home strip sizing

private extension View {
    /// Make a Home activity strip fill the height its row was given.
    ///
    /// A `Grid` equalises the CELL, not the card drawn inside it: without this the shorter card's
    /// rounded rectangle keeps its own intrinsic height and floats, centred, in a taller cell — which
    /// looks exactly like the mismatch a Grid was supposed to remove. The frame has to sit BEFORE the
    /// `.background`, so the background paints behind the stretched bounds rather than the content's.
    ///
    /// Off in the stacked layout, where the strips are in a scroll view with no height to fill.
    func homeStripHeight(fills: Bool) -> some View {
        frame(maxWidth: .infinity, maxHeight: fills ? .infinity : nil)
    }
}
