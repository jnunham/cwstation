// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "CWStation",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "CWStation", targets: ["CWStation"]),
        .library(name: "CWCore", targets: ["CWCore"]),
    ],
    targets: [
        // Everything that can be tested without hardware: Morse, decoder, CAT protocol, keyer, macros.
        .target(name: "CWCore", path: "Sources/CWCore"),
        // The SwiftUI app: audio input, views, wiring.
        .executableTarget(name: "CWStation", dependencies: ["CWCore"], path: "Sources/CWStation"),
        .testTarget(name: "CWCoreTests", dependencies: ["CWCore"], path: "Tests/CWCoreTests"),
    ]
)
