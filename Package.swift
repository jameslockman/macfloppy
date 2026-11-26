// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "MacFloppy",
    platforms: [.macOS("15.4")],
    products: [
        .library(name: "HFSCore", targets: ["HFSCore"]),
        .executable(name: "macfloppy", targets: ["MacFloppyCLI"]),
        .executable(name: "MacFloppyApp", targets: ["MacFloppyApp"]),
        .executable(name: "MacFloppyFS", targets: ["MacFloppyFS"])
    ],
    targets: [
        .target(name: "HFSCore"),
        .target(name: "FloppyIO", dependencies: ["HFSCore"]),
        .executableTarget(name: "MacFloppyCLI", dependencies: ["HFSCore", "FloppyIO"]),
        .executableTarget(name: "MacFloppyApp", dependencies: ["HFSCore", "FloppyIO"]),
        .executableTarget(name: "MacFloppyFS", dependencies: ["HFSCore"],
                          swiftSettings: [.unsafeFlags(["-application-extension"])]),
        .testTarget(name: "HFSCoreTests", dependencies: ["HFSCore", "FloppyIO"]),
        .testTarget(name: "MacFloppyAppTests", dependencies: ["MacFloppyApp", "HFSCore"])
    ]
)
