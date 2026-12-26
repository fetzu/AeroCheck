import Foundation

#if !os(watchOS)
import UIKit

// MARK: - Connection & Role

/// Connection state for companion mode
enum CompanionConnectionState: Equatable {
    case disconnected
    case pairing         // One-time device pairing via system UI
    case connecting      // Establishing connection to paired device
    case connected       // Active data flow
    case reconnecting    // Temporarily lost, auto-reconnecting
}

/// Role in companion mode
enum CompanionRole: String, Codable {
    case none            // Not in companion mode
    case master          // Runs the flight: broadcasting data
    case viewer          // Follows another device's flight: receiving data

    /// The side a device is on until its pilot says otherwise ("Follow Another Device" in Settings): the iPad
    /// runs the flight, the iPhone follows. Any device can do either; Wi-Fi Aware only needs one that
    /// advertises and one that browses. (v4.1; the default of a switch since 6.12.0)
    static func automatic(for idiom: UIUserInterfaceIdiom) -> CompanionRole {
        idiom == .pad ? .master : .viewer
    }
}

/// User-facing role setting.
///
/// DEPRECATED (v4.1): `AppSettings.followsAnotherDevice` decides the role since 6.12.0. This enum is retained only so the
/// persisted `AppSettings.companionRole` field keeps decoding old saves; it is otherwise unused.
enum CompanionRoleSetting: String, Codable, CaseIterable, Identifiable {
    case auto = "Auto"
    case primary = "Primary"
    case companion = "Companion"

    var id: String { rawValue }
}
#endif

// MARK: - Wire Protocol

/// Wrapper for all messages sent between devices.
///
/// **Versioned, tolerant contract.** The iPad (master) and iPhone (viewer) apps update
/// independently, so the envelope carries `schemaVersion` to let a receiver detect skew, and its
/// decoder reads the version with a default so a pre-versioning envelope still routes. (ARCH)
struct CompanionMessage: Codable {
    enum MessageType: String, Codable {
        case flightData       // Master -> Viewer (periodic 1Hz)
        case flightPlanUpdate // Master -> Viewer (on change)
        case checklistUpdate  // Master -> Viewer (current phase's items + highlight) — companion v2
        case command          // Viewer -> Master
        case disconnect       // Either direction (graceful)
        case peerGPS          // Viewer -> Master (the peer's GPS fix, when the master has none) — shared-GPS
        case viewerHello      // Viewer -> Master (viewer capabilities/entitlement, on connect) — SA-26
        /// A type this build doesn't know: read, logged and dropped. The envelope threw on one, inside the
        /// connection's own decoder, so no release could ever add a type. Never sent. (6.12.0)
        case unknown
    }

    /// Current wire-format version produced by this build.
    static let currentSchemaVersion = 1

    let schemaVersion: Int
    let type: MessageType
    let payload: Data     // JSON-encoded inner type
    let timestamp: Date

    init(type: MessageType, payload: Data) {
        self.schemaVersion = CompanionMessage.currentSchemaVersion
        self.type = type
        self.payload = payload
        self.timestamp = Date()
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        // Tolerant on version (0 = pre-versioning sender); type/payload stay required — a message
        // with no routable type is genuinely unusable and should surface as an error. A type from a
        // later release is `.unknown`, whatever its payload. (6.12.0)
        schemaVersion = try c.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? 0
        type = MessageType(rawValue: try c.decode(String.self, forKey: .type)) ?? .unknown
        payload = type == .unknown ? Data() : try c.decode(Data.self, forKey: .payload)
        timestamp = try c.decodeIfPresent(Date.self, forKey: .timestamp) ?? Date.distantPast
    }
}

// MARK: - Who may do what on the link (6.12.0)

/// What each side says about its version. No new message type carries it: an older build's envelope
/// decoder throws on a type it doesn't know, so it rides as optional fields of the hello and of the
/// flight data, and a peer that sends none is older. (6.12.0)
enum CompanionProtocol {
    /// Flying together: guests, several followers, `link`, `jumpToPhase` and `nextPhase`.
    static let current = 2
    /// The longest version or device kind taken from the wire.
    static let maxTextLength = 32

    static func text(_ value: String?) -> String? {
        value.map { String($0.trimmingCharacters(in: .whitespacesAndNewlines).prefix(maxTextLength)) }
            .flatMap { $0.isEmpty ? nil : $0 }
    }
}

/// What the device that runs the flight tells a follower it may do, in every flight data. (6.12.0)
struct CompanionLinkStatus: Codable, Equatable {
    enum Access: String, Codable {
        /// The pilot has not answered yet: nothing of the flight is sent.
        case waiting
        /// A guest who looks.
        case look
        /// A guest who works with the pilot: CHECK, DEFER, MARK.
        case work
        /// The pilot's own second screen.
        case own
        /// Not this flight.
        case refused
        /// Three devices follow already.
        case full
        /// This device's AéroCheck is too old to be a guest.
        case update

        /// Whether the flight is streamed to it.
        var follows: Bool { self == .look || self == .work || self == .own }
        var isGuest: Bool { self == .look || self == .work }
    }

    var access: Access
    /// The pilot lets this device keep the flight's logbook line.
    var keep: Bool?
    /// How many devices follow.
    var followers: Int?
    /// The flight this guest followed was ended by its pilot, not abandoned, and not taken from this guest: said for
    /// some minutes after, with `waiting`, since the guests are let go with the flight.
    var over: Bool?

    init(access: Access, keep: Bool? = nil, followers: Int? = nil, over: Bool? = nil) {
        self.access = access
        self.keep = keep
        self.followers = followers
        self.over = over
    }

    /// An access a later release adds reads as "looks": the least of those that see the flight, and what
    /// is streamed is the other device's decision anyway.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        access = Access(rawValue: try c.decode(String.self, forKey: .access)) ?? .look
        keep = (try? c.decodeIfPresent(Bool.self, forKey: .keep)) ?? nil
        followers = CompanionWireLimits.bounded((try? c.decodeIfPresent(Int.self, forKey: .followers)) ?? nil, in: 0...100)
        over = (try? c.decodeIfPresent(Bool.self, forKey: .over)) ?? nil
    }
}

// MARK: - Flight Data (Master -> Viewer, 1Hz)

/// Lightweight periodic update sent from iPad to iPhone at 1Hz
struct CompanionFlightData: Codable {
    // Flight status
    let isFlightActive: Bool
    let currentPhase: String
    let currentPhaseRawValue: Int
    let isCircuitMode: Bool

    // Timing
    let engineStartTime: Date?
    let lineUpTime: Date?
    let landingTime: Date?

    // Settings
    let alwaysUseUTC: Bool

    // GPS data (the master's EFFECTIVE location — its own fix, or a companion's when borrowing). `var`: a
    // follower shows its own over a lost link (`positioned`). (6.12.0)
    var latitude: Double?
    var longitude: Double?
    var speedMPS: Double?
    var altitudeFeet: Double?
    var courseDegrees: Double?
    var gpsSignalStatus: String

    /// Whether the master has its OWN valid GPS fix. When false, a viewer that has a fix streams a
    /// `peerGPS` message up so the master can run the flight off the companion's location. (v4.1 shared-GPS)
    let ownGPSAvailable: Bool

    /// Which GPS the flight is actually running on, from the master's view: "own" (the iPad's),
    /// "peer" (a borrowed companion fix), or "none". Lets the viewer show WHICH device's GPS is in use.
    /// (companion v2 — GPS clarity)
    let gpsSource: String

    /// The master's resolved cockpit theme ("day" / "sunlight" / "night") so the viewer renders the SAME
    /// day/sunlight/night styling as the iPad, instead of its own device theme. (companion v2 — theme parity)
    let cockpitThemeMode: String

    // Navigation state (lightweight -- full plan sent separately)
    let currentWaypointIndex: Int
    let chronometerStartTime: Date?
    let chronometerElapsed: TimeInterval

    // Aircraft info
    let aircraftRegistration: String
    let aircraftType: String

    /// The iPad's clock when it sent this. A phone before 6.2.0 judges staleness by it; since then by
    /// its own clock, when the data arrived (`CompanionConnectivityManager.lastReceivedDataAt`).
    let timestamp: Date

    /// NOW and NEXT as the iPad's Cockpit has them (`CockpitRadio`), for the phone's NOW line and RADIO.
    /// Never sent by an older iPad, nor by one with no Cockpit on screen: the phone then shows its FREQ
    /// as before (the next waypoint's frequency, else 121.50). Last and defaulted, so the sender's
    /// memberwise initialiser keeps its shape. (6.2.0)
    var nowFrequency: CompanionFrequency? = nil
    var nextFrequency: CompanionFrequency? = nil
    /// The iPad's NEXT is read from the route's radio timeline and takes `switchRadio`: a tap on the phone's
    /// NEXT switches. Nil from an older iPad, which would drop the command: the tap shows NAV, as before.
    /// (6.4.3)
    var radioSwitch: Bool? = nil
    /// The version of the device that runs the flight, and what this follower may do there. Nil from an
    /// older build, which streams everything and asks before a command. (6.12.0)
    var proto: Int? = nil
    var app: String? = nil
    var link: CompanionLinkStatus? = nil
    /// The flight just ended, for a guest who may keep it (`link.over`). (6.12.0)
    var summary: CompanionFlightSummary? = nil
    /// The flight just ended in figures, for every guest of it, whenever they joined; its line for one who may keep it.
    var review: CompanionFlightReview? = nil

    /// What a device gets before the pilot's yes, or instead of it: every field at its default, so no
    /// position, no route, no registration and no phase, and the reason. An older build shows it as no
    /// flight started. (6.12.0)
    static func withheld(_ access: CompanionLinkStatus.Access, app: String?, at now: Date) -> CompanionFlightData {
        CompanionFlightData(
            isFlightActive: false, currentPhase: "PREFLIGHT", currentPhaseRawValue: 0, isCircuitMode: false,
            engineStartTime: nil, lineUpTime: nil, landingTime: nil, alwaysUseUTC: false,
            latitude: nil, longitude: nil, speedMPS: nil, altitudeFeet: nil, courseDegrees: nil,
            // "own": a follower streams its own GPS up when the flight has none, and nobody asked for it.
            gpsSignalStatus: "unknown", ownGPSAvailable: true, gpsSource: "own", cockpitThemeMode: "day",
            currentWaypointIndex: 0, chronometerStartTime: nil, chronometerElapsed: 0,
            aircraftRegistration: "", aircraftType: "", timestamp: now,
            proto: CompanionProtocol.current, app: app, link: CompanionLinkStatus(access: access))
    }
}

/// A station and its frequency as the iPad's radio lists them: "LSGC TWR", "120.155". Plain values: the
/// Watch compiles this file too. (6.2.0)
struct CompanionFrequency: Codable, Equatable {
    let station: String
    let frequency: String
    /// Listen-only (the destination's ATIS, an aerodrome on the way): the phone tags it LISTEN. Optional: an
    /// iPad a version behind sends none. (6.4.2)
    var listen: Bool? = nil
    /// NEXT is due, and the share still to go before the iPad switches by itself, 1 to 0 (the frequency
    /// handover). Optional: an older iPad sends neither. (6.4.3)
    var due: Bool? = nil
    var dueLeft: Double? = nil

    /// The longest station or frequency taken from the wire. A frequency typed for a waypoint can carry
    /// several ("Info 124.705 / Tower 118.125 / Ground 121.900"); a station is a few words.
    static let maxLength = 64

    init(station: String, frequency: String, listen: Bool? = nil, due: Bool? = nil, dueLeft: Double? = nil) {
        self.station = station
        self.frequency = frequency
        self.listen = listen
        self.due = due
        self.dueLeft = dueLeft
    }

    /// The peer is a trust boundary: the strings are trimmed and cut to length, and an entry with no
    /// frequency throws, so it reads as absent (the flight data's decoder takes it with `try?`).
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        func text(_ key: CodingKeys) throws -> String {
            String((try c.decodeIfPresent(String.self, forKey: key) ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines).prefix(Self.maxLength))
        }
        let frequency = try text(.frequency)
        guard !frequency.isEmpty else {
            throw DecodingError.dataCorrupted(.init(codingPath: c.codingPath,
                                                    debugDescription: "a frequency needs its frequency"))
        }
        self.frequency = frequency
        station = try text(.station)
        listen = try? c.decodeIfPresent(Bool.self, forKey: .listen)
        due = try? c.decodeIfPresent(Bool.self, forKey: .due)
        // A share, kept to 0...1 whatever the wire says.
        dueLeft = (try? c.decodeIfPresent(Double.self, forKey: .dueLeft))
            .flatMap { $0 }.flatMap { $0.isFinite ? min(1, max(0, $0)) : nil }
    }
}

extension CompanionFlightData {
    /// Tolerant decoder: every field defaults, so a field skew between the independently-updated
    /// iPad (master) and iPhone (viewer) builds never throws and drops the 1 Hz update. Declared in
    /// an extension so the sender's memberwise initialiser is preserved. (ARCH — versioned contract)
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        isFlightActive = try c.decodeIfPresent(Bool.self, forKey: .isFlightActive) ?? false
        currentPhase = try c.decodeIfPresent(String.self, forKey: .currentPhase) ?? "PREFLIGHT"
        currentPhaseRawValue = try c.decodeIfPresent(Int.self, forKey: .currentPhaseRawValue) ?? 0
        isCircuitMode = try c.decodeIfPresent(Bool.self, forKey: .isCircuitMode) ?? false
        engineStartTime = try c.decodeIfPresent(Date.self, forKey: .engineStartTime)
        lineUpTime = try c.decodeIfPresent(Date.self, forKey: .lineUpTime)
        landingTime = try c.decodeIfPresent(Date.self, forKey: .landingTime)
        alwaysUseUTC = try c.decodeIfPresent(Bool.self, forKey: .alwaysUseUTC) ?? false
        // The position goes as a pair or not at all: half a coordinate is no position. Every number
        // below is bounded at the wire, so the viewer only ever draws plausible values. (see
        // CompanionWireLimits)
        let lat = try c.decodeIfPresent(Double.self, forKey: .latitude)
        let lon = try c.decodeIfPresent(Double.self, forKey: .longitude)
        if let lat, let lon, CompanionWireLimits.isValidCoordinate(latitude: lat, longitude: lon) {
            latitude = lat
            longitude = lon
        } else {
            latitude = nil
            longitude = nil
        }
        speedMPS = CompanionWireLimits.bounded(try c.decodeIfPresent(Double.self, forKey: .speedMPS),
                                               in: PlausibleRange.speedMPS)
        altitudeFeet = CompanionWireLimits.bounded(try c.decodeIfPresent(Double.self, forKey: .altitudeFeet),
                                                   in: PlausibleRange.altitudeFeet)
        courseDegrees = CompanionWireLimits.bounded(try c.decodeIfPresent(Double.self, forKey: .courseDegrees),
                                                    in: PlausibleRange.courseDegrees)
        gpsSignalStatus = try c.decodeIfPresent(String.self, forKey: .gpsSignalStatus) ?? "unknown"
        // Default true: a pre-shared-GPS master is assumed to have its own fix, so a viewer won't try to
        // source GPS for it. (v4.1 shared-GPS — backward-compatible)
        ownGPSAvailable = try c.decodeIfPresent(Bool.self, forKey: .ownGPSAvailable) ?? true
        gpsSource = try c.decodeIfPresent(String.self, forKey: .gpsSource) ?? "own"
        cockpitThemeMode = try c.decodeIfPresent(String.self, forKey: .cockpitThemeMode) ?? "day"
        // Clamp a peer-supplied index so it can never become a negative array subscript on the
        // receiver, nor overflow when the viewer looks one waypoint ahead (`index + 1` on Int.max
        // traps). The upper bound against the actual waypoint count is still checked per use.
        currentWaypointIndex = CompanionWireLimits.index(
            try c.decodeIfPresent(Int.self, forKey: .currentWaypointIndex) ?? 0)
        chronometerStartTime = try c.decodeIfPresent(Date.self, forKey: .chronometerStartTime)
        chronometerElapsed = CompanionWireLimits.bounded(
            try c.decodeIfPresent(TimeInterval.self, forKey: .chronometerElapsed),
            in: CompanionWireLimits.elapsedSeconds) ?? 0
        aircraftRegistration = try c.decodeIfPresent(String.self, forKey: .aircraftRegistration) ?? ""
        aircraftType = try c.decodeIfPresent(String.self, forKey: .aircraftType) ?? ""
        // Absent timestamp -> distantPast so a malformed update reads as stale, never as "fresh now".
        timestamp = try c.decodeIfPresent(Date.self, forKey: .timestamp) ?? Date.distantPast
        // Absent from an older iPad: the phone's FREQ as before. One the phone can't read is left out
        // rather than losing the whole update. (6.2.0)
        nowFrequency = (try? c.decodeIfPresent(CompanionFrequency.self, forKey: .nowFrequency)) ?? nil
        nextFrequency = (try? c.decodeIfPresent(CompanionFrequency.self, forKey: .nextFrequency)) ?? nil
        radioSwitch = (try? c.decodeIfPresent(Bool.self, forKey: .radioSwitch)) ?? nil
        // Absent from a build before 6.12.0. (6.12.0)
        proto = (try? c.decodeIfPresent(Int.self, forKey: .proto)) ?? nil
        app = CompanionProtocol.text((try? c.decodeIfPresent(String.self, forKey: .app)) ?? nil)
        link = (try? c.decodeIfPresent(CompanionLinkStatus.self, forKey: .link)) ?? nil
        summary = (try? c.decodeIfPresent(CompanionFlightSummary.self, forKey: .summary)) ?? nil
        review = (try? c.decodeIfPresent(CompanionFlightReview.self, forKey: .review)) ?? nil
    }
}

/// The flight in figures, as the device that ran it measured it: a guest who joined on the way, or whose phone was
/// locked, heard only a part. (p6 A, 6.12.0)
struct CompanionFlightReview: Codable, Equatable {
    var takeOff: Date?
    var landing: Date?
    var distanceMetres: Double?
    var highestMetres: Double?
    var fastestMPS: Double?
    /// Only where the pilot lets the device keep the flight: it shows where they flew.
    var line: CompanionFlightLine?

    init(takeOff: Date?, landing: Date?, distanceMetres: Double?, highestMetres: Double?, fastestMPS: Double?, line: CompanionFlightLine?) {
        (self.takeOff, self.landing, self.line) = (takeOff, landing, line)
        (self.distanceMetres, self.highestMetres, self.fastestMPS) = (distanceMetres, highestMetres, fastestMPS)
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        func number(_ key: CodingKeys, _ range: ClosedRange<Double>) -> Double? {
            CompanionWireLimits.bounded((try? c.decodeIfPresent(Double.self, forKey: key)) ?? nil, in: range)
        }
        takeOff = (try? c.decodeIfPresent(Date.self, forKey: .takeOff)) ?? nil
        landing = (try? c.decodeIfPresent(Date.self, forKey: .landing)) ?? nil
        distanceMetres = number(.distanceMetres, 0...20_000_000)
        highestMetres = number(.highestMetres, PlausibleRange.altitudeMeters)
        fastestMPS = number(.fastestMPS, PlausibleRange.speedMPS)
        line = (try? c.decodeIfPresent(CompanionFlightLine.self, forKey: .line)) ?? nil
    }
}

/// A flight's line for a picture: at most `mostPoints` places, evenly spread in time, so that the times need no room.
/// Written as one string, each value as its step from the last (the encoding of map services' polylines): some three
/// kilobytes, where the track is hundreds. Not a track to replay.
struct CompanionFlightLine: Codable, Equatable {
    struct Point: Equatable {
        var latitude: Double
        var longitude: Double
        var metres: Double
        var metresPerSecond: Double
    }

    var start: Date
    /// Seconds from one point to the next.
    var step: Double
    var path: String

    static let mostPoints = 200
    /// Latitude and longitude to a metre or so, the height to a metre, the speed to a tenth.
    private static let scales = [1e5, 1e5, 1, 10]

    init(start: Date, step: Double, points: [Point]) {
        self.start = start
        self.step = step
        var last = [0, 0, 0, 0]
        var bytes: [UInt8] = []
        for point in points.prefix(Self.mostPoints) {
            let values = zip([point.latitude, point.longitude, point.metres, point.metresPerSecond], Self.scales).map { Int(($0 * $1).rounded()) }
            for i in 0..<4 {
                var left = (values[i] - last[i]) << 1
                if values[i] < last[i] { left = ~left }
                while left >= 0x20 {
                    bytes.append(UInt8((0x20 | (left & 0x1F)) + 63))
                    left >>= 5
                }
                bytes.append(UInt8(left + 63))
            }
            last = values
        }
        path = String(decoding: bytes, as: UTF8.self)
    }

    /// The points, as far as they are ones: what isn't plausible ends the line.
    var points: [Point] {
        var out: [Point] = []
        var last = [0, 0, 0, 0], values: [Int] = []
        var value = 0, shift = 0
        for byte in path.utf8 {
            let bits = Int(byte) - 63
            guard (0..<64).contains(bits), shift < 40, out.count < Self.mostPoints else { break }
            value |= (bits & 0x1F) << shift
            shift += 5
            guard bits < 0x20 else { continue }
            values.append(value & 1 == 1 ? ~(value >> 1) : value >> 1)
            (value, shift) = (0, 0)
            guard values.count == 4 else { continue }
            for i in 0..<4 { last[i] += values[i] }
            values = []
            let p = zip(last, Self.scales).map { Double($0) / $1 }
            guard CompanionWireLimits.isValidCoordinate(latitude: p[0], longitude: p[1]), PlausibleRange.altitudeMeters.contains(p[2]),
                  PlausibleRange.speedMPS.contains(p[3]) else { break }
            out.append(Point(latitude: p[0], longitude: p[1], metres: p[2], metresPerSecond: p[3]))
        }
        return out
    }
}

/// What a guest may keep of the flight: what a logbook line needs, and no track. (t6 B, 6.12.0)
struct CompanionFlightSummary: Codable, Equatable {
    var flightId: UUID
    /// When it started: the line's date where no block time is known.
    var date: Date
    var registration: String
    var type: String
    /// The aerodromes' idents, once found.
    var from: String?
    var to: String?
    var blockOff: Date?
    var takeOff: Date?
    var landing: Date?
    var blockOn: Date?
    var landings: Int
    /// Of those, the touch-and-goes.
    var touchAndGoes: Int?

    /// No flight takes off and lands more often in a day.
    static let mostLandings = 200
    /// No flight of a light aircraft is longer.
    static let longest: TimeInterval = 86_400

    init(flightId: UUID, date: Date, registration: String, type: String, from: String?, to: String?, blockOff: Date?,
         takeOff: Date?, landing: Date?, blockOn: Date?, landings: Int, touchAndGoes: Int?) {
        (self.flightId, self.date, self.registration, self.type) = (flightId, date, registration, type)
        (self.from, self.to) = (from, to)
        (self.blockOff, self.takeOff, self.landing, self.blockOn) = (blockOff, takeOff, landing, blockOn)
        (self.landings, self.touchAndGoes) = (landings, touchAndGoes)
    }

    /// The peer is a trust boundary, and this one is written into a logbook: the texts are cut to length, a time a day
    /// away from the flight's is left out, the landings are bounded.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        flightId = try c.decode(UUID.self, forKey: .flightId)
        let date = try c.decode(Date.self, forKey: .date)
        self.date = date
        func text(_ key: CodingKeys) -> String? { CompanionProtocol.text((try? c.decodeIfPresent(String.self, forKey: key)) ?? nil) }
        func time(_ key: CodingKeys) -> Date? {
            ((try? c.decodeIfPresent(Date.self, forKey: key)) ?? nil)
                .flatMap { abs($0.timeIntervalSince(date)) <= Self.longest ? $0 : nil }
        }
        registration = text(.registration) ?? ""
        type = text(.type) ?? ""
        from = text(.from)
        to = text(.to)
        blockOff = time(.blockOff)
        takeOff = time(.takeOff)
        landing = time(.landing)
        blockOn = time(.blockOn)
        let count = { (key: CodingKeys) in CompanionWireLimits.bounded((try? c.decodeIfPresent(Int.self, forKey: key)) ?? nil, in: 0...Self.mostLandings) }
        landings = count(.landings) ?? 0
        touchAndGoes = count(.touchAndGoes).map { [landings] in min($0, landings) }
    }
}

// MARK: - Wire bounds (Master -> Viewer)

/// Bounds for the numbers the master streams to the viewer.
///
/// A paired peer is a trust boundary in this direction too. JSON carries no NaN, but 1e300 decodes
/// to a finite Double and passes every `isFinite` check, and on the viewer such a value trapped in
/// `Int(chronometerElapsed)`, spun the turn arrow's normalising loop forever on the main thread (a
/// course of 1e300 minus 360 is still 1e300), and overflowed `currentWaypointIndex + 1`. The
/// decoders of the master's snapshots bound every number here, at the wire, so the view code
/// downstream only ever sees plausible values: an optional out of range reads as absent ("---" on
/// screen), a required one falls back to its neutral value.
///
/// Lives here and not in `PlausibleRange` because these are companion-wire quantities (indices,
/// chronometer seconds), not aviation ones; the aviation bounds are `PlausibleRange`'s own.
enum CompanionWireLimits {
    /// A waypoint or checklist index, and a count of either. No plan or phase comes anywhere near.
    static let maxIndex = 10_000
    /// A chronometer, a leg time or a route time, in seconds: a week.
    static let elapsedSeconds: ClosedRange<Double> = 0...604_800
    /// A leg or route distance in NM: a leg is under half the Earth, a route may go around it once.
    static let distanceNM: ClosedRange<Double> = 0...25_000
    /// A planned ground speed in knots, as a waypoint carries it and as the viewer may set it.
    static let groundSpeedKnots: ClosedRange<Int> = 1...1_000

    static func index(_ value: Int) -> Int {
        min(max(0, value), maxIndex)
    }

    static func bounded(_ value: Double?, in range: ClosedRange<Double>) -> Double? {
        guard let value, PlausibleRange.isPlausible(value, in: range) else { return nil }
        return value
    }

    static func bounded(_ value: Int?, in range: ClosedRange<Int>) -> Int? {
        guard let value, range.contains(value) else { return nil }
        return value
    }

    static func isValidCoordinate(latitude: Double, longitude: Double) -> Bool {
        latitude.isFinite && longitude.isFinite
            && (-90.0...90.0).contains(latitude) && (-180.0...180.0).contains(longitude)
    }
}

// MARK: - Peer GPS (Viewer -> Master, when the master has no fix) — shared-GPS

/// A GPS fix streamed from the peer (the device that HAS a fix) up to the flight owner, so an owner
/// with no GPS of its own (e.g. a Wi-Fi-only iPad) can run the flight off the companion's location.
/// Raw sensor units (metres, m/s, degrees); the master converts for display. (v4.1 shared-GPS)
struct CompanionPeerGPS: Codable, Equatable {
    let latitude: Double
    let longitude: Double
    let speedMPS: Double?
    let altitudeMeters: Double?
    let courseDegrees: Double?
    let horizontalAccuracy: Double   // metres; < 0 means invalid
    let signalStatus: String
    let timestamp: Date

    init(latitude: Double, longitude: Double, speedMPS: Double?, altitudeMeters: Double?,
         courseDegrees: Double?, horizontalAccuracy: Double, signalStatus: String, timestamp: Date) {
        self.latitude = latitude
        self.longitude = longitude
        self.speedMPS = speedMPS
        self.altitudeMeters = altitudeMeters
        self.courseDegrees = courseDegrees
        self.horizontalAccuracy = horizontalAccuracy
        self.signalStatus = signalStatus
        self.timestamp = timestamp
    }

    /// Tolerant decoder so a field skew between independently-updated builds never drops the fix — EXCEPT
    /// latitude/longitude, which are required: a fix with no coordinates is useless, and defaulting them to
    /// 0 would inject a (0,0) "Null Island" position. Missing coordinates throw, so the call-site `try?`
    /// drops the message rather than borrowing a bogus fix. (shared-GPS)
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        latitude = try c.decode(Double.self, forKey: .latitude)
        longitude = try c.decode(Double.self, forKey: .longitude)
        speedMPS = try c.decodeIfPresent(Double.self, forKey: .speedMPS)
        altitudeMeters = try c.decodeIfPresent(Double.self, forKey: .altitudeMeters)
        courseDegrees = try c.decodeIfPresent(Double.self, forKey: .courseDegrees)
        horizontalAccuracy = try c.decodeIfPresent(Double.self, forKey: .horizontalAccuracy) ?? -1
        signalStatus = try c.decodeIfPresent(String.self, forKey: .signalStatus) ?? "unknown"
        timestamp = try c.decodeIfPresent(Date.self, forKey: .timestamp) ?? Date.distantPast
    }

    /// Whether the fix is geometrically usable: finite, in-range coordinates and finite motion values.
    ///
    /// A paired peer is a network trust boundary — a device on an older or modified build, or simply a
    /// buggy one, can put anything on the wire. Every other ingest path in this codebase already
    /// validates (`Flight.validatedForIngest()`, `AirportDataService`, `Navaid`, `Obstacle`,
    /// `ReportingPoint`); the companion path was the one omission. Without this an out-of-range or
    /// non-finite coordinate reaches `MKCoordinateRegion` / `MKAnnotation`, and **MapKit raises on an
    /// invalid coordinate — i.e. the navigation display crashes mid-flight.** The same point is also
    /// appended to the recorded track, corrupting the flight file so that
    /// `Flight.validatedForIngest()` then rejects it on the pilot's other devices and it silently
    /// never syncs. (SA-10)
    ///
    /// Deliberately duplicates `GeoValidation.isValidLatLon` rather than calling it: that helper
    /// lives in `Models/Flight.swift`, which is app-target only, while this file is in `Shared/`
    /// (compiled into the Watch and Widget targets too). `testPeerFixGeometryMatchesFlightIngestPredicate`
    /// asserts the two agree, so the copy cannot silently drift.
    var hasValidGeometry: Bool {
        guard latitude.isFinite, longitude.isFinite,
              (-90.0...90.0).contains(latitude),
              (-180.0...180.0).contains(longitude) else { return false }
        // Optional motion values: absent is fine (they degrade to CoreLocation's "unknown"
        // sentinels), but a present value must be both finite AND physically plausible.
        //
        // SEC-C15: finiteness alone was not enough. A peer could send a finite-but-absurd
        // `speedMPS` (1e19 passes `.isFinite` and `>= 0`), which flowed through
        // `effectiveLocation` -> `injectCompanionLocation` -> `processLocation` and reached
        // `Int(displaySmoothedSpeedMPS * 1.94384)` in LocationManager — an unconditional Swift
        // TRAP that kills the app, in flight, from a nearby paired device. Short of that, a merely
        // implausible value (50 km altitude, Mach 9) was displayed on the master's instruments and
        // written into the recorded track as if it were a real fix. SA-10 closed the coordinate-NaN
        // hole but left the magnitude one open.
        if let altitudeMeters,
           !PlausibleRange.isPlausible(altitudeMeters, in: PlausibleRange.altitudeMeters) {
            return false
        }
        if let speedMPS,
           !PlausibleRange.isPlausible(speedMPS, in: PlausibleRange.speedMPS) {
            return false
        }
        if let courseDegrees,
           !PlausibleRange.isPlausible(courseDegrees, in: PlausibleRange.courseDegrees) {
            return false
        }
        return horizontalAccuracy.isFinite
    }
}

// MARK: - Viewer hello (Viewer -> Master, on connect) — SA-26

/// What the viewer tells the master about itself when the link comes up.
///
/// SA-26: the master streams the full challenge/response text of whatever checklist it is running.
/// Pairing is one system sheet and one confirmation code, after which the devices reconnect
/// automatically whenever in proximity — so without this, someone with no subscription could pair
/// to a subscriber's iPad once and then read the entire premium checklist, phase by phase, and
/// even drive it (`nextChecklistPhase`, `revealHiddenItems`) without touching the iPad. Proximity
/// to a subscriber substituted for a subscription.
///
/// This is defence in depth, not a server gap: the paid content is legitimately on the paying
/// device. A legitimate single user's iPhone shares the subscriber's Apple ID and reports
/// `isSubscribed: true`, so the normal second-screen workflow is unaffected.
///
/// The claim decides nothing since 6.12.0: a boolean the peer states about itself proves nothing, so the
/// words follow the pilot's answer and the leading device's own entitlement (`CompanionTextRule`). An iPad
/// before that still reads it, so the viewer keeps sending it, truthfully.
struct CompanionViewerHello: Codable, Equatable {
    /// Whether the viewer device itself holds a premium entitlement.
    let isSubscribed: Bool
    /// The follower's version and kind ("phone", "pad"). A hello without `proto` comes from a build before
    /// 6.12.0, which can be the pilot's own second screen and never a guest. (6.12.0)
    var proto: Int? = nil
    var app: String? = nil
    var device: String? = nil

    init(isSubscribed: Bool, proto: Int? = nil, app: String? = nil, device: String? = nil) {
        self.isSubscribed = isSubscribed
        self.proto = proto
        self.app = app
        self.device = device
    }

    /// Tolerant decode, but note the DEFAULT IS FALSE: an older viewer that does not send this
    /// message, or a malformed one, is treated as unentitled and gets the redacted stream. Failing
    /// closed here costs an old viewer some text; failing open would defeat the whole check.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        isSubscribed = try c.decodeIfPresent(Bool.self, forKey: .isSubscribed) ?? false
        proto = (try? c.decodeIfPresent(Int.self, forKey: .proto)) ?? nil
        app = CompanionProtocol.text((try? c.decodeIfPresent(String.self, forKey: .app)) ?? nil)
        device = CompanionProtocol.text((try? c.decodeIfPresent(String.self, forKey: .device)) ?? nil)
    }
}

// MARK: - Companion stream timing

/// The companion link's clocks, in seconds.
enum CompanionTiming {
    /// The ~1 Hz stream's freshness window. Its two uses are coupled to that cadence so they can't drift
    /// apart: a borrowed peer GPS fix older than this is stale (GPSSourceElection.maxFixAge), and the
    /// viewer shows frozen data once the last flight data is this old (CompanionFlightView.isDataStale).
    /// (companion v2)
    static let streamStaleAfter: TimeInterval = 5

    /// Either side ends the link after this long without a frame from the peer. It was the stale window
    /// above, 5 s: with the viewer's keep-alive every 2 s, two datagrams lost or late in a row (UDP over
    /// a radio shared with the infrastructure Wi-Fi, a busy main thread on the iPad) dropped the link,
    /// and each drop costs a new browse and connection while the phone shows the link lost. The stale
    /// banner still comes at 5 s; the link goes at 10. (6.1.0)
    static let linkSilenceLimit: TimeInterval = 10

    /// Viewer: a new connection that has heard nothing from the iPad within this is given up and the
    /// phone looks again. The iPad streams from the moment it takes a connection, so one that stays
    /// silent this long went to a listener that is gone (the phone's browse can find the publish the
    /// iPad is tearing down). (6.1.0)
    static let firstFrameLimit: TimeInterval = 5

    /// Viewer: a browse that has found no iPad within this is started afresh, the pause before it
    /// growing each time (`CompanionConnectivityManager.viewerRetryDelay`). One that hung used to wait
    /// for as long as the phone stayed in the foreground. (6.2.0)
    static let browseWatchdog: TimeInterval = 15

    /// Either side: a send that has not gone within this is a failed send, and the next goes. A send on
    /// a connection that never became ready can wait for good, and the messages behind it with it. As
    /// long as the first-frame limit, so the viewer's first ping, which sets up the connection, is not
    /// cut short before the connection would be given up anyway. (6.2.0)
    static let sendLimit: TimeInterval = 5

    /// Master: an unchanged plan or checklist snapshot goes again this often. Both are sent when they
    /// change, and a datagram lost over UDP is not resent: the phone kept a stale check or plan until
    /// the next change. (6.1.0)
    static let snapshotRefresh: TimeInterval = 3

    /// Viewer: how long the Companion screen stays up after the link dropped, its "connection lost"
    /// banner on, while the phone looks for the iPad again. Looking again used to show the phone's
    /// ground screen for the length of the browse, which flashed on every short drop. Past this the
    /// phone goes back to its own screens and keeps looking. (6.1.0)
    static let reconnectGrace: TimeInterval = 30

    /// The same with a flight running on the other device: 30 s took the page, and the position it goes on showing
    /// from this device's GPS, away in the middle of the flight. "Go Standalone" leaves it sooner. (6.12.0)
    static let flightGrace: TimeInterval = 30 * 60

    static func grace(inFlight: Bool) -> TimeInterval { inFlight ? flightGrace : reconnectGrace }

    /// Leader: a device whose hello has not said its version within this runs an older AéroCheck. The
    /// hello goes at connect and every 2 s, so a lost one has had a second chance. (6.12.0)
    static let helloLimit: TimeInterval = 3

    /// Leader: how often a device still waiting for the pilot's answer hears so, which keeps its link up.
    static let waitingInterval: TimeInterval = 2
}

// MARK: - GPS source election — shared-GPS

/// Which GPS feeds the flight owner.
enum CompanionGPSSource: String, Equatable {
    case own    // the owner's own device fix
    case peer   // a companion's fix, borrowed over the link
    case none   // no usable fix anywhere
}

/// Pure, testable policy deciding the owner's effective GPS source: prefer the owner's OWN fix when it
/// is valid + fresh, otherwise a recent peer fix. The freshness window doubles as hysteresis — a fix
/// "stays valid" across a few missed updates, so the source doesn't flap on a momentary blip.
/// (v4.1 shared-GPS — runs below iOS 26, hence testable.)
struct GPSSourceElection {
    /// Max age (seconds) for a fix to still count as fresh — the shared companion-stream window.
    var maxFixAge: TimeInterval = CompanionTiming.streamStaleAfter
    /// Max horizontal accuracy (metres) for a fix to count as valid (a negative accuracy is invalid).
    var maxAccuracy: Double = 100

    func isValid(accuracy: Double?, age: TimeInterval?) -> Bool {
        guard let accuracy, accuracy.isFinite, accuracy >= 0, accuracy <= maxAccuracy,
              let age, age.isFinite, age >= 0, age <= maxFixAge else { return false }
        return true
    }

    /// Validity of a peer fix: the accuracy/age policy above PLUS the fix's own geometry.
    ///
    /// `isValid(accuracy:age:)` inspects only accuracy and age, so a peer could pair a plausible
    /// 10 m accuracy with a nonsense coordinate and be elected. Election is the last gate before
    /// `effectiveLocation` builds a `CLLocation` from the raw wire values and feeds it into the
    /// flight pipeline, so the geometry has to be checked here too. (SA-10)
    func isPeerFixValid(_ fix: CompanionPeerGPS?, age: TimeInterval?) -> Bool {
        guard let fix, fix.hasValidGeometry else { return false }
        return isValid(accuracy: fix.horizontalAccuracy, age: age)
    }

    /// Elect the source from the current validity of each side. Own always wins when valid.
    func elect(ownValid: Bool, peerValid: Bool) -> CompanionGPSSource {
        if ownValid { return .own }
        if peerValid { return .peer }
        return .none
    }
}

// MARK: - Flight Plan Snapshot (Master -> Viewer, on connect + on change)

/// Full flight plan state sent when companion connects or plan changes
struct CompanionFlightPlanSnapshot: Codable, Equatable {
    let planId: UUID
    let planName: String
    let waypoints: [CompanionWaypoint]
    let currentWaypointIndex: Int
    let totalDistance: Double
    let totalEET: TimeInterval
    let plannedDepartureTime: Date?
    let chronometerStartTime: Date?
    /// The aerodrome the master diverted to, when it did. Optional and last, so a viewer on an older
    /// build ignores it and a snapshot from an older master decodes as "no diversion". (v5.1)
    var diversion: CompanionWaypoint? = nil
    /// This iPad takes `divert` and `resumeRoute`. False from an older iPad, which never sends the field
    /// and would drop the commands: the phone then offers no Divert. (6.2.0)
    var supportsDivert: Bool = false

    // `==` compares everything, ETOs and times over included: the master sends a snapshot when it
    // differs from the last one sent. It compared the plan id, the waypoint count, the current index
    // and the diversion only, the same trap as `FlightPlan ==`. (6.1.0)
}

/// A waypoint in the companion flight plan snapshot
struct CompanionWaypoint: Codable, Identifiable, Equatable {
    let id: UUID
    let name: String
    let latitude: Double
    let longitude: Double
    let altitude: Double?
    let frequency: String?
    let magneticCourse: Double?
    let distance: Double?
    let plannedGroundSpeed: Int?
    let estimatedElapsedTime: TimeInterval?
    let legEETExtra: TimeInterval?
    let cumulativeEET: TimeInterval?
    let estimatedTimeOver: Date?
    let actualTimeOver: Date?
    let remarks: String
}

extension CompanionFlightPlanSnapshot {
    /// The synthesised decoder's keys and strictness, with the numbers bounded (CompanionWireLimits).
    /// Declared in an extension so the sender's memberwise initialiser is preserved.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        planId = try c.decode(UUID.self, forKey: .planId)
        planName = try c.decode(String.self, forKey: .planName)
        waypoints = try c.decode([CompanionWaypoint].self, forKey: .waypoints)
        currentWaypointIndex = CompanionWireLimits.index(try c.decode(Int.self, forKey: .currentWaypointIndex))
        totalDistance = CompanionWireLimits.bounded(try c.decode(Double.self, forKey: .totalDistance),
                                                    in: CompanionWireLimits.distanceNM) ?? 0
        totalEET = CompanionWireLimits.bounded(try c.decode(TimeInterval.self, forKey: .totalEET),
                                               in: CompanionWireLimits.elapsedSeconds) ?? 0
        plannedDepartureTime = try c.decodeIfPresent(Date.self, forKey: .plannedDepartureTime)
        chronometerStartTime = try c.decodeIfPresent(Date.self, forKey: .chronometerStartTime)
        diversion = try c.decodeIfPresent(CompanionWaypoint.self, forKey: .diversion)
        supportsDivert = (try? c.decodeIfPresent(Bool.self, forKey: .supportsDivert)) ?? false
    }
}

extension CompanionWaypoint {
    /// Same keys and strictness as the synthesised decoder, numbers bounded (CompanionWireLimits).
    ///
    /// The coordinate is kept as sent: a waypoint cannot be dropped (the viewer sends indices back,
    /// `recordATO(waypointIndex:)`), so `hasValidCoordinate` tells the view whether to trust it.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        latitude = try c.decode(Double.self, forKey: .latitude)
        longitude = try c.decode(Double.self, forKey: .longitude)
        altitude = CompanionWireLimits.bounded(try c.decodeIfPresent(Double.self, forKey: .altitude),
                                               in: PlausibleRange.altitudeFeet)
        frequency = try c.decodeIfPresent(String.self, forKey: .frequency)
        magneticCourse = CompanionWireLimits.bounded(try c.decodeIfPresent(Double.self, forKey: .magneticCourse),
                                                     in: PlausibleRange.courseDegrees)
        distance = CompanionWireLimits.bounded(try c.decodeIfPresent(Double.self, forKey: .distance),
                                               in: CompanionWireLimits.distanceNM)
        plannedGroundSpeed = CompanionWireLimits.bounded(try c.decodeIfPresent(Int.self, forKey: .plannedGroundSpeed),
                                                         in: CompanionWireLimits.groundSpeedKnots)
        estimatedElapsedTime = CompanionWireLimits.bounded(
            try c.decodeIfPresent(TimeInterval.self, forKey: .estimatedElapsedTime), in: CompanionWireLimits.elapsedSeconds)
        legEETExtra = CompanionWireLimits.bounded(
            try c.decodeIfPresent(TimeInterval.self, forKey: .legEETExtra), in: CompanionWireLimits.elapsedSeconds)
        cumulativeEET = CompanionWireLimits.bounded(
            try c.decodeIfPresent(TimeInterval.self, forKey: .cumulativeEET), in: CompanionWireLimits.elapsedSeconds)
        estimatedTimeOver = try c.decodeIfPresent(Date.self, forKey: .estimatedTimeOver)
        actualTimeOver = try c.decodeIfPresent(Date.self, forKey: .actualTimeOver)
        remarks = try c.decode(String.self, forKey: .remarks)
    }

    /// Whether the waypoint's coordinate can be navigated to (finite, in range).
    var hasValidCoordinate: Bool {
        CompanionWireLimits.isValidCoordinate(latitude: latitude, longitude: longitude)
    }
}

// MARK: - Commands (Viewer -> Master)

/// Commands sent from iPhone companion to iPad master
enum CompanionCommand: Codable {
    case recordATO(waypointIndex: Int)
    case updateGroundSpeed(waypointIndex: Int, newGS: Int)
    case advanceWaypoint
    case goToPreviousWaypoint
    case startChronometer
    case resetChronometer
    case ping
    // Companion v2 — synced checklist control (the iPhone drives the iPad's shared checklist).
    case advanceChecklistItem
    case nextChecklistPhase
    case previousChecklistPhase
    case revealHiddenItems   // hold-to-reveal hidden (memorizable) items — reveals on BOTH devices
    // CHECK and DEFER as on the iPad (v6.0 review, decision 2). An older iPad can't decode these and
    // drops them, so the viewer only offers them when the snapshot says `supportsDefer`.
    case deferChecklistItem
    case checkDeferredItem(phaseRawValue: Int, itemId: String)
    // A deferred check run from the phone, and a tap on a checked row, as on the iPad (v6.0 review,
    // J1 and K-C). Same release as the two above, so `supportsDefer` covers them too.
    case checkInDeferredCheck(phaseRawValue: Int)
    case deferInDeferredCheck(phaseRawValue: Int)
    /// Reopens a checked item of the current phase alone, or checks it again. By id and phase, so a tap
    /// on a row the iPad has since moved past does nothing rather than toggle another item.
    case toggleChecklistItem(phaseRawValue: Int, itemId: String)
    // A memory check confirmed from the phone, or taken back within its six seconds (6.1). An older iPad
    // drops them, so the viewer only offers them when the snapshot says `supportsMemoryConfirm`. By
    // phase, so a tap arriving after the iPad moved on confirms nothing else.
    case confirmMemoryCheck(phaseRawValue: Int)
    case undoMemoryCheck(phaseRawValue: Int)
    // ✓ DONE · NEXT: the current memory check confirmed and the next one opened, in one tap, as the
    // iPad's checklist page does it (6.1). `undoMemoryCheck` takes both back. Sent only to an iPad whose
    // snapshot names where it goes (`memoryCheckNextRawValue`); an older one drops it.
    case confirmMemoryCheckAndNext(phaseRawValue: Int)
    // The check slot's tap, from the phone's NAV screen (6.1, cues from the flight): by the phase it names
    // and what it does, so a tap arriving after the iPad's slot changed does nothing. Sent only to an iPad
    // whose snapshot says `supportsFlightCues`; an older one drops it.
    case checkSlotTap(phaseRawValue: Int, action: String)
    // The landed card answered from the phone (6.1, M4): "yes", "notSure" or "next", for that card only.
    case answerLandedCard(cardId: UUID, answer: String)
    // Divert from the phone (6.2.0): go to this field instead of the rest of the route, through the
    // iPad's own Divert sheet (the route's destination is "direct to" there, as on the iPad), and back
    // onto the route. Sent only to an iPad whose plan snapshot says `supportsDivert`; an older one
    // cannot decode them and drops them, the link untouched.
    case divert(field: CompanionDivertField)
    case resumeRoute
    // NEW CIRCUIT from the phone (6.3.0): the end of a circuits flight's after landing check, on to the check
    // before departure on a new lap. Sent only while the iPad's checklist snapshot says `offersNewCircuit`;
    // an older iPad never says it, and would drop the command, the link untouched.
    case newCircuit
    // The frequency handover from the phone (6.4.3): a tap on NEXT, by the frequency the phone showed there,
    // so a tap arriving after the iPad's NEXT moved on does nothing; and its UNDO, of that switch only. Sent
    // only while the flight data says `radioSwitch`; an older iPad never says it.
    case switchRadio(frequency: String)
    case undoRadioSwitch(frequency: String)
    // CHECK and DEFER bound to the item the phone showed (6.11.1): by the phase and the highlighted index of
    // the phone's last snapshot, so a second tap before the next snapshot, or a tap crossing one on the iPad,
    // does nothing rather than tick an item nobody read. Sent only to an iPad whose snapshot says
    // `supportsItemBoundCheck`; an older one drops them, and gets the bare commands above. (review ST11-02)
    case checkChecklistItem(phaseRawValue: Int, index: Int)
    case deferChecklistItemAt(phaseRawValue: Int, index: Int)
    // A pick in the phase list (6.12.0), with the answer to the Cockpit's question about the checks it leaves
    // (`openItems`: "defer", "done", or "none" when nothing was asked); and NEXT, bound to the phase it was
    // tapped in, so two devices tapping it don't go two phases on. Sent only to a device whose snapshot has a
    // `phaseList`: an older one drops them, and gets `nextChecklistPhase`.
    case jumpToPhase(phaseRawValue: Int, openItems: String)
    case nextPhase(phaseRawValue: Int)
}

/// What the phase list of a follower needs: each phase's state, and what the Cockpit's question about a jump is
/// asked from. No checklist text. Sent to the pilot's own device only. (6.12.0)
struct CompanionPhaseList: Codable, Equatable {
    /// The app's `PhaseCompletionStatus`, one per phase in flight order (opaque here: the Watch compiles this file).
    let statuses: [String]
    /// The phases whose check is still to do, as a jump over them counts them.
    let undone: [Int]
    /// Nothing is ticked in the current phase: a jump leaves its whole check, not some items.
    let leavingUntouched: Bool
    /// The Cockpit asks about a jump over two checks or more (step by step on).
    let asks: Bool
}

/// The field the phone picked to divert to, as its own airport data has it: enough for the iPad to
/// divert without a lookup of its own. The iPad still prefers its own record of the ident when it has
/// one. Plain values: the Watch compiles this file too. (6.2.0)
struct CompanionDivertField: Codable, Equatable {
    let ident: String
    let name: String
    let latitude: Double
    let longitude: Double
    let elevationFeet: Double?
    /// The field's contact frequency, when the phone knows one ("AFIS 120.155").
    let frequency: String?

    /// Longest ident and name taken from the wire. OurAirports' idents are at most 7 characters
    /// ("CH-0012"); a name a few dozen.
    static let maxIdentLength = 12
    static let maxNameLength = 80
    static let maxFrequencyLength = 32

    init(ident: String, name: String, latitude: Double, longitude: Double, elevationFeet: Double?,
         frequency: String?) {
        self.ident = ident
        self.name = name
        self.latitude = latitude
        self.longitude = longitude
        self.elevationFeet = elevationFeet
        self.frequency = frequency
    }

    /// The peer is a trust boundary: this field goes into the plan, the nav log and the thread. A field
    /// with no ident or no usable position throws, so the command is dropped at the wire, as a peer
    /// fix without coordinates is; the strings are cut to length and an implausible elevation reads
    /// as unknown.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        func text(_ key: CodingKeys, max: Int) throws -> String? {
            try c.decodeIfPresent(String.self, forKey: key).map {
                String($0.trimmingCharacters(in: .whitespacesAndNewlines).prefix(max))
            }
        }
        let ident = try text(.ident, max: Self.maxIdentLength) ?? ""
        let latitude = try c.decode(Double.self, forKey: .latitude)
        let longitude = try c.decode(Double.self, forKey: .longitude)
        guard Self.isNavigable(ident: ident, latitude: latitude, longitude: longitude) else {
            throw DecodingError.dataCorrupted(.init(codingPath: c.codingPath,
                                                    debugDescription: "a divert field needs an ident and a position"))
        }
        self.ident = ident
        self.latitude = latitude
        self.longitude = longitude
        name = try text(.name, max: Self.maxNameLength) ?? ""
        elevationFeet = CompanionWireLimits.bounded(try c.decodeIfPresent(Double.self, forKey: .elevationFeet),
                                                    in: PlausibleRange.fieldElevationFeet)
        frequency = try text(.frequency, max: Self.maxFrequencyLength).flatMap { $0.isEmpty ? nil : $0 }
    }

    /// An ident and a coordinate that can be navigated to.
    var isNavigable: Bool { Self.isNavigable(ident: ident, latitude: latitude, longitude: longitude) }

    static func isNavigable(ident: String, latitude: Double, longitude: Double) -> Bool {
        !ident.isEmpty && CompanionWireLimits.isValidCoordinate(latitude: latitude, longitude: longitude)
    }
}

/// The landed card, as the phone shows it over its screen (6.1, M4). Plain values: the Watch compiles this
/// file too.
struct CompanionLandedCard: Codable, Equatable {
    let id: UUID
    let aerodrome: String?
    let touchdown: Date
    /// The landing check was done before touchdown: nothing to ask, only on to AFTER LANDING.
    let landingCheckSettled: Bool
}

/// A check deferred whole (v6.0 review, J1): what the viewer's deferred list shows, and what it needs to
/// run it. The title and counts carry no checklist text and always go; the items, like the rest, only
/// to a viewer entitled to them (SA-26).
struct CompanionDeferredCheck: Codable, Equatable {
    let phaseRawValue: Int
    let phaseTitle: String
    let remaining: Int
    let total: Int
    let items: [CompanionChecklistItem]
    let highlightedIndex: Int
    let deferredItemIds: [String]
    /// A memory check (its items hidden): confirmed from memory with DONE, where a list is RUN. False
    /// from an older iPad. (6.1)
    var fromMemory: Bool = false
}

extension CompanionDeferredCheck {
    /// Same keys and strictness as the synthesised decoder, the counts bounded (CompanionWireLimits).
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        phaseRawValue = try c.decode(Int.self, forKey: .phaseRawValue)
        phaseTitle = try c.decode(String.self, forKey: .phaseTitle)
        remaining = CompanionWireLimits.index(try c.decode(Int.self, forKey: .remaining))
        total = CompanionWireLimits.index(try c.decode(Int.self, forKey: .total))
        items = try c.decode([CompanionChecklistItem].self, forKey: .items)
        highlightedIndex = CompanionWireLimits.index(try c.decode(Int.self, forKey: .highlightedIndex))
        deferredItemIds = try c.decode([String].self, forKey: .deferredItemIds)
        fromMemory = try c.decodeIfPresent(Bool.self, forKey: .fromMemory) ?? false
    }
}

/// One phase's deferred items, for the viewer's deferred list. Sent only to a viewer entitled to the
/// checklist's text (SA-26). (v6.0 review, decision 2)
struct CompanionDeferredGroup: Codable, Equatable {
    let phaseRawValue: Int
    let phaseTitle: String
    let items: [CompanionChecklistItem]
}

// MARK: - Checklist Snapshot (Master -> Viewer)

/// A single checklist line, mirrored to the viewer for display.
struct CompanionChecklistItem: Codable, Identifiable, Equatable {
    let id: String
    let challenge: String
    let response: String
    let isHeader: Bool
}

/// The master's current checklist phase + its visible items + which item is highlighted, so the iPhone
/// can show and advance the same checklist the iPad is on. (companion v2 — synced checklist)
struct CompanionChecklistSnapshot: Codable, Equatable {
    let phaseTitle: String        // e.g. "Preflight Check"
    let phaseRawValue: Int        // ChecklistPhase.rawValue, for ordering/skip awareness
    let highlightedIndex: Int     // index into `items` of the currently highlighted line
    let visibleCount: Int         // number of non-header items (for "x / y" progress)
    let completedCount: Int       // how many items have been worked through
    let items: [CompanionChecklistItem]
    /// Count of memorizable items currently HIDDEN (learning mode off, not yet revealed). > 0 → the
    /// viewer shows the same "Hidden Checklist Content" placeholder as the iPad. 0 once revealed.
    /// (companion v2 — hidden-content parity)
    let hiddenItemCount: Int
    /// The items of this phase deferred rather than checked, so the viewer draws them as the iPad
    /// does instead of as done. (v6.0 review, B2)
    let deferredItemIds: [String]
    /// Every deferred item still to check, all phases together: the iPad's deferred-items row.
    let deferredItemCount: Int
    /// The deferred items themselves, by phase, so the viewer can list and check them. Empty for a
    /// viewer not entitled to the text. (v6.0 review, decision 2)
    let deferredGroups: [CompanionDeferredGroup]
    /// Items of this phase not checked yet, for the viewer's review before NEXT (the count also goes to
    /// an unentitled viewer, which has no item text to list).
    let openItemCount: Int
    /// This iPad takes `deferChecklistItem`, `checkDeferredItem` and the deferred-check and toggle
    /// commands. False from an older iPad, which never sends the field. (v6.0 review, decision 2)
    let supportsDefer: Bool
    /// Checks deferred whole, in flight order. (v6.0 review, J1)
    let deferredChecks: [CompanionDeferredCheck]
    /// The current check is a memory check as the iPad shows it (every item hidden, none revealed), and
    /// whether it is confirmed yet. The viewer's thumb bar then reads ✓ <CHECK> DONE, as the iPad's. (6.1)
    let memoryCheck: Bool
    let memoryCheckDone: Bool
    /// This iPad takes `confirmMemoryCheck` and `undoMemoryCheck`. False from an older iPad. (6.1)
    let supportsMemoryConfirm: Bool
    /// Where the iPad's ✓ DONE goes on to in the same tap (`confirmMemoryCheckAndNext`), as a
    /// `ChecklistPhase` raw value. Nil when it only confirms (the phase's own action still to press, the
    /// last check), and from an iPad that has no one-tap (it only takes `confirmMemoryCheck`). (6.1)
    let memoryCheckNextRawValue: Int?
    /// The iPad's check slot, encoded (the app's `CheckSlot`; opaque here, since the Watch compiles this
    /// file): the phone's NAV screen draws it and sends its tap. Nil outside a flight. (6.1, cues)
    let checkSlotData: Data?
    /// The landed card, while it is up on the iPad. (6.1, M4)
    let landedCard: CompanionLandedCard?
    /// This iPad takes `checkSlotTap` and `answerLandedCard`. False from an older iPad. (6.1)
    let supportsFlightCues: Bool
    /// The iPad offers NEW CIRCUIT now, in NEXT's place (the end of a circuits flight's after landing
    /// check), and takes `newCircuit`. False from an older iPad, whose phone keeps NEXT. (6.3.0)
    let offersNewCircuit: Bool
    /// This iPad takes `checkChecklistItem` and `deferChecklistItemAt`. False from an older iPad. (review ST11-02)
    let supportsItemBoundCheck: Bool
    /// The phase list, on the pilot's own device; and this device takes `jumpToPhase` and `nextPhase`. Nil for a
    /// guest, and from a device before 6.12.0.
    let phaseList: CompanionPhaseList?
    /// A Pro aircraft's checklist, whose words a guest reads thanks to the pilot's AéroCheck Pro: the guest's screen says
    /// so. (t5 A, 6.12.0)
    let shownByPro: Bool

    init(phaseTitle: String, phaseRawValue: Int, highlightedIndex: Int, visibleCount: Int,
         completedCount: Int, items: [CompanionChecklistItem], hiddenItemCount: Int,
         deferredItemIds: [String] = [], deferredItemCount: Int = 0,
         deferredGroups: [CompanionDeferredGroup] = [], openItemCount: Int = 0, supportsDefer: Bool = false,
         deferredChecks: [CompanionDeferredCheck] = [], memoryCheck: Bool = false, memoryCheckDone: Bool = false,
         supportsMemoryConfirm: Bool = false, memoryCheckNextRawValue: Int? = nil,
         checkSlotData: Data? = nil, landedCard: CompanionLandedCard? = nil, supportsFlightCues: Bool = false,
         offersNewCircuit: Bool = false, supportsItemBoundCheck: Bool = false,
         phaseList: CompanionPhaseList? = nil, shownByPro: Bool = false) {
        self.phaseTitle = phaseTitle
        self.phaseRawValue = phaseRawValue
        self.highlightedIndex = highlightedIndex
        self.visibleCount = visibleCount
        self.completedCount = completedCount
        self.items = items
        self.hiddenItemCount = hiddenItemCount
        self.deferredItemIds = deferredItemIds
        self.deferredItemCount = deferredItemCount
        self.deferredGroups = deferredGroups
        self.openItemCount = openItemCount
        self.supportsDefer = supportsDefer
        self.deferredChecks = deferredChecks
        self.memoryCheck = memoryCheck
        self.memoryCheckDone = memoryCheckDone
        self.supportsMemoryConfirm = supportsMemoryConfirm
        self.memoryCheckNextRawValue = memoryCheckNextRawValue
        self.checkSlotData = checkSlotData
        self.landedCard = landedCard
        self.supportsFlightCues = supportsFlightCues
        self.offersNewCircuit = offersNewCircuit
        self.supportsItemBoundCheck = supportsItemBoundCheck
        self.phaseList = phaseList
        self.shownByPro = shownByPro
    }

    /// Tolerant decoder: every field defaults so a field skew between independently-updated builds never
    /// drops the checklist update. (ARCH — versioned contract) The index and the counts are bounded
    /// like the rest of the master's stream (CompanionWireLimits).
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let index = CompanionWireLimits.index
        phaseTitle = try c.decodeIfPresent(String.self, forKey: .phaseTitle) ?? ""
        phaseRawValue = try c.decodeIfPresent(Int.self, forKey: .phaseRawValue) ?? 0
        highlightedIndex = index(try c.decodeIfPresent(Int.self, forKey: .highlightedIndex) ?? 0)
        visibleCount = index(try c.decodeIfPresent(Int.self, forKey: .visibleCount) ?? 0)
        completedCount = index(try c.decodeIfPresent(Int.self, forKey: .completedCount) ?? 0)
        items = try c.decodeIfPresent([CompanionChecklistItem].self, forKey: .items) ?? []
        hiddenItemCount = index(try c.decodeIfPresent(Int.self, forKey: .hiddenItemCount) ?? 0)
        // Absent from an iPad on 5.x or 6.0: nothing deferred, as that iPad knew no better.
        deferredItemIds = try c.decodeIfPresent([String].self, forKey: .deferredItemIds) ?? []
        deferredItemCount = index(try c.decodeIfPresent(Int.self, forKey: .deferredItemCount) ?? 0)
        deferredGroups = try c.decodeIfPresent([CompanionDeferredGroup].self, forKey: .deferredGroups) ?? []
        openItemCount = index(try c.decodeIfPresent(Int.self, forKey: .openItemCount) ?? 0)
        supportsDefer = try c.decodeIfPresent(Bool.self, forKey: .supportsDefer) ?? false
        deferredChecks = try c.decodeIfPresent([CompanionDeferredCheck].self, forKey: .deferredChecks) ?? []
        // Absent from an iPad before 6.1: no memory check to confirm, as that iPad counted it done.
        memoryCheck = try c.decodeIfPresent(Bool.self, forKey: .memoryCheck) ?? false
        memoryCheckDone = try c.decodeIfPresent(Bool.self, forKey: .memoryCheckDone) ?? false
        supportsMemoryConfirm = try c.decodeIfPresent(Bool.self, forKey: .supportsMemoryConfirm) ?? false
        // Absent from a 6.1 iPad without the one tap: ✓ DONE only confirms, and NEXT follows.
        memoryCheckNextRawValue = try c.decodeIfPresent(Int.self, forKey: .memoryCheckNextRawValue)
        // Absent from an iPad without the cues: no slot on the phone, no landed card. A card this build
        // can't read is left out rather than losing the whole snapshot.
        checkSlotData = try? c.decodeIfPresent(Data.self, forKey: .checkSlotData)
        landedCard = try? c.decodeIfPresent(CompanionLandedCard.self, forKey: .landedCard)
        supportsFlightCues = (try? c.decodeIfPresent(Bool.self, forKey: .supportsFlightCues)) ?? false
        // Absent from an iPad before 6.3.0: NEXT, as that iPad goes on to the parking check.
        offersNewCircuit = (try? c.decodeIfPresent(Bool.self, forKey: .offersNewCircuit)) ?? false
        // Absent from an iPad before 6.11.1: the bare CHECK and DEFER. (review ST11-02)
        supportsItemBoundCheck = (try? c.decodeIfPresent(Bool.self, forKey: .supportsItemBoundCheck)) ?? false
        phaseList = (try? c.decodeIfPresent(CompanionPhaseList.self, forKey: .phaseList)) ?? nil
        shownByPro = (try? c.decodeIfPresent(Bool.self, forKey: .shownByPro)) ?? false
    }
}
