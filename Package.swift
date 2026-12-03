// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "BAKeyMenu",
    platforms: [.macOS(.v13)],
    products: [
        .executable(name: "BAKeyMenu", targets: ["BAKeyMenu"]),
        .executable(name: "bakey", targets: ["bakey"]),
        .library(name: "BAKeyCore", targets: ["BAKeyCore"]),
    ],
    targets: [
        // Protocol, HID transport and keyboard layout. No UI code.
        .target(
            name: "BAKeyCore",
            linkerSettings: [.linkedFramework("IOKit")]
        ),
        // Real-time audio callback of the software volume, in C (no Swift runtime on the audio thread).
        .target(name: "SoftVolumeDSP"),
        // Software volume for fixed outputs (HDMI/DP): Core Audio tap + aggregate device, volume keys.
        .target(
            name: "SoftVolume",
            dependencies: ["SoftVolumeDSP"],
            linkerSettings: [.linkedFramework("CoreAudio"), .linkedFramework("ApplicationServices")]
        ),
        // The menu bar app (SwiftUI).
        .executableTarget(
            name: "BAKeyMenu",
            dependencies: ["BAKeyCore", "SoftVolume"]
        ),
        // Command-line tool for scripting and protocol exploration.
        .executableTarget(
            name: "bakey",
            dependencies: ["BAKeyCore"]
        ),
        .testTarget(
            name: "BAKeyCoreTests",
            dependencies: ["BAKeyCore"]
        ),
        .testTarget(
            name: "SoftVolumeTests",
            dependencies: ["SoftVolume", "SoftVolumeDSP"]
        ),
    ]
)
