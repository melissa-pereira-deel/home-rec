//
//  StemsFeature.swift
//  HomeRec
//
//  The one switch that decides whether stem separation exists for users.
//
//  Every piece of the feature merges to `main` dark, so a point release cut
//  at any time ships none of it. `isShipping` is the only thing that changes
//  that. The repo's docs guard greps this file for the literal
//  `static let isShipping = …` line to keep the README's privacy claims in
//  step with the flag, so the declaration must stay a single `static let` on
//  one line, and must be renamed only together with that guard.
//
//  Availability on a given Mac (`isAvailable(capability:model:)`: the flag,
//  plus a supported capability tier and a usable model) will be added here
//  once the capability and model-install types exist. It belongs beside
//  `isShipping` so there is still exactly one place to read the decision.
//

import Foundation

/// Compile-time gate for the stems feature.
nonisolated enum StemsFeature {
    static let isShipping = false

    #if DEBUG
    /// Launch argument / defaults key for the Debug-only developer switch.
    ///
    /// Passing `-HomeRecStemsDevEnabled YES` as a launch argument lands in
    /// the defaults argument domain, so one `UserDefaults` read covers both
    /// the scheme argument and a persistent `defaults write` on the Debug
    /// bundle.
    ///
    /// Compiled only into Debug, so a Release binary does not contain the
    /// key's string at all: the switch is absent by construction, and a CI
    /// check can prove it by searching the Release binary for the key.
    ///
    /// The key must stay longer than 15 UTF-8 bytes. Swift stores a string of
    /// 15 bytes or fewer inside the value itself, so under `-O` its bytes are
    /// built from immediates in code and never appear contiguously in the
    /// binary; the search would then pass even if Release read the key.
    static let devEnabledDefaultsKey = "HomeRecStemsDevEnabled"

    /// Launch arguments naming a converted model on this Mac, and its SHA-256,
    /// to install and use for the session (see `StemsDevSession`). Debug-only
    /// and long enough to search for, for the same reasons.
    static let devArchivePathDefaultsKey = "HomeRecStemsDevArchivePath"
    static let devArchiveSHA256DefaultsKey = "HomeRecStemsDevArchiveSHA256"

    /// `slow`, `fail` or `missing`: offer the example model, whose pretend
    /// download ends that way (`StemsExampleModel`). The archive arguments then
    /// name the file a slow one delivers.
    static let devExampleModeDefaultsKey = "HomeRecStemsDevExampleMode"
    #endif

    /// The user's choice, off until they turn Stems on. Read only when the
    /// feature is on in this process. `StemsComponents` writes it, for the
    /// Settings section and when the model is gone; anything else that does
    /// must call its `stemsPreferenceDidChange()` after.
    static let enabledPreferenceKey = "stemsEnabled"

    /// Whether the feature is on in this process.
    ///
    /// In Release this is exactly `isShipping`: no defaults or environment are
    /// read, so a shipped build cannot be switched on from the command line.
    /// Debug builds additionally honour `devEnabledDefaultsKey`, so the feature
    /// can be exercised before it ships.
    static var isEnabledForThisProcess: Bool {
        #if DEBUG
        return isEnabled(
            isShipping: isShipping,
            isDebugBuild: true,
            devFlag: UserDefaults.standard.bool(forKey: devEnabledDefaultsKey)
        )
        #else
        return isShipping
        #endif
    }

    /// The enable decision as a pure function, so both branches are testable
    /// from one Debug test run without touching real defaults. It names no
    /// key and reads nothing, so it is safe to compile into Release.
    static func isEnabled(isShipping: Bool, isDebugBuild: Bool, devFlag: Bool) -> Bool {
        isShipping || (isDebugBuild && devFlag)
    }
}
