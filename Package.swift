// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "OpusDuet",
    platforms: [.macOS(.v15)],
    products: [
        .executable(name: "Duet", targets: ["Duet"]),
        .executable(name: "duetctl", targets: ["duetctl"]),
    ],
    targets: [
        .target(
            name: "DuetDSP",
            cSettings: [.unsafeFlags(["-O3", "-ffast-math"])]
        ),
        .target(
            name: "DuetCore",
            dependencies: ["DuetDSP"],
            linkerSettings: [
                .linkedFramework("CoreAudio"),
                .linkedFramework("AudioToolbox"),
                .linkedFramework("Network"),
                .linkedFramework("CryptoKit"),
            ]
        ),
        .executableTarget(name: "Duet", dependencies: ["DuetCore"]),
        .executableTarget(name: "duetctl", dependencies: ["DuetCore"]),
        .testTarget(name: "DuetCoreTests", dependencies: ["DuetCore", "DuetDSP"]),
    ]
)
