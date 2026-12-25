import SwiftUI
import WidgetKit
#if canImport(ActivityKit)
import ActivityKit

/// Live Activity for an in-progress flight: phase, self-ticking elapsed clock, and circuit
/// counters on the Lock Screen and in the Dynamic Island. (UX-25)
///
/// The clock uses `Text(timerInterval:)` so the system renders every tick — the app only pushes
/// updates on discrete events (phase change, timing events, landings). Cockpit-dark styling is
/// deliberate and matches the app's design language.
struct FlightLiveActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: FlightActivityAttributes.self) { context in
            // Lock Screen / banner presentation.
            lockScreenView(context)
                .activityBackgroundTint(Color.black.opacity(0.8))
                .activitySystemActionForegroundColor(.white)
                .widgetURL(URL(string: "aerocheck://"))
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    // `airplane.departure`, not `airplane` — the plain glyph reads as Airplane Mode. (UX-26)
                    Label(context.attributes.registration, systemImage: "airplane.departure")
                        .font(.caption.weight(.semibold))
                        .lineLimit(1)
                }
                DynamicIslandExpandedRegion(.trailing) {
                    elapsedClock(context, font: .caption.monospacedDigit().weight(.semibold))
                }
                DynamicIslandExpandedRegion(.bottom) {
                    HStack {
                        if context.isStale {
                            notRecording.font(.subheadline.weight(.bold))
                        } else {
                            Text(context.state.restText ?? context.state.phaseName)
                                .font(.subheadline.weight(.bold))
                                .lineLimit(1)
                                .minimumScaleFactor(0.7)
                        }
                        Spacer()
                        if context.state.restText == nil, let waypoint = context.state.nextWaypointName {
                            nextWaypoint(waypoint)
                                .font(.caption2)
                        }
                        if context.state.isCircuitMode {
                            circuitCounters(context)
                                .font(.caption2)
                        }
                    }
                }
            } compactLeading: {
                Image(systemName: context.isStale ? "exclamationmark.triangle.fill" : "airplane.departure")
                    .foregroundStyle(context.isStale ? Self.caution : .white)
            } compactTrailing: {
                elapsedClock(context, font: .caption2.monospacedDigit())
                    .frame(maxWidth: 44)
            } minimal: {
                Image(systemName: "airplane.departure")
            }
            .widgetURL(URL(string: "aerocheck://"))
        }
    }

    @ViewBuilder
    private func lockScreenView(_ context: ActivityViewContext<FlightActivityAttributes>) -> some View {
        HStack(spacing: 12) {
            // `airplane.departure`, not `airplane` — the plain glyph reads as Airplane Mode. (UX-26)
            Image(systemName: context.isStale ? "exclamationmark.triangle.fill" : "airplane.departure")
                .font(.title2)
                .foregroundStyle(context.isStale ? Self.caution : .white)
            VStack(alignment: .leading, spacing: 2) {
                Text(context.attributes.registration)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.white.opacity(0.7))
                    .lineLimit(1)
                Text(context.state.restText ?? context.state.phaseName)
                    .font(.headline.weight(.bold))
                    .foregroundStyle(.white.opacity(context.isStale ? 0.5 : 1))
                    .lineLimit(context.state.restText == nil ? 1 : 2)
                    .minimumScaleFactor(0.8)
                if context.isStale {
                    notRecording.font(.caption.weight(.semibold))
                } else if context.state.restText == nil, let waypoint = context.state.nextWaypointName {
                    nextWaypoint(waypoint)
                        .font(.caption)
                        .foregroundStyle(.white.opacity(0.7))
                }
            }
            Spacer()
            VStack(alignment: .trailing, spacing: 2) {
                // Aviation abbreviation kept unlocalized per ICAO conventions, like the rest of the widget.
                Text("ELAPSED")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.white.opacity(0.5))
                elapsedClock(context, font: .title3.monospacedDigit().weight(.bold))
                    .foregroundStyle(.white)
                if context.state.isCircuitMode {
                    circuitCounters(context)
                        .font(.caption2)
                        .foregroundStyle(.white.opacity(0.7))
                }
            }
        }
        .padding(14)
    }

    /// The app stopped updating (iOS ended it, or it crashed): nothing says the flight is recorded any more.
    /// (review ST11-42)
    private var notRecording: some View {
        Text("Not recording · open AéroCheck")
            .foregroundStyle(Self.caution)
            .lineLimit(2)
    }

    /// The app's caution amber. (review ST11-42)
    private static let caution = Color(red: 1.0, green: 0.75, blue: 0.0)

    /// "→ WPT" next-waypoint chip.
    @ViewBuilder
    private func nextWaypoint(_ name: String) -> some View {
        Label(name, systemImage: "arrow.triangle.turn.up.right.diamond")
            .lineLimit(1)
    }

    /// Self-ticking elapsed clock from the engine/session start; a placeholder before any start.
    @ViewBuilder
    private func elapsedClock(_ context: ActivityViewContext<FlightActivityAttributes>, font: Font) -> some View {
        // Stale, no running clock: a clock the system ticks by itself read as a flight being recorded. (review ST11-42)
        if context.isStale {
            Text("--:--")
                .font(font)
                .foregroundStyle(Self.caution)
        } else if let start = context.state.startTime, let stopped = context.state.clockStoppedAt, stopped > start {
            // The flight is left open: what it had when the engine stopped, or at the landing. (6.12.0)
            Text(timerInterval: start...stopped, pauseTime: stopped, countsDown: false)
                .font(font)
                .multilineTextAlignment(.trailing)
        } else if let start = context.state.startTime {
            Text(timerInterval: start...Date(timeIntervalSinceNow: 24 * 60 * 60), countsDown: false)
                .font(font)
                .multilineTextAlignment(.trailing)
        } else {
            Text("--:--")
                .font(font)
        }
    }

    @ViewBuilder
    private func circuitCounters(_ context: ActivityViewContext<FlightActivityAttributes>) -> some View {
        // Aviation abbreviations (T&G, FS) are intentionally not localized, per ICAO conventions.
        Text("T&G \(context.state.touchAndGoCount) · FS \(context.state.fullStopCount)")
            .lineLimit(1)
    }
}
#endif
