// swift-tools-version:6.4
import PackageDescription

let package = Package(
    name: "Lanes",
    platforms: [.macOS(.v27)],
    targets: [
        .executableTarget(name: "Lanes", path: "Sources/Lanes")
    ],
    swiftLanguageModes: [.v5]
)
