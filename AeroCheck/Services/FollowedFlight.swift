import CoreLocation
import Foundation
import SwiftUI

// Another device's flight on this one's map, and what stands in for its position when the link is lost. (6.12.0)
//
// The follower's MAP is the Cockpit's own chart (`NavigationMapView`): this device's chart, layers and zoom, with the
// other device's aircraft and route on it. The map reads its position and its plan from its surroundings, so it is
// given two of its own, fed from the stream, as a dry run's Cockpit is (`DryRunWorld`). Nothing of the flight is
// written: a guest keeps none of it.

/// Whose position a follower shows. (t8)
enum FollowedPosition: Equatable {
    /// The other device's, as it streams it.
    case streamed
    /// The link is lost and this device has a fix: on board, it is where the aircraft is. Marked as such.
    case thisDevice
    /// The link is lost and this device has none: the aircraft stays where it was last known, hollow and grey, and
    /// the figures are blank rather than old.
    case frozen

    /// How long this device's last fix stands in. As a borrowed fix: past this it is a place the aircraft has left.
    static let ownFixMaxAge = CompanionTiming.streamStaleAfter

    /// `ownFix` counts from the satellites only: a Wi-Fi position can be a hangar away.
    static func now(isLost: Bool, ownFix: CLLocation?, at now: Date) -> FollowedPosition {
        guard isLost else { return .streamed }
        return isUsable(ownFix, at: now) ? .thisDevice : .frozen
    }

    static func isUsable(_ fix: CLLocation?, at now: Date) -> Bool {
        guard let fix, LocationManager.isSatelliteFix(fix), fix.horizontalAccuracy >= 0, fix.horizontalAccuracy <= 100,
              CLLocationCoordinate2DIsValid(fix.coordinate) else { return false }
        return abs(now.timeIntervalSince(fix.timestamp)) <= ownFixMaxAge
    }
}

extension CompanionFlightData {
    /// What the read band shows: the stream's figures; over a lost link this device's, or none. GS, ALT, TRK and the
    /// way to the next waypoint follow, since they are measured from these. The rest keeps its age.
    func positioned(_ position: FollowedPosition, ownFix: CLLocation?) -> CompanionFlightData {
        guard position != .streamed else { return self }
        var shown = self
        let fix = position == .thisDevice ? ownFix : nil
        shown.latitude = fix?.coordinate.latitude
        shown.longitude = fix?.coordinate.longitude
        shown.speedMPS = fix.flatMap { $0.speed >= 0 ? $0.speed : nil }
        shown.altitudeFeet = fix.flatMap { $0.verticalAccuracy > 0 ? $0.altitude * CompanionNav.feetPerMetre : nil }
        shown.courseDegrees = fix.flatMap { $0.course >= 0 ? $0.course : nil }
        shown.gpsSignalStatus = fix == nil ? "lost" : "good"
        return shown
    }
}

/// The position and the plan the follower's map reads. One per followed flight's screen, gone with it.
@MainActor
final class FollowedFlight: ObservableObject {
    /// Fed by hand, never by Core Location (`LocationManager.dryRun`): no permission, no recording, no detector.
    let location = LocationManager.dryRun()
    /// Holds the other device's plan as its active one, set and never saved.
    let plans: FlightPlanManager
    /// EVERY AIRSPACE and the chart's requests, this map's own.
    let mapState = CockpitMapState()

    @Published private(set) var position: FollowedPosition = .streamed
    /// When the aircraft was last known to be where the map draws it.
    @Published private(set) var positionAt: Date?

    private let root: URL
    private let suite: String
    private var lastSnapshot: CompanionFlightPlanSnapshot?
    private var lastIndex: Int?
    private var lastFed: Date?

    init() {
        // The managers want a place to keep things: an empty one, removed with this. Nothing here ever saves.
        let id = UUID().uuidString
        suite = "Followed.\(id)"
        root = FileManager.default.temporaryDirectory.appendingPathComponent("Followed-\(id)", isDirectory: true)
        plans = FlightPlanManager(defaults: UserDefaults(suiteName: suite)!, persistence: DataPersistenceManager(rootDirectory: root))
    }

    deinit { try? FileManager.default.removeItem(at: root) }

    /// The stream, this device's own fix, and whether the link is lost: the map's aircraft and route as they now stand.
    func update(data: CompanionFlightData?, receivedAt: Date?, snapshot: CompanionFlightPlanSnapshot?, isLost: Bool,
                ownFix: CLLocation?, now: Date = Date()) {
        let next = FollowedPosition.now(isLost: isLost, ownFix: ownFix, at: now)
        if next != position { position = next }
        switch next {
        case .streamed:
            if let data, let receivedAt, receivedAt != lastFed, let fix = Self.fix(data, at: receivedAt) {
                lastFed = receivedAt
                feed(fix, at: receivedAt)
            }
        case .thisDevice:
            if let ownFix, ownFix.timestamp != lastFed {
                lastFed = ownFix.timestamp
                feed(ownFix, at: ownFix.timestamp)
            }
        case .frozen:
            break
        }
        // Only when it changed: the map redraws its route at each new plan.
        let index = data?.currentWaypointIndex
        if snapshot != lastSnapshot || index != lastIndex {
            (lastSnapshot, lastIndex) = (snapshot, index)
            plans.activeFlightPlan = snapshot.map { FlightPlan(companion: $0, currentWaypointIndex: index) }
        }
    }

    private func feed(_ fix: CLLocation, at: Date) {
        location.feedDryRunFix(fix)
        positionAt = at
    }

    /// The stream's position as a fix of this device's clock, when it came: the two clocks differ.
    static func fix(_ data: CompanionFlightData, at arrived: Date) -> CLLocation? {
        guard let latitude = data.latitude, let longitude = data.longitude else { return nil }
        return CLLocation(coordinate: CLLocationCoordinate2D(latitude: latitude, longitude: longitude),
                          altitude: (data.altitudeFeet ?? 0) / CompanionNav.feetPerMetre, horizontalAccuracy: 5,
                          verticalAccuracy: data.altitudeFeet == nil ? -1 : 5, course: data.courseDegrees ?? -1,
                          courseAccuracy: data.courseDegrees == nil ? -1 : 5, speed: data.speedMPS ?? -1,
                          speedAccuracy: data.speedMPS == nil ? -1 : 1, timestamp: arrived)
    }
}

private struct FollowedPositionKey: EnvironmentKey {
    static let defaultValue: FollowedPosition? = nil
}

extension EnvironmentValues {
    /// Set on a follower's MAP: whose position its aircraft has. Nil on every map of a flight of this device's own.
    var followedPosition: FollowedPosition? {
        get { self[FollowedPositionKey.self] }
        set { self[FollowedPositionKey.self] = newValue }
    }
}
