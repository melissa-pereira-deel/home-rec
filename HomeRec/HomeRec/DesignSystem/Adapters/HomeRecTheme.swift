//
//  HomeRecTheme.swift
//  HomeRec
//
//  Home Rec's accent red, and the one place it is defined.
//
//  The Glass kit ships `#F23A3A`. This app runs it deeper, at `#CE3131`, for a
//  reason that can be measured: the accent is a *fill* that carries a white
//  label (record, stop), and white on the kit's red is 3.86:1 — under the 4.5:1
//  WCAG AA asks of text that size. On `#CE3131` the same label measures 5.11:1.
//
//  It is done here rather than in `Vendor/Tokens/GlassColors.swift` because the
//  vendored files stay byte-identical to upstream; the kit offers
//  `GlassTheme` as the seam for exactly this. One consequence follows from
//  that: the kit's own `glassThemeAdaptingToContrast()` writes `.standard`
//  into the environment, which would discard an override injected above it. So
//  every surface applies `homeRecTheme()` instead, and nothing in the app
//  should call the kit's modifier.
//

import SwiftUI
import AppKit

// MARK: - Values

private enum AccentRed {
    /// The kit's `#F23A3A` with each channel at 85%.
    static let fill: UInt32 = 0xCE3131

    /// The kit's pressed red, `#C72121`, taken down by the same 85% so a press
    /// is still the step it was. White on it measures 7.32:1.
    static let pressed: UInt32 = 0xA91C1C

    /// Matches the kit: a disabled control shows the same red, faded, rather
    /// than a grey that would read as a different control.
    static let disabledOpacity = 0.45
}

extension GlassColors {

    /// The kit's palette with the accent family moved; nothing else changes.
    static let homeRec: GlassColors = {
        var colors = GlassColors.standard
        colors.accent = Color(glassHex: AccentRed.fill)
        colors.accentStrong = Color(glassHex: AccentRed.pressed)
        colors.accentMuted = Color(glassHex: AccentRed.fill).opacity(AccentRed.disabledOpacity)
        // The design system gives failure the accent's red on purpose; it has
        // to follow, or an error notice becomes the one bright red left.
        colors.statusDanger = Color(glassHex: AccentRed.fill)
        return colors
    }()

    /// Increased contrast, by the kit's own rule: the fill becomes the pressed
    /// red. Built on the kit's variant so its text and hairline moves carry over.
    static let homeRecHighContrast: GlassColors = {
        var colors = GlassColors.highContrast
        colors.accent = Color(glassHex: AccentRed.pressed)
        colors.accentStrong = Color(glassHex: AccentRed.pressed)
        colors.accentMuted = GlassColors.homeRec.accentMuted
        colors.statusDanger = GlassColors.homeRec.statusDanger
        return colors
    }()
}

extension GlassTheme {

    static let homeRec = GlassTheme(colors: .homeRec)
    static let homeRecHighContrast = GlassTheme(colors: .homeRecHighContrast)

    static func homeRec(contrast: ColorSchemeContrast) -> GlassTheme {
        contrast == .increased ? .homeRecHighContrast : .homeRec
    }
}

// MARK: - Notices

/// The amber of a notice that something needs the user and nothing is lost: the
/// "Applications folder" notice, and the strip about a stems model that didn't
/// download.
enum NoticeTint {
    static let ink = Color(glassHex: 0xFFCF99)
    static let amber = Color(glassHex: 0xFF9F36)
    /// Of `amber`, behind the words.
    static let fillOpacity = 0.12
}

// MARK: - The live indicator

/// The red of "this is recording now": the status label beside the timer, and
/// the menu-bar icon.
///
/// Both used to be `Color.red` / `NSColor.red` — the system's red, a third
/// shade next to the accent and the wordmark's dot, in the same glance.
enum LiveStatusTint {

    /// The status label is a word, and a word on dark glass wants *more* light
    /// under increased contrast. The accent moves the other way there (it is
    /// tuned to sit under white text), so that case takes the kit's text red.
    static func text(in colors: GlassColors, contrast: ColorSchemeContrast) -> Color {
        contrast == .increased ? colors.textAccent : colors.accent
    }

    /// AppKit's status item takes an `NSColor` and has no SwiftUI environment
    /// to read a theme from.
    static let menuBar = NSColor(GlassColors.homeRec.accent)
}

/// The dot beside the status label.
///
/// A view of its own rather than a `Circle` in the caller, because the popover
/// applies the theme to its own body: `@Environment(\.glassTheme)` read by the
/// popover itself still sees the kit's default, and only a child sees ours.
struct LiveStatusDot: View {
    let diameter: CGFloat

    @Environment(\.glassTheme) private var theme

    var body: some View {
        Circle()
            .fill(theme.colors.accent)
            .frame(width: diameter, height: diameter)
    }
}

extension View {

    /// Colours a status label: the live red while recording, primary otherwise.
    func liveStatusForeground(isLive: Bool) -> some View {
        modifier(LiveStatusForeground(isLive: isLive))
    }
}

private struct LiveStatusForeground: ViewModifier {
    let isLive: Bool

    @Environment(\.glassTheme) private var theme
    @Environment(\.colorSchemeContrast) private var contrast

    func body(content: Content) -> some View {
        content.foregroundStyle(
            isLive ? LiveStatusTint.text(in: theme.colors, contrast: contrast) : Color.primary
        )
    }
}

// MARK: - Applying it

extension View {

    /// Applies Home Rec's theme, following the system's Increase Contrast
    /// setting. Use this at the root of every window, popover and sheet.
    func homeRecTheme() -> some View {
        modifier(HomeRecContrastAdaptingTheme())
    }
}

private struct HomeRecContrastAdaptingTheme: ViewModifier {
    @Environment(\.colorSchemeContrast) private var contrast

    func body(content: Content) -> some View {
        content.environment(\.glassTheme, .homeRec(contrast: contrast))
    }
}
