import SwiftUI

// How a follower says where its link stands. (6.12.0)
//
// Data that stopped is worse than none: the whole screen says how old it is, not a banner over a page that looks
// live, and no button pretends (review UX11-15). Before the pilot's yes, after a no, when three follow already or
// when this version is too old, there is one plain screen, saying which.

/// Whether what a follower shows is still live, and since when it isn't. Pure.
enum CompanionLinkAge {
    /// Nothing for `streamStaleAfter`, or no connection to send on: the page is old and nothing goes out.
    static func isLost(connected: Bool, receivedAt: Date?, now: Date) -> Bool {
        guard connected else { return true }
        return CompanionConnectivityManager.flightDataIsStale(receivedAt: receivedAt, now: now)
    }

    /// Whole seconds since the last data. Never negative: the clock can be set back.
    static func seconds(since receivedAt: Date?, now: Date) -> Int {
        receivedAt.map { max(0, Int(now.timeIntervalSince($0))) } ?? 0
    }

    /// How a page of old data is drawn.
    static let opacity = 0.45
}

/// The bar across the top while the link is lost: the age, counting, and the device looked for once the connection
/// is gone. Drawn over the header, whose room is always there, so nothing under it moves when it comes or goes.
struct CompanionLinkBar: View {
    let receivedAt: Date?
    /// The other device, once the connection itself is down and this one looks for it again.
    let lookingFor: String?
    /// The figures go on from this device's GPS: said here, on every page, before what is looked for.
    var isOnOwnGPS = false
    /// "Go Standalone", with the connection down: the way out while the other device is gone.
    var onStandalone: (() -> Void)? = nil

    @Environment(\.cockpitTheme) private var theme

    var body: some View {
        HStack(spacing: 10) {
            TimelineView(.periodic(from: .now, by: 1)) { context in
                Text(text(at: context.date))
                    .font(.aero(size: CockpitType.label, weight: .bold))
                    .multilineTextAlignment(.leading)
                    .lineLimit(3)   // German's words, beside the way out
                    .minimumScaleFactor(0.8)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            if let onStandalone {
                Button(action: onStandalone) {
                    Text(L10n.Companion.switchToStandalone)
                        .font(.aero(size: CockpitType.label, weight: .semibold))
                        .lineLimit(2)
                        .minimumScaleFactor(0.8)
                        .padding(.horizontal, 10)
                        .frame(minHeight: 44)
                        .background(RoundedRectangle(cornerRadius: 8).fill(Color.black.opacity(0.14)))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        // Dark on the caution colour, as MAP's status slot sets it.
        .foregroundColor(.black)
        .padding(.horizontal, 12)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        // Under the status bar, not behind it: the clock and the battery stay read.
        .background(theme.warning, ignoresSafeAreaEdges: [])
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("companion.linkBar")
    }

    private func text(at now: Date) -> String {
        let age = L10n.Companion.noData(seconds: CompanionLinkAge.seconds(since: receivedAt, now: now))
        if isOnOwnGPS { return "\(age) · \(L10n.Companion.figuresFromThisGPS)" }
        return lookingFor.map { "\(age) · \(L10n.Companion.lookingFor($0))" } ?? age
    }
}

/// A sheet over the follower's screen (the deferred list, the phase list, the review before NEXT) while the link is
/// lost: the same bar on top, and what it holds takes no tap, since none would arrive.
struct CompanionSheetCover: ViewModifier {
    let isLost: Bool
    let receivedAt: Date?

    func body(content: Content) -> some View {
        content
            .disabled(isLost)
            .opacity(isLost ? CompanionLinkAge.opacity : 1)
            .overlay(alignment: .bottom) {
                if isLost {
                    CompanionLinkBar(receivedAt: receivedAt, lookingFor: nil)
                        .frame(height: 56)
                }
            }
    }
}

/// Why a follower shows no flight.
enum CompanionNoFlight: Equatable {
    /// The pilot hasn't answered yet.
    case waiting
    case refused
    case full
    /// This version is too old for the other device.
    case update
    /// Let in; no flight started there.
    case noFlight(leaderIsOlder: Bool)
    case connecting

    /// From the link as it stands. Nil status: connected, and nothing heard yet.
    init(status: CompanionFollowedLink?, isConnected: Bool) {
        guard isConnected, let status else {
            self = .connecting
            return
        }
        switch status.access {
        case .waiting: self = .waiting
        case .refused: self = .refused
        case .full: self = .full
        case .update: self = .update
        case .look, .work, .own: self = .noFlight(leaderIsOlder: status.leaderIsOlder)
        }
    }

    func title(_ device: String) -> String {
        switch self {
        case .waiting: return L10n.Companion.waitingTitle(device)
        case .refused: return L10n.Companion.notFollowing
        case .full: return L10n.Companion.fullTitle(device)
        case .update: return L10n.Companion.updateTitle
        case .noFlight: return String(format: L10n.Companion.connectedWith, device)
        case .connecting: return String(format: L10n.Companion.connectingTo, device)
        }
    }

    func text(_ device: String) -> String? {
        switch self {
        case .waiting: return L10n.Companion.waitingText
        case .refused: return L10n.Companion.refusedText
        case .full: return L10n.Companion.fullText
        case .update: return L10n.Companion.updateText(device)
        case .noFlight(let older):
            let start = String(format: L10n.Companion.startFlightOnMaster, device)
            return older ? "\(start)\n\n\(L10n.Companion.olderLeader(device))" : start
        case .connecting: return nil
        }
    }

    var symbol: String {
        switch self {
        case .waiting: return "hourglass"
        case .refused: return "hand.raised"
        case .full: return "person.3"
        case .update: return "arrow.down.app"
        case .noFlight: return "airplane.circle"
        case .connecting: return "antenna.radiowaves.left.and.right"
        }
    }
}

/// One plain screen for each of those.
struct CompanionPlainScreen: View {
    let reason: CompanionNoFlight
    let device: String

    @Environment(\.cockpitTheme) private var theme

    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: reason.symbol)
                .font(.aero(size: 52)).foregroundColor(theme.action.opacity(0.85))
                .accessibilityHidden(true)
            Text(reason.title(device))
                .font(.aero(size: CockpitType.row, weight: .semibold)).foregroundColor(theme.textPrimary)
            if let text = reason.text(device) {
                Text(text)
                    .font(.aero(size: CockpitType.label)).foregroundColor(theme.textSecondary)
            }
        }
        .multilineTextAlignment(.center)
        .fixedSize(horizontal: false, vertical: true)
        .padding(.horizontal, 30)
        .frame(maxWidth: 560)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("companion.plain")
    }
}

/// The other device said no, or that it is full: the link is over, and this screen stays until it is closed.
struct CompanionTurnedAwayScreen: View {
    let turnedAway: CompanionTurnedAway
    let onAskAgain: () -> Void
    let onClose: () -> Void

    @Environment(\.cockpitTheme) private var theme

    var body: some View {
        VStack(spacing: 12) {
            CompanionPlainScreen(reason: turnedAway.access == .full ? .full : .refused,
                                 device: turnedAway.name ?? L10n.Companion.theOtherDevice)
            button(turnedAway.isAsking ? L10n.Companion.askingAgain
                   : turnedAway.access == .full ? L10n.Button.retry : L10n.Companion.askAgain, filled: true, action: onAskAgain)
                .disabled(turnedAway.isAsking)
                .opacity(turnedAway.isAsking ? 0.5 : 1)
                .accessibilityIdentifier("companion.askAgain")
            button(L10n.Button.close, filled: false, action: onClose)
                .accessibilityIdentifier("companion.closeTurnedAway")
        }
        .padding(16)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(theme.background)
    }

    private func button(_ title: String, filled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.aero(size: CockpitType.label, weight: .semibold))
                .foregroundColor(filled ? theme.actionText : theme.action)
                .frame(maxWidth: 420, minHeight: CockpitTarget.row)
                .background(RoundedRectangle(cornerRadius: 14).fill(filled ? theme.action : theme.action.opacity(0.12)))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}
