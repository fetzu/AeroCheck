import CoreLocation
import XCTest
@testable import AeroCheck

/// "Planned: LFQM. Not there?" on the red ATC card: when it is asked, what its search offers, what the answer records.
@MainActor
final class LandedWhereTests: XCTestCase {
    private func airport(_ id: Int, _ ident: String) -> Airport {
        Airport(id: id, ident: ident, type: .smallAirport, name: ident, latitude: 47, longitude: 7, elevation: nil, continent: nil,
                isoCountry: "CH", isoRegion: "", municipality: nil, scheduledService: false, gpsCode: nil, iataCode: nil, localCode: nil)
    }

    func testItIsAskedOnlyWhenNobodyKnowsWhereTheFlightLanded() {
        var thread = FlightThread(routeLabel: "LSZQ → LFQM")
        thread.arrivalIdent = "LFQM"
        var flight = Flight(airplane: "wt9-dynamic")
        XCTAssertEqual(LandedWhere.planned(for: thread, flight: flight), "LFQM")
        XCTAssertNil(LandedWhere.planned(for: thread, flight: nil), "a flight this device doesn't have")
        flight.arrivalAirportIdent = "LFQM"
        XCTAssertNil(LandedWhere.planned(for: thread, flight: flight), "it stopped at the destination")
        flight.arrivalAirportIdent = nil
        flight.landingTime = Date()
        XCTAssertNil(LandedWhere.planned(for: thread, flight: flight), "landed as measured")
        flight.landingTime = nil
        thread.landedElsewhere = LandedElsewhere(plannedIdent: "LFQM", landedIdent: "LFSM", landedName: "Montbéliard")
        XCTAssertNil(LandedWhere.planned(for: thread, flight: flight), "answered, or found at END FLIGHT")
        thread.landedElsewhere = nil
        thread.arrivalIdent = nil
        XCTAssertNil(LandedWhere.planned(for: thread, flight: flight), "no destination to doubt")
    }

    func testTheSearchStartsWhereTheDeviceIsElseWhereTheTrackStops() {
        let now = Date()
        func fix(_ age: TimeInterval, accuracy: Double = 10) -> CLLocation {
            CLLocation(coordinate: .init(latitude: 47.5, longitude: 6.8), altitude: 0, horizontalAccuracy: accuracy,
                       verticalAccuracy: 1, timestamp: now.addingTimeInterval(-age))
        }
        let track = [GPSPoint(from: CLLocation(latitude: 46, longitude: 7))]
        XCTAssertEqual(LandedWhere.position(now: fix(60), track: track, at: now)?.latitude, 47.5)
        XCTAssertEqual(LandedWhere.position(now: fix(3_600), track: track, at: now)?.latitude, 46, "an hour old")
        XCTAssertEqual(LandedWhere.position(now: fix(1, accuracy: -1), track: track, at: now)?.latitude, 46)
        XCTAssertNil(LandedWhere.position(now: nil, track: [], at: now))
    }

    func testTheDepartureAndTheDestinationAreOfferedOnce() {
        let home = airport(1, "LSZQ"), planned = airport(2, "LFQM"), near = airport(3, "LFSM")
        func offered(_ departure: Airport?, _ planned: Airport?, _ nearest: [Airport]) -> [String] {
            LandedWhere.onTheRoute(departure: departure, planned: planned, besides: nearest).map(\.ident)
        }
        XCTAssertEqual(offered(home, planned, [near]), ["LSZQ", "LFQM"])
        XCTAssertEqual(offered(home, planned, [near, home]), ["LFQM"], "back home: it is among the nearest")
        XCTAssertEqual(offered(home, home, []), ["LSZQ"])
        XCTAssertEqual(offered(nil, nil, []), [])
    }

    // MARK: - The answer

    private func closedOut() throws -> (AppState, FlightThreadManager, FlightPlanManager, thread: UUID, flight: UUID) {
        let store = makeTestDatastore(), app = makeTestAppState()
        let threads = makeTestThreadManager(datastore: store), plans = makeTestPlanManager(datastore: store)
        var plan = FlightPlan(name: "Out")
        plan.waypoints = [FlightPlanWaypoint(name: "LSZQ", coordinate: .init(latitude: 47.39, longitude: 7.03)),
                          FlightPlanWaypoint(name: "LSGN", coordinate: .init(latitude: 46.96, longitude: 6.86))]
        plans.add(plan)
        let thread = threads.createThread(from: plan)
        threads.regenerateTasks(threadId: thread.id, plan: plan)
        var flight = Flight(airplane: "wt9-dynamic", flightPlanId: plan.id)
        flight.stopTime = Date()
        flight.flightPlan = plan
        app.flights = [flight]
        threads.beginCloseOut(threadId: thread.id, flightId: flight.id)
        return (app, threads, plans, thread.id, flight.id)
    }

    private let montbeliard = TripPlanner.Aerodrome(ident: "LFSM", name: "Montbéliard", latitude: 47.487, longitude: 6.79,
                                                    elevationFeet: 1041, frequency: nil, isPPR: false)

    func testTheAnswerIsRecordedAsALandingElsewhere() throws {
        let (app, threads, plans, id, flightId) = try closedOut()
        XCTAssertEqual(FlightThreadManager.closeOut(for: try XCTUnwrap(threads.thread(withId: id)), registry: nil).country, "CH")
        FlightCreator.landed(at: montbeliard, threadId: id, plans: plans, threads: threads, appState: app)
        let thread = try XCTUnwrap(threads.thread(withId: id))
        XCTAssertEqual(thread.landedElsewhere, LandedElsewhere(plannedIdent: "LSGN", landedIdent: "LFSM", landedName: "Montbéliard"))
        XCTAssertEqual(FlightThreadManager.closeOut(for: thread, registry: nil).country, "FR", "France's rule and numbers")
        XCTAssertEqual(thread.landedIdents, ["LFSM"], "its fee")
        XCTAssertEqual(app.flights.first?.arrivalAirportIdent, "LFSM", "the logbook's line")
        XCTAssertEqual(app.flights.first?.flightPlan?.diversion?.ident, "LFSM")
        XCTAssertEqual(plans.flightPlans.first { $0.id == thread.flightPlanId }?.diversion?.ident, "LFSM",
                       "what \"Continue\" plans the next leg from")
        XCTAssertNil(LandedWhere.planned(for: thread, flight: app.flights.first { $0.id == flightId }), "and it isn't asked again")
    }

    func testThePlannedDestinationRecordsNothing() throws {
        let (app, threads, plans, id, _) = try closedOut()
        let planned = TripPlanner.Aerodrome(ident: "LSGN", name: "Neuchâtel", latitude: 46.96, longitude: 6.86, elevationFeet: 1427,
                                            frequency: nil, isPPR: false)
        FlightCreator.landed(at: planned, threadId: id, plans: plans, threads: threads, appState: app)
        XCTAssertNil(threads.thread(withId: id)?.landedElsewhere)
        XCTAssertNil(threads.thread(withId: id)?.landedIdents)
        XCTAssertNil(app.flights.first?.arrivalAirportIdent)
    }

    func testAMeasuredLandingIsNeverOverwritten() throws {
        let (app, threads, plans, id, _) = try closedOut()
        app.flights[0].landingTime = Date()
        app.flights[0].arrivalAirportIdent = "LSGN"
        FlightCreator.landed(at: montbeliard, threadId: id, plans: plans, threads: threads, appState: app)
        XCTAssertNil(threads.thread(withId: id)?.landedElsewhere)
        XCTAssertEqual(app.flights.first?.arrivalAirportIdent, "LSGN")
    }
}
