import SwiftUI

// More, as a panel of the Cockpit (6.12.0, s1 A; review UX11-12): the system's menu had rows 38 pt high and text of 16, Divert
// among them. Rows at the size of a control in flight, over the page and beside the act band, whose four buttons stay where
// they are; a tap outside closes it. The same on the phone and on a follower's band.

/// One row. The rows are made when the panel opens and stay as they are until it closes: nothing moves under a finger.
struct CockpitMoreRow: Identifiable {
    enum Tone { case plain, caution, danger }

    let id: String
    let title: String
    /// On the right: a count, or that there is none.
    var detail: String? = nil
    let icon: String
    var tone = Tone.plain
    /// Set for what is asked once more, in the panel itself: the row's title then.
    var confirm: String? = nil
    var isEnabled = true
    let action: () -> Void
}

/// What is open. The host has one; without it (a band drawn alone, in a test) More does nothing.
@MainActor @Observable
final class CockpitMoreState {
    private(set) var rows: [CockpitMoreRow]?
    private(set) var openedAt = Date.distantPast
    /// The row asked about once more.
    var confirming: String?

    /// A bounce on More, or a tap repeated because the first seemed lost, must not close what it has just opened.
    static let settle: TimeInterval = 0.4

    var isOpen: Bool { rows != nil }

    func open(_ rows: [CockpitMoreRow], now: Date = Date()) {
        (self.rows, openedAt, confirming) = (rows, now, nil)
    }

    func close() { (rows, confirming) = (nil, nil) }

    func tapOutside(now: Date = Date()) {
        if now.timeIntervalSince(openedAt) >= Self.settle { close() }
    }

    func tap(_ row: CockpitMoreRow) {
        guard row.isEnabled else { return }
        if row.confirm != nil, confirming != row.id {
            confirming = row.id
            return
        }
        close()
        row.action()
    }
}

/// Where the act band is: the panel goes beside it, never over it.
private struct ActBandAnchor: PreferenceKey {
    static let defaultValue: Anchor<CGRect>? = nil
    static func reduce(value: inout Anchor<CGRect>?, nextValue: () -> Anchor<CGRect>?) { value = nextValue() ?? value }
}

extension View {
    func marksTheActBand() -> some View { anchorPreference(key: ActBandAnchor.self, value: .bounds) { $0 } }
}

/// The panel's place on a screen. Pure.
enum CockpitMorePlace {
    static let gap: CGFloat = 8
    static let separation: CGFloat = 10

    static func height(of rows: [CockpitMoreRow], rowHeight: CGFloat) -> CGFloat {
        CGFloat(rows.count) * rowHeight + (rows.contains { $0.tone == .danger } ? separation : 0)
    }

    /// Over the band at its right end; beside it where the band is a column (a phone on its side). Shorter than its rows
    /// where they don't fit: they scroll.
    static func frame(content: CGFloat, band: CGRect, screen: CGSize, maxWidth: CGFloat) -> CGRect {
        let isColumn = band.width < screen.width * 0.7
        let right = isColumn ? band.minX - gap : band.maxX - 12
        let bottom = isColumn ? screen.height - gap : band.minY - gap
        let width = min(maxWidth, right - gap), height = min(content, bottom - gap)
        return CGRect(x: right - width, y: bottom - height, width: width, height: height)
    }
}

/// On the Cockpit's root: holds the state, and draws the panel over everything.
struct CockpitMoreHost: ViewModifier {
    @State private var state = CockpitMoreState()

    func body(content: Content) -> some View {
        content
            .environment(state)
            .overlayPreferenceValue(ActBandAnchor.self) { band in
                if let rows = state.rows, let band {
                    GeometryReader { proxy in
                        CockpitMorePanel(rows: rows, state: state, band: proxy[band], screen: proxy.size)
                    }
                }
            }
    }
}

struct CockpitMorePanel: View {
    let rows: [CockpitMoreRow]
    let state: CockpitMoreState
    let band: CGRect
    let screen: CGSize
    var scale: CockpitScale = .current

    @Environment(\.cockpitTheme) private var theme

    var body: some View {
        let rowHeight = CockpitTarget.row(scale)
        let place = CockpitMorePlace.frame(content: CockpitMorePlace.height(of: rows, rowHeight: rowHeight), band: band,
                                           screen: screen, maxWidth: CockpitType.size(kneeboard: 420, phone: 340, scale: scale))
        ZStack(alignment: .topLeading) {
            // Not dimmed: the chart and the figures are still being read.
            Color.clear.contentShape(Rectangle()).onTapGesture { state.tapOutside() }
                .accessibilityHidden(true)
            ScrollView {
                VStack(spacing: 0) {
                    ForEach(rows) { row in
                        if row.tone == .danger { theme.background.frame(height: CockpitMorePlace.separation) }
                        CockpitMoreRowView(row: row, isAsking: state.confirming == row.id, height: rowHeight, scale: scale) { state.tap(row) }
                    }
                }
            }
            .scrollBounceBehavior(.basedOnSize)
            .frame(width: place.width, height: place.height)
            .background(theme.panel)
            .clipShape(RoundedRectangle(cornerRadius: 18))
            .overlay(RoundedRectangle(cornerRadius: 18).stroke(theme.panelStroke, lineWidth: 1))
            .shadow(color: .black.opacity(0.4), radius: 12, y: 4)
            .offset(x: place.minX, y: place.minY)
            .accessibilityElement(children: .contain)
            .accessibilityAddTraits(.isModal)
            .accessibilityAction(.escape) { state.close() }
            .accessibilityIdentifier("more.panel")
        }
    }
}

private struct CockpitMoreRowView: View {
    let row: CockpitMoreRow
    let isAsking: Bool
    let height: CGFloat
    let scale: CockpitScale
    let action: () -> Void

    @Environment(\.cockpitTheme) private var theme

    private var tint: Color {
        switch row.tone {
        case .plain: return theme.action
        case .caution: return theme.warning
        case .danger: return theme.danger
        }
    }

    var body: some View {
        let size = CockpitType.size(kneeboard: 22, phone: 19, scale: scale)
        Button(action: action) {
            HStack(spacing: 14) {
                Image(systemName: row.icon).font(.aero(size: size, weight: .semibold)).frame(width: size * 1.5)
                Text(isAsking ? row.confirm ?? row.title : row.title)
                    .font(.aero(size: size, weight: .semibold))
                    .lineLimit(2)
                    .minimumScaleFactor(0.8)
                    .multilineTextAlignment(.leading)
                Spacer(minLength: 8)
                if let detail = row.detail {
                    Text(detail).font(.aero(size: CockpitType.label(for: scale))).foregroundColor(theme.textSecondary)
                }
            }
            .foregroundColor(isAsking ? theme.actionText : tint)
            .padding(.horizontal, 18)
            .frame(maxWidth: .infinity, minHeight: height, maxHeight: height)
            .background(isAsking ? tint : row.tone == .caution ? tint.opacity(0.12) : .clear)
            .overlay(alignment: .bottom) { theme.panelStroke.frame(height: 1) }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!row.isEnabled)
        .opacity(row.isEnabled ? 1 : 0.5)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("more.\(row.id)")
    }
}

/// The band's fourth button, open or not.
struct CockpitMoreButton: View {
    let identifier: String
    let rows: () -> [CockpitMoreRow]

    @Environment(CockpitMoreState.self) private var state: CockpitMoreState?
    @Environment(\.cockpitTheme) private var theme

    var body: some View {
        Button { state?.open(rows()) } label: {
            ActNarrowLabel(icon: "ellipsis.circle", title: L10n.Nav.more, tint: theme.action)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(L10n.Nav.more)
        .accessibilityIdentifier(identifier)
    }
}
