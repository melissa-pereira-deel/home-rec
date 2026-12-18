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
    /// Passing `-StemsDevEnabled YES` as a launch argument lands in the
    /// defaults argument domain, so one `UserDefaults` read covers both the
    /// scheme argument and a persistent `defaults write` on the Debug bundle.
    ///
    /// Compiled only into Debug, so a Release binary does not contain the
    /// key's string at all: the switch is absent by construction, and a CI
    /// check can prove it by searching the Release binary for the key.
    static let devEnabledDefaultsKey = "StemsDevEnabled"
    #endif

    /// Whether the feature is on in this process.
    ///
    /// In Release this is exactly `isShipping`: no defaults or environment are
    /// read, so a shipped build cannot be switched on from the command line.
    /// Debug builds additionally honour `devEnabledDefaultsKey`, so the feature
    /// can be exercised before any UI exists.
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
