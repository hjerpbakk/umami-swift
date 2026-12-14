// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "Umami",
    platforms: [.iOS(.v15), .macOS(.v12), .watchOS(.v9)],
    products: [
        .library(name: "Umami", targets: ["Umami"]),
    ],
    targets: [
        .target(name: "Umami", resources: [.process("PrivacyInfo.xcprivacy")]),
        .testTarget(name: "UmamiTests", dependencies: ["Umami"]),
    ]
)
