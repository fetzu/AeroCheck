import XCTest
import CoreLocation
@testable import AeroCheck

/// `RouteRadioPlanner`: who the printed nav log says to talk to on each leg.
///
/// The route runs east along 47°N in 0.3° steps (≈12.3 NM, 7.4 min at 100 kt per leg), from a field
/// at 1500 ft over three waypoints at 5000 ft to a field at 1500 ft. Row `i` is the leg ENDING at
/// waypoint `i`, so row 2 is the B→C leg.
final class RouteRadioPlannerTests: XCTestCase {

    override func setUp() {
        super.setUp()
        FlightPlan.windsAloftProvider = nil
        FlightPlan.magneticDeclinationProvider = nil
    }

    override func tearDown() {
        FlightPlan.windsAloftProvider = nil
        FlightPlan.magneticDeclinationProvider = nil
        super.tearDown()
    }

    // MARK: - Fixtures

    private let zurichInfo = RouteRadioPlanner.Station(frequency: "124.700", callSign: "ZURICH INFO")

    private func waypoints(frequencyOn index: Int? = nil, cruise: Double = 5000) -> [FlightPlanWaypoint] {
        let lons = [7.0, 7.3, 7.6, 7.9, 8.2]
        let alts: [Double] = [1500, cruise, cruise, cruise, 1500]
        let names = ["A", "B", "C", "D", "E"]
        var plan = FlightPlan(waypoints: lons.indices.map { i in
            FlightPlanWaypoint(name: names[i], coordinate: .init(latitude: 47.0, longitude: lons[i]),
                               altitude: alts[i], plannedGroundSpeed: 100)
        })
        if let index {
            plan.waypoints[index].frequency = "118.000"
            plan.waypoints[index].callSign = "MY TWR"
        }
        plan.calculateRouteData()
        return plan.waypoints
    }

    private func airspace(_ name: String, type: Int, icaoClass: Int?, lon: ClosedRange<Double>,
                          lat: ClosedRange<Double> = 46.9...47.1, country: String = "CH",
                          floor: AltitudeLimit = AltitudeLimit(value: 0, unit: 1, referenceDatum: 0),
                          ceiling: AltitudeLimit = AltitudeLimit(value: 130, unit: 6, referenceDatum: 2),
                          frequency: (String, String)? = nil) -> Airspace {
        let ring: [[Double]] = [
            [lon.lowerBound, lat.lowerBound], [lon.lowerBound, lat.upperBound],
            [lon.upperBound, lat.upperBound], [lon.upperBound, lat.lowerBound], [lon.lowerBound, lat.lowerBound],
        ]
        return Airspace(
            id: name, name: name, type: type, icaoClass: icaoClass, country: country,
            upperCeiling: ceiling, lowerCeiling: floor,
            geometry: AirspaceGeometry(type: "Polygon", coordinates: [ring]), activity: nil,
            frequencies: frequency.map { [AirspaceFrequency(value: $0.0, name: $0.1, primary: true, unit: nil)] })
    }

    private func msl(_ feet: Int) -> AltitudeLimit { AltitudeLimit(value: feet, unit: 1, referenceDatum: 1) }

    private func plan(_ airspaces: [Airspace], waypoints wps: [FlightPlanWaypoint]? = nil,
                      departure: RouteRadioPlanner.Aerodrome? = nil,
                      destination: RouteRadioPlanner.Aerodrome? = nil,
                      fis: RouteRadioPlanner.Station? = nil, tag: String = "NOTAM",
                      groundFt: Double? = nil) -> RouteRadioPlanner.Plan {
        let fisStation = fis ?? zurichInfo
        // Flat ground under the whole route (it is about 49 NM long), or none known.
        let terrain: [AltitudePlanner.TerrainSample] = groundFt.map {
            [.init(distanceNM: 0, elevationFt: $0), .init(distanceNM: 60, elevationFt: $0)]
        } ?? []
        return RouteRadioPlanner.plan(.init(
            waypoints: wps ?? waypoints(), airspaces: airspaces, departure: departure, destination: destination,
            fis: { _ in fisStation }, checkAreaTag: tag, terrain: terrain))
    }

    // MARK: - Stations

    func testLegTakesTheFrequencyOfTheAirspaceItEnters() {
        let ctr = airspace("CTR ALPHA", type: 4, icaoClass: 3, lon: 7.40...7.50, frequency: ("130.150", "ALPHA TOWER"))
        let rows = plan([ctr]).rows

        XCTAssertEqual(rows[1].station?.callSign, "ZURICH INFO")
        XCTAssertEqual(rows[2].station?.frequency, "130.150")
        XCTAssertEqual(rows[2].station?.callSign, "ALPHA TWR")
        XCTAssertTrue(rows[2].changed)
        // Where, and when it is left again: the boundary is 4.1 NM after B, the exit 8.2 NM.
        XCTAssertTrue(rows[2].remarks[0].hasPrefix("▸ CTR ALPHA (D) +4."), rows[2].remarks.description)
        XCTAssertTrue(rows[2].remarks.contains { $0.hasPrefix("leave CTR ALPHA +8.") }, rows[2].remarks.description)
        // Back on FIS for the next leg, which is then repeated as a ditto.
        XCTAssertEqual(rows[3].station?.callSign, "ZURICH INFO")
        XCTAssertTrue(rows[3].changed)
        XCTAssertEqual(rows[4].station?.callSign, "ZURICH INFO")
        XCTAssertFalse(rows[4].changed)
    }

    func testAirspaceActiveByNotamIsFlagged() {
        let ctr = airspace("CTR ALPHA (HX)", type: 4, icaoClass: 3, lon: 7.40...7.50, frequency: ("130.150", "ALPHA TOWER"))
        let result = plan([ctr])
        XCTAssertEqual(result.rows[2].station?.isHX, true)
        XCTAssertTrue(result.rows[2].remarks[0].contains("HX"))
        XCTAssertTrue(result.checkAreas.contains("CTR ALPHA (HX)"))
        XCTAssertTrue(result.stations.contains { $0.label == "ALPHA TWR" && $0.marker.contains("HX") })
    }

    func testTMAWithoutAFrequencyBorrowsItsCTRs() {
        // Every TMA BERN n in OpenAIP publishes no frequency; CTR BERN does.
        let tma = airspace("TMA BRAVO 1", type: 7, icaoClass: 3, lon: 7.70...7.80, floor: msl(3500))
        let ctr = airspace("CTR BRAVO", type: 4, icaoClass: 3, lon: 7.70...7.80, lat: 46.50...46.60,
                           frequency: ("121.025", "BRAVO TOWER"))
        let result = plan([tma, ctr])

        let station = result.rows[3].station
        XCTAssertEqual(station?.frequency, "121.025")
        XCTAssertEqual(station?.callSign, "BRAVO TWR")
        XCTAssertEqual(station?.inferredFrom, "CTR BRAVO")
        XCTAssertTrue(result.notes.contains { $0.contains("CTR BRAVO") }, result.notes.description)
        XCTAssertTrue(result.stations.contains { $0.label == "BRAVO TWR" && $0.marker.contains("†") })
    }

    func testAirspaceClearedVerticallyIsNoCallButIsNotedWhenClose() {
        let close = airspace("TMA CHARLIE", type: 7, icaoClass: 3, lon: 7.35...7.55, floor: msl(5500),
                             frequency: ("127.000", "CHARLIE APPROACH"))
        let far = airspace("TMA DELTA", type: 7, icaoClass: 3, lon: 7.35...7.55, lat: 46.95...47.05, floor: msl(7000),
                           frequency: ("128.000", "DELTA APPROACH"))
        let rows = plan([close, far]).rows
        XCTAssertEqual(rows[2].station?.callSign, "ZURICH INFO")
        XCTAssertTrue(rows[2].remarks.contains("below TMA CHARLIE (5500)"), rows[2].remarks.description)
        XCTAssertFalse(rows[2].remarks.contains { $0.contains("DELTA") })
    }

    func testClassEAirspaceSetsNoFrequency() {
        let tmaE = airspace("TMA ECHO", type: 7, icaoClass: 4, lon: 7.35...7.55, floor: msl(3000),
                            frequency: ("129.000", "ECHO RADAR"))
        XCTAssertEqual(RouteRadioPlanner.kind(of: tmaE), .ignore)
        XCTAssertEqual(plan([tmaE]).rows[2].station?.callSign, "ZURICH INFO")
    }

    /// OpenAIP's codes 31–36 as its schema has them (6.2): a FIS sector or a traffic area is no unit and
    /// no area to check (until 6.2 a lower traffic area was read as a French prohibited area to check); a
    /// military CTR is a unit; a TSA/TRA feeding route is checked like its TSA.
    func testOpenAIPsLaterTypesAreReadAsTheSchemaSays() {
        XCTAssertEqual(airspace("GENEVA", type: 33, icaoClass: 8, lon: 6.9...7.1).airspaceType, .fisSector)
        XCTAssertEqual(RouteRadioPlanner.kind(of: airspace("GENEVA", type: 33, icaoClass: 8, lon: 6.9...7.1)), .ignore)
        XCTAssertEqual(RouteRadioPlanner.kind(of: airspace("LTA FRANCE 1", type: 34, icaoClass: 4, lon: 6.9...7.1)), .ignore)
        XCTAssertEqual(RouteRadioPlanner.kind(of: airspace("UTA", type: 35, icaoClass: 2, lon: 6.9...7.1)), .ignore)
        XCTAssertEqual(RouteRadioPlanner.kind(of: airspace("MCTR PAYERNE", type: 36, icaoClass: 3, lon: 6.9...7.1)), .unit)
        XCTAssertEqual(RouteRadioPlanner.kind(of: airspace("TFR 1", type: 31, icaoClass: nil, lon: 6.9...7.1)), .check)
        XCTAssertTrue(airspace("GENEVA", type: 33, icaoClass: 8, lon: 6.9...7.1).isInformationArea)
        XCTAssertFalse(airspace("CTA GENEVA", type: 26, icaoClass: 2, lon: 6.9...7.1).isInformationArea)
    }

    /// The nav log's FIS, as RADIO's: the data's sector over the point, else in Switzerland the published
    /// split, else none.
    func testTheNavLogsFISIsRADIOs() {
        let bale = airspace("SIV BALE 1.2", type: 33, icaoClass: 8, lon: 6.9...7.2, lat: 47.3...47.6,
                            frequency: ("130.900", "BALE INFORMATION"))
        let ajoie = CLLocationCoordinate2D(latitude: 47.42, longitude: 7.05)
        XCTAssertEqual(RouteRadioPlanner.fis(at: ajoie, sectors: [bale], countriesBelow: ["CH"]),
                       .init(frequency: "130.900", callSign: "BALE INFO"))
        XCTAssertEqual(RouteRadioPlanner.fis(at: ajoie, sectors: [], countriesBelow: ["CH"]),
                       .init(frequency: "124.700", callSign: "ZÜRICH INFO"))
        XCTAssertEqual(RouteRadioPlanner.fis(at: .init(latitude: 46.755, longitude: 7.076), sectors: [], countriesBelow: ["CH"]),
                       .init(frequency: "126.350", callSign: "GENEVA INFO"))
        XCTAssertNil(RouteRadioPlanner.fis(at: .init(latitude: 47.6, longitude: 6.8), sectors: [], countriesBelow: []))
    }

    /// Where Zürich's sector and SIV BALE 1.2 overlap over the Swiss Jura, the country below's, in
    /// either order: the downloads load in no fixed order.
    func testTheNavLogsFISPrefersTheCountryBelow() {
        let bale = airspace("SIV BALE 1.2", type: 33, icaoClass: 8, lon: 6.9...7.2, lat: 47.3...47.6, country: "FR",
                            frequency: ("130.900", "BALE INFORMATION"))
        let zurich = airspace("ZÜRICH", type: 33, icaoClass: 8, lon: 6.9...7.2, lat: 47.3...47.6,
                              frequency: ("124.700", "ZÜRICH INFORMATION"))
        let ajoie = CLLocationCoordinate2D(latitude: 47.42, longitude: 7.05)
        for sectors in [[bale, zurich], [zurich, bale]] {
            XCTAssertEqual(RouteRadioPlanner.fis(at: ajoie, sectors: sectors, countriesBelow: ["CH"])?.callSign, "ZÜRICH INFO")
            XCTAssertEqual(RouteRadioPlanner.fis(at: ajoie, sectors: sectors, countriesBelow: ["FR"])?.callSign, "BALE INFO")
        }
    }

    // MARK: - The FIS on the way

    private let genevaInfo = RouteRadioPlanner.Station(frequency: "126.350", callSign: "GENEVA INFO")

    /// Geneva's west of 7.45° E, Zürich's east of it (the test route runs east along 47° N).
    private func splitFIS(at coordinate: CLLocationCoordinate2D) -> RouteRadioPlanner.Station {
        coordinate.longitude < 7.45 ? genevaInfo : zurichInfo
    }

    private func planWithSplitFIS(_ airspaces: [Airspace], waypoints wps: [FlightPlanWaypoint],
                                  departure: RouteRadioPlanner.Aerodrome? = nil,
                                  destination: RouteRadioPlanner.Aerodrome? = nil) -> RouteRadioPlanner.Plan {
        RouteRadioPlanner.plan(.init(waypoints: wps, airspaces: airspaces, departure: departure,
                                     destination: destination, fis: { self.splitFIS(at: $0) }))
    }

    /// LSGC → LSZH, one leg: the Radio box named no FIS at all (device check, 6 Oct). It lists every
    /// FIS the route crosses, in order, between the departure's station and the destination's.
    func testADirectRouteListsEveryFISOnTheWay() {
        var direct = FlightPlan(waypoints: [
            FlightPlanWaypoint(name: "LSGC", coordinate: .init(latitude: 47.0, longitude: 7.0), altitude: 1500, plannedGroundSpeed: 100),
            FlightPlanWaypoint(name: "LSZH", coordinate: .init(latitude: 47.0, longitude: 8.2), altitude: 1500, plannedGroundSpeed: 100),
        ])
        direct.calculateRouteData()
        let departure = RouteRadioPlanner.Aerodrome(ident: "LSGC", contact: .init(frequency: "120.350", callSign: "LSGC AFIS"),
                                                     atis: nil, ground: nil)
        let destination = RouteRadioPlanner.Aerodrome(ident: "LSZH", contact: .init(frequency: "118.100", callSign: "LSZH TWR"),
                                                       atis: "128.525", ground: "121.900")
        let result = planWithSplitFIS([], waypoints: direct.waypoints, departure: departure, destination: destination)
        XCTAssertEqual(result.stations.map(\.label),
                       ["LSGC AFIS", "GENEVA INFO", "ZURICH INFO", "LSZH TWR", "LSZH ATIS", "LSZH GND", "EMERGENCY"])
        XCTAssertTrue(result.rows[1].remarks.contains { $0.hasPrefix("▸ FIS +") && $0.hasSuffix("ZURICH INFO 124.700") },
                      result.rows[1].remarks.description)
    }

    /// A leg flown outside controlled airspace calls the FIS it starts in (until 6.2 its midpoint's), and
    /// says where the next takes over.
    func testALegCrossingTheFISLineStartsWithItsFISAndNotesTheChange() {
        let rows = planWithSplitFIS([], waypoints: waypoints()).rows
        XCTAssertEqual(rows[1].station?.callSign, "GENEVA INFO")
        XCTAssertEqual(rows[2].station?.callSign, "GENEVA INFO", "B (7.3° E) to C (7.6° E) starts on Geneva's side")
        XCTAssertTrue(rows[2].remarks.contains { $0.hasPrefix("▸ FIS +") && $0.hasSuffix("ZURICH INFO 124.700") },
                      rows[2].remarks.description)
        XCTAssertEqual(rows[3].station?.callSign, "ZURICH INFO")
        XCTAssertTrue(rows[3].remarks.allSatisfy { !$0.hasPrefix("▸ FIS") }, rows[3].remarks.description)
    }

    /// Leaving a zone for open air names the FIS to call; a FIS line crossed inside the zone is not a remark.
    func testLeavingAZoneNamesTheFISToCallNext() {
        let ctr = airspace("CTR ALPHA", type: 4, icaoClass: 3, lon: 7.40...7.50, frequency: ("130.150", "ALPHA TOWER"))
        let rows = planWithSplitFIS([ctr], waypoints: waypoints()).rows
        XCTAssertTrue(rows[2].remarks.contains { $0.hasPrefix("leave CTR ALPHA +8.") && $0.hasSuffix("· ZURICH INFO 124.700") },
                      rows[2].remarks.description)
        XCTAssertTrue(rows[2].remarks.allSatisfy { !$0.hasPrefix("▸ FIS") }, rows[2].remarks.description)
    }

    func testBoundaryJustPastAWaypointIsCalledOnTheLegBefore() {
        // FIZ starting 0.2 NM after D: there is no time to call once past D, so the call goes on the
        // leg TO D — as with Samedan's FIZ, 0.1 NM after W.
        let fiz = airspace("FIZ FOXTROT", type: 6, icaoClass: 6, lon: 7.905...8.30, floor: msl(0), ceiling: msl(10000),
                           frequency: ("135.325", "FOXTROT INFORMATION"))
        let rows = plan([fiz]).rows

        XCTAssertEqual(rows[3].station?.callSign, "FOXTROT INFO")
        XCTAssertTrue(rows[3].changed)
        XCTAssertEqual(rows[3].remarks.first, "▸ FIZ FOXTROT (RMZ) at D")
        XCTAssertEqual(rows[4].station?.callSign, "FOXTROT INFO")
        XCTAssertFalse(rows[4].changed)
    }

    // MARK: - Limits in ft AGL and flight levels

    /// Like RMZ GRENCHEN, GND to 2000 ft AGL. Read as feet MSL, the ceiling put a route at 5000 ft
    /// 3000 ft above the zone and the nav log said nothing; over ground higher than 3000 ft the
    /// route is inside it. Without the terrain the planner cannot tell, so it must say so.
    func testZoneWithAnAGLCeilingIsNotDroppedOverUnknownTerrain() {
        let rmz = airspace("RMZ GOLF", type: 6, icaoClass: 6, lon: 7.35...7.55,
                           ceiling: AltitudeLimit(value: 2000, unit: 1, referenceDatum: 0),
                           frequency: ("120.105", "GOLF INFORMATION"))
        let rows = plan([rmz]).rows
        XCTAssertTrue(rows[2].remarks.contains { $0.hasPrefix("▸? RMZ GOLF +") }, rows[2].remarks.description)
    }

    /// FL75 is 7500 ft only at 1013 hPa; at 985 hPa it is about 6740 ft on the altimeter, and a
    /// route at 7000 ft is inside the TMA. The nav log printed "below TMA HOTEL (7500)".
    func testFlightLevelFloorIsNotReadAsFeet() {
        let tma = airspace("TMA HOTEL", type: 7, icaoClass: 2, lon: 7.35...7.55,
                           floor: AltitudeLimit(value: 75, unit: 6, referenceDatum: 2),
                           ceiling: AltitudeLimit(value: 195, unit: 6, referenceDatum: 2),
                           frequency: ("131.325", "HOTEL APPROACH"))
        let rows = plan([tma], waypoints: waypoints(cruise: 7000)).rows
        XCTAssertTrue(rows[2].remarks.contains { $0.hasPrefix("▸? TMA HOTEL (C) +") }, rows[2].remarks.description)
        XCTAssertFalse(rows[2].remarks.contains("below TMA HOTEL (7500)"), rows[2].remarks.description)
    }

    private func golfRMZ() -> Airspace {
        airspace("RMZ GOLF", type: 6, icaoClass: 6, lon: 7.35...7.55,
                 ceiling: AltitudeLimit(value: 2000, unit: 1, referenceDatum: 0),
                 frequency: ("120.105", "GOLF INFORMATION"))
    }

    /// A possible entry is printed with the unit's station but does not take the row's: that stays
    /// what the planner is sure of. The Radio box says what "▸?" means.
    func testPossibleEntryKeepsTheStationAndExplainsItself() {
        let result = plan([golfRMZ()])
        XCTAssertEqual(result.rows[2].station?.callSign, "ZURICH INFO")
        XCTAssertTrue(result.rows[2].remarks.contains { $0.hasPrefix("▸? RMZ GOLF +2.") && $0.hasSuffix(" NM · GOLF INFO 120.105") },
                      result.rows[2].remarks.description)
        XCTAssertTrue(result.rows[2].remarks.contains("GND–2000 ft AGL"), result.rows[2].remarks.description)
        XCTAssertTrue(result.notes.contains(L10n.Export.verticalLimitUncertain), result.notes.description)
    }

    /// Over 3500 ft of ground the ceiling is at 5500 ft and the route at 5000 ft is inside: a call.
    func testAGLCeilingOverKnownTerrainSetsTheStation() {
        let result = plan([golfRMZ()], groundFt: 3500)
        XCTAssertEqual(result.rows[2].station?.callSign, "GOLF INFO")
        XCTAssertFalse(result.rows.flatMap(\.remarks).contains { $0.hasPrefix("▸?") })
        XCTAssertFalse(result.notes.contains(L10n.Export.verticalLimitUncertain))
    }

    /// Over 1000 ft of ground the ceiling is at 3000 ft: the route at 5000 ft is above it, surely.
    func testAGLCeilingBelowTheRouteOverKnownTerrainIsNoCall() {
        let result = plan([golfRMZ()], groundFt: 1000)
        XCTAssertEqual(result.rows[2].station?.callSign, "ZURICH INFO")
        XCTAssertFalse(result.rows.flatMap(\.remarks).contains { $0.contains("GOLF") })
    }

    /// Well inside a flight-level band there is no doubt: the unit's station, as before. (Outside Switzerland: a
    /// Swiss class C TMA is crossed on the FIS, `testASwissClassCTMAIsCrossedOnTheFIS`.)
    func testFlightLevelBandSurelyEnteredSetsTheStation() {
        let tma = airspace("TMA HOTEL", type: 7, icaoClass: 2, lon: 7.35...7.55, country: "DE",
                           floor: AltitudeLimit(value: 75, unit: 6, referenceDatum: 2),
                           ceiling: AltitudeLimit(value: 195, unit: 6, referenceDatum: 2),
                           frequency: ("131.325", "HOTEL APPROACH"))
        let rows = plan([tma], waypoints: waypoints(cruise: 9500)).rows
        XCTAssertEqual(rows[2].station?.callSign, "HOTEL APP")
    }

    /// Under a floor in ft AGL the "below" remark prints the limit as written, not a bare number
    /// that reads as feet MSL.
    func testBelowAnAGLFloorPrintsTheLimitAsWritten() {
        let tma = airspace("TMA INDIA", type: 7, icaoClass: 3, lon: 7.35...7.55,
                           floor: AltitudeLimit(value: 2000, unit: 1, referenceDatum: 0),
                           ceiling: AltitudeLimit(value: 100, unit: 6, referenceDatum: 2),
                           frequency: ("128.500", "INDIA APPROACH"))
        let rows = plan([tma], waypoints: waypoints(cruise: 1700)).rows
        XCTAssertTrue(rows[2].remarks.contains("below TMA INDIA (2000 ft AGL)"), rows[2].remarks.description)
    }

    /// An area to check that the route may enter is listed, marked "?".
    func testAreaToCheckPossiblyEnteredIsListedWithAQuestionMark() {
        let glider = airspace("LSR20 GRUYERES", type: 21, icaoClass: 8, lon: 7.35...7.45,
                              floor: AltitudeLimit(value: 2000, unit: 1, referenceDatum: 0),
                              ceiling: AltitudeLimit(value: 90, unit: 6, referenceDatum: 2))
        let result = plan([glider], tag: "DABS")
        XCTAssertTrue(result.rows[2].remarks.contains { $0.hasPrefix("? LS-R20 Gruyeres +2.") && $0.hasSuffix("· DABS") },
                      result.rows[2].remarks.description)
        XCTAssertEqual(result.checkAreas, ["LS-R20 Gruyeres"])
        // Over 4000 ft of ground its floor is at 6000 ft, above the route at 5000 ft: not on the leg.
        XCTAssertFalse(plan([glider], tag: "DABS", groundFt: 4000).rows[2].remarks.contains { $0.contains("Gruyeres") })
    }

    // MARK: - Aerodromes

    func testDepartureAndDestinationUseTheAerodromeContact() {
        let dep = RouteRadioPlanner.Aerodrome(ident: "LSZQ", contact: .init(frequency: "122.050", callSign: "LSZQ AFIS"),
                                              atis: nil, ground: nil)
        let dest = RouteRadioPlanner.Aerodrome(ident: "LSZS", contact: .init(frequency: "135.325", callSign: "LSZS TWR"),
                                               atis: "136.600", ground: "121.600")
        let result = plan([], departure: dep, destination: dest)

        XCTAssertEqual(result.rows[0].station?.callSign, "LSZQ AFIS")
        XCTAssertEqual(result.rows[4].station?.callSign, "LSZS TWR")
        XCTAssertTrue(result.rows[4].remarks.contains("GND 121.600"))
        // ATIS on the last row reached at least 10 minutes before arrival (legs are 7.4 min each).
        XCTAssertTrue(result.rows[2].remarks.contains("ATIS LSZS 136.600"), result.rows.map(\.remarks).description)
        XCTAssertEqual(result.stations.map(\.label),
                       ["LSZQ AFIS", "ZURICH INFO", "LSZS TWR", "LSZS ATIS", "LSZS GND", "EMERGENCY"])
    }

    func testFrequencyTypedOnAWaypointWins() {
        let rows = plan([], waypoints: waypoints(frequencyOn: 2)).rows
        XCTAssertEqual(rows[2].station?.frequency, "118.000")
        XCTAssertEqual(rows[2].station?.callSign, "MY TWR")
        XCTAssertTrue(rows[2].isManual)
        XCTAssertTrue(rows[3].changed, "FIS again after the typed station")
    }

    /// A plan saved while the builder put a snapped VOR's own frequency on the waypoint (fixed in
    /// 6.0.1): 112.050 is no station to call, so the row gets its airspace station back. An NDB's kHz
    /// likewise; text that isn't a number stays as typed.
    func testANavaidFrequencyOnAWaypointIsNoStationToCall() {
        var wps = waypoints()
        wps[2].frequency = "112.050"
        wps[2].callSign = "CVA"
        wps[3].frequency = "375"
        let rows = plan([], waypoints: wps).rows
        XCTAssertEqual(rows[2].station?.callSign, "ZURICH INFO")
        XCTAssertFalse(rows[2].isManual)
        XCTAssertEqual(rows[3].station?.callSign, "ZURICH INFO")
        XCTAssertNil(RouteRadioPlanner.manualOnly(wps).rows[2].station)

        XCTAssertTrue(RouteRadioPlanner.isCallableFrequency("118.000"))
        XCTAssertTrue(RouteRadioPlanner.isCallableFrequency("136.990"))
        XCTAssertTrue(RouteRadioPlanner.isCallableFrequency(" 121.500 "))
        XCTAssertTrue(RouteRadioPlanner.isCallableFrequency("121,5"), "not a number: the pilot's text")
        XCTAssertFalse(RouteRadioPlanner.isCallableFrequency("117.950"))
        XCTAssertFalse(RouteRadioPlanner.isCallableFrequency("108.000"))
    }

    func testManualOnlyKeepsJustWhatWasTyped() {
        let result = RouteRadioPlanner.manualOnly(waypoints(frequencyOn: 1))
        XCTAssertEqual(result.rows.compactMap(\.station?.callSign), ["MY TWR"])
        XCTAssertEqual(result.stations.last, RouteRadioPlanner.emergency)
    }

    // MARK: - Areas to check

    func testRestrictedAreaIsListedForDABS() {
        let glider = airspace("LSR29 TAVANNES", type: 21, icaoClass: 8, lon: 7.35...7.45,
                              floor: msl(4000), ceiling: msl(6000))
        let result = plan([glider], tag: "DABS")
        XCTAssertTrue(result.rows[2].remarks.contains { $0.hasPrefix("LS-R29 Tavannes +2.") && $0.hasSuffix("· DABS") },
                      result.rows[2].remarks.description)
        XCTAssertEqual(result.checkAreas, ["LS-R29 Tavannes"])
        XCTAssertEqual(result.rows[2].station?.callSign, "ZURICH INFO", "an area to check never sets the frequency")
    }

    // MARK: - Names

    func testNameHelpers() {
        XCTAssertEqual(RouteRadioPlanner.baseName("TMA BERN 1"), "BERN")
        XCTAssertEqual(RouteRadioPlanner.baseName("CTR BERN (HX)"), "BERN")
        XCTAssertEqual(RouteRadioPlanner.baseName("TMA BALE ZURICH AZ4 T3"), "BALE ZURICH")
        XCTAssertEqual(RouteRadioPlanner.callSign("SAMEDAN INFORMATION"), "SAMEDAN INFO")
        XCTAssertEqual(RouteRadioPlanner.callSign("Zuerich Tower"), "ZUERICH TWR")
        XCTAssertEqual(RouteRadioPlanner.foldNames(["TMA BERN 2", "TMA BERN 4"]), "TMA BERN 2 / 4")
        XCTAssertEqual(RouteRadioPlanner.Station.normalized("121.03"), "121.030")
        let r = airspace("LSD10 BREIL/BRIGELS", type: 2, icaoClass: 8, lon: 7.0...7.1)
        XCTAssertEqual(RouteRadioPlanner.checkAreaName(r), "LS-D10 Breil/Brigels")
    }

    /// A no-break space or a tab as the only separator passed the pattern and trapped the split that followed, on
    /// ROUTE › RADIO in flight. (review ST11-19)
    func testACheckAreaNameWithAnyWhitespaceReadsWithoutATrap() {
        for separator in ["\u{00A0}", "\t", "  "] {
            let r = airspace("LSR29" + separator + "TAVANNES", type: 1, icaoClass: 8, lon: 7.0...7.1)
            XCTAssertEqual(RouteRadioPlanner.checkAreaName(r), "LS-R29 Tavannes", "separator \(separator.debugDescription)")
        }
    }

    /// "nan" reads as a Double; the 8.33 kHz test turned it into an Int and trapped. (review SEC11-03)
    func testAFrequencyThatIsNotANumberIsNotAnEightThirtyThreeName() {
        for text in ["nan", "inf", "-inf", "1e300"] {
            XCTAssertFalse(RouteRadioPlanner.Station.isEightThirtyThreeName(text), text)
        }
    }

    /// A limit built in code past the bound writes as 0 rather than trapping (a decoded one never gets here).
    /// (review SEC11-03)
    func testALimitPastTheBoundWritesWithoutATrap() {
        let huge = AltitudeLimit(value: Int.max, unit: 0, referenceDatum: 1)
        XCTAssertEqual(RouteRadioPlanner.compactLimit(huge), "0 ft")
        XCTAssertEqual(RouteRadioPlanner.floorLabel(huge), "0")
    }
}
