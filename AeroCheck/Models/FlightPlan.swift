import Foundation
import CoreLocation

// MARK: - Flight Plan Waypoint

/// A waypoint in a flight plan route
struct FlightPlanWaypoint: Identifiable, Codable, Equatable {
    let id: UUID
    var name: String                          // User-editable name (e.g., "LSZQ", "JORAT VOR")
    var latitude: Double                      // Stored separately for Codable compliance
    var longitude: Double
    var altitude: Double?                     // Planned altitude in feet (user-editable)
    var frequency: String?                    // Radio frequency if applicable
    var callSign: String?                     // Callsign/identifier
    var remarks: String                       // User notes

    // Leg data (to next waypoint)
    var magneticCourse: Double?              // Computed MC to next waypoint (degrees)
    var distance: Double?                    // Distance to next waypoint in NM
    /// Planned TRUE AIRSPEED for this leg in knots, wind-corrected into a ground speed by
    /// `calculateRouteData`: the pilot's own figure, nil for the aircraft's cruise speed at the leg's
    /// level (`FlightPlan.plannedAirspeed(ofLegFrom:)`). Until 6.1 every waypoint was seeded with 100 kt
    /// (see `FlightPlan.typedAirspeedsOnly`). The property keeps its original name because it is a
    /// persisted Codable key and part of the Companion wire contract.
    var plannedGroundSpeed: Int?
    var windDirection: Double?               // Wind direction (degrees, from)
    var windSpeed: Double?                   // Wind speed (knots)
    var estimatedElapsedTime: TimeInterval?  // EET - leg time to next waypoint (minutes)
    var legEETExtra: TimeInterval?           // The departure allowance (first waypoint) or the arrival allowance (last); learned since 6.1
    var cumulativeEET: TimeInterval?         // Cumulative EET from departure to this waypoint
    var estimatedTimeOver: Date?             // ETO - estimated time over this waypoint
    var actualTimeOver: Date?                // ATO - actual time over (recorded during flight)

    // What the waypoint was made from, when the builder knows (6.0.1). Optional, like every field
    // added to a persisted model: an older file decodes with them nil, and an older build ignores
    // the keys (and drops them if it saves the plan, keeping name and position).

    /// An aerodrome, a navaid, a VFR reporting point, or the pilot's own point.
    var pointKind: WaypointPointKind?
    /// Where it came from: the aerodrome's ICAO code, or the OpenAIP `_id` of the navaid or point.
    var sourceId: String?
    /// A reporting point's unofficial ident from OpenAIP's remark ("ELESE"). Shown in the waypoint
    /// editor and used as the avionics GPX name; never printed where ATC would read it.
    var code: String?
    /// The ICAO code of the aerodrome a reporting point belongs to ("LSGC"), which qualifies a short
    /// name where there is room for it: "E (LSGC)" (`routeName(_:)`). The name itself stays "E".
    var aerodromeICAO: String?

    // The wind the leg LEAVING this waypoint was last computed with (6.1): what its EET, its ETOs and
    // the printed nav log stand on. Written by `calculateRouteData` only, and nil when the leg was
    // computed without a wind (or on the destination, which carries no leg). Four plain optionals
    // rather than one nested value, like every field added to a persisted model: an older file
    // decodes with them nil, an older build ignores the keys (and drops them if it saves the plan).
    // Read them through `planningWind`.

    /// Degrees TRUE the wind blows from.
    var planningWindDirection: Double?
    /// Knots.
    var planningWindSpeed: Double?
    /// Where it came from: the pilot's own wind on the waypoint, or the winds-aloft forecast.
    var planningWindSource: PlanningWind.Source?
    /// For a forecast, the hour it is valid for.
    var planningWindValidAt: Date?

    /// The route's usual stop, on an aerodrome between a saved route's ends: Plan new flight starts with "Land
    /// here" switched on there, with this time on the ground and refuel, and the pilot can still switch it off
    /// for the day. A default, never a landing by itself, and a flight's own plan carries none
    /// (`FlightCreator.plan(fromRoute:)`). Optional, like every field added to a persisted model: a build before
    /// 6.6.0 drops it when it saves the route. (6.6.0, t1: the author reversed 6.1's M2, 24 Oct 2026)
    var stopover: Stopover?

    init(
        id: UUID = UUID(),
        name: String = "",
        coordinate: CLLocationCoordinate2D,
        altitude: Double? = nil,
        frequency: String? = nil,
        callSign: String? = nil,
        remarks: String = "",
        magneticCourse: Double? = nil,
        distance: Double? = nil,
        plannedGroundSpeed: Int? = nil,
        windDirection: Double? = nil,
        windSpeed: Double? = nil,
        estimatedElapsedTime: TimeInterval? = nil,
        legEETExtra: TimeInterval? = nil,
        cumulativeEET: TimeInterval? = nil,
        estimatedTimeOver: Date? = nil,
        actualTimeOver: Date? = nil,
        pointKind: WaypointPointKind? = nil,
        sourceId: String? = nil,
        code: String? = nil,
        aerodromeICAO: String? = nil
    ) {
        self.id = id
        self.name = name
        self.latitude = coordinate.latitude
        self.longitude = coordinate.longitude
        self.altitude = altitude
        self.frequency = frequency
        self.callSign = callSign
        self.remarks = remarks
        self.magneticCourse = magneticCourse
        self.distance = distance
        self.plannedGroundSpeed = plannedGroundSpeed
        self.windDirection = windDirection
        self.windSpeed = windSpeed
        self.estimatedElapsedTime = estimatedElapsedTime
        self.legEETExtra = legEETExtra
        self.cumulativeEET = cumulativeEET
        self.estimatedTimeOver = estimatedTimeOver
        self.actualTimeOver = actualTimeOver
        self.pointKind = pointKind
        self.sourceId = sourceId
        self.code = code
        self.aerodromeICAO = aerodromeICAO
    }

    /// CLLocationCoordinate2D representation
    var coordinate: CLLocationCoordinate2D {
        get { CLLocationCoordinate2D(latitude: latitude, longitude: longitude) }
        set {
            latitude = newValue.latitude
            longitude = newValue.longitude
        }
    }

    /// The wind a leg was planned with, and where it came from. (6.1)
    struct PlanningWind: Equatable, Sendable {
        enum Source: String, Codable, Sendable {
            /// The wind the pilot typed on the waypoint (`windDirection` / `windSpeed`).
            case pilot
            /// The winds-aloft forecast (`WindsAloftService`).
            case forecast

            /// A source a newer build adds reads as a forecast here rather than failing the whole
            /// plan: it is not the pilot's wind, which is all this build needs to know about it.
            init(from decoder: Decoder) throws {
                let raw = try decoder.singleValueContainer().decode(String.self)
                self = Source(rawValue: raw) ?? .forecast
            }
        }

        var directionDegTrue: Double
        var speedKt: Double
        var source: Source
        /// For a forecast, the hour it is valid for.
        var validAt: Date?

        var wind: FlightPlan.WindAloft {
            FlightPlan.WindAloft(directionDegTrue: directionDegTrue, speedKt: speedKt, validAt: validAt)
        }
    }

    /// The four stored `planningWind…` fields as one value; nil unless direction, speed and source
    /// are all there.
    var planningWind: PlanningWind? {
        get {
            guard let direction = planningWindDirection, let speed = planningWindSpeed,
                  let source = planningWindSource else { return nil }
            return PlanningWind(directionDegTrue: direction, speedKt: speed, source: source,
                                validAt: planningWindValidAt)
        }
        set {
            planningWindDirection = newValue?.directionDegTrue
            planningWindSpeed = newValue?.speedKt
            planningWindSource = newValue?.source
            planningWindValidAt = newValue?.validAt
        }
    }

    /// Formatted EET string (e.g., "15" for 15 minutes, "15 + 5" for first/last waypoints)
    var formattedEET: String? {
        let hasLegEET = estimatedElapsedTime != nil && estimatedElapsedTime! > 0
        let hasExtra = legEETExtra != nil && legEETExtra! > 0

        if !hasLegEET && !hasExtra {
            return nil
        }

        // Rounded, not truncated: truncating turned a 6.7-minute leg into "6", so a column of leg EETs
        // no longer added up to the ETOs printed beside it.
        let minutes = hasLegEET ? (estimatedElapsedTime! / 60).safeRoundedInt(or: 0) : 0

        // Check if there's extra time (+5 min for first/last waypoint)
        if hasExtra {
            let extraMinutes = (legEETExtra! / 60).safeRoundedInt(or: 0)
            if hasLegEET {
                return "\(minutes) + \(extraMinutes)"
            } else {
                // Last waypoint - only show +5
                return "+ \(extraMinutes)"
            }
        }

        return "\(minutes)"
    }

    /// Total EET including extra time (for calculations)
    var totalLegEET: TimeInterval {
        return (estimatedElapsedTime ?? 0) + (legEETExtra ?? 0)
    }

    /// "075°": the magnetic course to the next waypoint in whole degrees, truncated as it always
    /// was. Nil without a course, or with one `Int` cannot hold: a course of 1e19 in a shared route
    /// trapped the navigation table, the planning card and the waypoint editor. (S9-07)
    var formattedMagneticCourse: String? {
        magneticCourse.flatMap(\.safeInt).map { String(format: "%03d°", $0) }
    }

    /// The waypoint with every number `calculateRouteData` reads or writes brought inside a plausible
    /// envelope; out of range, a value becomes nil. Nil is honest: a planned speed falls back to the
    /// aircraft's cruise speed, a wind to the forecast, a derived leg value to "not computed".
    /// (SEC-C17, S9-07)
    func withPlausibleNumerics() -> FlightPlanWaypoint {
        func inRange(_ value: Double?, _ range: ClosedRange<Double>) -> Double? {
            value.flatMap { PlausibleRange.isPlausible($0, in: range) ? $0 : nil }
        }
        var w = self
        w.altitude = inRange(altitude, PlausibleRange.altitudeFeet)
        w.plannedGroundSpeed = plannedGroundSpeed.flatMap {
            PlausibleRange.plannedAirspeedKnots.contains(Double($0)) ? $0 : nil
        }
        w.windDirection = inRange(windDirection, PlausibleRange.courseDegrees)
        w.windSpeed = inRange(windSpeed, PlausibleRange.windSpeedKnots)
        w.planningWindDirection = inRange(planningWindDirection, PlausibleRange.courseDegrees)
        w.planningWindSpeed = inRange(planningWindSpeed, PlausibleRange.windSpeedKnots)
        w.magneticCourse = inRange(magneticCourse, PlausibleRange.courseDegrees)
        w.distance = inRange(distance, PlausibleRange.legDistanceNM)
        w.estimatedElapsedTime = inRange(estimatedElapsedTime, FlightDataLimits.routeTimeSeconds)
        w.legEETExtra = inRange(legEETExtra, FlightDataLimits.routeTimeSeconds)
        w.cumulativeEET = inRange(cumulativeEET, FlightDataLimits.routeTimeSeconds)
        return w
    }

    /// Formatted ETO string (e.g., "14:35"), rounded to the nearest minute like the EET beside it.
    var formattedETO: String? {
        guard let eto = estimatedTimeOver else { return nil }
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm"
        return formatter.string(from: eto.addingTimeInterval(30))
    }

    /// Formatted ATO string (e.g., "14:37")
    var formattedATO: String? {
        guard let ato = actualTimeOver else { return nil }
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm"
        return formatter.string(from: ato)
    }

    static func == (lhs: FlightPlanWaypoint, rhs: FlightPlanWaypoint) -> Bool {
        lhs.id == rhs.id
    }
}

// MARK: - Waypoint kind (6.0.1)

/// What a route waypoint is. Stored as its raw value.
enum WaypointPointKind: String, Codable, Sendable {
    case aerodrome, navaid, vrp, user

    /// A kind a newer build adds reads as `.user` here rather than failing the whole plan.
    init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = WaypointPointKind(rawValue: raw) ?? .user
    }
}

// MARK: - Flight Type

/// Type of flight for the flight plan
enum FlightType: String, Codable, CaseIterable, Identifiable {
    case vfr = "VFR"
    case training = "Training"
    case local = "Local"
    case crossCountry = "Cross-Country"
    case checkFlight = "Check Flight"

    var id: String { rawValue }
}

// MARK: - Trip legs and diversions (v5.1)

/// The ground stop in front of a leg that departs from an intermediate aerodrome of a trip.
///
/// Stored on the leg that STARTS there, because that is the leg whose numbers it changes: its
/// estimated departure (the previous leg's arrival plus the time on the ground) and its fuel on board
/// (what is left, unless the pilot refuels).
struct Stopover: Codable, Equatable, Sendable {
    static let defaultGroundMinutes = 30

    /// Minutes on the ground between landing and the next departure.
    var groundMinutes: Int = Stopover.defaultGroundMinutes
    /// Refuel at the stop: the leg departs with the trip's planned fuel on board again, instead of
    /// what the previous leg left in the tanks.
    var refuel: Bool = false

    init(groundMinutes: Int = Stopover.defaultGroundMinutes, refuel: Bool = false) {
        self.groundMinutes = groundMinutes
        self.refuel = refuel
    }

    /// Missing keys take their defaults: the synthesised decoder would reject the whole plan.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        groundMinutes = try c.decodeIfPresent(Int.self, forKey: .groundMinutes) ?? Stopover.defaultGroundMinutes
        refuel = try c.decodeIfPresent(Bool.self, forKey: .refuel) ?? false
    }
}

extension FlightPlan {
    /// A saved route's usual stops, in flying order: its waypoints between the ends that mark one. (6.6.0, t1)
    var usualStops: [(ident: String, stopover: Stopover)] {
        guard waypoints.count > 2 else { return [] }
        return waypoints.dropFirst().dropLast().compactMap { waypoint in
            waypoint.stopover.map { (waypoint.name.trimmingCharacters(in: .whitespaces).uppercased(), $0) }
        }
    }
}

/// An aerodrome the flight is now going to instead of the rest of its route.
///
/// Set in flight by one decision ("Divert"), or after landing when the flight ended somewhere the
/// plan did not. The route itself is never rewritten: it stays as planned so "Resume route" is one
/// tap and the nav log can show what was planned and what was flown.
struct Diversion: Codable, Equatable, Sendable {
    var ident: String
    var name: String
    var latitude: Double
    var longitude: Double
    var elevationFeet: Double?
    /// The aerodrome's contact frequency, when the app knows one ("AFIS 122.050").
    var frequency: String?
    /// When the pilot diverted. Nil when the diversion was only established after landing.
    var startedAt: Date?
    /// The route waypoint that was next when the aircraft left the route. Every waypoint from here
    /// on without an ATO was not flown.
    var leftRouteAt: Int
    /// When the flight landed there. Set at END FLIGHT.
    var landedAt: Date? = nil

    var coordinate: CLLocationCoordinate2D {
        CLLocationCoordinate2D(latitude: latitude, longitude: longitude)
    }
}

/// Where the aircraft is navigating to right now: the next waypoint of the route, or the diversion.
struct NavigationTarget: Equatable {
    let name: String
    let latitude: Double
    let longitude: Double
    let frequency: String?
    let isDiversion: Bool

    var coordinate: CLLocationCoordinate2D {
        CLLocationCoordinate2D(latitude: latitude, longitude: longitude)
    }
}

// MARK: - Flight Plan

/// A complete flight plan with route, fuel, and timing information
struct FlightPlan: Identifiable, Codable, Equatable {
    let id: UUID
    var name: String
    var waypoints: [FlightPlanWaypoint]
    var aircraftTypeId: String
    var aircraftRegistration: String
    var aircraftModelName: String

    // Crew information
    var pilot: String
    var instructor: String?

    // Flight details
    var flightType: FlightType
    var runwayInUse: String?
    var plannedDepartureTime: Date?
    var announcementDate: Date?              // Date de l'annonce
    var announcementTime: Date?              // Heure de l'annonce

    // Fuel planning
    var fuelFlow: Double?                    // L/h
    var tripFuel: Double?                    // Liters
    var reserveFuel: Double?                 // Alternate fuel (liters)
    var additionalFuel: Double?              // 45-minute reserve (liters)
    var extraFuel: Double?                   // Extra fuel (liters)
    var fuelOnBoard: Double?                 // Total FOB (liters)

    // Timing (Hobbs/Tach)
    var blockOff: Date?                      // Block time off
    var timeOff: Date?                       // Takeoff time
    var timeOn: Date?                        // Landing time
    var blockOn: Date?                       // Block time on
    var counterStart: Double?                // Hobbs/Tach start
    var counterStop: Double?                 // Hobbs/Tach stop
    var landingsAtBase: Int?                 // Landings at home airport
    var totalLandings: Int?                  // Total landings

    // Notes
    var remarks: String
    var debriefing: String

    // Metadata
    var createdAt: Date
    var updatedAt: Date

    // ICAO flight plan fields
    var icaoAircraftType: String?        // e.g., "DY20", "P28A"
    var wakeTurbulenceCategory: String?  // "L" (light), "M" (medium), "H" (heavy)
    var equipmentCodes: String?          // e.g., "S" (standard VHF/VOR/ILS)
    var surveillanceCodes: String?       // e.g., "N" (nil) or "S" (Mode S)
    var alternateAerodrome: String?      // ICAO ident of alternate
    var personsOnBoard: Int?             // POB count
    var aircraftColour: String?          // e.g., "WHITE RED"

    // Active flight tracking
    var isActive: Bool
    var currentWaypointIndex: Int
    var chronometerStartTime: Date?
    /// When the pilot activated this plan. Used only to expire an activation that was never flown —
    /// see `FlightPlanManager.activationLifetime`. nil on plans saved before v4.4.0, which are then
    /// never expired: an unknown age is not evidence of staleness. (v4.4.0)
    var activatedAt: Date?

    // Trips and diversions (v5.1). All optional: plans written before 5.1 decode unchanged.

    /// The stop in front of this leg, for a leg that departs from an intermediate aerodrome.
    var stopover: Stopover?
    /// True while `plannedDepartureTime` is an ESTIMATE (the previous leg's arrival plus the time on
    /// the ground) rather than a time the pilot chose. Estimates give the nav log its ETOs; they never
    /// drive a reminder or the "is this today" rule — see `firmDepartureTime`.
    var departureIsEstimate: Bool?
    /// Set when the flight is going somewhere other than the end of its route. See `Diversion`.
    var diversion: Diversion?

    /// The waypoints whose ATO the flight recorded on its own (`catchUpWaypointPassages`), and the
    /// ones the pilot took back from it (UNDO, RESUME LEG). A waypoint taken back never gets a time
    /// from the track again, in flight or at END FLIGHT: only a MARK gives it one. Kept with the plan
    /// so a relaunch in flight remembers them; the next activation clears them. Optional, and nil
    /// when empty: plans written before decode unchanged. (v6.0.1)
    var autoMarkedWaypointIds: Set<UUID>?
    var takenBackWaypointIds: Set<UUID>?

    /// The take-off the ETOs count from once the flight has one, as on a paper nav log (ETO = the
    /// take-off plus the cumulative EET): LINE UP's estimate (the tap plus 2 minutes), then the
    /// take-off found in the track in flight, then the one END FLIGHT measures. Nil until then, and
    /// the ETOs count from `plannedDepartureTime`. (6.1)
    ///
    /// Its own field so that the pilot's planned departure stays what the pilot planned: the plan
    /// editor, the flight's subtitle, the preparation reminder, ICAO Item 13 and the nav log's
    /// departure row keep showing it. Only the ETOs move. Belongs to the flight, like the times over:
    /// `activateFlightPlan` clears it and `copy()` leaves it behind. Optional: plans written before
    /// decode unchanged.
    var etoAnchor: Date?

    // What the times were computed with besides the route (6.1): written by `calculateRouteData`, read
    // by the editor and the nav log to say where the allowances and the speed come from. Optional:
    // plans written before decode with nil and say "+5 / +5", as they were computed.

    /// The departure allowance on the first leg (`legEETExtra` of the departure), and its source.
    var departureAllowance: EETAllowance?
    /// The arrival allowance at the destination (`legEETExtra` of the destination), and its source.
    var arrivalAllowance: EETAllowance?
    /// The aircraft's cruise speed the legs without an airspeed of their own were timed with.
    var plannedCruise: CruiseSpeed?

    /// True once every `plannedGroundSpeed` on the waypoints is one the pilot typed (6.1). Until 6.1
    /// every new waypoint was seeded with the aircraft's 100 kt, so an older plan's 100 is the seed, not
    /// a choice: decoding such a plan clears it, and the leg takes the aircraft's cruise speed like a
    /// new one (`clearingSeededAirspeeds`). Encoded as true; an older build drops the key when it saves
    /// the plan, and reseeds 100 through its waypoint editor, which the next decode clears again.
    var typedAirspeedsOnly: Bool?

    // The route library (on-device review #4). Optional: plans written before decode unchanged.

    /// When the pilot archived this route: out of the Routes list, kept under Archived.
    var archivedAt: Date?
    /// True for the plan a planned flight made for itself (Plan new flight, a trip's legs, Add a
    /// stop): it lives with its flight, not in the Routes list. See `RouteLibrary.isRoute`.
    var flightOwned: Bool?

    init(
        id: UUID = UUID(),
        name: String = "",
        waypoints: [FlightPlanWaypoint] = [],
        aircraftTypeId: String = "WT9",
        aircraftRegistration: String = "F-HVXA",
        aircraftModelName: String = "WT9 Dynamic",
        pilot: String = "",
        instructor: String? = nil,
        flightType: FlightType = .vfr,
        runwayInUse: String? = nil,
        plannedDepartureTime: Date? = nil,
        announcementDate: Date? = nil,
        announcementTime: Date? = nil,
        fuelFlow: Double? = nil,
        tripFuel: Double? = nil,
        reserveFuel: Double? = nil,
        additionalFuel: Double? = nil,
        extraFuel: Double? = nil,
        fuelOnBoard: Double? = nil,
        blockOff: Date? = nil,
        timeOff: Date? = nil,
        timeOn: Date? = nil,
        blockOn: Date? = nil,
        counterStart: Double? = nil,
        counterStop: Double? = nil,
        landingsAtBase: Int? = nil,
        totalLandings: Int? = nil,
        remarks: String = "",
        debriefing: String = "",
        createdAt: Date = Date(),
        updatedAt: Date = Date(),
        icaoAircraftType: String? = nil,
        wakeTurbulenceCategory: String? = nil,
        equipmentCodes: String? = nil,
        surveillanceCodes: String? = nil,
        alternateAerodrome: String? = nil,
        personsOnBoard: Int? = nil,
        aircraftColour: String? = nil,
        isActive: Bool = false,
        currentWaypointIndex: Int = 0,
        chronometerStartTime: Date? = nil,
        activatedAt: Date? = nil
    ) {
        self.id = id
        self.name = name
        self.waypoints = waypoints
        self.aircraftTypeId = aircraftTypeId
        self.aircraftRegistration = aircraftRegistration
        self.aircraftModelName = aircraftModelName
        self.pilot = pilot
        self.instructor = instructor
        self.flightType = flightType
        self.runwayInUse = runwayInUse
        self.plannedDepartureTime = plannedDepartureTime
        self.announcementDate = announcementDate
        self.announcementTime = announcementTime
        self.fuelFlow = fuelFlow
        self.tripFuel = tripFuel
        self.reserveFuel = reserveFuel
        self.additionalFuel = additionalFuel
        self.extraFuel = extraFuel
        self.fuelOnBoard = fuelOnBoard
        self.blockOff = blockOff
        self.timeOff = timeOff
        self.timeOn = timeOn
        self.blockOn = blockOn
        self.counterStart = counterStart
        self.counterStop = counterStop
        self.landingsAtBase = landingsAtBase
        self.totalLandings = totalLandings
        self.remarks = remarks
        self.debriefing = debriefing
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.icaoAircraftType = icaoAircraftType
        self.wakeTurbulenceCategory = wakeTurbulenceCategory
        self.equipmentCodes = equipmentCodes
        self.surveillanceCodes = surveillanceCodes
        self.alternateAerodrome = alternateAerodrome
        self.personsOnBoard = personsOnBoard
        self.aircraftColour = aircraftColour
        self.isActive = isActive
        self.currentWaypointIndex = currentWaypointIndex
        self.chronometerStartTime = chronometerStartTime
        self.activatedAt = activatedAt
        self.typedAirspeedsOnly = true
    }

    // MARK: - Codable Migration

    private enum CodingKeys: String, CodingKey {
        case id, name, waypoints
        case aircraftTypeId, aircraftRegistration, aircraftModelName
        case aircraftType // Legacy key for migration
        case pilot, instructor, flightType, runwayInUse
        case plannedDepartureTime, announcementDate, announcementTime
        case fuelFlow, tripFuel, reserveFuel, additionalFuel, extraFuel, fuelOnBoard
        case blockOff, timeOff, timeOn, blockOn
        case counterStart, counterStop, landingsAtBase, totalLandings
        case remarks, debriefing, createdAt, updatedAt
        case icaoAircraftType, wakeTurbulenceCategory, equipmentCodes, surveillanceCodes
        case alternateAerodrome, personsOnBoard, aircraftColour
        case isActive, currentWaypointIndex, chronometerStartTime, activatedAt
        case stopover, departureIsEstimate, diversion
        case archivedAt, flightOwned
        case autoMarkedWaypointIds, takenBackWaypointIds
        case etoAnchor
        case departureAllowance, arrivalAllowance, plannedCruise, typedAirspeedsOnly
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        // Structurally-required but individually non-essential fields decode with a sensible
        // default rather than dropping the entire plan on one missing key. (ARCH-08 / PERF-26)
        name = try container.decodeIfPresent(String.self, forKey: .name) ?? ""
        waypoints = try container.decode([FlightPlanWaypoint].self, forKey: .waypoints)

        // Migration: try new aircraftTypeId first, fall back to legacy aircraftType enum
        if let typeId = try container.decodeIfPresent(String.self, forKey: .aircraftTypeId) {
            aircraftTypeId = typeId
        } else if let legacyType = try container.decodeIfPresent(AircraftType.self, forKey: .aircraftType) {
            aircraftTypeId = legacyType.rawValue
        } else {
            aircraftTypeId = "WT9"
        }

        aircraftRegistration = try container.decodeIfPresent(String.self, forKey: .aircraftRegistration) ?? "F-HVXA"

        // Migration: aircraftModelName may not exist in old data
        if let modelName = try container.decodeIfPresent(String.self, forKey: .aircraftModelName) {
            aircraftModelName = modelName
        } else if let legacyType = AircraftType(rawValue: aircraftTypeId) {
            aircraftModelName = legacyType.modelName
        } else {
            aircraftModelName = aircraftTypeId
        }

        pilot = try container.decodeIfPresent(String.self, forKey: .pilot) ?? ""
        instructor = try container.decodeIfPresent(String.self, forKey: .instructor)
        flightType = try container.decodeIfPresent(FlightType.self, forKey: .flightType) ?? .vfr
        runwayInUse = try container.decodeIfPresent(String.self, forKey: .runwayInUse)
        plannedDepartureTime = try container.decodeIfPresent(Date.self, forKey: .plannedDepartureTime)
        announcementDate = try container.decodeIfPresent(Date.self, forKey: .announcementDate)
        announcementTime = try container.decodeIfPresent(Date.self, forKey: .announcementTime)
        fuelFlow = try container.decodeIfPresent(Double.self, forKey: .fuelFlow)
        tripFuel = try container.decodeIfPresent(Double.self, forKey: .tripFuel)
        reserveFuel = try container.decodeIfPresent(Double.self, forKey: .reserveFuel)
        additionalFuel = try container.decodeIfPresent(Double.self, forKey: .additionalFuel)
        extraFuel = try container.decodeIfPresent(Double.self, forKey: .extraFuel)
        fuelOnBoard = try container.decodeIfPresent(Double.self, forKey: .fuelOnBoard)
        blockOff = try container.decodeIfPresent(Date.self, forKey: .blockOff)
        timeOff = try container.decodeIfPresent(Date.self, forKey: .timeOff)
        timeOn = try container.decodeIfPresent(Date.self, forKey: .timeOn)
        blockOn = try container.decodeIfPresent(Date.self, forKey: .blockOn)
        counterStart = try container.decodeIfPresent(Double.self, forKey: .counterStart)
        counterStop = try container.decodeIfPresent(Double.self, forKey: .counterStop)
        landingsAtBase = try container.decodeIfPresent(Int.self, forKey: .landingsAtBase)
        totalLandings = try container.decodeIfPresent(Int.self, forKey: .totalLandings)
        remarks = try container.decodeIfPresent(String.self, forKey: .remarks) ?? ""
        debriefing = try container.decodeIfPresent(String.self, forKey: .debriefing) ?? ""
        createdAt = try container.decode(Date.self, forKey: .createdAt)
        updatedAt = try container.decode(Date.self, forKey: .updatedAt)
        icaoAircraftType = try container.decodeIfPresent(String.self, forKey: .icaoAircraftType)
        wakeTurbulenceCategory = try container.decodeIfPresent(String.self, forKey: .wakeTurbulenceCategory)
        equipmentCodes = try container.decodeIfPresent(String.self, forKey: .equipmentCodes)
        surveillanceCodes = try container.decodeIfPresent(String.self, forKey: .surveillanceCodes)
        alternateAerodrome = try container.decodeIfPresent(String.self, forKey: .alternateAerodrome)
        personsOnBoard = try container.decodeIfPresent(Int.self, forKey: .personsOnBoard)
        aircraftColour = try container.decodeIfPresent(String.self, forKey: .aircraftColour)
        isActive = try container.decodeIfPresent(Bool.self, forKey: .isActive) ?? false
        currentWaypointIndex = try container.decodeIfPresent(Int.self, forKey: .currentWaypointIndex) ?? 0
        chronometerStartTime = try container.decodeIfPresent(Date.self, forKey: .chronometerStartTime)
        activatedAt = try container.decodeIfPresent(Date.self, forKey: .activatedAt)
        stopover = try container.decodeIfPresent(Stopover.self, forKey: .stopover)
        departureIsEstimate = try container.decodeIfPresent(Bool.self, forKey: .departureIsEstimate)
        diversion = try container.decodeIfPresent(Diversion.self, forKey: .diversion)
        archivedAt = try container.decodeIfPresent(Date.self, forKey: .archivedAt)
        flightOwned = try container.decodeIfPresent(Bool.self, forKey: .flightOwned)
        autoMarkedWaypointIds = try container.decodeIfPresent(Set<UUID>.self, forKey: .autoMarkedWaypointIds)
        takenBackWaypointIds = try container.decodeIfPresent(Set<UUID>.self, forKey: .takenBackWaypointIds)
        etoAnchor = try container.decodeIfPresent(Date.self, forKey: .etoAnchor)
        // `try?`: a value this build can't read costs the note of where a number came from, never the plan.
        departureAllowance = try? container.decodeIfPresent(EETAllowance.self, forKey: .departureAllowance)
        arrivalAllowance = try? container.decodeIfPresent(EETAllowance.self, forKey: .arrivalAllowance)
        plannedCruise = try? container.decodeIfPresent(CruiseSpeed.self, forKey: .plannedCruise)
        typedAirspeedsOnly = true
        if (try? container.decodeIfPresent(Bool.self, forKey: .typedAirspeedsOnly)) != true {
            waypoints = FlightPlan.clearingSeededAirspeeds(waypoints)
        }
    }

    /// The airspeed every waypoint was seeded with until 6.1, whatever the aircraft.
    static let legacySeededAirspeed = 100

    /// The waypoints of a plan saved before 6.1 without the seeded 100 kt: that leg is timed with the
    /// aircraft's cruise speed now. Any other figure is the pilot's and stays.
    static func clearingSeededAirspeeds(_ waypoints: [FlightPlanWaypoint]) -> [FlightPlanWaypoint] {
        waypoints.map { waypoint in
            var cleared = waypoint
            if cleared.plannedGroundSpeed == legacySeededAirspeed { cleared.plannedGroundSpeed = nil }
            return cleared
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(name, forKey: .name)
        try container.encode(waypoints, forKey: .waypoints)
        try container.encode(aircraftTypeId, forKey: .aircraftTypeId)
        try container.encode(aircraftRegistration, forKey: .aircraftRegistration)
        try container.encode(aircraftModelName, forKey: .aircraftModelName)
        try container.encode(pilot, forKey: .pilot)
        try container.encodeIfPresent(instructor, forKey: .instructor)
        try container.encode(flightType, forKey: .flightType)
        try container.encodeIfPresent(runwayInUse, forKey: .runwayInUse)
        try container.encodeIfPresent(plannedDepartureTime, forKey: .plannedDepartureTime)
        try container.encodeIfPresent(announcementDate, forKey: .announcementDate)
        try container.encodeIfPresent(announcementTime, forKey: .announcementTime)
        try container.encodeIfPresent(fuelFlow, forKey: .fuelFlow)
        try container.encodeIfPresent(tripFuel, forKey: .tripFuel)
        try container.encodeIfPresent(reserveFuel, forKey: .reserveFuel)
        try container.encodeIfPresent(additionalFuel, forKey: .additionalFuel)
        try container.encodeIfPresent(extraFuel, forKey: .extraFuel)
        try container.encodeIfPresent(fuelOnBoard, forKey: .fuelOnBoard)
        try container.encodeIfPresent(blockOff, forKey: .blockOff)
        try container.encodeIfPresent(timeOff, forKey: .timeOff)
        try container.encodeIfPresent(timeOn, forKey: .timeOn)
        try container.encodeIfPresent(blockOn, forKey: .blockOn)
        try container.encodeIfPresent(counterStart, forKey: .counterStart)
        try container.encodeIfPresent(counterStop, forKey: .counterStop)
        try container.encodeIfPresent(landingsAtBase, forKey: .landingsAtBase)
        try container.encodeIfPresent(totalLandings, forKey: .totalLandings)
        try container.encode(remarks, forKey: .remarks)
        try container.encode(debriefing, forKey: .debriefing)
        try container.encode(createdAt, forKey: .createdAt)
        try container.encode(updatedAt, forKey: .updatedAt)
        try container.encodeIfPresent(icaoAircraftType, forKey: .icaoAircraftType)
        try container.encodeIfPresent(wakeTurbulenceCategory, forKey: .wakeTurbulenceCategory)
        try container.encodeIfPresent(equipmentCodes, forKey: .equipmentCodes)
        try container.encodeIfPresent(surveillanceCodes, forKey: .surveillanceCodes)
        try container.encodeIfPresent(alternateAerodrome, forKey: .alternateAerodrome)
        try container.encodeIfPresent(personsOnBoard, forKey: .personsOnBoard)
        try container.encodeIfPresent(aircraftColour, forKey: .aircraftColour)
        try container.encode(isActive, forKey: .isActive)
        try container.encode(currentWaypointIndex, forKey: .currentWaypointIndex)
        try container.encodeIfPresent(chronometerStartTime, forKey: .chronometerStartTime)
        try container.encodeIfPresent(activatedAt, forKey: .activatedAt)
        try container.encodeIfPresent(stopover, forKey: .stopover)
        try container.encodeIfPresent(departureIsEstimate, forKey: .departureIsEstimate)
        try container.encodeIfPresent(diversion, forKey: .diversion)
        try container.encodeIfPresent(archivedAt, forKey: .archivedAt)
        try container.encodeIfPresent(flightOwned, forKey: .flightOwned)
        try container.encodeIfPresent(autoMarkedWaypointIds, forKey: .autoMarkedWaypointIds)
        try container.encodeIfPresent(takenBackWaypointIds, forKey: .takenBackWaypointIds)
        try container.encodeIfPresent(etoAnchor, forKey: .etoAnchor)
        try container.encodeIfPresent(departureAllowance, forKey: .departureAllowance)
        try container.encodeIfPresent(arrivalAllowance, forKey: .arrivalAllowance)
        try container.encodeIfPresent(plannedCruise, forKey: .plannedCruise)
        try container.encode(true, forKey: .typedAirspeedsOnly)
    }

    /// The flight's own marks among the waypoints at `indices` become the pilot's: taken back, left to
    /// MARK. Their times are the caller's to clear. (v6.0.1)
    mutating func takeBackAutoMarks<S: Sequence>(at indices: S) where S.Element == Int {
        let ids = Set(indices.compactMap { waypoints.indices.contains($0) ? waypoints[$0].id : nil })
            .intersection(autoMarkedWaypointIds ?? [])
        guard !ids.isEmpty else { return }
        let stillAutomatic = (autoMarkedWaypointIds ?? []).subtracting(ids)
        autoMarkedWaypointIds = stillAutomatic.isEmpty ? nil : stillAutomatic
        takenBackWaypointIds = (takenBackWaypointIds ?? []).union(ids)
    }

    /// The same plan under a new identity: everything the pilot planned, nothing about a flight.
    ///
    /// `id` is a `let`, so a copy is a new value built field by field. Keeping that list in one place
    /// is what stops a new field from being silently dropped by one of the places that copy plans.
    func copy(id: UUID = UUID()) -> FlightPlan {
        var plan = FlightPlan(
            id: id, name: name, waypoints: waypoints,
            aircraftTypeId: aircraftTypeId, aircraftRegistration: aircraftRegistration,
            aircraftModelName: aircraftModelName, pilot: pilot, instructor: instructor,
            flightType: flightType, runwayInUse: runwayInUse, plannedDepartureTime: plannedDepartureTime,
            announcementDate: announcementDate, announcementTime: announcementTime,
            fuelFlow: fuelFlow, tripFuel: tripFuel, reserveFuel: reserveFuel,
            additionalFuel: additionalFuel, extraFuel: extraFuel, fuelOnBoard: fuelOnBoard,
            remarks: remarks,
            icaoAircraftType: icaoAircraftType, wakeTurbulenceCategory: wakeTurbulenceCategory,
            equipmentCodes: equipmentCodes, surveillanceCodes: surveillanceCodes,
            alternateAerodrome: alternateAerodrome, personsOnBoard: personsOnBoard,
            aircraftColour: aircraftColour
        )
        plan.stopover = stopover
        plan.departureIsEstimate = departureIsEstimate
        // What the copied leg times were computed with. (6.1)
        plan.departureAllowance = departureAllowance
        plan.arrivalAllowance = arrivalAllowance
        plan.plannedCruise = plannedCruise
        // A leg split off a flight's plan is that flight's too. Archiving isn't copied: a copy is
        // something new the pilot is about to use.
        plan.flightOwned = flightOwned
        return plan
    }

    /// The departure time the pilot actually chose. Nil for an estimate, so an estimated departure
    /// can print ETOs without arming a preparation reminder or making a leg "today's flight".
    var firmDepartureTime: Date? {
        departureIsEstimate == true ? nil : plannedDepartureTime
    }

    /// What the aircraft is navigating to: the diversion when there is one, else the next waypoint.
    /// Everything that points somewhere in flight (map line, glance bar, HUD, Watch, Live Activity)
    /// reads this rather than `nextWaypoint`, so a diversion moves all of them at once.
    var navigationTarget: NavigationTarget? {
        if let diversion {
            return NavigationTarget(name: diversion.ident, latitude: diversion.latitude,
                                    longitude: diversion.longitude, frequency: diversion.frequency,
                                    isDiversion: true)
        }
        guard let next = nextWaypoint else { return nil }
        return NavigationTarget(name: next.name, latitude: next.latitude, longitude: next.longitude,
                                frequency: next.frequency, isDiversion: false)
    }

    // MARK: - Computed Properties

    /// Total route distance in nautical miles
    var totalDistance: Double {
        waypoints.compactMap { $0.distance }.reduce(0, +)
    }

    /// Total estimated elapsed time (cumulative EET to final waypoint)
    var totalEET: TimeInterval {
        guard let lastWaypoint = waypoints.last,
              let cumulativeEET = lastWaypoint.cumulativeEET else {
            return 0
        }
        return cumulativeEET
    }

    /// Formatted total EET
    var formattedTotalEET: String {
        let seconds = totalEET.safeInt(or: 0)
        return String(format: "%d:%02d", seconds / 3600, (seconds % 3600) / 60)
    }

    /// Fuel required (trip + reserve + additional + extra)
    var fuelRequired: Double? {
        guard let trip = tripFuel else { return nil }
        let reserve = reserveFuel ?? 0
        let extra = extraFuel ?? 0
        return trip + reserve + finalReserveFuel + extra
    }

    /// The fuel flow the plan computes with: the pilot's, or the aircraft type's default.
    var effectiveFuelFlow: Double { fuelFlow ?? FlightPlan.defaultFuelFlow(for: aircraftTypeId) }

    /// The 45-minute final reserve counted in `fuelRequired`: the pilot's figure, or 45 minutes at
    /// the fuel flow when none is set.
    ///
    /// A stored 0 counts as "not set", as the editor has always DISPLAYED it: the field showed 15.0
    /// while Required counted 0 for it, so Required read 15 L short of the sum on screen.
    /// (on-device review #4)
    var finalReserveFuel: Double {
        if let additional = additionalFuel, additional > 0 { return additional }
        return effectiveFuelFlow * 0.75
    }

    /// Endurance in hours based on FOB (or fuel required if FOB not set) and fuel flow
    var endurance: Double? {
        guard let flow = fuelFlow, flow > 0 else { return nil }
        // Use FOB if set, otherwise fall back to fuel required
        let fuel = fuelOnBoard ?? fuelRequired
        guard let fuelAmount = fuel, fuelAmount > 0 else { return nil }
        return fuelAmount / flow
    }

    /// Formatted endurance string
    var formattedEndurance: String? {
        // A fuel flow of 1e-300 passes the fuel-flow bound and makes the endurance 1e303 hours.
        guard let endurance = endurance, let hours = endurance.safeInt else { return nil }
        let minutes = Int((endurance - Double(hours)) * 60)
        return String(format: "%d:%02d", hours, minutes)
    }

    /// Default fuel flow based on aircraft type ID
    static func defaultFuelFlow(for aircraftTypeId: String) -> Double {
        switch aircraftTypeId {
        case "WT9": return 20.0  // L/h
        default: return 25.0  // L/h - reasonable default
        }
    }

    // MARK: - Cruise speed and allowances (6.1)

    /// What a plan's times are computed with besides the route: the aircraft's cruise speed and the two
    /// allowances.
    struct PlanningCalibration: Equatable {
        var cruise: CruiseSpeed
        var departureAllowance: EETAllowance
        var arrivalAllowance: EETAllowance

        /// What every plan used before 6.1, and what a plan uses with no provider (the tests): 100 kt,
        /// 5 minutes at each end.
        static func standard(for plan: FlightPlan) -> PlanningCalibration {
            PlanningCalibration(cruise: .standard,
                                departureAllowance: .standard(at: plan.departureAerodromeIdent),
                                arrivalAllowance: .standard(at: plan.destinationAerodromeIdent))
        }
    }

    /// App-injected: the aircraft's cruise speed (the pilot's, learned, its data, 100 kt) and the
    /// allowances learned at the plan's two aerodromes (`EETCalibrationStore`). Set at launch; nil in
    /// the tests, which then compute with `PlanningCalibration.standard`.
    static var planningCalibrationProvider: ((FlightPlan) -> PlanningCalibration)?

    /// What the plan's times are computed with now.
    var planningCalibration: PlanningCalibration {
        FlightPlan.planningCalibrationProvider?(self) ?? .standard(for: self)
    }

    /// Whether the times stored were computed with something else than what the plan would use now
    /// (another flight taught something, the pilot set a cruise speed). A plan saved before 6.1 counts.
    var planningCalibrationIsStale: Bool {
        let now = planningCalibration
        return departureAllowance != now.departureAllowance || arrivalAllowance != now.arrivalAllowance
            || plannedCruise != now.cruise
    }

    /// The departure aerodrome's ident, when the route starts at one: the code it was picked by, else
    /// a name that is an ICAO code.
    var departureAerodromeIdent: String? { waypoints.first.flatMap(FlightPlan.aerodromeIdent) }

    /// The destination's, by the same rule.
    var destinationAerodromeIdent: String? {
        waypoints.count >= 2 ? waypoints.last.flatMap(FlightPlan.aerodromeIdent) : nil
    }

    static func aerodromeIdent(_ waypoint: FlightPlanWaypoint) -> String? {
        if waypoint.pointKind == .aerodrome, let code = EETCalibration.aerodromeKey(waypoint.sourceId) { return code }
        let name = waypoint.name.trimmingCharacters(in: .whitespaces).uppercased()
        return ICAONaming.isICAO(name) ? name : nil
    }

    /// The level a leg is cruised at: the higher of its two ends (a route starts and ends at field
    /// elevation, and the climb and the descent are the allowances' part), the reference 5,000 ft when
    /// neither has an altitude.
    func cruiseAltitude(ofLegFrom index: Int) -> Double {
        let ends = [index, index + 1].compactMap { waypoints.indices.contains($0) ? waypoints[$0].altitude : nil }
            .filter(\.isFinite)
        return ends.max() ?? CruiseSpeedModel.referenceAltitudeFt
    }

    /// The true airspeed the leg LEAVING waypoint `index` is timed with: the airspeed the pilot typed on
    /// it, else the aircraft's cruise speed at the leg's level.
    func plannedAirspeed(ofLegFrom index: Int, cruise: CruiseSpeed? = nil) -> Int {
        if waypoints.indices.contains(index), let typed = waypoints[index].plannedGroundSpeed { return typed }
        return cruiseAirspeed(ofLegFrom: index, cruise: cruise)
    }

    /// The aircraft's cruise speed as a true airspeed at the level of the leg LEAVING waypoint `index`,
    /// whatever the pilot typed on it.
    func cruiseAirspeed(ofLegFrom index: Int, cruise: CruiseSpeed? = nil) -> Int {
        let tas = (cruise ?? planningCalibration.cruise).trueAirspeed(atAltitudeFt: cruiseAltitude(ofLegFrom: index))
        return tas.safeRoundedInt(or: Int(CruiseSpeedModel.standardKIAS))
    }

    /// The level the flight is planned at: the first en-route altitude, else the reference level.
    var plannedCruiseAltitude: Double {
        waypoints.dropFirst().dropLast().compactMap(\.altitude).first(where: \.isFinite)
            ?? CruiseSpeedModel.referenceAltitudeFt
    }

    /// The true airspeed at the planned cruise level: what the flight is filed with (ICAO Item 15), and
    /// what a guide to a leg's time (a stop, a diversion) is worked out with. The first airspeed the
    /// pilot typed on a leg wins, as it always did for Item 15.
    var cruiseTrueAirspeed: Int {
        if let typed = waypoints.compactMap(\.plannedGroundSpeed).first { return typed }
        return planningCalibration.cruise.trueAirspeed(atAltitudeFt: plannedCruiseAltitude)
            .safeRoundedInt(or: Int(CruiseSpeedModel.standardKIAS))
    }

    /// Take-off to over the destination: the total EET without the arrival allowance. What ICAO Item 16
    /// asks for a VFR flight (the landing is after it), where the plan's own total runs to the landing.
    var eetToDestination: TimeInterval {
        max(0, totalEET - (waypoints.count >= 2 ? (waypoints.last?.legEETExtra ?? 0) : 0))
    }

    /// Next waypoint (if any remain)
    var nextWaypoint: FlightPlanWaypoint? {
        guard currentWaypointIndex < waypoints.count else { return nil }
        return waypoints[currentWaypointIndex]
    }

    /// Previous waypoint (if any)
    var previousWaypoint: FlightPlanWaypoint? {
        guard currentWaypointIndex > 0 else { return nil }
        return waypoints[currentWaypointIndex - 1]
    }

    /// Progress through waypoints (0.0 to 1.0)
    var progress: Double {
        guard !waypoints.isEmpty else { return 0 }
        return Double(currentWaypointIndex) / Double(waypoints.count)
    }

    static func == (lhs: FlightPlan, rhs: FlightPlan) -> Bool {
        lhs.id == rhs.id
    }

    // MARK: - Route Calculations

    /// Fallback magnetic declination (°E) for true↔magnetic course when no navaid is near. Switzerland
    /// ≈ 2°E; superseded per-leg by `magneticDeclinationProvider` once navaid data is downloaded.
    static let defaultMagneticDeclination = 2.0

    /// App-injected per-location declination lookup (set at launch from the OpenAIP navaid data). Returns
    /// the nearest navaid's `magneticDeclination`, or the fallback when unset / nothing in range. (v4.1.0)
    static var magneticDeclinationProvider: ((CLLocationCoordinate2D) -> Double)?

    /// App-injected winds-aloft lookup for a position, a planned altitude (feet AMSL) and the time the
    /// leg will be flown (nil: not known, a route with no date), set at launch from
    /// `WindsAloftService`. Returns the forecast for the hour the leg is flown when it has one, else
    /// the current hour's (unless that hour is already past), or nil when no forecast has been fetched
    /// for that area yet: leg timing then falls back to the wind the leg was planned with, if any, and
    /// to zero wind otherwise. (6.1: the time)
    ///
    /// This is a PLANNING input, deliberately: a forecast wind aloft is the right tool for computing
    /// a leg's ground speed and ETA on the ground beforehand, and the wrong tool for anything
    /// resembling a live instrument. (See `WindDataService` for the separate surface-wind briefing
    /// input, and `SpeedIndicatorView.annunciationState` for why the in-flight readout is ground
    /// speed only.)
    static var windsAloftProvider: ((CLLocationCoordinate2D, Double, Date?) -> WindAloft?)?

    /// Forecast wind at a point and level.
    struct WindAloft: Equatable {
        /// Direction the wind blows FROM, in degrees TRUE (as forecasts and METARs give it).
        let directionDegTrue: Double
        let speedKt: Double
        /// For a forecast, the hour it is valid for. Nil for a wind the pilot typed. (6.1)
        var validAt: Date? = nil
    }

    /// The wind to plan a leg with, in precedence order:
    ///
    ///   1. the wind the PILOT entered on the waypoint (`windDirection` / `windSpeed`) — these have
    ///      been editable in `WaypointEditorSheet` all along but were never read by leg timing, so
    ///      entering a wind changed nothing. They are authoritative when present: a pilot copying
    ///      winds from a briefing outranks a model forecast.
    ///   2. the forecast for the leg (`forecastWind`): at `coordinate` (the leg's midpoint), for the
    ///      hour it is flown (`flownAt`), at the level it is flown at: the waypoint's altitude and
    ///      `toAltitudeFt`, the next waypoint's (6.1).
    ///   3. the forecast the leg was last computed with (`planningWind`), when no forecast can be had
    ///      now: the cache is keyed by the hour and lives in memory, so a recompute at another hour or
    ///      after a relaunch found nothing and quietly timed every leg at zero wind (the 23 Sep plan
    ///      had GS 100 on all 25 legs after LINE UP; its nav log printed before the flight had 96 and
    ///      108). A stored PILOT wind is not reused: if the waypoint no longer has one, the pilot took
    ///      it off. (6.1)
    ///   4. nothing — the caller falls back to the zero-wind assumption.
    ///
    /// `readingForecasts: false` skips 2: the winds the plan already carries, and nothing else.
    static func legPlanningWind(for waypoint: FlightPlanWaypoint, at coordinate: CLLocationCoordinate2D,
                                toAltitudeFt: Double? = nil, flownAt: Date? = nil,
                                readingForecasts: Bool = true) -> FlightPlanWaypoint.PlanningWind? {
        if let direction = waypoint.windDirection, let speed = waypoint.windSpeed,
           direction.isFinite, speed.isFinite, speed >= 0 {
            return .init(directionDegTrue: direction, speedKt: speed, source: .pilot, validAt: nil)
        }
        if readingForecasts,
           let forecast = forecastWind(at: coordinate, fromAltitudeFt: waypoint.altitude,
                                       toAltitudeFt: toAltitudeFt, flownAt: flownAt) {
            return .init(directionDegTrue: forecast.directionDegTrue, speedKt: forecast.speedKt,
                         source: .forecast, validAt: forecast.validAt)
        }
        if let stored = waypoint.planningWind, stored.source == .forecast,
           stored.directionDegTrue.isFinite, stored.speedKt.isFinite, stored.speedKt >= 0 {
            return stored
        }
        return nil
    }

    /// The forecast wind a leg is flown in: the wind at the level it is flown at. (6.1)
    ///
    /// A level leg is flown at its level: the wind there. A leg whose ends are at different altitudes
    /// is flown from one to the other (the route profile is a straight line between them), so its wind
    /// is the VECTOR average of the winds at the two altitudes: east and north components averaged,
    /// never the directions (the mean of 350° and 010° is 360°, not 180°). Both are read at the same
    /// place and time, the leg's midpoint when it is flown, which is what the caller passes.
    ///
    /// Until 6.1 a leg took the wind at its FIRST waypoint's altitude, at that waypoint: the first leg
    /// out of a departure at field elevation got the surface wind for a climb to cruise, and every
    /// leg after a level change got the previous leg's level (the SkyDemon import and the nav log put
    /// a leg's level on the waypoint where it ends).
    ///
    /// A waypoint without an altitude takes the other end's; with neither, the surface (0 ft), as
    /// before.
    static func forecastWind(at coordinate: CLLocationCoordinate2D, fromAltitudeFt: Double?, toAltitudeFt: Double?,
                             flownAt: Date?) -> WindAloft? {
        guard let provider = windsAloftProvider else { return nil }
        let from = fromAltitudeFt ?? toAltitudeFt ?? 0
        let to = toAltitudeFt ?? from
        let atFrom = provider(coordinate, from, flownAt)
        guard to != from else { return atFrom }
        let atTo = provider(coordinate, to, flownAt)
        switch (atFrom, atTo) {
        case let (a?, b?): return vectorMean(a, b)
        case let (a?, nil): return a
        case let (nil, b?): return b
        default: return nil
        }
    }

    /// The mean of two winds as vectors. Direction FROM, degrees true, as the winds themselves. (6.1)
    static func vectorMean(_ a: WindAloft, _ b: WindAloft) -> WindAloft {
        // The air moves TOWARD the direction plus 180°: its east and north components.
        func components(_ wind: WindAloft) -> (east: Double, north: Double) {
            let toward = (wind.directionDegTrue + 180) * .pi / 180
            return (wind.speedKt * sin(toward), wind.speedKt * cos(toward))
        }
        let (ae, an) = components(a), (be, bn) = components(b)
        let east = (ae + be) / 2, north = (an + bn) / 2
        let speed = hypot(east, north)
        // Calm: no direction to speak of; keep the first one's rather than invent 000.
        guard speed > 1e-9 else { return WindAloft(directionDegTrue: a.directionDegTrue, speedKt: 0, validAt: a.validAt) }
        let from = (atan2(east, north) * 180 / .pi + 180).truncatingRemainder(dividingBy: 360)
        return WindAloft(directionDegTrue: from < 0 ? from + 360 : from, speedKt: speed, validAt: a.validAt ?? b.validAt)
    }

    /// Halfway along the great circle from `a` to `b`.
    static func midpoint(_ a: CLLocationCoordinate2D, _ b: CLLocationCoordinate2D) -> CLLocationCoordinate2D {
        let lat1 = a.latitude * .pi / 180, lat2 = b.latitude * .pi / 180
        let lon1 = a.longitude * .pi / 180, dLon = (b.longitude - a.longitude) * .pi / 180
        let bx = cos(lat2) * cos(dLon), by = cos(lat2) * sin(dLon)
        let lat = atan2(sin(lat1) + sin(lat2), sqrt((cos(lat1) + bx) * (cos(lat1) + bx) + by * by))
        let lon = (lon1 + atan2(by, cos(lat1) + bx)) * 180 / .pi
        return CLLocationCoordinate2D(latitude: lat * 180 / .pi,
                                      longitude: (lon + 540).truncatingRemainder(dividingBy: 360) - 180)
    }

    /// `legPlanningWind` without its source: the wind alone.
    static func legWind(for waypoint: FlightPlanWaypoint, at coordinate: CLLocationCoordinate2D,
                        flownAt: Date? = nil) -> WindAloft? {
        legPlanningWind(for: waypoint, at: coordinate, flownAt: flownAt)?.wind
    }

    /// Solve the wind triangle for the ground speed actually achievable along a track.
    ///
    /// Given a true airspeed and the true course to be made good, the aircraft must crab into the
    /// wind; the resulting ground speed is `TAS·cos(WCA) − WS·cos(α)`, where `α` is the angle
    /// between the wind and the course and `WCA = asin(WS·sin(α) / TAS)`.
    ///
    /// Returns nil when the wind is too strong to hold the course at all — `|WS·sin(α)| > TAS` means
    /// no heading exists that makes the track good, so the honest answer is "this leg is not
    /// flyable at this speed", not a silently clamped number. Also returns nil for a non-positive or
    /// non-finite TAS.
    static func windCorrectedGroundSpeed(trueAirspeedKt: Double,
                                         trueCourseDeg: Double,
                                         wind: WindAloft) -> Double? {
        guard trueAirspeedKt.isFinite, trueAirspeedKt > 0,
              trueCourseDeg.isFinite, wind.speedKt.isFinite, wind.directionDegTrue.isFinite,
              wind.speedKt >= 0 else { return nil }

        let alpha = (wind.directionDegTrue - trueCourseDeg) * .pi / 180
        let crossWind = wind.speedKt * sin(alpha)
        guard abs(crossWind) <= trueAirspeedKt else { return nil }

        let windCorrectionAngle = asin(crossWind / trueAirspeedKt)
        let groundSpeed = trueAirspeedKt * cos(windCorrectionAngle) - wind.speedKt * cos(alpha)

        // A tailwind stronger than TAS on a reciprocal course can still yield a positive GS; a
        // negative result means the aircraft is being pushed backwards along the track, which is
        // not a flyable leg either.
        guard groundSpeed.isFinite, groundSpeed > 0 else { return nil }
        return groundSpeed
    }

    /// Everything the timing of one leg is computed from. `calculateRouteData` stores the results on
    /// the waypoints, the wind included (`planningWind`), and the printed nav log reads them back
    /// (`plannedLeg(from:)`), so its Wind and GS columns show exactly what the EET beside them was
    /// computed with, whenever it is printed.
    struct LegPlanning: Equatable {
        let distanceNM: Double
        let trueCourse: Double
        let magneticCourse: Double
        /// The planned true airspeed: the pilot's (`plannedGroundSpeed`), or the aircraft's cruise
        /// speed at the leg's level (`plannedAirspeed(ofLegFrom:)`).
        let airspeedKt: Int
        /// The wind the ground speed was corrected for, and where it came from. Nil when no wind is
        /// known, or when the wind made the leg unflyable at that airspeed and timing fell back to
        /// the airspeed.
        let planningWind: FlightPlanWaypoint.PlanningWind?
        let groundSpeedKt: Int

        var wind: WindAloft? { planningWind?.wind }

        var legSeconds: TimeInterval {
            groundSpeedKt > 0 ? distanceNM / Double(groundSpeedKt) * 3600 : 0
        }
    }

    /// Course, distance, wind and ground speed for the leg LEAVING the waypoint at `index`, or nil
    /// for the last waypoint and out-of-range indices.
    ///
    /// The leg's planned AIRSPEED (the pilot's `plannedGroundSpeed`, else the aircraft's cruise speed
    /// at the leg's level, 6.1) is corrected for wind to get the ground speed timing actually needs.
    /// Dividing distance by it directly silently assumed zero wind on every leg, which is exactly the
    /// error a flight plan exists to avoid. On a 100 kt aircraft a 20 kt wind moves a leg's ETA by ±20%.
    ///
    /// Falls back to the raw value when no wind is known, or when the wind makes the leg unflyable at
    /// that airspeed, rather than inventing a number.
    ///
    /// `flownAt`: when the leg starts, for the forecast hour (`windsAloftProvider`). `cruise`: the
    /// aircraft's cruise speed, when the caller already has it (`calculateRouteData` asks once).
    func legPlanning(from index: Int, flownAt: Date? = nil, readingForecasts: Bool = true,
                     cruise: CruiseSpeed? = nil) -> LegPlanning? {
        guard index >= 0, index < waypoints.count - 1 else { return nil }
        let from = waypoints[index].coordinate
        let to = waypoints[index + 1].coordinate
        let distanceNM = CLLocation(latitude: from.latitude, longitude: from.longitude)
            .distance(from: CLLocation(latitude: to.latitude, longitude: to.longitude)) / 1852.0
        let trueCourse = from.bearing(to: to)
        // Per-leg declination from the nearest navaid (v4.1.0), falling back to the Switzerland
        // constant when no navaid data is near.
        let declination = FlightPlan.magneticDeclinationProvider?(from) ?? FlightPlan.defaultMagneticDeclination
        let magneticCourse = (trueCourse - declination + 360).truncatingRemainder(dividingBy: 360)

        let airspeed = plannedAirspeed(ofLegFrom: index, cruise: cruise)
        // The wind at the level the leg is flown at (`forecastWind`), read at its midpoint, when the
        // aircraft gets there: half the leg later at the planned airspeed (the ground speed is what is
        // being computed). (6.1)
        let halfway = flownAt.map { $0.addingTimeInterval(distanceNM / Double(max(1, airspeed)) * 1800) }
        let wind = FlightPlan.legPlanningWind(for: waypoints[index], at: FlightPlan.midpoint(from, to),
                                              toAltitudeFt: waypoints[index + 1].altitude, flownAt: halfway,
                                              readingForecasts: readingForecasts)
        let corrected = wind.flatMap {
            FlightPlan.windCorrectedGroundSpeed(trueAirspeedKt: Double(airspeed), trueCourseDeg: trueCourse, wind: $0.wind)
        }
        // `safeRoundedInt`: an airspeed near Int.max from a shared route made the corrected ground
        // speed 9.2e18, and `Int(_:)` trapped. Airspeeds are bounded on ingest now. (S9-07)
        let correctedKt = corrected.flatMap { $0.safeRoundedInt() }
        return LegPlanning(distanceNM: distanceNM, trueCourse: trueCourse, magneticCourse: magneticCourse,
                           airspeedKt: airspeed, planningWind: correctedKt == nil ? nil : wind,
                           groundSpeedKt: correctedKt ?? airspeed)
    }

    /// The wind and ground speed the leg LEAVING the waypoint at `index` was planned with, read from
    /// what the plan stores and never from a forecast: what the nav log prints beside the leg's EET,
    /// whenever it is printed. Nil for the last waypoint and out-of-range indices. (6.1)
    ///
    /// The ground speed is the one the stored EET was computed with (distance over EET), so it is
    /// right for a plan saved by any build. The wind is the stored planning wind; a plan saved before
    /// 6.1 has none, and shows the pilot's own wind if the waypoint has one, else no wind (the EET
    /// beside it may still have used a forecast: which one is not known any more).
    ///
    /// The export used to recompute the route with the forecast cached at export time instead, so a
    /// nav log printed after the flight showed that day's winds beside another day's plan (the 23 Sep
    /// "after" nav log, exported on 25 Sep, printed 25 Sep's winds).
    func plannedLeg(from index: Int) -> (wind: WindAloft?, groundSpeedKt: Int)? {
        guard index >= 0, index < waypoints.count - 1 else { return nil }
        let waypoint = waypoints[index]
        var groundSpeed = plannedAirspeed(ofLegFrom: index, cruise: plannedCruise)
        if let distance = waypoint.distance, let seconds = waypoint.estimatedElapsedTime,
           distance > 0, seconds > 0, let kt = (distance / seconds * 3600).safeRoundedInt(), kt > 0 {
            groundSpeed = kt
        }
        let wind: WindAloft?
        if let stored = waypoint.planningWind {
            wind = stored.wind
        } else if let direction = waypoint.windDirection, let speed = waypoint.windSpeed,
                  direction.isFinite, speed.isFinite, speed >= 0 {
            wind = WindAloft(directionDegTrue: direction, speedKt: speed)
        } else {
            wind = nil
        }
        return (wind, groundSpeed)
    }

    /// Calculate magnetic course and distance between consecutive waypoints
    ///
    /// `readingForecasts: false` computes with the winds the plan already carries (the pilot's, and
    /// those the legs were planned with) and asks for no forecast. (6.1)
    mutating func calculateRouteData(readingForecasts: Bool = true) {
        guard waypoints.count >= 2 else { return }

        // The aircraft's cruise speed and the minutes added at each end: learned from the pilot's
        // flights at these two aerodromes, 5 and 5 until there are enough of them (6.1). Kept with the
        // plan, so the editor and the nav log can say where they come from.
        let calibration = planningCalibration
        departureAllowance = calibration.departureAllowance
        arrivalAllowance = calibration.arrivalAllowance
        plannedCruise = calibration.cruise

        var cumulativeEETTotal: TimeInterval = 0

        for i in 0..<waypoints.count {
            // The leg is flown from the time it starts: the departure plus everything before it. The
            // forecast is looked up for that hour (6.1), and the wind it used stays with the leg.
            let flownAt = etoDeparture?.addingTimeInterval(cumulativeEETTotal)
            if i < waypoints.count - 1,
               let leg = legPlanning(from: i, flownAt: flownAt, readingForecasts: readingForecasts,
                                     cruise: calibration.cruise) {
                waypoints[i].distance = leg.distanceNM
                waypoints[i].magneticCourse = leg.magneticCourse
                waypoints[i].estimatedElapsedTime = leg.legSeconds
                waypoints[i].planningWind = leg.planningWind
                let legEET = leg.legSeconds

                // The departure allowance on the first leg: take-off to the first waypoint, beyond the leg.
                if i == 0 {
                    waypoints[i].legEETExtra = calibration.departureAllowance.seconds
                } else {
                    waypoints[i].legEETExtra = nil
                }

                // Calculate cumulative EET
                cumulativeEETTotal += legEET + (waypoints[i].legEETExtra ?? 0)
                waypoints[i].cumulativeEET = cumulativeEETTotal
            } else {
                // Last waypoint - no distance/course to next
                waypoints[i].distance = nil
                waypoints[i].magneticCourse = nil
                waypoints[i].estimatedElapsedTime = nil
                waypoints[i].planningWind = nil

                // The arrival allowance at the destination: over it to the landing.
                waypoints[i].legEETExtra = calibration.arrivalAllowance.seconds
                cumulativeEETTotal += calibration.arrivalAllowance.seconds
                waypoints[i].cumulativeEET = cumulativeEETTotal
            }
        }

        // ETOs from the departure (or the take-off, once there is one), and none without either: a
        // route whose date was cleared (`clearDatesFromUnflownRoutes`) otherwise kept printing the old
        // flight's times.
        retimeETOs()

        // Calculate trip fuel based on total time
        if let flow = fuelFlow ?? FlightPlan.defaultFuelFlow(for: aircraftTypeId) as Double? {
            let tripTimeHours = totalEET / 3600
            tripFuel = tripTimeHours * flow
        }

        updatedAt = Date()
    }

    // MARK: - ETOs and the take-off (6.1)

    /// When the ETOs count from: the flight's take-off once it has one (`etoAnchor`), else the planned
    /// departure.
    var etoDeparture: Date? { etoAnchor ?? plannedDepartureTime }

    /// How far LINE UP's estimate may sit from the take-off the track shows before the ETOs move to
    /// the take-off. Tapped at the holding point, LINE UP plus 2 minutes is usually within it: the
    /// pilot's own tap stands. Tapped long before (or long after), it does not.
    static let lineUpAnchorTolerance: TimeInterval = 60

    /// Every ETO again from `etoDeparture` and the cumulative EETs already computed: the stored leg
    /// times (and the winds they were computed with) are left alone, as the pencil leaves them on a
    /// paper nav log when the take-off is written in.
    mutating func retimeETOs() {
        let departure = etoDeparture
        for i in waypoints.indices {
            waypoints[i].estimatedTimeOver = departure?.addingTimeInterval(waypoints[i].cumulativeEET ?? 0)
        }
    }

    /// The plan with its ETOs counted from `takeoff`, or nil when there is nothing to move: they
    /// already count from a take-off within `tolerance` of it. Before any (only the planned departure
    /// so far) they always move. (6.1)
    ///
    /// Until 6.1 only the LINE UP tap moved them, and it moved the planned departure itself. Without
    /// the tap the ETOs stayed on the planned departure: on 29 Sep, three legs took off 11.5 to 18.6
    /// minutes after it and the DEST ETO shown in flight was 11 to 18 minutes before the landing.
    func anchoringETOs(on takeoff: Date, tolerance: TimeInterval = 0) -> FlightPlan? {
        if let anchor = etoAnchor, abs(anchor.timeIntervalSince(takeoff)) <= tolerance { return nil }
        var plan = self
        plan.etoAnchor = takeoff
        plan.retimeETOs()
        return plan
    }

    /// The ETO AT the waypoint at `index`: the departure time for the departure, otherwise the time
    /// at the end of the leg arriving there. That is stored on the leg's departure waypoint like the
    /// rest of the leg data (see `legArriving(at:)`), except for the destination, which carries the
    /// arrival allowance itself. Comparing a waypoint's own `estimatedTimeOver` with its ATO compares
    /// against the NEXT waypoint's time.
    ///
    /// The departure's is the PLANNED departure, even once the others count from the take-off: its
    /// ATO beside it is the take-off, and the difference is how late the flight left, which is worth
    /// seeing. (6.1)
    func estimatedTimeOver(at index: Int) -> Date? {
        guard waypoints.indices.contains(index) else { return nil }
        if index == 0 { return plannedDepartureTime }
        if index == waypoints.count - 1 { return waypoints[index].estimatedTimeOver }
        return waypoints[index - 1].estimatedTimeOver
    }

    /// The waypoint carrying the leg data (MC, distance, EET) for the leg ARRIVING at the
    /// waypoint at `index`. Each leg's data is stored on its DEPARTURE waypoint
    /// (`waypoints[i]` holds leg `i → i+1`), so the inbound leg to `index` lives on
    /// `waypoints[index - 1]`. Returns nil for the departure waypoint (index 0) and for
    /// out-of-range indices. In-flight HUDs display the leg being flown TO the next
    /// waypoint, so they must read leg data through this accessor, not off the arrival
    /// waypoint itself (UX-01).
    func legArriving(at index: Int) -> FlightPlanWaypoint? {
        guard index > 0, index - 1 < waypoints.count else { return nil }
        return waypoints[index - 1]
    }
}

// MARK: - ICAO Type Mapping

extension FlightPlan {
    /// Known ICAO type designators for common GA aircraft
    static let icaoTypeMap: [String: String] = [
        "WT9": "DY20",
        "wt9-dynamic": "DY20",
        "pa28-181": "P28A",
        "ps28-cruiser": "P28A",
        "c172": "C172",
        "c152": "C152",
        "c182": "C182",
        "dr400": "DR40",
        "pa28-161": "P28A",
        "pa28r-201": "P28R",
    ]

    /// Resolve the ICAO aircraft type designator
    var resolvedICAOType: String {
        if let explicit = icaoAircraftType, !explicit.isEmpty {
            return explicit.uppercased()
        }
        return FlightPlan.icaoTypeMap[aircraftTypeId] ?? "ZZZZ"
    }

    /// Generate ICAO flight plan text message (ICAO Doc 4444 format)
    func toICAOFlightPlan() -> String {
        // Field 7 - Aircraft identification (registration without hyphen)
        let acId = aircraftRegistration.replacingOccurrences(of: "-", with: "")

        // Field 8 - Flight rules and type
        let flightRules: String
        switch flightType {
        case .vfr, .training, .local, .crossCountry, .checkFlight:
            flightRules = "VG" // VFR General aviation
        }

        // Field 9 - Number and type of aircraft, wake turbulence category
        let acType = resolvedICAOType
        let wtc = (wakeTurbulenceCategory ?? "L").uppercased()

        // Field 10 - Equipment and surveillance
        let equip = (equipmentCodes ?? "S").uppercased()
        let surv = (surveillanceCodes ?? "N").uppercased()

        // Field 13 - Departure aerodrome and time
        let depAerodrome: String
        if let firstWP = waypoints.first, !firstWP.name.isEmpty {
            depAerodrome = firstWP.name.count == 4 ? firstWP.name.uppercased() : "ZZZZ"
        } else {
            depAerodrome = "ZZZZ"
        }

        let depTime: String
        if let dep = plannedDepartureTime {
            let fmt = DateFormatter()
            fmt.dateFormat = "HHmm"
            fmt.timeZone = TimeZone(identifier: "UTC")
            depTime = fmt.string(from: dep)
        } else {
            depTime = "0000"
        }

        // Field 15 - Cruising speed, level, and route
        // Speed: "N" + 4-digit TAS in knots: the aircraft's cruise at the planned level, or the airspeed
        // the pilot typed. (6.1)
        let speedStr = String(format: "N%04d", cruiseTrueAirspeed)

        // Level: "VFR" or "A" + 3-digit altitude in hundreds of feet
        let levelStr: String
        let cruiseAlt = waypoints.dropFirst().dropLast().compactMap { $0.altitude }.first
        if let alt = cruiseAlt {
            let hundreds = Int(alt) / 100
            levelStr = String(format: "A%03d", hundreds)
        } else {
            levelStr = "VFR"
        }

        // Route string: waypoint names joined by DCT
        let routeWaypoints = waypoints.dropFirst().dropLast()
        let routeStr: String
        if routeWaypoints.isEmpty {
            routeStr = "DCT"
        } else {
            let names = routeWaypoints.map { wp -> String in
                let name = wp.name.uppercased()
                    .replacingOccurrences(of: " ", with: "")
                return name.isEmpty ? "ZZZZ" : String(name.prefix(11))
            }
            routeStr = "DCT " + names.joined(separator: " DCT ") + " DCT"
        }

        // Field 16 - Destination aerodrome, total EET, alternate(s)
        let destAerodrome: String
        if let lastWP = waypoints.last, !lastWP.name.isEmpty {
            destAerodrome = lastWP.name.count == 4 ? lastWP.name.uppercased() : "ZZZZ"
        } else {
            destAerodrome = "ZZZZ"
        }

        // Total EET in HHMM: for a VFR flight, take-off to over the destination (ICAO Doc 4444, Item
        // 16), so without the arrival allowance. The app filed the plan's total, 5 minutes too long,
        // until 6.1.
        let totalSeconds = eetToDestination.safeInt(or: 0)
        let eetHours = totalSeconds / 3600
        let eetMinutes = (totalSeconds % 3600) / 60
        let eetStr = String(format: "%02d%02d", eetHours, eetMinutes)

        // Alternate(s)
        let altAerodrome = (alternateAerodrome ?? "").uppercased()
        let altStr = altAerodrome.isEmpty ? "" : " \(altAerodrome)"

        // Field 18 - Other information.
        //
        // A SPACE separates indicators here, so no value may contain one, and the indicators have a
        // prescribed order (… DEP, DEST, DOF, … RMK). An aerodrome with no ICAO code is therefore
        // given as ICAO lat/long rather than by name: `DEP/4712N00723E` is both the standard form and
        // the only one a name with a space cannot corrupt into a second, meaningless indicator.
        //
        // The pilot's name is NOT here. `PIC/` is not an ICAO indicator — the pilot in command is
        // Field 19 `C/`, which is where it goes below.
        var otherInfo: [String] = []
        if depAerodrome == "ZZZZ", let firstWP = waypoints.first {
            otherInfo.append("DEP/\(FlightPlan.icaoLatLong(firstWP.latitude, firstWP.longitude))")
        }
        if destAerodrome == "ZZZZ", let lastWP = waypoints.last {
            otherInfo.append("DEST/\(FlightPlan.icaoLatLong(lastWP.latitude, lastWP.longitude))")
        }
        if let dep = plannedDepartureTime {
            let fmt = DateFormatter()
            fmt.dateFormat = "yyMMdd"
            fmt.timeZone = TimeZone(identifier: "UTC")
            otherInfo.append("DOF/\(fmt.string(from: dep))")
        }
        let pic = pilot.isEmpty ? "UNKNOWN" : pilot.uppercased()

        // Field 19 - Supplementary information, in the prescribed order E/ P/ R/ S/ J/ D/ A/ N/ C/.
        //
        // S/ (survival equipment), J/ (life jackets) and D/ (dinghies) are deliberately ABSENT rather
        // than guessed. Search and rescue reads exactly those three to decide how to look for a
        // downed aircraft, and the app cannot see what is in the baggage compartment — this is the
        // one field where inventing a plausible default could cost a life. The pilot completes them
        // on the filing form.
        //
        // R/ is the exception, and only because it is mandatory and structurally certain: an aircraft
        // that cannot be flown cross-border without VHF is one we can assert has VHF. Anything beyond
        // that letter (an ELT, UHF) is equipment we would be inventing, so it stays out.
        var suppInfo: [String] = []
        // Round to whole minutes BEFORE splitting, so 1.9999 h reads 0200 rather than 0159. An
        // endurance E/ can't write in four digits (a flow of almost nothing) is left out: it trapped
        // the export. (review ST11-20)
        if let endur = endurance, let totalMinutes = (endur * 60).safeRoundedInt(), totalMinutes < 100 * 60 {
            suppInfo.append(String(format: "E/%02d%02d", totalMinutes / 60, totalMinutes % 60))
        }
        if let pob = personsOnBoard {
            suppInfo.append("P/\(pob)")
        }
        suppInfo.append("R/V")
        if let colour = aircraftColour, !colour.isEmpty {
            suppInfo.append("A/\(colour.uppercased())")
        }
        suppInfo.append("C/\(pic)")

        // Build the FPL message
        var fpl = "(FPL-\(acId)-\(flightRules)\n"
        fpl += "-\(acType)/\(wtc)-\(equip)/\(surv)\n"
        fpl += "-\(depAerodrome)\(depTime)\n"
        fpl += "-\(speedStr)\(levelStr)\n"
        fpl += "-\(routeStr)\n"
        fpl += "-\(destAerodrome)\(eetStr)\(altStr)\n"

        // Field 18 is never omitted: with nothing to say it is the literal `0`, not an empty line.
        fpl += otherInfo.isEmpty ? "-0\n" : "-\(otherInfo.joined(separator: " "))\n"
        fpl += "-\(suppInfo.joined(separator: " ")))"

        return fpl
    }

    /// A point with no ICAO code, in the ICAO degrees-and-minutes form: `4712N00723E`.
    ///
    /// Used for Field 18 DEP/DEST when the departure or destination is a field without a four-letter
    /// code — a name would carry spaces, and space is what separates Field 18's indicators.
    static func icaoLatLong(_ latitude: Double, _ longitude: Double) -> String {
        func degreesMinutes(_ value: Double) -> (degrees: Int, minutes: Int) {
            var degrees = Int(abs(value))
            var minutes = Int(((abs(value) - Double(degrees)) * 60).rounded())
            // Rounding can carry: 47.99999 must read 48°00', never 47°60'.
            if minutes == 60 {
                minutes = 0
                degrees += 1
            }
            return (degrees, minutes)
        }
        let lat = degreesMinutes(latitude)
        let lon = degreesMinutes(longitude)
        return String(format: "%02d%02d%@%03d%02d%@",
                      lat.degrees, lat.minutes, latitude >= 0 ? "N" : "S",
                      lon.degrees, lon.minutes, longitude >= 0 ? "E" : "W")
    }
}

// MARK: - Flight Plan Export/Import

extension FlightPlan {
    /// Export flight plan to GPX format
    func toGPX() -> String {
        let dateFormatter = ISO8601DateFormatter()

        var gpx = """
        <?xml version="1.0" encoding="UTF-8"?>
        <gpx version="1.1" creator="AéroCheck"
             xmlns="http://www.topografix.com/GPX/1/1"
             xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance"
             xmlns:ac="http://aerocheck.app/gpx/1"
             xsi:schemaLocation="http://www.topografix.com/GPX/1/1 http://www.topografix.com/GPX/1/1/gpx.xsd">
          <metadata>
            <name>\(escapeXML(name))</name>
            <desc>Flight plan created with AéroCheck</desc>
        """

        if let departureTime = plannedDepartureTime {
            gpx += "\n    <time>\(dateFormatter.string(from: departureTime))</time>"
        }

        gpx += """

          </metadata>
          <rte>
            <name>\(escapeXML(name))</name>
            <extensions>
              <ac:flightPlan>
                <ac:pilot>\(escapeXML(pilot))</ac:pilot>
        """

        if let instructor = instructor {
            gpx += "\n        <ac:instructor>\(escapeXML(instructor))</ac:instructor>"
        }

        gpx += """

                <ac:aircraftType>\(escapeXML(aircraftTypeId))</ac:aircraftType>
                <ac:aircraftRegistration>\(escapeXML(aircraftRegistration))</ac:aircraftRegistration>
                <ac:flightType>\(flightType.rawValue)</ac:flightType>
        """

        if let runway = runwayInUse {
            gpx += "\n        <ac:runway>\(escapeXML(runway))</ac:runway>"
        }

        if let fuelFlow = fuelFlow {
            gpx += "\n        <ac:fuelFlow>\(fuelFlow)</ac:fuelFlow>"
        }

        if let fob = fuelOnBoard {
            gpx += "\n        <ac:fuelOnBoard>\(fob)</ac:fuelOnBoard>"
        }

        // The airspeeds below are the pilot's own (`typedAirspeedsOnly`): a file without this line
        // comes from a build that seeded 100 kt on every waypoint. (6.1)
        gpx += "\n        <ac:typedAirspeeds>true</ac:typedAirspeeds>"

        if !remarks.isEmpty {
            // PR-18 / SEC-C22: a literal "]]>" in the text terminates the CDATA section early,
            // producing malformed XML in a file handed to avionics and re-imported by this app.
            // Flight.swift's GPX writer has split it since PR-18; this sibling did not.
            gpx += "\n        <ac:remarks><![CDATA[\(remarks.cdataSafe)]]></ac:remarks>"
        }

        gpx += """

              </ac:flightPlan>
            </extensions>

        """

        // Add route points
        for waypoint in waypoints {
            gpx += """
                <rtept lat="\(waypoint.latitude)" lon="\(waypoint.longitude)">
                  <name>\(escapeXML(waypoint.name))</name>
            """

            if let altitude = waypoint.altitude {
                // Convert feet to meters for GPX standard
                let altitudeMeters = altitude * 0.3048
                gpx += "\n      <ele>\(String(format: "%.1f", altitudeMeters))</ele>"
            }

            gpx += "\n      <extensions>"

            if let frequency = waypoint.frequency {
                gpx += "\n        <ac:frequency>\(escapeXML(frequency))</ac:frequency>"
            }

            if let callSign = waypoint.callSign {
                gpx += "\n        <ac:callSign>\(escapeXML(callSign))</ac:callSign>"
            }

            if let altitude = waypoint.altitude?.safeInt {
                gpx += "\n        <ac:altitudeFeet>\(altitude)</ac:altitudeFeet>"
            }

            if let mc = waypoint.magneticCourse?.safeInt {
                gpx += "\n        <ac:magneticCourse>\(mc)</ac:magneticCourse>"
            }

            if let distance = waypoint.distance {
                gpx += "\n        <ac:distanceNM>\(String(format: "%.1f", distance))</ac:distanceNM>"
            }

            if let gs = waypoint.plannedGroundSpeed {
                gpx += "\n        <ac:groundSpeed>\(gs)</ac:groundSpeed>"
            }

            if let eet = waypoint.estimatedElapsedTime?.safeInt {
                gpx += "\n        <ac:eet>\(eet)</ac:eet>"
            }

            if !waypoint.remarks.isEmpty {
                gpx += "\n        <ac:remarks><![CDATA[\(waypoint.remarks.cdataSafe)]]></ac:remarks>"
            }

            gpx += """

                  </extensions>
                </rtept>

            """
        }

        gpx += """
          </rte>
        </gpx>
        """

        return gpx
    }

    /// Export flight plan to JSON format
    func toJSON() -> Data? {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        do {
            return try encoder.encode(self)
        } catch {
            AppLog.general.debugLine("Failed to encode flight plan to JSON: \(error.localizedDescription)")
            return nil
        }
    }

    /// Validates and sanitises a decoded plan before it becomes app state. (SEC-C17)
    ///
    /// Every ingest path funnels through here — JSON import, GPX import, and the launch-time load
    /// of the iCloud-Drive-visible NavigationPlans folder — because the recurring defect in this
    /// codebase is a guard that exists on the path someone labelled "untrusted" and is missing from
    /// its sibling reading the same bytes. `fromJSON` validated coordinates but never the waypoint
    /// COUNT its own GPX sibling capped, and neither validated `altitude` at all — a non-finite
    /// planned altitude silently disables the terrain-clearance warning rather than erroring.
    ///
    /// Returns nil when the plan is unusable; otherwise returns it with implausible optional
    /// numerics dropped (nil is honest and renders as "no planned altitude"; a bogus number is not).
    func validatedForIngest() -> FlightPlan? {
        guard waypoints.count <= FlightDataLimits.maxRouteWaypoints else {
            AppLog.general.debugLine("Rejected flight plan: \(waypoints.count) waypoints exceeds cap")
            return nil
        }
        guard waypoints.allSatisfy({ GeoValidation.isValidLatLon($0.latitude, $0.longitude) }) else {
            AppLog.general.debugLine("Rejected flight plan: invalid coordinates")
            return nil
        }
        return withPlausibleNumerics()
    }

    /// The plan a recorded flight carries, bounded without ever being rejected: a waypoint at an
    /// impossible position is dropped, and every number is bounded as `validatedForIngest()` bounds
    /// it. The plan came with the flight, from a file or another device, and the Logbook shows it
    /// (plan against actual, the after-flight nav log), so it gets the same checks. Losing the flight's
    /// whole nav log over one bad waypoint would be worse than a gap in it. (S9-07, S9-10)
    func salvagedForFlight() -> FlightPlan {
        var salvaged = self
        if !waypoints.allSatisfy({ GeoValidation.isValidLatLon($0.latitude, $0.longitude) }) {
            salvaged.waypoints = waypoints.filter { GeoValidation.isValidLatLon($0.latitude, $0.longitude) }
        }
        return salvaged.withPlausibleNumerics()
    }

    /// The plan with its implausible optional numerics dropped. Never rejects.
    func withPlausibleNumerics() -> FlightPlan {
        var sanitised = self
        // Ground speed, wind and the derived leg values reach `Int` conversions on the navigation
        // table, the planning card, the waypoint editor, the Companion and the nav log export: a
        // shared route with a course or an EET of 1e19, or a ground speed near Int.max, trapped the
        // app wherever it was shown. (S9-07)
        sanitised.waypoints = waypoints.map { $0.withPlausibleNumerics() }
        // The fuel figures reach `Int` conversions and a division in the fuel ledger and the flight's
        // page: a shared route with "fuelFlow": 1e19 trapped the app on every device it synced to.
        // Out of range, a figure is dropped, as an implausible altitude is. (v6.0 review, security)
        func plausibleFuel(_ value: Double?, _ range: ClosedRange<Double>) -> Double? {
            value.flatMap { PlausibleRange.isPlausible($0, in: range) ? $0 : nil }
        }
        sanitised.fuelFlow = plausibleFuel(fuelFlow, PlausibleRange.fuelFlowLitresPerHour)
        sanitised.tripFuel = plausibleFuel(tripFuel, PlausibleRange.fuelLitres)
        sanitised.reserveFuel = plausibleFuel(reserveFuel, PlausibleRange.fuelLitres)
        sanitised.additionalFuel = plausibleFuel(additionalFuel, PlausibleRange.fuelLitres)
        sanitised.extraFuel = plausibleFuel(extraFuel, PlausibleRange.fuelLitres)
        sanitised.fuelOnBoard = plausibleFuel(fuelOnBoard, PlausibleRange.fuelLitres)
        return sanitised
    }

    /// Import flight plan from JSON data
    static func fromJSON(_ data: Data) -> FlightPlan? {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        do {
            let plan = try decoder.decode(FlightPlan.self, from: data)
            // SEC-08 + SEC-C17: one shared validator for every ingest path — coordinates, waypoint
            // count, and altitude plausibility — rather than each call site remembering a subset.
            return plan.validatedForIngest()
        } catch {
            AppLog.general.debugLine("Failed to decode flight plan from JSON: \(error)")
            return nil
        }
    }

    /// Import flight plan from GPX data
    static func fromGPX(_ data: Data) -> FlightPlan? {
        fromGPXWithIdents(data)?.plan
    }

    /// The plan, and the ICAO code the file gives for each waypoint it named after a place:
    /// SkyDemon writes `<name>Samedan</name><sym>LSZS</sym>`. The import offers those codes instead
    /// of the names (`ICAONaming`). (on-device review #4)
    static func fromGPXWithIdents(_ data: Data) -> (plan: FlightPlan, fileIdents: [UUID: String])? {
        let parser = FlightPlanGPXParser(data: data)
        // SEC-C17: same validator as the JSON path — the two importers had diverged.
        guard let plan = parser.parse()?.validatedForIngest() else { return nil }
        return (plan, parser.fileIdents)
    }

    /// Escape XML special characters (delegates to the shared `String.xmlEscaped`).
    private func escapeXML(_ string: String) -> String { string.xmlEscaped }

    /// Export filename
    var exportFilename: String {
        let dateFormatter = DateFormatter()
        dateFormatter.dateFormat = "yyyyMMdd"
        let dateStr = dateFormatter.string(from: plannedDepartureTime ?? createdAt)
        let clean: (String) -> String = {
            $0.replacingOccurrences(of: " ", with: "_").replacingOccurrences(of: "/", with: "-")
        }
        let cleanName = clean(name.isEmpty ? "FlightPlan" : name)
        // Include the route endpoints (e.g. LSZQ-LSZB) so a file is identifiable at a glance. (#5 feedback)
        var route = ""
        if waypoints.count >= 2 {
            let from = clean(waypoints.first?.name ?? ""), to = clean(waypoints.last?.name ?? "")
            if !from.isEmpty, !to.isEmpty { route = "\(from)-\(to)_" }
        }
        return "AeroCheck_\(dateStr)_\(route)\(cleanName)"
    }
}

// MARK: - Flight Plan GPX Parser

/// Parser for importing flight plans from GPX format
class FlightPlanGPXParser: NSObject, XMLParserDelegate {
    private var data: Data
    private var flightPlan: FlightPlan?
    private var currentElement = ""
    private var currentText = ""
    private var currentWaypoint: FlightPlanWaypoint?
    private var waypoints: [FlightPlanWaypoint] = []
    private var attributes: [String: String] = [:]
    /// Set if any waypoint carries an invalid (NaN/Inf/out-of-range) coordinate, in which
    /// case the whole import is rejected rather than yielding a partial/garbage route. (SEC-08)
    private var hasInvalidCoordinate = false
    /// Set if the route exceeds the hard waypoint cap — rejected, not silently truncated. (SEC-13)
    private var hasTooManyWaypoints = false

    /// `<gpx creator="…">` — decides what `<ele>` means (see `resolveAltitudes`).
    private var creator = ""
    // Per-point raw values, resolved into planned altitudes once the whole route is known.
    private var currentSym: String?
    private var currentEleFeet: Double?
    private var currentLevelFeet: Double?
    private var currentExplicitAltitude: Double?
    private var syms: [String?] = []
    /// The 4-letter code the file gives for a waypoint it names after a place, by waypoint id.
    private(set) var fileIdents: [UUID: String] = [:]
    private var eleFeet: [Double?] = []
    private var levelsFeet: [Double?] = []
    private var explicitAltitudes: [Double?] = []
    /// The file says its airspeeds are the pilot's (6.1). Without it, an AeroCheck file's 100 kt is the
    /// seed every waypoint got, and is cleared like a stored plan's (`clearingSeededAirspeeds`).
    private var typedAirspeeds = false

    private let dateFormatter = ISO8601DateFormatter()

    init(data: Data) {
        self.data = data
        super.init()
    }

    func parse() -> FlightPlan? {
        let parser = XMLParser(data: data)
        parser.delegate = self
        // Defense-in-depth on an attacker-supplied-file import path: never resolve external
        // entities (XXE), so the safe behavior survives any future refactor. (SEC-20)
        parser.shouldResolveExternalEntities = false
        parser.externalEntityResolvingPolicy = .never
        parser.parse()
        return (hasInvalidCoordinate || hasTooManyWaypoints) ? nil : flightPlan
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String,
                namespaceURI: String?, qualifiedName qName: String?,
                attributes attributeDict: [String: String] = [:]) {
        currentElement = elementName
        currentText = ""
        self.attributes = attributeDict

        if elementName == "gpx" {
            creator = attributeDict["creator"] ?? ""
        } else if elementName == "rte" {
            flightPlan = FlightPlan()
        } else if elementName == "rtept" {
            currentSym = nil
            currentEleFeet = nil
            currentLevelFeet = nil
            currentExplicitAltitude = nil
            if let latStr = attributeDict["lat"], let lonStr = attributeDict["lon"],
               let lat = Double(latStr), let lon = Double(lonStr),
               GeoValidation.isValidLatLon(lat, lon) {
                currentWaypoint = FlightPlanWaypoint(
                    coordinate: CLLocationCoordinate2D(latitude: lat, longitude: lon)
                )
            } else {
                // A rtept with missing/unparseable/out-of-range coordinates invalidates the import.
                hasInvalidCoordinate = true
            }
        } else if elementName == "skd:level", currentWaypoint != nil {
            currentLevelFeet = Self.skyDemonLevelFeet(type: attributeDict["type"], value: attributeDict["value"])
        }
    }

    /// SkyDemon's `<skd:level type="A" value="5000"/>`: `A` is an altitude in ft AMSL, `F` a flight
    /// level. Anything else is not a planned level we can represent.
    static func skyDemonLevelFeet(type: String?, value: String?) -> Double? {
        guard let raw = value.flatMap(Double.init), raw.isFinite else { return nil }
        switch type?.uppercased() {
        case "A": return raw
        case "F": return raw * 100
        default: return nil
        }
    }

    /// A GPX `<sym>` that reads as an identifier (DEKAM, LSZQ, W) rather than a Garmin-style icon name
    /// ("Waypoint", "Flag, Blue"). SkyDemon leaves `<name>` empty for published points and puts the
    /// ident here, which is why six points of an imported route came through nameless.
    static func isIdentLike(_ sym: String) -> Bool {
        sym.range(of: "^[A-Z0-9]{1,7}$", options: .regularExpression) != nil
    }

    /// Who wrote the file decides what `<ele>` means. The GPX schema defines it as the elevation of the
    /// point, which is terrain, and planners such as SkyDemon write exactly that, keeping the planned
    /// level in an extension. Only AeroCheck's own files put the planned altitude in `<ele>`. Reading
    /// terrain as the plan is what turned an imported SkyDemon route into a ground-hugging profile.
    ///
    /// - AeroCheck's `ac:altitudeFeet` always wins.
    /// - AeroCheck's own GPX (the avionics export has no extension): `<ele>` is the planned altitude.
    /// - SkyDemon: `skd:level` is the level of the leg STARTING at that point (the last point has
    ///   none). It is stored on the waypoint where that leg ends, so the nav log's Alt column (the leg
    ///   arriving at the row's waypoint) matches SkyDemon's PLOG row for row. A departure or
    ///   destination that is an aerodrome keeps its field elevation, from `<ele>`.
    /// - Anything else: `<ele>` is not trusted as a plan. The altitude stays empty and the builder
    ///   offers "Set altitudes" instead of drawing the route along the ground.
    private func resolveAltitudes() -> [Double?] {
        let n = waypoints.count
        let isAeroCheck = creator.range(of: "a[eé]rocheck", options: [.regularExpression, .caseInsensitive]) != nil
        let hasLevels = levelsFeet.contains { $0 != nil }
        return (0..<n).map { i in
            var altitude = explicitAltitudes[i]
            if altitude == nil {
                if isAeroCheck {
                    altitude = eleFeet[i]
                } else if hasLevels {
                    let isAerodrome = syms[i].map { $0.range(of: "^[A-Z]{4}$", options: .regularExpression) != nil } ?? false
                    if (i == 0 || i == n - 1) && isAerodrome {
                        altitude = eleFeet[i]
                    } else {
                        altitude = i > 0 ? levelsFeet[i - 1] : levelsFeet[0]
                    }
                }
            }
            // SEC-C17: a non-finite or absurd altitude silently disables the terrain-clearance warning.
            return altitude.flatMap { PlausibleRange.isPlausible($0, in: PlausibleRange.altitudeFeet) ? $0 : nil }
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        currentText += string
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String,
                namespaceURI: String?, qualifiedName qName: String?) {
        let text = currentText.trimmingCharacters(in: .whitespacesAndNewlines)
        let elementKey = elementName.replacingOccurrences(of: "ac:", with: "")

        switch elementKey {
        case "name":
            if currentWaypoint != nil {
                currentWaypoint?.name = text
            } else if flightPlan != nil {
                flightPlan?.name = text
            }
        case "pilot":
            flightPlan?.pilot = text
        case "instructor":
            flightPlan?.instructor = text
        case "aircraftType":
            flightPlan?.aircraftTypeId = text
        case "aircraftRegistration":
            flightPlan?.aircraftRegistration = text
        case "flightType":
            if let type = FlightType(rawValue: text) {
                flightPlan?.flightType = type
            }
        case "runway":
            flightPlan?.runwayInUse = text
        case "fuelFlow":
            flightPlan?.fuelFlow = GeoValidation.finite(Double(text))
        case "fuelOnBoard":
            flightPlan?.fuelOnBoard = GeoValidation.finite(Double(text))
        case "typedAirspeeds":
            typedAirspeeds = text == "true"
        case "remarks":
            if currentWaypoint != nil {
                currentWaypoint?.remarks = text
            } else {
                flightPlan?.remarks = text
            }
        case "ele":
            // GPX elevation is in meters. What it MEANS depends on who wrote the file, so it is only
            // recorded here and resolved in `resolveAltitudes` once the whole route is known.
            // SEC-C17: a non-finite planned altitude makes RouteAltitudeProfile.altitude(atNM:)
            // return Infinity/NaN, and the terrain-clearance check (`alt - terrain < warnFt`) is
            // never true against Infinity — so the leg silently stops warning instead of erroring.
            if currentWaypoint != nil, let meters = Double(text), meters.isFinite {
                currentEleFeet = meters / 0.3048
            }
        case "sym":
            if currentWaypoint != nil, !text.isEmpty { currentSym = text }
        case "altitudeFeet":
            currentExplicitAltitude = GeoValidation.finite(Double(text))
        case "frequency":
            currentWaypoint?.frequency = text
        case "callSign":
            currentWaypoint?.callSign = text
        case "magneticCourse":
            currentWaypoint?.magneticCourse = GeoValidation.finite(Double(text))
        case "distanceNM":
            currentWaypoint?.distance = GeoValidation.finite(Double(text))
        case "groundSpeed":
            // Bounded here, not only in `validatedForIngest`: `calculateRouteData` runs at the end of
            // `<rte>`, before validation, and a speed near Int.max trapped it. (S9-07)
            currentWaypoint?.plannedGroundSpeed = Int(text).flatMap {
                PlausibleRange.plannedAirspeedKnots.contains(Double($0)) ? $0 : nil
            }
        case "eet":
            currentWaypoint?.estimatedElapsedTime = TimeInterval(text)
        case "rtept":
            if var waypoint = currentWaypoint {
                if waypoints.count >= FlightDataLimits.maxRouteWaypoints {
                    hasTooManyWaypoints = true
                } else {
                    if waypoint.name.isEmpty, let sym = currentSym, Self.isIdentLike(sym) {
                        waypoint.name = sym
                    }
                    if let sym = currentSym, ICAONaming.isICAO(sym), waypoint.name.uppercased() != sym {
                        fileIdents[waypoint.id] = sym
                    }
                    waypoints.append(waypoint)
                    syms.append(currentSym)
                    eleFeet.append(currentEleFeet)
                    levelsFeet.append(currentLevelFeet)
                    explicitAltitudes.append(currentExplicitAltitude)
                }
            }
            currentWaypoint = nil
        case "rte":
            for (i, altitude) in resolveAltitudes().enumerated() {
                waypoints[i].altitude = altitude
            }
            flightPlan?.waypoints = typedAirspeeds ? waypoints : FlightPlan.clearingSeededAirspeeds(waypoints)
            flightPlan?.calculateRouteData()
        case "time":
            if let date = dateFormatter.date(from: text) {
                flightPlan?.plannedDepartureTime = date
            }
        default:
            break
        }
    }
}

// MARK: - Geo helpers

extension CLLocationCoordinate2D {
    /// Initial great-circle bearing from this coordinate to another, in degrees (0–360).
    func bearing(to other: CLLocationCoordinate2D) -> Double {
        let lat1 = latitude * .pi / 180
        let lat2 = other.latitude * .pi / 180
        let dLon = (other.longitude - longitude) * .pi / 180

        let y = sin(dLon) * cos(lat2)
        let x = cos(lat1) * sin(lat2) - sin(lat1) * cos(lat2) * cos(dLon)

        let bearing = atan2(y, x) * 180 / .pi
        return (bearing + 360).truncatingRemainder(dividingBy: 360)
    }
}

// MARK: - ICAO codes for place names (on-device review #4)

/// One waypoint named after a place ("Samedan") that is an aerodrome with an ICAO code (LSZS).
struct ICAORename: Identifiable, Equatable {
    var id: UUID { waypointId }
    let waypointId: UUID
    /// 1-based, as the route editor numbers it.
    let number: Int
    let name: String
    let ident: String
}

/// Offering ICAO codes in place of place names.
///
/// SkyDemon names aerodromes after their place: an imported route read "Samedan → Bressaucourt"
/// where the rest of the app reads LSZS → LSZQ, and PPR, fees and destination fuel, which are
/// looked up by code, found nothing for it. Some pilots prefer the place names, so it's offered,
/// waypoint by waypoint, never imposed.
enum ICAONaming {
    static func isICAO(_ text: String) -> Bool {
        text.range(of: "^[A-Z]{4}$", options: .regularExpression) != nil
    }

    /// The code the file gives, else the aerodrome the waypoint sits on (`aerodromeAt`, by position),
    /// for every waypoint whose name is a place rather than a code.
    static func suggestions(for plan: FlightPlan, fileIdents: [UUID: String],
                            aerodromeAt: (CLLocationCoordinate2D) -> String?) -> [ICAORename] {
        plan.waypoints.enumerated().compactMap { index, waypoint in
            let name = waypoint.name.trimmingCharacters(in: .whitespaces)
            // Unnamed (shown as WPTn) or already a code, a reporting point or a navaid: nothing to offer.
            guard !name.isEmpty, !FlightPlanGPXParser.isIdentLike(name) else { return nil }
            guard let ident = fileIdents[waypoint.id] ?? aerodromeAt(waypoint.coordinate),
                  isICAO(ident) else { return nil }
            return ICAORename(waypointId: waypoint.id, number: index + 1, name: name, ident: ident)
        }
    }

    /// The plan with the chosen codes in place of the names. Each place name moves to its
    /// waypoint's remarks when those are empty, so it isn't lost.
    static func apply(_ renames: [ICAORename], to plan: FlightPlan) -> FlightPlan {
        var result = plan
        let byId = Dictionary(renames.map { ($0.waypointId, $0) }, uniquingKeysWith: { first, _ in first })
        for index in result.waypoints.indices {
            guard let rename = byId[result.waypoints[index].id] else { continue }
            if result.waypoints[index].remarks.trimmingCharacters(in: .whitespaces).isEmpty {
                result.waypoints[index].remarks = rename.name
            }
            result.waypoints[index].name = rename.ident
        }
        return result
    }
}

