//
//  StemsPopoverRoom.swift
//  HomeRec
//
//  Keeps the menu-bar popover from shrinking and growing back within moments,
//  as the line under a recording or the strip about the model goes and the next
//  thing to say is about to come.
//

import SwiftUI

/// The last row of the popover: the height that the line or the strip has just
/// freed, as plain ground. It goes when nothing has needed it for a while.
///
/// It is among the things that a recording takes away, and so waits for nothing
/// then. The status model is read here and nowhere above, as on the line.
struct StemsPopoverRoom: View {
    let stems: StemsStatusModel
    /// Without one there is no line.
    let hasRecording: Bool

    /// In seconds. What comes next normally does so within milliseconds.
    private static let shortestStay: TimeInterval = 0.5

    @Environment(\.glassTheme) private var theme
    /// The most that was needed lately. Counts only while the popover is open:
    /// what went before leaves nothing to wait for.
    @State private var kept: CGFloat?

    var body: some View {
        let needed = needed, isOpen = stems.isPopoverOpen
        Color.clear
            // Worked out here and not once `kept` has changed, or there would be
            // a moment without either.
            .frame(height: isOpen ? max(0, (kept ?? 0) - needed) : 0)
            .accessibilityHidden(true)
            .onChange(of: isOpen, initial: true) { _, isOpen in kept = isOpen ? needed : nil }
            .onChange(of: needed) { _, needed in
                if let kept, needed > kept { self.kept = needed }
            }
            // Starts over with every change, and ends when the popover closes.
            .task(id: isOpen ? needed : nil) {
                guard isOpen, let kept, needed < kept,
                      (try? await stems.clock.sleep(for: Self.shortestStay)) != nil, !Task.isCancelled else { return }
                self.kept = needed
            }
    }

    /// What the line or the strip takes now. There is never more than one.
    private var needed: CGFloat {
        if stems.strip != nil { return StemsModelStripSlot.height(compact: true) }
        return hasRecording && stems.line != nil ? GlassSpacing.xs + theme.metrics.minimumHitTarget : 0
    }
}
