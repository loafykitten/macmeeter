import CoreAudio
import Foundation
@testable import MixerEngine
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
    try FileManager.default.copyItem(at: URL(filePath: "/bin/sleep"), to: executable)
    let process = Process()
    process.executableURL = executable
    process.arguments = ["30"]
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
    #expect(throws: AudioFailure.self) { try backend.openInput(uid: "MacMeeterTests.nothing", channels: .mono(0)) }
}
