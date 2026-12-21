import SwiftUI

// MARK: - AeroCheck Design Tokens (shared)
//
// The single source of truth for the cockpit colour palette, compiled into the app, the Watch app,
// and the home-screen widget via multi-target membership. These values were previously duplicated in
// DesignSystem.swift (app), AeroCheckWatch/ContentView.swift, and AeroCheckWidget/AeroCheckWidget.swift.
// Keep only cross-platform tokens here (plain SwiftUI `Color`); iOS-only view code, the `CockpitTheme`
// modes, and the night-instrument palette stay in the app's DesignSystem.swift.

extension Color {
    // Primary colors — aviation inspired
    static let aviationBlue = Color(red: 0.1, green: 0.2, blue: 0.4)
    // Accent + surfaces route through AmbientPalette so they can be re-skinned at runtime; absent an
    // installed override they return their standard values, so the default look is unchanged.
    static var aviationGold: Color { AmbientPalette.accent ?? Color(red: 0.85, green: 0.65, blue: 0.2) }
    static let aviationAmber = Color(red: 1.0, green: 0.75, blue: 0.0)

    // Status colors
    static let aviationGreen = Color(red: 0.2, green: 0.7, blue: 0.3)
    static let aviationRed = Color(red: 0.85, green: 0.2, blue: 0.2)
    static let aviationYellow = Color(red: 0.95, green: 0.8, blue: 0.2)
    /// Red for small text (under 18 pt, or 14 pt bold) on the dark surfaces: 5.95:1 on the background, 5.35:1 on the
    /// panel, 4.87:1 on the card, where `aviationRed` is 3.9, 3.5 and 3.2:1, under the 4.5:1 small text needs. Fills,
    /// outlines and large text keep `aviationRed`; on a light surface the text keeps it too. (review UX11-31)
    static var aviationRedText: Color { AmbientPalette.isActive ? aviationRed : Color(red: 1.0, green: 0.35, blue: 0.35) }

    // Background colors (overridable — see note on aviationGold above)
    static var cockpitBackground: Color { AmbientPalette.background ?? Color(red: 0.08, green: 0.08, blue: 0.1) }
    static var panelBackground: Color { AmbientPalette.panel ?? Color(red: 0.12, green: 0.12, blue: 0.15) }
    static var cardBackground: Color { AmbientPalette.card ?? Color(red: 0.15, green: 0.15, blue: 0.18) }

    // Text colors (overridable — see note on aviationGold above; lets a light theme flip text to dark)
    static var primaryText: Color { AmbientPalette.textPrimary ?? Color.white }
    static var secondaryText: Color { AmbientPalette.textSecondary ?? Color(white: 0.7) }
    // 0.58, not 0.5: at 0.5 the dim text was 3.8:1 on the cards and 4.1:1 on the panels, under the
    // 4.5:1 WCAG asks of text, and it carries the 10-12 pt explainers. 0.58 is 5.0:1 and 5.4:1, and
    // still reads as the quietest level under `secondaryText` (0.7). (v6.0 review)
    static var dimText: Color { AmbientPalette.textDim ?? Color(white: 0.58) }

    // Instrument accent
    static let altimeterBlue = Color(red: 0.4, green: 0.6, blue: 0.8)

    // On-accent text: white over the pink runtime accent, black over the standard gold — for text and
    // glyphs sitting ON an `.aviationGold`-filled control.
    static var onAccent: Color { AmbientPalette.isActive ? Color.white : Color.black }

    /// A subtle overlay that adapts: a faint white lift on the dark cockpit, a faint dark tint on a
    /// light runtime theme — so hairlines, insets and inactive fills stay visible in both.
    static func subtleOverlay(_ opacity: Double) -> Color {
        AmbientPalette.isActive ? Color.black.opacity(min(1, opacity * 1.6)) : Color.white.opacity(opacity)
    }
}
