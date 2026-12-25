import CoreLocation
import Foundation

// What a passenger wants to know of the flight they are on: where they are, when they land, how high and how fast.
// (6.12.0, the author's answers of 25 Dec 2026)
//
// A guest who looks is most often a friend with an iPhone, not a pilot. The figures come from the stream alone and are
// kept in memory only: nothing of the flight is written on a guest's device.

/// What is happening, in a passenger's words. From the pilot's checklist phase, and the take-off and landing once known,
/// which correct it: a phase left behind never says "Climbing" on the ground.
enum PassengerMoment: Equatable {
    case gettingReady, taxiing, takingOff, climbing, cruising, descending, landingSoon, landed
    /// In the air with the checklist still on a ground phase.
    case flying

    /// How long after the line-up the cabin is asked for quiet, the phase being CLIMB by then.
    static let quietAfterTakeOff: TimeInterval = 120

    /// Slower than this after a landing, the aircraft is on the ground. In circuits the first landing's time stays set
    /// for the rest of the flight, so the time alone doesn't say it.
    static let rollingMPS = 20.0

    init(phaseRawValue: Int, lineUp: Date?, landing: Date?, speedMPS: Double?, now: Date) {
        let phase = ChecklistPhase(rawValue: phaseRawValue) ?? .preflight
        let isSlow = speedMPS.map { $0 < Self.rollingMPS } ?? false
        if landing != nil, phase.rawValue >= ChecklistPhase.afterLanding.rawValue
            || (isSlow && phase.rawValue > ChecklistPhase.lineUp.rawValue) {
            self = .landed
            return
        }
        guard let lineUp else {
            switch phase {
            case .lineUp: self = .takingOff
            case .taxi, .runup, .beforeDeparture: self = .taxiing
            default: self = .gettingReady
            }
            return
        }
        switch phase {
        case .lineUp: self = .takingOff
        // The next circuit, on its way to the runway again.
        case .taxi, .runup, .beforeDeparture: self = landing == nil ? .flying : .taxiing
        case .climb: self = landing == nil && now.timeIntervalSince(lineUp) < Self.quietAfterTakeOff ? .takingOff : .climbing
        case .cruise: self = .cruising
        case .descent: self = .descending
        case .approach, .landing: self = .landingSoon
        default: self = .flying
        }
    }

    /// The pilot needs quiet: take-off, approach and landing.
    var asksForQuiet: Bool { self == .takingOff || self == .landingSoon }
    /// Still on the ground at the departure: the map can be fetched, the planned time is what there is to say.
    var isBeforeTakeOff: Bool { self == .gettingReady || self == .taxiing }
    /// Nothing to point at out of the window yet, or any more.
    var isOnTheGround: Bool { isBeforeTakeOff || self == .landed }
}

/// When the flight lands and how far along it is, as the DEST line has it (`DestinationEstimator`), said to a passenger.
struct PassengerArrival: Equatable {
    /// The aerodrome's ident, or the last waypoint's name.
    let ident: String
    let isDiversion: Bool
    /// Whole minutes still to fly, the last one started counting as one. Nil when nobody can say.
    let minutes: Int?
    let time: Date?
    /// 0 to 1.
    let progress: Double?

    init?(nav: CompanionNav, flownNM: Double?, now: Date) {
        guard let estimate = nav.destination(now: now) else { return nil }
        ident = estimate.ident
        isDiversion = estimate.kind == .diversion
        let isThere = estimate.kind == .completed
        // The live estimate, else the plan's time while it is still ahead: a plan's time gone by says nothing.
        let arrival = isThere ? nil : estimate.eta ?? estimate.plannedETO.flatMap { $0 > now ? $0 : nil }
        time = arrival
        minutes = arrival.map { max(1, Int(($0.timeIntervalSince(now) / 60).rounded(.up))) }
        if isThere {
            progress = 1
        } else if let left = estimate.remainingNM, left.isFinite, left >= 0 {
            // Along the plan; to a field diverted to, along what was flown, since no plan leads there.
            let total = isDiversion ? flownNM.map { $0 + left } : nav.plan.map(Self.routeNM)
            progress = total.flatMap { $0 > 0 ? min(1, max(0, 1 - left / $0)) : nil }
        } else {
            progress = nil
        }
    }

    private static func routeNM(_ plan: FlightPlan) -> Double {
        plan.waypoints.indices.compactMap { plan.legArriving(at: $0)?.distance }.reduce(0, +)
    }
}

/// The flight as this device heard it, for the closing screen and the picture: in memory, gone with the screen.
struct PassengerRecord: Equatable {
    private(set) var registration = ""
    private(set) var type = ""
    private(set) var plan: CompanionFlightPlanSnapshot?
    private(set) var takeOff: Date?
    private(set) var landing: Date?
    /// "May keep the flight", as the pilot last left it.
    private(set) var mayKeep = false
    private(set) var points: [GPSPoint] = []
    private(set) var distanceMetres = 0.0
    private(set) var highestMetres: Double?
    private(set) var fastestMPS: Double?
    /// What the pilot lets this guest keep, sent when the flight ends.
    var summary: CompanionFlightSummary?
    /// The flight in figures as the pilot's device measured it: what this one heard may be a part.
    var review: CompanionFlightReview?
    /// The leader said that the flight ended, the landing noticed or not.
    var hasEnded = false
    /// This device was there before the take-off, and never lost the flight for long.
    private(set) var isWhole = false

    private var sawTheGround = false

    /// Closer than this in time, and a fix adds nothing to a line on a map: 3 h are 3,600 points.
    static let minimumInterval: TimeInterval = 3
    /// A hole longer than this leaves the distance and the line guesses.
    static let longestGap: TimeInterval = 120

    static func == (a: PassengerRecord, b: PassengerRecord) -> Bool {
        a.takeOff == b.takeOff && a.landing == b.landing && a.points.count == b.points.count
            && a.registration == b.registration && a.mayKeep == b.mayKeep && a.isWhole == b.isWhole
            && a.summary == b.summary && a.hasEnded == b.hasEnded && a.review == b.review
    }

    /// One update: the stream's, or this device's own position while the link is lost (`positioned`).
    mutating func add(_ data: CompanionFlightData, plan: CompanionFlightPlanSnapshot?, at arrived: Date) {
        guard data.isFlightActive else { return }
        registration = data.aircraftRegistration
        type = data.aircraftType
        mayKeep = data.link?.keep == true
        if let plan { self.plan = plan }
        guard let lineUp = data.lineUpTime else {
            // Before the take-off, or the take-off taken back: a rejected one starts the flight again.
            sawTheGround = true
            if landing == nil { reset() }
            return
        }
        if takeOff == nil { isWhole = sawTheGround }
        // The first take-off and the last landing: a flight in circuits is one flight.
        if landing == nil { takeOff = lineUp }
        if let last = data.landingTime { landing = last }
        // Not the taxi in; the next circuit again.
        guard landing == nil || (data.speedMPS ?? 0) >= PassengerMoment.rollingMPS else { return }
        guard let latitude = data.latitude, let longitude = data.longitude else { return }
        let metres = data.altitudeFeet.map { $0 / CompanionNav.feetPerMetre }
        if let metres { highestMetres = max(highestMetres ?? metres, metres) }
        if let speed = data.speedMPS { fastestMPS = max(fastestMPS ?? speed, speed) }
        let point = GPSPoint(latitude: latitude, longitude: longitude, altitude: metres ?? points.last?.altitude ?? 0,
                             timestamp: arrived, speed: data.speedMPS ?? 0, course: data.courseDegrees ?? 0)
        if let last = points.last {
            let gap = arrived.timeIntervalSince(last.timestamp)
            guard gap >= Self.minimumInterval else { return }
            if gap > Self.longestGap { isWhole = false }
            distanceMetres += CLLocation(latitude: last.latitude, longitude: last.longitude)
                .distance(from: CLLocation(latitude: latitude, longitude: longitude))
        }
        points.append(point)
    }

    private mutating func reset() {
        (takeOff, landing, highestMetres, fastestMPS) = (nil, nil, nil, nil)
        points = []
        distanceMetres = 0
        isWhole = false
    }

    /// There is something to look back on: a take-off, and a landing or the leader's word that it ended.
    var isFlown: Bool { takeOff != nil && (landing != nil || hasEnded) }

    /// Minutes in the air as a logbook writes them, from the pilot's own times: as measured at the end, where sent.
    var minutesInTheAir: Int? {
        guard let takeOff = summary?.takeOff ?? review?.takeOff ?? takeOff, let landing = summary?.landing ?? review?.landing ?? landing,
              landing >= takeOff else { return nil }
        return Flight.loggedMinutes(from: takeOff, to: landing)
    }

    /// The whole flight's figures: the pilot's device's, or this one's own if it heard all of it. Nil, and not said, for a
    /// part of one.
    var wholeDistanceMetres: Double? { review?.distanceMetres ?? (isWhole ? distanceMetres : nil) }
    var wholeHighestMetres: Double? { review?.highestMetres ?? (isWhole ? highestMetres : nil) }
    var wholeFastestMPS: Double? { review?.fastestMPS ?? (isWhole ? fastestMPS : nil) }

    /// The flight's line: the one sent at the end, whole however late this guest joined; else what this device saw.
    var line: [GPSPoint] {
        guard let line = review?.line else { return points }
        let sent = line.points.enumerated().map { index, p in
            GPSPoint(latitude: p.latitude, longitude: p.longitude, altitude: p.metres,
                     timestamp: line.start.addingTimeInterval(line.step * Double(index)), speed: p.metresPerSecond)
        }
        return sent.count >= 2 ? sent : points
    }

    /// A picture shows where the pilot flew: only with their yes, and only of the whole flight.
    var offersPicture: Bool {
        guard mayKeep || summary != nil, review?.landing ?? landing != nil else { return false }
        return review?.line != nil ? line.count >= 2 : isWhole && points.count >= 2
    }

    /// Where it landed, as an ident or a waypoint's name.
    var destination: String? {
        (summary?.to ?? plan?.diversion?.name ?? plan?.waypoints.last?.name).flatMap { $0.isEmpty ? nil : $0 }
    }

    private var takeOffTime: Date? { review?.takeOff ?? takeOff }
    private var landingTime: Date? { review?.landing ?? landing }

    /// The flight the share card draws, titled `name`. Never saved.
    func flight(name: String = "") -> Flight {
        Flight(name: name, airplane: type, aircraftRegistration: registration.isEmpty ? nil : registration,
               aircraftType: type.isEmpty ? nil : type, flightPlan: plan.map { FlightPlan(companion: $0) },
               startTime: takeOffTime, stopTime: landingTime, lineUpTime: takeOffTime, landingTime: landingTime, gpsTrack: line)
    }
}

// MARK: - The flight in figures, on the pilot's device (p6 A)

extension CompanionFlightReview {
    /// From the take-off to the landing: the taxi isn't what a passenger remembers.
    init(flight: Flight) {
        let start = flight.lineUpTime ?? flight.gpsTrack.first?.timestamp, end = flight.landingTime ?? flight.gpsTrack.last?.timestamp
        let flown = flight.gpsTrack.filter { point in
            guard let start, let end else { return false }
            return point.timestamp >= start && point.timestamp <= end
        }
        self.init(takeOff: flight.lineUpTime, landing: flight.landingTime,
                  distanceMetres: flown.count >= 2 ? Flight.computeDistanceKm(flown) * 1000 : nil,
                  highestMetres: flown.map(\.altitude).max(), fastestMPS: flown.map(\.speed).max(), line: CompanionFlightLine(track: flown))
    }
}

extension CompanionFlightLine {
    /// The track at even steps of time, each step the last fix before it. Nil without a line to draw.
    init?(track: [GPSPoint]) {
        guard let first = track.first, let last = track.last, track.count >= 2, last.timestamp > first.timestamp else { return nil }
        let count = min(Self.mostPoints, track.count)
        let step = last.timestamp.timeIntervalSince(first.timestamp) / Double(count - 1)
        var index = 0
        let points = (0..<count).map { i -> Point in
            let time = first.timestamp.addingTimeInterval(step * Double(i))
            while index + 1 < track.count, track[index + 1].timestamp <= time { index += 1 }
            let point = i == count - 1 ? last : track[index]
            return Point(latitude: point.latitude, longitude: point.longitude, metres: point.altitude, metresPerSecond: max(0, point.speed))
        }
        self.init(start: first.timestamp, step: step, points: points)
    }
}

// MARK: - The logbook line a guest keeps (t6 B)

extension CompanionFlightSummary {
    /// A flight of this device's logbook, as a guest may keep it.
    init(flight: Flight) {
        let landings = flight.landingCounts
        self.init(flightId: flight.id, date: flight.startTime ?? flight.blockOffTime ?? flight.lineUpTime ?? flight.modifiedAt,
                  registration: flight.aircraftRegistration ?? "", type: flight.aircraftType ?? "",
                  from: flight.departureAirportIdent, to: flight.arrivalAirportIdent,
                  blockOff: flight.blockOffTime, takeOff: flight.lineUpTime, landing: flight.landingTime, blockOn: flight.blockOnTime,
                  landings: min(Self.mostLandings, max(0, flight.totalLandings)),
                  touchAndGoes: min(Self.mostLandings, max(0, landings.touchAndGoes)))
    }

    /// The kept line's own id, the same each time. Not the pilot's flight's: two devices of one iCloud account would
    /// merge the two, and the line, the newer, would take the flight's notes and name with it.
    var keptFlightID: UUID {
        var bytes = flightId.uuid
        bytes.0 ^= 0x5A
        bytes.15 ^= 0xA5
        return UUID(uuid: bytes)
    }

    /// The line as a flight of this device's logbook: times and landings, no track. The role is what this guest did,
    /// never assumed: the logbook takes a flight for one as pilot in command unless told.
    func keptFlight(as role: LogbookFunction, pilotInCommand: String) -> Flight {
        let start = blockOff ?? takeOff ?? date
        let stop = blockOn ?? landing
        let pic = pilotInCommand.trimmingCharacters(in: .whitespaces)
        let touches = min(landings, touchAndGoes ?? 0)
        var flight = Flight(id: keptFlightID, airplane: type.isEmpty ? registration : type,
                            aircraftRegistration: registration.isEmpty ? nil : registration, aircraftType: type.isEmpty ? nil : type,
                            startTime: start, stopTime: stop, lineUpTime: takeOff, landingTime: landing)
        (flight.blockOffTime, flight.blockOnTime) = (blockOff, blockOn)
        (flight.departureAirportIdent, flight.arrivalAirportIdent) = (from, to)
        (flight.touchAndGoCount, flight.fullStopCount) = (touches, landings - touches)
        flight.logbook = LogbookOverrides(picName: role.namesAnotherPilot && !pic.isEmpty ? pic : nil, function: role)
        flight.computeSummaryStats()
        return flight
    }
}

extension LogbookFunction {
    /// Someone else was in command: the line needs their name, or it would name this pilot.
    var namesAnotherPilot: Bool { self == .dual || self == .coPilot }
}

/// A passenger's figures: metres and km/h, with the pilot's feet and knots beside them, so both can talk of the same
/// number; or the other way round. (g3 A)
struct PassengerFigure: Equatable {
    let first: String
    let firstUnit: String
    let second: String
    let secondUnit: String

    static let unknown = "---"

    /// To the nearest 10 m and 100 ft: a last digit that never stands still says nothing.
    static func height(feet: Double?, pilotFirst: Bool) -> PassengerFigure {
        make(metric: feet.map { grouped(($0 / CompanionNav.feetPerMetre / 10).rounded() * 10) }, "m",
             pilot: feet.map { grouped(($0 / 100).rounded() * 100) }, "ft", pilotFirst: pilotFirst)
    }

    static func speed(metresPerSecond: Double?, pilotFirst: Bool) -> PassengerFigure {
        make(metric: metresPerSecond.map { grouped(($0 * 3.6 / 5).rounded() * 5) }, "km/h",
             pilot: metresPerSecond.map { grouped(($0 * CompanionNav.knotsPerMetrePerSecond).rounded()) }, "kt",
             pilotFirst: pilotFirst)
    }

    private static func make(metric: String?, _ metricUnit: String, pilot: String?, _ pilotUnit: String,
                             pilotFirst: Bool) -> PassengerFigure {
        let m = metric ?? unknown, p = pilot ?? unknown
        return pilotFirst ? PassengerFigure(first: p, firstUnit: pilotUnit, second: m, secondUnit: metricUnit)
            : PassengerFigure(first: m, firstUnit: metricUnit, second: p, secondUnit: pilotUnit)
    }

    static func grouped(_ value: Double) -> String {
        Int(value).formatted(.number.grouping(.automatic))
    }
}
