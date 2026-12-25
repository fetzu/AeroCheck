import CoreLocation
import Foundation

/// "Planned: LFQM. Not there?": asked on the red ATC card when the flight's landing wasn't measured, since the card
/// gives the rule and the numbers of the country landed in. (review UX11-57, s4 A, 6.12.0)
enum LandedWhere {
    /// The planned destination to ask about; nil when nothing is asked: the landing was measured, the flight's end was
    /// already found (elsewhere, or at the destination), or this device doesn't have the flight.
    static func planned(for thread: FlightThread, flight: Flight?) -> String? {
        guard let flight, flight.landingTime == nil, thread.landedElsewhere == nil, thread.skippedStop == nil,
              let planned = thread.arrivalIdent, !planned.isEmpty,
              flight.arrivalAirportIdent?.uppercased() != planned.uppercased() else { return nil }
        return planned
    }

    /// The device's own position while it is fresh, else where the flight's track stops.
    static func position(now fix: CLLocation?, track: [GPSPoint], at now: Date = Date()) -> CLLocationCoordinate2D? {
        if let fix, fix.horizontalAccuracy >= 0, now.timeIntervalSince(fix.timestamp) < 10 * 60 { return fix.coordinate }
        return track.last?.coordinate
    }

    static let nearestCount = 5

    /// The departure and the planned destination, each once, and not among the nearest already.
    static func onTheRoute(departure: Airport?, planned: Airport?, besides nearest: [Airport]) -> [Airport] {
        var listed = Set(nearest.map(\.ident))
        return [departure, planned].compactMap { $0 }.filter { listed.insert($0.ident).inserted }
    }
}
