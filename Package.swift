// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "MacMeeter",
    platforms: [.macOS(.v26)],
    targets: [
        // Optimized in debug builds too, so tests and development builds keep up with real time.
        .target(
            name: "MixerKernel",
            cSettings: [.unsafeFlags(["-O3", "-Wall", "-Wextra"])],
            linkerSettings: [.linkedFramework("CoreAudio")]
        ),
        .executableTarget(name: "MacMeeter", dependencies: ["MixerKernel"]),
        .testTarget(name: "MixerKernelTests", dependencies: ["MixerKernel"]),
        .testTarget(name: "MacMeeterTests", dependencies: ["MacMeeter"])
    ]
)
