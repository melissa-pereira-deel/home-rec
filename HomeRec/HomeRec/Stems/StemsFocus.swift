//
//  StemsFocus.swift
//  HomeRec
//
//  Where the keyboard goes when a stems control is pressed and is gone for it.
//
//  Left to itself, SwiftUI hands the keyboard to the next control in the
//  window, and after the last one to the first. Measured on macOS 26 with
//  Keyboard navigation on: from the ✕ of the line it went to the gear (in the
//  menu bar popover, to •••), from the ✕ and Try again of Settings to WAV, and
//  from Download nowhere until the next Tab.
//
//  Try again on the line is not here: the next control is the ✕ of the same
//  row, which is where it should go.
//

import AppKit

nonisolated enum StemsFocus {
    enum Control: Hashable, CaseIterable, Sendable {
        // The line, and the button above it.
        case showInFinder, cancelStems
        // Settings.
        case off, on, download, tryDownloadAgain, cancelDownload, keepOn, turnOff
    }

    /// The control to give the keyboard to, or nil to leave it where it is.
    ///
    /// - Parameters:
    ///   - hadKeyboard: whether the pressed control had the keyboard. Without
    ///     it, moving it would take it from somewhere else.
    ///   - event: what the app is handling. A click moves nothing, even on the
    ///     control that had the keyboard.
    static func destination(afterPressing pressed: Control, hadKeyboard: Bool,
                            during event: NSEvent.EventType?) -> Control? {
        guard hadKeyboard, event != .leftMouseDown, event != .leftMouseUp else { return nil }
        return switch pressed {
        case .cancelStems: .showInFinder
        case .download, .tryDownloadAgain: .cancelDownload
        case .cancelDownload: .off
        case .keepOn: .on
        case .turnOff: .off
        // These stay where they are.
        case .showInFinder, .off, .on: nil
        }
    }
}
