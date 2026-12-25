import CoreLocation
import XCTest
@testable import AeroCheck

/// What a guest who looks sees: a passenger's words, arrival and figures, the names around the aircraft, and the flight
/// once it is over. (6.12.0, the author's answers of 25 Dec 2026)
@MainActor
final class PassengerScreenTests: XCTestCase {

    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    private func data(phase: ChecklistPhase = .cruise, lineUp: TimeInterval? = 0, landing: TimeInterval? = nil,
                      latitude: Double? = 47.20, longitude: Double = 7.05, speed: Double = 54, feet: Double = 6_400,
                      active: Bool = true, access: CompanionLinkStatus.Access = .look, keep: Bool = false) -> CompanionFlightData {
        CompanionFlightData(
            isFlightActive: active, currentPhase: "", currentPhaseRawValue: phase.rawValue, isCircuitMode: false,
            engineStartTime: t0, lineUpTime: lineUp.map(t0.addingTimeInterval), landingTime: landing.map(t0.addingTimeInterval),
            alwaysUseUTC: true, latitude: latitude, longitude: latitude == nil ? nil : longitude, speedMPS: speed,
            altitudeFeet: feet, courseDegrees: 180, gpsSignalStatus: "good", ownGPSAvailable: true, gpsSource: "own",
            cockpitThemeMode: "day", currentWaypointIndex: 1, chronometerStartTime: nil, chronometerElapsed: 0,
            aircraftRegistration: "HB-TST", aircraftType: "Test", timestamp: t0,
            proto: CompanionProtocol.current, link: CompanionLinkStatus(access: access, keep: keep))
    }

    private func snapshot(diversion: Diversion? = nil) -> CompanionFlightPlanSnapshot {
        let waypoints = [("LSZQ", 47.39, 7.03), ("CHASSERAL", 47.12, 7.01), ("LSZB", 46.91, 7.50)].map {
            FlightPlanWaypoint(name: $0.0, coordinate: CLLocationCoordinate2D(latitude: $0.1, longitude: $0.2),
                               plannedGroundSpeed: 105)
        }
        var plan = FlightPlan(name: "Test", waypoints: waypoints)
        plan.currentWaypointIndex = 1
        plan.calculateRouteData(readingForecasts: false)
        plan.diversion = diversion
        return CompanionConnectivityManager.flightPlanSnapshot(of: plan)
    }

    // MARK: - The words

    func testTheWordsFollowTheFlightAndAskForQuietWhenThePilotNeedsIt() {
        func moment(_ phase: ChecklistPhase, lineUp: TimeInterval? = 0, landing: TimeInterval? = nil, speed: Double = 54,
                    at now: TimeInterval = 600) -> PassengerMoment {
            PassengerMoment(phaseRawValue: phase.rawValue, lineUp: lineUp.map(t0.addingTimeInterval),
                            landing: landing.map(t0.addingTimeInterval), speedMPS: speed, now: t0.addingTimeInterval(now))
        }
        XCTAssertEqual(moment(.preflight, lineUp: nil), .gettingReady)
        XCTAssertEqual(moment(.taxi, lineUp: nil), .taxiing)
        XCTAssertEqual(moment(.lineUp, lineUp: 120, at: 0), .takingOff, "the line-up's time is ahead: two minutes for the take-off")
        XCTAssertEqual(moment(.climb, at: 60), .takingOff)
        XCTAssertEqual(moment(.climb), .climbing)
        XCTAssertEqual(moment(.cruise), .cruising)
        XCTAssertEqual(moment(.descent), .descending)
        XCTAssertEqual(moment(.approach), .landingSoon)
        XCTAssertEqual(moment(.taxi), .flying, "in the air, the checklist left behind")
        XCTAssertEqual(PassengerMoment.allTested.filter(\.asksForQuiet), [.takingOff, .landingSoon])
    }

    func testALandingBeforeDoesntSayLandedOnTheNextCircuit() {
        func moment(_ phase: ChecklistPhase, speed: Double) -> PassengerMoment {
            PassengerMoment(phaseRawValue: phase.rawValue, lineUp: t0, landing: t0.addingTimeInterval(300), speedMPS: speed,
                            now: t0.addingTimeInterval(900))
        }
        XCTAssertEqual(moment(.landing, speed: 5), .landed)
        XCTAssertEqual(moment(.approach, speed: 5), .landed, "the phase left behind")
        XCTAssertEqual(moment(.afterLanding, speed: 30), .landed)
        XCTAssertEqual(moment(.beforeDeparture, speed: 5), .taxiing, "off again")
        XCTAssertEqual(moment(.lineUp, speed: 5), .takingOff)
        XCTAssertEqual(moment(.climb, speed: 45), .climbing)
        XCTAssertEqual(moment(.approach, speed: 40), .landingSoon)
        XCTAssertEqual(moment(.landing, speed: 35), .landingSoon)
    }

    // MARK: - The arrival

    func testTheArrivalIsTheDestinationLines() throws {
        let nav = CompanionNav(flightData: data(), snapshot: snapshot())
        let line = try XCTUnwrap(nav.destination(now: t0))
        let arrival = try XCTUnwrap(PassengerArrival(nav: nav, flownNM: nil, now: t0))
        XCTAssertEqual(arrival.ident, "LSZB")
        XCTAssertEqual(arrival.time, line.eta)
        XCTAssertEqual(arrival.minutes, Int((try XCTUnwrap(line.ete) / 60).rounded(.up)))
        let progress = try XCTUnwrap(arrival.progress)
        XCTAssertGreaterThan(progress, 0.15)
        XCTAssertLessThan(progress, 0.45)
    }

    func testADiversionLeadsToTheFieldAndNoRouteToNowhere() throws {
        let field = Diversion(ident: "LSZG", name: "Grenchen", latitude: 47.18, longitude: 7.42, elevationFeet: 1411, frequency: nil,
                              leftRouteAt: 1)
        let nav = CompanionNav(flightData: data(), snapshot: snapshot(diversion: field))
        let arrival = try XCTUnwrap(PassengerArrival(nav: nav, flownNM: 15, now: t0))
        XCTAssertEqual(arrival.ident, "LSZG")
        XCTAssertTrue(arrival.isDiversion)
        XCTAssertEqual(try XCTUnwrap(arrival.progress), 0.5, accuracy: 0.03, "15 NM flown, about 15 to go")
        XCTAssertNil(PassengerArrival(nav: CompanionNav(flightData: data(), snapshot: nil), flownNM: 15, now: t0))
    }

    // MARK: - The figures

    func testMetresFirstAndThePilotsFiguresBeside() {
        let height = PassengerFigure.height(feet: 6_437, pilotFirst: false)
        XCTAssertEqual([height.first.filter(\.isNumber), height.firstUnit, height.second.filter(\.isNumber), height.secondUnit],
                       ["1960", "m", "6400", "ft"])
        let speed = PassengerFigure.speed(metresPerSecond: 54, pilotFirst: true)
        XCTAssertEqual([speed.first, speed.firstUnit, speed.second, speed.secondUnit], ["105", "kt", "195", "km/h"])
        XCTAssertEqual(PassengerFigure.height(feet: nil, pilotFirst: false).first, "---")
    }

    // MARK: - The names

    func testTheNamesAreTheNearestAheadAndBesideNeverBehind() {
        func peak(_ name: String, _ latitude: Double, _ longitude: Double) -> MapName {
            MapName(name: name, kind: .peak, latitude: latitude, longitude: longitude)
        }
        // At 47.14 N 7.01 E, flying south: east is on the left.
        let names = [peak("Behind", 47.20, 7.01), peak("Left", 47.14, 7.07), peak("Ahead", 47.05, 7.01), peak("Right", 47.14, 6.80),
                     peak("Far", 46.80, 7.01)]
        func around(_ course: Double?, limit: Int = 9) -> [String] {
            NearbyName.around(latitude: 47.14, longitude: 7.01, course: course, names: names, limit: limit)
                .map { "\($0.name) \($0.side.map { "\($0)" } ?? "?")" }
        }
        XCTAssertEqual(around(180), ["Left left", "Ahead ahead", "Right right"])
        XCTAssertEqual(around(180, limit: 2), ["Left left", "Ahead ahead"])
        XCTAssertEqual(around(0), ["Left right", "Behind ahead", "Right left"], "turned round, the sides change")
        XCTAssertEqual(around(nil).count, 4, "no track, no side, and nothing is behind")
        XCTAssertEqual(NearbyName.around(latitude: 47.2, longitude: 7.01, course: 180, names: names).first?.side, .below)
    }

    /// A lake has one label, wherever it is on it: over Lake Geneva it can be 30 km away. The shore says where the lake is, or
    /// nothing does.
    func testALakeIsWhereItsShoreIs() {
        let square: [SIMD2<Double>] = [SIMD2(7.0, 47.0), SIMD2(7.2, 47.0), SIMD2(7.2, 47.1), SIMD2(7.0, 47.1)]
        func lake(cut: Bool) -> MapName {
            MapName(name: "Lake", kind: .lake, latitude: 47.05, longitude: 7.19, shore: MapShore(rings: [square], isCut: cut))
        }
        func found(_ latitude: Double, cut: Bool) -> NearbyName? {
            NearbyName.around(latitude: latitude, longitude: 7.0, course: 180, names: [lake(cut: cut)]).first
        }
        XCTAssertEqual(NearbyName.around(latitude: 47.05, longitude: 7.01, course: 180, names: [lake(cut: true)]).first?.side, .below,
                       "over the water, 14 km from the label")
        XCTAssertEqual(found(47.15, cut: false).map { Int($0.kilometres.rounded()) }, 6, "to the shore")
        XCTAssertNil(found(47.15, cut: true), "its nearest shore may be in the next tile")
    }

    // MARK: - The map's tiles

    /// A tile of one layer: points and polygons in tile units, their text properties.
    private func tile(_ layer: String, _ features: [(type: Int, points: [(Int, Int)], tags: [String: String])]) -> Data {
        func zigzag(_ v: Int) -> UInt64 { UInt64(bitPattern: Int64((v << 1) ^ (v >> 63))) }
        var keys: [String] = [], values: [String] = [], body = Data()
        Proto.writeBytes(field: 1, Data(layer.utf8), to: &body)
        for feature in features {
            var out = Data(), tags = Data(), geometry = Data()
            for (key, value) in feature.tags.sorted(by: { $0.key < $1.key }) {
                if !keys.contains(key) { keys.append(key) }
                if !values.contains(value) { values.append(value) }
                Proto.writeVarint(UInt64(keys.firstIndex(of: key)!), to: &tags)
                Proto.writeVarint(UInt64(values.firstIndex(of: value)!), to: &tags)
            }
            var last = (0, 0)
            for (index, point) in feature.points.enumerated() {
                if index == 0 { Proto.writeVarint(1 | 1 << 3, to: &geometry) }
                if index == 1 { Proto.writeVarint(2 | UInt64(feature.points.count - 1) << 3, to: &geometry) }
                Proto.writeVarint(zigzag(point.0 - last.0), to: &geometry)
                Proto.writeVarint(zigzag(point.1 - last.1), to: &geometry)
                last = point
            }
            if feature.type == 3 { Proto.writeVarint(7 | 1 << 3, to: &geometry) }
            Proto.writeBytes(field: 2, tags, to: &out)
            Proto.writeKey(field: 3, wire: 0, to: &out)
            Proto.writeVarint(UInt64(feature.type), to: &out)
            Proto.writeBytes(field: 4, geometry, to: &out)
            Proto.writeBytes(field: 2, out, to: &body)
        }
        for key in keys { Proto.writeBytes(field: 3, Data(key.utf8), to: &body) }
        for value in values {
            var v = Data()
            if let number = Double(value) {
                Proto.writeKey(field: 3, wire: 1, to: &v)
                withUnsafeBytes(of: number.bitPattern.littleEndian) { v.append(contentsOf: $0) }
            } else {
                Proto.writeBytes(field: 1, Data(value.utf8), to: &v)
            }
            Proto.writeBytes(field: 4, v, to: &body)
        }
        Proto.writeKey(field: 5, wire: 0, to: &body)
        Proto.writeVarint(4096, to: &body)
        var out = Data()
        Proto.writeBytes(field: 3, body, to: &out)
        return out
    }

    func testTheNamesOfATileAreReadWhereTheyStand() throws {
        let at = MapSurroundings.position(47.1328, 7.0594, zoom: 10)
        let here = (Int((at.x * 4096).rounded()), Int((at.y * 4096).rounded()))
        let peaks = tile("peaks", [(1, [here], ["name": "Chasseral", "isolation_km": "49.6"]), (1, [(5000, 10)], ["name": "Next tile's", "isolation_km": "20"]),
                                   (1, [(9, 9)], ["isolation_km": "20"]), (1, [(50, 50)], ["name": "A hill", "isolation_km": "9.1"])])
        let places = tile("places", [(1, [(100, 100)], ["name": "Biel/Bienne", "kind_detail": "city"]),
                                     (1, [(200, 200)], ["name": "Nods", "kind_detail": "village"])])
        let water = tile("water", [(1, [(1500, 1500)], ["name": "Bielersee", "kind_detail": "lake"]),
                                   (3, [(1000, 1000), (2000, 1000), (2000, 2000), (1000, 2000)], ["kind": "lake"]),
                                   (1, [(3000, 3000)], ["name": "No water", "kind_detail": "lake"])])
        let names = MapNameReader.names(in: peaks + places + water, tile: at.tile)
        XCTAssertEqual(names.map(\.name), ["Chasseral", "Biel/Bienne", "Bielersee"])
        XCTAssertEqual(names[0].latitude, 47.1328, accuracy: 0.0005)
        XCTAssertEqual(names[0].longitude, 7.0594, accuracy: 0.0005)
        let shore = try XCTUnwrap(names[2].shore)
        XCTAssertFalse(shore.isCut)
        XCTAssertTrue(shore.contains(latitude: names[2].latitude, longitude: names[2].longitude))
        XCTAssertEqual(MapNameReader.names(in: Data([0xFF, 0xFF]), tile: at.tile), [], "a broken tile has no names")
    }

    func testTheGroundIsReadFromTheRelief() {
        // 1,000.5 m in Terrarium's encoding, and the marker outside a region's outline.
        let ground: [UInt8] = [131, 232, 128, 255], outside: [UInt8] = [127, 156, 0, 255]
        let pixels = PilotTileMerge.Pixels(width: 2, height: 1, bytes: ground + outside)
        XCTAssertEqual(MapSurroundings.metres(in: pixels, x: 0.2, y: 0.5), 1000.5)
        XCTAssertNil(MapSurroundings.metres(in: pixels, x: 0.9, y: 0.5), "past the border, the neighbour's to say")
    }

    // MARK: - The flight once over

    private func record(keep: Bool = true, joinedLate: Bool = false, gapAt: Int? = nil) -> PassengerRecord {
        var record = PassengerRecord()
        if !joinedLate { record.add(data(phase: .taxi, lineUp: nil, speed: 5, keep: keep), plan: snapshot(), at: t0.addingTimeInterval(-60)) }
        for i in 0...100 {
            let late = gapAt.map { i >= $0 ? 300.0 : 0 } ?? 0
            record.add(data(latitude: 47.4 - Double(i) * 0.005, feet: i == 50 ? 7_000 : 6_000, keep: keep), plan: snapshot(),
                       at: t0.addingTimeInterval(Double(i) * 10 + late))
        }
        record.add(data(phase: .afterLanding, landing: 1_800, latitude: 46.7, speed: 5, keep: keep), plan: snapshot(),
                   at: t0.addingTimeInterval(1_810))
        return record
    }

    func testTheClosingScreensFigures() {
        let record = record()
        XCTAssertTrue(record.isFlown)
        XCTAssertTrue(record.isWhole)
        XCTAssertEqual(record.minutesInTheAir, 30)
        XCTAssertEqual(record.distanceMetres / 1000, 55.6, accuracy: 0.3)
        XCTAssertEqual(record.highestMetres ?? 0, 2_133.6, accuracy: 0.5)
        XCTAssertEqual(record.points.count, 101, "the taxi in isn't the flight")
        XCTAssertTrue(record.offersPicture)
    }

    /// The picture shows where the pilot flew: their yes, and the whole of it.
    func testThePictureNeedsThePilotsYesAndTheWholeFlight() {
        XCTAssertFalse(record(keep: false).offersPicture)
        XCTAssertFalse(record(joinedLate: true).offersPicture)
        XCTAssertFalse(record(joinedLate: true).isWhole, "a part's distance is not the flight's")
        XCTAssertFalse(record(gapAt: 40).isWhole)
        let flight = record().flight()
        XCTAssertEqual(flight.gpsTrack.count, 101)
        XCTAssertEqual(flight.aircraftRegistration, "HB-TST")
        XCTAssertEqual(flight.flightPlan?.waypoints.count, 3)
        // The stream has no block times: the card leaves the figure out. A pilot's own flight keeps its place for it.
        XCTAssertFalse(ShareCardFigures(flight: flight, nauticalMiles: false, useUTC: false).saysBlockTime)
        var own = flight
        own.engineStartTime = t0
        XCTAssertTrue(ShareCardFigures(flight: own, nauticalMiles: false, useUTC: false).saysBlockTime)
    }

    /// A pilot's flight: 20 minutes of taxi and flight at a fix a second, 54 m/s south from the take-off on.
    private func pilotsFlight() -> Flight {
        var flight = Flight(startTime: t0, stopTime: t0.addingTimeInterval(1_300), lineUpTime: t0.addingTimeInterval(100),
                            landingTime: t0.addingTimeInterval(1_200))
        flight.gpsTrack = (0...1_300).map { i in
            let flown = Double(min(max(i - 100, 0), 1_100))
            return GPSPoint(latitude: 47.4 - flown * 54 / 111_320, longitude: 7.05, altitude: 500 + (i == 700 ? 1_500 : min(flown, 1_000)),
                            timestamp: t0.addingTimeInterval(Double(i)), speed: flown > 0 && flown < 1_100 ? 54 : 5)
        }
        return flight
    }

    /// Joined for the last minutes: the pilot's device says the rest. (p6 A)
    func testALateGuestGetsTheWholeFlightAtTheEnd() throws {
        let (follower, send) = follower()
        try send(data(keep: true))   // in the air already
        try send(data(phase: .afterLanding, landing: 1_800, speed: 5, keep: true))
        XCTAssertFalse(follower.passengerRecord.isWhole)
        XCTAssertNil(follower.passengerRecord.wholeDistanceMetres)
        var end = theEnd
        (end.summary, end.review) = (summary(), CompanionFlightReview(flight: pilotsFlight()))
        try send(end)
        let closing = try XCTUnwrap(follower.passengerClosing)
        XCTAssertEqual(try XCTUnwrap(closing.wholeDistanceMetres) / 1000, 59.4, accuracy: 0.4)
        XCTAssertEqual(try XCTUnwrap(closing.wholeHighestMetres), 2_000, accuracy: 1, "the one highest fix, thinned out of the line")
        XCTAssertEqual(closing.wholeFastestMPS, 54)
        XCTAssertTrue(closing.offersPicture)
        XCTAssertEqual(closing.flight().gpsTrack.count, CompanionFlightLine.mostPoints)
        // Without the tick: the figures, no line and no picture.
        let (other, sendOther) = self.follower()
        try fly(sendOther)
        end.summary = nil
        end.review?.line = nil
        try sendOther(end)
        XCTAssertNotNil(other.passengerClosing?.wholeDistanceMetres)
        XCTAssertEqual(other.passengerClosing?.offersPicture, false)
    }

    func testTheLineIsTheFlightsThinned() throws {
        let flight = pilotsFlight()
        let line = try XCTUnwrap(CompanionFlightReview(flight: flight).line)
        let sent = try JSONDecoder().decode(CompanionFlightLine.self, from: JSONEncoder().encode(line))
        let points = sent.points
        XCTAssertEqual(points.count, 200)
        XCTAssertLessThan(sent.path.utf8.count, 4_000)
        XCTAssertEqual(sent.start, flight.lineUpTime, "no taxi")
        for (index, point) in [(0, points[0]), (100, points[100]), (199, points[199])] {
            let second = Int((sent.step * Double(index)).rounded(.down)) + 100
            let real = flight.gpsTrack[min(second, 1_200)]
            XCTAssertEqual(point.latitude, real.latitude, accuracy: 0.0006)
            XCTAssertEqual(point.longitude, 7.05, accuracy: 0.00001)
            XCTAssertEqual(point.metres, real.altitude, accuracy: 2)
        }
        // Another device's line: broken or wild, it ends where it stops being one.
        var broken = sent
        broken.path = String(sent.path.prefix(50)) + "\u{1}\u{2}" + sent.path
        XCTAssertLessThan(broken.points.count, 15)
        broken.path = String(repeating: "~", count: 100_000)
        XCTAssertEqual(broken.points, [])
        XCTAssertNil(CompanionFlightLine(track: []))
    }

    func testCircuitsAreOneFlight() {
        var record = record()
        let before = record.points.count
        record.add(data(phase: .climb, lineUp: 2_000, landing: 1_800, latitude: 46.71, speed: 45), plan: nil, at: t0.addingTimeInterval(2_060))
        record.add(data(phase: .afterLanding, lineUp: 2_000, landing: 2_400, latitude: 46.71, speed: 4), plan: nil, at: t0.addingTimeInterval(2_410))
        XCTAssertEqual(record.takeOff, t0)
        XCTAssertEqual(record.landing, t0.addingTimeInterval(2_400))
        XCTAssertEqual(record.points.count, before + 1)
    }

    // MARK: - The logbook line (t6)

    private func summary(landings: Int = 3, touchAndGoes: Int? = 2) -> CompanionFlightSummary {
        CompanionFlightSummary(flightId: UUID(uuidString: "6F2B1C4E-0D1A-4B7C-9E55-0123456789AB")!, date: t0, registration: "HB-TST", type: "Test",
                               from: "LSZQ", to: "LSZB", blockOff: t0, takeOff: t0.addingTimeInterval(600),
                               landing: t0.addingTimeInterval(2_400), blockOn: t0.addingTimeInterval(2_700), landings: landings,
                               touchAndGoes: touchAndGoes)
    }

    /// The guest's line is the pilot's: the same places, times, minutes and landings.
    func testTheKeptLineReadsAsThePilots() throws {
        var pilots = Flight(aircraftRegistration: "HB-TST", aircraftType: "Test", startTime: t0, stopTime: t0.addingTimeInterval(2_760),
                            lineUpTime: t0.addingTimeInterval(660), landingTime: t0.addingTimeInterval(2_400))
        (pilots.blockOffTime, pilots.blockOnTime) = (t0.addingTimeInterval(30), t0.addingTimeInterval(2_710))
        (pilots.departureAirportIdent, pilots.arrivalAirportIdent) = ("LSZQ", "LSZB")
        (pilots.touchAndGoCount, pilots.fullStopCount) = (2, 1)
        pilots.gpsTrack = [GPSPoint(latitude: 47, longitude: 7, altitude: 500), GPSPoint(latitude: 47.1, longitude: 7, altitude: 600)]

        let sent = try JSONDecoder().decode(CompanionFlightSummary.self, from: JSONEncoder().encode(CompanionFlightSummary(flight: pilots)))
        let kept = sent.keptFlight(as: .instructor, pilotInCommand: "")
        var mine = LogbookLineBuilder.build(flight: kept, overrides: kept.logbook)
        let theirs = LogbookLineBuilder.build(flight: pilots)
        XCTAssertEqual(mine.function, .instructor)
        (mine.function, mine.functionLabel) = (theirs.function, theirs.functionLabel)
        XCTAssertEqual(mine, theirs)
        XCTAssertEqual(kept.flightMinutes, pilots.flightMinutes)
        XCTAssertTrue(kept.gpsTrack.isEmpty, "no track")
        XCTAssertNotEqual(kept.id, pilots.id, "on one iCloud account the two would merge")
        XCTAssertEqual(kept.id, sent.keptFlight(as: .pic, pilotInCommand: "").id)
    }

    /// A second pilot's line names who was in command. Without the name it would name them.
    func testTheLineNamesWhoWasInCommand() {
        for role in LogbookFunction.allCases {
            let kept = summary().keptFlight(as: role, pilotInCommand: " A. Pilot ")
            let line = LogbookLineBuilder.build(flight: kept, overrides: kept.logbook, defaultPilotName: "Me")
            XCTAssertEqual(line.function, role)
            XCTAssertEqual(line.picName, role.namesAnotherPilot ? "A. Pilot" : "Me", "\(role)")
        }
    }

    func testAFlightIsKeptOnceAndStays() async throws {
        let datastore = makeTestDatastore()
        let state = makeTestAppState(datastore: datastore)
        XCTAssertFalse(state.hasKept(summary()))
        XCTAssertTrue(state.keepFollowedFlight(summary(), as: .coPilot, pilotInCommand: "A. Pilot"))
        XCTAssertTrue(state.keepFollowedFlight(summary(), as: .pic, pilotInCommand: ""), "there already")
        XCTAssertEqual(state.flights.map(\.logbook?.function), [.coPilot])
        let again = makeTestAppState(datastore: datastore)
        for _ in 0..<150 where !again.hasKept(summary()) { try await Task.sleep(for: .milliseconds(20)) }   // the logbook loads on its own
        XCTAssertTrue(again.hasKept(summary()), "on disk")
    }

    /// Another device's words go into a logbook: bounded, and a broken one keeps nothing.
    func testAKeptLineTakesNothingImplausible() throws {
        var wild = summary(landings: 1_000_000, touchAndGoes: 999)
        wild.registration = String(repeating: "X", count: 5_000)
        wild.blockOn = t0.addingTimeInterval(9_000_000)
        let read = try JSONDecoder().decode(CompanionFlightSummary.self, from: JSONEncoder().encode(wild))
        XCTAssertEqual(read.landings, 0)
        XCTAssertEqual(read.registration.count, CompanionProtocol.maxTextLength)
        XCTAssertNil(read.blockOn)
        XCTAssertEqual(read.blockOff, t0)
        var data = data()
        data.summary = summary()
        XCTAssertEqual(try JSONDecoder().decode(CompanionFlightData.self, from: JSONEncoder().encode(data)).summary, summary())
        let broken = Data(#"{"isFlightActive":true,"summary":{"flightId":"no"}}"#.utf8)
        let kept = try JSONDecoder().decode(CompanionFlightData.self, from: broken)
        XCTAssertNil(kept.summary)
        XCTAssertTrue(kept.isFlightActive, "the rest is still read")
    }

    /// The line reaches a guest who worked and one who came back late, is completed by the next message, and doesn't
    /// come back once closed.
    func testTheLineIsOfferedToEveryGuestWhoMayKeepIt() throws {
        for access in [CompanionLinkStatus.Access.look, .work, .waiting] {
            let (follower, send) = follower()
            if access != .waiting { try fly(send, access: access) }
            var end = theEnd
            end.summary = summary()
            end.summary?.to = nil
            try send(end)
            XCTAssertEqual(follower.passengerClosing?.summary?.from, "LSZQ", "\(access)")
            end.summary = summary()
            try send(end)
            XCTAssertEqual(follower.passengerClosing?.destination, "LSZB", "\(access): the aerodrome found meanwhile")
            follower.dismissPassengerClosing()
            try send(end)
            XCTAssertNil(follower.passengerClosing, "\(access): closed is closed")
        }
    }

    // MARK: - Over the link

    private func follower() -> (CompanionConnectivityManager, (CompanionFlightData) throws -> Void) {
        let follower = CompanionConnectivityManager(defaults: makeTestDefaults(), usesWiFiAware: false)
        follower.currentRole = .viewer
        let generation = follower.connectionGeneration
        _ = follower.adoptViewerConnection(identity: CompanionPeerIdentity(deviceID: 1, name: "Pilot's iPad"), generation: generation,
                                           send: { _ in })
        addTeardownBlock { @MainActor in follower.disconnect() }
        return (follower, { data in
            let payload = try JSONEncoder().encode(data)
            _ = follower.handleReceivedMessage(CompanionMessage(type: .flightData, payload: payload), generation: generation)
        })
    }

    /// What the leader sends its guests once the flight has ended.
    private var theEnd: CompanionFlightData {
        var data = CompanionFlightData.withheld(.waiting, app: nil, at: t0)
        data.link?.over = true
        return data
    }

    private func fly(_ send: (CompanionFlightData) throws -> Void, access: CompanionLinkStatus.Access = .look, landing: TimeInterval? = 1_800) throws {
        try send(data(phase: .taxi, lineUp: nil, access: access))
        try send(data(access: access))
        try send(data(phase: .afterLanding, landing: landing, speed: 5, access: access))
    }

    func testTheFlightsEndOpensTheClosingScreenUntilItIsClosed() throws {
        let (follower, send) = follower()
        try fly(send)
        XCTAssertNil(follower.passengerClosing)
        try send(theEnd)
        XCTAssertEqual(follower.passengerClosing?.minutesInTheAir, 30)
        try send(theEnd)
        XCTAssertNotNil(follower.passengerClosing, "it stays")
        follower.dismissPassengerClosing()
        XCTAssertNil(follower.passengerClosing)
        try send(theEnd)
        XCTAssertNil(follower.passengerClosing, "and doesn't come back")
    }

    func testTheClosingScreenOutlastsTheLink() throws {
        let (follower, send) = follower()
        try fly(send)
        follower.connectionState = .disconnected
        XCTAssertNotNil(follower.passengerClosing, "the pilot's iPad switched off after the landing")
        follower.disconnect()
        XCTAssertNil(follower.passengerClosing, "this device left")
    }

    /// Ended with the landing never noticed: it was flown all the same, with no time in the air to say.
    func testAnEndedFlightWithoutALandingIsClosedToo() throws {
        let (follower, send) = follower()
        try fly(send, landing: nil)
        try send(theEnd)
        XCTAssertNotNil(follower.passengerClosing)
        XCTAssertNil(follower.passengerClosing?.minutesInTheAir)
        XCTAssertEqual(follower.passengerClosing?.offersPicture, false)
    }

    func testNoClosingScreenForAnAbandonedFlightNorForAnyoneElse() throws {
        for access in [CompanionLinkStatus.Access.own, .work] {
            let (follower, send) = follower()
            try fly(send, access: access)
            try send(theEnd)
            XCTAssertNil(follower.passengerClosing, "\(access)")
        }
        // Sent away after the landing, or the flight abandoned: nothing of it stays.
        let (follower, send) = follower()
        try fly(send)
        try send(CompanionFlightData.withheld(.waiting, app: nil, at: t0))
        XCTAssertNil(follower.passengerClosing)
        XCTAssertEqual(follower.passengerRecord, PassengerRecord())
    }
}

private extension PassengerMoment {
    static let allTested: [PassengerMoment] = [.gettingReady, .taxiing, .takingOff, .climbing, .cruising, .descending, .landingSoon,
                                               .landed, .flying]
}
