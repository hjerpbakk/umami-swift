// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "Umami",
    platforms: [.iOS(.v15), .macOS(.v12), .watchOS(.v9)],
    products: [
        .library(name: "UmamiCrashes", targets: ["UmamiCrashes"]),
        .library(name: "Umami", targets: ["Umami"]),
    ],
    targets: [
        .target(name: "UmamiCrashes"),
        .target(name: "Umami", dependencies: ["UmamiCrashes"]),
        .testTarget(name: "UmamiTests", dependencies: ["Umami", "UmamiCrashes"]),
    ]
)
