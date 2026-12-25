import XCTest
@testable import AeroCheck

/// The pilot's answers belong to the flight, and come back with it when the app is relaunched in flight. (6.12.0)
///
/// iOS can end the app on a two-hour flight; the flight resumes from its checkpoint. Without the answers in it,
/// every guest was back to waiting behind Menu, and a device kept out could ask again.
@MainActor
final class CompanionFlightAnswersTests: XCTestCase {

    private struct Device {
        let manager: CompanionConnectivityManager
        let appState: AppState
        /// Held here: the manager keeps its data sources weakly.
        let location: LocationManager
        let plans: FlightPlanManager
    }

    /// The app launched on this datastore: a flight in its checkpoint is restored.
    private func launch(on datastore: DataPersistenceManager) -> Device {
        let appState = makeTestAppState(datastore: datastore)
        let manager = CompanionConnectivityManager(defaults: makeTestDefaults(), usesWiFiAware: false)
        let location = LocationManager()
        let plans = makeTestPlanManager()
        manager.configure(appState: appState, locationManager: location, flightPlanManager: plans)
        manager.currentRole = .master
        addTeardownBlock { @MainActor in
            manager.disconnect()
            if appState.isFlightActive { appState.cancelFlight() }
        }
        return Device(manager: manager, appState: appState, location: location, plans: plans)
    }

    @discardableResult
    private func connect(_ device: Device, id: UInt64, proto: Int? = CompanionProtocol.current) throws -> Int? {
        guard let number = device.manager.adoptMasterConnection(
            identity: CompanionPeerIdentity(deviceID: id, name: "Device \(id)"), send: { _ in }) else { return nil }
        let hello = CompanionViewerHello(isSubscribed: false, proto: proto, app: nil, device: "phone")
        device.manager.handleReceivedMessage(
            CompanionMessage(type: .viewerHello, payload: try JSONEncoder().encode(hello)), generation: number)
        return number
    }

    private func access(_ device: Device, _ id: UInt64) -> CompanionLinkStatus.Access? {
        device.manager.followers.first { $0.key == .device(id) }?.access
    }

    private func startFlight(_ device: Device) {
        device.appState.settings.selectedRemoteAircraftId = nil
        device.appState.settings.selectedAircraft = .wt9Dynamic   // bundled: nothing to resolve first
        device.appState.startFlight()
        XCTAssertTrue(device.appState.isFlightActive)
        device.appState.saveActiveFlightState()   // the flight itself is on disk, whatever is answered after
    }

    /// The flight watch hears of a start or an end on the main actor's next turns.
    private func settle() async {
        for _ in 0..<10 { await Task.yield() }
    }

    func testAGuestStillFollowsAfterARelaunchInFlight() async throws {
        let datastore = makeTestDatastore()
        let before = launch(on: datastore)
        startFlight(before)
        await settle()
        before.appState.currentPhase = .climb
        try connect(before, id: 7)
        try connect(before, id: 8)
        before.manager.answer(.device(7), .work(keep: true))
        before.manager.answer(.device(8), .look(keep: false))
        before.appState.flushPendingCheckpoint()

        let after = launch(on: datastore)
        XCTAssertTrue(after.appState.isFlightActive, "the flight is back")
        try connect(after, id: 7)
        try connect(after, id: 8)
        XCTAssertEqual(access(after, 7), .work)
        XCTAssertEqual(access(after, 8), .look)
        XCTAssertEqual(after.manager.followers.map(\.keep), [true, false], "and what each may keep")
    }

    func testADeviceKeptOutStaysOutAfterARelaunchInFlight() async throws {
        let datastore = makeTestDatastore()
        let before = launch(on: datastore)
        startFlight(before)
        await settle()
        try connect(before, id: 7)
        before.manager.answer(.device(7), .notThisFlight)
        before.appState.flushPendingCheckpoint()

        let after = launch(on: datastore)
        XCTAssertNil(try connect(after, id: 7), "not this flight, whoever launched the app since")
        XCTAssertNil(after.manager.pendingAuthorization)
    }

    /// Answered on the ground before START: the flight's from its start.
    func testAnAnswerGivenBeforeTheFlightIsInItsCheckpoint() async throws {
        let datastore = makeTestDatastore()
        let before = launch(on: datastore)
        try connect(before, id: 7)
        before.manager.answer(.device(7), .look(keep: false))
        startFlight(before)
        await settle()
        before.appState.flushPendingCheckpoint()

        let after = launch(on: datastore)
        try connect(after, id: 7)
        XCTAssertEqual(access(after, 7), .look)
    }

    /// The next flight asks again, a relaunch in between or not.
    func testTheNextFlightAsksAgain() async throws {
        let datastore = makeTestDatastore()
        let before = launch(on: datastore)
        startFlight(before)
        await settle()
        try connect(before, id: 7)
        before.manager.answer(.device(7), .work(keep: false))
        before.appState.cancelFlight()
        await settle()
        startFlight(before)
        await settle()
        XCTAssertEqual(access(before, 7), .waiting)
        before.appState.flushPendingCheckpoint()

        let after = launch(on: datastore)
        try connect(after, id: 7)
        XCTAssertEqual(access(after, 7), .waiting)
    }

    /// Updated back to 6.11 meanwhile, it can't be a guest, whatever the checkpoint says.
    func testAnOlderBuildIsNoGuestAfterARelaunchEither() async throws {
        let datastore = makeTestDatastore()
        let before = launch(on: datastore)
        startFlight(before)
        await settle()
        try connect(before, id: 7)
        before.manager.answer(.device(7), .look(keep: false))
        before.appState.flushPendingCheckpoint()

        let after = launch(on: datastore)
        try connect(after, id: 7, proto: nil)
        XCTAssertEqual(access(after, 7), .waiting)
    }
}
