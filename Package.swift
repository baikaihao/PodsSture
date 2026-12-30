// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "AirPodsPosture",
    platforms: [.iOS("15.4"), .macOS("14.2")],
    products: [.library(name: "AirPodsPosture", targets: ["AirPodsPosture"])],
    targets: [
        .target(
            name: "AirPodsPosture",
            resources: [
                .copy("Resources/ChairModel.bin"),
                .copy("Resources/LICENSE.txt"),
                .copy("Resources/SOURCES.md")
            ]
        ),
        .testTarget(name: "AirPodsPostureTests", dependencies: ["AirPodsPosture"])
    ]
)
