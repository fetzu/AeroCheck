import XCTest
@testable import AeroCheck

/// Menu › Companion Mode: what it says of each device, what can be answered, and where the rows stay. (6.12.0)
@MainActor
final class CompanionFollowersListTests: XCTestCase {

    private typealias Row = CompanionListRow

    private func follower(_ id: UInt64, _ access: CompanionLinkStatus.Access, keep: Bool = false, named: Bool = true,
                          version: CompanionFollower.Version = .current, device: String? = "phone") -> CompanionFollower {
        var follower = CompanionFollower(key: named ? .device(id) : .connection(Int(id)),
                                         identity: named ? CompanionPeerIdentity(deviceID: id, name: "Device \(id)") : nil,
                                         access: access, waitingSince: Date(timeIntervalSince1970: 0))
        follower.keep = keep
        follower.version = version
        follower.device = device
        return follower
    }

    // MARK: - What a row says and offers

    func testEachKindOfDeviceSaysWhatItMay() {
        XCTAssertEqual(Row(follower(1, .own)).status, L10n.Companion.ownStatus)
        XCTAssertEqual(Row(follower(1, .look)).status, L10n.Companion.guestLooks)
        XCTAssertEqual(Row(follower(1, .work, keep: true)).status,
                       "\(L10n.Companion.guestWorks) · \(L10n.Companion.mayKeepShort)")
        XCTAssertEqual(Row(follower(1, .waiting)).status, L10n.Companion.asks)
        XCTAssertEqual(Row(CompanionAwayDevice(deviceID: 2, name: nil, access: .look, keep: false)).status,
                       "\(L10n.Companion.guestLooks) · \(L10n.Companion.notConnectedNow)")
        let out = Row(CompanionAwayDevice(deviceID: 2, name: nil, access: .refused, keep: false))
        XCTAssertEqual(out.status, L10n.Companion.notFollowing)
        XCTAssertEqual(out.title, L10n.Companion.aPairedDevice, "no name, no guess")
    }

    /// The buttons are the answers the session takes, no more and no less.
    func testTheButtonsAreWhatTheSessionTakes() {
        let answers: [(Row.Choice, CompanionAnswer)] = [
            (.look, .look(keep: false)), (.work, .work(keep: false)), (.own, .own), (.notThisFlight, .notThisFlight)]
        for asking in [follower(1, .waiting), follower(1, .waiting, version: .older), follower(1, .waiting, named: false),
                       follower(1, .waiting, named: false, version: .older)] {
            let possible = answers.filter { CompanionLeaderSession.isPossible($0.1, for: asking) }.map(\.0)
            XCTAssertEqual(Row(asking).choices, possible, "\(asking.version), named: \(asking.identity != nil)")
            XCTAssertEqual(Row(CompanionAuthorizationRequest(asking)).choices, possible, "the sheet offers the same")
        }
    }

    // MARK: - Rows keep their places

    func testADeviceThatDropsDoesntMoveTheOthers() {
        let all = [follower(1, .look), follower(2, .work), follower(3, .own)]
        let order = all.map(\.key)
        let dropped = Row.rows(followers: Array(all.dropFirst()),
                               away: [CompanionAwayDevice(deviceID: 1, name: nil, access: .look, keep: false)])
        XCTAssertEqual(Row.inPlace(dropped, order: order).map(\.key), order)
        let another = Row.rows(followers: [follower(9, .waiting)] + all, away: [])
        XCTAssertEqual(Row.inPlace(another, order: order).map(\.key), order + [.device(9)], "a new one goes last")
    }

    // MARK: - The mark in the header

    func testTheHeadersMarkIsTheDevicesOwnShape() {
        XCTAssertEqual(CompanionFollowingMark.symbol(for: ["phone"]), "iphone")
        XCTAssertEqual(CompanionFollowingMark.symbol(for: ["pad"]), "ipad")
        XCTAssertEqual(CompanionFollowingMark.symbol(for: [nil]), "iphone", "an older build's hello doesn't say")
        XCTAssertEqual(CompanionFollowingMark.symbol(for: ["pad", "phone"]), "ipad.and.iphone")
    }

    // MARK: - On the real manager

    private func makeLeader() -> (CompanionConnectivityManager, AppState, [AnyObject]) {
        let manager = CompanionConnectivityManager(defaults: makeTestDefaults(), usesWiFiAware: false)
        let appState = makeTestAppState()
        let location = LocationManager(), plans = makeTestPlanManager()
        manager.configure(appState: appState, locationManager: location, flightPlanManager: plans)
        manager.pairedDevices = [CompanionPairedDevice(name: "Friend's iPad", pairingName: nil, deviceIDs: [7])]
        manager.currentRole = .master
        addTeardownBlock { @MainActor in
            manager.disconnect()
            if appState.isFlightActive { appState.cancelFlight() }
        }
        return (manager, appState, [location, plans])   // held by the test: the manager keeps them weakly
    }

    @discardableResult
    private func connect(_ id: UInt64, to manager: CompanionConnectivityManager, proto: Int? = CompanionProtocol.current) throws -> Int? {
        guard let number = manager.adoptMasterConnection(identity: CompanionPeerIdentity(deviceID: id, name: "Friend's iPad"),
                                                         send: { _ in }) else { return nil }
        let hello = CompanionViewerHello(isSubscribed: false, proto: proto, app: nil, device: "pad")
        manager.handleReceivedMessage(CompanionMessage(type: .viewerHello, payload: try JSONEncoder().encode(hello)),
                                      generation: number)
        return number
    }

    /// In the climb nothing comes up; the mark counts it, and the list answers it.
    func testADeviceThatAsksInFlightIsCountedAndAnsweredFromTheList() throws {
        let (manager, appState, held) = makeLeader()
        appState.settings.selectedRemoteAircraftId = nil
        appState.settings.selectedAircraft = .wt9Dynamic
        appState.startFlight()
        appState.currentPhase = .climb
        try connect(7, to: manager)
        XCTAssertNil(manager.pendingAuthorization)
        XCTAssertEqual([manager.askingCount, manager.followingCount], [1, 0])
        manager.answer(.device(7), .look(keep: false))
        XCTAssertEqual([manager.askingCount, manager.followingCount], [0, 1])
        XCTAssertEqual(held.count, 2)
    }

    /// End, then a change of mind: the row stays, and the device follows when it comes back.
    func testAnEndCanBeTakenBack() throws {
        let (manager, _, held) = makeLeader()
        try connect(7, to: manager)
        manager.answer(.device(7), .work(keep: false))
        manager.answer(.device(7), .notThisFlight)
        XCTAssertTrue(manager.followers.isEmpty)
        XCTAssertEqual(manager.awayDevices.map(\.access), [.refused])
        XCTAssertEqual(manager.awayDevices.first?.name, "Friend's iPad", "named as the paired list names it")
        XCTAssertNil(try connect(7, to: manager), "kept out meanwhile")

        manager.answer(.device(7), .look(keep: false))
        XCTAssertEqual(manager.awayDevices.map(\.access), [.look])
        try connect(7, to: manager)
        XCTAssertEqual(manager.followers.map(\.access), [.look])
        XCTAssertTrue(manager.awayDevices.isEmpty)
        XCTAssertEqual(held.count, 2)
    }

    /// Close says "later": the question doesn't come back by itself, and Settings brings it back.
    func testAQuestionClosedWaitsUntilItIsAskedFor() throws {
        let (manager, _, held) = makeLeader()
        try connect(7, to: manager)
        manager.setAside(try XCTUnwrap(manager.pendingAuthorization))
        XCTAssertNil(manager.pendingAuthorization)
        manager.checkConnectionHealth()
        XCTAssertNil(manager.pendingAuthorization)
        XCTAssertEqual(manager.askingCount, 1, "it still asks")
        let waiting = try XCTUnwrap(manager.follower(manager.pairedDevices[0]))
        manager.askAgain(about: waiting.key)
        XCTAssertEqual(manager.pendingAuthorization?.key, waiting.key)
        XCTAssertEqual(held.count, 2)
    }
}
