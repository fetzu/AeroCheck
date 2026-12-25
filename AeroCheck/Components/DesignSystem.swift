import SwiftUI
import AVFoundation
import UIKit

// MARK: - Aviation Theme Colors — moved to Shared/DesignTokens.swift (shared with the Watch app + widget).

// MARK: - Typography

extension Font {
    // Custom aviation-style fonts
    static let checklistTitle = Font.aero(size: 28, weight: .bold, design: .default)
    static let buttonText = Font.aero(size: 20, weight: .semibold, design: .default)
    static let headerText = Font.aero(size: 18, weight: .bold, design: .default)
    static let bodyText = Font.aero(size: 18, weight: .regular, design: .default)
    static let captionText = Font.aero(size: 14, weight: .medium, design: .default)
}

/// Applies a system font whose point size follows the user's Dynamic Type setting,
/// anchored to a reference text style's scaling curve. Ground-use screens (planning,
/// settings, onboarding, paywall, flight log) use `.scaledFont` instead of fixed
/// `.font(.aero(size:))`; in-flight HUD instrumentation intentionally keeps
/// fixed sizes for cockpit legibility (UX-24).
struct ScaledFontModifier: ViewModifier {
    @ScaledMetric private var size: CGFloat
    private let weight: Font.Weight
    private let design: Font.Design

    init(size: CGFloat, weight: Font.Weight, design: Font.Design, relativeTo textStyle: Font.TextStyle) {
        _size = ScaledMetric(wrappedValue: size, relativeTo: textStyle)
        self.weight = weight
        self.design = design
    }

    func body(content: Content) -> some View {
        content.font(.aero(size: size, weight: weight, design: design))
    }
}

extension View {
    /// Dynamic Type–aware replacement for `.font(.aero(size:weight:design:))`.
    /// `relativeTo` selects the text style whose scaling curve the size follows;
    /// small labels should anchor to `.caption`/`.footnote` so they don't
    /// over-scale at accessibility sizes.
    func scaledFont(size: CGFloat, weight: Font.Weight = .regular, design: Font.Design = .default, relativeTo textStyle: Font.TextStyle = .body) -> some View {
        modifier(ScaledFontModifier(size: size, weight: weight, design: design, relativeTo: textStyle))
    }
}

// MARK: - Button Styles

/// Geometry shared by the primary and secondary button styles.
///
/// They MUST match. A primary and a secondary button sitting side by side is the app's commonest
/// pairing — start/review, call/mark-closed — and the two styles used to disagree on both paddings
/// (32/18 against 24/14) and on the corner radius. Setting the same `.frame(height:)` on both labels
/// therefore still produced buttons 8pt different in height and visibly different in shape, because
/// the mismatch lives in the style, below anything a call site can see. (device pass)
enum ButtonMetrics {
    static func horizontalPadding(isLarge: Bool) -> CGFloat { isLarge ? 32 : 20 }
    static func verticalPadding(isLarge: Bool) -> CGFloat { isLarge ? 18 : 12 }
    static let cornerRadius: CGFloat = 12
}

struct PrimaryButtonStyle: ButtonStyle {
    var color: Color = .aviationGold
    var isLarge: Bool = true
    // Read the system enabled state so `.disabled()` automatically dims the button. (UX-23)
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.buttonText)
            .textCase(.uppercase)
            .foregroundColor(.onAccent)
            .padding(.horizontal, ButtonMetrics.horizontalPadding(isLarge: isLarge))
            .padding(.vertical, ButtonMetrics.verticalPadding(isLarge: isLarge))
            .background(
                RoundedRectangle(cornerRadius: ButtonMetrics.cornerRadius)
                    .fill(color)
                    .shadow(color: color.opacity(0.3), radius: 4, x: 0, y: 2)
            )
            .opacity(isEnabled ? 1.0 : 0.45)
            .scaleEffect(configuration.isPressed && isEnabled ? 0.96 : 1.0)
            .animation(.easeInOut(duration: 0.1), value: configuration.isPressed)
    }
}

struct SecondaryButtonStyle: ButtonStyle {
    var color: Color = .aviationBlue
    /// Matches `PrimaryButtonStyle`'s, so the two can sit side by side and agree. (device pass)
    var isLarge: Bool = true
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.buttonText)
            .textCase(.uppercase)
            .foregroundColor(.primaryText)
            .padding(.horizontal, ButtonMetrics.horizontalPadding(isLarge: isLarge))
            .padding(.vertical, ButtonMetrics.verticalPadding(isLarge: isLarge))
            .background(
                RoundedRectangle(cornerRadius: ButtonMetrics.cornerRadius)
                    .stroke(color, lineWidth: 2)
                    .background(
                        RoundedRectangle(cornerRadius: ButtonMetrics.cornerRadius)
                            .fill(color.opacity(0.2))
                    )
            )
            .opacity(isEnabled ? 1.0 : 0.45) // dim when `.disabled()` (UX-23)
            .scaleEffect(configuration.isPressed && isEnabled ? 0.96 : 1.0)
            .animation(.easeInOut(duration: 0.1), value: configuration.isPressed)
    }
}

// MARK: - Card Style

struct CardModifier: ViewModifier {
    var backgroundColor: Color = .cardBackground
    var padding: CGFloat = 16
    
    func body(content: Content) -> some View {
        content
            .padding(padding)
            .background(
                RoundedRectangle(cornerRadius: 16)
                    .fill(backgroundColor)
                    .shadow(color: .black.opacity(0.3), radius: 8, x: 0, y: 4)
            )
    }
}

extension View {
    func cardStyle(backgroundColor: Color = .cardBackground, padding: CGFloat = 16) -> some View {
        modifier(CardModifier(backgroundColor: backgroundColor, padding: padding))
    }
}

// MARK: - Header Style

struct HeaderModifier: ViewModifier {
    func body(content: Content) -> some View {
        content
            .font(.checklistTitle)
            .foregroundColor(.aviationGold)
            .textCase(.uppercase)
            .tracking(2)
    }
}

extension View {
    func headerStyle() -> some View {
        modifier(HeaderModifier())
    }
}

// MARK: - Divider Style

struct AviationDivider: View {
    var color: Color = .aviationGold.opacity(0.5)
    
    var body: some View {
        Rectangle()
            .fill(color)
            .frame(height: 1)
    }
}

// MARK: - Instrument Failure Flag

/// Avionics-style failure flag overlay (X pattern)
/// Used to indicate GPS signal degradation affecting speed/altitude readings
struct InstrumentFailureFlag: View {
    enum FailureLevel {
        case degraded   // White X, data still visible underneath
        case lost       // Red X, black background, no data shown
    }

    let level: FailureLevel
    let size: CGSize

    /// Stroke width based on failure level
    private var strokeWidth: CGFloat {
        switch level {
        case .degraded:
            // Thinner stroke so data is still readable underneath
            return min(size.width, size.height) * 0.06
        case .lost:
            // Thicker stroke for clear failure indication
            return min(size.width, size.height) * 0.12
        }
    }

    private var strokeColor: Color {
        switch level {
        case .degraded: return .white
        case .lost: return .aviationRed
        }
    }

    var body: some View {
        ZStack {
            // Black background only for lost signal
            if level == .lost {
                Rectangle()
                    .fill(Color.black)
            }

            // X pattern (failure flag)
            Canvas { context, canvasSize in
                let inset: CGFloat = 4
                let topLeft = CGPoint(x: inset, y: inset)
                let topRight = CGPoint(x: canvasSize.width - inset, y: inset)
                let bottomLeft = CGPoint(x: inset, y: canvasSize.height - inset)
                let bottomRight = CGPoint(x: canvasSize.width - inset, y: canvasSize.height - inset)

                var path = Path()
                // Diagonal 1: top-left to bottom-right
                path.move(to: topLeft)
                path.addLine(to: bottomRight)
                // Diagonal 2: top-right to bottom-left
                path.move(to: topRight)
                path.addLine(to: bottomLeft)

                context.stroke(
                    path,
                    with: .color(strokeColor),
                    style: StrokeStyle(lineWidth: strokeWidth, lineCap: .round)
                )
            }
        }
        .frame(width: size.width, height: size.height)
        // VoiceOver: the failure X is a Canvas glyph with no inherent semantics. (UX-24)
        // (When overlaid on an instrument that uses `.accessibilityElement(children: .ignore)`,
        // the parent's composed value subsumes this; this covers standalone use.)
        .accessibilityElement()
        .accessibilityLabel("GPS signal")
        .accessibilityValue(level == .lost ? "lost" : "degraded")
    }
}

// MARK: - Status Indicator

struct StatusIndicator: View {
    enum Status {
        case active, inactive, warning, error

        var color: Color {
            switch self {
            case .active: return .aviationGreen
            case .inactive: return .dimText
            case .warning: return .aviationYellow
            case .error: return .aviationRed
            }
        }

        /// Textual status for VoiceOver, so the state is conveyed by words, not colour alone. (UX-10)
        var accessibilityText: String {
            switch self {
            case .active: return "active"
            case .inactive: return "inactive"
            case .warning: return "warning"
            case .error: return "error"
            }
        }

        /// A glyph that distinguishes the state without relying on colour — overlaid when the user has
        /// "Differentiate Without Color" enabled (WCAG 1.4.1). (v4.1.0 Data Freshness)
        var differentiatingSymbol: String? {
            switch self {
            case .active: return "checkmark"
            case .warning: return "exclamationmark"
            case .error: return "xmark"
            case .inactive: return nil
            }
        }
    }

    @Environment(\.accessibilityDifferentiateWithoutColor) private var differentiateWithoutColor
    let status: Status
    let size: CGFloat
    /// Optional description of what this dot indicates (e.g. "GPS", "iCloud sync"). VoiceOver reads
    /// "<label>, <status>".
    let accessibilityLabelText: String?

    init(_ status: Status, size: CGFloat = 12, label: String? = nil) {
        self.status = status
        self.size = size
        self.accessibilityLabelText = label
    }

    var body: some View {
        Circle()
            .fill(status.color)
            .frame(width: size, height: size)
            .overlay {
                // Non-colour channel for "Differentiate Without Color" users (WCAG 1.4.1).
                if differentiateWithoutColor, let symbol = status.differentiatingSymbol {
                    Image(systemName: symbol)
                        .font(.aero(size: size * 0.62, weight: .black))
                        .foregroundColor(.black.opacity(0.85))
                }
            }
            .shadow(color: status.color.opacity(0.5), radius: 4)
            .accessibilityElement()
            .accessibilityLabel(accessibilityLabelText ?? "Status")
            .accessibilityValue(status.accessibilityText)
            .accessibilityAddTraits(status == .error || status == .warning ? .updatesFrequently : [])
    }
}

// MARK: - Speed Indicator for Flight

struct SpeedIndicatorView: View {
    let currentSpeed: Double // Ground speed in knots (from GPS, m/s converted)
    let targetSpeed: Int
    let gpsSignalStatus: GPSSignalStatus

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.isNightMode) private var nightMode

    /// The speed value to display. Always GPS ground speed: the app has no pitot or AoA source, so
    /// there is no airspeed to show. (The former wind-derived "estimated IAS" was removed — a
    /// surface-station wind cannot describe the air at altitude, and its error ran to ±18 kt, which
    /// is comparable to the entire Vs→Vapp margin on a light aircraft.)
    private var displaySpeed: Double { currentSpeed }

    // Speed state categories — delegates to the shared pure function so iPad and iPhone
    // annunciate identically. (UX-02)
    private var speedState: SpeedState {
        SpeedIndicatorView.annunciationState(
            displaySpeed: displaySpeed, targetSpeed: targetSpeed, gpsSignalStatus: gpsSignalStatus)
    }

    enum SpeedState {
        case onTarget   // Green (solid): within 5 kt of target
        case offTarget  // Orange (solid): outside the 5 kt target band
    }

    /// Whether to show failure flag overlay
    private var showFailureFlag: Bool {
        gpsSignalStatus == .degraded || gpsSignalStatus == .lost
    }

    /// Failure level for the flag
    private var failureLevel: InstrumentFailureFlag.FailureLevel {
        gpsSignalStatus == .lost ? .lost : .degraded
    }

    var body: some View {
        VStack(spacing: 4) {
            // Speed label - shows type of speed being displayed
            Text("GND SPD")
                .font(.aero(size: 12, weight: .bold))
                .foregroundColor(.secondaryText)

            // Current speed display
            ZStack {
                // Background
                RoundedRectangle(cornerRadius: 8)
                    .fill(backgroundColor)

                // Speed value (hidden when GPS lost)
                if gpsSignalStatus != .lost {
                    VStack(spacing: 0) {
                        Text("\(Int(displaySpeed))")
                            .font(.aero(size: 32, weight: .bold, design: .monospaced))
                            .foregroundColor(textColor)

                        Text("kt")
                            .font(.aero(size: 12, weight: .medium))
                            .foregroundColor(textColor.opacity(0.8))
                    }
                }

                // Failure flag overlay
                if showFailureFlag {
                    InstrumentFailureFlag(level: failureLevel, size: CGSize(width: 100, height: 70))
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                }
            }
            .frame(width: 100, height: 70)

            // Target speed indicator (always shown)
            // Intentionally untranslated: aviation instrument labels (TGT = Target)
            HStack(spacing: 4) {
                Image(systemName: targetIcon)
                    .font(.aero(size: 10))
                Text("TGT: \(targetSpeed)")
                    .font(.aero(size: 12, weight: .medium, design: .monospaced))
            }
            .foregroundColor(.secondaryText)

            // Color-blind-safe proximity bar: WIDTH shows how close to target, COLOR the state — a
            // glanceable analog complement to the numeric readout and TGT arrow. Hidden when GPS is
            // lost (no reliable speed to plot), matching the readout. (v4 UI/UX Revamp)
            if gpsSignalStatus != .lost {
                InstrumentTargetBar(
                    fraction: SpeedIndicatorView.targetBarFraction(displaySpeed: displaySpeed, targetSpeed: targetSpeed),
                    state: SpeedIndicatorView.barState(for: speedState)
                )
                .frame(width: 100)
                .accessibilityHidden(true) // the composed speed value already states the target state in words
            }
        }
        // VoiceOver: read the speed as one element with a composed value, so state is conveyed by
        // words (on/off target), never colour alone. (UX-10)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Ground speed")
        .accessibilityValue(SpeedIndicatorView.accessibilityValue(
            displaySpeed: Int(displaySpeed), targetSpeed: targetSpeed, state: speedState,
            gpsLost: gpsSignalStatus == .lost))
        .accessibilityAddTraits(.updatesFrequently)
    }

    /// Composes the VoiceOver value string. Pure + static so the wording is unit-tested — a
    /// mis-stated speed/state on a safety instrument is the main risk of accessibility text. (UX-10)
    static func accessibilityValue(displaySpeed: Int, targetSpeed: Int, state: SpeedState,
                                   gpsLost: Bool) -> String {
        if gpsLost { return L10n.Accessibility.instrumentGPSLost }
        // One whole sentence per state, so the French can word each one. (6.2)
        switch state {
        case .onTarget: return L10n.Accessibility.groundSpeedOnTarget(displaySpeed, target: targetSpeed)
        case .offTarget: return L10n.Accessibility.groundSpeedOffTarget(displaySpeed, target: targetSpeed)
        }
    }

    /// Pure, unit-testable speed-state computation shared by the iPad `SpeedIndicatorView` and the
    /// iPhone `CockpitInstrumentStrip`, so both annunciate identically.
    ///
    /// There is deliberately NO stall annunciation. It used to fire when a wind-derived airspeed
    /// estimate fell below Vs, but that estimate was ground speed corrected by a MeteoSwiss SURFACE
    /// station wind — bidirectionally wrong by up to ~18 kt at altitude, against a Vs→Vapp margin of
    /// 23 kt on the WT9. Stall is an angle-of-attack phenomenon anyway (Vs is only valid at 1g, max
    /// gross, wings level), and the app has neither pitot nor AoA. A warning that cannot be right is
    /// worse than none, because it teaches the pilot to ignore it. Do not reintroduce one without a
    /// real airspeed source. (UX-02)
    static func annunciationState(displaySpeed: Double, targetSpeed: Int,
                                  gpsSignalStatus: GPSSignalStatus) -> SpeedState {
        let speedInt = displaySpeed.isFinite ? Int(displaySpeed) : 0
        return abs(speedInt - targetSpeed) <= 5 ? .onTarget : .offTarget
    }

    /// Maps the annunciated speed state to the color-blind-safe instrument-bar state. Pure + testable
    /// so the bar can never disagree with the readout's annunciation. (v4 UI/UX Revamp)
    static func barState(for state: SpeedState) -> InstrumentTargetState {
        switch state {
        case .onTarget: return .onTarget
        case .offTarget: return .caution
        }
    }

    /// 0...1 proximity-to-target fill for the on-target bar: full at the target speed, shrinking
    /// linearly with deviation (30 kt full-scale) and floored so the bar never vanishes (a thin nub
    /// still reads "far off" via its color). Pure + testable. (v4 UI/UX Revamp)
    static func targetBarFraction(displaySpeed: Double, targetSpeed: Int) -> Double {
        let deviation = abs(displaySpeed - Double(targetSpeed))
        return max(0.12, min(1.0, 1.0 - deviation / 30.0))
    }

    private var backgroundColor: Color {
        // Solid, high-contrast fills with black text (mirroring the altimeter's solid blue) instead
        // of 20%-opacity same-hue tints — far more legible on a glossy iPad in direct sunlight. (UX-17)
        // Night mode swaps in low-luminance variants of the same state hues. (UX-09)
        switch speedState {
        case .onTarget:
            return nightMode ? .nightOnTarget : .aviationGreen
        case .offTarget:
            return nightMode ? .nightOffTarget : .orange
        }
    }

    private var textColor: Color {
        if nightMode { return .nightInstrumentText } // dim amber on all night fills (UX-09)
        switch speedState {
        case .onTarget, .offTarget:
            return .black // black on the solid green/orange fill for max sunlight contrast (UX-17)
        }
    }

    private var targetIcon: String {
        let speedInt = displaySpeed.isFinite ? Int(displaySpeed) : 0
        if speedInt < targetSpeed - 5 {
            return "arrow.up"
        } else if speedInt > targetSpeed + 5 {
            return "arrow.down"
        } else {
            return "checkmark"
        }
    }

}

// MARK: - Night Mode (UX-09)

/// Low-luminance instrument palette for night flight: no bright blue/white emitters, so the
/// instruments don't wreck the pilot's scotopic dark adaptation. State is still encoded by
/// distinct (dim) hues, preserving the redundant encoding from Tasks 1 and 8.
extension Color {
    static let nightAltimeterBackground = Color(red: 0.16, green: 0.0, blue: 0.0)
    static let nightInstrumentText = Color(red: 0.90, green: 0.50, blue: 0.12) // dim amber
    static let nightOnTarget = Color(red: 0.0, green: 0.28, blue: 0.0)
    static let nightOffTarget = Color(red: 0.34, green: 0.20, blue: 0.0)
    static let nightStall = Color(red: 0.55, green: 0.0, blue: 0.0)
}

// MARK: - Floating chrome over the map (UX-21)

extension View {
    /// Background for rounded floating chrome over the map: adopts iOS 26 Liquid Glass when
    /// available, falling back to a system material (not a flat dark tint) on iOS 17–25. (UX-21)
    @ViewBuilder
    func floatingChromeBackground(cornerRadius: CGFloat) -> some View {
        if #available(iOS 26.0, *) {
            self.glassEffect(.regular, in: .rect(cornerRadius: cornerRadius))
        } else {
            self.background(.regularMaterial, in: RoundedRectangle(cornerRadius: cornerRadius))
        }
    }

    /// Capsule variant of `floatingChromeBackground` for pill-shaped chips over the map.
    @ViewBuilder
    func floatingChromeCapsule() -> some View {
        if #available(iOS 26.0, *) {
            self.glassEffect(.regular, in: .capsule)
        } else {
            self.background(.regularMaterial, in: Capsule())
        }
    }

    /// A brief "copied" confirmation over the bottom of the view. (v5.0.0)
    ///
    /// A copy to the pasteboard is invisible — nothing on screen moves — so without this the pilot
    /// taps again, unsure it worked. It clears itself after `duration`; the caller owns the flag only
    /// so the confirmation can be dismissed early by a navigation change.
    func copiedConfirmation(_ message: String,
                            isPresented: Binding<Bool>,
                            duration: TimeInterval = 2) -> some View {
        overlay(alignment: .bottom) {
            if isPresented.wrappedValue {
                Label(message, systemImage: "checkmark.circle.fill")
                    .font(.aero(size: 14, weight: .semibold))
                    .foregroundColor(.aviationGreen)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .floatingChromeCapsule()
                    .padding(.bottom, 32)
                    .transition(.opacity.combined(with: .move(edge: .bottom)))
                    .task {
                        // A transient overlay is never focused, so VoiceOver would otherwise get the
                        // same silence a sighted user gets from an unannotated copy.
                        AccessibilityNotification.Announcement(message).post()
                        try? await Task.sleep(for: .seconds(duration))
                        isPresented.wrappedValue = false
                    }
            }
        }
        .animation(.easeInOut(duration: 0.2), value: isPresented.wrappedValue)
    }
}

// MARK: - Flow layout (v5.0.0)

/// Lays subviews out left to right, wrapping to a new line when the next one will not fit.
///
/// Written because a thread task can carry a tool button and two links — "Copy ICAO flight plan",
/// "Open skybriefing" — which does not fit on one line on an iPhone. An `HStack` would either
/// compress the chips until their labels truncate or push them off the edge; neither is acceptable
/// for a control whose whole job is to be readable and tappable.
struct FlowLayout: Layout {
    var spacing: CGFloat = 8

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        var rowWidth: CGFloat = 0
        var rowHeight: CGFloat = 0
        var total = CGSize(width: 0, height: 0)

        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if rowWidth > 0, rowWidth + spacing + size.width > maxWidth {
                total.width = max(total.width, rowWidth)
                total.height += rowHeight + spacing
                rowWidth = size.width
                rowHeight = size.height
            } else {
                rowWidth += (rowWidth > 0 ? spacing : 0) + size.width
                rowHeight = max(rowHeight, size.height)
            }
        }
        total.width = max(total.width, rowWidth)
        total.height += rowHeight
        return total
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX
        var y = bounds.minY
        var rowHeight: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > bounds.minX, x + size.width > bounds.maxX {
                x = bounds.minX
                y += rowHeight + spacing
                rowHeight = 0
            }
            subview.place(at: CGPoint(x: x, y: y), anchor: .topLeading, proposal: ProposedViewSize(size))
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
    }
}

// MARK: - Separate view (map stack overflow, 6.0.1)

/// Builds `content` as a view of its own. SwiftUI evaluates it in that view's own update, after the body
/// that holds it has returned, and that body's value keeps a closure (16 bytes) instead of the subtree.
///
/// Why: a `some View` helper returns its whole tree as a value, so a screen built from helpers is one
/// value the size of all of them: the map's came to about 33 KB, the Cockpit's to 23 KB. SwiftUI's
/// generic update code reserves room for a body's value several times over (a `GeometryReader` eight
/// times), the runtime demangles its type (nested as deep as the tree) on the first render, and a
/// Debug build also keeps every intermediate of the builder chain on the stack. With Xcode 27 on
/// iOS 27, the map needed more than the 1 MB an iPhone or iPad gives its main thread (about 1.5 MB in
/// Debug, a little over 1 MB in Release), and the app crashed on the stack guard (EXC_BAD_ACCESS,
/// code=2) whenever a map appeared.
///
/// Wrap any large part of a screen (a `ViewThatFits` of several variants, a card, a panel) rather than
/// building it inline. Layout and behaviour don't change: the closure reads the same `self`, @State
/// through its storage, observed objects and @Observable state through their references.
/// `ViewStackBudgetTests` keeps the map and the Cockpit under half the device's stack.
struct SeparateView<Content: View>: View {
    let content: () -> Content

    init(@ViewBuilder _ content: @escaping () -> Content) {
        self.content = content
    }

    var body: Content { content() }
}

// MARK: - Landscape, whatever the keyboard does (6.1.0)

/// Width against height, for a layout switch that must hold while the on-screen keyboard is up.
///
/// The keyboard is a bottom safe-area inset: a `GeometryReader` that runs to the bottom of the screen
/// loses its height, and its `safeAreaInsets.bottom` gains as much. An iPad in portrait read 820 x 757
/// pt with the keyboard up (820 x 1074 without), so a screen testing `width > height` went to its
/// landscape layout as soon as a field was focused, on it or in a sheet or a cover over it. Height plus
/// the bottom inset is the distance to the bottom of the screen, keyboard or not. It counts the home
/// indicator either way (20 pt on an iPad), which moves the switch by that much for a window that is
/// nearly square, and for nothing else.
///
/// For a screen with no field low enough to need the keyboard's avoidance, `.ignoresSafeArea(.keyboard)`
/// on its reader does the same, to the point (the route builder, the Cockpit). This is for the screens
/// that keep the avoidance: the Logbook, whose flight detail has its notes at the bottom, and the root.
enum KeyboardProofOrientation {
    static func isLandscape(size: CGSize, bottomInset: CGFloat) -> Bool {
        size.width > size.height + bottomInset
    }
}

private struct NightModeKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    /// True when the user enabled Night mode. Set once near the app root from
    /// `AppState.settings.nightMode`; the flight instruments read it to dim their palette. (UX-09)
    var isNightMode: Bool {
        get { self[NightModeKey.self] }
        set { self[NightModeKey.self] = newValue }
    }
}

// MARK: - Cockpit Theme (v4 UI/UX Revamp foundation)

/// The three cockpit display modes. Generalises the binary night-mode toggle (UX-09) into a
/// readable-in-any-light system the revamped screens theme against:
/// - `day` — the standard dark cockpit (unchanged from today).
/// - `sunlight` — high-contrast, brighter, for direct-sun readability.
/// - `night` — red-shifted, dimmed, to preserve scotopic dark adaptation.
enum CockpitThemeMode: String, CaseIterable, Codable, Sendable, Identifiable {
    case day, sunlight, night
    var id: String { rawValue }
}

/// A complete semantic palette resolved from a `CockpitThemeMode`. Revamped views read it from the
/// environment (`@Environment(\.cockpitTheme)`) and use the semantic tokens (`action`, `onTarget`,
/// `textPrimary`, …) so a single mode switch re-themes every screen consistently. `day` maps to the
/// existing `Color` tokens, so the current look is unchanged until a screen opts into the theme.
struct CockpitTheme: Equatable {
    let mode: CockpitThemeMode
    let background: Color
    let panel: Color
    /// One step lighter than `panel`, for a card sitting ON a panel. Kept distinct rather than
    /// folded into `panel` so the background → panel → card layering survives a mode switch.
    let card: Color
    let panelStroke: Color
    /// Anything the pilot can touch. Cyan in flight, as on a flight deck, so yellow stays the caution
    /// colour it is there. (v6.0 · P5)
    let action: Color
    let actionText: Color
    /// The active route: the next waypoint, its distance, the NEXT cell. Magenta, as in AC 25-11B.
    let route: Color
    let onTarget: Color
    let warning: Color
    let danger: Color
    let info: Color
    let textPrimary: Color
    let textSecondary: Color
    let textDim: Color
    let glassFill: Color
    let glassStroke: Color

    static func resolve(_ mode: CockpitThemeMode) -> CockpitTheme {
        switch mode {
        case .day: return .day
        case .sunlight: return .sunlight
        case .night: return .night
        }
    }
}

extension CockpitTheme {
    // The in-flight colour contract (v6.0 · P5), from FAA AC 25-11B tables 5-1 and 5-2: red for
    // warnings only, amber for cautions only, green for normal / done, magenta for the active route,
    // cyan for what can be touched, white for data. Aviation gold stays the brand colour on the
    // ground screens; in flight it read as a caution. `.day` therefore no longer maps 1:1 onto the
    // legacy tokens for `action` (was `.aviationGold`) and `route` (new).
    static let day = CockpitTheme(
        mode: .day,
        background: .cockpitBackground, panel: .panelBackground, card: .cardBackground,
        panelStroke: Color(white: 0.18),
        action: Color(red: 0.24, green: 0.78, blue: 0.93), actionText: Color(red: 0.02, green: 0.07, blue: 0.09),
        route: Color(red: 0.89, green: 0.30, blue: 0.69),
        // `warning` was the one token that did NOT map to its legacy counterpart: it was a custom
        // orange (0.91, 0.56, 0.18) while every caution surface in the app paints `.aviationAmber`
        // (1.0, 0.75, 0.0). That broke `.day`'s contract of reproducing the legacy palette exactly,
        // and amber — not orange — is the aviation caution colour. Aligned. (cycle-2 P7-1)
        onTarget: .aviationGreen, warning: .aviationAmber,
        danger: .aviationRed, info: .altimeterBlue,
        textPrimary: .primaryText, textSecondary: .secondaryText, textDim: .dimText,
        glassFill: Color(white: 1.0).opacity(0.06), glassStroke: Color(white: 1.0).opacity(0.14)
    )

    static let sunlight = CockpitTheme(
        mode: .sunlight,
        background: .black, panel: Color(white: 0.10), card: Color(white: 0.16),
        panelStroke: Color(white: 0.30),
        action: Color(red: 0.31, green: 0.85, blue: 1.0), actionText: .black,
        route: Color(red: 1.0, green: 0.36, blue: 0.78),
        onTarget: Color(red: 0.30, green: 0.92, blue: 0.45),
        warning: Color(red: 1.0, green: 0.66, blue: 0.10),
        danger: Color(red: 1.0, green: 0.30, blue: 0.30),
        info: Color(red: 0.45, green: 0.74, blue: 1.0),
        textPrimary: .white, textSecondary: Color(white: 0.82), textDim: Color(white: 0.62),
        glassFill: Color(white: 1.0).opacity(0.10), glassStroke: Color(white: 1.0).opacity(0.22)
    )

    static let night = CockpitTheme(
        mode: .night,
        background: Color(red: 0.06, green: 0.02, blue: 0.02),
        panel: Color(red: 0.10, green: 0.045, blue: 0.045),
        card: Color(red: 0.14, green: 0.065, blue: 0.065),
        panelStroke: Color(red: 0.20, green: 0.09, blue: 0.09),
        action: Color(red: 0.78, green: 0.28, blue: 0.16),
        actionText: Color(red: 0.95, green: 0.80, blue: 0.76),
        // Night stays in the red family for dark adaptation; the route is a dim rose, not magenta.
        route: Color(red: 0.70, green: 0.26, blue: 0.40),
        onTarget: .nightOnTarget, warning: Color(red: 0.55, green: 0.26, blue: 0.0),
        danger: .nightStall, info: Color(red: 0.62, green: 0.30, blue: 0.26),
        textPrimary: Color(red: 0.90, green: 0.62, blue: 0.56),
        textSecondary: Color(red: 0.60, green: 0.35, blue: 0.32),
        textDim: Color(red: 0.42, green: 0.24, blue: 0.22),
        glassFill: Color(red: 0.78, green: 0.30, blue: 0.26).opacity(0.08),
        glassStroke: Color(red: 0.78, green: 0.30, blue: 0.26).opacity(0.20)
    )
}

extension UIColor {
    /// The track already flown, on the in-flight maps. Teal: readable on the light ICAO chart and on
    /// satellite imagery, and none of the colours the flight-deck contract reserves. The map delegates
    /// run outside SwiftUI's environment, so they can't read `CockpitTheme`. (v6.0 · P5)
    static let flownTrack = UIColor(red: 0.0, green: 0.56, blue: 0.70, alpha: 1.0)
}

private struct CockpitThemeKey: EnvironmentKey {
    static let defaultValue = CockpitTheme.day
}

extension EnvironmentValues {
    /// The active cockpit theme palette. Injected once near the app root from the user's theme mode;
    /// revamped screens read it instead of hardcoding colors. (v4 UI/UX Revamp)
    var cockpitTheme: CockpitTheme {
        get { self[CockpitThemeKey.self] }
        set { self[CockpitThemeKey.self] = newValue }
    }
}

struct AltimeterView: View {
    let altitudeFeet: Double
    let gpsSignalStatus: GPSSignalStatus
    @Environment(\.isNightMode) private var nightMode

    /// Altimeter background: the brightest emitter on the panel — dimmed to dark red at night. (UX-09)
    private var altimeterFill: Color { nightMode ? .nightAltimeterBackground : .altimeterBlue }
    /// Altitude text: black on daytime blue, dim amber at night.
    private var altimeterText: Color { nightMode ? .nightInstrumentText : .black }

    /// Dynamic font size based on digit count to ensure full number is always visible
    private var altitudeFontSize: CGFloat {
        let altitude = Int(altitudeFeet)
        let digitCount = String(abs(altitude)).count
        switch digitCount {
        case 1, 2:
            return 36  // 0-99
        case 3:
            return 32  // 100-999
        case 4:
            return 26  // 1000-9999
        default:
            return 20  // 10000-99999+
        }
    }

    /// Whether to show failure flag overlay
    private var showFailureFlag: Bool {
        gpsSignalStatus == .degraded || gpsSignalStatus == .lost
    }

    /// Failure level for the flag
    private var failureLevel: InstrumentFailureFlag.FailureLevel {
        gpsSignalStatus == .lost ? .lost : .degraded
    }

    // Intentionally untranslated: aviation instrument labels (ALT, FT, MSL)
    var body: some View {
        VStack(spacing: 4) {
            // Altitude label
            Text("ALT")
                .font(.aero(size: 12, weight: .bold))
                .foregroundColor(.secondaryText)

            // Altitude display
            ZStack {
                // Background
                RoundedRectangle(cornerRadius: 8)
                    .fill(altimeterFill)

                // Altitude value (hidden when GPS lost)
                if gpsSignalStatus != .lost {
                    VStack(spacing: 2) {
                        Text("\(Int(altitudeFeet))")
                            .font(.aero(size: altitudeFontSize, weight: .bold, design: .monospaced))
                            .foregroundColor(altimeterText)
                            .minimumScaleFactor(0.5)
                            .lineLimit(1)

                        Text("FT")
                            .font(.aero(size: 12, weight: .medium))
                            .foregroundColor(altimeterText.opacity(0.7))
                    }
                    .padding(.horizontal, 4)
                }

                // Failure flag overlay
                if showFailureFlag {
                    InstrumentFailureFlag(level: failureLevel, size: CGSize(width: 100, height: 70))
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                }
            }
            .frame(width: 100, height: 70)

            // MSL indicator
            Text("MSL")
                .font(.aero(size: 12, weight: .medium, design: .monospaced))
                .foregroundColor(.secondaryText)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Altitude")
        .accessibilityValue(AltimeterView.accessibilityValue(
            altitudeFeet: Int(altitudeFeet), gpsLost: gpsSignalStatus == .lost))
        .accessibilityAddTraits(.updatesFrequently)
    }

    /// Composes the VoiceOver value string (pure + static, unit-tested). (UX-10)
    static func accessibilityValue(altitudeFeet: Int, gpsLost: Bool) -> String {
        gpsLost ? L10n.Accessibility.instrumentGPSLost : L10n.Accessibility.altitudeMSL(altitudeFeet)
    }
}

// MARK: - Pulse Animation Modifier

/// A pulse animation to draw attention to a button - 2 distinct pulses
struct PulseModifier: ViewModifier {
    let isActive: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// In-flight only: the halo takes the theme's action colour (cyan since 6.0, not gold). (v6.0 · P5)
    @Environment(\.cockpitTheme) private var theme
    @State private var pulseCount = 0
    @State private var isPulsing = false

    func body(content: Content) -> some View {
        content
            .overlay(
                // Inset by negative half of stroke width so inner edge of stroke is flush with button
                RoundedRectangle(cornerRadius: 12)
                    .inset(by: -3)
                    .stroke(theme.action, lineWidth: isPulsing ? 6 : 0)
                    .opacity(isPulsing ? 0.9 : 0)
                    .animation(.easeInOut(duration: 0.4), value: isPulsing)
            )
            .onChange(of: isActive) { _, newValue in
                if newValue {
                    startPulseSequence()
                } else {
                    pulseCount = 0
                    isPulsing = false
                }
            }
            .onAppear {
                if isActive {
                    startPulseSequence()
                }
            }
    }
    
    private func startPulseSequence() {
        guard !reduceMotion else { return } // no attention-pulse animation under Reduce Motion (UX-18)
        pulseCount = 0
        doPulse()
    }
    
    private func doPulse() {
        guard pulseCount < 2 else {
            isPulsing = false
            return
        }
        
        // Pulse on
        isPulsing = true
        
        // Pulse off after 0.4s
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
            isPulsing = false
            pulseCount += 1
            
            // Start next pulse after short gap
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                doPulse()
            }
        }
    }
}

// MARK: - Settings Row

/// A navigation row component for the settings hub, displaying an icon, title, and subtitle
/// A settings-hub section row, styled as a cockpit card (tinted icon circle + title/subtitle +
/// chevron). The reference implementation of the v4 UI/UX Revamp cockpit language for list surfaces: dark
/// `cardBackground`, per-section accent in a soft circle, a gold-bordered selected state for the iPad
/// split view, and an optional badge (e.g. BETA). Title/subtitle use semantic fonts so they scale
/// with Dynamic Type. (v4 UI/UX Revamp reference)
struct SettingsRow: View {
    let icon: String
    let title: String
    let subtitle: String
    var tint: Color = .aviationGold
    var badge: String? = nil
    var isSelected: Bool = false

    var body: some View {
        HStack(spacing: 13) {
            ZStack {
                Circle()
                    .fill(tint.opacity(0.16))
                    .frame(width: 38, height: 38)
                Image(systemName: icon)
                    .font(.aero(size: 17, weight: .semibold))
                    .foregroundColor(tint)
            }
            .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(title)
                        .font(.aero(.subheadline))
                        .foregroundColor(.primaryText)
                    if let badge {
                        Text(badge)
                            .font(.aero(.caption2).weight(.bold))
                            .foregroundColor(.black)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1)
                            .background(RoundedRectangle(cornerRadius: 5).fill(tint))
                    }
                }
                // Two lines: the iPad's Settings column is narrower than an iPhone, and the French and German
                // subtitles were cut ("Éléments mémoire, langue, aff…"), the shorter ones too. (review UX11-47)
                Text(subtitle)
                    .font(.aero(.caption))
                    .foregroundColor(.secondaryText)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 6)

            Image(systemName: "chevron.right")
                .font(.aero(size: 14, weight: .semibold))
                .foregroundColor(.dimText)
                .accessibilityHidden(true)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .background(
            RoundedRectangle(cornerRadius: 14)
                .fill(Color.cardBackground)
                .overlay(
                    RoundedRectangle(cornerRadius: 14)
                        .strokeBorder(isSelected ? Color.aviationGold.opacity(0.7) : Color.white.opacity(0.06),
                                      lineWidth: isSelected ? 1.5 : 1)
                )
        )
        .accessibilityElement(children: .combine)
    }
}

// MARK: - Cockpit Settings Components (settings sub-page revamp)

/// Lays settings rows out in a card with leading-inset hairlines between them (none after the last).
/// `_VariadicView` is how SwiftUI itself interleaves separators between ViewBuilder children.
private struct SettingsRowSeparators: _VariadicView_MultiViewRoot {
    func body(children: _VariadicView.Children) -> some View {
        let lastID = children.last?.id
        return VStack(spacing: 0) {
            ForEach(children) { child in
                child
                if child.id != lastID {
                    Rectangle()
                        .fill(Color.white.opacity(0.06))
                        .frame(height: 0.5)
                        .padding(.leading, 14)
                }
            }
        }
    }
}

/// A vertical scroll of cockpit cards on the cockpit background — the shell for a settings sub-page.
struct SettingsPage<Content: View>: View {
    @ViewBuilder var content: Content
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                content
            }
            .padding(.horizontal, 16)
            .padding(.top, 14)
            .padding(.bottom, 28)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(Color.cockpitBackground.ignoresSafeArea())
        .scrollContentBackground(.hidden)
    }
}

/// A titled group: uppercase accent header + a card holding rows, plus an optional footer line.
struct SettingsGroup<Content: View>: View {
    var title: String? = nil
    var tint: Color = .aviationGold
    var footer: String? = nil
    @ViewBuilder var content: Content
    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            if let title {
                Text(title.uppercased())
                    .font(.aero(.caption).weight(.semibold))
                    .tracking(1.4)
                    .foregroundColor(tint)
                    .padding(.horizontal, 4)
            }
            _VariadicView.Tree(SettingsRowSeparators()) { content }
                .background(Color.cardBackground)
                .clipShape(RoundedRectangle(cornerRadius: 14))
                .overlay(
                    RoundedRectangle(cornerRadius: 14)
                        .strokeBorder(Color.white.opacity(0.07), lineWidth: 1)
                )
            if let footer {
                Text(footer)
                    .font(.aero(.caption2))
                    .foregroundColor(.dimText)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 6)
            }
        }
    }
}

/// The leading content of a settings row: tinted icon disc + title + optional subtitle, then a spacer
/// so a trailing control (toggle, value, chevron) is pushed to the edge.
struct SettingsRowLabel: View {
    var icon: String? = nil
    let title: String
    var subtitle: String? = nil
    var tint: Color = .aviationGold
    var titleColor: Color = .primaryText
    var body: some View {
        HStack(spacing: 13) {
            if let icon {
                ZStack {
                    Circle().fill(tint.opacity(0.16)).frame(width: 34, height: 34)
                    Image(systemName: icon)
                        .font(.aero(size: 16, weight: .semibold))
                        .foregroundColor(tint)
                }
                .accessibilityHidden(true)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.aero(.subheadline)).foregroundColor(titleColor)
                if let subtitle {
                    Text(subtitle)
                        .font(.aero(.caption))
                        .foregroundColor(.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 8)
        }
    }
}

/// A row carrying a gold-tinted toggle. The whole label is the toggle's label, so VoiceOver reads
/// the title and switch state together.
struct SettingsToggleRow: View {
    var icon: String? = nil
    let title: String
    var subtitle: String? = nil
    var tint: Color = .aviationGold
    @Binding var isOn: Bool
    var body: some View {
        Toggle(isOn: $isOn) {
            SettingsRowLabel(icon: icon, title: title, subtitle: subtitle, tint: tint)
        }
        .tint(tint)
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }
}

/// A tappable row (navigation push or action), optionally showing a trailing value and a chevron.
struct SettingsButtonRow: View {
    var icon: String? = nil
    let title: String
    var subtitle: String? = nil
    var tint: Color = .aviationGold
    var value: String? = nil
    var showsChevron: Bool = true
    var destructive: Bool = false
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                SettingsRowLabel(icon: icon, title: title, subtitle: subtitle,
                                 tint: destructive ? .aviationRed : tint,
                                 titleColor: destructive ? .aviationRed : .primaryText)
                if let value {
                    Text(value).font(.aero(.subheadline)).foregroundColor(.secondaryText).lineLimit(1)
                }
                if showsChevron {
                    Image(systemName: "chevron.right")
                        .font(.aero(size: 13, weight: .semibold))
                        .foregroundColor(.dimText)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 11)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

/// A read-only row: label on the left, a static value on the right.
struct SettingsValueRow: View {
    var icon: String? = nil
    let title: String
    var subtitle: String? = nil
    var tint: Color = .aviationGold
    let value: String
    /// Colour of the value text — override to keep a status semantic (e.g. green/red authorisation).
    var valueColor: Color = .secondaryText
    var body: some View {
        HStack(spacing: 10) {
            SettingsRowLabel(icon: icon, title: title, subtitle: subtitle, tint: tint)
            Text(value)
                .font(.aero(.subheadline).weight(.medium))
                .foregroundColor(valueColor)
                .textSelection(.enabled)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
    }
}

/// A row that opens a menu picker for an enum/value selection (label · current value · chevron).
struct SettingsMenuRow<T: Hashable, Options: View>: View {
    var icon: String? = nil
    let title: String
    var subtitle: String? = nil
    var tint: Color = .aviationGold
    @Binding var selection: T
    @ViewBuilder var options: Options
    var body: some View {
        // The label is laid out HERE rather than handed to the Picker. A `.menu` picker style
        // DISCARDS a custom label and renders only the selected value, so every menu row in Settings
        // was losing its title and subtitle and appearing as a lone centred value — the checklist
        // language read as a bare "Auto (System Language)" with nothing saying what it set.
        // (device pass)
        //
        // Side by side when both fit on one line; otherwise the menu goes UNDER the label. A long
        // value ("Auto (System Language)", set in B612) used to take the width and squeeze the
        // description into a tall column of short lines. (on-device review #1, G-09)
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 12) {
                SettingsRowLabel(icon: icon, title: title, subtitle: subtitle, tint: tint)
                    .fixedSize(horizontal: true, vertical: false)
                Spacer(minLength: 8)
                picker
            }
            VStack(alignment: .leading, spacing: 4) {
                SettingsRowLabel(icon: icon, title: title, subtitle: subtitle, tint: tint)
                picker
                    .padding(.leading, icon == nil ? 0 : 47)   // under the title, past the icon
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 5)
    }

    private var picker: some View {
        Picker(selection: $selection) {
            options
        } label: {
            EmptyView()
        }
        .pickerStyle(.menu)
        .labelsHidden()
        .tint(.secondaryText)
        .fixedSize()
    }
}

// MARK: - Cockpit Instrument Panel (v4 UI/UX Revamp HUD)

/// On-target state of the live speed, encoded by SHAPE/POSITION (the bar) as well as color, so it
/// reads for color-blind pilots and in any theme. (v4 UI/UX Revamp)
enum InstrumentTargetState: Equatable {
    case onTarget
    case caution
    case neutral

    /// Bar/accent color for this state in the given theme.
    func barColor(in theme: CockpitTheme) -> Color {
        switch self {
        case .onTarget: return theme.onTarget
        case .caution: return theme.warning
        case .neutral: return theme.textDim
        }
    }
}

/// The color-blind-safe on-target proximity bar: a centered capsule whose WIDTH encodes how close the
/// live value is to its target (full = on target, shrinking with deviation) and whose COLOR encodes
/// the target state — so the reading never depends on color alone. Shared by the full instruments and
/// `CockpitInstrumentPanel` so they render identically in any theme. (v4 UI/UX Revamp)
struct InstrumentTargetBar: View {
    /// 0...1 fill of the bar (1 = on target).
    let fraction: Double
    let state: InstrumentTargetState

    @Environment(\.cockpitTheme) private var theme

    var body: some View {
        GeometryReader { geo in
            Capsule()
                .fill(state.barColor(in: theme))
                .frame(width: max(0, min(1, fraction)) * geo.size.width, height: 4)
                .frame(maxWidth: .infinity, alignment: .center)
        }
        .frame(height: 4)
    }
}

// MARK: - Cockpit Instrument Strip (live, safety-bearing)

/// The real in-flight instrument strip for the revamped HUD: SPD / ALT / HDG in one horizontal
/// Liquid-Glass panel with the color-blind-safe on-target bar — the look of `CockpitInstrumentPanel`,
/// but carrying the live SAFETY behavior (GPS-failure flags, VoiceOver values). The safety LOGIC is the same shared, unit-tested code the boxed instruments use
/// (`SpeedIndicatorView.annunciationState` / `.accessibilityValue` / `.targetBarFraction` / `.barState`,
/// `AltimeterView.accessibilityValue`, `InstrumentFailureFlag`); only the visual layout
/// is new. (v4 UI/UX Revamp)
struct CockpitInstrumentStrip: View {
    let speedKnots: Double           // ground speed (display fallback)
    let targetSpeed: Int?
    let gpsSignalStatus: GPSSignalStatus
    let altitudeFeet: Double
    /// False while the fix has no height: "---" in its place, never 0 ft. (review ST11-32)
    var altitudeKnown: Bool = true
    /// False where there is no speed at all, a follower's with nothing heard: "---". (6.12.0)
    var speedKnown: Bool = true
    var headingDegrees: Double? = nil
    var verticalSpeedFPM: Double? = nil
    /// The Cockpit, on both devices: values at `CockpitType.value`, labels at `CockpitType.label`.
    /// (v6.0 · P2, P6; iPhone pass)
    var kneeboard: Bool = false
    /// The fourth cell on the iPad: the next waypoint, in the route's magenta, with its bearing,
    /// distance, ETE and ETA (`StripNextCell`). Nil: three cells (the phone, which has its next line).
    /// Present in every phase the strip is, "—" with no route, so the cells never divide again: GS, ALT
    /// and TRK then take their widest values' width, NEXT the rest. (v6.0 · P2; 6.2, the read band)
    var next: NextFigures? = nil
    /// A tap on NEXT: ROUTE. (6.2)
    var onNextTap: (() -> Void)? = nil
    /// A tap on GS: the Cockpit's V-SPEEDS, which the phone's picker row has no room for. (6.2, Q8)
    var onSpeedTap: (() -> Void)? = nil
    /// NEXT's language, "fr"; nil, the app's. For the French previews and tests.
    var language: String? = nil
    /// The phone on its side (6.2, PR 5): the values at 28 pt, and ALT's vertical speed beside its label
    /// rather than on a line of its own, so the strip fits the column with the act band under it (the
    /// author's answer to the plan's Q2).
    var compact: Bool = false
    /// The phone upright (6.2.0, device check 11 Oct): the values at their full size, but the vertical
    /// speed beside ALT's label and 4 pt above and below, as on its side. Its own line under ALT made the
    /// strip 100 pt tall, of a phone whose chart had about 290.
    var tight: Bool = false

    /// The values in the phone's column on its side.
    static let compactValueSize: CGFloat = 28

    /// The vertical speed beside ALT's label rather than on a line under the value.
    private var speedBesideLabel: Bool { compact || tight }

    /// Whether GS, ALT and TRK hug their widest values, leaving NEXT the rest.
    private var hugsValues: Bool { kneeboard && next != nil }

    private var valueSize: CGFloat { kneeboard ? (compact ? Self.compactValueSize : CockpitType.value) : 24 }
    private var labelSize: CGFloat { kneeboard ? CockpitType.label : 11 }
    private var flagSize: CGSize { kneeboard ? CGSize(width: 110, height: 54) : CGSize(width: 70, height: 34) }

    /// Vertical speed for the ALT cell, formatted (e.g. "↑480" / "↓300") with a colour — shown only
    /// above ±50 fpm so level flight stays clean. Hidden when GPS is lost. Its line is there either way
    /// (`altitudeCell`), so the strip never changes height.
    private var verticalSpeedDisplay: (text: String, color: Color)? {
        guard gpsSignalStatus != .lost, let vs = verticalSpeedFPM, abs(vs) >= 50 else { return nil }
        let rounded = Int((vs / 10).rounded()) * 10
        return (vs > 0 ? "↑\(abs(rounded))" : "↓\(abs(rounded))", vs > 0 ? theme.onTarget : theme.info)
    }

    @Environment(\.cockpitTheme) private var theme

    /// Always GPS ground speed — the app has no pitot or AoA source. See
    /// `SpeedIndicatorView.annunciationState` for why the wind-derived estimate was removed.
    private var displaySpeed: Double { speedKnots }

    private var speedState: SpeedIndicatorView.SpeedState {
        SpeedIndicatorView.annunciationState(
            displaySpeed: displaySpeed, targetSpeed: targetSpeed ?? 0, gpsSignalStatus: gpsSignalStatus)
    }

    private var showFailureFlag: Bool { gpsSignalStatus == .degraded || gpsSignalStatus == .lost }
    private var failureLevel: InstrumentFailureFlag.FailureLevel { gpsSignalStatus == .lost ? .lost : .degraded }

    /// GS is data, white, in every phase: never coloured against the checklist's target speed, which is an airspeed.
    /// Wind alone kept it amber for most of a flight, a standing false caution on the band's largest figure; and a
    /// green GS on final with a tailwind was the target airspeed less the wind. (review UX11-03, the author's
    /// decision d6: white, no bar)
    private var speedColor: Color { theme.textPrimary }

    var body: some View {
        // Top-aligned: the labels on one line and the values on the next, whatever each cell carries
        // under its value (the target bar, the vertical speed). Centred, the cell with the most lines
        // put its value higher than its neighbours'. The strip takes its tallest cell's height, and the
        // dividers run its height. (6.1.0)
        HStack(alignment: .top, spacing: 0) {
            speedCell
                .readBandPart(.speed)
            divider
            altitudeCell
                .readBandPart(.altitude)
            divider
            headingCell
                .readBandPart(.track)
            if kneeboard, let next {
                divider
                SeparateView { StripNextCell(figures: next, onTap: onNextTap, language: language) }
                    .frame(maxWidth: .infinity)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        // 4 pt on the phone, upright and in its column on its side, which holds the header, the pages'
        // picker, the strip, the next and NOW line and the act band in 370 pt. (6.1, device check; 6.2,
        // PR 5; 6.2.0, device check 11 Oct)
        .padding(.vertical, speedBesideLabel ? 4 : CockpitType.size(kneeboard: 10, phone: 6))
        .padding(.horizontal, 8)
        .background(theme.glassFill, in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(theme.glassStroke, lineWidth: 0.5))
    }

    private var speedCell: some View {
        // GS, not SPD: it is ground speed, the app has no airspeed source. (v6.0 · P2)
        cell(label: kneeboard ? "GS kt" : "SPD kt", widest: "000") {
            // Every line keeps its room whatever it shows: the target bar in a phase without a target
            // speed, the value under the GPS failure flag. Lines that came and went resized the strip,
            // and moved everything under it, in flight. (6.1.0)
            VStack(spacing: 0) {
                flagged(Text(speedKnown ? "\(Int(max(0, displaySpeed)))" : "---")
                    .font(.aero(size: kneeboard ? valueSize : 30, weight: .medium, design: .monospaced))
                    .foregroundColor(speedColor)
                    .minimumScaleFactor(0.6).lineLimit(1))
                InstrumentTargetBar(
                    fraction: targetSpeed.map {
                        SpeedIndicatorView.targetBarFraction(displaySpeed: displaySpeed, targetSpeed: $0)
                    } ?? 0,
                    state: SpeedIndicatorView.barState(for: speedState)
                )
                .frame(maxWidth: kneeboard ? 110 : 72).padding(.top, compact ? 1 : 3)
                // No bar (d6): its line keeps its room, so the strip's height and every cell stay as they were.
                .opacity(0)
                .accessibilityHidden(true)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Ground speed")
        // The speed, as drawn: no target state (d6).
        .accessibilityValue(gpsSignalStatus == .lost || !speedKnown ? L10n.Accessibility.instrumentGPSLost
            : L10n.Accessibility.groundSpeed(Int(max(0, displaySpeed))))
        .accessibilityAddTraits(.updatesFrequently)
        .modifier(SpeedCellTap(action: onSpeedTap))
    }

    private var altitudeCell: some View {
        // The widest altitude as the cell writes it, grouped for the region ("88'888", "88,888").
        // In the phone's column on its side the vertical speed sits beside the label, where the cell has
        // room: under the value it took a line of the column's height. (6.2, PR 5)
        cell(label: "ALT ft", widest: 88_888.formatted(.number), accessory: {
            if speedBesideLabel { verticalSpeedText }
        }) {
            // The vertical speed's line is always there, empty in level flight: appearing at ±50 fpm it
            // pushed the strip, and the map under it, down a line and back up, in flight. The value
            // keeps its room under the GPS failure flag too. (6.1.0)
            VStack(spacing: 1) {
                flagged(Text(altitudeKnown ? "\(Int(max(0, altitudeFeet)))" : "---")
                    .font(.aero(size: valueSize, weight: .medium, design: .monospaced))
                    .foregroundColor(theme.textPrimary)
                    .minimumScaleFactor(0.5).lineLimit(1))
                if !speedBesideLabel { verticalSpeedText }
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Altitude")
        .accessibilityValue(altitudeKnown || gpsSignalStatus == .lost
            ? AltimeterView.accessibilityValue(altitudeFeet: Int(altitudeFeet), gpsLost: gpsSignalStatus == .lost)
            : L10n.Accessibility.altitudeUnknown)
        .accessibilityAddTraits(.updatesFrequently)
        // On the phone the three cells are about 118 pt each, and "3'499" at the value size takes all
        // of it: the altitude, the widest figure, gets its width first. (iPhone pass)
        .frame(minWidth: kneeboard && CockpitScale.current == .phone ? 140 : 0)
    }

    /// "↑480" in its widest value's room, empty in level flight and with GPS lost (`verticalSpeedDisplay`).
    private var verticalSpeedText: some View {
        Text(verticalSpeedDisplay?.text ?? "↑000")
            .font(.aero(size: labelSize, weight: .semibold, design: .monospaced))
            .foregroundColor(verticalSpeedDisplay?.color ?? .clear)
            .lineLimit(1)
            .opacity(verticalSpeedDisplay == nil ? 0 : 1)
    }

    private var headingCell: some View {
        // TRK on the kneeboard: it is the GPS track, which the compact strip spells out underneath.
        cell(label: kneeboard ? "TRK" : "HDG", widest: "000°") {
            // Flagged with GS and ALT when the GPS is lost: a track drawn plainly read as live. (review UX11-37)
            flagged(Text(headingDegrees.map { String(format: "%03d°", (Int($0.rounded()) % 360 + 360) % 360) } ?? "---")
                .font(.aero(size: valueSize, weight: .medium, design: .monospaced))
                .foregroundColor(theme.textPrimary)
                .minimumScaleFactor(0.5).lineLimit(1))
            if !kneeboard {
                Text("track").font(.aero(size: 10)).foregroundColor(theme.textSecondary)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Heading")
        .accessibilityValue(gpsSignalStatus == .lost ? L10n.Accessibility.instrumentGPSLost
            : headingDegrees.map { L10n.Accessibility.track((Int($0.rounded()) % 360 + 360) % 360) }
            ?? L10n.Accessibility.trackUnknown)
    }

    /// A cell's value, across the cell, hidden with GPS lost, and the failure flag over it. The flag is
    /// centred on the value's line, not on the cell: the ALT cell carries the vertical speed's line under
    /// its value, and over the whole cell its flag sat lower than the one over GS. (6.1.0)
    private func flagged<Value: View>(_ value: Value) -> some View {
        value
            .opacity(gpsSignalStatus == .lost ? 0 : 1)
            .frame(maxWidth: .infinity)
            .overlay { failureFlagOverlay }
    }

    /// The GPS failure flag over a cell's value, never larger than it is: it sat beside the values in the
    /// layout, and at 110 × 54 it was taller than a phone's value line and wider than a narrow phone's
    /// cell, so the strip grew and its neighbours moved whenever GPS degraded, every 45 s on a parked
    /// aircraft. Over the value it takes its room and nothing else. (6.1.0)
    private var failureFlagOverlay: some View {
        GeometryReader { geo in
            if showFailureFlag {
                InstrumentFailureFlag(level: failureLevel,
                                      size: CGSize(width: min(flagSize.width, geo.size.width),
                                                   height: min(flagSize.height, geo.size.height)))
                    .clipShape(RoundedRectangle(cornerRadius: 6))
                    .position(x: geo.size.width / 2, y: geo.size.height / 2)
            }
        }
    }

    private var divider: some View {
        Rectangle().fill(theme.glassStroke).frame(width: 0.5).padding(.vertical, kneeboard ? 8 : 4)
    }

    /// `widest`: the cell's widest value, which sets its width beside NEXT (`hugsValues`). `accessory`:
    /// beside the label (ALT's vertical speed, in the phone's column on its side).
    @ViewBuilder
    private func cell<Content: View, Accessory: View>(label: String, widest: String,
                                                      @ViewBuilder accessory: () -> Accessory = { EmptyView() },
                                                      @ViewBuilder content: () -> Content) -> some View {
        VStack(spacing: 2) {
            HStack(spacing: 6) {
                Text(label).font(.aero(size: labelSize)).foregroundColor(theme.textSecondary)
                accessory()
            }
            content()
        }
        .modifier(StripCellWidth(widest: widest, size: valueSize, hugs: hugsValues))
        // The Apple-sanctioned answer for UI that genuinely cannot scale.
        //
        // These instruments keep fixed point sizes on purpose: a HUD read at a glance from a fixed
        // distance must not reflow or shrink because the pilot raised system text size for reading
        // elsewhere. That is a justified flight-deck deviation, not an oversight — but it left a
        // large-text user with no recourse at all, which is the part that was not justified.
        //
        // `accessibilityShowsLargeContentViewer` is what Apple ships for exactly this case (its
        // canonical use is tab bars): a long press surfaces a large HUD rendition of the element
        // while the element itself stays dimensionally stable. So the instrument keeps its fixed
        // geometry AND a pilot who needs bigger text can read it, without clamping Dynamic Type or
        // rebuilding the layout. (UX-24)
        .accessibilityShowsLargeContentViewer {
            Label(label, systemImage: "gauge.with.needle")
        }
    }


}

/// A strip cell's width. Beside NEXT (`hugs`), as wide as the widest value the cell can show ("88'888"
/// for ALT, in a Swiss region) plus a margin: what is left is NEXT's, the same whatever the values do. Without NEXT (the
/// phone), a third of the strip each, as always. (6.2, the read band)
private struct StripCellWidth: ViewModifier {
    let widest: String
    let size: CGFloat
    let hugs: Bool

    func body(content: Content) -> some View {
        if hugs {
            content.frame(width: Self.width(widest, size: size))
        } else {
            content.frame(maxWidth: .infinity)
        }
    }

    /// The widest value's width in the strip's figures (B612 Mono), and 8 pt each side.
    static func width(_ widest: String, size: CGFloat) -> CGFloat {
        let font = UIFont.aero(size: size, monospaced: true)
        return ceil((widest as NSString).size(withAttributes: [.font: font]).width) + 16
    }
}

/// GS as a way to V-SPEEDS: the cell's whole area, a button to VoiceOver. Nothing without an action.
/// (6.2, Q8)
private struct SpeedCellTap: ViewModifier {
    let action: (() -> Void)?

    func body(content: Content) -> some View {
        if let action {
            content
                .contentShape(Rectangle())
                .onTapGesture(perform: action)
                .accessibilityAddTraits(.isButton)
                .accessibilityHint(Text(verbatim: "V-SPEEDS"))
                .accessibilityIdentifier("strip.speed")
        } else {
            content
        }
    }
}

// MARK: - Cockpit Hero Checklist Item (v4 UI/UX Revamp HUD)

/// The one-glance centerpiece of the revamped in-flight HUD: the CURRENT checklist item rendered
/// large (challenge + response) with the item progress and a tap-to-advance hint. Presentational
/// and themed via `\.cockpitTheme`; the container supplies the surrounding dimmed completed/next
/// items. (v4 UI/UX Revamp)
struct CockpitHeroChecklistItem: View {
    let challenge: String
    var response: String? = nil
    /// e.g. "item 2 / 5"; nil hides the progress line.
    var progressText: String? = nil
    var showAdvanceHint: Bool = true
    /// Scales the type/padding down for the narrower iPhone checklist.
    var isCompact: Bool = false

    @Environment(\.cockpitTheme) private var theme

    // The Cockpit's scale on both devices (v6.0 · P6, iPhone pass).
    private var challengeSize: CGFloat { isCompact ? 20 : CockpitType.item }
    private var responseSize: CGFloat { isCompact ? 16 : CockpitType.response }
    private var metaSize: CGFloat { isCompact ? 11 : CockpitType.label }
    private var pad: CGFloat { isCompact ? 10 : 20 }
    private var corner: CGFloat { isCompact ? 10 : 12 }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if progressText != nil || showAdvanceHint {
                HStack {
                    if let progressText {
                        Text(progressText.uppercased())
                            .font(.aero(size: metaSize))
                            .foregroundColor(theme.textSecondary)
                    }
                    Spacer(minLength: 8)
                    if showAdvanceHint {
                        Label(L10n.ChecklistAction.tapToAdvance, systemImage: "hand.point.up.left")
                            .labelStyle(.titleAndIcon)
                            .font(.aero(size: metaSize))
                            .foregroundColor(theme.action)
                    }
                }
                .padding(.bottom, 1)
            }
            Text(challenge)
                .font(.aero(size: challengeSize, weight: .medium))
                .foregroundColor(theme.textPrimary)
                .lineLimit(2)                 // never run past 2 lines — long item names threw off the HUD
                .minimumScaleFactor(0.6)
            if let response, !response.isEmpty {
                Text(response)
                    .font(.aero(size: responseSize, weight: .medium))
                    // Data, so not cyan: in flight cyan means "you can touch this". (v6.0 · P5)
                    .foregroundColor(theme.textPrimary.opacity(0.85))
                    .lineLimit(2)
                    .minimumScaleFactor(0.7)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(pad)
        .background(theme.panel)
        .overlay(alignment: .leading) {
            Rectangle().fill(theme.action).frame(width: 3)
        }
        .clipShape(RoundedRectangle(cornerRadius: corner))
        .overlay(
            RoundedRectangle(cornerRadius: corner).strokeBorder(theme.panelStroke, lineWidth: 0.5)
        )
    }
}

// MARK: - Page-sized sheets (planning proposal A3)

extension View {
    /// A sheet the size of a page on iPadOS 18 and later: taller and wider than the form sheet a
    /// planning form doesn't fit in (578 × 661 pt on an 11" iPad). iPadOS 17 keeps the form sheet.
    /// Applied to the sheet's content.
    @ViewBuilder
    func pageSizedSheet() -> some View {
        if #available(iOS 18.0, *) {
            presentationSizing(.page)
        } else {
            self
        }
    }
}

