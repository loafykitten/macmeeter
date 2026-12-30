// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "MacMeeter",
    platforms: [.macOS(.v26)],
    targets: [
        .executableTarget(name: "MacMeeter"),
        .testTarget(name: "MacMeeterTests", dependencies: ["MacMeeter"])
    ]
)
