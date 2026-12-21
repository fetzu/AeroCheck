import XCTest
@testable import AeroCheck

/// Tests the owned `ActiveChecklist` value that replaced the global `ChecklistData` statics.
/// The core guarantee (ARCH-01): a premium checklist never falls back to the bundled WT9's
/// items or speeds, and an unresolved premium selection exposes nothing at all.
@MainActor
final class ActiveChecklistTests: XCTestCase {

    /// A minimal premium (PA-28) checklist whose content is deliberately distinct from the WT9:
    /// it only populates the `preflight` phase and uses a different stall speed and speed set.
    static func makePA28Checklist() -> RemoteAircraftChecklist {
        RemoteAircraftChecklist(
            id: "pa28-181",
            aircraftType: "PA28",
            registration: "HB-PFA",
            modelName: "Piper Archer II",
            shortModelName: "PA-28-181",
            aeroclub: nil,
            version: "1.0",
            lastUpdated: "2026-01-01",
            isFree: false,
            stallSpeed: 50, // WT9 is 42 — must never be confused
            pageCount: 4,
            hasParachute: false,
            language: nil,
            requestedLanguage: nil,
            languageFallback: nil,
            crosswindLimits: RemoteCrosswindLimits(takeoff: "17 kt", landing: "17 kt"),
            speeds: [RemoteSpeedReference(name: "Vr-PA28", description: "Rotation", value: "55")],
            targetSpeeds: ["climb": 79],
            learningModeVisibleCount: [:],
            phases: [
                "preflight": RemoteChecklistPhase(
                    title: "Preflight",
                    pageNumber: 1,
                    items: [RemoteChecklistItem(number: 1, challenge: "PA28 PREFLIGHT ITEM", response: "CHECK", isHeader: false)]
                )
            ]
        )
    }

    func testPremiumChecklistNeverExposesWT9Items() {
        let active = ActiveChecklist(source: .remote(Self.makePA28Checklist()))

        // The populated phase shows the PA-28 item, never a WT9 one.
        let preflight = active.items(for: .preflight)
        XCTAssertEqual(preflight.map(\.challenge), ["PA28 PREFLIGHT ITEM"])

        // A phase the WT9 *does* have items for, but the PA-28 doesn't, must be empty —
        // never a fallback to the bundled aircraft's content.
        XCTAssertFalse(AircraftType.wt9Dynamic.items(for: .engineStart).isEmpty,
                       "Precondition: the WT9 has engine-start items")
        XCTAssertTrue(active.items(for: .engineStart).isEmpty,
                      "A premium checklist must not borrow WT9 items for an unpopulated phase")
    }

    func testPremiumChecklistNeverExposesWT9Speeds() {
        let active = ActiveChecklist(source: .remote(Self.makePA28Checklist()))

        XCTAssertEqual(active.stallSpeed, 50)
        XCTAssertNotEqual(active.stallSpeed, AircraftType.wt9Dynamic.stallSpeed,
                          "Premium stall speed must not be the WT9's")
        XCTAssertEqual(active.speeds.map(\.name), ["Vr-PA28"])
        XCTAssertEqual(active.registration, "HB-PFA")
        XCTAssertEqual(active.targetSpeed(for: .climb), 79)
    }

    func testUnresolvedChecklistExposesNothing() {
        let active = ActiveChecklist(source: .unresolved)

        XCTAssertTrue(active.items(for: .preflight).isEmpty)
        XCTAssertTrue(active.speeds.isEmpty)
        XCTAssertEqual(active.stallSpeed, 0)
        XCTAssertNil(active.targetSpeed(for: .climb))
        XCTAssertEqual(active.visibleItemCount(for: .preflight, learningMode: true), 0)
    }

    func testBundledChecklistExposesWT9Content() {
        let active = ActiveChecklist.bundledDefault

        XCTAssertEqual(active.stallSpeed, AircraftType.wt9Dynamic.stallSpeed)
        XCTAssertEqual(active.registration, "F-HVXA")
        XCTAssertFalse(active.items(for: .preflight).isEmpty)
    }

    // MARK: - ChecklistHighlighting (extracted from AppState, Phase 4)

    func testAdvanceMovesToNextItemButClampsAtTheLast() {
        XCTAssertEqual(ChecklistHighlighting.advanced(current: 0, visibleCount: 3), 1)
        XCTAssertEqual(ChecklistHighlighting.advanced(current: 1, visibleCount: 3), 2)
        // At the last visible item it must NOT advance — the pilot presses NEXT to leave the phase.
        XCTAssertEqual(ChecklistHighlighting.advanced(current: 2, visibleCount: 3), 2)
    }

    func testLastItemCompleteIsOnePastTheLastVisibleItem() {
        XCTAssertEqual(ChecklistHighlighting.lastItemComplete(visibleCount: 3), 3)
        XCTAssertTrue(ChecklistHighlighting.allItemsCompleted(current: 3, visibleCount: 3))
    }

    func testAllItemsCompletedOnlyWhenIndexReachesTheCount() {
        XCTAssertFalse(ChecklistHighlighting.allItemsCompleted(current: 2, visibleCount: 3))
        XCTAssertTrue(ChecklistHighlighting.allItemsCompleted(current: 3, visibleCount: 3))
        XCTAssertTrue(ChecklistHighlighting.allItemsCompleted(current: 4, visibleCount: 3))
    }

    // MARK: - Circuit-mode phase navigation (extracted from AppState, Phase 4)

    func testCruiseAndDescentAreSkippedOnlyInCircuitMode() {
        XCTAssertTrue(ChecklistPhase.cruise.isSkippedInCircuitMode(true))
        XCTAssertTrue(ChecklistPhase.descent.isSkippedInCircuitMode(true))
        XCTAssertFalse(ChecklistPhase.cruise.isSkippedInCircuitMode(false))
        XCTAssertFalse(ChecklistPhase.climb.isSkippedInCircuitMode(true), "Other phases are never skipped")
        XCTAssertFalse(ChecklistPhase.approach.isSkippedInCircuitMode(true))
    }

    func testNextNavigableSkipsCruiseAndDescentInCircuitMode() {
        XCTAssertEqual(ChecklistPhase.climb.nextNavigable(circuitMode: true), .approach)
        XCTAssertEqual(ChecklistPhase.climb.nextNavigable(circuitMode: false), .cruise)
        XCTAssertNil(ChecklistPhase.hangar.nextNavigable(circuitMode: false), "No phase after the last")
    }

    func testPreviousNavigableSkipsCruiseAndDescentInCircuitMode() {
        XCTAssertEqual(ChecklistPhase.approach.previousNavigable(circuitMode: true), .climb)
        XCTAssertEqual(ChecklistPhase.approach.previousNavigable(circuitMode: false), .descent)
        XCTAssertNil(ChecklistPhase.preflight.previousNavigable(circuitMode: false), "No phase before the first")
    }

    func testMissingRequiredActionOnlyForUnpressedButtonPhases() {
        // engineStart requires the engine-start button.
        XCTAssertTrue(ChecklistPhase.engineStart.hasMissingRequiredAction(engineStarted: false, engineShutDown: true))
        XCTAssertFalse(ChecklistPhase.engineStart.hasMissingRequiredAction(engineStarted: true, engineShutDown: true))
        // shutdown requires the shutdown button.
        XCTAssertTrue(ChecklistPhase.shutdown.hasMissingRequiredAction(engineStarted: true, engineShutDown: false))
        XCTAssertFalse(ChecklistPhase.shutdown.hasMissingRequiredAction(engineStarted: true, engineShutDown: true))
        // A phase with no required button is never .missingAction, whatever the action flags.
        XCTAssertFalse(ChecklistPhase.preflight.hasMissingRequiredAction(engineStarted: false, engineShutDown: false))
        XCTAssertFalse(ChecklistPhase.climb.hasMissingRequiredAction(engineStarted: false, engineShutDown: false))
    }

    /// READY FOR LINE UP is the check before departure's NEXT since 6.2, not a button of its own: the
    /// check is never red for it, and it is the only check that goes on that way.
    func testTheCheckBeforeDepartureHasNoRequiredActionAndReadiesForLineUp() {
        XCTAssertFalse(ChecklistPhase.beforeDeparture.hasMissingRequiredAction(engineStarted: true, engineShutDown: true))
        XCTAssertFalse(ChecklistPhase.beforeDeparture.hasMissingRequiredAction(engineStarted: false, engineShutDown: false))
        XCTAssertEqual(ChecklistPhase.allCases.filter(\.readiesForLineUp), [.beforeDeparture])
    }

    // MARK: - The resolved checklist and the selection

    /// The WT9 in `language` with no network: the bundled JSON of that language, resolved the way
    /// `FlightLauncher.begin` resolves it.
    private func resolveOfflineWT9(_ appState: AppState, language: ChecklistLanguage) async {
        appState.settings.selectedRemoteAircraftId = nil
        appState.settings.selectedAircraft = .wt9Dynamic
        appState.settings.checklistLanguage = language
        let offline = AircraftDataServiceSeamTests.FakeHTTPClient(responseData: Data("offline".utf8), statusCode: 503)
        let service = makeTestAircraftDataService(subscriptionManager: AircraftDataServiceSeamTests.FakeGating(),
                                                  httpClient: offline)
        await appState.loadRemoteChecklistIfNeeded(aircraftDataService: service)
    }

    /// The French checks before departure, which the hard-coded English `WT9ChecklistData` doesn't
    /// have (14 against 13): the highlight points at a different check on the other one.
    private func frenchWT9ChecksBeforeDeparture() throws -> [String] {
        let french = try XCTUnwrap(BundledChecklistService.loadBundledChecklist(for: "wt9-dynamic", language: "fr"))
        let checks = french.items(for: .beforeDeparture).map(\.challenge)
        XCTAssertNotEqual(checks, AircraftType.wt9Dynamic.items(for: .beforeDeparture).map(\.challenge),
                          "Precondition: the French checks differ from the hard-coded English ones")
        return checks
    }

    /// The WT9's checklist in the pilot's language is resolved with no premium aircraft selected, and
    /// every `saveSettings()` dropped it: a Memory test, UTC or map-layer toggle in flight put the
    /// Cockpit back on the hard-coded English checks, under the highlight the pilot was following.
    func testSavingSettingsKeepsTheWT9ChecklistInThePilotsLanguage() async throws {
        let appState = makeTestAppState()
        await resolveOfflineWT9(appState, language: .fr)
        let french = try frenchWT9ChecksBeforeDeparture()
        XCTAssertEqual(appState.activeChecklist.items(for: .beforeDeparture).map(\.challenge), french,
                       "Precondition: the French checklist is the active one")

        appState.settings.learningMode = false
        appState.saveSettings()

        XCTAssertEqual(appState.activeChecklist.items(for: .beforeDeparture).map(\.challenge), french,
                       "a settings save must not swap the checklist being flown")
    }

    /// The same through iCloud: the settings of another device, arriving in flight.
    func testSettingsFromICloudKeepTheWT9ChecklistInThePilotsLanguage() async throws {
        let defaults = makeTestDefaults()
        defaults.set(true, forKey: DataPersistenceManager.syncPreferenceKey)
        let manager = SyncManager(defaults: defaults, backend: StubSyncBackend())
        await manager.engineStartTask?.value
        let appState = makeTestAppState(syncManager: manager)
        await resolveOfflineWT9(appState, language: .fr)
        let french = try frenchWT9ChecksBeforeDeparture()

        var remote = appState.settings
        remote.alwaysUseUTC.toggle()
        await manager.onSettingsUpdated?(remote)

        XCTAssertEqual(appState.activeChecklist.items(for: .beforeDeparture).map(\.challenge), french)
    }

    /// What the reconciliation is there for: a premium checklist never outlives a switch to the WT9,
    /// which shows its own until its own loads.
    func testSwitchingToTheWT9DropsThePremiumChecklist() async throws {
        let appState = makeTestAppState()
        try await resolvePA28(appState)
        XCTAssertEqual(appState.activeChecklist.registration, "HB-PFA", "Precondition: the PA-28 is resolved")

        XCTAssertTrue(appState.selectAircraft(id: AircraftType.wt9Dynamic.serverId, available: []))

        XCTAssertNil(appState.resolvedRemoteChecklist)
        XCTAssertEqual(appState.activeChecklist.registration, "F-HVXA")
        XCTAssertEqual(appState.activeChecklist.stallSpeed, AircraftType.wt9Dynamic.stallSpeed)
    }

    // MARK: - The checklist being flown and a selection synced from another device

    /// A device on iCloud sync, as the app runs it, with its own datastore and defaults.
    private func makeSyncedDevice(datastore: DataPersistenceManager,
                                  defaults: UserDefaults) async -> (AppState, SyncManager) {
        defaults.set(true, forKey: DataPersistenceManager.syncPreferenceKey)
        let manager = SyncManager(defaults: defaults, backend: StubSyncBackend())
        await manager.engineStartTask?.value
        return (makeTestAppState(datastore: datastore, defaults: defaults, syncManager: manager), manager)
    }

    /// Another device's settings record, arriving in flight with `select` applied to it: the pilot's
    /// iPhone on the same iCloud account, say, with another aircraft picked on it.
    private func deliverSettings(to manager: SyncManager, from appState: AppState,
                                 _ select: (inout AppSettings) -> Void) async {
        var remote = appState.settings
        select(&remote)
        await manager.onSettingsUpdated?(remote)
    }

    /// A PA-28 flight under way, then another device's settings with the WT9 selected.
    private func startPA28FlightThenSyncTheWT9(on appState: AppState, manager: SyncManager) async throws {
        try await resolvePA28(appState)
        appState.startFlight(withAircraft: "HB-PFA", aircraftRegistration: "HB-PFA", aircraftType: "PA28")
        XCTAssertTrue(appState.isFlightActive, "Precondition: the PA-28 flight started")
        await deliverSettings(to: manager, from: appState) {
            $0.selectedRemoteAircraftId = nil
            $0.selectedAircraft = .wt9Dynamic
        }
    }

    /// A PA-28 in flight, and another device picks the WT9. The Cockpit must keep the PA-28's checks
    /// and speeds: the WT9's hard-coded ones are another aircraft's (stall 42 kt against 50 kt).
    func testASyncedWT9SelectionLeavesThePremiumChecklistInFlight() async throws {
        let (appState, manager) = await makeSyncedDevice(datastore: makeTestDatastore(), defaults: makeTestDefaults())
        try await startPA28FlightThenSyncTheWT9(on: appState, manager: manager)

        let active = appState.activeChecklist
        XCTAssertEqual(active.registration, "HB-PFA", "the Cockpit must name the aircraft being flown")
        XCTAssertEqual(active.stallSpeed, 50, "the stall speed must be the PA-28's")
        XCTAssertEqual(active.targetSpeed(for: .climb), 79, "the climb target must be the PA-28's")
        XCTAssertEqual(active.items(for: .preflight).map(\.challenge), ["PA28 PREFLIGHT ITEM"])
        XCTAssertTrue(active.items(for: .engineStart).isEmpty, "no WT9 check may show on the PA-28")
        XCTAssertTrue(appState.activeAircraftIsPremium,
                      "Companion's text gate must still see the premium checklist on screen")
    }

    /// The pick from the other device isn't lost: it is the aircraft once the flight is over.
    func testASelectionSyncedInFlightTakesOverOnceTheFlightIsOver() async throws {
        let (appState, manager) = await makeSyncedDevice(datastore: makeTestDatastore(), defaults: makeTestDefaults())
        try await startPA28FlightThenSyncTheWT9(on: appState, manager: manager)

        appState.cancelFlight()

        XCTAssertNil(appState.flightAircraft)
        XCTAssertNil(appState.settings.selectedRemoteAircraftId)
        XCTAssertEqual(appState.activeChecklist.registration, "F-HVXA")
        XCTAssertFalse(appState.activeAircraftIsPremium)
    }

    /// A WT9 flight in French, and another device picks the PA-28 in English. The checks on screen
    /// stay the WT9's, and the crash checkpoint records the flight's aircraft and language.
    func testASyncedPremiumSelectionStaysOutOfTheWT9FlightsCheckpoint() async throws {
        let (appState, manager) = await makeSyncedDevice(datastore: makeTestDatastore(), defaults: makeTestDefaults())
        await resolveOfflineWT9(appState, language: .fr)
        let french = try frenchWT9ChecksBeforeDeparture()
        appState.startFlight(withAircraft: "F-HVXA", aircraftRegistration: "F-HVXA", aircraftType: "WT9")

        await deliverSettings(to: manager, from: appState) {
            $0.selectedRemoteAircraftId = "pa28-181"
            $0.checklistLanguage = .en
        }

        XCTAssertEqual(appState.activeChecklist.items(for: .beforeDeparture).map(\.challenge), french)
        let checkpoint = ActiveFlightState(flight: try XCTUnwrap(appState.currentFlight), from: appState)
        XCTAssertNil(checkpoint.selectedRemoteAircraftId,
                     "the checkpoint must re-resolve the aircraft being flown, not the one picked elsewhere")
        XCTAssertEqual(checkpoint.selectedAircraft, .wt9Dynamic)
        XCTAssertEqual(checkpoint.checklistLanguage, "fr")
    }

    /// The same WT9 flight, then a crash (jetsam on a long flight) and a relaunch with no network,
    /// which reloads the flight's checklist as `AeroCheckApp` does. The restored WT9 flight must come
    /// back on the WT9's French checks, not on an unresolved PA-28 (an empty Cockpit).
    func testACrashAfterASyncedPremiumSelectionRestoresTheWT9Checklist() async throws {
        let datastore = makeTestDatastore()
        let defaults = makeTestDefaults()
        let (source, manager) = await makeSyncedDevice(datastore: datastore, defaults: defaults)
        await resolveOfflineWT9(source, language: .fr)
        let french = try frenchWT9ChecksBeforeDeparture()
        source.startFlight(withAircraft: "F-HVXA", aircraftRegistration: "F-HVXA", aircraftType: "WT9")
        await deliverSettings(to: manager, from: source) {
            $0.selectedRemoteAircraftId = "pa28-181"
            $0.checklistLanguage = .en
        }
        source.saveActiveFlightState()

        let relaunched = makeTestAppState(datastore: datastore, defaults: defaults)
        XCTAssertTrue(relaunched.isFlightActive, "Precondition: the flight is restored")
        XCTAssertEqual(relaunched.currentFlight?.aircraftRegistration, "F-HVXA")
        let offline = AircraftDataServiceSeamTests.FakeHTTPClient(responseData: Data("offline".utf8), statusCode: 503)
        await relaunched.loadFlightChecklistIfNeeded(
            aircraftDataService: makeTestAircraftDataService(subscriptionManager: AircraftDataServiceSeamTests.FakeGating(),
                                                             httpClient: offline))

        XCTAssertEqual(relaunched.activeChecklist.items(for: .beforeDeparture).map(\.challenge), french,
                       "the restored WT9 flight must show the WT9's checks, in its own language")

        relaunched.clearActiveFlightState()
        relaunched.isFlightActive = false
        source.isFlightActive = false
    }

    /// A PA-28 flight, the WT9 synced in, then a crash. The restored flight has the PA-28's checklist from the first
    /// frame, from the file kept beside the checkpoint (review ST11-01), never the selected WT9's. A checkpoint
    /// with no such file (written before 6.11.1) shows nothing until its checklist is back (ARCH-08), and the
    /// launch fetches the PA-28's, not the selected WT9's.
    func testARestoredPremiumFlightReloadsItsOwnChecklist() async throws {
        let datastore = makeTestDatastore()
        let defaults = makeTestDefaults()
        let (source, manager) = await makeSyncedDevice(datastore: datastore, defaults: defaults)
        try await startPA28FlightThenSyncTheWT9(on: source, manager: manager)
        source.saveActiveFlightState()
        source.flushPendingCheckpoint()

        let withFile = makeTestAppState(datastore: datastore, defaults: defaults)
        XCTAssertEqual(withFile.activeChecklist.registration, "HB-PFA", "the PA-28's own checklist at once")
        XCTAssertEqual(withFile.activeChecklist.stallSpeed, 50)
        withFile.isFlightActive = false
        try FileManager.default.removeItem(at: datastore.activeFlightChecklistURL)

        let relaunched = makeTestAppState(datastore: datastore, defaults: defaults)
        XCTAssertEqual(relaunched.activeChecklist.source, .unresolved, "nothing, never the WT9, until it loads")
        let http = AircraftDataServiceSeamTests.FakeHTTPClient(responseData: try Self.pa28ChecklistResponse())
        await relaunched.loadFlightChecklistIfNeeded(
            aircraftDataService: makeTestAircraftDataService(subscriptionManager: AircraftDataServiceSeamTests.FakeGating(),
                                                             httpClient: http))

        let paths = http.capturedRequests.compactMap { $0.url?.path }
        XCTAssertFalse(paths.isEmpty)
        XCTAssertTrue(paths.allSatisfy { $0.contains("/aircraft/pa28-181/") }, "fetched \(paths)")
        XCTAssertEqual(relaunched.activeChecklist.registration, "HB-PFA")
        XCTAssertEqual(relaunched.activeChecklist.stallSpeed, 50)

        relaunched.clearActiveFlightState()
        relaunched.isFlightActive = false
        source.isFlightActive = false
    }
}

/// The PA-28 as the API serves it, for the tests that fly one.
extension ActiveChecklistTests {
    static func pa28ChecklistResponse() throws -> Data {
        Data(#"{"success":true,"data":"#.utf8) + (try JSONEncoder().encode(makePA28Checklist())) + Data("}".utf8)
    }
}

extension XCTestCase {
    /// The PA-28 selected and its checklist resolved, the way `FlightLauncher.begin` resolves it: a
    /// premium flight can start once this has run.
    @MainActor
    func resolvePA28(_ appState: AppState) async throws {
        appState.settings.selectedRemoteAircraftId = "pa28-181"
        let http = AircraftDataServiceSeamTests.FakeHTTPClient(responseData: try ActiveChecklistTests.pa28ChecklistResponse())
        let service = makeTestAircraftDataService(subscriptionManager: AircraftDataServiceSeamTests.FakeGating(),
                                                  httpClient: http)
        await appState.loadRemoteChecklistIfNeeded(aircraftDataService: service)
    }
}

/// PR-20 / Task 2.E5: the bundled WT9 EN and FR checklists must carry byte-identical technical /
/// numeric data — aviation data is language-independent (ICAO). Guards the recurring EN/FR
/// `targetSpeeds` divergence on the free default aircraft.
final class BundledChecklistParityTests: XCTestCase {

    func testBundledWT9NumericFieldsAreLanguageIdentical() {
        guard let en = BundledChecklistService.loadBundledChecklist(for: "wt9-dynamic", language: "en"),
              let fr = BundledChecklistService.loadBundledChecklist(for: "wt9-dynamic", language: "fr") else {
            return XCTFail("Both bundled WT9 checklists (en, fr) must load")
        }

        // Parity is only meaningful within the same revision. The version carries a trailing
        // language letter by GVMP convention (2.1e = english, 2.1f = français), and a correction of one
        // language's text adds a suffix to it (2.1f-2), so compare the numeric revision only.
        func revision(_ version: String) -> Substring { version.prefix { $0.isNumber || $0 == "." } }
        XCTAssertFalse(revision(en.version).isEmpty, "The version must start with the club's revision")
        XCTAssertEqual(revision(en.version), revision(fr.version),
                       "EN/FR bundled WT9 must be the same numeric revision (the e/f suffix is the language)")

        // Numeric / technical fields — identical across languages.
        XCTAssertEqual(en.stallSpeed, fr.stallSpeed, "stallSpeed must match")
        XCTAssertEqual(en.pageCount, fr.pageCount, "pageCount must match")
        XCTAssertEqual(en.hasParachute, fr.hasParachute, "hasParachute must match")
        XCTAssertEqual(en.targetSpeeds, fr.targetSpeeds, "targetSpeeds must not diverge between EN and FR")
        XCTAssertEqual(en.learningModeVisibleCount, fr.learningModeVisibleCount, "learningModeVisibleCount must match")
        XCTAssertEqual(en.crosswindLimitsTuple.takeoff, fr.crosswindLimitsTuple.takeoff, "crosswind takeoff limit must match")
        XCTAssertEqual(en.crosswindLimitsTuple.landing, fr.crosswindLimitsTuple.landing, "crosswind landing limit must match")

        // Speed references: same name→value pairs (only the descriptions are localized).
        let enPairs = en.speeds.map { [$0.name, $0.value] }.sorted { $0[0] < $1[0] }
        let frPairs = fr.speeds.map { [$0.name, $0.value] }.sorted { $0[0] < $1[0] }
        XCTAssertEqual(enPairs, frPairs, "Speed reference values must be identical across languages")
    }

    /// A correction of our transcription keeps the club's revision and adds a suffix. An install that has the
    /// earlier file must take the corrected one, and never go back.
    func testACorrectedChecklistIsNewerThanTheRevisionItCorrects() {
        for (corrected, earlier) in [("2.1f-2", "2.1f"), ("2.1e-2", "2.1e"), ("01/25-2", "01/25"), ("01/25-3", "01/25-2")] {
            XCTAssertTrue(BundledChecklistService.isNewer(corrected, than: earlier), "\(corrected) over \(earlier)")
            XCTAssertFalse(BundledChecklistService.isNewer(earlier, than: corrected), "\(earlier) over \(corrected)")
        }
        XCTAssertFalse(BundledChecklistService.isNewer("2.1f-2", than: "2.1f-2"))
    }

    /// The WT9 exists twice: as JSON (`Resources/wt9-dynamic-bundled*.json`, the normal path) and as
    /// Swift statics in `WT9ChecklistData` (the `.bundled` fallback, reached before the async
    /// checklist resolve completes and whenever the JSON fails to load). Nothing linked the two, and
    /// they silently drifted: when the JSON target speeds were corrected to the AFM values the Swift
    /// copy kept the superseded figures, so the fallback path showed a climb target of 55 kt instead
    /// of 70 kt (Vy) — wrong reference airspeeds, presented identically to the correct ones.
    ///
    /// This is the guard that makes the two copies fail loudly instead of diverging in silence.
    func testBundledWT9SwiftStaticsMatchBundledJSON() throws {
        let json = try XCTUnwrap(
            BundledChecklistService.loadBundledChecklist(for: "wt9-dynamic", language: "en"),
            "Bundled WT9 EN JSON must load"
        )

        for phase in ChecklistPhase.allCases {
            XCTAssertEqual(
                AircraftType.wt9Dynamic.targetSpeed(for: phase),
                json.targetSpeed(for: phase),
                "targetSpeed drift for phase .\(phase): WT9ChecklistData disagrees with the bundled JSON"
            )
        }

        XCTAssertEqual(
            AircraftType.wt9Dynamic.stallSpeed, json.stallSpeed,
            "stallSpeed drift between WT9ChecklistData and the bundled JSON"
        )

        // Speed reference values must agree name-for-name. Descriptions are localized copy and the
        // JSON collapses the two VA weights into one row, so compare the name→value set only.
        let staticValues = Set(AircraftType.wt9Dynamic.speeds.map { "\($0.name)=\($0.value)" })
        let jsonValues = Set(json.speeds.map { "\($0.name)=\($0.value)" })
        for name in ["Vso", "Vs", "Vr", "Vx", "Vy", "Vcc", "Vfe", "Vbg"] {
            let staticEntry = staticValues.first { $0.hasPrefix("\(name)=") }
            let jsonEntry = jsonValues.first { $0.hasPrefix("\(name)=") }
            XCTAssertEqual(staticEntry, jsonEntry, "Speed \(name) drifted between the Swift statics and the JSON")
        }
    }

    func testTheLanguageNoticeComesOnce() {
        let defaults = UserDefaults(suiteName: "LanguageNotice")!
        defer { defaults.removePersistentDomain(forName: "LanguageNotice") }
        XCTAssertTrue(AppState.firstLanguageNotice(for: "cap10-c", language: "fr", defaults: defaults))
        XCTAssertFalse(AppState.firstLanguageNotice(for: "cap10-c", language: "fr", defaults: defaults))
        XCTAssertTrue(AppState.firstLanguageNotice(for: "pa18-150", language: "fr", defaults: defaults))
    }
}
