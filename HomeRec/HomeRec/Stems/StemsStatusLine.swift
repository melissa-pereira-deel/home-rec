//
//  StemsStatusLine.swift
//  HomeRec
//
//  The one quiet line under Show in Finder: how far the stems of the recording
//  on show are, for as long as there is something to say. The same in the
//  window and in the menu-bar popover.
//
//  The status model is read here and nowhere above. A new percent then redraws
//  this line, not the recording UI around it.
//

import Accessibility
import AppKit
import Observation
import SwiftUI

/// The line, or nothing at all: without one it takes no space, not even the gap
/// above it, so the surface is as if stems did not exist.
struct StemsStatusLine: View {
    let stems: StemsStatusModel
    let compact: Bool
    /// Another notice keeps the strip off this surface, so the line can stay.
    var isStripCovered = false
    /// Gives the keyboard to Show in Finder, which is not part of the line.
    var focusShowInFinder: () -> Void = {}

    var body: some View {
        // One message about stems at a time.
        if let line = stems.line, isStripCovered || stems.strip == nil {
            StemsStatusRow(line: line, compact: compact, cancel: stems.cancelStems, tryAgain: stems.tryStemsAgain,
                           focusShowInFinder: focusShowInFinder)
        }
    }
}

private struct StemsStatusRow: View {
    let line: StemsLine
    let compact: Bool
    let cancel: () -> Void
    let tryAgain: () -> Void
    let focusShowInFinder: () -> Void

    private enum Control: Hashable { case tryAgain, cancel }

    @Environment(\.glassTheme) private var theme
    @Environment(\.colorSchemeContrast) private var contrast
    @State private var isPointedAt = false
    @State private var isTryAgainPointedAt = false
    @FocusState private var focus: Control?

    /// The height of the line and the side of the ✕.
    private var target: CGFloat { theme.metrics.minimumHitTarget }

    var body: some View {
        HStack(spacing: 0) {
            status
            if line.offersTryAgain { tryAgainButton }
        }
        // Room for the ✕, and as much on the other side: the text is centred
        // under the filename with or without it, and never moves.
        .padding(.trailing, target)
        .overlay(alignment: .trailing) { cancelButton }
        .contentShape(Rectangle())
        .onHover { isPointedAt = $0 }
    }

    /// Lettered like the filename, being about that file.
    private var status: some View {
        Text(line.text)
            .font(.custom("Archivo", size: compact ? 10.5 : 11.5))
            .monospacedDigit()
            .foregroundStyle(.white.opacity(contrast == .increased ? 0.78 : 0.62))
            .lineLimit(1)
            .padding(.leading, target)
            .frame(height: target)
            .contentShape(Rectangle())
            // On the text and not on the whole line: a tooltip is also what
            // VoiceOver reads as a hint, and there it would replace the hints
            // of the buttons.
            .help(line.tooltip ?? "")
            .accessibilityLabel(StemsCopy.spokenLabel)
            .accessibilityValue(line.spokenValue)
            // VoiceOver has neither a pointer nor the keyboard's focus to bring
            // the ✕ out with.
            .accessibilityAction(named: StemsCopy.spokenCancelStems, cancel)
    }

    /// Lettered like Show in Finder, being something to click.
    private var tryAgainButton: some View {
        Button { press(.tryAgain, tryAgain) } label: {
            Text(StemsCopy.tryAgain)
                .font(.custom("Archivo", size: compact ? 11 : 12))
                .fontWeight(.medium)
                .foregroundStyle(.white.opacity(isTryAgainPointedAt ? 1 : (contrast == .increased ? 0.90 : 0.72)))
                .lineLimit(1)
                // On this side only: the ✕ and its room are on the other.
                .padding(.leading, GlassSpacing.s)
                .frame(height: target)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .glassHover($isTryAgainPointedAt)
        .focused($focus, equals: .tryAgain)
        .accessibilityHint(StemsCopy.spokenTryStemsAgainHint)
    }

    /// Always there and seen only when wanted. Were it added on demand, the
    /// keyboard could never reach it.
    private var cancelButton: some View {
        GlassIconButton(
            systemImage: "xmark",
            accessibilityLabel: StemsCopy.spokenCancelStems,
            symbolSize: 9
        ) { press(.cancel, cancel) }
        .focused($focus, equals: .cancel)
        .opacity(isPointedAt || focus != nil ? 1 : 0)
    }

    /// Either button takes the line away, and the keyboard would go with it.
    private func press(_ control: Control, _ action: () -> Void) {
        // First, while this is still here to have the keyboard.
        if StemsFocus.movesKeyboard(hadKeyboard: focus == control, during: NSApp.currentEvent?.type) {
            focusShowInFinder()
        }
        action()
    }
}

// MARK: - Saying how a split ended

/// Has VoiceOver say that the stems are saved, or that they failed, once, if
/// this surface is on screen when it happens. The line of saved stems is gone by
/// then, which is why this is not part of it.
struct StemsEndAnnouncer: NSViewRepresentable {
    let stems: StemsStatusModel

    func makeNSView(context: Context) -> StemsEndAnnouncerView { StemsEndAnnouncerView() }
    func updateNSView(_ view: StemsEndAnnouncerView, context: Context) { view.stems = stems }
}

/// A view only for the window it is in, which is what knows whether the user
/// can see this surface.
///
/// It follows the model by itself. SwiftUI may leave a closed popover's views
/// alone until it is opened again, and `onChange` would then announce a split
/// that ended long before.
final class StemsEndAnnouncerView: NSView {
    var announce: (String) -> Void = { AccessibilityNotification.Announcement($0).post() }

    var stems: StemsStatusModel? {
        didSet {
            if stems !== oldValue { waitForEnd() }
        }
    }

    /// Hidden, minimized, on another Space and wholly covered all count as not
    /// on screen.
    private var isOnScreen: Bool {
        guard let window else { return false }
        return window.isVisible && window.occlusionState.contains(.visible)
    }

    private func waitForEnd() {
        guard let stems else { return }
        withObservationTracking {
            _ = stems.endCount
        } onChange: { [weak self, weak stems] in
            // Called just before the count goes up, and only the first time.
            Task { @MainActor in
                guard let self, let stems, self.stems === stems else { return }
                self.waitForEnd()
                self.announceIfOnScreen(stems)
            }
        }
    }

    /// Asks the model only when it can speak: asking takes the announcement
    /// away from the other surface.
    private func announceIfOnScreen(_ stems: StemsStatusModel) {
        guard isOnScreen, let words = stems.claimEndAnnouncement() else { return }
        announce(words)
    }
}
