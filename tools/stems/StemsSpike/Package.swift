// swift-tools-version: 6.2
//
// BL-189a2: a measurement spike for the converted HTDemucs model. It is its own
// package, outside HomeRec.xcodeproj, so it never changes the app's targets,
// configurations or CI. The Swift settings mirror the app's (Swift 5 language
// mode, complete strict concurrency, approachable concurrency, MainActor by
// default) so the concurrency behaviour measured here is the app's.

import PackageDescription

let package = Package(
    name: "StemsSpike",
    platforms: [.macOS(.v15)],
    products: [
        .executable(name: "stems-spike", targets: ["StemsSpike"]),
    ],
    targets: [
        .executableTarget(
            name: "StemsSpike",
            swiftSettings: [
                .defaultIsolation(MainActor.self),
                .enableUpcomingFeature("StrictConcurrency"),
                .enableUpcomingFeature("NonisolatedNonsendingByDefault"),
                .enableUpcomingFeature("InferIsolatedConformances"),
                .enableUpcomingFeature("MemberImportVisibility"),
            ],
            linkerSettings: [
                .linkedFramework("Accelerate"),
                .linkedFramework("CoreML"),
                .linkedFramework("IOKit"),
            ]
        ),
    ],
    swiftLanguageModes: [.v5]
)
