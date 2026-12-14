// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "Umami",
    platforms: [.iOS(.v15), .macOS(.v12), .watchOS(.v9)],
    products: [
        .library(name: "Umami", targets: ["Umami"]),
        .library(name: "UmamiCore", targets: ["UmamiCore"]),
    ],
    targets: [
        .target(name: "Umami"),
        .target(name: "UmamiCore", resources: [.process("PrivacyInfo.xcprivacy")]),
        .testTarget(name: "UmamiCoreTests", dependencies: ["UmamiCore"]),
        .testTarget(name: "UmamiTests", dependencies: ["Umami"]),
    ]
)
