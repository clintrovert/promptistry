// swift-tools-version:5.9
import PackageDescription

// NOTE: target/product names must differ case-insensitively — APFS is
// case-insensitive, so "Promptistry" and "promptistry" would collide on disk.
// The CLI product is "promptistry-cli"; Scripts/bundle.sh installs it as `promptistry`
// and names the app binary "Promptistry" inside the bundle.
let package = Package(
    name: "Promptistry",
    platforms: [.macOS(.v13)],
    products: [
        .executable(name: "PromptistryApp", targets: ["PromptistryApp"]),
        .executable(name: "promptistry-cli", targets: ["PromptistryCLI"]),
        .executable(name: "ptests", targets: ["PromptistryTests"]),
    ],
    targets: [
        // Core engine: manifests, ingest, redaction, encrypted store, watcher.
        .target(
            name: "PromptistryKit",
            path: "Sources/PromptistryKit"
        ),
        // Menu bar app.
        .executableTarget(
            name: "PromptistryApp",
            dependencies: ["PromptistryKit"],
            path: "Sources/PromptistryApp"
        ),
        // CLI: probe, backfill, scan, search, export, doctor.
        .executableTarget(
            name: "PromptistryCLI",
            dependencies: ["PromptistryKit"],
            path: "Sources/PromptistryCLI"
        ),
        // Plain executable test runner — XCTest/Testing don't ship with
        // Command Line Tools, so tests are a binary: `swift run ptests`.
        .executableTarget(
            name: "PromptistryTests",
            dependencies: ["PromptistryKit"],
            path: "Sources/PromptistryTests"
        ),
    ]
)
