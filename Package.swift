// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "PersonalAgent",
    platforms: [.macOS(.v15)],
    targets: [
        .executableTarget(name: "PersonalAgent"),
        .testTarget(name: "PersonalAgentTests", dependencies: ["PersonalAgent"])
    ],
    swiftLanguageModes: [.v5]
)
