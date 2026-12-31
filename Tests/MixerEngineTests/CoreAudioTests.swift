import CoreAudio
import Foundation
@testable import MixerEngine
import Synchronization
import Testing

// These look at this Mac without opening a device or a tap.

@Test func channelsAreFoundAcrossStreams() throws {
    // Two stereo streams, then a mono one.
    let layout = [2, 2, 1]
    let fourth = try #require(CoreAudioBackend.locate(3, in: layout))
    #expect(fourth.buffer == 1 && fourth.offset == 1 && fourth.stride == 2)
    let fifth = try #require(CoreAudioBackend.locate(4, in: layout))
    #expect(fifth.buffer == 2 && fifth.offset == 0 && fifth.stride == 1)
    #expect(CoreAudioBackend.locate(5, in: layout) == nil)
    #expect(CoreAudioBackend.locate(-1, in: layout) == nil)
    #expect(CoreAudioBackend.locate(0, in: []) == nil)
}

@Test func helpersBelongToTheOutermostApp() {
    let helper = "/Applications/Some Browser.app/Contents/Helpers/Helper.app/Contents/MacOS/Helper"
    #expect(ProcessDirectory.bundleURL(inPath: helper)?.path == "/Applications/Some Browser.app")
    #expect(ProcessDirectory.bundleURL(inPath: "/usr/sbin/coreaudiod") == nil)
    // Only the desktop asks about these, and it takes nobody's helper for a part of macOS.
    #expect(ProcessDirectory.isPartOfAnApp(helper))
    #expect(ProcessDirectory.isPartOfAnApp("/System/Applications/Music.app/Contents/MacOS/Music"))
    #expect(ProcessDirectory.isPartOfAnApp("/System/Library/Frameworks/A.framework/XPCServices/B.xpc/Contents/MacOS/B"))
    #expect(!ProcessDirectory.isPartOfAnApp("/usr/sbin/systemsoundserverd"))
    #expect(!ProcessDirectory
        .isPartOfAnApp("/System/Library/CoreServices/ControlCenter.app/Contents/MacOS/ControlCenter"))
}

private func runTool(_ path: String, _ arguments: String...) throws {
    let process = Process()
    process.executableURL = URL(filePath: path)
    process.arguments = arguments
    process.standardError = FileHandle.nullDevice
    try process.run()
    process.waitUntilExit()
    try #require(process.terminationStatus == 0, "\(path) failed")
}

/// Launched from a terminal, an app is still itself, though macOS holds the terminal responsible for it.
@Test func bundledProcessIsCreditedToItsOwnApp() throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: "MacMeeterTests." + UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    let contents = folder.appending(path: "Sleeper.app/Contents")
    try FileManager.default.createDirectory(at: contents.appending(path: "MacOS"), withIntermediateDirectories: true)
    let plist = ["CFBundleIdentifier": "test.sleeper", "CFBundleExecutable": "Sleeper", "CFBundlePackageType": "APPL"]
    try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        .write(to: contents.appending(path: "Info.plist"))
    let executable = contents.appending(path: "MacOS/Sleeper")
    let code = folder.appending(path: "sleeper.c")
    try "#include <unistd.h>\nint main(void) { sleep(30); }".write(to: code, atomically: true, encoding: .utf8)
    try runTool("/usr/bin/xcrun", "clang", code.path, "-o", executable.path)
    // Built and signed here. A copy of a system tool runs too, but macOS tells the user that the app is damaged.
    try runTool("/usr/bin/codesign", "--force", "--sign", "-", contents.deletingLastPathComponent().path)
    let process = Process()
    process.executableURL = executable
    try process.run()
    defer { process.terminate() }
    #expect(ProcessDirectory.app(for: process.processIdentifier)?.bundleID == "test.sleeper")
}

@Test func processesAreCreditedToAppsAndNeverToThisOne() {
    let directory = ProcessDirectory()
    let processes = directory.read()
    #expect(processes.allSatisfy { !$0.app.bundleID.isEmpty && !$0.app.name.isEmpty })
    #expect(processes.allSatisfy { $0.app.bundleID != Bundle.main.bundleIdentifier })
    #expect(Set(processes.map(\.id)).count == processes.count)
}

@Test func unknownDevicesAreNotConnected() {
    let backend = CoreAudioBackend(queue: .main)
    #expect(!backend.isConnected(.device(uid: "MacMeeterTests.nothing")))
    #expect(!backend.isConnected(.endpoint(id: "MacMeeterTests.nothing")))
    #expect(throws: AudioFailure.self) { try backend.openOutput(.device(uid: "MacMeeterTests.nothing")) }
    #expect(throws: AudioFailure.self) { try backend.openInput(
        uid: "MacMeeterTests.nothing",
        channels: .mono(0),
        layout: [""]
    ) }
}

/// Core Audio waits for some listeners while it takes a device down. If one is on the queue that is making the next
/// device, each waits for the other, and nothing new can be opened. These devices are private and never started, so
/// this is silent.
@Test func listenersNeverHoldUpTheQueueThatOpensDevices() async throws {
    let system = AudioHardwareSystem.shared
    let speaker = try system.devices.first {
        (try? $0.transportType) == kAudioDeviceTransportTypeBuiltIn && (try? $0.outputStreamConfiguration.isEmpty) ==
            false
    }
    // Some Macs, and most build servers, have no speakers.
    guard let clock = try? speaker?.uid else { return }
    let queue = DispatchQueue(label: "MacMeeterTests.engine")
    let slowest: Double = await withCheckedContinuation { continuation in
        queue.async {
            var slowest = 0.0
            var previous: (device: AudioHardwareAggregateDevice, watch: PropertyWatch?)?
            for _ in 0 ..< 8 {
                let start = ContinuousClock.now
                let device = try? system.makeAggregateDevice(description: [
                    kAudioAggregateDeviceNameKey: "MacMeeter test",
                    kAudioAggregateDeviceUIDKey: "MacMeeterTests." + UUID().uuidString,
                    kAudioAggregateDeviceIsPrivateKey: true,
                    kAudioAggregateDeviceMainSubDeviceKey: clock,
                    kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: clock]]
                ])
                slowest = max(slowest, (ContinuousClock.now - start) / .seconds(1))
                guard let device else {
                    slowest = .infinity
                    break
                }
                let watch = PropertyWatch(device.id, PropertyAddress(kAudioDevicePropertyDeviceIsAlive),
                                          queue: queue) {}
                // Left in place while the device goes, which is what happens when one is unplugged.
                if let previous { try? system.destroyAggregateDevice(previous.device) }
                previous = (device, watch)
            }
            if let previous { try? system.destroyAggregateDevice(previous.device) }
            continuation.resume(returning: slowest)
        }
    }
    #expect(slowest < 0.5)
}

/// Flip a setting that belongs to this process alone. Tests run side by side, so each needs its own.
private func change(_ setting: AudioObjectPropertySelector) {
    var address = PropertyAddress(setting)
    var value: UInt32 = 0
    var size = UInt32(MemoryLayout<UInt32>.size)
    let system = AudioObjectID(kAudioObjectSystemObject)
    #expect(AudioObjectGetPropertyData(system, &address, 0, nil, &size, &value) == noErr)
    value = value == 0 ? 1 : 0
    #expect(AudioObjectSetPropertyData(system, &address, 0, nil, size, &value) == noErr)
}

@Test func cancelledWatchesStayQuietAndLetGo() async throws {
    final class Counter: @unchecked Sendable { var count = 0 }
    let queue = DispatchQueue(label: "MacMeeterTests.watch")
    let address = PropertyAddress(kAudioHardwarePropertyUnloadingIsAllowed)
    func watch(_ counter: Counter) -> PropertyWatch? {
        PropertyWatch(AudioObjectID(kAudioObjectSystemObject), address, queue: queue) { counter.count += 1 }
    }
    let kept = Counter()
    var cancelled: Counter? = Counter(), dropped: Counter? = Counter()
    weak let weakCancelled = cancelled
    weak let weakDropped = dropped
    let keptWatch = try #require(watch(kept))
    let cancelledWatch = try #require(cancelled.flatMap(watch))
    var droppedWatch = dropped.flatMap(watch)
    #expect(droppedWatch != nil)
    cancelledWatch.cancel()
    droppedWatch = nil
    #expect(cancelled?.count == 0 && dropped?.count == 0)
    cancelled = nil
    dropped = nil
    #expect(weakCancelled == nil && weakDropped == nil)

    change(kAudioHardwarePropertyUnloadingIsAllowed)
    try await Task.sleep(for: .milliseconds(300))
    #expect(queue.sync { kept.count } == 1)
    keptWatch.cancel()
    change(kAudioHardwarePropertyUnloadingIsAllowed)
    try await Task.sleep(for: .milliseconds(300))
    #expect(queue.sync { kept.count } == 1)
}

/// The engine's queue can be busy opening something for seconds. A microphone may have changed into another by then.
@Test func newsArrivesEvenWhileTheQueueIsBusy() async throws {
    let early = Mutex(0), late = Mutex(0)
    let queue = DispatchQueue(label: "MacMeeterTests.busy")
    let address = PropertyAddress(kAudioHardwarePropertyPowerHint)
    let watch = PropertyWatch(AudioObjectID(kAudioObjectSystemObject), address, queue: queue,
                              atOnce: { early.withLock { $0 += 1 } }, onChange: { late.withLock { $0 += 1 } })
    #expect(watch != nil)
    let busy = DispatchSemaphore(value: 0)
    queue.async { busy.wait() }
    change(kAudioHardwarePropertyPowerHint)
    try await Task.sleep(for: .milliseconds(300))
    #expect(early.withLock { $0 } == 1 && late.withLock { $0 } == 0)
    busy.signal()
    try await Task.sleep(for: .milliseconds(100))
    #expect(late.withLock { $0 } == 1)
    watch?.cancel()
}

@Test func missingPropertyCannotBeWatched() {
    #expect(PropertyWatch(AudioObjectID(999_999), PropertyAddress(kAudioDevicePropertyDeviceIsAlive),
                          queue: .main) {} == nil)
}
