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
}
