import XCTest
import CoreLocation
@testable import AeroCheck

/// Several devices on one real manager, and what a phone does with the answer it is given. (6.12.0)
///
/// A second phone used to take the first one's place, whatever it was; one leaving restarted the listener
/// every connection runs in; and a paired phone saw the whole flight before anybody was asked. The rules are
/// `CompanionSessionTests`, over a fake link; these go through the manager's own entry points.
@MainActor
final class CompanionSeveralFollowersTests: XCTestCase {

    private typealias Sent = CompanionLinkTests.SentMessages

    private struct Device {
        let manager: CompanionConnectivityManager
        let appState: AppState
        /// Held here: the manager keeps its data sources weakly.
        let location: LocationManager
        let plans: FlightPlanManager
    }

    private func makeDevice(role: CompanionRole, own: [UInt64] = []) -> Device {
        let defaults = makeTestDefaults()
        defaults.set(own.map(String.init), forKey: CompanionAlwaysAllowedDevices.defaultsKey)
        let manager = CompanionConnectivityManager(defaults: defaults, usesWiFiAware: false)
        let appState = makeTestAppState()
        appState.settings.enableCompanionMode = true
        let location = LocationManager()
        let plans = makeTestPlanManager()
        manager.configure(appState: appState, locationManager: location, flightPlanManager: plans)
        manager.pairedDevices = [CompanionPairedDevice(name: "Other device", pairingName: nil, deviceIDs: [3])]
        manager.currentRole = role
        addTeardownBlock { @MainActor in
            manager.disconnect()
            if appState.isFlightActive { appState.cancelFlight() }
        }
        return Device(manager: manager, appState: appState, location: location, plans: plans)
    }

    private func connect(_ device: Device, id: UInt64, sent: Sent) throws -> Int {
        try XCTUnwrap(device.manager.adoptMasterConnection(identity: CompanionPeerIdentity(deviceID: id, name: nil),
                                                           send: sent.handler))
    }

    private func eventually(within timeout: TimeInterval = 3, _ condition: () -> Bool) async throws -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() > deadline { return false }
            try await Task.sleep(for: .milliseconds(20))
        }
        return true
    }

    private var ping: CompanionMessage {
        CompanionMessage(type: .command, payload: try! JSONEncoder().encode(CompanionCommand.ping))
    }
    private var goodbye: CompanionMessage { CompanionMessage(type: .disconnect, payload: Data()) }

    // MARK: - The device that runs the flight

    /// The club's phone, paired months ago, comes in range: the pilot's own stays connected. (SEC11-01)
    func testASecondDeviceTakesNobodysPlace() async throws {
        let iPad = makeDevice(role: .master, own: [7, 8])
        iPad.manager.startListening()
        let (firstSent, secondSent) = (Sent(), Sent())
        let first = try connect(iPad, id: 7, sent: firstSent)
        let second = try connect(iPad, id: 8, sent: secondSent)
        XCTAssertTrue(iPad.manager.handleReceivedMessage(ping, generation: first), "still read")
        XCTAssertTrue(iPad.manager.handleReceivedMessage(ping, generation: second))

        try await Task.sleep(for: .milliseconds(100))
        firstSent.clear()
        secondSent.clear()
        iPad.manager.streamTick(now: Date().addingTimeInterval(5))
        let both = try await eventually { !firstSent.of(.flightData).isEmpty && !secondSent.of(.flightData).isEmpty }
        XCTAssertTrue(both, "both hear the flight")
    }

    /// One leaves, another falls silent: the listener, and the task the others run in, are left alone.
    func testOneLeavingLeavesTheOthersAndTheListener() async throws {
        let iPad = makeDevice(role: .master, own: [7, 8])
        iPad.manager.startListening()
        let sent = Sent()
        let first = try connect(iPad, id: 7, sent: sent)
        let second = try connect(iPad, id: 8, sent: Sent())
        let starts = iPad.manager.listenerStarts

        XCTAssertFalse(iPad.manager.handleReceivedMessage(goodbye, generation: second))
        XCTAssertEqual(iPad.manager.connectionState, .connected)
        try await Task.sleep(for: .milliseconds(900))   // the re-arm's pause is half a second
        XCTAssertEqual(iPad.manager.listenerStarts, starts, "no second listener under the first device")
        XCTAssertTrue(iPad.manager.handleReceivedMessage(ping, generation: first))
        sent.clear()
        iPad.manager.streamTick(now: Date().addingTimeInterval(5))
        let heard = try await eventually { !sent.of(.flightData).isEmpty }
        XCTAssertTrue(heard)

        // It comes back, on the listener that was there.
        XCTAssertNotNil(try connect(iPad, id: 8, sent: Sent()))

        // Once nobody is left, the listener starts afresh, as with one device.
        for number in [first, first + 2] { iPad.manager.handleReceivedMessage(goodbye, generation: number) }
        let rearmed = try await eventually { iPad.manager.listenerStarts == starts + 1 }
        XCTAssertTrue(rearmed)
    }

    /// Sends failing to one device end that link, and no other.
    func testSendsFailingToOneDeviceEndItsLinkAlone() throws {
        let iPad = makeDevice(role: .master, own: [7, 8])
        iPad.manager.startListening()
        let first = try connect(iPad, id: 7, sent: Sent())
        let second = try connect(iPad, id: 8, sent: Sent())
        let now = Date()
        for offset in [0, CompanionTiming.linkSilenceLimit + 1] {
            XCTAssertTrue(iPad.manager.handleReceivedMessage(ping, generation: first), "still there")
            iPad.manager.noteSendFailure(generation: first, error: CocoaError(.featureUnsupported),
                                         now: now.addingTimeInterval(offset))
        }
        XCTAssertFalse(iPad.manager.handleReceivedMessage(ping, generation: first), "gone")
        XCTAssertTrue(iPad.manager.handleReceivedMessage(ping, generation: second))
        iPad.manager.noteSendFailure(generation: second, error: CocoaError(.featureUnsupported),
                                     now: now.addingTimeInterval(60))
        XCTAssertEqual(iPad.manager.connectionState, .connected, "the other's first failure, not its eleventh second")
    }

    /// Paired is not let in: until the pilot answers, a device learns nothing of the flight. (SEC11-26)
    func testADeviceThatAsksLearnsNothingOfTheFlight() async throws {
        let iPad = makeDevice(role: .master)
        iPad.manager.startListening()
        iPad.appState.settings.selectedRemoteAircraftId = nil
        iPad.appState.settings.selectedAircraft = .wt9Dynamic
        iPad.appState.startFlight()
        XCTAssertTrue(iPad.appState.isFlightActive)
        let plan = FlightPlan(name: "Private", waypoints: [
            FlightPlanWaypoint(name: "LSZQ", coordinate: CLLocationCoordinate2D(latitude: 47.39, longitude: 7.03)),
            FlightPlanWaypoint(name: "LSGC", coordinate: CLLocationCoordinate2D(latitude: 47.08, longitude: 6.79)),
        ])
        iPad.plans.add(plan)
        iPad.plans.activateFlightPlan(plan)
        iPad.location.currentLocation = CLLocation(latitude: 47.2, longitude: 7.0)

        let sent = Sent()
        let number = try connect(iPad, id: 7, sent: sent)
        let hello = CompanionViewerHello(isSubscribed: true, proto: CompanionProtocol.current)
        iPad.manager.handleReceivedMessage(CompanionMessage(type: .viewerHello, payload: try JSONEncoder().encode(hello)),
                                           generation: number)
        for second in 1...6 { iPad.manager.streamTick(now: Date().addingTimeInterval(Double(second))) }
        let kept = try await eventually { sent.of(.flightData).count >= 2 }
        XCTAssertTrue(kept, "told that it waits, often enough to keep its link")
        XCTAssertTrue(sent.of(.checklistUpdate).isEmpty)
        XCTAssertTrue(sent.of(.flightPlanUpdate).isEmpty)
        for message in sent.of(.flightData) {
            let data = try JSONDecoder().decode(CompanionFlightData.self, from: message.payload)
            XCTAssertNil(data.latitude)
            XCTAssertFalse(data.isFlightActive)
            XCTAssertEqual(data.aircraftRegistration, "")
            XCTAssertEqual(data.link?.access, .waiting)
        }
    }

    // MARK: - The device that follows

    private func follow(_ sent: Sent) throws -> (Device, Int) {
        let phone = makeDevice(role: .viewer)
        phone.manager.connectToPairedDevice()
        let generation = phone.manager.connectionGeneration
        XCTAssertTrue(phone.manager.adoptViewerConnection(identity: CompanionPeerIdentity(deviceID: 3, name: "Club iPad"),
                                                          generation: generation, send: sent.handler))
        return (phone, generation)
    }

    /// The iPad's flight data, with the access it grants; nil for an iPad before 6.12.0.
    private func flightData(_ access: CompanionLinkStatus.Access?, hasGPS: Bool = true) throws -> CompanionMessage {
        var data = CompanionFlightData(
            isFlightActive: true, currentPhase: "CRUISE", currentPhaseRawValue: 9, isCircuitMode: false,
            engineStartTime: nil, lineUpTime: nil, landingTime: nil, alwaysUseUTC: false,
            latitude: nil, longitude: nil, speedMPS: nil, altitudeFeet: nil, courseDegrees: nil,
            gpsSignalStatus: "good", ownGPSAvailable: hasGPS, gpsSource: "own", cockpitThemeMode: "day",
            currentWaypointIndex: 0, chronometerStartTime: nil, chronometerElapsed: 0,
            aircraftRegistration: "F-HVXA", aircraftType: "WT9 Dynamic", timestamp: Date())
        if let access {
            data.proto = CompanionProtocol.current
            data.link = CompanionLinkStatus(access: access)
        }
        return CompanionMessage(type: .flightData, payload: try JSONEncoder().encode(data))
    }

    /// The commands that went out, by name, the keep-alive apart.
    private func commands(_ sent: Sent) -> [String] {
        sent.of(.command).compactMap { try? JSONDecoder().decode(CompanionCommand.self, from: $0.payload) }
            .map { "\($0)" }.filter { $0 != "ping" }
    }

    func testThePhoneSaysItsVersion() async throws {
        let sent = Sent()
        _ = try follow(sent)
        let said = try await eventually { !sent.of(.viewerHello).isEmpty }
        XCTAssertTrue(said)
        let hello = try JSONDecoder().decode(CompanionViewerHello.self, from: try XCTUnwrap(sent.of(.viewerHello).first).payload)
        XCTAssertEqual(hello.proto, CompanionProtocol.current, "without it, it is an older build and never a guest")
        XCTAssertNotNil(hello.app)
        XCTAssertNotNil(hello.device)
    }

    /// Taken back mid-flight: the checklist and the route go off the phone's screen with it.
    func testNothingOfTheFlightStaysOnAPhoneNoLongerLetIn() throws {
        let (phone, generation) = try follow(Sent())
        let manager = phone.manager
        manager.handleReceivedMessage(try flightData(.work), generation: generation)
        manager.handleReceivedMessage(CompanionMessage(type: .checklistUpdate, payload: Data(#"{"phaseTitle":"Taxi"}"#.utf8)),
                                      generation: generation)
        XCTAssertNotNil(manager.lastReceivedChecklist)
        manager.handleReceivedMessage(try flightData(.waiting), generation: generation)
        XCTAssertNil(manager.lastReceivedChecklist)
        XCTAssertNil(manager.lastFlightPlanSnapshot)
        XCTAssertEqual(manager.connectionState, .connected, "the link stays: it waits for the answer")
    }

    /// A guest's phone sends what it may; an iPad before 6.12.0 gets every command, as before.
    func testAPhoneSendsOnlyWhatItMay() async throws {
        let sent = Sent()
        let (phone, generation) = try follow(sent)
        for access: CompanionLinkStatus.Access? in [.waiting, .look, .work, .own, nil] {
            phone.manager.handleReceivedMessage(try flightData(access), generation: generation)
            phone.manager.sendCommand(.startChronometer)
            phone.manager.sendCommand(.nextChecklistPhase)
        }
        let went = try await eventually { self.commands(sent).count >= 5 }
        XCTAssertTrue(went)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(commands(sent), ["startChronometer",                          // works
                                        "startChronometer", "nextChecklistPhase",   // the pilot's own
                                        "startChronometer", "nextChecklistPhase"])  // an older iPad
    }

    /// A flight started here (the widget, a link) while following: this device shows its own, never the other
    /// one's over it.
    func testAFlightOfThisDevicesOwnEndsTheFollowing() async throws {
        let sent = Sent()
        let (phone, generation) = try follow(sent)
        phone.manager.handleReceivedMessage(try flightData(.own), generation: generation)
        XCTAssertEqual(phone.manager.connectionState, .connected)
        phone.appState.settings.selectedRemoteAircraftId = nil
        phone.appState.settings.selectedAircraft = .wt9Dynamic
        phone.appState.startFlight()
        XCTAssertTrue(phone.appState.isFlightActive)
        let ended = try await eventually { phone.manager.currentRole == .none }
        XCTAssertTrue(ended)
        XCTAssertEqual(phone.manager.connectionState, .disconnected)
        XCTAssertTrue(phone.appState.settings.enableCompanionMode, "Companion mode stays on")
        let told = try await eventually { !sent.of(.disconnect).isEmpty }
        XCTAssertTrue(told, "the other device hears it at once")
        phone.manager.connectToPairedDevice()
        XCTAssertEqual(phone.manager.currentRole, .none, "nor does it look for it during the flight")
    }

    /// Only the pilot's own device lends its position to an iPad without one.
    func testAGuestsPhoneNeverSendsItsPosition() async throws {
        let sent = Sent()
        let (phone, generation) = try follow(sent)
        phone.location.currentLocation = CLLocation(
            coordinate: CLLocationCoordinate2D(latitude: 47.2, longitude: 7.0), altitude: 1_000, horizontalAccuracy: 5,
            verticalAccuracy: 5, course: 90, courseAccuracy: 2, speed: 50, speedAccuracy: 0.5, timestamp: Date())
        phone.manager.handleReceivedMessage(try flightData(.work, hasGPS: false), generation: generation)
        XCTAssertFalse(phone.manager.isProvidingGPS)
        phone.manager.handleReceivedMessage(try flightData(.own, hasGPS: false), generation: generation)
        XCTAssertTrue(phone.manager.isProvidingGPS)
        phone.manager.handleReceivedMessage(try flightData(.look, hasGPS: false), generation: generation)
        XCTAssertFalse(phone.manager.isProvidingGPS)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(sent.of(.peerGPS).count, 1)
    }
}
