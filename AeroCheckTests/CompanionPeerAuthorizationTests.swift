import XCTest
import CoreLocation
@testable import AeroCheck

/// Which paired devices follow the flight, what each may do to it, and when the pilot is asked (SEC-C40).
///
/// Being paired is not enough: a device that connects sees nothing of the flight until the pilot let it in,
/// and the connection itself is the question (6.12.0; it was the first tap before). A guest for this flight
/// and that device, reconnections included; the pilot's own device until it is forgotten or set back to Ask
/// Each Flight; Don't Allow for the flight. The session's rules are `CompanionSessionTests`; here the manager
/// keeps them, with the real app behind it.
///
/// The manager is a test one: its own defaults suite, and no Wi-Fi Aware, so nothing starts a real listener on
/// the simulator. Connections are adopted through the entry point the listener uses.
@MainActor
final class CompanionPeerAuthorizationTests: XCTestCase {

    private typealias Sent = CompanionLinkTests.SentMessages

    private struct Master {
        let manager: CompanionConnectivityManager
        let appState: AppState
        let location: LocationManager
        /// Held here: the manager keeps its data sources weakly.
        let plans: FlightPlanManager
        let defaults: UserDefaults
    }

    private func makeMaster(defaults: UserDefaults? = nil) -> Master {
        let defaults = defaults ?? makeTestDefaults()
        let manager = CompanionConnectivityManager(defaults: defaults, usesWiFiAware: false)
        let appState = makeTestAppState()
        let location = LocationManager()
        let plans = makeTestPlanManager()
        manager.configure(appState: appState, locationManager: location, flightPlanManager: plans)
        manager.currentRole = .master
        addTeardownBlock { @MainActor in manager.disconnect() }
        return Master(manager: manager, appState: appState, location: location, plans: plans, defaults: defaults)
    }

    /// The device connects, and says its version (`current`: 6.12.0; otherwise an older build's hello).
    @discardableResult
    private func connect(_ manager: CompanionConnectivityManager, id: UInt64? = 7, name: String? = "Pilot's iPhone",
                         current: Bool = true, sent: Sent = Sent()) throws -> Int {
        let identity = id.map { CompanionPeerIdentity(deviceID: $0, name: name) }
        let number = try XCTUnwrap(manager.adoptMasterConnection(identity: identity, send: sent.handler),
                                   "the connection should have been taken")
        let hello = CompanionViewerHello(isSubscribed: false, proto: current ? CompanionProtocol.current : nil)
        manager.handleReceivedMessage(CompanionMessage(type: .viewerHello, payload: try JSONEncoder().encode(hello)),
                                      generation: number)
        return number
    }

    private func access(_ master: Master, _ id: UInt64 = 7) -> CompanionLinkStatus.Access? {
        master.manager.followers.first { $0.key == .device(id) }?.access
    }

    private func command(_ command: CompanionCommand) -> CompanionMessage {
        CompanionMessage(type: .command, payload: try! JSONEncoder().encode(command))
    }

    private func peerFix(latitude: Double = 46.9) -> CompanionMessage {
        let fix = CompanionPeerGPS(latitude: latitude, longitude: 7.4, speedMPS: 50, altitudeMeters: 1_500,
                                   courseDegrees: 90, horizontalAccuracy: 5, signalStatus: "good",
                                   timestamp: Date())
        return CompanionMessage(type: .peerGPS, payload: try! JSONEncoder().encode(fix))
    }

    private func startFlight(_ master: Master) {
        master.appState.settings.selectedRemoteAircraftId = nil
        master.appState.settings.selectedAircraft = .wt9Dynamic   // bundled: nothing to resolve first
        master.appState.startFlight()
        XCTAssertTrue(master.appState.isFlightActive)
        addTeardownBlock { @MainActor in if master.appState.isFlightActive { master.appState.cancelFlight() } }
    }

    /// Let the flight watch run: it hears of a start or an end on the main actor's next turns.
    private func settle() async {
        for _ in 0..<10 { await Task.yield() }
    }

    // MARK: - The connection is the question

    func testADeviceThatConnectsIsAskedAboutOnceItsVersionIsKnown() throws {
        let master = makeMaster()
        let number = try XCTUnwrap(master.manager.adoptMasterConnection(
            identity: CompanionPeerIdentity(deviceID: 7, name: "Student iPhone"), send: { _ in }))
        for _ in 0..<20 { XCTAssertTrue(master.manager.handleReceivedMessage(command(.ping), generation: number)) }
        XCTAssertNil(master.manager.pendingAuthorization, "a ping says nothing of what can be answered")

        let hello = CompanionMessage(type: .viewerHello, payload: try JSONEncoder().encode(
            CompanionViewerHello(isSubscribed: true, proto: CompanionProtocol.current)))
        master.manager.handleReceivedMessage(hello, generation: number)
        let request = try XCTUnwrap(master.manager.pendingAuthorization)
        XCTAssertEqual(request.deviceName, "Student iPhone")
        XCTAssertTrue(request.canBeGuest)
        XCTAssertTrue(request.canRemember)

        // Its taps and its next hellos change nothing: one question, and nothing done.
        for _ in 0..<5 {
            master.manager.handleReceivedMessage(command(.revealHiddenItems), generation: number)
            master.manager.handleReceivedMessage(hello, generation: number)
        }
        XCTAssertEqual(master.manager.pendingAuthorization, request)
        XCTAssertFalse(master.appState.hiddenItemsRevealed)
        XCTAssertEqual(access(master), .waiting)
    }

    /// A build before 6.12.0 can be the pilot's own second screen, as it was, and never a guest.
    func testAnOlderBuildIsOfferedAsThePilotsOwnOnly() throws {
        let master = makeMaster()
        try connect(master.manager, current: false)
        let request = try XCTUnwrap(master.manager.pendingAuthorization)
        XCTAssertFalse(request.canBeGuest)
        master.manager.answer(request.key, .work(keep: false))
        XCTAssertEqual(access(master), .waiting, "not even if it were answered")
        master.manager.answer(request.key, .own)
        XCTAssertEqual(access(master), .own)
    }

    func testADeviceThatNeverSaysItsVersionIsAnOlderBuild() throws {
        let master = makeMaster()
        _ = try XCTUnwrap(master.manager.adoptMasterConnection(identity: CompanionPeerIdentity(deviceID: 7, name: nil),
                                                               send: { _ in }))
        master.manager.streamTick(now: Date().addingTimeInterval(CompanionTiming.helloLimit + 1))
        XCTAssertEqual(master.manager.pendingAuthorization?.canBeGuest, false)
    }

    func testTwoDevicesAreAskedAboutOneAfterTheOther() throws {
        let master = makeMaster()
        try connect(master.manager, id: 7, name: "Student iPhone")
        try connect(master.manager, id: 8, name: "Club iPhone")
        XCTAssertEqual(master.manager.pendingAuthorization?.deviceName, "Student iPhone", "the first to ask")
        master.manager.answer(.device(7), .look(keep: false))
        XCTAssertEqual(master.manager.pendingAuthorization?.deviceName, "Club iPhone")
        master.manager.answer(.device(8), .notThisFlight)
        XCTAssertNil(master.manager.pendingAuthorization)
        XCTAssertEqual(master.manager.connectedDeviceName, "Student iPhone")
    }

    /// Nothing comes up over the Cockpit: a paired phone that comes in range in the climb waits. The question
    /// is there again At the Hangar. (t4 A)
    func testNobodyIsAskedAboutInFlight() throws {
        let master = makeMaster()
        startFlight(master)
        master.appState.currentPhase = .climb
        try connect(master.manager)
        XCTAssertNil(master.manager.pendingAuthorization)
        XCTAssertEqual(access(master), .waiting)
        for phase in ChecklistPhase.allCases {
            master.appState.currentPhase = phase
            master.manager.checkConnectionHealth()
            XCTAssertEqual(master.manager.pendingAuthorization != nil, [.preflight, .hangar].contains(phase),
                           phase.title)
        }
    }

    func testAPromptLostWithoutAnAnswerComesBack() throws {
        // SwiftUI can drop a sheet it cannot present; the device must not wait for good.
        let master = makeMaster()
        try connect(master.manager)
        let request = try XCTUnwrap(master.manager.pendingAuthorization)
        master.manager.authorizationPromptDismissed(request)
        XCTAssertNil(master.manager.pendingAuthorization)
        master.manager.checkConnectionHealth()
        XCTAssertEqual(master.manager.pendingAuthorization, request)
    }

    func testAnUnnamedPeerIsAskedAboutAsAPairedDevice() throws {
        let master = makeMaster()
        master.manager.pairedDevices = [CompanionPairedDevice(name: "Pilot's iPhone", pairingName: nil, deviceIDs: [7])]
        try connect(master.manager, id: nil)
        let request = try XCTUnwrap(master.manager.pendingAuthorization)
        XCTAssertNil(request.deviceName, "no guess from the paired list")
        XCTAssertEqual(CompanionListRow(request).title, L10n.Companion.aPairedDevice)
        XCTAssertFalse(L10n.Companion.asksToFollow(request.deviceName).contains("Pilot's iPhone"))
    }

    // MARK: - What each may do

    /// The checklist and MARK: a guest who works. The phase, the route, the radio: the pilot's own device.
    func testAGuestWorksOnTheChecklistAndNeverChangesThePhase() throws {
        let master = makeMaster()
        startFlight(master)
        let number = try connect(master.manager)
        master.manager.answer(.device(7), .work(keep: false))
        master.manager.handleReceivedMessage(command(.revealHiddenItems), generation: number)
        XCTAssertTrue(master.appState.hiddenItemsRevealed)
        let phase = master.appState.currentPhase
        master.manager.handleReceivedMessage(command(.nextChecklistPhase), generation: number)
        XCTAssertEqual(master.appState.currentPhase, phase)

        master.manager.answer(.device(7), .own)
        master.manager.handleReceivedMessage(command(.nextChecklistPhase), generation: number)
        XCTAssertNotEqual(master.appState.currentPhase, phase, "the pilot's own device drives it, as before")
    }

    func testAGuestWhoLooksChangesNothing() throws {
        let master = makeMaster()
        startFlight(master)
        let number = try connect(master.manager)
        master.manager.answer(.device(7), .look(keep: false))
        let index = master.appState.getHighlightedItem(for: master.appState.currentPhase)
        for tap: CompanionCommand in [.revealHiddenItems, .advanceChecklistItem, .deferChecklistItem, .nextChecklistPhase] {
            XCTAssertTrue(master.manager.handleReceivedMessage(command(tap), generation: number))
        }
        XCTAssertFalse(master.appState.hiddenItemsRevealed)
        XCTAssertEqual(master.appState.getHighlightedItem(for: master.appState.currentPhase), index)
        XCTAssertEqual(master.appState.deferredItemCount, 0)
    }

    /// A flight in progress on a route, W1 next: what a divert needs.
    private func startFlightOnARoute(_ master: Master) throws {
        master.appState.settings.selectedRemoteAircraftId = nil
        master.appState.settings.selectedAircraft = .wt9Dynamic
        master.appState.startFlight(withAircraft: "F-HVXA", aircraftRegistration: "F-HVXA", aircraftType: "WT9")
        addTeardownBlock { @MainActor in master.appState.cancelFlight() }
        master.plans.activateFlightPlan(FlightPlan(name: "Route", waypoints: [
            FlightPlanWaypoint(name: "LSZQ", coordinate: CLLocationCoordinate2D(latitude: 47.39, longitude: 7.03)),
            FlightPlanWaypoint(name: "W1", coordinate: CLLocationCoordinate2D(latitude: 47.2, longitude: 7.2)),
            FlightPlanWaypoint(name: "LSGC", coordinate: CLLocationCoordinate2D(latitude: 47.08, longitude: 6.79)),
        ]))
        try XCTSkipIf(master.plans.activeFlightPlan == nil, "no active plan")
        master.plans.advanceToNextWaypoint()
    }

    /// Divert is the pilot's: from their own device only, and back onto the route the same way.
    func testADivertComesFromThePilotsOwnDeviceOnly() throws {
        let master = makeMaster()
        try startFlightOnARoute(master)
        let number = try connect(master.manager)
        let divert = command(.divert(field: CompanionDivertField(ident: "LSZB", name: "Bern-Belp", latitude: 46.9141,
                                                                 longitude: 7.4971, elevationFeet: 1_674,
                                                                 frequency: nil)))
        for answer: CompanionAnswer? in [nil, .look(keep: false), .work(keep: false)] {
            if let answer { master.manager.answer(.device(7), answer) }
            XCTAssertTrue(master.manager.handleReceivedMessage(divert, generation: number))
            XCTAssertNil(master.plans.activeFlightPlan?.diversion)
        }
        master.manager.answer(.device(7), .own)
        master.manager.handleReceivedMessage(divert, generation: number)
        XCTAssertEqual(master.plans.activeFlightPlan?.diversion?.ident, "LSZB")
        XCTAssertEqual(master.plans.activeFlightPlan?.navigationTarget?.isDiversion, true)

        master.manager.handleReceivedMessage(command(.resumeRoute), generation: number)
        XCTAssertNil(master.plans.activeFlightPlan?.diversion, "and back onto the route")
        XCTAssertEqual(master.plans.activeFlightPlan?.navigationTarget?.name, "W1")
    }

    /// What an iPad does with a command it does not know, as a 6.1 iPad does with Divert: dropped, and the
    /// connection read on.
    func testAnUnknownCommandIsDroppedAndTheLinkStays() throws {
        let master = makeMaster()
        let number = try connect(master.manager)
        let future = CompanionMessage(type: .command, payload: Data(#"{"someFutureCommand":{"field":{"x":1}}}"#.utf8))
        XCTAssertTrue(master.manager.handleReceivedMessage(future, generation: number), "the loop reads on")
        XCTAssertEqual(master.manager.connectionState, .connected)
        XCTAssertTrue(master.manager.handleReceivedMessage(command(.ping), generation: number), "and the next frame read")
    }

    // MARK: - S9-09: a borrowed position

    func testAPositionIsBorrowedFromThePilotsOwnDeviceOnly() throws {
        let master = makeMaster()
        let number = try connect(master.manager)
        for answer: CompanionAnswer? in [nil, .look(keep: false), .work(keep: false)] {
            if let answer { master.manager.answer(.device(7), answer) }
            master.manager.handleReceivedMessage(peerFix(), generation: number)
            XCTAssertNil(master.manager.receivedPeerGPS, "not stored")
            XCTAssertFalse(master.manager.hasUsablePeerFix, "cannot start a flight off it either")
            XCTAssertNil(master.location.currentLocation, "never reaches the flight pipeline")
        }
        master.manager.answer(.device(7), .own)
        master.manager.handleReceivedMessage(peerFix(), generation: number)
        XCTAssertNotNil(master.manager.receivedPeerGPS)
        XCTAssertTrue(master.manager.hasUsablePeerFix)
        XCTAssertEqual(master.manager.effectiveGPSSource, .peer)
        XCTAssertEqual(master.location.currentLocation?.coordinate.latitude ?? 0, 46.9, accuracy: 1e-9)
    }

    /// It goes with the device that sent it, while the others stay connected.
    func testABorrowedPositionGoesWithItsDevice() throws {
        let master = makeMaster()
        let first = try connect(master.manager, id: 7)
        let second = try connect(master.manager, id: 8)
        for id: UInt64 in [7, 8] { master.manager.answer(.device(id), .own) }
        master.manager.handleReceivedMessage(peerFix(latitude: 46.1), generation: first)
        master.manager.handleReceivedMessage(peerFix(latitude: 46.2), generation: second)
        XCTAssertEqual(master.manager.receivedPeerGPS?.latitude, 46.2, "the freshest")

        master.manager.handleReceivedMessage(CompanionMessage(type: .disconnect, payload: Data()), generation: second)
        XCTAssertEqual(master.manager.receivedPeerGPS?.latitude, 46.1)
        master.manager.stopAlwaysAllowing(CompanionPairedDevice(name: nil, pairingName: nil, deviceIDs: [7]))
        XCTAssertNil(master.manager.receivedPeerGPS, "no longer the pilot's own device")
        XCTAssertFalse(master.manager.hasUsablePeerFix)
        XCTAssertEqual(master.manager.connectionState, .connected)
    }

    func testAnInvalidFixIsDropped() throws {
        let master = makeMaster()
        let number = try connect(master.manager)
        master.manager.answer(.device(7), .own)
        let nonsense = CompanionPeerGPS(latitude: 4.0e9, longitude: 7.4, speedMPS: nil, altitudeMeters: nil,
                                        courseDegrees: nil, horizontalAccuracy: 5, signalStatus: "good",
                                        timestamp: Date())
        master.manager.handleReceivedMessage(CompanionMessage(type: .peerGPS, payload: try JSONEncoder().encode(nonsense)),
                                             generation: number)
        XCTAssertNil(master.manager.receivedPeerGPS)
    }

    // MARK: - S9-28: an answer is for the device that asked

    func testAnotherPhoneDoesNotRideOnTheAnswer() throws {
        let master = makeMaster()
        try connect(master.manager, id: 7)
        master.manager.answer(.device(7), .own)
        let second = try connect(master.manager, id: 8, name: "Club iPhone")
        XCTAssertEqual(access(master, 8), .waiting)
        master.manager.handleReceivedMessage(command(.revealHiddenItems), generation: second)
        XCTAssertFalse(master.appState.hiddenItemsRevealed)
        XCTAssertEqual(master.manager.pendingAuthorization?.deviceName, "Club iPhone")
        XCTAssertEqual(access(master, 7), .own)
    }

    func testAnAnswerForADeviceThatHasGoneAuthorisesNothing() throws {
        let master = makeMaster()
        let first = try connect(master.manager, id: nil)
        let stale = try XCTUnwrap(master.manager.pendingAuthorization)
        try connect(master.manager, id: 8, name: "Someone else's iPhone")
        master.manager.handleReceivedMessage(CompanionMessage(type: .disconnect, payload: Data()), generation: first)
        XCTAssertEqual(master.manager.pendingAuthorization?.deviceName, "Someone else's iPhone",
                       "the old question went with its connection")
        master.manager.answer(stale.key, .look(keep: false))
        XCTAssertEqual(master.manager.followers.map(\.access), [.waiting])
    }

    func testFramesFromADevicesOldConnectionAreDropped() throws {
        let master = makeMaster()
        let first = try connect(master.manager)
        master.manager.answer(.device(7), .own)
        let second = try connect(master.manager)
        XCTAssertEqual(master.manager.followers.count, 1, "the same phone, once")

        XCTAssertFalse(master.manager.handleReceivedMessage(command(.revealHiddenItems), generation: first),
                       "false tells the loop to stop reading that connection")
        XCTAssertFalse(master.appState.hiddenItemsRevealed)
        XCTAssertFalse(master.manager.handleReceivedMessage(peerFix(), generation: first))
        XCTAssertNil(master.manager.receivedPeerGPS)
        XCTAssertFalse(master.manager.handleReceivedMessage(CompanionMessage(type: .disconnect, payload: Data()),
                                                            generation: first))
        XCTAssertEqual(master.manager.connectionState, .connected, "a stray goodbye does not end the new one")
        XCTAssertTrue(master.manager.handleReceivedMessage(command(.revealHiddenItems), generation: second))
        XCTAssertTrue(master.appState.hiddenItemsRevealed)
    }

    // MARK: - S9-09: Forget

    func testAForgottenDeviceIsRefused() throws {
        let master = makeMaster()
        let oldPhone = CompanionPairedDevice(name: "Former member's iPhone", pairingName: nil, deviceIDs: [42, 43])
        master.manager.pairedDevices = [oldPhone]
        master.manager.forget(oldPhone)
        XCTAssertTrue(master.manager.isForgotten(oldPhone))
        XCTAssertFalse(master.manager.hasPairedDevices, "nothing left to connect to")

        for id: UInt64 in [42, 43] {
            XCTAssertNil(master.manager.adoptMasterConnection(identity: CompanionPeerIdentity(deviceID: id, name: nil),
                                                              send: { _ in }),
                         "every record behind the row is refused")
        }
        XCTAssertNotEqual(master.manager.connectionState, .connected)
        XCTAssertTrue(master.manager.followers.isEmpty)

        // Another device still connects.
        XCTAssertNotNil(master.manager.adoptMasterConnection(identity: CompanionPeerIdentity(deviceID: 7, name: nil),
                                                             send: { _ in }))
    }

    func testForgettingIsKeptAndCanBeUndone() throws {
        let defaults = makeTestDefaults()
        let master = makeMaster(defaults: defaults)
        let phone = CompanionPairedDevice(name: "iPhone", pairingName: nil, deviceIDs: [UInt64.max])
        master.manager.forget(phone)

        // A relaunch: same defaults, new manager. UInt64.max does not fit an Int64, hence the strings.
        let relaunched = CompanionConnectivityManager(defaults: defaults, usesWiFiAware: false)
        XCTAssertTrue(relaunched.isForgotten(phone))

        relaunched.allowAgain(phone)
        XCTAssertFalse(relaunched.isForgotten(phone))
        XCTAssertFalse(CompanionConnectivityManager(defaults: defaults, usesWiFiAware: false).isForgotten(phone))
    }

    func testForgettingTheConnectedDeviceEndsTheLink() throws {
        let master = makeMaster()
        _ = try connect(master.manager, id: 7)
        master.manager.forget(CompanionPairedDevice(name: "Pilot's iPhone", pairingName: nil, deviceIDs: [7]))
        XCTAssertNotEqual(master.manager.connectionState, .connected)
        XCTAssertTrue(master.manager.followers.isEmpty)
    }

    func testForgettingAnotherDeviceLeavesTheLinkUp() throws {
        let master = makeMaster()
        _ = try connect(master.manager, id: 7)
        master.manager.forget(CompanionPairedDevice(name: "Old iPhone", pairingName: nil, deviceIDs: [9]))
        XCTAssertEqual(master.manager.connectionState, .connected)
        XCTAssertEqual(master.manager.followers.map(\.key), [.device(7)])
    }

    func testTheRefusalRule() {
        let named = CompanionPeerIdentity(deviceID: 7, name: "iPhone")
        XCTAssertFalse(CompanionConnectivityManager.refusesPeer(named, forgotten: []))
        XCTAssertFalse(CompanionConnectivityManager.refusesPeer(nil, forgotten: []),
                       "with nothing forgotten an unnamed peer connects (and still has to be allowed)")
        XCTAssertTrue(CompanionConnectivityManager.refusesPeer(named, forgotten: [7]))
        XCTAssertFalse(CompanionConnectivityManager.refusesPeer(named, forgotten: [9]))
        XCTAssertTrue(CompanionConnectivityManager.refusesPeer(nil, forgotten: [9]),
                      "once something is forgotten, a peer Wi-Fi Aware will not name could be it")
    }

    // MARK: - For this flight

    func testAGuestStaysOneWhenItReconnectsDuringTheFlight() throws {
        let master = makeMaster()
        startFlight(master)
        try connect(master.manager)
        master.manager.answer(.device(7), .work(keep: false))
        try connect(master.manager)   // a Wi-Fi Aware drop, then the same phone back
        XCTAssertEqual(access(master), .work)
        XCTAssertNil(master.manager.pendingAuthorization, "not asked about again")
    }

    /// Its answer ends with the flight. The pilot who has just parked isn't asked about it at once: the next flight asks.
    func testAGuestIsAskedAboutAgainWithTheNextFlight() async throws {
        let master = makeMaster()
        startFlight(master)
        let number = try connect(master.manager)
        master.manager.answer(.device(7), .work(keep: false))
        master.appState.cancelFlight()
        await settle()
        XCTAssertEqual(access(master), .waiting, "the connection outlived the flight, not the answer")
        XCTAssertNil(master.manager.pendingAuthorization)
        master.manager.handleReceivedMessage(command(.revealHiddenItems), generation: number)
        XCTAssertFalse(master.appState.hiddenItemsRevealed)

        startFlight(master)
        await settle()
        try connect(master.manager)
        XCTAssertEqual(access(master), .waiting, "nor does it come back with the next flight")
        XCTAssertNotNil(master.manager.pendingAuthorization)
    }

    func testAnAnswerGivenBeforeTheFlightIsForTheNextOne() throws {
        let master = makeMaster()
        try connect(master.manager)
        master.manager.answer(.device(7), .look(keep: false))
        startFlight(master)
        try connect(master.manager)
        XCTAssertEqual(access(master), .look)
        master.appState.cancelFlight()
        try connect(master.manager)
        XCTAssertEqual(access(master), .waiting, "and it ends with that one")
    }

    func testAFlightFlownWhileThePhoneWasAwayEndsAnAnswerGivenBeforeIt() async throws {
        let master = makeMaster()
        try connect(master.manager)
        master.manager.answer(.device(7), .work(keep: false))
        master.manager.disconnect()
        master.manager.currentRole = .master

        startFlight(master)   // a whole flight without the phone
        await settle()
        master.appState.cancelFlight()
        await settle()

        try connect(master.manager)
        XCTAssertEqual(access(master), .waiting)
    }

    /// It held for one connection: the phone's own reconnection, seconds later, asked again.
    func testDontAllowIsForTheFlight() async throws {
        let master = makeMaster()
        startFlight(master)
        try connect(master.manager)
        master.manager.answer(.device(7), .notThisFlight)
        XCTAssertTrue(master.manager.followers.isEmpty)
        for _ in 0..<3 {
            XCTAssertNil(master.manager.adoptMasterConnection(identity: CompanionPeerIdentity(deviceID: 7, name: nil),
                                                              send: { _ in }))
        }
        XCTAssertNil(master.manager.pendingAuthorization)

        master.appState.cancelFlight()
        await settle()
        try connect(master.manager)
        XCTAssertNotNil(master.manager.pendingAuthorization, "the next flight's question")
    }

    // MARK: - The pilot's own device

    func testAnOwnDeviceIsKeptAcrossFlightsAndRelaunches() throws {
        let defaults = makeTestDefaults()
        let master = makeMaster(defaults: defaults)
        let phone = CompanionPairedDevice(name: "Pilot's iPhone", pairingName: nil, deviceIDs: [UInt64.max])
        try connect(master.manager, id: UInt64.max)
        master.manager.answer(.device(UInt64.max), .own)
        XCTAssertTrue(master.manager.isAlwaysAllowed(phone))
        startFlight(master)
        master.appState.cancelFlight()
        try connect(master.manager, id: UInt64.max)
        XCTAssertEqual(access(master, UInt64.max), .own, "not bound to a flight")

        // A relaunch: same defaults, new manager. UInt64.max does not fit an Int64, hence the strings.
        let relaunched = makeMaster(defaults: defaults)
        XCTAssertTrue(relaunched.manager.isAlwaysAllowed(phone))
        try connect(relaunched.manager, id: UInt64.max)
        XCTAssertEqual(access(relaunched, UInt64.max), .own)
        XCTAssertNil(relaunched.manager.pendingAuthorization, "never asked")
    }

    func testAskEachFlightTakesItBack() throws {
        let defaults = makeTestDefaults()
        let master = makeMaster(defaults: defaults)
        let phone = CompanionPairedDevice(name: "Pilot's iPhone", pairingName: nil, deviceIDs: [7])
        let number = try connect(master.manager)
        master.manager.answer(.device(7), .own)

        master.manager.stopAlwaysAllowing(phone)
        XCTAssertFalse(master.manager.isAlwaysAllowed(phone))
        XCTAssertEqual(access(master), .waiting, "this connection included")
        XCTAssertNotNil(master.manager.pendingAuthorization, "asked about again")
        master.manager.handleReceivedMessage(command(.revealHiddenItems), generation: number)
        XCTAssertFalse(master.appState.hiddenItemsRevealed)
        XCTAssertFalse(makeMaster(defaults: defaults).manager.isAlwaysAllowed(phone), "and that is stored")
    }

    func testForgetEndsEveryAnswer() throws {
        let defaults = makeTestDefaults()
        let master = makeMaster(defaults: defaults)
        let own = CompanionPairedDevice(name: "Pilot's iPhone", pairingName: nil, deviceIDs: [7])
        let guest = CompanionPairedDevice(name: "Student iPhone", pairingName: nil, deviceIDs: [9])
        startFlight(master)
        for id: UInt64 in [7, 8, 9] { try connect(master.manager, id: id) }
        master.manager.answer(.device(7), .own)
        master.manager.answer(.device(8), .own)
        master.manager.answer(.device(9), .work(keep: false))

        for device in [own, guest] {
            master.manager.forget(device)
            master.manager.allowAgain(device)
            try connect(master.manager, id: device.deviceIDs[0])
            XCTAssertEqual(access(master, device.deviceIDs[0]), .waiting, "allowed again, it starts from nothing")
        }
        XCTAssertFalse(makeMaster(defaults: defaults).manager.isAlwaysAllowed(own), "and that is stored")
        XCTAssertEqual(access(master, 8), .own, "another phone keeps its own, and its link")
    }

    // MARK: - A peer Wi-Fi Aware won't name

    func testAPeerNotIdentifiedMayLookForThisConnectionOnly() throws {
        let master = makeMaster()
        startFlight(master)
        let number = try connect(master.manager, id: nil)
        let request = try XCTUnwrap(master.manager.pendingAuthorization)
        XCTAssertFalse(request.canRemember, "the prompt offers no Always")
        XCTAssertEqual(CompanionListRow(request).choices, [.look, .notThisFlight])
        for answer: CompanionAnswer in [.own, .work(keep: false)] {
            master.manager.answer(request.key, answer)
            XCTAssertEqual(master.manager.followers.map(\.access), [.waiting])
        }
        master.manager.answer(request.key, .look(keep: false))
        XCTAssertEqual(master.manager.followers.map(\.access), [.look])
        XCTAssertTrue(master.manager.alwaysAllowedDevices.ids.isEmpty)

        master.manager.handleDisconnection(generation: number, reason: .receiveEnded)
        try connect(master.manager, id: nil)
        XCTAssertEqual(master.manager.followers.map(\.access), [.waiting], "the next one is asked about")
    }

    func testAPhoneIdentifiedWithoutANameCanStillBeRemembered() throws {
        let master = makeMaster()
        try connect(master.manager, name: nil)
        let request = try XCTUnwrap(master.manager.pendingAuthorization)
        XCTAssertNil(request.deviceName)
        XCTAssertTrue(request.canRemember)
    }
}
