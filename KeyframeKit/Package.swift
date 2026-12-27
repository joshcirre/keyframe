// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "KeyframeKit",
    platforms: [.iOS("18.0"), .macOS(.v14)],
    products: [
        .library(name: "KeyframeKit", targets: ["KeyframeKit"]),
        .library(name: "KeyframePlayback", targets: ["KeyframePlayback"]),
        .executable(name: "keyframe", targets: ["keyframe"])
    ],
    targets: [
        .target(name: "KeyframeKit"),
        .target(name: "BloomCore"),
        .target(name: "StudioBloom", dependencies: ["BloomCore"]),
        .target(name: "KeyframePlayback", dependencies: [
            "KeyframeKit", "BloomCore", .target(name: "StudioBloom", condition: .when(platforms: [.macOS]))
        ]),
        .target(name: "BloomControlCheck", dependencies: ["BloomCore"], path: "Tests/BloomControlCheck"),
        .testTarget(name: "KeyframePlaybackTests", dependencies: ["KeyframePlayback", "BloomControlCheck"]),
        .executableTarget(name: "keyframe", dependencies: ["KeyframeKit"]),
        .testTarget(name: "KeyframeKitTests", dependencies: ["KeyframeKit"])
    ],
    cxxLanguageStandard: .cxx17
)
