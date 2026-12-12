// swift-tools-version:5.10
import PackageDescription

let package = Package(
    name: "iPhoneImporter",
    platforms: [.macOS(.v14)],
    targets: [
        // The Mac app (SwiftUI). Built into an .app bundle by scripts/build-app.sh.
        .executableTarget(name: "iPhoneImporter", path: "Sources/iPhoneImporter",
                          swiftSettings: [.unsafeFlags(["-swift-version", "5"])]),
        // Command-line version.
        .executableTarget(name: "iphone-import", path: "Sources/iphone-import",
                          swiftSettings: [.unsafeFlags(["-swift-version", "5"])]),
        .testTarget(name: "iPhoneImporterTests", dependencies: ["iPhoneImporter"], path: "Tests/iPhoneImporterTests",
                    swiftSettings: [.unsafeFlags(["-swift-version", "5"])]),
    ]
)
