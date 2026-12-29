//
//  StemsSettingsSection.swift
//  HomeRec
//
//  The Stems panel, the same in the Settings popover and in the small window:
//  a switch, what Stems adds to a recording, what has to be agreed to before
//  the first download, and how that download is going.
//
//  The label, the place of the switch and the line under it never move, and
//  everything else grows downwards. Before Download is pressed there is no
//  switch, so nothing can look on that the user hasn't agreed to.
//
//  The panel reads the model itself instead of being handed a status. The
//  status changes with every percent of a download, and this way only this
//  view follows it, not the popover around it.
//

import SwiftUI

struct StemsSettingsSection: View {

    let stems: StemsStatusModel
    /// Where this panel is: it asks only what is asked there.
    let place: StemsPlace
    /// What Not now does. Nil ends the step here, and leaves the state under it
    /// on show; the window closes instead, which ends the step as well.
    var notNow: (@MainActor () -> Void)?

    @FocusState private var focus: StemsFocus.Control?
    /// The control that was pressed with the keyboard, or went with the question
    /// it answers, until the keyboard has moved on from it.
    @State private var left: StemsFocus.Control?

    /// 280 with the insets that Settings and the window have.
    static let width: CGFloat = 244

    private var status: StemsSettingsStatus { stems.settings }
    private var entry: ModelEntry? { stems.entryAskedAbout(in: place) }

    /// Only where a click on it does what it looks like. Without a model, On
    /// first needs an answer.
    private var showsSwitch: Bool {
        entry == nil && (status.isOn == true || (status == .off && stems.isModelHere))
    }

    private var shown: StemsFocus.Panel {
        if stems.isAskingOff(in: place) { return .offQuestion }
        if entry != nil { return .termsStep }
        if showsSwitch { return status.offersTryAgain ? .toggleAndTryAgain : .toggle }
        return status == .off ? .setUp : .nothing
    }

    var body: some View {
        if status != .hidden {
            VStack(alignment: .leading, spacing: 0) {
                labelRow
                detail
            }
            .frame(width: Self.width, alignment: .leading)
            .accessibilityElement(children: .contain)
            .accessibilityLabel(StemsCopy.spokenLabel)
            .onChange(of: focus) { moveFocusOn() }
            // The last recording is done: the Off question goes by itself, and
            // the keyboard may be on one of its buttons.
            .onChange(of: stems.unfinishedCount) { _, count in
                guard count == 0, status.isOn == true, left == nil,
                      focus == .keepOn || focus == .turnOff else { return }
                left = focus
            }
            // Settings leaves the keyboard to macOS, unless it opens with a
            // question; the questions take it themselves.
            .onAppear { if place == .window { focus = StemsFocus.first(in: shown) } }
        }
    }

    // MARK: The label and the switch

    private var labelRow: some View {
        HStack(spacing: 0) {
            Text(StemsCopy.panelLabel)
                .glassText(.caption, color: .textPrimary)
                .fixedSize(horizontal: false, vertical: true)
                // The switch says it.
                .accessibilityHidden(showsSwitch)
            Spacer(minLength: GlassSpacing.s)
            if showsSwitch { toggle }
        }
        .frame(minHeight: 28)
    }

    private var toggle: some View {
        StemsSwitch(label: StemsCopy.panelLabel, isOn: status.isOn == true) { isOn in
            press(.toggle) { isOn ? stems.chooseOn(in: place) : stems.chooseOff(in: place) }
        }
        .focused($focus, equals: .toggle)
        .help(status.switchTooltip)
        .accessibilityHint(status.switchTooltip)
    }

    // MARK: Under them

    @ViewBuilder
    private var detail: some View {
        if stems.isAskingOff(in: place) {
            offQuestion(stems.unfinishedCount)
        } else if let entry {
            termsStep(StemsConsent(entry))
        } else if let text = status.text {
            line(text, color: status.isFailure ? .textPrimary : .textSecondary)
                // On the text and not on the panel: a tooltip is also what
                // VoiceOver reads as a hint.
                .help(status.tooltip ?? "")
                // In steps of ten percent, and an error in full.
                .accessibilityLabel(status.spokenValue ?? text)
            if let advice = status.advice { line(advice).padding(.top, GlassSpacing.xxs) }
            if status.offersTryAgain { tryAgain }
        } else if status == .on(.ready), let model = stems.installedModel {
            creditRow(model)
        } else {
            line(StemsCopy.addsFiles)
            if shown == .setUp { setUp }
        }
    }

    private func line(_ text: String, color: GlassColorRole = .textSecondary) -> some View {
        Text(text)
            .glassText(.captionSmall, color: color)
            .monospacedDigit()
            .fixedSize(horizontal: false, vertical: true)
    }

    private var setUp: some View {
        StemsQuietButton(StemsCopy.setUp) {
            press(.setUp) { stems.chooseOn(in: place) }
        }
        .focused($focus, equals: .setUp)
        .padding(.top, GlassSpacing.m)
    }

    /// Under the line, where Set up… is. Beside it, its 28 points would push the
    /// line down or reach up into the switch's.
    private var tryAgain: some View {
        StemsQuietButton(StemsCopy.tryAgain) {
            press(.tryAgain) { stems.tryDownloadAgain(in: place) }
        }
        .focused($focus, equals: .tryAgain)
        .accessibilityHint(StemsCopy.spokenTryDownloadAgainHint)
        .padding(.top, GlassSpacing.m)
    }

    private func creditRow(_ model: StemsInstalledModel) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: GlassSpacing.s) {
            line(model.credit)
            Spacer(minLength: 0)
            // Its 28 points go down from the line, not up into the switch's, and
            // make the panel no higher than it is with a line alone.
            StemsTextLink(StemsCopy.terms, alignment: .top) { stems.openInstalledTerms() }
                .focused($focus, equals: .terms)
                .padding(.bottom, -GlassSpacing.l)
        }
    }

    // MARK: The terms

    private func termsStep(_ consent: StemsConsent) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: GlassSpacing.xxs) {
                line(StemsCopy.addsFiles)
                line(StemsCopy.noMicrophoneRecordings)
            }
            VStack(alignment: .leading, spacing: GlassSpacing.xxs) {
                line(consent.credit, color: .textPrimary)
                line(consent.facts)
            }
            .padding(.top, GlassSpacing.s)
            StemsTextLink(consent.license) { stems.openTerms() }
                .focused($focus, equals: .licenseLink)
                // Not Download, which a second press of Space would agree to.
                .onAppear { focus = .licenseLink }
            // Beside each other up to a size like "48 MB" or "1.2 GB". A longer
            // one would push Not now out of the panel, so that goes under it.
            ViewThatFits(in: .horizontal) {
                HStack(spacing: GlassSpacing.xxs) { answers(to: consent) }
                VStack(alignment: .leading, spacing: GlassSpacing.xxs) { answers(to: consent) }
            }
            .padding(.top, GlassSpacing.sm)
        }
    }

    @ViewBuilder
    private func answers(to consent: StemsConsent) -> some View {
        GlassPillButton(consent.downloadTitle, emphasis: .primaryNeutral, size: .mini) {
            press(.download) { stems.confirmDownload() }
        }
        .focused($focus, equals: .download)
        .accessibilityLabel(consent.spokenDownloadTitle)
        GlassPillButton(StemsCopy.notNow, emphasis: .tertiary, size: .mini) {
            press(.notNow) {
                if let notNow { notNow() } else { stems.dismissStep(in: place) }
            }
        }
        .focused($focus, equals: .notNow)
    }

    // MARK: The Off question

    /// In place of the status: what Off would cost, before it does. The switch
    /// stays on until the answer.
    private func offQuestion(_ count: Int) -> some View {
        VStack(alignment: .leading, spacing: GlassSpacing.m) {
            VStack(alignment: .leading, spacing: GlassSpacing.xxs) {
                line(StemsCopy.notSplitYet(count))
                line(StemsCopy.lostByTurningOff(count))
            }
            HStack(spacing: GlassSpacing.xxs) {
                GlassPillButton(StemsCopy.keepOn, emphasis: .primaryNeutral, size: .mini) {
                    press(.keepOn) { stems.dismissStep(in: place) }
                }
                .focused($focus, equals: .keepOn)
                // It loses work, so it is as quiet as Not now.
                GlassPillButton(StemsCopy.turnOff, emphasis: .tertiary, size: .mini) {
                    press(.turnOff) { stems.confirmOff() }
                }
                .focused($focus, equals: .turnOff)
                .accessibilityHint(StemsCopy.spokenTurnOffHint(count))
            }
        }
        // The answer that loses nothing is the one under the keyboard, however
        // the question came up.
        .onAppear { focus = .keepOn }
    }

    // MARK: The keyboard

    private func press(_ control: StemsFocus.Control, _ action: () -> Void) {
        let movesKeyboard = StemsFocus.movesKeyboard(hadKeyboard: focus == control, during: NSApp.currentEvent?.type)
        action()
        // One that is still there keeps the keyboard, and has nothing to hand
        // on. Try again is still there while the disk is read, and may go then.
        let isGoing = control == .tryAgain || StemsFocus.destination(afterPressing: control, showing: shown) != nil
        left = movesKeyboard && isGoing ? control : nil
    }

    /// Called when the pressed control has lost the keyboard, which is when it
    /// is gone. Setting the focus any earlier has no effect: SwiftUI gives the
    /// keyboard to the first control around it afterwards, and in the window
    /// that is the switch.
    ///
    /// Any other change of focus uses `left` up as well, and moves nothing: the
    /// pressed control was still there, and the user went on from it.
    private func moveFocusOn() {
        guard let left else { return }
        self.left = nil
        guard focus == nil || focus == .toggle,
              let next = StemsFocus.destination(afterPressing: left, showing: shown) else { return }
        focus = next
        // While AppKit takes the switch away, that has no effect yet.
        Task { if focus == nil { focus = next } }
    }
}

// MARK: - Its controls

/// macOS's own switch. It follows `isOn` and never its own click: when Off
/// first asks a question, it goes back to On by itself.
private struct StemsSwitch: View {
    let label: String
    let isOn: Bool
    let set: (Bool) -> Void

    var body: some View {
        Toggle(label, isOn: Binding(get: { isOn }, set: { set($0) }))
            .labelsHidden()
            .toggleStyle(.switch)
            .controlSize(.mini)
            // Not the accent, which is red: that means recording here.
            .tint(GlassColors.homeRec.textTertiary)
            .frame(minHeight: 28)
            // By itself it takes clicks only on the 16 points it draws.
            .background {
                Button { set(!isOn) } label: { Color.clear.contentShape(Rectangle()) }
                    .buttonStyle(.plain)
                    .focusable(false)
                    .accessibilityHidden(true)
            }
    }
}

/// A step on offer that nobody is being advised to take: Set up… and Try again.
/// The light fills stay with Download and Keep on, which answer a question.
///
/// The kit's tertiary pill, with the plate it has under the pointer also at
/// rest: alone under a line of text, a bare word would look like more text.
private struct StemsQuietButton: View {
    let title: String
    let action: () -> Void

    @Environment(\.glassTheme) private var theme

    init(_ title: String, action: @escaping () -> Void) {
        self.title = title
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            // In the label, so that it moves with the pill under the pointer.
            Text(title)
                .lineLimit(1)
                .fixedSize()
                .padding(.horizontal, GlassSpacing.md)
                .frame(height: theme.metrics.controlHeightMini)
                .background(theme.colors.surfaceInset, in: Capsule())
                .padding(.horizontal, -GlassSpacing.md)
        }
        .buttonStyle(.glassPill(.tertiary, size: .mini))
    }
}

/// Underlined, because nothing else tells it from the text around it.
private struct StemsTextLink: View {
    let title: String
    let alignment: Alignment
    let action: () -> Void

    @Environment(\.glassTheme) private var theme
    @State private var isHovering = false

    init(_ title: String, alignment: Alignment = .center, action: @escaping () -> Void) {
        self.title = title
        self.alignment = alignment
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            Text(title)
                .underline()
                .glassText(.captionSmall)
                .foregroundStyle(isHovering ? theme.colors.textPrimary : theme.colors.textSecondary)
                .frame(minHeight: 28, alignment: alignment)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .glassHover($isHovering)
        .accessibilityHint(StemsCopy.spokenLinkHint)
    }
}
