import Foundation
@testable import MacMeeter
import MixerEngine
@testable import MixerRemote
import Observation
import Testing

/// Time what remotes add, in a release build, with scripts/benchmark.sh.
@MainActor
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["BENCHMARK"] != nil))
struct RemoteBenchmarks {
    private func time(_ count: Int, _ body: () throws -> Void) rethrows -> [Double] {
        try (0 ..< count).map { _ in
            let start = ContinuousClock.now
            try body()
            return (ContinuousClock.now - start).milliseconds * 1000
        }
    }

    /// Everything the Mac does before it can tell whether a remote needs to know anything.
    @Test func look() throws {
        let rig = try BenchmarkRig(sources: 21)
        defer { rig.close() }
        report("remote-look-21-sources", time(1000) { _ = (RemoteMix(rig.model), RemoteOptions(rig.model)) }, "µs")
    }

    @Test func sendAndReceive() throws {
        let rig = try BenchmarkRig(sources: 21)
        defer { rig.close() }
        let message = MacMessage.mix(RemoteMix(rig.model), acknowledged: 0)
        try report("remote-encode-mix-21-sources", time(1000) { _ = try Frame(message).data }, "µs")
        guard case let .message(data) = try Frame(message) else { return }
        let store = MixerStore()
        try report("remote-receive-mix-21-sources", time(1000) {
            try store.receive(JSONDecoder().decode(MacMessage.self, from: data))
        }, "µs")
    }

    /// One step of a drag on a phone, without the drawing.
    @Test func dragStep() throws {
        let rig = try BenchmarkRig(sources: 21)
        defer { rig.close() }
        let store = MixerStore()
        store.send = { _ in }
        store.receive(.mix(RemoteMix(rig.model), acknowledged: 0))
        let key = try RemoteLevel.send(source: #require(store.mix?.sources.first?.id), output: "personal")
        let followed = store.level(key), place = rig.model.place
        var level = 0
        report("remote-drag-step-21-sources", time(2000) {
            level = level % 90 + 5
            store.perform(.setLevel(key, level), in: place)
            precondition(followed.value == level)
        }, "µs")
    }

    /// One remote level command landing on the Mac's model.
    @Test func macPerformLevel() throws {
        let rig = try BenchmarkRig(sources: 21)
        defer { rig.close() }
        let key = RemoteLevel.send(source: Source.app("benchmark.0").rawValue, output: "personal")
        let place = rig.model.place
        var level = 0
        report("mac-perform-level-21-sources", time(2000) {
            level = level % 90 + 5
            precondition(rig.model.perform(.setLevel(key, level), in: place) == nil)
        }, "µs")
    }

    @Test func meterFrame() {
        let mix = RemoteMix.busyDemo
        let store = MixerStore(demo: mix)
        store.onMeters = { _, _ in }
        report("remote-meter-frame", time(5000) {
            let frame = mix.demoMeters(at: 1)
            _ = Frame.meters(frame).data
            store.receive(frame)
        }, "µs")
    }

    /// Main-thread stall on the Mac when a remote asks for 15 app icons on first connection.
    @Test func remoteIcons() async {
        let bundleIDs = [
            "com.apple.finder", "com.apple.Safari", "com.apple.mail", "com.apple.iCal", "com.apple.Music",
            "com.apple.Notes", "com.apple.Terminal", "com.apple.Preview", "com.apple.Photos", "com.apple.MobileSMS",
            "com.apple.Maps", "com.apple.TextEdit", "com.apple.calculator", "com.apple.reminders",
            "com.apple.AddressBook"
        ]
        var times: [Double] = []
        for _ in 0 ..< 10 {
            RemoteIcons.resetCache()
            var received = 0
            let start = ContinuousClock.now
            for id in bundleIDs {
                RemoteIcons.load(for: id) { _ in received += 1 }
            }
            times.append((ContinuousClock.now - start).milliseconds)
            while received < bundleIDs.count {
                try? await Task.sleep(for: .milliseconds(2))
            }
        }
        report("remote-icons-15-main-thread", times, "ms")
    }

    /// Twenty-one SourceIcon views observing the store as all 21 icons arrive on first connection.
    @Test func receiveIcons() {
        let ids = (0 ..< 21).map { "benchmark.app.\($0)" }
        let payload = Data(repeating: 0xAB, count: 64)
        var redraws = 0
        report("remote-receive-21-icons", time(500) {
            let store = MixerStore()
            var dirty = Array(repeating: true, count: ids.count)
            @MainActor func observe(_ index: Int) {
                dirty[index] = false
                withObservationTracking {
                    _ = store.icon(for: ids[index]).data
                } onChange: {
                    MainActor.assumeIsolated {
                        redraws += 1
                        dirty[index] = true
                    }
                }
            }
            for index in ids.indices {
                observe(index)
            }
            for id in ids {
                store.receive(.icon(bundleID: id, payload))
                for index in ids.indices where dirty[index] {
                    observe(index)
                }
            }
        }, "µs")
        print("BENCHMARK remote-receive-21-icons-redraws: \(redraws / 500) per connection")
    }

    /// From a finger on the phone to the Mac's mix, and the answer, over this Mac's loopback.
    @Test func roundTrip() async throws {
        let rig = try BenchmarkRig(sources: 21)
        defer { rig.close() }
        let defaults = try #require(UserDefaults(suiteName: rig.suite))
        let control = RemoteControl(model: rig.model, defaults: defaults, isLocal: true)
        defer { control.shutDown() }
        control.pairing.start()
        try await wait { control.ports.pairing?.rawValue ?? 0 != 0 }
        let phone = PairingClient(deviceName: "iPhone")
        try phone.pair(at: .hostPort(host: "127.0.0.1", port: #require(control.ports.pairing)), name: "Mac")
        try await wait { if case .comparing = control.pairing.state { true } else { false } }
        control.pairing.allow()
        try await wait { if case .paired = phone.state { true } else { false } }
        guard case let .paired(mac) = phone.state else { return }
        try await wait { control.ports.control?.rawValue ?? 0 != 0 }
        let store = MixerStore()
        let client = RemoteClient(mac, store: store)
        try client.start(at: .hostPort(host: "127.0.0.1", port: #require(control.ports.control)))
        defer { client.stop() }
        try await wait { store.mix != nil }
        let key = RemoteLevel.output("personal")
        var times: [Double] = []
        for step in 0 ..< 300 {
            let start = ContinuousClock.now
            store.perform(.setLevel(key, step % 90 + 5), in: rig.model.place)
            while store.isWaiting {
                await Task.yield()
            }
            times.append((ContinuousClock.now - start).milliseconds)
        }
        report("remote-round-trip-21-sources", times, "ms")
    }
}

private extension RemoteBenchmarks {
    func time(_ count: Int, _ body: @MainActor () throws -> Void) rethrows -> [Double] {
        try (0 ..< count).map { _ in
            let start = ContinuousClock.now
            try body()
            return (ContinuousClock.now - start).milliseconds * 1000
        }
    }

    func wait(_ condition: () -> Bool) async throws {
        while !condition() {
            try await Task.sleep(for: .milliseconds(5))
        }
    }
}
