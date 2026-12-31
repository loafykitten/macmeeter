import CoreAudio
import Foundation
import Synchronization
import Testing
import VirtualAudioDriver

/// Who may feed an endpoint, who may hear it, and what happens in between.
extension DriverTests {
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

    /// The server can read a microphone once for everyone, without saying for whom. So nobody else may start it.
    @Test func anotherUserCannotListen() throws {
        try driver.configure(["a": "One"])
        let endpoint = try driver.endpoint("a")
        let feed = try endpoint.startFeed(client: 1)
        let mine = endpoint.startReader(client: 2)
        let theirs = TestClient(driver: driver, device: endpoint.microphone, id: 3)
        // launchd belongs to root.
        theirs.add(process: 1, bundle: "com.example.reader")
        #expect(theirs.start() != noErr)
        feed.write(at: 0) { _ in 1 }
        #expect(mine.read(at: 0).allSatisfy { $0 == 1 })
        #expect(theirs.read(at: 0).allSatisfy { $0 == 0 })
        // Being refused doesn't count as having listened, so neither does stopping.
        theirs.stop()
        #expect(mine.read(at: 0).allSatisfy { $0 == 1 })
    }

    @Test func serverMayReadForEveryone() throws {
        try driver.configure(["a": "One", "b": "Two"])
        let endpoint = try driver.endpoint("a"), other = try driver.endpoint("b")
        let feed = try endpoint.startFeed(client: 1)
        _ = endpoint.startReader(client: 2)
        feed.write(at: 0) { _ in 1 }
        #expect(endpoint.server.read(at: 0).allSatisfy { $0 == 1 })
        #expect(other.server.read(at: 0).allSatisfy { $0 == 0 })
        feed.stop()
        let second = try endpoint.startFeed(client: 3)
        #expect(endpoint.server.read(at: 0).allSatisfy { $0 == 0 })
        second.write(at: 2048) { _ in 0.5 }
        #expect(endpoint.server.read(at: 2048).allSatisfy { $0 == 0.5 })
    }

    @Test func unidentifiedReadersCannotListen() throws {
        try driver.configure(["a": "One"])
        let endpoint = try driver.endpoint("a")
        let feed = try endpoint.startFeed(client: 1)
        // No such process, the server's own number, and a client the driver was never told about.
        let unknown = TestClient(driver: driver, device: endpoint.microphone, id: 2)
        unknown.add(process: 999_999, bundle: "com.example.reader")
        let nobody = TestClient(driver: driver, device: endpoint.microphone, id: 3)
        nobody.add(process: 0, bundle: "com.example.reader")
        let stranger = TestClient(driver: driver, device: endpoint.microphone, id: 77)
        // The same number belongs to a client of the other device.
        let borrowed = TestClient(driver: driver, device: endpoint.microphone, id: 1)
        feed.write(at: 0) { _ in 1 }
        // Streams have no clients.
        let stream = TestClient(driver: driver, device: endpoint.microphone + 1, id: 5)
        #expect(stream.register(process: getpid(), bundle: nil) != noErr)
        for reader in [unknown, nobody, stranger, borrowed] {
            #expect(reader.start() != noErr)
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

    @Test func repeatedWritesNeverChangeWhatWasPublished() throws {
        try driver.configure(["a": "One"])
        let endpoint = try driver.endpoint("a")
        let reader = endpoint.startReader(client: 2)
        let feed = try endpoint.startFeed(client: 1)
        feed.write(at: 0) { _ in 0.5 }
        // The same time again, and then one that overlaps the end.
        feed.write(at: 0) { _ in 1 }
        #expect(reader.read(at: 0).allSatisfy { $0 == 0.5 })
        feed.write(at: 256) { _ in 0.25 }
        let mixed = reader.read(at: 256)
        #expect(mixed[..<256].allSatisfy { $0 == 0.5 } && mixed[256...].allSatisfy { $0 == 0.25 })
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
        // Every app sees everyone's devices, so names they share say whose they are.
        try driver.configure(["a": "Virtual Mic"])
        try driver.configure(["a": "Virtual Mic", "b": "Theirs too"], as: other)
        #expect(driver.string(theirs, kAudioObjectPropertyName) == "Virtual Mic (root)")
        #expect(driver.string(mine.microphone, kAudioObjectPropertyName) == "Virtual Mic (\(NSUserName()))")
        #expect(FakeHost.shared.changes.contains { $0 == (mine.microphone, kAudioObjectPropertyName) })
        #expect(driver.published() == ["a": "Virtual Mic"])
        try driver.configure(["a": "Theirs", "b": "Theirs too"], as: other)
        #expect(driver.string(mine.microphone, kAudioObjectPropertyName) == "Virtual Mic")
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

    /// Many apps look at every device, whoever it belongs to, and none of them may keep its owner out.
    @Test func othersCannotFillTheTable() throws {
        try driver.configure(["a": "One"])
        let endpoint = try driver.endpoint("a")
        for id in 1000 ..< 1300 {
            // Another user's apps, and this user's other apps on the hidden feed.
            TestClient(driver: driver, device: endpoint.microphone, id: UInt32(id)).add(process: 1, bundle: nil)
            TestClient(driver: driver, device: endpoint.feed, id: UInt32(id)).add(process: getpid(), bundle: "other")
        }
        let feed = try endpoint.startFeed(client: 1)
        let reader = endpoint.startReader(client: 2)
        feed.write(at: 0) { _ in 1 }
        #expect(reader.read(at: 0).allSatisfy { $0 == 1 })
    }

    /// The timeline starts again once nobody is on it, so it has to be right about who is.
    @Test func onlyThoseWhoStartedCanStop() throws {
        try driver.configure(["a": "One"])
        let endpoint = try driver.endpoint("a")
        let reader = endpoint.startReader(client: 2)
        let seed = driver.zeroTime(endpoint.microphone).seed
        func isUntouched() throws -> Bool {
            // This would start a new timeline if nobody seemed to be listening.
            let feed = try endpoint.startFeed(client: 9)
            feed.write(at: 0) { _ in 1 }
            let isHeard = reader.read(at: 0).allSatisfy { $0 == 1 }
            feed.stop()
            return try isHeard && driver.isRunning(endpoint.microphone) &&
                driver.zeroTime(endpoint.microphone).seed == seed
        }
        #expect(try isUntouched())
        let theirs = TestClient(driver: driver, device: endpoint.microphone, id: 3)
        theirs.add(process: 1, bundle: nil)
        #expect(theirs.start() != noErr)
        theirs.stop(removing: false)
        #expect(try isUntouched())
        theirs.stop()
        theirs.stop(removing: false)
        #expect(try isUntouched())
        // One of the owner's that never started, and one that stops twice.
        let idle = TestClient(driver: driver, device: endpoint.microphone, id: 4)
        idle.add(process: getpid(), bundle: nil)
        idle.stop(removing: false)
        #expect(try isUntouched())
        let second = endpoint.startReader(client: 5)
        second.stop(removing: false)
        second.stop(removing: false)
        #expect(try isUntouched())
        reader.stop()
        #expect(try !driver.isRunning(endpoint.microphone))
        _ = endpoint.startReader(client: 6)
        #expect(driver.zeroTime(endpoint.microphone).seed != seed)
    }

    /// An app that crashes may leave without stopping.
    @Test func leavingCountsAsStopping() throws {
        try driver.configure(["a": "One"])
        let endpoint = try driver.endpoint("a")
        let reader = endpoint.startReader(client: 2)
        #expect(reader.start() == noErr)
        let feed = try endpoint.startFeed(client: 1)
        feed.write(at: 0) { _ in 1 }
        feed.leave()
        #expect(try !driver.isRunning(endpoint.feed) && driver.isRunning(endpoint.microphone))
        // Neither a late write nor the lost feed's place is in the way of the next.
        feed.write(at: 512) { _ in 1 }
        let next = try endpoint.startFeed(client: 3)
        #expect(reader.read(at: 512).allSatisfy { $0 == 0 })
        next.write(at: 2048) { _ in 0.5 }
        #expect(reader.read(at: 2048).allSatisfy { $0 == 0.5 })
        next.leave()
        reader.leave()
        #expect(try !driver.isRunning(endpoint.microphone))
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
        // One that is known already doesn't need another place.
        #expect(TestClient(driver: driver, device: endpoint.microphone, id: 7).register(process: getpid(), bundle: nil)
            == noErr)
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
}
