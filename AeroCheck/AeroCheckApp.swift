import SwiftUI
import UIKit

/// Registers the notification delegate before launch finishes.
///
/// It used to be set from the root view's `.task`, i.e. after first render. The close-flight-plan
/// action is non-foreground (`options: []`), so tapping it from the lock screen wakes the app in the
/// background with no scene — the `.task` never ran, the delegate was never assigned, and the
/// pilot's "Mark flight plan closed" was silently discarded on the one reminder with a
/// search-and-rescue consequence. Apple's contract is that the delegate exists before launch
/// finishes, and only an app delegate can promise that. (review F17)
final class AeroCheckAppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        NotificationService.shared.configure()
        // iOS's daily battery and hang reports, kept on the device for Developer options. (6.10.0)
        MetricReports.shared.start()
        // Exports a previous run staged and never got to remove (a crash, a kill with a share sheet
        // open), and the loose ones older builds left in tmp/. No sheet is open yet. (S9-06)
        let launchedAt = Date()
        Task.detached(priority: .utility) { ExportStaging.sweep(before: launchedAt) }
        return true
    }

    /// Quit from the app switcher while running (in flight, it runs in the background for GPS): the
    /// Live Activity would otherwise stay on the Lock Screen with its clock ticking, for a flight
    /// nothing records any more. (Live Activities, 6.0)
    func applicationWillTerminate(_ application: UIApplication) {
        FlightActivityController.shared.endAllBeforeTermination()
    }
}

/// Main application entry point
@main
struct AeroCheckApp: App {
    @UIApplicationDelegateAdaptor(AeroCheckAppDelegate.self) private var appDelegate
    @State private var appState = AppState()
    @StateObject private var locationManager = LocationManager()
    @StateObject private var offlineMapManager: OfflineMapManager
    @StateObject private var windDataService = WindDataService()
    @StateObject private var aviationWeatherService = AviationWeatherService()
    @StateObject private var windsAloftService: WindsAloftService
    @StateObject private var flightPlanManager = FlightPlanManager()
    /// The admin bracket around a flight — planning, preparation and close-out. (v5.0.0)
    @StateObject private var flightThreadManager = FlightThreadManager()
    @StateObject private var watchConnectivityManager = WatchConnectivityManager.shared
    @StateObject private var companionConnectivityManager = CompanionConnectivityManager.shared
    @StateObject private var subscriptionManager: SubscriptionManager
    @StateObject private var aircraftDataService: AircraftDataService
    @StateObject private var airportDataService: AirportDataService
    @StateObject private var openAIPCacheManager: OpenAIPCacheManager
    @StateObject private var openAIPNavaidDataService: OpenAIPNavaidDataService
    @StateObject private var openAIPDataService: OpenAIPDataService
    @StateObject private var flightEventDetector = FlightEventDetector()
    /// The dry run under way, if any (6.4.0).
    @StateObject private var dryRunCenter = DryRunCenter.shared
    /// Network reachability (Wi-Fi vs cellular, Low Data Mode) for data-refresh decisions. (v4.1.0 Data Freshness)
    @StateObject private var networkMonitor: NetworkMonitor
    /// The single data-freshness "brain": aggregates per-source DataSets → ambient Home-dot health. (v4.1.0 Data Freshness)
    @StateObject private var dataStatusManager: DataStatusManager
    @State private var showUpdateReminder = false
    /// A code was scanned while a flight ran here: said, not swallowed.
    @State private var ownFlightKeepsScreen = false
    @State private var isInitialized = false
    @State private var restKeeper: FlightRestKeeper?
    @Environment(\.scenePhase) private var scenePhase

    init() {
        // B612 in the UIKit chrome SwiftUI draws: bar titles, segmented pickers, tab labels. (v6.0)
        AeroAppearance.apply()
        // The one-time tips, reset first when Settings › About asked. (6.8.0)
        AeroTips.configure()
        // What a dry run left when the app stopped during it: before anything could start one. (6.4.0)
        DryRunWorld.sweepLeftovers()
        // Initialize subscription manager first, then aircraft data service
        // Use deferLoadProducts to speed up initial launch - products will be loaded after view appears
        let subManager = SubscriptionManager(deferLoadProducts: true)
        _subscriptionManager = StateObject(wrappedValue: subManager)
        _aircraftDataService = StateObject(wrappedValue: AircraftDataService(subscriptionManager: subManager))

        // Data-freshness backbone (v4.1.0): construct the external-data services here so the freshness
        // brain can hold references to the same instances. Each service loads its on-disk metadata
        // (last-updated dates) in its own init, so the brain's first reduction is already accurate.
        let offline = OfflineMapManager()
        _offlineMapManager = StateObject(wrappedValue: offline)
        let airports = AirportDataService()
        _airportDataService = StateObject(wrappedValue: airports)
        // An OpenAIP airport download or delete, from any screen, re-runs the merge into this store. (6.2.0)
        airports.followOpenAIPAirports()
        let openAIP = OpenAIPDataService()
        _openAIPDataService = StateObject(wrappedValue: openAIP)
        let openAIPCache = OpenAIPCacheManager()
        _openAIPCacheManager = StateObject(wrappedValue: openAIPCache)
        // The OpenAIP chart is online only since 6.8.0 (the author's answer to question 17, 30 Oct 2026): tiles an
        // earlier version downloaded go, as nothing reads them any more.
        openAIPCache.deleteCache()
        let navaids = OpenAIPNavaidDataService.shared
        _openAIPNavaidDataService = StateObject(wrappedValue: navaids)
        // Per-location magnetic declination for flight-plan course calc, sourced from navaid data
        // (falls back to the Switzerland constant when no navaid is near). (v4.1.0 — declination fix)
        FlightPlan.magneticDeclinationProvider = { [weak navaids] coordinate in
            navaids?.nearestNavaid(to: coordinate, maxDistanceNm: 250)?.magneticDeclination ?? FlightPlan.defaultMagneticDeclination
        }
        // Forecast winds aloft for per-leg ground speed and ETA, for the hour each leg is flown. Reads
        // cache only — route recalculation runs on every waypoint drag and must not block on the
        // network — so a cold cell returns nil and the leg keeps the wind it was planned with (zero
        // wind if it has none) until the forecast lands.
        let windsAloft = WindsAloftService()
        _windsAloftService = StateObject(wrappedValue: windsAloft)
        FlightPlan.windsAloftProvider = { [weak windsAloft] coordinate, altitudeFt, flownAt in
            windsAloft?.wind(at: coordinate, altitudeFt: altitudeFt, flownAt: flownAt)
        }
        // The aircraft's cruise speed and the allowances learned from the pilot's flights, for every
        // plan's times. The store holds what it needs behind a lock: plans are computed anywhere. (6.1)
        FlightPlan.planningCalibrationProvider = { plan in
            EETCalibrationStore.shared.calibration(for: plan)
        }
        let net = NetworkMonitor()
        _networkMonitor = StateObject(wrappedValue: net)
        _dataStatusManager = StateObject(wrappedValue: DataStatusManager(
            providers: [
                OpenAIPAirspaceProvider(service: openAIP),
                OpenAIPNavaidProvider(service: navaids),
                OpenAIPObstacleProvider(service: OpenAIPObstacleDataService.shared),
                OpenAIPReportingPointProvider(service: OpenAIPReportingPointDataService.shared),
                OpenAIPAirportProvider(service: OpenAIPAirportDataService.shared),
                OurAirportsProvider(service: airports),
                // Circuits and VFR routes (6.2.0). A Refresh before the first download takes the
                // countries the airspace layer keeps.
                OFMProceduresProvider(service: OFMDataService.shared,
                                      offlineCountries: { openAIP.downloadedCountries }),
                SwissChartsProvider(manager: offline),
            ],
            networkMonitor: net
        ))
    }

    /// PR-01: a flight restored from the crash-recovery checkpoint comes back "live" (running clock, restored
    /// checklist/track) but with GPS tracking OFF: restoreActiveFlightState() sets isFlightActive = true without
    /// going through FlightLauncher, the only place startTracking is ever called. Left alone, an OOM/watchdog kill
    /// (or the relaunch iOS forces after a mid-flight location-permission change) would record no GPS points and
    /// run no event detection for the rest of the flight. Resumed here, where every service exists, before the
    /// launch's network calls (review ST11-15); a second call does nothing.
    @MainActor
    private func resumeRestoredFlightTracking() async {
        guard appState.isFlightActive, !locationManager.isTracking else { return }
        let authorization = locationManager.authorizationStatus
        guard authorization != .denied, authorization != .restricted else { return }
        await airportDataService.ensureLoaded()
        guard appState.isFlightActive, !locationManager.isTracking else { return }
        flightEventDetector.configure(
            speeds: appState.activeChecklist.speeds,
            stallSpeed: appState.activeChecklist.stallSpeed
        )
        locationManager.startTracking(
            appState: appState,
            interval: appState.settings.gpsRecordingInterval,
            airportDataService: airportDataService,
            flightEventDetector: flightEventDetector,
            flightPlanManager: flightPlanManager,
            activeChecklist: appState.activeChecklist
        )
        // Not under a capture scene: the capture script launches each scene twice, and the second launch restored
        // the flight the first one started, its alert over most of the 6.2.0 in-flight shots. (6.3.0)
        #if DEBUG
        let capturing = ProcessInfo.processInfo.environment["AEROCHECK_SCENE"] != nil
        #else
        let capturing = false
        #endif
        if !capturing { appState.flightRestoredNotice = L10n.Alert.flightRestored }
    }

    var body: some Scene {
        WindowGroup {
            AppRootView(appState: appState) {
            ContentView()
                #if DEBUG
                .modifier(DebugLandscape())
                #endif
                .environment(appState)
                .environmentObject(locationManager)
                .environmentObject(offlineMapManager)
                .environmentObject(windDataService)
                .environmentObject(aviationWeatherService)
                .environmentObject(windsAloftService)
                .environmentObject(flightPlanManager)
                .environmentObject(flightThreadManager)
                .environmentObject(AerodromeNoteStore.shared)
                .environmentObject(watchConnectivityManager)
                .environmentObject(companionConnectivityManager)
                .environmentObject(subscriptionManager)
                .environmentObject(aircraftDataService)
                .environmentObject(airportDataService)
                .environmentObject(openAIPCacheManager)
                .environmentObject(openAIPNavaidDataService)
                .environmentObject(openAIPDataService)
                .environmentObject(flightEventDetector)
                .environmentObject(networkMonitor)
                .environmentObject(dataStatusManager)
                .onOpenURL { url in
                    handleDeepLink(url)
                }
                .alert(L10n.PassengerCode.ownFlight, isPresented: $ownFlightKeepsScreen) {
                    Button(L10n.Button.close, role: .cancel) {}
                }
                .modifier(PlanningCalibrationFollower(flightPlanManager: flightPlanManager,
                                                      store: EETCalibrationStore.shared))
                .task {
                    // Perform deferred initialization in background after initial render
                    guard !isInitialized else { return }
                    isInitialized = true

                    // Wire the companion manager's data sources for BOTH roles, so a viewer (iPhone) can
                    // read its own GPS to stream up to a GPS-less master (iPad). (shared-GPS) The airports,
                    // for a field the phone diverts to. (6.2.0)
                    companionConnectivityManager.configure(
                        appState: appState,
                        locationManager: locationManager,
                        flightPlanManager: flightPlanManager,
                        airportDataService: airportDataService
                    )
                    let reminders = NotificationService.shared
                    let keeper = FlightRestKeeper(appState: appState, location: locationManager,
                                                  companion: companionConnectivityManager,
                                                  reminders: .init(schedule: reminders.scheduleOpenFlightReminder,
                                                                   cancel: reminders.cancelOpenFlightReminder),
                                                  defaults: UserDefaults.standard)
                    restKeeper = keeper
                    keeper.flightChanged()   // a flight restored at this launch
                    // A passenger who is back: their pilot's device is looked for at once. (6.12.0, p4 A)
                    if appState.deviceUse == .passenger, appState.hasSeenPassengerNotice { companionConnectivityManager.followAsPassenger() }
                    // This device's OWN entitlement: the master needs it before streaming premium
                    // checklist text (S9-30), the viewer reports it in its hello, which the master
                    // takes as one way to let the text through. (SA-26)
                    // A strong capture, stated: the manager is a @StateObject that lives as long as the
                    // app, and the surrounding task already holds it strongly, so `weak` bought nothing.
                    companionConnectivityManager.entitlementProvider = { [subscriptionManager] in
                        // A flight started with Pro keeps streaming its checklist until it ends. (6.1.4)
                        subscriptionManager.subscriptionStatus.isSubscribed || subscriptionManager.isHoldingForFlight()
                    }
                    // The flight this launch restored, or none: drops the hold of a flight that
                    // wasn't restored (`SubscriptionManager.holdForFlight`). (6.1.4)
                    subscriptionManager.holdForFlight(appState.isFlightActive)
                    // The pilot's map's monthly allowance follows the same entitlement, held in flight. (6.8.0)
                    PilotMapDownloads.shared.setPro(subscriptionManager.shouldAllowPremiumAccess())
                    // And the Watch streams it again: a restore never passes the start that tells it
                    // (`handleFlightStateChange`). (6.6.0)
                    watchConnectivityManager.resumeIfFlightRestored(appState: appState, locationManager: locationManager,
                                                                    flightPlanManager: flightPlanManager)

                    // Live Activity next-waypoint feed (UX-25): AppState has no FlightPlanManager
                    // reference, so the controller pulls the name through this closure at sync time.
                    FlightActivityController.shared.nextWaypointProvider = {
                        flightPlanManager.activeNextWaypointName
                    }

                    // The pilot's cruise speeds (settings) and the aircraft's (metadata), copied into the
                    // store the plans read, now and whenever they change. (6.1)
                    EETCalibrationStore.shared.follow(appState: appState, aircraftDataService: aircraftDataService)

                    // Trip legs follow each other: a change to one leg's timing carries into the
                    // next leg's estimated departure. The plan manager knows plans, the thread
                    // manager knows trips; this is where the two are joined. (v5.1)
                    flightPlanManager.nextLegPlanId = { planId in
                        flightThreadManager.nextLegPlanId(after: planId)
                    }
                    // A plan deleted on another device stays on a flight in progress. (6.1)
                    flightPlanManager.isFlightInProgress = { appState.isFlightActive }
                    // READY FOR LINE UP, whichever NEXT made it (the Cockpit's, the slot's, the
                    // Companion's), moves the active plan's ETOs. (6.2)
                    appState.anchorETOsOnLineUp = { flightPlanManager.anchorETOsOnLineUp($0) }
                    // NEW CIRCUIT, or on to the parking check, at the end of a circuits flight's after
                    // landing check: the detector told of that full stop, which it then never raises a
                    // card for, and its touchdown counted. (6.3.0)
                    appState.takeLapFullStop = { [flightEventDetector] in
                        flightEventDetector.notifyManualEvent(.fullStop)
                    }

                    // The delegate and its category are registered in `AeroCheckAppDelegate` before
                    // launch finishes; only the handlers are wired here, because they need the
                    // managers. No permission is requested here either — that happens when the pilot
                    // first follows a flight, so the prompt arrives with context. (review F17)
                    NotificationService.shared.markFlightPlanClosedHandler = { threadId in
                        flightThreadManager.markFlightPlanClosed(threadId: threadId)
                    }
                    // Its page opens; it is followed only on the ground (`ReminderTap`). (6.2.0)
                    NotificationService.shared.openThreadHandler = { threadId in
                        // During a dry run, once it ends: its Cockpit covers the app, and the flight
                        // followed is the real one's business. (6.4.0)
                        DryRunCenter.shared.whenNotRunning {
                            ReminderTap.open(threadId, appState: appState, threads: flightThreadManager)
                        }
                    }
                    // In flight, no banner before At the Hangar: what arrives meanwhile waits in
                    // Notification Center, and shows when the flight gets there or ends. (6.2.0)
                    NotificationService.shared.mayInterrupt = {
                        // A dry run is flown as a flight: its phases hold the banners as a real one's. (6.4.0)
                        let flying = DryRunCenter.shared.session?.world.appState ?? appState
                        return NotificationPresentationRule.mayInterrupt(isFlightActive: flying.isFlightActive,
                                                                         phase: flying.currentPhase, isResting: flying.isResting)
                    }
                    // An aircraft request live: the notice opens the Aircraft tab, where the aircraft now
                    // is; the list is fetched again so it is there. (6.3.0)
                    NotificationService.shared.openAircraftRequestsHandler = { appState.groundTab = .aircraft }
                    AircraftRequestStore.shared.onLive = { [aircraftDataService] request in
                        Task {
                            await NotificationService.shared.notifyAircraftRequestLive(
                                ticket: request.ticket, registrations: request.registrations,
                                aircraftType: request.aircraftType)
                            await aircraftDataService.fetchAvailableAircraft()
                        }
                    }
                    // Anything that arrived before the handlers existed — the cold-launch case the
                    // delegate move exists for — is replayed now.
                    NotificationService.shared.drainPendingActions()

                    // A confirmed full-stop landing arms the close-your-flight-plan reminder without
                    // waiting for END FLIGHT, which is the pilot who lands and walks away. (review F6)
                    // Strong, like the entitlement provider above: an app-lifetime @StateObject.
                    flightEventDetector.onEvent = { [flightThreadManager] kind, _ in
                        guard kind == .fullStop else { return }
                        Task { @MainActor in
                            guard let flightId = appState.currentFlight?.id else { return }
                            flightThreadManager.noteFullStopLanding(flightId: flightId)
                        }
                    }
                    // A full stop counted by hand too (LANDED, the circuits' choice), which the detector
                    // then never emits. Scheduling replaces by identifier: a card's CONFIRM after the
                    // detector's own only moves it on. (6.3.0)
                    appState.onFullStopCounted = { [flightThreadManager] in
                        guard let flightId = appState.currentFlight?.id else { return }
                        flightThreadManager.noteFullStopLanding(flightId: flightId)
                    }
                    // Auto-connect if companion mode is on and a device is paired — the user shouldn't
                    // have to start it on both devices. (v4.1 companion UX)
                    companionConnectivityManager.autoConnectIfReady()

                    // v4.1.0: OpenAIP is the primary airport source. Re-apply the merge here in case an
                    // early ensureLoaded (widget/deep-link cold start via FlightLauncher) loaded airports
                    // before OpenAIP airport data was ready. Queued behind that load; before any load, it
                    // fills the store with OpenAIP's fields alone. (6.2.0)
                    await airportDataService.applyOpenAIPMergeIfAvailable()

                    // A flight restored after a kill: its checklist from the disk and GPS recording first, with no
                    // network in the path. Behind the product load, the aircraft list and a version check, they took
                    // 1 to 3 s on a good link and up to about a minute on one that hangs, GPS lost in red and a
                    // premium checklist empty meanwhile. (review ST11-15)
                    appState.restoreFlightChecklistFromDevice { id, language in
                        aircraftDataService.cachedChecklist(for: id, language: language)
                    }
                    await resumeRestoredFlightTracking()

                    // Load subscription products and aircraft data in parallel with timeouts
                    // Use TaskGroup to handle errors gracefully and not block startup on network issues
                    await withTaskGroup(of: Void.self) { group in
                        // Load products with timeout - non-critical for initial launch
                        group.addTask {
                            await withTimeout(seconds: 10) {
                                await subscriptionManager.loadProducts()
                            }
                        }

                        // Fetch aircraft data with timeout - falls back to cached data
                        group.addTask {
                            await withTimeout(seconds: 15) {
                                await aircraftDataService.fetchAvailableAircraft()
                            }
                        }

                        #if DEBUG
                        // A network that connects and never answers, for the relaunch replay: the launch's calls
                        // held this long (`AEROCHECK_LAUNCH_NETWORK_DELAY`, seconds). Inert without it. (review ST11-15)
                        if let delay = ProcessInfo.processInfo.environment["AEROCHECK_LAUNCH_NETWORK_DELAY"].flatMap(Double.init) {
                            group.addTask { try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000)) }
                        }
                        #endif

                        // Wait for all tasks (they handle their own errors)
                        await group.waitForAll()
                    }

                    // If a flight was restored from a crash-recovery checkpoint, re-resolve its
                    // checklist now that aircraft data is loaded — a restored premium flight
                    // reloads its own checklist instead of showing unresolved content. Its own
                    // aircraft, not the selection, which another device may have changed. (ARCH-08)
                    await appState.loadFlightChecklistIfNeeded(aircraftDataService: aircraftDataService)

                    // Tracking was resumed before the network calls; a checklist that only came now goes to the
                    // detector too. A flight whose tracking could not resume then gets it here. (review ST11-15)
                    if appState.isFlightActive, locationManager.isTracking {
                        locationManager.updateActiveChecklist(appState.activeChecklist)
                    }
                    await resumeRestoredFlightTracking()

                    // After aircraft list is loaded, check for checklist updates in background
                    // This ensures bundled and cached checklists stay up to date automatically
                    Task.detached(priority: .utility) {
                        await aircraftDataService.syncBundledAircraft()
                    }

                    // v4.1.0: preload navaids so the flight-plan declination lookup has data in memory.
                    await openAIPNavaidDataService.ensureLoaded()
                    // v4.1.0: preload obstacles so the nav-map markers have data in memory.
                    await OpenAIPObstacleDataService.shared.ensureLoaded()
                    // v4.1.0: preload reporting points so the nav-map markers have data in memory.
                    await OpenAIPReportingPointDataService.shared.ensureLoaded()
                    // 6.2.0: the aerodrome procedures, only when a map shows them (off by default).
                    if VFRLayerSelection(settings: appState.settings).isAnyOn {
                        await OFMDataService.shared.ensureLoaded()
                    }
                    // 6.2.0: where each country keeps its official charts (12 KB, weekly, from the
                    // disk when fresh). Not awaited: nothing at launch waits for a link.
                    Task { await OfficialChartService.shared.refreshIfNeeded() }
                    Task { await BriefingRegistryService.shared.refreshIfNeeded() }
                    Task { await BorderDataService.shared.refreshIfNeeded() }
                    // 6.4.2: where another FIS works low-level traffic (Bâle Information over AZ4), weekly.
                    Task { await FISAreaService.shared.refreshIfNeeded() }
                    Task { await ActivationService.shared.refreshIfNeeded() }
                    refreshNotams()
                    // The aircraft requests sent from this device: where they stand. (6.3.0)
                    if !appState.isFlightActive && !DryRunCenter.shared.isRunning {
                        Task { await AircraftRequestStore.shared.refreshIfDue() }
                    }

                    // The yearly chart reminder, after main content loads. Never with a flight running.
                    if offlineMapManager.shouldShowUpdateReminder && !appState.isFlightActive {
                        showUpdateReminder = true
                    }
                }
                .sheet(isPresented: $showUpdateReminder) {
                    MapUpdateReminderSheet()
                        .environmentObject(offlineMapManager)
                }
                .onChange(of: appState.isFlightActive) { _, isActive in
                    restKeeper?.flightChanged()
                    handleFlightStateChange(isActive: isActive)
                    NotificationService.shared.releaseHeld()
                }
                .onChange(of: appState.currentPhase) { _, _ in
                    restKeeper?.noteUse()   // from the Watch too
                    NotificationService.shared.releaseHeld()
                }
                .onChange(of: appState.isResting) { _, _ in NotificationService.shared.releaseHeld() }
                .background(TouchWatch { restKeeper?.noteUse() })
                // A purchase, a restore or a lapse moves the pilot's map's allowance too. (6.8.0)
                .onReceive(subscriptionManager.$subscriptionStatus) { _ in
                    PilotMapDownloads.shared.setPro(subscriptionManager.shouldAllowPremiumAccess())
                }
                // What a dry run held, once it ends. (6.4.0)
                .onChange(of: dryRunCenter.isRunning) { _, _ in NotificationService.shared.releaseHeld() }
                // v4.1.0 Data Freshness: foreground-only refresh — recompute the status and silently
                // refresh any STALE small data the network gate permits. No background tasks.
                .onChange(of: scenePhase) { _, phase in
                    if phase == .background { companionConnectivityManager.appWentToBackground() }
                    guard phase == .active else { return }
                    // VoiceOver's taps are no touches: the app in front is its use.
                    if UIAccessibility.isVoiceOverRunning { restKeeper?.noteUse() }
                    dataStatusManager.recompute()
                    // Settings › Offline data's switch: on Wi-Fi, never in flight, every kind of data (the author's
                    // answer 6 A, 30 Oct 2026). (6.8.0)
                    let autoUpdate = appState.settings.autoUpdateOfflineData && !appState.isFlightActive
                    if autoUpdate {
                        Task { await dataStatusManager.autoRefreshIfNeeded(cellularUpdatesEnabled: false) }
                    }
                    // The chart registry when a week old, or a new AIRAC cycle's French folder. (6.2.0)
                    Task { await OfficialChartService.shared.refreshIfNeeded() }
                    Task { await BriefingRegistryService.shared.refreshIfNeeded() }
                    Task { await BorderDataService.shared.refreshIfNeeded() }
                    // The FIS areas when a week old. (6.4.2)
                    Task { await FISAreaService.shared.refreshIfNeeded() }
                    Task { await ActivationService.shared.refreshIfNeeded() }
                    refreshNotams()
                    // The aerodrome notes another device may have changed through iCloud Drive. (6.7.0)
                    Task { await AerodromeNoteStore.shared.reload() }
                    // The pilot's map: its index, the allowance's plan, and the month's new builds of the downloaded
                    // regions, on Wi-Fi and never in flight. (6.8.0)
                    PilotMapDownloads.shared.setPro(subscriptionManager.shouldAllowPremiumAccess())
                    Task {
                        await PilotMapDownloads.shared.updateDownloaded(conditions: networkMonitor.conditions,
                                                                        inFlight: !autoUpdate)
                    }
                    // The aircraft requests, at most every few hours, never in flight. (6.3.0, author 11
                    // Oct: when the app opens, no background work.) Nor during a dry run. (6.4.0)
                    if !appState.isFlightActive && !DryRunCenter.shared.isRunning {
                        Task { await AircraftRequestStore.shared.refreshIfDue() }
                    }
                    // Re-establish the companion link on foreground (e.g. after the peer relaunched), and
                    // back from the background, check it or look afresh. (v4.1; 6.1.0)
                    companionConnectivityManager.appBecameActive()
                }
            }
        }

        #if os(macOS)
        Settings {
            SettingsView()
                .environment(appState)
                .environmentObject(locationManager)
                .environmentObject(offlineMapManager)
                .environmentObject(windDataService)
                .environmentObject(aviationWeatherService)
                .environmentObject(windsAloftService)
                .environmentObject(flightPlanManager)
                .environmentObject(flightThreadManager)
                .environmentObject(AerodromeNoteStore.shared)
                .environmentObject(subscriptionManager)
                .environmentObject(aircraftDataService)
                .environmentObject(airportDataService)
                .environmentObject(openAIPCacheManager)
                .environmentObject(openAIPNavaidDataService)
                .environmentObject(openAIPDataService)
                .environmentObject(flightEventDetector)
                .environmentObject(networkMonitor)
                .environmentObject(dataStatusManager)
                .preferredColorScheme(.dark)
        }
        #endif
    }

    /// A pilot's code, from the Camera (a universal link) or the website's page. On a new install it says who flies: a
    /// passenger, whose notice then comes first. (6.12.0)
    private func follow(_ code: CompanionCode) {
        guard !appState.isFlightActive, !DryRunCenter.shared.isRunning else {
            ownFlightKeepsScreen = true
            return
        }
        if appState.firstScreen(showsCompanion: false) == .whoFlies { appState.setDeviceUse(.passenger) }
        companionConnectivityManager.join(code)
    }

    private func handleDeepLink(_ url: URL) {
        if let code = CompanionCode(url: url) { return follow(code) }
        guard url.scheme == "aerocheck" else { return }

        switch url.host {
        case "start-flight":
            // Parse aircraft from query parameters
            guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
                  let aircraft = components.queryItems?.first(where: { $0.name == "aircraft" })?.value else {
                return
            }
            // UX-06: never overwrite a running flight from a widget tap / deep link. Nor start one under a
            // dry run's Cockpit. (6.4.0)
            // Nor before the pilot's safety notice is accepted: a passenger's device never has. (6.12.0)
            guard !appState.isFlightActive, !DryRunCenter.shared.isRunning, !appState.needsDisclaimerAcceptance else { return }
            // UX-11: resolve and select the requested aircraft (by id or registration); refuse an
            // unknown token rather than launching the wrong or an empty aircraft.
            guard appState.selectAircraft(id: aircraft, available: aircraftDataService.availableAircraft) else {
                AppLog.general.debugLine("Deep link requested unknown aircraft: \(aircraft)")
                return
            }

            // SA-25: only the app's OWN widget may start a flight unattended. The scheme is
            // registered with no universal-link restriction, so without this any web page,
            // iMessage, QR code or third-party app could start a flight — and with it continuous
            // background GPS recording that persists after the user switches away — from one tap.
            // An untrusted link is treated as a REQUEST: the aircraft is now selected, and the
            // user's START tap on Home is the confirmation.
            let token = components.queryItems?.first(where: { $0.name == "token" })?.value
            guard WidgetBridge.isTrustedLaunch(token: token) else {
                AppLog.general.debugLine("Deep link start-flight without a widget token — pre-selecting only")
                appState.showFlightLog = false
                return
            }

            // Route through the same launcher as the home screen so the checklist is loaded, the
            // ARCH-01 / entitlement / permission guards run, and GPS tracking actually starts.
            // (Fixes UX-08/13: widget/deep-link flights previously recorded no GPS.)
            let launcher = FlightLauncher(
                appState: appState,
                locationManager: locationManager,
                aircraftDataService: aircraftDataService,
                airportDataService: airportDataService,
                flightEventDetector: flightEventDetector,
                flightPlanManager: flightPlanManager,
                threadManager: flightThreadManager
            )
            Task { await launcher.begin(circuitMode: false) }
        case "flight-log":
            // The Logbook is a tab now. (v6.0 · P1)
            appState.groundTab = .logbook
        default:
            break
        }
    }

    /// The NOTAMs on foreground: today's flights' countries, the armed route's, and what's on the device. The service
    /// keeps its own interval, and in flight only reads the copy from the disk. (decided 6 Nov 2026)
    private func refreshNotams() {
        let moment = FlightClock.now
        var countries = flightThreadManager.threads
            .filter { ($0.state == .planned || $0.state == .ready) && $0.scheduledDeparture != nil && $0.isDueToday(now: moment) }
            .flatMap { $0.countries ?? [] }
        countries += RouteDataCalculator.countries(crossing: flightPlanManager.activeFlightPlan?.waypoints.map(\.coordinate) ?? [])
        let onGround = !appState.isFlightActive
        Task { await NotamService.shared.refreshIfNeeded(countries: countries, onGround: onGround) }
    }

    private func handleFlightStateChange(isActive: Bool) {
        // Pro is held from START FLIGHT to END or ABANDON FLIGHT. (6.1.4)
        subscriptionManager.holdForFlight(isActive)
        PilotMapDownloads.shared.setPro(subscriptionManager.shouldAllowPremiumAccess())
        if isActive {
            // Notify Watch that flight has started (triggers Watch app launch)
            watchConnectivityManager.notifyFlightStarted(
                appState: appState,
                locationManager: locationManager,
                flightPlanManager: flightPlanManager
            )

            // Ensure the companion link is up (no-op if already connected). The connection is now tied to
            // companion-mode-enabled + paired, NOT to the flight — it's a persistent second screen that
            // shows the flight when one is running and an idle state otherwise. The master streams on
            // connect, so starting a flight just changes WHAT is streamed. (v4.1 companion)
            companionConnectivityManager.autoConnectIfReady()
        } else {
            // Notify Watch that flight has ended
            watchConnectivityManager.notifyFlightEnded()

            // Companion mode deliberately STAYS connected across flights (persistent second screen). It is
            // torn down only by disabling companion mode, tapping Disconnect, or quitting — not here.
        }
    }
}

// MARK: - Map Update Reminder Sheet

struct MapUpdateReminderSheet: View {
    @EnvironmentObject var offlineMapManager: OfflineMapManager
    @Environment(\.dismiss) var dismiss
    @State private var isUpdating = false

    var body: some View {
        NavigationStack {
            VStack(spacing: 24) {
                // Header icon
                Image(systemName: "arrow.triangle.2.circlepath")
                    .font(.aero(size: 60))
                    .foregroundColor(.aviationGold)
                    .padding(.top, 40)

                // The one fact and the one question (the author, 6 Nov 2026).
                Text("The new ICAO chart is out.")
                    .font(.aero(size: 24, weight: .bold))
                    .foregroundColor(.primaryText)
                    .multilineTextAlignment(.center)

                Text("Update your saved chart?")
                    .font(.aero(size: 16))
                    .foregroundColor(.secondaryText)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 32)

                Spacer()

                // Download progress
                if offlineMapManager.isDownloading {
                    VStack(spacing: 16) {
                        ProgressView(value: offlineMapManager.downloadProgress)
                            .progressViewStyle(LinearProgressViewStyle(tint: .aviationGold))
                            .padding(.horizontal, 40)

                        Text("Updating tiles...")
                            .font(.aero(size: 14))
                            .foregroundColor(.secondaryText)

                        Text("\(offlineMapManager.downloadedTileCount) / \(offlineMapManager.totalTileCount)")
                            .font(.aero(size: 14, design: .monospaced))
                            .foregroundColor(.secondaryText)
                    }
                }

                Spacer()

                // Action buttons
                if !offlineMapManager.isDownloading {
                    VStack(spacing: 12) {
                        Button(action: updateNow) {
                            Text("Update Now")
                                .font(.aero(size: 17, weight: .semibold))
                                .foregroundColor(.white)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 16)
                                .background(
                                    RoundedRectangle(cornerRadius: 12)
                                        .fill(Color.aviationGold)
                                )
                        }
                        .padding(.horizontal, 24)

                        Button(action: remindLater) {
                            Text("Remind Me in a Week")
                                .font(.aero(size: 17, weight: .medium))
                                .foregroundColor(.aviationGold)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 16)
                        }
                        .padding(.horizontal, 24)

                        Button(action: ignore) {
                            Text("Ignore")
                                .font(.aero(size: 15))
                                .foregroundColor(.secondaryText)
                        }
                        .padding(.top, 8)
                    }
                    .padding(.bottom, 40)
                } else {
                    Spacer()
                        .frame(height: 150)
                }
            }
            .background(Color.cockpitBackground)
            .navigationBarTitleDisplayMode(.inline)
        }
        .preferredColorScheme(.dark)
        .interactiveDismissDisabled(offlineMapManager.isDownloading)
        .onChange(of: offlineMapManager.isDownloading) { _, isDownloading in
            // Auto-dismiss when download completes
            if !isDownloading && isUpdating && offlineMapManager.isCacheAvailable {
                dismiss()
            }
        }
    }

    private func updateNow() {
        isUpdating = true
        Task {
            await offlineMapManager.downloadICAOChart()
        }
    }

    private func remindLater() {
        offlineMapManager.remindLater()
        dismiss()
    }

    private func ignore() {
        offlineMapManager.ignoreUpdate()
        dismiss()
    }
}

// MARK: - Timeout Helper

/// Executes an async operation with a timeout
/// If the timeout is reached, the operation is cancelled and returns gracefully
/// This helps prevent app hangs on poor network connectivity
private func withTimeout<T>(seconds: TimeInterval, operation: @escaping () async -> T) async -> T? {
    await withTaskGroup(of: T?.self) { group in
        group.addTask {
            await operation()
        }

        group.addTask {
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            return nil
        }

        // Return the first completed result
        if let result = await group.next() {
            group.cancelAll()
            return result
        }

        return nil
    }
}

/// Executes an async void operation with a timeout
/// If the timeout is reached, the operation is cancelled gracefully
private func withTimeout(seconds: TimeInterval, operation: @escaping () async -> Void) async {
    await withTaskGroup(of: Bool.self) { group in
        group.addTask {
            await operation()
            return true
        }

        group.addTask {
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            return false
        }

        // Wait for first completion
        _ = await group.next()
        group.cancelAll()
    }
}

// MARK: - App appearance

/// Forces the app's SwiftUI UI to dark with `.environment(\.colorScheme, .dark)` — a SUBTREE-local
/// override that does NOT touch the window/presentation — so this wrapper, which sits ABOVE that
/// override, can still read the DEVICE's real light/dark via `@Environment(\.colorScheme)` to drive the
/// `.system` night-mode preference.
///
/// Why not `.preferredColorScheme(.dark)`: per Apple, that sets the presentation/window level and
/// propagates UP the hierarchy, so once applied the system scheme can no longer be read — it masked
/// every probe (window/scene/screen), which is why the earlier four attempts all failed.
/// `.environment(\.colorScheme, _)` is local-only, leaving the device setting readable. (round 6)
struct AppRootView<Content: View>: View {
    // AppState is @Observable (PERF-30): a plain stored reference is tracked automatically.
    var appState: AppState
    @ObservedObject private var ambient = AmbientController.shared
    @Environment(\.colorScheme) private var systemColorScheme
    private let content: Content
    /// Live screen brightness, for the sunlight boost. iOS exposes no ambient-light reading, so this
    /// is the proxy — see `AppSettings.sunlightBoost`. (v5.x)
    @State private var screenBrightness: Double = 0

    init(appState: AppState, @ViewBuilder content: () -> Content) {
        self.appState = appState
        self.content = content()
    }

    var body: some View {
        let systemIsDark = systemColorScheme == .dark
        content
            // Screen brightness drives the optional sunlight boost. Observed rather than polled: the
            // notification fires on every change, including the ones auto-brightness makes when the
            // aircraft turns into the sun. (v5.x)
            .onReceive(NotificationCenter.default.publisher(
                for: UIScreen.brightnessDidChangeNotification)) { _ in
                screenBrightness = Double(UIScreen.main.brightness)
            }
            .onAppear { screenBrightness = Double(UIScreen.main.brightness) }
            // A fresh identity when the runtime accent revision changes forces the view tree to
            // re-read the (computed) design tokens so an installed override takes effect everywhere.
            .id(ambient.revision)
            // Night mode: dims the flight instruments to the red/amber palette; `.system` follows the
            // device scheme read above (UX-09 / v4 UI/UX Revamp).
            .environment(\.isNightMode, appState.settings.effectiveNightMode(systemIsDark: systemIsDark))
            // Cockpit theme: app-wide semantic palette the revamped screens read (v4 UI/UX Revamp).
            // An installed runtime accent takes precedence over the user's resolved mode.
            .environment(\.cockpitTheme, CockpitTheme.ambientOverride ?? CockpitTheme.resolve(appState.settings.cockpitThemeMode(systemIsDark: systemIsDark, screenBrightness: screenBrightness)))
            // Force the app's appearance dark WITHOUT a window override, so the read above stays valid.
            // The runtime light treatment flips this to `.light` so system controls (toggles, pickers),
            // materials and any default/semantic text render correctly on the light surfaces.
            .environment(\.colorScheme, AmbientPalette.isActive ? .light : .dark)
            // B612 wherever a view sets no font of its own: lists, toggles, buttons. (v6.0)
            .font(.aero(.body))
            .ambientCelebrationOverlay()
            // Publish the DEVICE's real appearance so the companion master streams the same theme the
            // iPad actually displays (not the force-dark window trait). (companion v2 — theme default fix)
            .onAppear { appState.deviceIsDark = systemIsDark }
            .onChange(of: systemColorScheme) { _, scheme in appState.deviceIsDark = (scheme == .dark) }
    }
}

#if DEBUG
/// DEV-ONLY: `SIMCTL_CHILD_AEROCHECK_ORIENTATION=landscape` lays the app out at landscape size, turned
/// a quarter turn inside the portrait simulator. simctl cannot rotate a simulator, and iPadOS won't
/// let an app turn its own window, so this is how the landscape layouts get checked and captured
/// without touching the Simulator app. Touches still work (the turn applies to hit testing).
///
/// On an iPhone, `portrait`, `landscapeLeft` and `landscapeRight` turn the window for real instead
/// (an iPhone app may), whichever way the simulator is held: the true safe areas, and no blur from the
/// scroll edge effect of an unturned window. (round 6)
private struct DebugLandscape: ViewModifier {
    private let value = ProcessInfo.processInfo.environment["AEROCHECK_ORIENTATION"]?.lowercased()
    private var isOn: Bool { value == "landscape" }

    private var requested: UIInterfaceOrientationMask? {
        switch value {
        case "portrait": return .portrait
        case "landscapeleft": return .landscapeLeft
        case "landscaperight": return .landscapeRight
        default: return nil
        }
    }

    func body(content: Content) -> some View {
        if let requested, UIDevice.current.userInterfaceIdiom == .phone {
            content.task {
                let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
                scene?.requestGeometryUpdate(.iOS(interfaceOrientations: requested))
            }
        } else if isOn {
            GeometryReader { geometry in
                content
                    .frame(width: geometry.size.height, height: geometry.size.width)
                    .rotationEffect(.degrees(90))
                    .frame(width: geometry.size.width, height: geometry.size.height)
            }
            .ignoresSafeArea()
        } else {
            content
        }
    }
}
#endif

/// A flight taught an allowance or a cruise speed, or the pilot set one: the flights still to fly are
/// retimed (`FlightPlanManager.refreshPlanningCalibration`), once their plans are in. A view, so the
/// store's revision is observed like any other state. (6.1)
private struct PlanningCalibrationFollower: ViewModifier {
    @ObservedObject var flightPlanManager: FlightPlanManager
    let store: EETCalibrationStore

    func body(content: Content) -> some View {
        content
            .onChange(of: store.revision) { _, _ in
                flightPlanManager.refreshPlanningCalibration()
            }
            .onChange(of: flightPlanManager.hasLoadedPlans) { _, loaded in
                if loaded { flightPlanManager.refreshPlanningCalibration() }
            }
    }
}
