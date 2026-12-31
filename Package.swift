// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "PodsSture",
    platforms: [.iOS("15.4"), .macOS("14.2")],
    products: [.library(name: "PodsSture", targets: ["PodsSture"])],
    targets: [
        .target(
            name: "PodsSture",
            resources: [
                .copy("Resources/ChairModel.bin"),
                .copy("Resources/review.psture"),
                .copy("Resources/stride.psture"),
                .copy("Resources/transition.psture"),
                .copy("Resources/LICENSE.txt"),
                .copy("Resources/SOURCES.md")
            ]
        ),
        .testTarget(name: "PodsStureTests", dependencies: ["PodsSture"])
    ]
)
