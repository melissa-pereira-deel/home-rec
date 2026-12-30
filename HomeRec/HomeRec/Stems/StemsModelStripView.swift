//
//  StemsModelStripView.swift
//  HomeRec
//
//  The strip itself, at the bottom of the window and of the menu-bar popover.
//
//  The status model is read here and nowhere above, as on the line under a
//  recording: a new percent redraws the strip and nothing around it.
//

import AppKit
import SwiftUI

/// The place for the strip. In the window it lies over the bottom edge and has
/// no part in the layout; in the popover it is a row below everything else, and
/// takes no height without one.
struct StemsModelStripSlot: View {
    let stems: StemsStatusModel
    let compact: Bool
    /// Another notice has the window: one alert at a time.
    var isCovered = false
    /// Gives the keyboard to Show in Finder, which is not part of the strip.
    var focusShowInFinder: () -> Void = {}

    static func height(compact: Bool) -> CGFloat { compact ? 40 : 36 }

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// The window's.
    @State private var hasAppeared = false

    /// What changed while nobody could see it is simply there on opening.
    private var isOnScreen: Bool { compact ? stems.isPopoverOpen : hasAppeared }

    var body: some View {
        let strip = isCovered ? nil : stems.strip
        let height = Self.height(compact: compact)
        ZStack(alignment: .top) {
            if let strip {
                StemsModelStripRow(strip: strip, action: stems.stripAction, compact: compact, isOnScreen: isOnScreen,
                                   press: press)
                    .frame(height: height)
                    .transition(transition)
            }
        }
        .animation(animation(strip == nil ? .swap : .reveal), value: strip == nil)
        // Outside the animation, so that the popover gets its new height at once
        // and the strip only fades where it will be. In the window it slides out
        // from behind this frame's lower edge, which is the window's.
        .frame(maxWidth: .infinity)
        .frame(height: compact && strip == nil ? 0 : height, alignment: .top)
        .onAppear { hasAppeared = true }
        .onDisappear { hasAppeared = false }
    }

    // The popover moves by itself while AppKit gives it its new height.
    static func movement(compact: Bool, reduceMotion: Bool) -> MoveTransition? {
        compact || reduceMotion ? nil : MoveTransition(edge: .bottom)
    }

    private var transition: AnyTransition {
        guard let move = Self.movement(compact: compact, reduceMotion: reduceMotion) else { return .opacity }
        return AnyTransition(move).combined(with: .opacity)
    }

    private func animation(_ token: GlassMotionToken) -> Animation? {
        isOnScreen ? token.resolved(reduceMotion: reduceMotion) : nil
    }

    /// The button is gone as soon as a download begins, and the keyboard with
    /// it. Where the terms are asked first it stays, and keeps the keyboard.
    private func press(hadKeyboard: Bool) {
        let movesKeyboard = StemsFocus.movesKeyboard(hadKeyboard: hadKeyboard, during: NSApp.currentEvent?.type)
        stems.runStripAction()
        if movesKeyboard, stems.stripAction == nil { focusShowInFinder() }
    }
}

private struct StemsModelStripRow: View {
    let strip: StemsModelStrip
    let action: StemsModelStrip.Action?
    let compact: Bool
    let isOnScreen: Bool
    let press: (_ hadKeyboard: Bool) -> Void

    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.glassTheme) private var theme
    @State private var isPointedAt = false
    @FocusState private var isFocused: Bool

    /// Everything but the percent, which is never animated.
    private var saying: String { strip.spokenLabel(beside: action) }

    private var isFailure: Bool {
        if case .failed = strip { return true }
        return false
    }

    var body: some View {
        ZStack {
            content
                .id(saying)
                .transition(isOnScreen ? Self.oneAfterTheOther : .identity)
        }
        .padding(.horizontal, compact ? 16 : GlassSpacing.xl)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(fill)
        .animation(isOnScreen ? GlassMotionToken.quick.resolved(reduceMotion: reduceMotion) : nil, value: saying)
    }

    /// The old words and button go before the new ones come: two sentences seen
    /// through each other can't be read. Only opacity changes, so this is the
    /// same with Reduce Motion.
    private static let oneAfterTheOther = AnyTransition.asymmetric(
        insertion: .opacity.animation(GlassMotionToken.quick.animation.delay(0.10)),
        removal: .opacity.animation(GlassMotionToken.press.animation)
    )

    private var fill: Color {
        isFailure ? NoticeTint.amber.opacity(contrast == .increased ? 0.20 : NoticeTint.fillOpacity) : .white.opacity(0.06)
    }

    private var content: some View {
        HStack(spacing: GlassSpacing.s) {
            Image(systemName: isFailure ? "exclamationmark.triangle.fill" : "arrow.down.circle")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(isFailure ? NoticeTint.amber : .white.opacity(0.62))
                .accessibilityHidden(true)
            Text([strip.what, strip.why(beside: action)].compactMap { $0 }.joined(separator: compact ? "\n" : " "))
                .font(.custom("Inter-Regular", fixedSize: compact ? 10.5 : 11))
                .monospacedDigit()
                .foregroundStyle(isFailure ? NoticeTint.ink : .white.opacity(0.78))
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
                .help(strip.tooltip ?? "")
                .accessibilityLabel(saying)
                .accessibilityValue(strip.spokenValue ?? "")
            if let action { button(action) }
        }
    }

    private func button(_ action: StemsModelStrip.Action) -> some View {
        Button { press(isFocused) } label: {
            Text(action == .tryAgain ? StemsCopy.tryAgain : StemsCopy.checkForUpdates)
                .font(.custom("Archivo", fixedSize: 11))
                .fontWeight(.medium)
                .foregroundStyle(.white.opacity(isPointedAt ? 1 : 0.92))
                .lineLimit(1)
                .fixedSize()
                .padding(.horizontal, GlassSpacing.m)
                .frame(height: 22)
                .background(NoticeTint.ink.opacity(buttonFill), in: Capsule())
                .frame(height: theme.metrics.minimumHitTarget)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .contentShape(.focusEffect, Capsule())
        .glassHover($isPointedAt)
        .focused($isFocused)
        .accessibilityHint(action == .tryAgain ? StemsCopy.spokenTryDownloadAgainHint : "")
    }

    private var buttonFill: Double {
        // The label is light, so a denser fill costs contrast: with Increase
        // Contrast the pointer may add only half as much.
        switch contrast {
        case .increased: isPointedAt ? 0.32 : 0.28
        default: isPointedAt ? 0.24 : 0.16
        }
    }
}
