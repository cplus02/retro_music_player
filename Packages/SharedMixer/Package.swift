// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "SharedMixer",
    products: [.library(name: "SharedMixer", targets: ["SharedMixer"])],
    targets: [
        .target(name: "SharedMixer", path: "Core",
                sources: ["shared_mixer.cpp", "deps/libbs2b/src/bs2b.c",
                          "deps/libebur128/ebur128.c"],
                publicHeadersPath: "include",
                cSettings: [
                    .headerSearchPath("deps/basics/include"),
                    .headerSearchPath("deps/dsp/include"),
                    .headerSearchPath("deps/libebur128"),
                    .headerSearchPath("deps/libbs2b/src"),
                    .unsafeFlags(["-fno-fast-math", "-ffp-contract=off", "-fwrapv"])
                ])
    ],
    cxxLanguageStandard: .gnucxx17
)
