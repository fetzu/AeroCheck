import CoreLocation
import XCTest
@testable import AeroCheck

/// The follower's MAP and figures: the other device's position while it is heard, this one's own GPS over a lost link,
/// or none, never an old figure that looks live. (t7, t8, 6.12.0)
@MainActor
final class FollowedFlightTests: XCTestCase {

    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    private func fix(latitude: Double = 47.20, age: TimeInterval = 0, satellite: Bool = true, accuracy: Double = 5,
                     verticalAccuracy: Double = 5) -> CLLocation {
        CLLocation(coordinate: CLLocationCoordinate2D(latitude: latitude, longitude: 7.10), altitude: 1_500,
                   horizontalAccuracy: accuracy, verticalAccuracy: verticalAccuracy, course: 200, courseAccuracy: 2,
                   speed: 50, speedAccuracy: satellite ? 1 : -1, timestamp: t0.addingTimeInterval(-age))
    }

    private func data(latitude: Double? = 47.30, index: Int = 1) -> CompanionFlightData {
        CompanionFlightData(
            isFlightActive: true, currentPhase: "CRUISE", currentPhaseRawValue: ChecklistPhase.cruise.rawValue,
            isCircuitMode: false, engineStartTime: t0, lineUpTime: t0, landingTime: nil, alwaysUseUTC: true,
            latitude: latitude, longitude: latitude == nil ? nil : 7.05, speedMPS: 60, altitudeFeet: 3_500,
            courseDegrees: 180, gpsSignalStatus: "good", ownGPSAvailable: true, gpsSource: "own", cockpitThemeMode: "day",
            currentWaypointIndex: index, chronometerStartTime: nil, chronometerElapsed: 0,
            aircraftRegistration: "HB-TST", aircraftType: "Test", timestamp: t0)
    }

    private func snapshot() throws -> CompanionFlightPlanSnapshot {
        let waypoints = [("LSZQ", 47.39, 7.03), ("LSGC", 47.08, 6.79), ("LSZB", 46.91, 7.50)].map {
            FlightPlanWaypoint(name: $0.0, coordinate: CLLocationCoordinate2D(latitude: $0.1, longitude: $0.2))
        }
        return CompanionConnectivityManager.flightPlanSnapshot(of: FlightPlan(name: "Test", waypoints: waypoints))
    }

    // MARK: - Whose position

    func testThePositionIsTheStreamsThenThisDevicesThenNone() {
        func position(lost: Bool, _ fix: CLLocation?) -> FollowedPosition { .now(isLost: lost, ownFix: fix, at: t0) }
        XCTAssertEqual(position(lost: false, fix()), .streamed, "never this device's while the other is heard")
        XCTAssertEqual(position(lost: true, fix()), .thisDevice)
        XCTAssertEqual(position(lost: true, nil), .frozen)
        XCTAssertEqual(position(lost: true, fix(age: 4)), .thisDevice)
        XCTAssertEqual(position(lost: true, fix(age: 6)), .frozen, "a place the aircraft has left")
        XCTAssertEqual(position(lost: true, fix(satellite: false)), .frozen, "a Wi-Fi position")
        XCTAssertEqual(position(lost: true, fix(accuracy: 400)), .frozen)
        XCTAssertEqual(position(lost: true, fix(accuracy: -1)), .frozen)
    }

    // MARK: - The figures

    func testTheFiguresGoOnFromThisDevicesGPSAndAreBlankWithout() throws {
        let live = data()
        XCTAssertEqual(CompanionStrip.speed(live.positioned(.streamed, ownFix: fix())), CompanionStrip.speed(live))

        let own = live.positioned(.thisDevice, ownFix: fix())
        XCTAssertEqual([CompanionStrip.speed(own), CompanionStrip.altitude(own), CompanionStrip.track(own)], ["97", "4921", "200"])
        let ownNext = try XCTUnwrap(CompanionNav(flightData: own, snapshot: snapshot()).next)
        let liveNext = try XCTUnwrap(CompanionNav(flightData: live, snapshot: snapshot()).next)
        let expected = fix().distance(from: CLLocation(latitude: 47.08, longitude: 6.79)) / 1852
        XCTAssertEqual(try XCTUnwrap(ownNext.distanceNM), expected, accuracy: 0.05)
        XCTAssertNotEqual(ownNext.distanceNM, liveNext.distanceNM)
        XCTAssertEqual(ownNext.ident, liveNext.ident, "the waypoint is the flight's, whatever its age")

        let none = live.positioned(.frozen, ownFix: fix())
        XCTAssertEqual([CompanionStrip.speed(none), CompanionStrip.altitude(none), CompanionStrip.track(none)], ["---", "---", "---"])
        XCTAssertNil(try XCTUnwrap(CompanionNav(flightData: none, snapshot: snapshot()).next).distanceNM)
        let blank = try XCTUnwrap(StripReading(companion: none, isBlank: true))
        XCTAssertEqual([blank.speedKnown, blank.altitudeKnown, blank.headingDegrees != nil], [false, false, false])
        XCTAssertEqual(blank.gpsSignalStatus, .good, "blank, not flagged: the flag is the flight's own GPS lost")
        XCTAssertEqual(StripReading(companion: data(latitude: nil))?.gpsSignalStatus, .lost, "which it still shows")
        XCTAssertNil(live.positioned(.thisDevice, ownFix: fix(verticalAccuracy: -1)).altitudeFeet, "a fix with no height")
    }

    // MARK: - The map's own surroundings

    func testTheMapFollowsTheStreamThenThisDeviceThenStays() throws {
        let flight = FollowedFlight()
        let route = try snapshot()
        let now = Date()
        func update(_ data: CompanionFlightData, at received: Date, lost: Bool = false, own: CLLocation? = nil, now: Date) {
            flight.update(data: data, receivedAt: received, snapshot: route, isLost: lost, ownFix: own, now: now)
        }
        update(data(), at: now, now: now)
        XCTAssertEqual(flight.location.currentLocation?.coordinate.latitude, 47.30)
        XCTAssertEqual(flight.plans.activeFlightPlan?.waypoints.map(\.name), ["LSZQ", "LSGC", "LSZB"])
        XCTAssertEqual(flight.plans.activeFlightPlan?.currentWaypointIndex, 1)

        update(data(latitude: 47.29, index: 2), at: now.addingTimeInterval(1), now: now.addingTimeInterval(1))
        XCTAssertEqual(flight.location.currentLocation?.coordinate.latitude, 47.29)
        XCTAssertEqual(flight.plans.activeFlightPlan?.currentWaypointIndex, 2, "the next waypoint moves on with the stream")

        let later = now.addingTimeInterval(8)
        let own = CLLocation(coordinate: CLLocationCoordinate2D(latitude: 47.25, longitude: 7.04), altitude: 1_000,
                             horizontalAccuracy: 5, verticalAccuracy: 5, course: 180, courseAccuracy: 1, speed: 60,
                             speedAccuracy: 1, timestamp: later)
        update(data(latitude: 47.29, index: 2), at: now.addingTimeInterval(1), lost: true, own: own, now: later)
        XCTAssertEqual(flight.position, .thisDevice)
        XCTAssertEqual(flight.location.currentLocation?.coordinate.latitude, 47.25)

        update(data(latitude: 47.29, index: 2), at: now.addingTimeInterval(1), lost: true, own: nil, now: later.addingTimeInterval(9))
        XCTAssertEqual(flight.position, .frozen)
        XCTAssertEqual(flight.location.currentLocation?.coordinate.latitude, 47.25, "where it was last known")
        XCTAssertEqual(flight.positionAt, later, "and since when")

        update(data(latitude: 47.20, index: 2), at: later.addingTimeInterval(12), now: later.addingTimeInterval(12))
        XCTAssertEqual(flight.position, .streamed)
        XCTAssertEqual(flight.location.currentLocation?.coordinate.latitude, 47.20)
    }

    /// The stream's position goes on the map at once, whatever the other device's clock says.
    func testAStreamFromAnotherClockIsAFixOfThisOnes() throws {
        let fix = try XCTUnwrap(FollowedFlight.fix(data(), at: t0.addingTimeInterval(3_600)))
        XCTAssertEqual(fix.timestamp, t0.addingTimeInterval(3_600))
        XCTAssertEqual(fix.altitude, 3_500 / 3.28084, accuracy: 0.01)
        XCTAssertNil(FollowedFlight.fix(data(latitude: nil), at: t0))
    }

    /// A guest keeps none of the flight: the plan and the position are held, never written, and the folder goes.
    func testNothingOfTheFlightIsWritten() async throws {
        let before = try Self.folders()
        var flight: FollowedFlight? = FollowedFlight()
        flight?.update(data: data(), receivedAt: Date(), snapshot: try snapshot(), isLost: false, ownFix: nil)
        try await Task.sleep(for: .milliseconds(300))
        let mine = try XCTUnwrap(Self.folders().subtracting(before).first)
        let files = (FileManager.default.subpaths(atPath: mine) ?? []).filter { path in
            var isFolder: ObjCBool = false
            FileManager.default.fileExists(atPath: "\(mine)/\(path)", isDirectory: &isFolder)
            return !isFolder.boolValue
        }
        XCTAssertEqual(files, [])
        XCTAssertNotNil(flight)
        flight = nil
        for _ in 0..<50 where FileManager.default.fileExists(atPath: mine) { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: mine), "gone with the screen")
    }

    private static func folders() throws -> Set<String> {
        let temporary = FileManager.default.temporaryDirectory
        return Set(try FileManager.default.contentsOfDirectory(atPath: temporary.path)
            .filter { $0.hasPrefix("Followed-") }.map { temporary.appendingPathComponent($0).path })
    }

    // MARK: - What the map offers

    /// The Cockpit's map, without a time over or a diversion taken from it, nor a track that isn't sent.
    func testTheFollowersMapIsTheCockpitsWithoutWhatIsThePilots() {
        let follower = MapFeatures.follower
        for feature: MapFeatures in [.recordATO, .divertCallout, .track] { XCTAssertFalse(follower.contains(feature)) }
        for feature: MapFeatures in [.route, .aircraft, .airspace, .airspaceTags, .markers, .procedures, .trackVector] {
            XCTAssertTrue(follower.contains(feature))
        }
    }

    /// Over a lost link the location is used where it is allowed, never asked for.
    func testThisDevicesGPSIsNeverAskedForInFlight() {
        for status: CLAuthorizationStatus in [.notDetermined, .denied, .restricted] {
            let manager = LocationManager()
            manager.authorizationStatus = status
            manager.startLocationUpdatesIfAllowed()
            XCTAssertFalse(manager.isLocationUpdatesActive)
            // What a request leaves behind is a start waiting for its answer.
            XCTAssertFalse(manager.isWaitingForPermission, "\(status.rawValue)")
        }
    }
}
