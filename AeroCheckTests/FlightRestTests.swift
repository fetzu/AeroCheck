import CoreLocation
import XCTest
@testable import AeroCheck

/// A flight left open: when the device rests with it, what that switches off, what wakes it, and the one reminder.
@MainActor
final class FlightRestTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_798_000_000)
    private func at(_ minutes: Double) -> Date { start.addingTimeInterval(minutes * 60) }

    /// `metres` north of a parking.
    private func fix(_ metres: Double = 0, minutes: Double, speed: Double = 0, accuracy: Double = 5) -> CLLocation {
        CLLocation(coordinate: .init(latitude: 47 + metres / 111_195, longitude: 7), altitude: 500, horizontalAccuracy: accuracy,
                   verticalAccuracy: 5, course: 0, courseAccuracy: 1, speed: speed, speedAccuracy: 0.5, timestamp: at(minutes))
    }

    private func parked(until minutes: Double, movedAt: Double? = nil) -> FlightMotion {
        var motion = FlightMotion()
        if let movedAt {
            motion.note(fix(-500, minutes: movedAt, speed: 8), now: at(movedAt))
            motion.note(fix(minutes: movedAt + 0.1), now: at(movedAt + 0.1))
        }
        motion.note(fix(minutes: minutes), now: at(minutes))
        return motion
    }

    // MARK: - The rule

    func testFiveMinutesAfterTheEngineStopped() {
        func reason(_ now: Double, used: Double? = nil, motion: FlightMotion = FlightMotion()) -> FlightRest.Reason? {
            FlightRestRule.reason(engineStop: at(0), landing: at(-6), motion: motion, lastUse: used.map(at), now: at(now))
        }
        XCTAssertNil(reason(4.9))
        XCTAssertEqual(reason(5), .engineStopped(at(0)), "with no GPS at all too: the pilot said that the engine is off")
        XCTAssertNil(reason(7, used: 3), "five minutes from the last touch")
        XCTAssertEqual(reason(8, used: 3), .engineStopped(at(0)))
        var pushed = parked(until: 0)
        pushed.note(fix(60, minutes: 4), now: at(4))
        XCTAssertNil(reason(6, motion: pushed), "pushed into the hangar meanwhile")
        XCTAssertNotNil(reason(9, motion: pushed))
        var flying = parked(until: 0)
        flying.note(fix(9_000, minutes: 20, speed: 50), now: at(20))
        XCTAssertNil(reason(60, motion: flying), "off again with the flight still open, and the GPS lost in the air")
    }

    func testTwentyMinutesAfterALandingWithoutTheTap() {
        func reason(_ now: Double, motion: FlightMotion) -> FlightRest.Reason? {
            FlightRestRule.reason(engineStop: nil, landing: at(0), motion: motion, lastUse: nil, now: at(now))
        }
        XCTAssertNil(reason(23.9, motion: parked(until: 23.9, movedAt: 4)), "from when it stopped moving, not from the landing")
        XCTAssertEqual(reason(24.5, motion: parked(until: 24.5, movedAt: 4)), .landed(at(0)))
        XCTAssertNil(reason(30, motion: parked(until: 27)), "no fix for three minutes: it may have left")
        XCTAssertNil(reason(30, motion: FlightMotion()))
        XCTAssertNil(FlightRestRule.reason(engineStop: nil, landing: nil, motion: parked(until: 60), lastUse: nil, now: at(60)),
                     "before the first landing nothing rests, however long the hold")
    }

    func testAParkedDevicesFixesAreNoMovement() {
        var motion = FlightMotion()
        XCTAssertFalse(motion.note(fix(minutes: 0), now: at(0)))
        XCTAssertFalse(motion.note(fix(20, minutes: 1), now: at(1)))
        XCTAssertFalse(motion.note(fix(90, minutes: 2, speed: -1, accuracy: 100), now: at(2)), "a Wi-Fi position inside its own error")
        XCTAssertFalse(motion.note(fix(900, minutes: 0), now: at(3)), "an old fix")
        XCTAssertFalse(motion.note(fix(900, minutes: 3, accuracy: -1), now: at(3)), "no position")
        XCTAssertNil(motion.lastMovement)
        XCTAssertTrue(motion.note(fix(40, minutes: 4), now: at(4)))
        XCTAssertTrue(motion.note(fix(42, minutes: 5, speed: 3), now: at(5)), "a taxi")
        XCTAssertEqual(motion.lastMovement, at(5))
    }

    // MARK: - The device

    private struct Kept {
        let app: AppState, location: LocationManager, companion: CompanionConnectivityManager, keeper: FlightRestKeeper
        let asked: Asked
    }
    private final class Asked { var scheduled: [(String, TimeInterval)] = []; var cancelled = 0 }

    private func openFlight(defaults: UserDefaults? = nil, now: Double = 0) -> Kept {
        let app = makeTestAppState()
        app.currentFlight = Flight(airplane: "wt9-dynamic", aircraftRegistration: "HB-TST")
        app.isFlightActive = true
        app.engineShutdownTime = at(now)
        let location = LocationManager(), asked = Asked()
        let companion = CompanionConnectivityManager(defaults: makeTestDefaults(), usesWiFiAware: false)
        let keeper = FlightRestKeeper(appState: app, location: location, companion: companion,
                                      reminders: .init(schedule: { asked.scheduled.append(($0, $1)) }, cancel: { asked.cancelled += 1 }),
                                      defaults: defaults ?? makeTestDefaults())
        keeper.flightChanged(now: at(now))
        addTeardownBlock { @MainActor in
            app.isFlightActive = false
            keeper.flightChanged()
        }
        return Kept(app: app, location: location, companion: companion, keeper: keeper, asked: asked)
    }

    func testAtRestTheScreenMayLockAndATouchWakesIt() {
        let kept = openFlight()
        func awake() -> Bool {
            ScreenAwakeRule.keepsAwake(isFlightActive: kept.app.isFlightActive, companionRole: .none, companionState: .disconnected,
                                       isResting: kept.app.isResting)
        }
        kept.keeper.check(now: at(4))
        XCTAssertTrue(awake())
        kept.companion.startListening()
        kept.keeper.check(now: at(5))
        XCTAssertFalse(awake())
        XCTAssertTrue(kept.app.isFlightActive, "the flight stays open")
        XCTAssertEqual(kept.app.engineShutdownTime, at(0))
        XCTAssertEqual(kept.companion.currentRole, .none, "the link is let go")
        kept.companion.startListening()
        XCTAssertEqual(kept.companion.currentRole, .none, "and nothing starts it again meanwhile")
        kept.keeper.noteUse(now: at(6))
        XCTAssertTrue(awake())
        XCTAssertFalse(kept.companion.isResting)
        kept.keeper.check(now: at(10))
        XCTAssertTrue(awake(), "five minutes from the touch")
        kept.keeper.check(now: at(11))
        XCTAssertFalse(awake())
    }

    func testAtRestTheGPSWatchesCoarselyAndTheAircraftMovingWakesIt() {
        let kept = openFlight(), location = kept.location
        location.isTracking = true
        location.receiveDeviceFix(fix(minutes: 1), now: at(1))
        XCTAssertEqual(location.hardwareDistanceFilter, kCLDistanceFilterNone)
        kept.keeper.check(now: at(5))
        XCTAssertTrue(location.isResting)
        XCTAssertEqual(location.hardwareDistanceFilter, LocationManager.restDistance)
        location.receiveDeviceFix(fix(80, minutes: 40, speed: -1, accuracy: 90), now: at(40))
        XCTAssertEqual(location.currentLocation?.timestamp, at(1), "a Wi-Fi position from the parking is nothing to record")
        XCTAssertNotNil(kept.app.rest)
        location.receiveDeviceFix(fix(400, minutes: 50, speed: 6), now: at(50))
        XCTAssertNil(kept.app.rest, "pushed out, or off again")
        XCTAssertFalse(location.isResting)
        XCTAssertEqual(location.hardwareDistanceFilter, kCLDistanceFilterNone)
        XCTAssertEqual(location.currentLocation?.timestamp, at(50), "the fix that woke it goes on to the track")
    }

    func testAReplayOrADryRunNeverRests() {
        let kept = openFlight()
        FlightClock.virtual = FlightClock.Virtual(wallAnchor: at(0), virtualAnchor: at(0), rate: 0)
        defer { FlightClock.virtual = nil }
        kept.keeper.check(now: at(60))
        XCTAssertNil(kept.app.rest)
    }

    // MARK: - The one reminder

    func testOneReminderPerFlight() {
        let defaults = makeTestDefaults(), kept = openFlight(defaults: defaults)
        kept.keeper.check(now: at(5))
        XCTAssertEqual(kept.asked.scheduled.map(\.0), ["HB-TST"])
        XCTAssertEqual(kept.asked.scheduled.first?.1, 30 * 60)
        let cancelled = kept.asked.cancelled
        kept.keeper.noteUse(now: at(20))
        XCTAssertGreaterThan(kept.asked.cancelled, cancelled)
        kept.keeper.check(now: at(25))
        XCTAssertEqual(kept.asked.scheduled.count, 2, "woken before it was due: it never showed")
        kept.keeper.noteUse(now: at(56))
        kept.keeper.check(now: at(62))
        XCTAssertNotNil(kept.app.rest)
        XCTAssertEqual(kept.asked.scheduled.count, 2, "it was given at 55 minutes: no second")
    }

    func testTheReminderOfAFlightIsNotAnothers() {
        let flight = UUID(), given = OpenFlightReminder(flightId: flight, at: at(35))
        XCTAssertNil(OpenFlightReminder.next(for: flight, after: given, now: at(40)))
        XCTAssertEqual(OpenFlightReminder.next(for: flight, after: given, now: at(20))?.at, at(50))
        XCTAssertEqual(OpenFlightReminder.next(for: UUID(), after: given, now: at(40))?.at, at(70))
    }

    func testAFlightAtRestIsACalmMoment() {
        XCTAssertTrue(NotificationPresentationRule.mayInterrupt(isFlightActive: true, phase: .landing, isResting: true))
        XCTAssertFalse(NotificationPresentationRule.mayInterrupt(isFlightActive: true, phase: .landing))
    }
}
