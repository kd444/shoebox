// swift-tools-version:5.10
import PackageDescription

let package = Package(
    name: "Shoebox",
    platforms: [.macOS(.v14)],
    targets: [
        // The Mac app (SwiftUI). Built into an .app bundle by scripts/build-app.sh.
        .executableTarget(name: "Shoebox", path: "Sources/Shoebox",
                          swiftSettings: [.unsafeFlags(["-swift-version", "5"])]),
        // Command-line version.
        .executableTarget(name: "shoebox-cli", path: "Sources/shoebox-cli",
                          swiftSettings: [.unsafeFlags(["-swift-version", "5"])]),
        .testTarget(name: "ShoeboxTests", dependencies: ["Shoebox"], path: "Tests/ShoeboxTests",
                    swiftSettings: [.unsafeFlags(["-swift-version", "5"])]),
    ]
)
