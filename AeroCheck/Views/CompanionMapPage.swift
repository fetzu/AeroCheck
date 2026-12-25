import SwiftUI

/// The follower's MAP: the Cockpit's chart and its chrome, on this device's own chart, layers and zoom, with the other
/// device's aircraft and route. A line under it says whose chart it is, and, over a lost link, whose position. (t7, t8,
/// 6.12.0)
struct CompanionMapPage: View {
    @ObservedObject var flight: FollowedFlight
    let layout: CockpitLayout

    @Environment(\.cockpitTheme) private var theme

    var body: some View {
        VStack(spacing: 0) {
            NavigationMapView(isPresented: .constant(true), showsCloseButton: false, chrome: .cockpit(layout))
                .environmentObject(flight.location)
                .environmentObject(flight.plans)
                .environment(flight.mapState)
                .environment(\.followedPosition, flight.position)
            line
        }
    }

    /// Always there, one line tall, so the chart keeps its height.
    private var line: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            Text(text(at: context.date))
                .font(.aero(size: CockpitType.label))
                .foregroundColor(flight.position == .streamed ? theme.textSecondary : theme.warning)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 4)
        .background(theme.background)
        .accessibilityIdentifier("companion.mapLine")
    }

    private func text(at now: Date) -> String {
        switch flight.position {
        case .streamed: return L10n.Companion.ownChart
        case .thisDevice: return L10n.Companion.aircraftFromThisGPS
        case .frozen:
            return L10n.Companion.aircraftLastKnown(seconds: CompanionLinkAge.seconds(since: flight.positionAt, now: now))
        }
    }
}
