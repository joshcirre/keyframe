// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "KeyframeKit",
    platforms: [.iOS("18.0"), .macOS(.v14)],
    products: [
        .library(name: "KeyframeKit", targets: ["KeyframeKit"]),
        .executable(name: "keyframe", targets: ["keyframe"])
    ],
    targets: [
        .target(name: "KeyframeKit"),
        .executableTarget(name: "keyframe", dependencies: ["KeyframeKit"]),
        .testTarget(name: "KeyframeKitTests", dependencies: ["KeyframeKit"])
    ]
)
