// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "PersonalAgent",
    platforms: [.macOS(.v15)],
    targets: [
        .executableTarget(name: "PersonalAgent"),
    ],
    swiftLanguageModes: [.v5]
)
