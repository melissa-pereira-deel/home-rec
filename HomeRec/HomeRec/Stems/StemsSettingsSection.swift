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
            // The last recording is done: the Off question goes by itself, and
            // the keyboard may be on one of its buttons.
            .onChange(of: stems.unfinishedCount) { _, count in
                guard count == 0, stems.settings.isOn == true, nextFocus == nil,
                      focus == .keepOn || focus == .turnOff else { return }
                nextFocus = .on
            }
        }
    }

    private func chips(_ status: StemsSettingsStatus) -> some View {
        HStack(spacing: GlassSpacing.sm) {
            GlassChip(StemsCopy.off, isSelected: status.isOn == false) { stems.chooseOff(in: place) }
                .focused($focus, equals: .off)
            GlassChip(StemsCopy.on, isSelected: status.isOn == true, help: StemsCopy.onTooltip) {
                stems.chooseOn(in: place)
            }
            .focused($focus, equals: .on)
        }
        // While neither is known to be true, a click could not be honoured.
        .disabled(status == .notKnownYet)
    }

    @ViewBuilder
    private func detail(_ status: StemsSettingsStatus) -> some View {
        if isAskingOff {
            offQuestion(stems.unfinishedCount)
        } else if case .consent(let consent) = status {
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

    private var isAskingOff: Bool { stems.step?.place == place && stems.step?.kind == .offQuestion }

    /// In place of the status: what Off would cost, before it does. On stays
    /// lit until the answer.
    private func offQuestion(_ count: Int) -> some View {
        VStack(alignment: .leading, spacing: GlassSpacing.sm) {
            paragraph(StemsCopy.notSplitYet(count))
            paragraph(StemsCopy.lostByTurningOff(count))
            HStack(spacing: GlassSpacing.sm) {
                GlassPillButton(StemsCopy.keepOn, emphasis: .primaryNeutral, size: .mini) {
                    press(.keepOn) { stems.dismissStep(in: place) }
                }
                .focused($focus, equals: .keepOn)
                GlassPillButton(StemsCopy.turnOff, emphasis: .tertiary, size: .mini) {
                    press(.turnOff) { stems.confirmOff() }
                }
                .focused($focus, equals: .turnOff)
                .accessibilityHint(StemsCopy.spokenTurnOffHint(count))
            }
        }
        .padding(.top, GlassSpacing.s)
        .frame(width: Self.consentWidth, alignment: .leading)
        // The answer that loses nothing is the one under the keyboard, however
        // the question came up. The ✕ is gone with it, and had Off in mind.
        .onAppear {
            if nextFocus != nil { nextFocus = .keepOn }
            focus = .keepOn
        }
    }

    private func paragraph(_ text: String) -> some View {
        Text(text)
            .glassText(.captionSmall, color: .textSecondary)
    }

    private func statusRow(_ text: String, _ status: StemsSettingsStatus) -> some View {
        // The wait's words and the ✕ have the whole width between them, and the
        // ✕ has air of its own.
        HStack(spacing: status == .on(.waitingForRecording) ? 0 : GlassSpacing.xxs) {
            // A problem is a step brighter than progress.
            GlassMetaLabel(text, color: status.offersTryAgain ? .textSecondary : .textTertiary)
                // In steps of ten percent, like the section's own value.
                .accessibilityLabel(status.spokenValue ?? text)
            if status.offersCancel {
                GlassIconButton(systemImage: "xmark", accessibilityLabel: StemsCopy.spokenCancelDownload, symbolSize: 9) {
                    press(.cancelDownload) { stems.cancelDownload(in: place) }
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
