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

    /// The popover's 250 pt minimum less its insets: opening consent wraps its
    /// text, and never makes the popover wider.
    private static let consentWidth: CGFloat = 214

    var body: some View {
        let status = stems.settings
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
        }
    }

    private func chips(_ status: StemsSettingsStatus) -> some View {
        HStack(spacing: GlassSpacing.sm) {
            GlassChip(StemsCopy.off, isSelected: status.isOn == false) { stems.chooseOff() }
            GlassChip(StemsCopy.on, isSelected: status.isOn == true, help: StemsCopy.onTooltip) { stems.chooseOn() }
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
                stems.confirmDownload()
            }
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
                    stems.cancelDownload()
                }
            }
            if status.offersTryAgain {
                GlassNavLink(StemsCopy.tryAgain, accessibilityHint: StemsCopy.spokenTryDownloadAgainHint) {
                    stems.tryDownloadAgain()
                }
            }
        }
        // The same with and without a button, so that setting up doesn't make
        // the popover jump after the download.
        .frame(height: 28)
    }
}
