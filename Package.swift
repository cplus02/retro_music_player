// swift-tools-version: 6.0
// S03: MidiEngineKit package skeleton (Swift 6 strict concurrency).
// Native deps come from S01 xcframeworks (Vendor/Frameworks, gitignored).

import PackageDescription

/// Release-only codegen: drop runtime exclusivity checks on the render hot
/// paths (Swift arrays / class properties). Not `-Ounchecked`; bounds and
/// overflow checks stay in place. `unsafeFlags` means another package cannot
/// depend on this package's products (fine for this app; report if it changes).
let releaseExclusivity: [SwiftSetting] = [
    .unsafeFlags(["-enforce-exclusivity=unchecked"], .when(configuration: .release))
]

let package = Package(
    name: "MidiEngineKit",
    defaultLocalization: "zh-Hant",
    platforms: [.macOS("27.0")],
    products: [
        .library(name: "MidiEngineKit", targets: ["MidiEngineKit"]),
        .executable(name: "midi-cli", targets: ["midi-cli"]),
        .executable(name: "rmp", targets: ["rmp"]),
        .executable(name: "MidiPlayerApp", targets: ["MidiPlayerApp"]),
    ],
    dependencies: [.package(path: "Packages/SharedMixer")],
    targets: [
        .target(name: "RMPWire"),
        .systemLibrary(name: "CRMPConsole"),
        .executableTarget(name: "rmp", dependencies: ["RMPWire", "CRMPConsole"]),
        .target(
            name: "CMU", exclude: ["LICENSE", "NOTICE.txt"],
            cxxSettings: [
                .headerSearchPath("src"), .headerSearchPath("src/compat"),
                .unsafeFlags(["-std=c++20", "-O3"]),
            ]),
        // S01 vendored libraries (FluidSynth dynamic, Emu88 and YMFM static).
        .binaryTarget(
            name: "FluidSynth",
            path: "Vendor/Frameworks/FluidSynth.xcframework"
        ),
        .binaryTarget(
            name: "Emu88",
            path: "Vendor/Frameworks/Emu88.xcframework"
        ),
        .binaryTarget(
            name: "YMFM",
            path: "Vendor/Frameworks/YMFM.xcframework"
        ),
        // C interop wrappers (modulemap + shim over xcframework headers).
        .target(
            name: "CFluidSynth",
            dependencies: ["FluidSynth"],
            publicHeadersPath: "."
        ),
        .target(
            name: "CEmu88",
            dependencies: ["Emu88"],
            publicHeadersPath: ".",
            linkerSettings: [.linkedLibrary("c++"), .linkedFramework("CoreAudio")]
        ),
        .target(
            name: "CYMFM",
            dependencies: ["YMFM"],
            publicHeadersPath: "."
        ),
        // Swift modules (single-direction DAG, no cycles).
        .target(name: "MidiEngineCore", swiftSettings: releaseExclusivity),
        // E21: malloc interpose hook for the RT zero-alloc test (test-only dep).
        .target(name: "CRTAllocHook"),
        .target(
            name: "MidiCompat", dependencies: ["MidiEngineCore"], swiftSettings: releaseExclusivity),
        .target(
            name: "MidiSequencer",
            dependencies: ["MidiEngineCore", "MidiCompat"],
            swiftSettings: releaseExclusivity
        ),
        .target(
            name: "MidiBackends",
            dependencies: [
                "MidiEngineCore", "MidiCompat", "MidiAudio", "MidiSequencer",
                "CFluidSynth", "CEmu88", "CYMFM",
            ],
            resources: [
                .copy("YMFM262/dmxopl.wopl"),
                .copy("FluidSynth/GeneralUser.json")
            ],
            swiftSettings: releaseExclusivity
        ),
        .target(
            name: "MidiAudio",
            dependencies: [
                .product(name: "SharedMixer", package: "SharedMixer"),
                "MidiEngineCore", "MidiCompat", "MidiSequencer",
            ],
            swiftSettings: releaseExclusivity
        ),
        .target(
            name: "MidiEngineKit",
            dependencies: [
                "CMU", "MidiEngineCore", "MidiCompat", "MidiSequencer", "MidiBackends",
                "MidiAudio",
            ],
            swiftSettings: releaseExclusivity
        ),
        .executableTarget(
            name: "midi-cli",
            dependencies: [
                "MidiEngineKit", "MidiEngineCore", "MidiCompat", "MidiSequencer",
                "MidiAudio", "MidiBackends",
            ]
        ),
        .systemLibrary(name: "CROMArchive"),
        // U01: macOS SwiftUI frontend (Milestone 5). UI logic lives in the
        // MidiPlayerAppKit library (test-importable); the executable holds
        // only the App entry + commands. Layout stays Sources/MidiPlayerApp/.
        .target(
            name: "MidiPlayerAppKit",
            dependencies: ["MidiEngineKit", "MidiAudio", "CROMArchive"],
            path: "Sources/MidiPlayerApp",
            exclude: ["App"],
            resources: [.process("Resources")]
        ),
        .executableTarget(
            name: "MidiPlayerApp",
            dependencies: ["MidiPlayerAppKit", "RMPWire"],
            path: "Sources/MidiPlayerApp/App"
        ),
        // Tests (backend/audio tests consolidate here per plan convention).
        .testTarget(
            name: "MidiEngineCoreTests",
            dependencies: ["MidiEngineCore"],
            // Binary blobs are read source-relative (#filePath); not resources.
            exclude: ["Fixtures/fuzz-play5-note-code-15.mid"]
        ),
        .testTarget(
            name: "MidiCompatTests",
            dependencies: [
                "MidiCompat", "MidiEngineCore", "MidiBackends", "CFluidSynth", "CEmu88",
            ]
        ),
        .testTarget(
            name: "MidiSequencerTests",
            dependencies: [
                "MidiSequencer", "MidiEngineCore", "MidiCompat", "MidiAudio",
                "MidiBackends", "CRTAllocHook",
            ]
        ),
        .testTarget(
            name: "MidiEngineKitTests",
            dependencies: [
                "MidiEngineKit", "MidiEngineCore", "MidiBackends", "MidiSequencer",
                "MidiCompat", "MidiAudio",
            ],
            // Fuzz repro fixtures are read source-relative (#filePath); not resources.
            exclude: [
                "Fixtures/fuzz-smpte-zero-ticks-per-frame.mid",
                "Fixtures/fuzz-active-note-tracker-fifo-overflow.mid",
            ]
        ),
        .testTarget(
            name: "MidiPlayerAppTests",
            dependencies: [
                "MidiPlayerAppKit", "MidiEngineKit", "MidiEngineCore",
                "MidiSequencer", "MidiCompat", "MidiAudio",
            ]
        ),
    ]
)
