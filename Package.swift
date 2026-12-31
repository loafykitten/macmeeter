// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "MacMeeter",
    platforms: [.macOS(.v26), .iOS(.v26), .watchOS(.v26)],
    products: [
        // For Mobile/MacMeeter.xcodeproj. Everything else is only for the Mac.
        .library(name: "MixerRemote", targets: ["MixerRemote"])
    ],
    targets: [
        // What the Mac and its remotes have in common.
        .target(name: "MixerRemote"),
        // Optimized in debug builds too, so tests and development builds keep up with real time.
        .target(
            name: "MixerKernel",
            cSettings: [.unsafeFlags(["-O3", "-Wall", "-Wextra"])],
            linkerSettings: [.linkedFramework("CoreAudio")]
        ),
        // scripts/build.sh turns this into MacMeeter.driver. The app only uses its header.
        .target(
            name: "VirtualAudioDriver",
            cSettings: [.unsafeFlags(["-Wall", "-Wextra"])],
            linkerSettings: [.linkedFramework("CoreAudio")]
        ),
        .target(name: "MixerEngine", dependencies: ["MixerKernel", "VirtualAudioDriver"]),
        .executableTarget(name: "MacMeeter", dependencies: ["MixerEngine", "MixerRemote"]),
        // The live audio test. scripts/live-test.sh builds and runs it.
        .executableTarget(
            name: "RoutingProbe",
            dependencies: ["MixerEngine"],
            swiftSettings: [.defaultIsolation(MainActor.self)]
        ),
        .executableTarget(name: "ToneSource"),
        // Devices on simulated clocks, for tests that must not touch real audio.
        .target(name: "AudioSimulation", dependencies: ["MixerKernel"], path: "Tests/AudioSimulation"),
        .testTarget(name: "MixerKernelTests", dependencies: ["MixerKernel", "AudioSimulation"]),
        .testTarget(name: "MixerEngineTests", dependencies: ["MixerEngine", "AudioSimulation"]),
        .testTarget(name: "VirtualAudioDriverTests", dependencies: ["VirtualAudioDriver"]),
        .testTarget(name: "RoutingProbeTests", dependencies: ["RoutingProbe"]),
        .testTarget(name: "MixerRemoteTests", dependencies: ["MixerRemote"]),
        .testTarget(name: "MacMeeterTests", dependencies: ["MacMeeter"])
    ]
)
