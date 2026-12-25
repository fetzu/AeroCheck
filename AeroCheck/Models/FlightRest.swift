import CoreLocation
import Foundation

/// A flight left open that the device rests with: the engine is off, or the aircraft has stood still long after a
/// landing, and nobody has pressed END FLIGHT. The flight keeps every time it has; the screen may lock, the GPS keeps
/// a coarse watch, the Companion link is let go. (review PF11-01, 6.12.0)
struct FlightRest: Equatable {
    enum Reason: Equatable {
        case engineStopped(Date)
        case landed(Date)

        /// When the flight's clock stops on the lock screen's card.
        var time: Date {
            switch self {
            case .engineStopped(let time), .landed(let time): return time
            }
        }
    }

    let flightId: UUID
    let reason: Reason
    let since: Date
}

/// What the fixes say of the aircraft's movement, on the ground and in the air.
struct FlightMotion: Equatable {
    /// 5 kt: a taxi. Pushed by hand is slower, and shows in the distance.
    static let movingSpeed: CLLocationSpeed = 2.5
    /// A parked device's fixes wander less than this, once their own accuracies are allowed for.
    static let wander: CLLocationDistance = 25
    /// Older than this, a fix is Core Location's memory, not a position.
    static let oldestFix: TimeInterval = 60

    private var anchor: CLLocation?
    private(set) var lastMovement: Date?
    private(set) var lastFix: Date?
    /// The last speed measured, in m/s.
    private(set) var lastSpeed: CLLocationSpeed = 0

    /// Whether this fix shows movement since the last place the aircraft stood. The first fix shows none.
    @discardableResult
    mutating func note(_ fix: CLLocation, now: Date) -> Bool {
        guard fix.horizontalAccuracy >= 0, abs(fix.timestamp.timeIntervalSince(now)) <= Self.oldestFix else { return false }
        lastFix = now
        if fix.speed >= 0 { lastSpeed = fix.speed }
        guard let anchor else {
            anchor = fix
            if fix.speed >= Self.movingSpeed { lastMovement = now }
            return fix.speed >= Self.movingSpeed
        }
        let reach = max(Self.wander, anchor.horizontalAccuracy + fix.horizontalAccuracy)
        guard fix.speed >= Self.movingSpeed || fix.distance(from: anchor) > reach else {
            if fix.horizontalAccuracy < anchor.horizontalAccuracy { self.anchor = fix }
            return false
        }
        self.anchor = fix
        lastMovement = now
        return true
    }
}

/// When a flight left open lets the device rest. Pure. (s2 A)
enum FlightRestRule {
    static let afterEngineStop: TimeInterval = 5 * 60
    static let afterLanding: TimeInterval = 20 * 60
    static let reminderAfter: TimeInterval = 30 * 60
    /// Without the engine's tap, the GPS has to say that the aircraft stands: a landing, then no fix at all, may be a
    /// take-off the device didn't see.
    static let freshFix: TimeInterval = 2 * 60
    /// 30 kt: the last fix before the GPS went quiet was no taxi.
    static let flyingSpeed: CLLocationSpeed = 15

    /// `lastUse`: the last touch, or the app's launch.
    static func reason(engineStop: Date?, landing: Date?, motion: FlightMotion, lastUse: Date?, now: Date) -> FlightRest.Reason? {
        guard motion.lastSpeed < flyingSpeed else { return nil }
        func quiet(since time: Date, for length: TimeInterval) -> Bool {
            let from = [time, motion.lastMovement, lastUse].compactMap { $0 }.max() ?? time
            return now.timeIntervalSince(from) >= length
        }
        if let engineStop, quiet(since: engineStop, for: afterEngineStop) { return .engineStopped(engineStop) }
        if engineStop == nil, let landing, let fix = motion.lastFix, now.timeIntervalSince(fix) <= freshFix,
           quiet(since: landing, for: afterLanding) { return .landed(landing) }
        return nil
    }
}

/// The one notification of a flight left open, kept over a relaunch: given once, never again for that flight. (s3 C)
struct OpenFlightReminder: Codable, Equatable {
    let flightId: UUID
    let at: Date

    func wasGiven(by now: Date) -> Bool { now >= at }

    /// Nil when this flight already had its own.
    static func next(for flightId: UUID, after last: OpenFlightReminder?, now: Date) -> OpenFlightReminder? {
        if let last, last.flightId == flightId, last.wasGiven(by: now) { return nil }
        return OpenFlightReminder(flightId: flightId, at: now.addingTimeInterval(FlightRestRule.reminderAfter))
    }
}
