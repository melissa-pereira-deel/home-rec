//
//  StemsFocus.swift
//  HomeRec
//
//  Where the keyboard goes when a stems control is pressed and is gone for it.
//
//  Left to itself, SwiftUI hands the keyboard to the next control in the
//  window, and after the last one to the first. Measured on macOS 26 with
//  Keyboard navigation on: from the ✕ of the line it went to the gear (in the
//  menu bar popover, to •••), from the last control of Settings to WAV, and
//  from Download nowhere until the next Tab.
//
//  The line gives it to Show in Finder after its ✕. Its Try again needs nothing:
//  the next control is the ✕ of the same row, which is where it should go.
//

import AppKit

nonisolated enum StemsFocus {
    /// The panel's.
    enum Control: Hashable, CaseIterable, Sendable {
        case toggle, setUp, licenseLink, terms, download, notNow, tryAgain, keepOn, turnOff
    }

    /// What the panel has on show, as far as the keyboard is concerned.
    enum Panel: Hashable, CaseIterable, Sendable {
        case termsStep, offQuestion
        /// The switch alone, or with Try again under it.
        case toggle, toggleAndTryAgain
        case setUp
        /// Only words, until it is known what is on this Mac.
        case nothing
    }

    /// Whether a press may move the keyboard at all.
    ///
    /// - Parameters:
    ///   - hadKeyboard: whether the pressed control had the keyboard. Without
    ///     it, moving it would take it from somewhere else.
    ///   - event: what the app is handling. A click moves nothing, even on the
    ///     control that had the keyboard.
    static func movesKeyboard(hadKeyboard: Bool, during event: NSEvent.EventType?) -> Bool {
        hadKeyboard && event != .leftMouseDown && event != .leftMouseUp
    }

    /// The control that `panel` is about.
    ///
    /// A question has the keyboard on what agrees to nothing and loses nothing:
    /// a second press of Space must be harmless.
    static func first(in panel: Panel) -> Control? {
        switch panel {
        case .termsStep: .licenseLink
        case .offQuestion: .keepOn
        case .toggle, .toggleAndTryAgain: .toggle
        case .setUp: .setUp
        case .nothing: nil
        }
    }

    /// The control of the panel to give the keyboard to once `pressed` has lost
    /// it, or nil if there is none, or `pressed` is still there.
    static func destination(afterPressing pressed: Control, showing panel: Panel) -> Control? {
        let isBackAtTheFailure = panel == .toggleAndTryAgain && (pressed == .notNow || pressed == .tryAgain)
        let control = isBackAtTheFailure ? .tryAgain : first(in: panel)
        return control == pressed ? nil : control
    }
}
