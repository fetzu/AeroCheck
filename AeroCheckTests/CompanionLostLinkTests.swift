import XCTest
@testable import AeroCheck

/// A follower that hears nothing sends nothing: its buttons say NOT SENT, and no tap leaves for a device that may be
/// gone, to arrive when nobody expects it any more. (review UX11-15, 6.12.0)
@MainActor
final class CompanionLostLinkTests: XCTestCase {

    /// Real time: the follower judges the age by its own clock. The link is let go at ten seconds, the page is old
    /// at five.
    func testNothingIsSentOnceTheDataIsOld() async throws {
        let manager = CompanionConnectivityManager(defaults: makeTestDefaults(), usesWiFiAware: false)
        let appState = makeTestAppState()
        let location = LocationManager(), plans = makeTestPlanManager()
        manager.configure(appState: appState, locationManager: location, flightPlanManager: plans)
        addTeardownBlock { @MainActor in manager.disconnect() }
        manager.currentRole = .viewer
        let sent = CompanionLinkTests.SentMessages()
        XCTAssertTrue(manager.adoptViewerConnection(identity: CompanionPeerIdentity(deviceID: 3, name: "Pilot's iPad"),
                                                    generation: manager.connectionGeneration, send: sent.handler))
        var data = CompanionFlightData.withheld(.own, app: "6.12.0", at: Date())
        data.link = CompanionLinkStatus(access: .own)
        manager.handleReceivedMessage(CompanionMessage(type: .flightData, payload: try JSONEncoder().encode(data)),
                                      generation: manager.connectionGeneration)

        func starts() -> Int {
            sent.of(.command).compactMap { try? JSONDecoder().decode(CompanionCommand.self, from: $0.payload) }
                .filter { if case .startChronometer = $0 { return true } else { return false } }.count
        }
        manager.sendCommand(.startChronometer)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(starts(), 1, "a fresh link takes it")

        try await Task.sleep(for: .seconds(CompanionTiming.streamStaleAfter + 0.4))
        XCTAssertEqual(manager.connectionState, .connected, "not let go yet")
        manager.sendCommand(.startChronometer)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(starts(), 1, "nothing heard for five seconds: nothing sent")
        XCTAssertNotNil(location)
    }

    // MARK: - The flight stays on screen while the link is lost (6.12.0 device check)

    private func followerOfAFlight(_ access: CompanionLinkStatus.Access, isFlightActive: Bool)
        throws -> (CompanionConnectivityManager, [AnyObject]) {
        let manager = CompanionConnectivityManager(defaults: makeTestDefaults(), usesWiFiAware: false)
        let appState = makeTestAppState(), location = LocationManager(), plans = makeTestPlanManager()
        manager.configure(appState: appState, locationManager: location, flightPlanManager: plans)
        addTeardownBlock { @MainActor in manager.disconnect() }
        manager.connectToPairedDevice()
        let generation = manager.connectionGeneration
        XCTAssertTrue(manager.adoptViewerConnection(identity: CompanionPeerIdentity(deviceID: 3, name: "Pilot's iPad"),
                                                    generation: generation, send: { _ in }))
        var data = CompanionFlightData.withheld(access, app: "6.12.0", at: Date())
        data.link = CompanionLinkStatus(access: access)
        var wire = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(data)) as? [String: Any])
        wire["isFlightActive"] = isFlightActive
        manager.handleReceivedMessage(CompanionMessage(type: .flightData, payload: try JSONSerialization.data(withJSONObject: wire)),
                                      generation: generation)
        return (manager, [appState, location, plans])
    }

    func testAFlightIsNotGivenUpAfterHalfAMinute() {
        let now = Date()
        func state(after seconds: TimeInterval, inFlight: Bool) -> CompanionConnectionState {
            CompanionConnectivityManager.viewerLookingState(linkLostAt: now.addingTimeInterval(-seconds), now: now,
                                                            inFlight: inFlight)
        }
        XCTAssertEqual(state(after: 31, inFlight: true), .reconnecting, "the flight's screen stays")
        XCTAssertEqual(state(after: 29 * 60, inFlight: true), .reconnecting)
        XCTAssertEqual(state(after: 31 * 60, inFlight: true), .connecting, "not for ever")
        XCTAssertEqual(state(after: 31, inFlight: false), .connecting, "on the ground, as before")
    }

    /// The pauses between two tries, after a link that dropped: short with a flight, longer each time without.
    func testAFlightIsLookedForMoreOften() throws {
        for (access, isFlightActive, expected) in [(CompanionLinkStatus.Access.own, true, 4.0), (.look, true, 4),
                                                   (.own, false, 8), (.waiting, true, 8)] {
            let (manager, held) = try followerOfAFlight(access, isFlightActive: isFlightActive)
            manager.handleDisconnection(generation: manager.connectionGeneration, reason: .silence(10))
            XCTAssertEqual(manager.connectionState, .reconnecting)
            manager.connectToPairedDevice()
            manager.browseWatchdogFired(generation: manager.connectionGeneration)
            manager.browseWatchdogFired(generation: manager.connectionGeneration)
            XCTAssertEqual(manager.viewerFailedAttempts, 3)
            let said = try XCTUnwrap(manager.diagnostics.first)
            XCTAssertTrue(said.hasSuffix("in \(Int(expected)) s"), "\(access.rawValue), flight \(isFlightActive): \(said)")
            withExtendedLifetime(held) {}
        }
    }

    /// Airplane Mode is switched off in Control Center, which never sends the app to the background.
    func testClosingControlCenterLooksAtOnce() throws {
        let (manager, held) = try followerOfAFlight(.own, isFlightActive: true)
        var browses = manager.browseStarts
        manager.appBecameActive()
        XCTAssertEqual(manager.browseStarts, browses, "a live link is left alone")

        manager.handleDisconnection(generation: manager.connectionGeneration, reason: .silence(10))
        browses = manager.browseStarts
        manager.appBecameActive()
        XCTAssertEqual(manager.browseStarts, browses + 1, "not after the pause")
        XCTAssertEqual(manager.connectionState, .reconnecting, "and the flight's screen stays")

        // A connection waiting for the first frame is on its way already.
        XCTAssertTrue(manager.adoptViewerConnection(identity: CompanionPeerIdentity(deviceID: 3, name: nil),
                                                    generation: manager.connectionGeneration, send: { _ in }))
        manager.appBecameActive()
        XCTAssertNotNil(manager.leaderLink)
        withExtendedLifetime(held) {}
    }

    /// The first browse, on the ground, isn't started twice by the launch itself.
    func testAFirstSearchIsNotStartedAgain() {
        let manager = CompanionConnectivityManager(defaults: makeTestDefaults(), usesWiFiAware: false)
        addTeardownBlock { @MainActor in manager.disconnect() }
        manager.connectToPairedDevice()
        manager.appBecameActive()
        XCTAssertEqual(manager.browseStarts, 1)
    }
}
