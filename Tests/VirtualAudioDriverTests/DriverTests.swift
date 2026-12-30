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
        let microphone = try #require(driver.device(microphoneUID("a")))
        let feed = try #require(driver.device(feedUID("a")))
        #expect(driver.string(microphone, kAudioObjectPropertyName) == "Stream")
        #expect(driver.number(microphone, kAudioDevicePropertyIsHidden) == 0)
        #expect(driver.number(feed, kAudioDevicePropertyIsHidden) == 1)
        #expect(driver.objects(microphone, kAudioDevicePropertyStreams, kAudioObjectPropertyScopeInput).count == 1)
        #expect(driver.objects(microphone, kAudioDevicePropertyStreams, kAudioObjectPropertyScopeOutput).isEmpty)
        #expect(driver.objects(feed, kAudioDevicePropertyStreams, kAudioObjectPropertyScopeInput).isEmpty)
        #expect(driver.objects(feed, kAudioDevicePropertyStreams, kAudioObjectPropertyScopeOutput).count == 1)
        #expect(driver.objects(driver.plugIn, kAudioPlugInPropertyDeviceList).count == 4)
        let clocks = try [microphone, feed, #require(driver.device(microphoneUID("b")))].map {
            driver.number($0, kAudioDevicePropertyClockDomain)
        }
        #expect(clocks[0] == clocks[1] && clocks[0] != clocks[2] && clocks[0] != 0)
        #expect(driver.string(driver.plugIn, kMacMeeterPropertyVersion) == MM_DRIVER_VERSION)
    }

    @Test func everyPropertyReportsTheSizeItReturns() throws {
        try driver.configure(["a": "Stream"])
        let microphone = try #require(driver.device(microphoneUID("a")))
        let feed = try #require(driver.device(feedUID("a")))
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
        #expect(reader.read(at: end + 32768 - 512).allSatisfy { $0 == 0 })
        // Skip most of a lap, then carry on. The hole must not replay old audio.
        feed.write(at: end + 20000) { _ in 0.5 }
        #expect(reader.read(at: end + 10000).allSatisfy { $0 == 0 })
        #expect(reader.read(at: end + 20000).allSatisfy { $0 == 0.5 })
        // Stopping drops what was queued. All of these sample times are still to come.
        feed.stop()
        #expect(reader.read(at: end + 20000).allSatisfy { $0 == 0 })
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

    @Test func unidentifiedReadersHearSilence() throws {
        try driver.configure(["a": "One"])
        let endpoint = try driver.endpoint("a")
        let feed = try endpoint.startFeed(client: 1)
        // No such process, and a client the driver was never told about.
        let unknown = endpoint.startReader(client: 2, process: 999_999)
        let stranger = TestClient(driver: driver, device: endpoint.microphone, id: 77)
        // The same number belongs to a client of the other device.
        let borrowed = TestClient(driver: driver, device: endpoint.microphone, id: 1)
        feed.write(at: 0) { _ in 1 }
        for reader in [unknown, stranger, borrowed] {
            #expect(reader.read(at: 0).allSatisfy { $0 == 0 })
        }
    }

    @Test func nextFeedNeverRevealsTheLastOne() throws {
        try driver.configure(["a": "One"])
        let endpoint = try driver.endpoint("a")
        let reader = endpoint.startReader(client: 2)
        let first = try endpoint.startFeed(client: 1)
        first.write(at: 0) { _ in 1 }
        #expect(reader.read(at: 0).allSatisfy { $0 == 1 })
        first.stop()
        let second = try endpoint.startFeed(client: 3)
        #expect(reader.read(at: 0).allSatisfy { $0 == 0 })
        second.write(at: 2048) { _ in 0.5 }
        #expect(reader.read(at: 0).allSatisfy { $0 == 0 })
        #expect(reader.read(at: 2048).allSatisfy { $0 == 0.5 })
    }

    @Test func lateWritesNeverReachTheNextFeed() throws {
        try driver.configure(["a": "One"])
        let endpoint = try driver.endpoint("a")
        let reader = endpoint.startReader(client: 2)
        let first = try endpoint.startFeed(client: 1)
        first.write(at: 0) { _ in 1 }
        first.stop(removing: false)
        // Nobody is feeding it now.
        first.write(at: 512) { _ in 1 }
        #expect(reader.read(at: 512).allSatisfy { $0 == 0 })
        let second = try endpoint.startFeed(client: 3)
        first.write(at: 1024) { _ in 1 }
        #expect(reader.read(at: 1024).allSatisfy { $0 == 0 })
        second.write(at: 1024) { _ in 0.5 }
        #expect(reader.read(at: 1024).allSatisfy { $0 == 0.5 })
        // Core Audio may not say which client a finished mix is for.
        TestClient(driver: driver, device: endpoint.feed, id: 0).write(at: 1536) { _ in 0.25 }
        #expect(reader.read(at: 1536).allSatisfy { $0 == 0.25 })
    }

    @Test func eachUserHasTheirOwnEndpoints() throws {
        // launchd belongs to root, which stands in for a second person.
        let other: pid_t = 1
        try driver.configure(["a": "Mine"])
        try driver.configure(["a": "Theirs", "b": "Theirs too"], as: other)
        let mine = try driver.endpoint("a")
        let theirs = try #require(driver.device(MM_MICROPHONE_UID_PREFIX + "0.a"))
        #expect(theirs != mine.microphone)
        #expect(driver.string(theirs, kAudioObjectPropertyName) == "Theirs")
        // Changing one list leaves the other alone.
        try driver.configure(["c": "Mine"])
        #expect(driver.device(MM_MICROPHONE_UID_PREFIX + "0.a") == theirs)
        #expect(driver.published() == ["c": "Mine"])
        #expect(driver.published(as: other) == ["a": "Theirs", "b": "Theirs too"])
        // Nobody feeds a microphone that isn't theirs.
        let feed = try #require(driver.device(MM_FEED_UID_PREFIX + "0.a"))
        let intruder = TestClient(driver: driver, device: feed, id: 5)
        intruder.add(process: getpid(), bundle: MM_APP_BUNDLE_ID)
        #expect(driver.interface.StartIO(driver.reference, feed, 5) != noErr)
        try driver.configure([:], as: other)
    }

    /// Run with `--sanitize=thread`. A feed changes hands again and again while its old writer keeps writing.
    @Test func feedsChangeHandsWhileWritesAreUnderWay() async throws {
        try driver.configure(["a": "One"])
        let endpoint = try driver.endpoint("a")
        let reader = endpoint.startReader(client: 2)
        nonisolated(unsafe) let old = TestClient(driver: driver, device: endpoint.feed, id: 1)
        let finished = Atomic(false)
        let writer = Task.detached {
            var block = 0
            while !finished.load(ordering: .relaxed) {
                old.write(at: block * 512) { _ in 1 }
                block = (block + 1) % 40
            }
        }
        for _ in 0 ..< 60 {
            let first = try endpoint.startFeed(client: 1)
            first.stop()
            let second = try endpoint.startFeed(client: 3)
            // Only silence from the new feed, so any sound is the old one's.
            for block in 0 ..< 40 {
                #expect(reader.read(at: block * 512).allSatisfy { $0 == 0 })
            }
            second.stop()
        }
        finished.store(true, ordering: .relaxed)
        await writer.value
    }

    @Test func tooManyClientsAreRefusedInsteadOfUnchecked() throws {
        try driver.configure(["a": "One"])
        let endpoint = try driver.endpoint("a")
        var accepted = 0
        for id in 1 ... 300 {
            let client = TestClient(driver: driver, device: endpoint.microphone, id: UInt32(id))
            if client.register(process: getpid(), bundle: nil) == noErr { accepted += 1 }
        }
        #expect(accepted == 256)
    }

    /// Run with `--sanitize=thread`. Endpoints come and go while callbacks are inside them.
    @Test func endpointsCanBeReplacedWhileAudioRuns() async throws {
        try driver.configure(["a": "One"])
        let endpoint = try driver.endpoint("a")
        let reader = endpoint.startReader(client: 2)
        nonisolated(unsafe) let listening = reader
        let audio = Task.detached {
            var wrong = 0
            for time in 0 ..< 60000 {
                // Nothing ever feeds this endpoint, so anything heard came from another one.
                wrong += listening.read(at: time * 16).count { $0 != 0 }
            }
            return wrong
        }
        for round in 0 ..< 12 {
            try driver.configure(["b-\(round)": "Other"])
            let other = try driver.endpoint("b-\(round)")
            let feed = try other.startFeed(client: 1)
            for block in 0 ..< 50 {
                feed.write(at: block * 512) { _ in 1 }
            }
            feed.stop()
        }
        #expect(await audio.value == 0)
    }

    @Test func renamingKeepsTheDeviceAndRemovingRetiresIt() throws {
        try driver.configure(["a": "One", "b": "Two"])
        let endpoint = try driver.endpoint("a")
        let reader = endpoint.startReader(client: 2)
        let feed = try endpoint.startFeed(client: 1)
        feed.write(at: 0) { _ in 1 }
        try driver.configure(["a": "Renamed", "b": "Two"])
        #expect(driver.device(microphoneUID("a")) == endpoint.microphone)
        #expect(driver.string(endpoint.microphone, kAudioObjectPropertyName) == "Renamed")
        #expect(FakeHost.shared.changes.contains { $0 == (endpoint.microphone, kAudioObjectPropertyName) })
        #expect(reader.read(at: 0).allSatisfy { $0 == 1 })
        try driver.configure(["b": "Two"])
        #expect(driver.device(microphoneUID("a")) == nil)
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
        for round in 0 ..< 200 {
            try driver.configure(["round-\(round)": "Round"])
            // Never stopped, as when the client crashes along with its device.
            _ = try driver.endpoint("round-\(round)").startReader(client: 2)
        }
        let names = Dictionary(uniqueKeysWithValues: (0 ..< Int(MM_ENDPOINT_LIMIT))
            .map { ("e\($0)", "Endpoint \($0)") })
        try driver.configure(names)
        #expect(driver.objects(driver.plugIn, kAudioPlugInPropertyDeviceList).count == Int(MM_ENDPOINT_LIMIT) * 2)
        for id in names.keys {
            let endpoint = try driver.endpoint(id)
            try endpoint.startFeed(client: 1).write(at: 0) { _ in 0.5 }
            #expect(endpoint.startReader(client: 2).read(at: 0).allSatisfy { $0 == 0.5 })
        }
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

/// What anything on this Mac may ask of the driver.
extension DriverTests {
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
        let microphone = try #require(driver.device(microphoneUID("a")))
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
        #expect(driver.device(microphoneUID("a")) == nil)
        #expect(driver.device(microphoneUID("b")) != nil)
    }
}

func microphoneUID(_ id: String) -> String {
    "\(MM_MICROPHONE_UID_PREFIX)\(getuid()).\(id)"
}

func feedUID(_ id: String) -> String {
    "\(MM_FEED_UID_PREFIX)\(getuid()).\(id)"
}
