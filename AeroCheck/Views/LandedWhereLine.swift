import CoreLocation
import SwiftUI

/// "Planned: LFQM. Not there?" on the red ATC card, and the aerodrome search it opens. (s4 A, 6.12.0)
struct LandedWhereLine: View {
    let threadId: UUID
    let planned: String
    let flight: Flight

    @Environment(AppState.self) private var appState
    @EnvironmentObject private var threads: FlightThreadManager
    @EnvironmentObject private var plans: FlightPlanManager
    @EnvironmentObject private var airports: AirportDataService
    @EnvironmentObject private var location: LocationManager
    @State private var search: Search?

    /// Where the search starts, taken once as it opens.
    private struct Search: Identifiable {
        let id = UUID()
        let position: CLLocationCoordinate2D?
    }

    var body: some View {
        Button {
            search = Search(position: LandedWhere.position(now: location.currentLocation, track: flight.gpsTrack))
        } label: {
            HStack(spacing: 6) {
                Text(L10n.LandedWhere.ask(planned))
                    .scaledFont(size: 14, weight: .semibold, relativeTo: .footnote)
                    .multilineTextAlignment(.leading)
                Image(systemName: "chevron.right")
                    .scaledFont(size: 11, weight: .semibold, relativeTo: .caption)
                    .accessibilityHidden(true)
            }
            .foregroundColor(.aviationGold)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("landedWhere.ask")
        .sheet(item: $search) { search in
            AirfieldSearchSheet(reference: search.position, title: L10n.LandedWhere.title,
                                offers: { offers(near: search.position, in: $0) }, onPick: record)
        }
    }

    private func offers(near position: CLLocationCoordinate2D?, in airports: AirportDataService) -> [AirfieldSearchSheet.Offer] {
        let nearest = position.map {
            airports.findNearestAirports(to: $0, limit: LandedWhere.nearestCount, types: AirportType.fixedWing)
        } ?? []
        let route = LandedWhere.onTheRoute(departure: flight.departureAirportIdent.flatMap(airports.findAirport(byIdent:)),
                                           planned: airports.findAirport(byIdent: planned), besides: nearest)
        return [.init(heading: L10n.LandedWhere.nearest, airports: nearest), .init(heading: L10n.LandedWhere.route, airports: route)]
    }

    private func record(_ airport: Airport) {
        FlightCreator.landed(at: airports.planningAerodrome(airport), threadId: threadId, plans: plans, threads: threads,
                             appState: appState)
    }
}
