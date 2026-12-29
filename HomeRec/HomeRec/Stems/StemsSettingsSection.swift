//
//  StemsSettingsSection.swift
//  HomeRec
//
//  Stems in the Settings popover: Off and On, what the first On asks before it
//  downloads anything, and how the download is going.
//
//  Consent opens in place, under the chips, because it is the rest of the same
//  choice; a sheet would close the popover it came from. On is not lit until
//  Download is pressed, so a lit On always means the user agreed.
//
//  The section reads the model itself instead of being handed a status. The
//  status changes with every percent of a download, and this way only this
//  view follows it, not the popover around it.
//

import SwiftUI

struct StemsSettingsSection: View {

    let stems: StemsStatusModel
    /// Where this section is: it asks only what is asked there.
    let place: StemsPlace
    @FocusState private var focus: StemsFocus.Control?
    /// Where the keyboard goes once the pressed control is gone.
    @State private var nextFocus: StemsFocus.Control?

    /// The popover's 250 pt minimum less its insets: opening consent wraps its
    /// text, and never makes the popover wider.
    private static let consentWidth: CGFloat = 214

    var body: some View {
        let status = stems.settings(in: place)
        if status != .hidden {
            VStack(alignment: .leading, spacing: GlassSpacing.s) {
                GlassEyebrow(StemsCopy.settingsLabel)
                // No gap before a status row: its 28 pt target brings one.
                VStack(alignment: .leading, spacing: 0) {
                    chips(status)
                    detail(status)
                }
            }
            .accessibilityElement(children: .contain)
            .accessibilityLabel(StemsCopy.spokenLabel)
            .accessibilityValue(status.spokenValue ?? "")
            .onChange(of: focus) { moveFocusOn() }
        }
    }

    private func chips(_ status: StemsSettingsStatus) -> some View {
        HStack(spacing: GlassSpacing.sm) {
            GlassChip(StemsCopy.off, isSelected: status.isOn == false) { stems.chooseOff() }
                .focused($focus, equals: .off)
            GlassChip(StemsCopy.on, isSelected: status.isOn == true, help: StemsCopy.onTooltip) {
                stems.chooseOn(in: place)
            }
        }
        // While neither is known to be true, a click could not be honoured.
        .disabled(status == .notKnownYet)
    }

    @ViewBuilder
    private func detail(_ status: StemsSettingsStatus) -> some View {
        if case .consent(let consent) = status {
            consentText(consent)
        } else if let text = status.text {
            statusRow(text, status)
        }
    }

    private func consentText(_ consent: StemsConsent) -> some View {
        VStack(alignment: .leading, spacing: GlassSpacing.sm) {
            paragraph(consent.explanation)
            VStack(alignment: .leading, spacing: 0) {
                paragraph(consent.terms)
                GlassNavLink(StemsCopy.readTheTerms, accessibilityHint: StemsCopy.spokenReadTheTermsHint) {
                    stems.openTerms()
                }
                // The link's own inset, so that its words line up with the text.
                .padding(.leading, -GlassSpacing.s)
            }
            GlassPillButton(consent.downloadTitle, emphasis: .primaryNeutral, size: .mini) {
                press(.download) { stems.confirmDownload() }
            }
            .focused($focus, equals: .download)
            .accessibilityLabel(consent.spokenDownloadTitle)
        }
        .padding(.top, GlassSpacing.s)
        .frame(width: Self.consentWidth, alignment: .leading)
    }

    private func paragraph(_ text: String) -> some View {
        Text(text)
            .glassText(.captionSmall, color: .textSecondary)
    }

    private func statusRow(_ text: String, _ status: StemsSettingsStatus) -> some View {
        HStack(spacing: GlassSpacing.xxs) {
            // A problem is a step brighter than progress.
            GlassMetaLabel(text, color: status.offersTryAgain ? .textSecondary : .textTertiary)
                // In steps of ten percent, like the section's own value.
                .accessibilityLabel(status.spokenValue ?? text)
            if status.offersCancel {
                GlassIconButton(systemImage: "xmark", accessibilityLabel: StemsCopy.spokenCancelDownload, symbolSize: 9) {
                    press(.cancelDownload) { stems.cancelDownload() }
                }
                .focused($focus, equals: .cancelDownload)
            }
            if status.offersTryAgain {
                GlassNavLink(StemsCopy.tryAgain, accessibilityHint: StemsCopy.spokenTryDownloadAgainHint) {
                    press(.tryDownloadAgain) { stems.tryDownloadAgain(in: place) }
                }
                .focused($focus, equals: .tryDownloadAgain)
            }
        }
        // The same with and without a button, so that setting up doesn't make
        // the popover jump after the download.
        .frame(height: 28)
    }

    /// Runs the action of a control that is gone after it.
    private func press(_ control: StemsFocus.Control, _ action: () -> Void) {
        nextFocus = StemsFocus.destination(afterPressing: control, hadKeyboard: focus == control,
                                           during: NSApp.currentEvent?.type)
        action()
    }

    /// Called when the pressed control has lost the keyboard, which is when it
    /// is gone. Setting the focus any earlier has no effect: SwiftUI gives the
    /// keyboard to the first control of the popover afterwards.
    ///
    /// Any other change of focus uses `nextFocus` up as well, and moves nothing:
    /// the pressed control was still there, and the user went on from it.
    private func moveFocusOn() {
        defer { nextFocus = nil }
        guard let nextFocus, focus == nil else { return }
        focus = nextFocus
    }
}
