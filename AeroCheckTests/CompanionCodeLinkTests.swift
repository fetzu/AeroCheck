import Network
import XCTest
@testable import AeroCheck

/// A passenger's link by QR code: what the code says, the connection it opens (a real one, over the simulator's own loopback),
/// and who gets in with it. (6.12.0)
@MainActor
final class CompanionCodeLinkTests: XCTestCase {

    // MARK: - The code

    func testTheCodeSurvivesItsAddress() throws {
        let code = CompanionCode.fresh()
        XCTAssertEqual(CompanionCode(url: code.url), code)
        XCTAssertNotEqual(CompanionCode.fresh(), code)
        // What a browser asks the website for: nothing of the code.
        let asked = try XCTUnwrap(URLComponents(url: code.url, resolvingAgainstBaseURL: false))
        XCTAssertNil(asked.query)
        XCTAssertEqual(asked.path, "/passenger")
        XCTAssertLessThan(code.url.absoluteString.count, 100, "a small QR code, read at arm's length")
        // From the website's page, in any of its languages.
        let fragment = try XCTUnwrap(code.url.fragment)
        XCTAssertEqual(CompanionCode(url: try XCTUnwrap(URL(string: "aerocheck://passenger#\(fragment)"))), code)
        XCTAssertEqual(CompanionCode(url: try XCTUnwrap(URL(string: "https://aerocheck.app/fr/passenger/#\(fragment)"))), code)
    }

    func testAnythingElseIsNoCode() throws {
        let fragment = try XCTUnwrap(CompanionCode.fresh().url.fragment)
        for text in ["https://aerocheck.app/passenger", "https://aerocheck.app/passenger#", "https://aerocheck.app/passenger#abc.def",
                     "https://example.com/passenger#\(fragment)", "http://aerocheck.app/passenger#\(fragment)",
                     "https://aerocheck.app/flight#\(fragment)", "aerocheck://start-flight#\(fragment)",
                     "https://aerocheck.app/passenger#\(fragment.dropLast(4))", "https://aerocheck.app/passenger#\(fragment).x"] {
            XCTAssertNil(CompanionCode(url: try XCTUnwrap(URL(string: text))), text)
        }
    }

    /// A device can't choose the number it has on the pilot's side, so it can't pass for another.
    func testAPassengersNumberIsTheCodesOwn() {
        let one = CompanionCode.fresh(), other = CompanionCode.fresh(), id = CompanionCodeGreeting.freshID()
        XCTAssertEqual(one.followerID(of: id), one.followerID(of: id))
        XCTAssertNotEqual(one.followerID(of: id), other.followerID(of: id))
        XCTAssertNotEqual(one.followerID(of: id), one.followerID(of: CompanionCodeGreeting.freshID()))
    }

    // MARK: - The connection

    private func startListener(_ code: CompanionCode) async throws -> (CompanionCodeListener, NWEndpoint) {
        let listener = CompanionCodeListener(code: code)
        let ready = expectation(description: "listening")
        ready.assertForOverFulfill = false
        listener.onEvent = { if $0 == "the code answers" { ready.fulfill() } }
        listener.start()
        addTeardownBlock { @MainActor in listener.stop() }
        await fulfillment(of: [ready], timeout: 10)
        return (listener, .hostPort(host: "127.0.0.1", port: try XCTUnwrap(listener.port)))
    }

    func testTheCodeOpensAConnectionThatCarriesTheMessages() async throws {
        let code = CompanionCode.fresh()
        let (listener, endpoint) = try await startListener(code)
        let greeting = CompanionCodeGreeting(id: CompanionCodeGreeting.freshID(), device: "phone")
        let seeker = CompanionCodeSeeker(code: code, greeting: greeting)
        let arrived = expectation(description: "greeted"), connected = expectation(description: "connected")
        var pilot: CompanionCodeWire?, passenger: CompanionCodeWire?, said: CompanionCodeGreeting?
        listener.onConnection = { pilot = $0; said = $1; arrived.fulfill() }
        seeker.onConnection = { passenger = $0; connected.fulfill() }
        seeker.connect(to: endpoint)
        await fulfillment(of: [arrived, connected], timeout: 10)
        XCTAssertEqual(said, greeting)

        let here = try XCTUnwrap(pilot), there = try XCTUnwrap(passenger)
        // As large as a long checklist, and several at once: each arrives whole, in order.
        let sent = (1...5).map { CompanionMessage(type: .checklistUpdate, payload: Data(repeating: UInt8($0), count: $0 * 20_000)) }
        Task { for message in sent { try? await here.send(message) } }
        for message in sent {
            let got = try await there.receive()
            XCTAssertEqual(got?.type, message.type)
            XCTAssertEqual(got?.payload, message.payload)
        }
        try await there.send(CompanionMessage(type: .viewerHello, payload: Data("hello".utf8)))
        let hello = try await here.receive()
        XCTAssertEqual(hello?.payload, Data("hello".utf8))

        there.close()
        let end = try? await here.receive()
        XCTAssertNil(end ?? nil, "the other side hears that it closed")
        here.close()
    }

    func testAnotherCodeOpensNothing() async throws {
        let (listener, endpoint) = try await startListener(.fresh())
        listener.onConnection = { _, _ in XCTFail("nobody without the code") }
        let wire = CompanionCodeWire(NWConnection(to: endpoint, using: CompanionCode.fresh().parameters))
        do {
            try await wire.open(within: 3)
            XCTFail("opened with another key")
        } catch {}
    }

    /// The same name with another key: the pilot's side is not what it says.
    func testATryThatHangsIsGivenUp() async throws {
        // Nothing answers there, and nothing refuses: the documentation's own address.
        let wire = CompanionCodeWire(NWConnection(host: "192.0.2.1", port: 9, using: CompanionCode.fresh().parameters))
        let started = Date()
        do {
            try await wire.open(within: 1)
            XCTFail("opened on nothing")
        } catch {}
        XCTAssertLessThan(Date().timeIntervalSince(started), 3)
    }

    // MARK: - How long it is good for

    func testACodeIsOneFlights() {
        let now = Date(timeIntervalSince1970: 1_800_000_000), flight = UUID()
        var code = CompanionFlightCode(code: .fresh())
        XCTAssertTrue(code.follow(flightID: nil, now: now), "shown before START")
        XCTAssertTrue(code.follow(flightID: flight, now: now))
        XCTAssertTrue(code.follow(flightID: nil, now: now), "the guests hear how it ended")
        XCTAssertTrue(code.follow(flightID: nil, now: now.addingTimeInterval(CompanionLeaderSession.farewellTime - 1)))
        XCTAssertFalse(code.follow(flightID: nil, now: now.addingTimeInterval(CompanionLeaderSession.farewellTime)))

        var next = CompanionFlightCode(code: .fresh(), flightID: flight)
        XCTAssertFalse(next.follow(flightID: UUID(), now: now), "another flight, another code")
    }

    func testTheDoorIsOpenWhileTheCodeIsOnScreen() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        var door = CompanionCodeDoor()
        door.close(now: now)
        XCTAssertFalse(door.admits(at: now), "never opened")
        door.open()
        XCTAssertTrue(door.admits(at: now.addingTimeInterval(3_600)))
        door.close(now: now)
        XCTAssertTrue(door.admits(at: now.addingTimeInterval(19)))
        XCTAssertFalse(door.admits(at: now.addingTimeInterval(20)))
    }

    // MARK: - Who gets in

    private struct Side {
        let manager: CompanionConnectivityManager
        let appState: AppState
        let defaults: UserDefaults
        /// The manager keeps its sources weakly.
        let held: [AnyObject]
    }

    private func makeSide(defaults: UserDefaults? = nil, appState: AppState? = nil) -> Side {
        let defaults = defaults ?? makeTestDefaults()
        let manager = CompanionConnectivityManager(defaults: defaults, usesWiFiAware: false)
        let appState = appState ?? makeTestAppState(), location = LocationManager(), plans = makeTestPlanManager()
        appState.settings.selectedRemoteAircraftId = nil
        appState.settings.selectedAircraft = .wt9Dynamic
        appState.settings.followsAnotherDevice = false
        manager.configure(appState: appState, locationManager: location, flightPlanManager: plans)
        addTeardownBlock { @MainActor in
            manager.disconnect()
            if appState.isFlightActive { appState.cancelFlight() }
        }
        return Side(manager: manager, appState: appState, defaults: defaults, held: [location, plans])
    }

    private final class Heard: @unchecked Sendable {
        private let lock = NSLock()
        private var messages: [CompanionMessage] = []
        func add(_ message: CompanionMessage) { lock.withLock { messages.append(message) } }
        var types: [CompanionMessage.MessageType] { lock.withLock { messages.map(\.type) } }
    }

    private func scan(_ id: Data, on side: Side, heard: Heard? = nil, now: Date = Date()) throws -> Int? {
        guard let number = side.manager.takeByCode(CompanionCodeGreeting(id: id, device: "phone"), send: { heard?.add($0) }, now: now) else { return nil }
        let hello = CompanionViewerHello(isSubscribed: false, proto: CompanionProtocol.current, app: nil, device: "phone")
        side.manager.handleReceivedMessage(CompanionMessage(type: .viewerHello, payload: try JSONEncoder().encode(hello)), generation: number)
        return number
    }

    /// One scan: no question, it looks, and the pilot's Companion settings are as they were.
    func testWhoScansTheCodeLooksWithoutAQuestion() throws {
        let side = makeSide(), manager = side.manager
        XCTAssertFalse(side.appState.settings.enableCompanionMode)
        side.appState.startFlight()
        manager.showCode(mayKeep: true)
        XCTAssertNotNil(try scan(CompanionCodeGreeting.freshID(), on: side))
        XCTAssertNil(manager.pendingAuthorization)
        XCTAssertEqual(manager.followers.map(\.access), [.look])
        XCTAssertEqual(manager.followers.map(\.keep), [true])
        XCTAssertFalse(side.appState.settings.enableCompanionMode)
        XCTAssertEqual(side.appState.settings.followsAnotherDevice, false)

        // The pilot can let it work; it can't be made their own, the code says nothing of whose it is.
        let row = CompanionListRow(try XCTUnwrap(manager.followers.first))
        XCTAssertEqual(row.choices, [.look, .work, .notThisFlight])
        manager.answer(row.key, .own)
        XCTAssertEqual(manager.followers.map(\.access), [.look])
        XCTAssertTrue(manager.alwaysAllowedDevices.ids.isEmpty)
        manager.answer(row.key, .work(keep: false))
        XCTAssertEqual(manager.followers.map(\.access), [.work])
    }

    /// Three in all. An iPad whose Wi-Fi Aware connects one device still takes passengers by code beside it.
    func testApplesLimitIsNotTheCodes() {
        let session = CompanionLeaderSession(app: nil, ceiling: 1)
        final class Line: CompanionTransport {
            func send(_ message: CompanionMessage) {}
            func close() {}
        }
        func open(_ id: UInt64, byCode: Bool) -> Bool {
            session.open(connection: Int(id), identity: CompanionPeerIdentity(deviceID: id, name: nil, isByCode: byCode), transport: Line())
        }
        XCTAssertTrue(open(1, byCode: false))
        XCTAssertFalse(open(2, byCode: false), "Wi-Fi Aware connects one here")
        XCTAssertTrue(open(3, byCode: true))
        XCTAssertTrue(open(4, byCode: true))
        XCTAssertFalse(open(5, byCode: true), "three in all")
    }

    /// A picture of the code is worth nothing once the page is closed, and one who is in comes back at any time.
    func testOnlyTheCodeOnScreenLetsANewDeviceIn() throws {
        let side = makeSide(), manager = side.manager
        side.appState.startFlight()
        manager.showCode(mayKeep: false)
        let friend = CompanionCodeGreeting.freshID()
        let first = try XCTUnwrap(try scan(friend, on: side))
        manager.hideCode()
        let later = Date().addingTimeInterval(CompanionCodeDoor.grace + 1)

        manager.handleDisconnection(generation: first, reason: .receiveEnded)   // a locked phone
        XCTAssertNotNil(try scan(friend, on: side, now: later), "back without the code on screen")
        XCTAssertEqual(manager.followers.map(\.access), [.look])
        XCTAssertNil(try scan(CompanionCodeGreeting.freshID(), on: side, now: later))
        XCTAssertEqual(manager.followers.count, 1)
    }

    /// "Not this flight" stays a no: neither with its number, nor with a new one while the code is off the screen.
    func testADeviceSentAwayDoesNotComeBack() async throws {
        let side = makeSide(), manager = side.manager
        side.appState.startFlight()
        manager.showCode(mayKeep: false)
        let stranger = CompanionCodeGreeting.freshID(), heard = Heard()
        XCTAssertNotNil(try scan(stranger, on: side))
        manager.hideCode()
        manager.answer(try XCTUnwrap(manager.followers.first).key, .notThisFlight)
        let later = Date().addingTimeInterval(CompanionCodeDoor.grace + 1)
        XCTAssertNil(try scan(stranger, on: side, heard: heard, now: later))
        XCTAssertNil(try scan(CompanionCodeGreeting.freshID(), on: side, now: later))
        XCTAssertTrue(manager.followers.isEmpty)
        XCTAssertEqual(manager.awayDevices.map(\.name), ["iPhone"], "named in the list, to be let in again")
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(heard.types.last, .disconnect, "it is told")
    }

    /// The pilot's app restarted in flight: the friend's phone still has the code.
    func testTheCodeSurvivesARelaunchInFlight() throws {
        let side = makeSide(), friend = CompanionCodeGreeting.freshID()
        side.appState.startFlight()
        side.manager.showCode(mayKeep: true)
        XCTAssertNotNil(try scan(friend, on: side))
        let code = side.manager.flightCode?.code

        let again = makeSide(defaults: side.defaults, appState: side.appState)
        XCTAssertEqual(again.manager.flightCode?.code, code)
        XCTAssertNotNil(try scan(friend, on: again))
        XCTAssertEqual(again.manager.followers.map(\.access), [.look])
        XCTAssertEqual(again.manager.followers.map(\.keep), [true])
        XCTAssertNil(try scan(CompanionCodeGreeting.freshID(), on: again), "not on screen after a relaunch")
    }

    /// The next flight has another code, and what the old one had switched on is off.
    func testTheCodeGoesWithItsFlight() throws {
        let side = makeSide(), manager = side.manager
        side.appState.startFlight()
        manager.showCode(mayKeep: false)
        let old = manager.flightCode?.code
        XCTAssertEqual(manager.deviceRole, .master)
        side.appState.cancelFlight()
        side.appState.startFlight()
        manager.showCode(mayKeep: false)
        XCTAssertNotNil(manager.flightCode)
        XCTAssertNotEqual(manager.flightCode?.code, old)
        manager.disconnect()
        XCTAssertNil(manager.flightCode)
        XCTAssertEqual(manager.currentRole, .none)
    }

    // MARK: - The passenger's side

    /// A pilot with an iPad of their own follows a friend's flight: their settings aren't touched, and leaving gives them back.
    func testFollowingByCodeLeavesTheSettingsAlone() {
        let side = makeSide(), manager = side.manager
        XCTAssertTrue(manager.join(.fresh()))
        XCTAssertEqual(manager.deviceRole, .viewer)
        XCTAssertEqual(manager.currentRole, .viewer)
        XCTAssertFalse(side.appState.settings.enableCompanionMode)
        XCTAssertEqual(side.appState.settings.followsAnotherDevice, false)
        manager.leaveCode()
        XCTAssertNil(manager.joinedCode)
        XCTAssertEqual(manager.deviceRole, .master)
        XCTAssertEqual(manager.connectionState, .disconnected)
    }

    /// The same device keeps its number for the code over a relaunch, or it would come back as a stranger.
    func testAPassengerIsTheSameDeviceAfterARelaunch() {
        let side = makeSide(), code = CompanionCode.fresh()
        side.manager.join(code)
        let id = side.manager.joinedCode?.id
        XCTAssertEqual(makeSide(defaults: side.defaults).manager.joinedCode?.id, id)
        side.manager.join(code)
        XCTAssertEqual(side.manager.joinedCode?.id, id, "scanned twice")
        side.manager.join(.fresh())
        XCTAssertNotEqual(side.manager.joinedCode?.id, id, "another flight's code, another number")
    }

    /// "End" on the pilot's side, then the code shown again: the page says that whoever scans it sees the flight.
    func testSentAwayAndScanningAgainIsANewGuest() throws {
        let side = makeSide(), manager = side.manager, code = CompanionCode.fresh()
        manager.join(code)
        let id = manager.joinedCode?.id, generation = manager.connectionGeneration
        XCTAssertTrue(manager.adoptViewerConnection(identity: CompanionPeerIdentity(deviceID: 3, name: "Pilot's iPad"),
                                                    generation: generation, send: { _ in }))
        let no = try JSONEncoder().encode(CompanionFlightData.withheld(.refused, app: nil, at: Date()))
        manager.handleReceivedMessage(CompanionMessage(type: .flightData, payload: no), generation: generation)
        XCTAssertEqual(manager.turnedAway?.access, .refused)
        manager.askToFollowAgain()
        XCTAssertEqual(manager.joinedCode?.id, id, "asking again is the same device, still refused")
        manager.join(code)
        XCTAssertNotEqual(manager.joinedCode?.id, id)
        XCTAssertNil(manager.turnedAway)
        let fresh = manager.joinedCode?.id
        manager.join(code)
        XCTAssertEqual(manager.joinedCode?.id, fresh, "scanned twice, one guest")
    }

    func testAFlightOfThisDevicesOwnIsNeverCovered() {
        let side = makeSide()
        side.appState.startFlight()
        XCTAssertFalse(side.manager.join(.fresh()))
        XCTAssertNil(side.manager.joinedCode)
    }
}
