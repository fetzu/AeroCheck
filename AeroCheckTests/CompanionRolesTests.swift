import XCTest
import UIKit
@testable import AeroCheck

/// Which side a device is on: it runs the flight, or follows another device's. One switch, each device's own,
/// that starts where the device's kind put it before. (6.12.0)
@MainActor
final class CompanionRolesTests: XCTestCase {

    private func makeDevice() -> (CompanionConnectivityManager, AppState, [AnyObject]) {
        let manager = CompanionConnectivityManager(defaults: makeTestDefaults(), usesWiFiAware: false)
        let appState = makeTestAppState()
        appState.settings.enableCompanionMode = true
        let location = LocationManager()
        let plans = makeTestPlanManager()
        manager.configure(appState: appState, locationManager: location, flightPlanManager: plans)
        manager.pairedDevices = [CompanionPairedDevice(name: "Other device", pairingName: nil, deviceIDs: [3])]
        addTeardownBlock { @MainActor in
            manager.disconnect()
            if appState.isFlightActive { appState.cancelFlight() }
        }
        return (manager, appState, [location, plans])
    }

    /// Nothing changes for a pair of today: the iPad runs the flight, the iPhone follows.
    func testADeviceStartsOnTheSideOfItsKind() {
        let (manager, _, held) = makeDevice()
        withExtendedLifetime(held) {
            XCTAssertEqual(CompanionRole.automatic(for: .pad), .master)
            XCTAssertEqual(CompanionRole.automatic(for: .phone), .viewer)
            XCTAssertEqual(manager.deviceRole, CompanionRole.automatic(for: UIDevice.current.userInterfaceIdiom))
        }
    }

    func testTheSwitchPutsAnyDeviceOnEitherSide() {
        let (manager, appState, held) = makeDevice()
        withExtendedLifetime(held) {
            for follows in [true, false, true] {
                manager.setFollowsAnotherDevice(follows)
                XCTAssertEqual(appState.settings.followsAnotherDevice, follows)
                XCTAssertEqual(manager.deviceRole, follows ? .viewer : .master)
                XCTAssertEqual(manager.currentRole, follows ? .viewer : .master, "and it starts on that side")
            }
        }
    }

    /// Leading a flight with a follower connected, then set to follow: the follower's link ends with it.
    func testChangingSidesEndsTheLink() throws {
        let (manager, _, held) = makeDevice()
        try withExtendedLifetime(held) {
            manager.setFollowsAnotherDevice(false)
            manager.startListening()
            _ = try XCTUnwrap(manager.adoptMasterConnection(identity: CompanionPeerIdentity(deviceID: 7, name: nil),
                                                            send: { _ in }))
            XCTAssertEqual(manager.followers.count, 1)
            manager.setFollowsAnotherDevice(true)
            XCTAssertTrue(manager.followers.isEmpty)
            XCTAssertEqual(manager.currentRole, .viewer)
            let browses = manager.browseStarts
            manager.setFollowsAnotherDevice(true)
            XCTAssertEqual(manager.browseStarts, browses, "the same choice again changes nothing")
        }
    }

    func testWithCompanionModeOffTheSwitchStartsNothing() {
        let (manager, appState, held) = makeDevice()
        withExtendedLifetime(held) {
            appState.settings.enableCompanionMode = false
            manager.setFollowsAnotherDevice(true)
            XCTAssertEqual(manager.deviceRole, .viewer)
            XCTAssertEqual(manager.currentRole, .none)
        }
    }

    /// Its own flight over, a device that follows looks for the other one again.
    func testADeviceFollowsAgainAfterItsOwnFlight() async throws {
        let (manager, appState, held) = makeDevice()
        manager.setFollowsAnotherDevice(true)
        appState.settings.selectedRemoteAircraftId = nil
        appState.settings.selectedAircraft = .wt9Dynamic
        appState.startFlight()
        try await wait { manager.currentRole == .none }
        manager.autoConnectIfReady()
        XCTAssertEqual(manager.currentRole, .none, "not during the flight")
        appState.cancelFlight()
        try await wait { manager.currentRole == .viewer }
        withExtendedLifetime(held) {}
    }

    private func wait(_ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(3)
        while !condition() {
            if Date() > deadline { return XCTFail("never came") }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    // MARK: - Each device's own

    func testTheSideIsSavedAndNeverTakenFromAnotherDevice() throws {
        var here = AppSettings()
        XCTAssertNil(here.followsAnotherDevice, "never touched: the kind's default")
        XCTAssertNil(try JSONDecoder().decode(AppSettings.self, from: Data("{}".utf8)).followsAnotherDevice,
                     "a file from before 6.12.0")
        for mine: Bool? in [true, false, nil] {
            here.followsAnotherDevice = mine
            let saved = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(here))
            XCTAssertEqual(saved.followsAnotherDevice, mine)
            var other = AppSettings()
            other.followsAnotherDevice = mine == true ? false : true
            XCTAssertEqual(other.keepingCompanionChoices(of: here).followsAnotherDevice, mine)
            XCTAssertEqual(AppSettings.takingFile(other, lastSavedHere: here).followsAnotherDevice, mine)
            XCTAssertNil(AppSettings.takingFile(other, lastSavedHere: nil).followsAnotherDevice,
                         "a fresh install reading another device's file")
        }
    }
}
