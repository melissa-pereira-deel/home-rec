//
//  SettingsPopover.swift
//  HomeRec
//
//  The settings shelf's two pop-up menus, rebuilt as one popover.
//
//  The design system deliberately ships no picker component — a settings layout
//  is a product decision, not a design-system one — so this is composed from its
//  primitives: an eyebrow per section, chips for a choice among knowns, nav links
//  for a command.
//
//  The two controls differ on purpose. Format is a *choice* among three short,
//  fixed options, so the chips show the alternatives as well as the current
//  value: picking one is a single click, where the old menu took two, and the
//  fact that other formats exist is visible at rest. Save location is a
//  *command* — it opens a system file picker — so it stays a link.
//
//  Where stems exist, their section takes the place of the save location: the
//  recorder's own "Save to" menu offers the same choices, and format and stems
//  are what a new recording is made with. A Mac that can't split stems keeps
//  the save location.
//
//  Visibility is unchanged: the caller still gates this on `showsSettingsShelf`,
//  so the whole control disappears for the length of a take exactly as the shelf
//  did. Settings are captured at start and cannot change until it ends, and
//  hiding the control says that more plainly than disabling it would.
//

import SwiftUI

struct SettingsPopover: View {

    @EnvironmentObject var viewModel: RecorderViewModel

    /// Nil while stems are off.
    private let stems: StemsStatusModel?

    @State private var isPresented = false

    init(stems: StemsStatusModel? = nil) {
        self.stems = stems
    }

    var body: some View {
        SettingsButton(stems: stems) {
            if !isPresented { viewModel.refreshSaveLocationDisplay() }
            isPresented.toggle()
        }
        .popover(isPresented: $isPresented, arrowEdge: .bottom) {
            SettingsPopoverSurface(stems: stems)
                // A popover is hosted in its own window, so both the ground and the
                // theme have to be applied here: neither is inherited from the view
                // that presented it.
                .homeRecTheme()
        }
        .onPopoverClose(isPresented: isPresented) { stems?.placeDidClose(.settings) }
    }
}

/// The gear. A view of its own so that following the stems status, which its
/// hint depends on, redraws a button and not the popover.
private struct SettingsButton: View {

    let stems: StemsStatusModel?
    let action: () -> Void

    var body: some View {
        GlassIconButton(
            systemImage: "slider.horizontal.3",
            accessibilityLabel: "Settings",
            accessibilityHint: SettingsPopoverContent.accessibilityHint(stems: stems?.settings),
            action: action
        )
    }
}

/// What the popover holds, on its ground.
///
/// This had no ground at all and fell back to the system popover material, which
/// is why it did not match anything. It gets the same glass as every other surface.
///
/// Only the stems panel changes height while the popover is open, so without it
/// the ground is a plain background. Whether there is one never changes while the
/// app runs.
struct SettingsPopoverSurface: View {

    /// Nil while stems are off.
    let stems: StemsStatusModel?

    var body: some View {
        if stems == nil {
            SettingsPopoverContent(stems: nil)
                .background(GlassWindowGround())
        } else {
            SettingsPopoverContent(stems: stems)
                .heldToTop(over: GlassWindowGround())
        }
    }
}

/// What the popover holds, without its ground and theme, so that it can be
/// hosted outside a live popover.
struct SettingsPopoverContent: View {

    /// Nil while stems are off.
    let stems: StemsStatusModel?

    var body: some View {
        VStack(alignment: .leading, spacing: GlassSpacing.l) {
            FormatSection()
            if let stems {
                StemsOrSaveLocationSection(stems: stems)
            } else {
                SaveLocationSection()
            }
        }
        .padding(GlassSpacing.xl)
        .frame(minWidth: 250, alignment: .leading)
    }

    /// Names the sections on show. `stems` is nil while stems are off.
    static func accessibilityHint(stems: StemsSettingsStatus?) -> String {
        switch stems {
        case nil, .hidden: "Recording format and save location"
        case .notKnownYet, .off, .on: "Recording format and stems"
        }
    }
}

extension View {

    /// Calls `action` once each time the popover presented here closes.
    ///
    /// Not `onDisappear` on the popover's content, which macOS does not call
    /// when a popover closes. The gear, a click outside and Escape all set
    /// `isPresented` to false. When the presenting view itself goes, as the gear
    /// does when a take begins, the popover closes and the value stays true.
    func onPopoverClose(isPresented: Bool, perform action: @escaping () -> Void) -> some View {
        onChange(of: isPresented) { _, isPresented in
            if !isPresented { action() }
        }
        .onDisappear {
            if isPresented { action() }
        }
    }
}

extension View {

    /// Puts a popover's content on its ground, and keeps it at the top while the
    /// popover changes height.
    func heldToTop(over ground: some View) -> some View {
        HeldToTop {
            frame(maxHeight: .infinity, alignment: .top)
                .background(ground)
        }
    }
}

/// AppKit animates a popover to its content's new height, and until it gets
/// there SwiftUI centres the content in it: everything above a new row would
/// slide up out of the popover and back down.
///
/// The content's own height is always the answer to how high this is, whatever
/// is proposed. A popover whose content would settle for less never grows, and
/// one whose content would take more never shrinks.
private struct HeldToTop: Layout {

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        subviews.first?.sizeThatFits(ProposedViewSize(width: proposal.width, height: nil)) ?? .zero
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        // What is proposed here is the popover's height at this moment.
        let popoverHeight = proposal.height ?? bounds.height
        subviews.first?.place(
            at: CGPoint(x: bounds.minX, y: bounds.minY + (bounds.height - popoverHeight) / 2),
            // The ground covers all of a popover that has yet to shrink.
            proposal: ProposedViewSize(width: bounds.width, height: max(bounds.height, popoverHeight))
        )
    }
}

/// A view of its own because it reads the stems status, which changes with
/// every percent of a download.
struct StemsOrSaveLocationSection: View {

    let stems: StemsStatusModel

    var body: some View {
        if stems.settings == .hidden {
            SaveLocationSection()
        } else {
            StemsSettingsSection(stems: stems, place: .settings)
        }
    }
}

private struct FormatSection: View {

    @EnvironmentObject var viewModel: RecorderViewModel

    var body: some View {
        VStack(alignment: .leading, spacing: GlassSpacing.s) {
            GlassEyebrow("format")

            HStack(spacing: GlassSpacing.sm) {
                ForEach(AudioFormat.available, id: \.self) { format in
                    GlassChip(
                        format.shortName,
                        isSelected: format == viewModel.selectedFormat,
                        help: "New recordings are saved as \(format.displayName). This can't change while recording."
                    ) {
                        viewModel.setFormat(format)
                    }
                }
            }
        }
        // VoiceOver reads what the control changes and what it is currently set
        // to as separate things, so the value is not baked into the label.
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Recording format")
        .accessibilityValue(viewModel.selectedFormat.displayName)
    }
}

private struct SaveLocationSection: View {

    @EnvironmentObject var viewModel: RecorderViewModel

    var body: some View {
        VStack(alignment: .leading, spacing: GlassSpacing.s) {
            GlassEyebrow("saving to")

            HStack(spacing: GlassSpacing.m) {
                // Truncated in the middle: the leading path component and the
                // folder's own name are the two parts that identify it, and a
                // tail truncation would drop the half that matters.
                Text(viewModel.saveLocationName)
                    .glassText(.caption, color: .textSecondary)
                    .lineLimit(1)
                    .truncationMode(.middle)

                GlassNavLink("Choose folder…") {
                    viewModel.chooseSaveLocation()
                }

                if viewModel.hasCustomSaveLocation {
                    GlassNavLink("Reset to Desktop") {
                        viewModel.resetSaveLocation()
                    }
                }
            }
        }
        .help(viewModel.saveLocationHelp)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Save location")
        .accessibilityValue(viewModel.saveLocationName)
    }
}
