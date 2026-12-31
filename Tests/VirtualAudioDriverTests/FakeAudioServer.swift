import CoreAudio
import Foundation
import Testing
import VirtualAudioDriver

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

    func set(_ value: CFPropertyList, as process: pid_t = getpid()) -> OSStatus {
        var address = AudioObjectPropertyAddress(mSelector: kMacMeeterPropertyEndpoints,
                                                 mScope: kAudioObjectPropertyScopeGlobal, mElement: 0)
        var pointer = Unmanaged.passUnretained(value as AnyObject).toOpaque()
        return interface.SetPropertyData(reference, plugIn, process, &address, 0, nil,
                                         UInt32(MemoryLayout<UnsafeRawPointer>.size), &pointer)
    }

    func configure(_ endpoints: [String: String], as process: pid_t = getpid()) throws {
        let status = set(endpoints.map { ["id": $0.key, "name": $0.value] } as CFArray, as: process)
        guard status == noErr else { throw OSStatusError(status: status) }
        FakeHost.shared.settle()
    }

    /// The endpoints a user really has, by identifier.
    func published(as process: pid_t = getpid()) -> [String: String] {
        guard let bytes = read(plugIn, kMacMeeterPropertyEndpoints, size: 8, as: process) else { return [:] }
        let pointer = bytes.withUnsafeBytes { $0.load(as: UnsafeRawPointer.self) }
        let list = Unmanaged<CFArray>.fromOpaque(pointer).takeRetainedValue() as? [[String: String]] ?? []
        return Dictionary(uniqueKeysWithValues: list.map { ($0["id"] ?? "", $0["name"] ?? "") })
    }

    func size(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
              _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> Int? {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: 0)
        var size: UInt32 = 0
        let status = interface.GetPropertyDataSize(reference, object, 0, &address, 0, nil, &size)
        #expect((status == noErr) == interface.HasProperty(reference, object, 0, &address).boolValue)
        return status == noErr ? Int(size) : nil
    }

    func read(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
              _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal, size: Int,
              as process: pid_t = 0) -> [UInt8]? {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: 0)
        var bytes = [UInt8](repeating: 0, count: max(size, 1))
        var used: UInt32 = 0
        let status = interface.GetPropertyData(
            reference,
            object,
            process,
            &address,
            0,
            nil,
            UInt32(size),
            &used,
            &bytes
        )
        return status == noErr ? Array(bytes.prefix(Int(used))) : nil
    }

    func isList(_ selector: AudioObjectPropertySelector) -> Bool {
        [kAudioObjectPropertyOwnedObjects, kAudioPlugInPropertyDeviceList, kAudioDevicePropertyStreams,
         kAudioDevicePropertyRelatedDevices, kAudioDevicePropertyAvailableNominalSampleRates,
         kAudioStreamPropertyAvailableVirtualFormats, kAudioStreamPropertyAvailablePhysicalFormats].contains(selector)
    }

    func objects(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
                 _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> [AudioObjectID] {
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

    func isRunning(_ device: AudioObjectID) throws -> Bool {
        try #require(read(device, kAudioDevicePropertyDeviceIsRunning, size: 4)).contains { $0 != 0 }
    }

    func zeroTime(_ device: AudioObjectID) -> ZeroTime {
        var sample = 0.0
        var host: UInt64 = 0
        var seed: UInt64 = 0
        #expect(interface.GetZeroTimeStamp(reference, device, 0, &sample, &host, &seed) == noErr)
        return ZeroTime(sample: sample, host: host, seed: seed)
    }

    func endpoint(_ id: String) throws -> TestEndpoint {
        try TestEndpoint(driver: self, microphone: #require(device(microphoneUID(id))),
                         feed: #require(device(feedUID(id))))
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

    func startReader(client: UInt32) -> TestClient {
        let reader = TestClient(driver: driver, device: microphone, id: client)
        reader.add(process: getpid(), bundle: "com.example.reader")
        #expect(reader.start() == noErr)
        return reader
    }

    /// The server itself, reading for everyone who has started.
    var server: TestClient {
        TestClient(driver: driver, device: microphone, id: kAudioServerPlugInHostClientID)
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
    /// Tests count from here. The server always writes ahead of now, and what is behind a new feed is off limits.
    static let origin = 96000

    let driver: Driver
    let device: AudioObjectID
    let id: UInt32

    func add(process: pid_t, bundle: String?) {
        #expect(register(process: process, bundle: bundle) == noErr)
    }

    func register(process: pid_t, bundle: String?) -> OSStatus {
        var info = AudioServerPlugInClientInfo(
            mClientID: id, mProcessID: process, mIsNativeEndian: true,
            mBundleID: bundle.map { Unmanaged.passRetained($0 as CFString) }
        )
        defer { info.mBundleID?.release() }
        return driver.interface.AddDeviceClient(driver.reference, device, &info)
    }

    func start() -> OSStatus {
        driver.interface.StartIO(driver.reference, device, id)
    }

    func stop(removing: Bool = true) {
        _ = driver.interface.StopIO(driver.reference, device, id)
        if removing { leave() }
    }

    func leave() {
        var info = AudioServerPlugInClientInfo(
            mClientID: id,
            mProcessID: getpid(),
            mIsNativeEndian: true,
            mBundleID: nil
        )
        #expect(driver.interface.RemoveDeviceClient(driver.reference, device, &info) == noErr)
    }

    func write(at time: Int, _ value: (Int) -> Float) {
        var samples = (0 ..< 512).flatMap { index in [value(time + index), value(time + index)] }
        var cycle = AudioServerPlugInIOCycleInfo()
        cycle.mOutputTime.mSampleTime = Double(Self.origin + time)
        _ = driver.interface.DoIOOperation(driver.reference, device, device + 1, id,
                                           AudioServerPlugInIOOperation.writeMix.rawValue, 512, &cycle, &samples, nil)
    }

    /// The left channel. The buffer starts full of noise, as the server's may.
    func read(at time: Int) -> [Float] {
        var samples = [Float](repeating: 9, count: 1024)
        var cycle = AudioServerPlugInIOCycleInfo()
        cycle.mInputTime.mSampleTime = Double(Self.origin + time)
        _ = driver.interface.DoIOOperation(driver.reference, device, device + 1, id,
                                           AudioServerPlugInIOOperation.readInput.rawValue, 512, &cycle, &samples, nil)
        return stride(from: 0, to: 1024, by: 2).map { samples[$0] }
    }
}
