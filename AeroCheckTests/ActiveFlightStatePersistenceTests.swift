import XCTest
@testable import AeroCheck

/// Crash-recovery / durable-checkpoint tests for the active flight session. (PERF-02, PERF-13, ARCH-08)
///
/// These cover the safety-critical promise that a foreground crash/OOM mid-flight cannot lose the
/// recorded GPS track, that the type-safe snapshot round-trips every phase/status without loss, and
/// that a restored premium flight never silently falls back to the bundled WT9 content.
@MainActor
final class ActiveFlightStatePersistenceTests: XCTestCase {

    /// This test's own device. Every AppState below launches on it, so a second one is a relaunch
    /// that finds the first one's checkpoint. It used to be the shared simulator container: setUp and
    /// tearDown deleted the app's REAL crash-recovery checkpoint, and a test wrote a corrupt one over
    /// it. Both are removed with the test, so nothing leaks into the next one either.
    private var datastore: DataPersistenceManager!
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        datastore = makeTestDatastore()
        defaults = makeTestDefaults()
    }

    /// A launch on this test's device.
    private func launch() -> AppState {
        makeTestAppState(datastore: datastore, defaults: defaults)
    }

    /// Whether this test's device holds a crash-recovery checkpoint.
    private var hasCheckpoint: Bool {
        FileManager.default.fileExists(atPath: datastore.activeFlightStateURL.path)
    }

    private func makePoint(_ lat: Double, _ lon: Double, speed: Double = 50) -> GPSPoint {
        GPSPoint(latitude: lat, longitude: lon, altitude: 1500, speed: speed, course: 90)
    }

    private func startWT9Flight(on appState: AppState) {
        appState.settings.selectedRemoteAircraftId = nil
        appState.settings.selectedAircraft = .wt9Dynamic
        appState.startFlight(
            withAircraft: "F-HVXA", aircraftRegistration: "F-HVXA", aircraftType: "WT9"
        )
    }

    /// A checkpoint write queued just before the clear must never resurrect the file.
    ///
    /// `persistActiveFlightState` writes on a background serial queue (PR-12);
    /// `clearActiveFlightState` used to delete the file immediately, so a write queued
    /// moments earlier landed AFTER the delete and brought the checkpoint back. In
    /// production that resurrects a CANCELLED flight as a phantom "Flight Restored" on
    /// next launch (RES-12 only guards flights that reached endFlight()); in the test
    /// host it leaked phantom checkpoints into the shared simulator container — observed
    /// live 2026-08-02 as a restored 1970-epoch flight from BlockTimeBackdatingTests,
    /// which does call cancelFlight() and still leaked. The clear now flushes the queue
    /// first, making it a strict barrier.
    func testClearWinsOverQueuedCheckpointWrite() {
        let appState = launch()
        startWT9Flight(on: appState)
        appState.recordEngineStart()          // checkpointActiveFlight(force:) → ASYNC write queued
        appState.cancelFlight()               // clear must flush the queue before deleting
        appState.flushPendingCheckpoint()     // drain anything that could still be in flight
        XCTAssertFalse(hasCheckpoint,
                       "a queued checkpoint write must never resurrect a cleared checkpoint")
    }

    /// Encode → decode → restore preserves the flight, phase, and the typed status/highlight maps.
    func testSnapshotRoundTripPreservesState() throws {
        let source = launch()
        startWT9Flight(on: source)
        source.currentPhase = .cruise
        source.highestCompletedPhase = .climb
        source.phaseCompletionStatus = [
            .preflight: .completed, .taxi: .skipped, .runup: .missingAction,
        ]
        source.currentHighlightedItem = [.cruise: 3]
        source.currentFlight?.gpsTrack = [makePoint(47.0, 8.0), makePoint(47.1, 8.1)]

        let flight = try XCTUnwrap(source.currentFlight)
        let snapshot = ActiveFlightState(flight: flight, from: source)

        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
        let decoded = try decoder.decode(ActiveFlightState.self, from: encoder.encode(snapshot))

        let restored = launch()
        decoded.restore(to: restored)

        XCTAssertTrue(restored.isFlightActive)
        XCTAssertEqual(restored.currentFlight?.id, flight.id)
        XCTAssertEqual(restored.currentFlight?.gpsTrack.count, 2)
        XCTAssertEqual(restored.currentPhase, .cruise)
        XCTAssertEqual(restored.highestCompletedPhase, .climb)
        XCTAssertEqual(restored.phaseCompletionStatus[.preflight], .completed)
        XCTAssertEqual(restored.phaseCompletionStatus[.taxi], .skipped)
        XCTAssertEqual(restored.phaseCompletionStatus[.runup], .missingAction)
        XCTAssertEqual(restored.currentHighlightedItem[.cruise], 3)

        restored.clearActiveFlightState()
        restored.isFlightActive = false
        source.isFlightActive = false
    }

    /// Every `PhaseCompletionStatus` case survives the typed-map round trip. Because the snapshot
    /// stores the enums directly, a newly-added case is a compile error here rather than a silent
    /// drop — this test documents that contract. (ARCH-08)
    func testAllCompletionStatusesRoundTrip() throws {
        let all: [ChecklistPhase: PhaseCompletionStatus] = [
            .preflight: .notStarted, .taxi: .completed, .runup: .skipped, .climb: .missingAction,
        ]
        let data = try JSONEncoder().encode(all)
        let decoded = try JSONDecoder().decode([ChecklistPhase: PhaseCompletionStatus].self, from: data)
        XCTAssertEqual(decoded, all)
        // Guard: exercise all four known cases so adding one without updating callers is visible.
        for status in [PhaseCompletionStatus.notStarted, .completed, .skipped, .missingAction] {
            XCTAssertEqual(PhaseCompletionStatus(rawValue: status.rawValue), status)
        }
    }

    /// Simulated foreground crash: a flight records points and is checkpointed; a brand-new
    /// AppState (the "relaunch") restores the full track from the durable file. (PERF-02)
    func testCrashRecoveryRestoresTrackFromFile() throws {
        let source = launch()
        startWT9Flight(on: source)
        for i in 0..<30 {
            source.addGPSPoint(makePoint(47.0 + Double(i) * 0.001, 8.0))
        }
        // Final synchronous checkpoint so the file reflects all 30 points before "relaunch".
        source.saveActiveFlightState()

        let expectedCount = try XCTUnwrap(source.currentFlight?.gpsTrack.count)
        let flightId = source.currentFlight?.id
        XCTAssertEqual(expectedCount, 30)

        // A new AppState restores from disk in its initializer.
        let relaunched = launch()
        XCTAssertTrue(relaunched.isFlightActive, "A crashed flight should be restored on relaunch")
        XCTAssertEqual(relaunched.currentFlight?.id, flightId)
        XCTAssertEqual(relaunched.currentFlight?.gpsTrack.count, expectedCount,
                       "The full recorded track must survive a crash")

        relaunched.clearActiveFlightState()
        relaunched.isFlightActive = false
        source.isFlightActive = false
    }

    /// A throttled checkpoint is written during flight without an explicit save (independent of
    /// scenePhase), so a crash before any background transition still recovers the track. (PERF-02)
    func testCheckpointWrittenDuringFlightWithoutExplicitSave() throws {
        let source = launch()
        startWT9Flight(on: source)
        XCTAssertFalse(hasCheckpoint, "No checkpoint before any points")

        // Enough points to cross the throttle threshold (20) at least once.
        for i in 0..<25 {
            source.addGPSPoint(makePoint(47.0 + Double(i) * 0.001, 8.0))
        }
        // The throttled checkpoint write now runs off the main actor (PR-12); wait for it to land.
        source.flushPendingCheckpoint()
        XCTAssertTrue(hasCheckpoint,
                      "A checkpoint should exist mid-flight without any scenePhase/explicit save")

        source.clearActiveFlightState()
        source.isFlightActive = false
    }

    /// PERF-29: the snapshot is slim (no inline track) and the track delta file only grows —
    /// per-checkpoint work is O(new points), not O(whole track).
    func testIncrementalCheckpointKeepsSnapshotSlimAndDeltaAppendOnly() throws {
        let source = launch()
        startWT9Flight(on: source)
        for i in 0..<25 { source.addGPSPoint(makePoint(47.0 + Double(i) * 0.001, 8.0)) }
        source.saveActiveFlightState()
        source.flushPendingCheckpoint()

        let deltaURL = datastore.activeFlightTrackDeltaURL
        let sizeAfterFirst = (try? Data(contentsOf: deltaURL))?.count ?? 0
        XCTAssertGreaterThan(sizeAfterFirst, 0, "Delta file should exist after a checkpoint")

        for i in 25..<50 { source.addGPSPoint(makePoint(47.0 + Double(i) * 0.001, 8.0)) }
        source.saveActiveFlightState()
        source.flushPendingCheckpoint()

        let sizeAfterSecond = (try? Data(contentsOf: deltaURL))?.count ?? 0
        XCTAssertGreaterThan(sizeAfterSecond, sizeAfterFirst, "Delta file must grow, never rewrite")

        // The snapshot itself must be slim: no inline GPS track.
        let snapshotData = try XCTUnwrap(datastore.loadActiveFlightStateData())
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
        let snapshot = try decoder.decode(ActiveFlightState.self, from: snapshotData)
        XCTAssertEqual(snapshot.schemaVersion, ActiveFlightState.currentSchemaVersion)
        XCTAssertTrue(snapshot.flight.gpsTrack.isEmpty, "v3 snapshots must not carry the track inline")

        // Recovery merges the delta (deduped by id) back into the flight.
        let relaunched = launch()
        XCTAssertTrue(relaunched.isFlightActive)
        XCTAssertEqual(relaunched.currentFlight?.gpsTrack.count, 50,
                       "The full track must be rebuilt from the delta file")

        relaunched.clearActiveFlightState()
        relaunched.isFlightActive = false
        source.isFlightActive = false
    }

    /// PERF-29: a crash can tear the last delta line mid-append; recovery must skip the torn tail
    /// and keep every complete point rather than failing.
    func testTornDeltaTailIsTolerated() throws {
        let source = launch()
        startWT9Flight(on: source)
        for i in 0..<30 { source.addGPSPoint(makePoint(46.0 + Double(i) * 0.001, 7.0)) }
        source.saveActiveFlightState()
        source.flushPendingCheckpoint()

        // Simulate a torn write: garbage partial JSON with no trailing newline.
        let deltaURL = datastore.activeFlightTrackDeltaURL
        let handle = try FileHandle(forWritingTo: deltaURL)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("{\"latitude\":46.5,\"longi".utf8))
        try handle.close()

        let relaunched = launch()
        XCTAssertTrue(relaunched.isFlightActive)
        XCTAssertEqual(relaunched.currentFlight?.gpsTrack.count, 30,
                       "A torn tail line must be skipped, not fail the whole recovery")

        relaunched.clearActiveFlightState()
        relaunched.isFlightActive = false
        source.isFlightActive = false
    }

    /// PERF-29: a legacy v2 checkpoint (full track inline, written by an older build) still restores.
    func testLegacyV2FullSnapshotRestores() throws {
        let source = launch()
        startWT9Flight(on: source)
        source.currentFlight?.gpsTrack = (0..<12).map { makePoint(45.0 + Double($0) * 0.001, 6.0) }
        let flight = try XCTUnwrap(source.currentFlight)
        var snapshot = ActiveFlightState(flight: flight, from: source)
        snapshot.schemaVersion = ActiveFlightState.legacyFullTrackSchemaVersion

        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601
        try DataPersistenceManager.writeActiveFlightStateData(
            try encoder.encode(snapshot), to: datastore.activeFlightStateURL
        )

        let relaunched = launch()
        XCTAssertTrue(relaunched.isFlightActive)
        XCTAssertEqual(relaunched.currentFlight?.gpsTrack.count, 12,
                       "A v2 snapshot's inline track must restore unchanged")

        relaunched.clearActiveFlightState()
        relaunched.isFlightActive = false
        source.isFlightActive = false
    }

    /// A restored *premium* flight reports its checklist as unresolved — never the silent WT9
    /// fallback. (ARCH-01 / ARCH-08)
    func testRestoredPremiumFlightDoesNotFallBackToWT9() async throws {
        let source = launch()
        // A PA-28 flight. (Selecting it after a WT9 start no longer makes one: the checkpoint records
        // the aircraft the flight started on.)
        try await resolvePA28(source)
        source.startFlight(withAircraft: "HB-PFA", aircraftRegistration: "HB-PFA", aircraftType: "PA28")
        let flight = try XCTUnwrap(source.currentFlight)
        let snapshot = ActiveFlightState(flight: flight, from: source)

        let restored = launch()
        snapshot.restore(to: restored)

        XCTAssertEqual(restored.settings.selectedRemoteAircraftId, "pa28-181")
        XCTAssertFalse(restored.isPremiumChecklistResolved,
                       "Restored premium flight must be unresolved, not silently WT9")
        XCTAssertEqual(restored.activeChecklist.source, .unresolved)

        restored.clearActiveFlightState()
        restored.isFlightActive = false
        source.isFlightActive = false
    }

    /// Rewrites the checkpoint on this device as if it were written `age` ago.
    private func ageCheckpoint(by age: TimeInterval) throws {
        let url = datastore.activeFlightStateURL
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        object["savedAt"] = ISO8601DateFormatter().string(from: Date().addingTimeInterval(-age))
        try DataPersistenceManager.writeActiveFlightStateData(
            try JSONSerialization.data(withJSONObject: object), to: url)
    }

    /// A checkpoint more than a day old at launch: its flight goes to the logbook, ended at its last recorded point,
    /// and the pilot is told once. It was deleted with its whole track, and nothing said so (the author's decision
    /// d8). The selection is left alone. (review ST11-07)
    // MARK: - END FLIGHT's safety net (review ST11-03)

    /// Makes every flight write fail, as a full disk does: the flights folder becomes a file. Undone by `repair`.
    private func breakFlightWrites() throws {
        try FileManager.default.removeItem(at: datastore.flightsDirectory)
        try Data("not a folder".utf8).write(to: datastore.flightsDirectory)
    }

    private func repairFlightWrites() throws {
        try FileManager.default.removeItem(at: datastore.flightsDirectory)
        try FileManager.default.createDirectory(at: datastore.flightsDirectory, withIntermediateDirectories: true)
    }

    private func flyAFewPoints(on appState: AppState) {
        for i in 0..<5 { appState.addGPSPoint(makePoint(47.0 + Double(i) * 0.001, 8.0)) }
        appState.saveActiveFlightState()
        appState.flushPendingCheckpoint()
    }

    /// END FLIGHT's write fails: the pilot is told, the checkpoint stays, and the next launch brings the flight back
    /// to be saved, never lost.
    func testAFailedSaveAtEndFlightKeepsTheCheckpointAndTheFlightComesBack() throws {
        let appState = launch()
        startWT9Flight(on: appState)
        flyAFewPoints(on: appState)
        let flightId = try XCTUnwrap(appState.currentFlight?.id)
        try breakFlightWrites()

        appState.endFlight()
        appState.flushPendingCheckpoint()
        XCTAssertNotNil(appState.flightSaveError, "the pilot is told")
        XCTAssertTrue(hasCheckpoint, "the checkpoint, the flight's only copy, stays")

        try repairFlightWrites()
        let relaunched = launch()
        XCTAssertTrue(relaunched.isFlightActive, "the flight comes back")
        XCTAssertEqual(relaunched.currentFlight?.id, flightId)
        relaunched.clearActiveFlightState()
        relaunched.isFlightActive = false
    }

    /// After a failed save, START FLIGHT in the same session saves the earlier flight first: its start clears the
    /// checkpoint that was the flight's only copy, and the flight was gone.
    func testStartAfterAFailedSaveSavesTheEarlierFlightFirst() throws {
        let appState = launch()
        startWT9Flight(on: appState)
        flyAFewPoints(on: appState)
        let earlier = try XCTUnwrap(appState.currentFlight)
        try breakFlightWrites()
        appState.endFlight()
        XCTAssertNotNil(appState.flightSaveError)

        try repairFlightWrites()
        startWT9Flight(on: appState)
        XCTAssertTrue(datastore.flightFileExists(for: earlier), "the earlier flight is on disk before its checkpoint goes")
        XCTAssertNil(appState.flightSaveError)
        appState.cancelFlight()
    }

    /// The save fails at END FLIGHT and again at the next START (the disk still full): the new flight starts as
    /// usual, the unsaved flight's checkpoint is set aside rather than cleared, and the next launch puts it in the
    /// logbook, ended when it was, and says so. The next flight's first checkpoint replaced it. (the author, 21 Dec)
    func testWhenTheRetryAtStartFailsTooTheFlightIsSetAsideAndSavedAtTheNextLaunch() throws {
        let appState = launch()
        startWT9Flight(on: appState)
        flyAFewPoints(on: appState)
        let earlierId = try XCTUnwrap(appState.currentFlight?.id)
        try breakFlightWrites()
        appState.endFlight()
        let endedAt = try XCTUnwrap(appState.flights.first { $0.id == earlierId }?.stopTime)

        startWT9Flight(on: appState)
        XCTAssertTrue(appState.isFlightActive, "the new flight starts: the checklist never waits on the logbook")
        let aside = try FileManager.default.contentsOfDirectory(atPath: datastore.asideFlightsDirectory.path)
        XCTAssertEqual(aside.count, 1, "the unsaved flight's checkpoint is set aside")
        appState.cancelFlight()

        // Still no room at the next launch: it stays aside.
        let stillFull = launch()
        XCTAssertNil(stillFull.dayOldFlightSavedNotice)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: datastore.asideFlightsDirectory.path).count, 1)

        try repairFlightWrites()
        let relaunched = launch()
        XCTAssertFalse(relaunched.isFlightActive)
        let saved = try XCTUnwrap(datastore.loadFlights().first { $0.id == earlierId }, "the flight is in the logbook")
        XCTAssertEqual(saved.gpsTrack.count, 5, "with its track")
        XCTAssertEqual(try XCTUnwrap(saved.stopTime).timeIntervalSince1970, endedAt.timeIntervalSince1970, accuracy: 1,
                       "ended when it was")
        XCTAssertNotNil(relaunched.dayOldFlightSavedNotice, "and the pilot is told")
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: datastore.asideFlightsDirectory.path).isEmpty)
        XCTAssertFalse(hasCheckpoint)
    }

    /// A checkpoint beside the flight it describes, saved already (a kill between the write and the clear), is dropped
    /// at the next launch: restored, the flight would be logged twice. (RES-12)
    func testACheckpointBesideItsSavedFlightIsDroppedNotResumed() throws {
        let appState = launch()
        startWT9Flight(on: appState)
        flyAFewPoints(on: appState)
        let flight = try XCTUnwrap(appState.currentFlight)
        XCTAssertTrue(datastore.saveFlight(flight))
        appState.isFlightActive = false

        let relaunched = launch()
        XCTAssertFalse(relaunched.isFlightActive)
        XCTAssertFalse(hasCheckpoint)
    }

    func testADayOldCheckpointIsSavedToTheLogbookNotDeleted() throws {
        let source = launch()
        startWT9Flight(on: source)
        let start = Date().addingTimeInterval(-50 * 3600)
        source.currentFlight?.startTime = start
        let last = start.addingTimeInterval(40 * 60)
        for i in 0..<30 {
            let time = start.addingTimeInterval(Double(i) * 80)
            source.addGPSPoint(GPSPoint(latitude: 47.0 + Double(i) * 0.001, longitude: 8.0, altitude: 1500,
                                        timestamp: i == 29 ? last : time, speed: 50, course: 90))
        }
        source.saveActiveFlightState()
        let flightId = try XCTUnwrap(source.currentFlight?.id)
        source.isFlightActive = false
        try ageCheckpoint(by: 49 * 3600)

        let relaunched = launch()
        XCTAssertFalse(relaunched.isFlightActive, "A day-old flight is not resumed")
        XCTAssertFalse(hasCheckpoint, "The checkpoint goes once the flight is written")
        let saved = try XCTUnwrap(datastore.loadFlights().first { $0.id == flightId }, "The flight is in the logbook")
        XCTAssertEqual(saved.gpsTrack.count, 30, "with its whole track")
        XCTAssertEqual(try XCTUnwrap(saved.stopTime).timeIntervalSince1970, last.timeIntervalSince1970, accuracy: 1,
                       "ended at its last recorded point, not at the launch")
        XCTAssertNotNil(relaunched.dayOldFlightSavedNotice, "and the pilot is told")
        XCTAssertNil(relaunched.flightSaveError)

        // Said once: the next launch finds nothing.
        let again = launch()
        XCTAssertNil(again.dayOldFlightSavedNotice)
        XCTAssertEqual(datastore.loadFlights().filter { $0.id == flightId }.count, 1, "and saves it once")
    }

    /// A checkpoint under a day old still resumes. (review ST11-07)
    func testACheckpointUnderADayOldStillResumes() throws {
        let source = launch()
        startWT9Flight(on: source)
        source.addGPSPoint(makePoint(47.0, 8.0))
        source.saveActiveFlightState()
        source.isFlightActive = false
        try ageCheckpoint(by: 23 * 3600)

        let relaunched = launch()
        XCTAssertTrue(relaunched.isFlightActive)
        XCTAssertNil(relaunched.dayOldFlightSavedNotice)
        relaunched.clearActiveFlightState()
        relaunched.isFlightActive = false
    }

    /// A launch on this test's device, read and let go.
    private func relaunched<T>(_ read: (AppState) -> T) -> T {
        let appState = launch()
        defer { appState.isFlightActive = false }
        return read(appState)
    }

    /// CHECK, NEXT, a jump back and forth and a touch-and-go pressed by hand are on disk at once, with no GPS fix to
    /// carry them: parked at the run-up nothing else wrote the checkpoint for minutes, and a kill brought the run-up
    /// back open, or a landing short. (review ST11-21)
    func testTicksPhasesAndLandingsPressedByHandAreOnDiskAtOnce() throws {
        let source = launch()
        startWT9Flight(on: source)
        source.advanceHighlightedItem(learningMode: true)
        source.advanceHighlightedItem(learningMode: true)
        source.flushPendingCheckpoint()
        XCTAssertEqual(relaunched { $0.currentHighlightedItem[.preflight] }, 2, "two ticks, no fix: on disk")
        XCTAssertTrue(source.isFlightActive)

        source.markLastItemComplete(learningMode: true)
        source.nextPhase()
        source.flushPendingCheckpoint()
        XCTAssertEqual(relaunched { $0.currentPhase }, source.currentPhase, "NEXT: on disk")

        source.goToPhase(.cruise)
        source.previousPhase()
        source.flushPendingCheckpoint()
        XCTAssertEqual(relaunched { $0.currentPhase }, .climb, "a jump and a step back: on disk")

        source.recordTouchAndGo()
        source.recordGoAround(at: FlightClock.now.addingTimeInterval(120))
        source.flushPendingCheckpoint()
        let relaunched = launch()
        XCTAssertEqual(relaunched.currentFlight?.touchAndGoCount, 1, "a touch-and-go pressed by hand: on disk")
        XCTAssertEqual(relaunched.currentFlight?.goAroundCount, 1, "a go-around pressed by hand: on disk")

        relaunched.clearActiveFlightState()
        relaunched.isFlightActive = false
        source.isFlightActive = false
    }

    /// A landed card waiting for its answer is in the checkpoint, and comes back; a checkpoint written before 6.11.1
    /// has no such field and still restores, with no card. (review ST11-23)
    func testALandedCardWaitingForItsAnswerComesBackAfterARelaunch() throws {
        let source = launch()
        startWT9Flight(on: source)
        let touchdown = FlightClock.now
        source.presentLandedCard(touchdown: touchdown, aerodrome: "LSZQ")
        source.flushPendingCheckpoint()

        let relaunched = launch()
        XCTAssertEqual(relaunched.landedCard?.touchdown.timeIntervalSince1970 ?? 0, touchdown.timeIntervalSince1970,
                       accuracy: 1, "the card back (the checkpoint keeps whole seconds)")
        XCTAssertEqual(relaunched.landedCard?.aerodrome, "LSZQ")
        relaunched.answerLandedCard(.yes)
        XCTAssertEqual(relaunched.currentFlight?.fullStopTimes.count, 1, "the landing counted once answered")

        var older = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: datastore.activeFlightStateURL)) as? [String: Any])
        older.removeValue(forKey: "landedCard")
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
        XCTAssertNil(try decoder.decode(ActiveFlightState.self, from: JSONSerialization.data(withJSONObject: older)).landedCard)

        // What a later build may write there never costs the flight its checkpoint. (6.12.0)
        for odd: Any in ["text", [["device": 7]], [String: Any]()] {
            older["companionAllowances"] = odd
            let state = try decoder.decode(ActiveFlightState.self, from: JSONSerialization.data(withJSONObject: older))
            XCTAssertEqual(state.companionAllowances?.devices, [])
        }

        relaunched.clearActiveFlightState()
        relaunched.isFlightActive = false
        source.isFlightActive = false
    }

    /// A French WT9 flight, its checklist resolved as START resolves it (the bundled French file; no network here).
    private func startFrenchWT9Flight(on appState: AppState) async {
        appState.settings.selectedRemoteAircraftId = nil
        appState.settings.selectedAircraft = .wt9Dynamic
        appState.settings.checklistLanguage = .fr
        let offline = makeTestAircraftDataService(subscriptionManager: AircraftDataServiceSeamTests.FakeGating(),
                                                  httpClient: AircraftDataServiceSeamTests.FakeHTTPClient(statusCode: 503))
        await appState.loadRemoteChecklistIfNeeded(aircraftDataService: offline)
        appState.startFlight(withAircraft: "F-HVXA", aircraftRegistration: "F-HVXA", aircraftType: "WT9")
    }

    /// After a kill, the flight's own checklist is back from the first frame: a premium flight's (empty until the
    /// network answered), a French WT9's (the built-in English list meanwhile, one row short in Before Departure
    /// and Descent). From the file kept beside the checkpoint at START. (review ST11-01)
    func testARestoredFlightHasItsOwnChecklistAtOnce() async throws {
        let premium = launch()
        try await resolvePA28(premium)
        premium.startFlight(withAircraft: "HB-PFA", aircraftRegistration: "HB-PFA", aircraftType: "PA28")
        let flown = try XCTUnwrap(premium.flightAircraft?.checklist)
        premium.saveActiveFlightState()
        premium.isFlightActive = false
        let back = launch()
        XCTAssertEqual(back.activeChecklist.source, .remote(flown), "the premium checklist from the first frame")
        back.clearActiveFlightState()
        back.isFlightActive = false

        let wt9 = launch()
        await startFrenchWT9Flight(on: wt9)
        let french = try XCTUnwrap(wt9.flightAircraft?.checklist)
        XCTAssertEqual(french, BundledChecklistService.loadBundledChecklist(for: "wt9-dynamic", language: "fr"),
                       "the bundled French file")
        wt9.saveActiveFlightState()
        wt9.isFlightActive = false
        let relaunched = launch()
        XCTAssertEqual(relaunched.activeChecklist.source, .remote(french), "the French list, never the built-in English one")
        relaunched.clearActiveFlightState()
        relaunched.isFlightActive = false
        XCTAssertFalse(FileManager.default.fileExists(atPath: datastore.activeFlightChecklistURL.path),
                       "the file goes with the checkpoint")
    }

    /// A checkpoint written before 6.11.1 has no checklist file: the launch gives the flight its checklist from the
    /// device before any network call, the WT9's bundled file in the flight's language. (review ST11-01, ST11-15)
    func testARestoredFlightWithoutTheFileTakesItsChecklistFromTheDevice() async throws {
        let source = launch()
        await startFrenchWT9Flight(on: source)
        let french = try XCTUnwrap(source.flightAircraft?.checklist)
        source.saveActiveFlightState()
        source.flushPendingCheckpoint()
        source.isFlightActive = false
        try FileManager.default.removeItem(at: datastore.activeFlightChecklistURL)

        let relaunched = launch()
        XCTAssertNil(relaunched.flightAircraft?.checklist)
        relaunched.restoreFlightChecklistFromDevice { _, _ in nil }
        XCTAssertEqual(relaunched.activeChecklist.source, .remote(french))
        relaunched.clearActiveFlightState()
        relaunched.isFlightActive = false
    }

    /// An unreadable / wrong-schema snapshot is discarded, not crashed on. (ARCH-08)
    func testCorruptSnapshotIsDiscardedSafely() throws {
        let url = datastore.activeFlightStateURL
        try Data("{ not valid json".utf8).write(to: url, options: .atomic)

        let relaunched = launch()
        XCTAssertFalse(relaunched.isFlightActive, "A corrupt checkpoint must not start a phantom flight")
        XCTAssertFalse(hasCheckpoint, "A corrupt checkpoint must be cleared")
    }

    /// A flight brought back after a relaunch streams to the Watch again. The restore never passes the flight's
    /// start, the one place that told the Watch, so the Watch stayed on its last data, dimmed as stale, to the end of
    /// the flight; the launch now resumes it (`resumeIfFlightRestored`). A launch without a flight asks the Watch for
    /// nothing. (6.6.0)
    func testARestoredFlightStreamsToTheWatchAgain() {
        let watch = WatchConnectivityManager.shared
        watch.stopUpdates()
        addTeardownBlock { @MainActor in WatchConnectivityManager.shared.stopUpdates() }
        let plans = makeTestPlanManager(datastore: datastore, defaults: defaults)

        let idle = launch()
        watch.resumeIfFlightRestored(appState: idle, locationManager: LocationManager(), flightPlanManager: plans)
        XCTAssertFalse(watch.wantsUpdates, "No flight, nothing for the Watch")

        let source = launch()
        startWT9Flight(on: source)
        source.saveActiveFlightState()
        let relaunched = launch()
        XCTAssertTrue(relaunched.isFlightActive, "Precondition: the flight is restored")
        watch.resumeIfFlightRestored(appState: relaunched, locationManager: LocationManager(), flightPlanManager: plans)
        XCTAssertTrue(watch.wantsUpdates, "The restored flight streams to the Watch, once there is one")

        relaunched.clearActiveFlightState()
        relaunched.isFlightActive = false
        source.isFlightActive = false
    }
}
