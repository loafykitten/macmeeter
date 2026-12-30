import CoreAudio
import Foundation
import Synchronization
import Testing
import VirtualAudioDriver

/// Drives the plug-in through its real interface, as the audio server would, without installing it.
@Suite(.serialized)
struct DriverTests {
    let driver = Driver()

    @Test func publishesAMicrophoneAndAHiddenFeedForEachEndpoint() throws {
        try driver.configure(["a": "Stream", "b": "Friends"])
        let microphone = try #require(driver.device(MM_MICROPHONE_UID_PREFIX + "a"))
        let feed = try #require(driver.device(MM_FEED_UID_PREFIX + "a"))
        #expect(driver.string(microphone, kAudioObjectPropertyName) == "Stream")
        #expect(driver.number(microphone, kAudioDevicePropertyIsHidden) == 0)
        #expect(driver.number(feed, kAudioDevicePropertyIsHidden) == 1)
        #expect(driver.objects(microphone, kAudioDevicePropertyStreams, kAudioObjectPropertyScopeInput).count == 1)
        #expect(driver.objects(microphone, kAudioDevicePropertyStreams, kAudioObjectPropertyScopeOutput).isEmpty)
        #expect(driver.objects(feed, kAudioDevicePropertyStreams, kAudioObjectPropertyScopeInput).isEmpty)
        #expect(driver.objects(feed, kAudioDevicePropertyStreams, kAudioObjectPropertyScopeOutput).count == 1)
        #expect(driver.objects(driver.plugIn, kAudioPlugInPropertyDeviceList).count == 4)
        let clocks = try [microphone, feed, #require(driver.device(MM_MICROPHONE_UID_PREFIX + "b"))].map {
            driver.number($0, kAudioDevicePropertyClockDomain)
        }
        #expect(clocks[0] == clocks[1] && clocks[0] != clocks[2] && clocks[0] != 0)
        #expect(driver.string(driver.plugIn, kMacMeeterPropertyVersion) == MM_DRIVER_VERSION)
    }

    @Test func everyPropertyReportsTheSizeItReturns() throws {
        try driver.configure(["a": "Stream"])
        let microphone = try #require(driver.device(MM_MICROPHONE_UID_PREFIX + "a"))
        let feed = try #require(driver.device(MM_FEED_UID_PREFIX + "a"))
        let selectors = [
            kAudioObjectPropertyBaseClass, kAudioObjectPropertyClass, kAudioObjectPropertyOwner,
            kAudioObjectPropertyOwnedObjects, kAudioPlugInPropertyDeviceList, kAudioPlugInPropertyBoxList,
            kAudioDevicePropertyTransportType, kAudioDevicePropertyRelatedDevices, kAudioDevicePropertyClockDomain,
            kAudioDevicePropertyDeviceIsAlive, kAudioDevicePropertyDeviceIsRunning,
            kAudioDevicePropertyDeviceCanBeDefaultDevice, kAudioDevicePropertyDeviceCanBeDefaultSystemDevice,
            kAudioDevicePropertyLatency, kAudioDevicePropertyStreams, kAudioObjectPropertyControlList,
            kAudioDevicePropertySafetyOffset, kAudioDevicePropertyNominalSampleRate,
            kAudioDevicePropertyAvailableNominalSampleRates, kAudioDevicePropertyIsHidden,
            kAudioDevicePropertyZeroTimeStampPeriod, kAudioDevicePropertyPreferredChannelsForStereo,
            kAudioDevicePropertyPreferredChannelLayout, kAudioStreamPropertyIsActive, kAudioStreamPropertyDirection,
            kAudioStreamPropertyTerminalType, kAudioStreamPropertyStartingChannel, kAudioStreamPropertyVirtualFormat,
            kAudioStreamPropertyPhysicalFormat, kAudioStreamPropertyAvailableVirtualFormats,
            kAudioStreamPropertyAvailablePhysicalFormats
        ]
        for object in [driver.plugIn, microphone, microphone + 1, feed, feed + 1] {
            for selector in selectors {
                guard let size = driver.size(object, selector) else {
                    #expect(driver.read(object, selector, size: 256) == nil)
                    continue
                }
                #expect(driver.read(object, selector, size: 256)?.count == size)
                #expect(size == 0 || driver.isList(selector) || driver.read(object, selector, size: size - 1) == nil)
            }
        }
        #expect(driver.size(9999, kAudioObjectPropertyClass) == nil)
        #expect(try #require(driver.size(microphone, kAudioDevicePropertyZeroTimeStampPeriod)) == 4)
        #expect(driver.number(microphone, kAudioDevicePropertyZeroTimeStampPeriod) >= 10923)
    }

    @Test func readersHearTheFeedAtTheSameSampleTime() throws {
        try driver.configure(["a": "One", "b": "Two"])
        let one = try driver.endpoint("a")
        let two = try driver.endpoint("b")
        let feed = try one.startFeed(client: 1)
        let otherFeed = try two.startFeed(client: 1)
        let readers = [one.startReader(client: 2), one.startReader(client: 3)]
        let other = two.startReader(client: 2)
        for block in 0 ..< 200 {
            let time = block * 512
            feed.write(at: time) { Float($0 % 1000) / 1000 }
            otherFeed.write(at: time) { _ in -0.25 }
            guard block > 2 else { continue }
            let past = time - 700
            for reader in readers {
                let heard = reader.read(at: past)
                #expect(heard.enumerated().allSatisfy { $1 == Float((past + $0) % 1000) / 1000 })
            }
            #expect(other.read(at: past).allSatisfy { $0 == -0.25 })
        }
    }

    @Test func lateMissingOrStoppedFeedIsSilence() throws {
        try driver.configure(["a": "One"])
        let endpoint = try driver.endpoint("a")
        let reader = endpoint.startReader(client: 2)
        #expect(reader.read(at: 0).allSatisfy { $0 == 0 })
        let feed = try endpoint.startFeed(client: 1)
        // Fill the whole ring, so anything left behind would be heard.
        for block in 0 ..< 300 {
            feed.write(at: block * 512) { _ in 1 }
        }
        let end = 300 * 512
        let straddling = reader.read(at: end - 100)
        #expect(straddling[..<100].allSatisfy { $0 == 1 } && straddling[100...].allSatisfy { $0 == 0 })
        #expect(reader.read(at: end + 65536 - 512).allSatisfy { $0 == 0 })
        // Skip most of a lap, then carry on. The hole must not replay old audio.
        feed.write(at: end + 40000) { _ in 0.5 }
        #expect(reader.read(at: end + 20000).allSatisfy { $0 == 0 })
        #expect(reader.read(at: end + 40000).allSatisfy { $0 == 0.5 })
        // Stopping drops what was queued. All of these sample times are still to come.
        feed.stop()
        #expect(reader.read(at: end + 40000).allSatisfy { $0 == 0 })
        #expect(reader.read(at: end).allSatisfy { $0 == 0 })
    }

    @Test func onlyOneMacMeeterMayFeedAnEndpoint() throws {
        try driver.configure(["a": "One"])
        let endpoint = try driver.endpoint("a")
        #expect(throws: OSStatusError.self) { try endpoint.startFeed(client: 1, bundle: "com.example.other") }
        #expect(throws: OSStatusError.self) { try endpoint.startFeed(client: 2, bundle: nil) }
        let feed = try endpoint.startFeed(client: 3)
        #expect(throws: OSStatusError.self) { try endpoint.startFeed(client: 4) }
        feed.stop()
        try endpoint.startFeed(client: 5).stop()
    }

    @Test func anotherUserHearsSilence() throws {
        try driver.configure(["a": "One"])
        let endpoint = try driver.endpoint("a")
        let feed = try endpoint.startFeed(client: 1)
        let mine = endpoint.startReader(client: 2)
        // launchd belongs to root.
        let theirs = endpoint.startReader(client: 3, process: 1)
        feed.write(at: 0) { _ in 1 }
        #expect(mine.read(at: 0).allSatisfy { $0 == 1 })
        #expect(theirs.read(at: 0).allSatisfy { $0 == 0 })
    }

    @Test func renamingKeepsTheDeviceAndRemovingRetiresIt() throws {
        try driver.configure(["a": "One", "b": "Two"])
        let endpoint = try driver.endpoint("a")
        let reader = endpoint.startReader(client: 2)
        let feed = try endpoint.startFeed(client: 1)
        feed.write(at: 0) { _ in 1 }
        try driver.configure(["a": "Renamed", "b": "Two"])
        #expect(driver.device(MM_MICROPHONE_UID_PREFIX + "a") == endpoint.microphone)
        #expect(driver.string(endpoint.microphone, kAudioObjectPropertyName) == "Renamed")
        #expect(FakeHost.shared.changes.contains { $0 == (endpoint.microphone, kAudioObjectPropertyName) })
        #expect(reader.read(at: 0).allSatisfy { $0 == 1 })
        try driver.configure(["b": "Two"])
        #expect(driver.device(MM_MICROPHONE_UID_PREFIX + "a") == nil)
        #expect(reader.read(at: 0).allSatisfy { $0 == 0 })
        // The same endpoint added back is a new device, and starts empty.
        try driver.configure(["a": "One", "b": "Two"])
        let again = try driver.endpoint("a")
        #expect(again.microphone != endpoint.microphone)
        reader.stop()
        feed.stop()
        #expect(again.startReader(client: 9).read(at: 0).allSatisfy { $0 == 0 })
    }

    @Test func endpointsRemovedWhileInUseDoNotUseUpTheLimit() throws {
        for round in 0 ..< 70 {
            try driver.configure(["round-\(round)": "Round"])
            // Never stopped, as when the client crashes along with its device.
            _ = try driver.endpoint("round-\(round)").startReader(client: 2)
        }
        let names = Dictionary(uniqueKeysWithValues: (0 ..< Int(MM_ENDPOINT_LIMIT)).map { ("e\($0)", "Endpoint \($0)") })
        try driver.configure(names)
        #expect(driver.objects(driver.plugIn, kAudioPlugInPropertyDeviceList).count == Int(MM_ENDPOINT_LIMIT) * 2)
        for id in names.keys {
            let endpoint = try driver.endpoint(id)
            try endpoint.startFeed(client: 1).write(at: 0) { _ in 0.5 }
            #expect(endpoint.startReader(client: 2).read(at: 0).allSatisfy { $0 == 0.5 })
        }
    }

    @Test func badConfigurationsChangeNothing() throws {
        try driver.configure(["a": "One"])
        let before = driver.objects(driver.plugIn, kAudioPlugInPropertyDeviceList)
        let tooMany = (0 ... Int(MM_ENDPOINT_LIMIT)).map { ["id": "\($0)", "name": "x"] }
        let bad: [Any] = [
            "text", ["id": "a"], [["id": "a"]], [["id": "", "name": "x"]], [["id": "a", "name": 4]], [7],
            [["id": "a", "name": "x"], ["id": "a", "name": "y"]],
            [["id": "a", "name": String(repeating: "x", count: 129)]], tooMany
        ]
        for value in bad {
            #expect(driver.set(value as CFPropertyList) != noErr)
        }
        FakeHost.shared.settle()
        #expect(driver.objects(driver.plugIn, kAudioPlugInPropertyDeviceList) == before)
    }

    @Test func endpointsComeBackAfterARestart() throws {
        try driver.configure(["a": "Kept"])
        let stored = FakeHost.shared.storage
        try driver.configure([:])
        FakeHost.shared.storage = stored
        driver.initialize()
        let microphone = try #require(driver.device(MM_MICROPHONE_UID_PREFIX + "a"))
        #expect(driver.string(microphone, kAudioObjectPropertyName) == "Kept")
        FakeHost.shared.storage = ["endpoints": "damaged" as CFString]
        driver.initialize()
        #expect(driver.objects(driver.plugIn, kAudioPlugInPropertyDeviceList).isEmpty)
    }

    /// Calling the host inside a setter can deadlock the audio server and silence the whole Mac.
    @Test func settingAPropertyNeverWaitsForTheHost() {
        FakeHost.shared.block()
        let started = ContinuousClock.now
        #expect(driver.set([["id": "a", "name": "One"]] as CFArray) == noErr)
        #expect(driver.set([["id": "b", "name": "Two"]] as CFArray) == noErr)
        #expect(driver.size(driver.plugIn, kAudioPlugInPropertyDeviceList) != nil)
        #expect(ContinuousClock.now - started < .seconds(1))
        FakeHost.shared.unblock()
        FakeHost.shared.settle()
        #expect(driver.device(MM_MICROPHONE_UID_PREFIX + "a") == nil)
        #expect(driver.device(MM_MICROPHONE_UID_PREFIX + "b") != nil)
    }

    @Test func clockAdvancesInWholePeriodsAtTheNominalRate() throws {
        try driver.configure(["a": "One"])
        let endpoint = try driver.endpoint("a")
        let reader = endpoint.startReader(client: 2)
        let first = driver.zeroTime(endpoint.microphone)
        #expect(first.sample == 0)
        Thread.sleep(forTimeInterval: 0.75)
        let later = driver.zeroTime(endpoint.microphone)
        #expect(later.sample == 32768 && later.seed == first.seed)
        var base = mach_timebase_info_data_t()
        mach_timebase_info(&base)
        let seconds = Double(later.host - first.host) * Double(base.numer) / Double(base.denom) / 1e9
        #expect(abs(seconds - 32768.0 / 48000) < 0.000001)
        #expect(driver.zeroTime(endpoint.feed) == later)
        reader.stop()
        // With nobody left, the next client starts a new timeline.
        _ = endpoint.startReader(client: 3)
        #expect(driver.zeroTime(endpoint.microphone).seed != first.seed)
    }
}

// MARK: Fake audio server

struct OSStatusError: Error {
    let status: OSStatus
}

final class FakeHost: @unchecked Sendable {
    static let shared = FakeHost()
    fileprivate let lock = NSLock()
    fileprivate let gate = DispatchSemaphore(value: 1)
    private var stored: [String: CFPropertyList] = [:]
    fileprivate var changed: [(AudioObjectID, AudioObjectPropertySelector)] = []

    var storage: [String: CFPropertyList] {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }

    var changes: [(AudioObjectID, AudioObjectPropertySelector)] {
        lock.withLock { changed }
    }

    func block() {
        gate.wait()
    }

    func unblock() {
        gate.signal()
    }

    /// Wait for work the driver has queued.
    func settle() {
        Thread.sleep(forTimeInterval: 0.05)
    }
}

private nonisolated(unsafe) let hostInterface: UnsafeMutablePointer<AudioServerPlugInHostInterface> = {
    let pointer = UnsafeMutablePointer<AudioServerPlugInHostInterface>.allocate(capacity: 1)
    pointer.initialize(to: AudioServerPlugInHostInterface(
        PropertiesChanged: { _, object, count, addresses in
            let host = FakeHost.shared
            host.gate.wait()
            defer { host.gate.signal() }
            host.lock.withLock {
                for index in 0 ..< Int(count) {
                    host.changed.append((object, addresses[index].mSelector))
                }
            }
            return noErr
        },
        CopyFromStorage: { _, key, data in
            guard let value = FakeHost.shared.storage[key as String] else { return -1 }
            data.pointee = Unmanaged.passRetained(value)
            return noErr
        },
        WriteToStorage: { _, key, data in
            let host = FakeHost.shared
            host.gate.wait()
            defer { host.gate.signal() }
            host.storage[key as String] = data
            return noErr
        },
        DeleteFromStorage: { _, _ in noErr },
        RequestDeviceConfigurationChange: { _, _, _, _ in noErr }
    ))
    return pointer
}()

final class Driver {
    typealias Interface = AudioServerPlugInDriverInterface
    let plugIn = AudioObjectID(kAudioObjectPlugInObject)
    let reference: AudioServerPlugInDriverRef

    var interface: Interface {
        reference.pointee!.pointee
    }

    init() {
        let type = CFUUIDCreateFromString(nil, "443ABAB8-E7B3-491A-B985-BEB9187030DB" as CFString)!
        reference = MacMeeterDriverFactory(nil, type)!.assumingMemoryBound(to: UnsafeMutablePointer<Interface>?.self)
        FakeHost.shared.storage = [:]
        initialize()
    }

    func initialize() {
        #expect(interface.Initialize(reference, hostInterface) == noErr)
    }

    func set(_ value: CFPropertyList) -> OSStatus {
        var address = AudioObjectPropertyAddress(mSelector: kMacMeeterPropertyEndpoints,
                                                 mScope: kAudioObjectPropertyScopeGlobal, mElement: 0)
        var pointer = Unmanaged.passUnretained(value as AnyObject).toOpaque()
        return interface.SetPropertyData(reference, plugIn, getpid(), &address, 0, nil,
                                         UInt32(MemoryLayout<UnsafeRawPointer>.size), &pointer)
    }

    func configure(_ endpoints: [String: String]) throws {
        let status = set(endpoints.map { ["id": $0.key, "name": $0.value] } as CFArray)
        guard status == noErr else { throw OSStatusError(status: status) }
        FakeHost.shared.settle()
    }

    func size(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
              _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> Int?
    {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: 0)
        var size: UInt32 = 0
        let status = interface.GetPropertyDataSize(reference, object, 0, &address, 0, nil, &size)
        #expect((status == noErr) == interface.HasProperty(reference, object, 0, &address).boolValue)
        return status == noErr ? Int(size) : nil
    }

    func read(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
              _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal, size: Int) -> [UInt8]?
    {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: 0)
        var bytes = [UInt8](repeating: 0, count: max(size, 1))
        var used: UInt32 = 0
        let status = interface.GetPropertyData(reference, object, 0, &address, 0, nil, UInt32(size), &used, &bytes)
        return status == noErr ? Array(bytes.prefix(Int(used))) : nil
    }

    func isList(_ selector: AudioObjectPropertySelector) -> Bool {
        [kAudioObjectPropertyOwnedObjects, kAudioPlugInPropertyDeviceList, kAudioDevicePropertyStreams,
         kAudioDevicePropertyRelatedDevices, kAudioDevicePropertyAvailableNominalSampleRates,
         kAudioStreamPropertyAvailableVirtualFormats, kAudioStreamPropertyAvailablePhysicalFormats].contains(selector)
    }

    func objects(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
                 _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> [AudioObjectID]
    {
        let bytes = read(object, selector, scope, size: 4096) ?? []
        return bytes.withUnsafeBytes { Array($0.bindMemory(to: AudioObjectID.self)) }
    }

    func number(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> UInt32 {
        let bytes = read(object, selector, size: 4) ?? [0, 0, 0, 0]
        return bytes.withUnsafeBytes { $0.load(as: UInt32.self) }
    }

    func string(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
        guard let bytes = read(object, selector, size: 8) else { return nil }
        let pointer = bytes.withUnsafeBytes { $0.load(as: UnsafeRawPointer.self) }
        return Unmanaged<CFString>.fromOpaque(pointer).takeRetainedValue() as String
    }

    func device(_ uid: String) -> AudioObjectID? {
        var address = AudioObjectPropertyAddress(mSelector: kAudioPlugInPropertyTranslateUIDToDevice,
                                                 mScope: kAudioObjectPropertyScopeGlobal, mElement: 0)
        let string = uid as CFString
        var pointer = Unmanaged.passUnretained(string).toOpaque()
        var object = AudioObjectID(0)
        var used: UInt32 = 0
        let status = interface.GetPropertyData(reference, plugIn, 0, &address, 8, &pointer, 4, &used, &object)
        return status == noErr && object != 0 ? object : nil
    }

    func zeroTime(_ device: AudioObjectID) -> ZeroTime {
        var sample = 0.0
        var host: UInt64 = 0
        var seed: UInt64 = 0
        #expect(interface.GetZeroTimeStamp(reference, device, 0, &sample, &host, &seed) == noErr)
        return ZeroTime(sample: sample, host: host, seed: seed)
    }

    func endpoint(_ id: String) throws -> TestEndpoint {
        try TestEndpoint(driver: self, microphone: #require(device(MM_MICROPHONE_UID_PREFIX + id)),
                         feed: #require(device(MM_FEED_UID_PREFIX + id)))
    }
}

struct ZeroTime: Equatable {
    let sample: Double
    let host: UInt64
    let seed: UInt64
}

struct TestEndpoint {
    let driver: Driver
    let microphone: AudioObjectID
    let feed: AudioObjectID

    func startReader(client: UInt32, process: pid_t = getpid()) -> TestClient {
        let reader = TestClient(driver: driver, device: microphone, id: client)
        reader.add(process: process, bundle: "com.example.reader")
        #expect(driver.interface.StartIO(driver.reference, microphone, client) == noErr)
        return reader
    }

    @discardableResult
    func startFeed(client: UInt32, bundle: String? = MM_APP_BUNDLE_ID) throws -> TestClient {
        let writer = TestClient(driver: driver, device: feed, id: client)
        writer.add(process: getpid(), bundle: bundle)
        let status = driver.interface.StartIO(driver.reference, feed, client)
        guard status == noErr else { throw OSStatusError(status: status) }
        return writer
    }
}

struct TestClient {
    let driver: Driver
    let device: AudioObjectID
    let id: UInt32

    func add(process: pid_t, bundle: String?) {
        var info = AudioServerPlugInClientInfo(
            mClientID: id, mProcessID: process, mIsNativeEndian: true,
            mBundleID: bundle.map { Unmanaged.passRetained($0 as CFString) }
        )
        #expect(driver.interface.AddDeviceClient(driver.reference, device, &info) == noErr)
        info.mBundleID?.release()
    }

    func stop() {
        _ = driver.interface.StopIO(driver.reference, device, id)
        var info = AudioServerPlugInClientInfo(mClientID: id, mProcessID: getpid(), mIsNativeEndian: true, mBundleID: nil)
        #expect(driver.interface.RemoveDeviceClient(driver.reference, device, &info) == noErr)
    }

    func write(at time: Int, _ value: (Int) -> Float) {
        var samples = (0 ..< 512).flatMap { index in [value(time + index), value(time + index)] }
        var cycle = AudioServerPlugInIOCycleInfo()
        cycle.mOutputTime.mSampleTime = Double(time)
        _ = driver.interface.DoIOOperation(driver.reference, device, device + 1, id,
                                           AudioServerPlugInIOOperation.writeMix.rawValue, 512, &cycle, &samples, nil)
    }

    /// The left channel. The buffer starts full of noise, as the server's may.
    func read(at time: Int) -> [Float] {
        var samples = [Float](repeating: 9, count: 1024)
        var cycle = AudioServerPlugInIOCycleInfo()
        cycle.mInputTime.mSampleTime = Double(time)
        _ = driver.interface.DoIOOperation(driver.reference, device, device + 1, id,
                                           AudioServerPlugInIOOperation.readInput.rawValue, 512, &cycle, &samples, nil)
        return stride(from: 0, to: 1024, by: 2).map { samples[$0] }
    }
}
