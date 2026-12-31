import Foundation
@testable import MacMeeter
import MixerEngine
@testable import MixerRemote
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

    private func wait(_ condition: () -> Bool) async throws {
        while !condition() {
            try await Task.sleep(for: .milliseconds(5))
        }
    }
}
