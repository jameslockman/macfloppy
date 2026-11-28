// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "MacFloppy",
    platforms: [.macOS("15.4")],
    products: [
        .library(name: "HFSCore", targets: ["HFSCore"]),
        .executable(name: "macfloppy", targets: ["MacFloppyCLI"]),
        .executable(name: "MacFloppyApp", targets: ["MacFloppyApp"]),
        .executable(name: "MacFloppyDeviceHelper", targets: ["MacFloppyDeviceHelper"])
    ],
    targets: [
        .target(name: "HFSCore"),
        .target(name: "FloppyIO", dependencies: ["HFSCore"], exclude: ["ImageMount.swift"]),
        .executableTarget(name: "MacFloppyCLI", dependencies: ["HFSCore", "FloppyIO"]),
        .executableTarget(name: "MacFloppyApp", dependencies: ["HFSCore", "FloppyIO"]),
        .executableTarget(name: "MacFloppyDeviceHelper", dependencies: ["HFSCore", "FloppyIO"]),
        .testTarget(name: "HFSCoreTests", dependencies: ["HFSCore", "FloppyIO"],
                    exclude: ["ImageMountTests.swift", "NativeFinderTests.swift"]),
        .testTarget(name: "MacFloppyAppTests", dependencies: ["MacFloppyApp", "HFSCore"])
    ]
)
