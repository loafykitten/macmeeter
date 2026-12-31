import AudioSimulation
import Foundation
@testable import MixerEngine
import Testing

/// Whatever happens to devices, apps, permission and the mix, a call hears a source only while it is sent there. Here
/// each source makes a sound only while it isn't, so the call has to stay silent.
///
///     FUZZ=20 swift test -c release -Xswiftc -enable-testing --filter 'nothingReaches|nothingEscapes'
@Test(arguments: 0 ..< 8)
func nothingReachesACallUninvited(group: Int) {
    for seed in 0 ..< 12 * rounds {
        let fuzz = EngineFuzz(seed: UInt64(group * 1_000_000 + seed))
        let leak = fuzz.run(steps: 60)
        #expect(leak == nil, "seed \(group * 1_000_000 + seed): \(leak ?? "")")
    }
}

/// How much longer than usual to look.
private let rounds = ProcessInfo.processInfo.environment["FUZZ"].flatMap { Int($0) } ?? 1

private final class EngineFuzz {
    private struct Mix {
        /// By source: its level on the call, nil if it isn't sent there, and whether the call excludes it.
        var sends: [String: Float?] = ["mic": 1, "music": 1]
        var excluded: Set<String> = []
        var isCallMuted = false
        var callExists = true

        func allows(_ source: String) -> Bool {
            callExists && !isCallMuted && !excluded.contains(source) && (sends[source].flatMap(\.self) ?? 0) > 0
        }

        var plan: RoutePlan {
            var call: [RoutePlan.Send] = []
            for (source, level) in sends.sorted(by: { $0.key < $1.key }) where !excluded.contains(source) {
                if let level { call.append(.init(source: source, gain: level)) }
            }
            let outputs = [output(desk, ["mic": 0.5, "music": 1, "chat": 1])] + (callExists ? [
                RoutePlan.Output(id: "call", destination: stream, gain: isCallMuted ? 0 : 1, excluded: excluded,
                                 sends: call)
            ] : [])
            return RoutePlan(sources: [input("mic"), app("music"), app("chat")], outputs: outputs)
        }
    }

    private let rig = Rig()
    private var random: SplitMix
    private var mix = Mix()
    /// When each source was allowed on the call, and when it wasn't.
    private var history: [String: [(since: Double, isAllowed: Bool)]] = [:]
    private var pending: RoutePlan?
    private var nextProcess: UInt32 = 100
    private var log: [String] = []

    init(seed: UInt64) {
        random = SplitMix(seed: seed)
    }

    private func upTo(_ most: Double) -> Double {
        random.next() * most
    }

    private func oneIn(_ count: Int) -> Bool {
        Int(upTo(Double(count))) == 0
    }

    /// As the app does it: limits at once, the rest when the engine gets to it.
    private func change(_ edit: (inout Mix) -> Void) {
        edit(&mix)
        for source in ["mic", "music"] where history[source]?.last?.isAllowed != mix.allows(source) {
            history[source, default: []].append((rig.mac.now, mix.allows(source)))
        }
        rig.engine.levels.limit(to: mix.plan)
        pending = mix.plan
    }

    private func applyPending() {
        guard let plan = pending else { return }
        pending = nil
        rig.engine.apply(plan)
    }

    private func editAnything() {
        let source = oneIn(2) ? "mic" : "music"
        let kind = Int(upTo(5))
        log.append("edit \(kind) \(source)")
        change { mix in
            switch kind {
            case 0: mix.sends[source] = .some((mix.sends[source].flatMap(\.self) ?? 0) > 0 ? 0 : 0.8)
            case 1: mix.sends[source] = .some(mix.sends[source].flatMap(\.self) == nil ? 1 : nil)
            case 2: mix.excluded.formSymmetricDifference([source])
            case 3: mix.isCallMuted.toggle()
            default: mix.callExists.toggle()
            }
        }
    }

    private func upset() {
        if oneIn(2) { upsetDevices() } else { upsetApps() }
        if oneIn(2) { rig.engine.refresh() }
    }

    private func upsetDevices() {
        let mac = rig.mac, kind = Int(upTo(5))
        log.append("device \(kind)")
        switch kind {
        case 0: mac.inputDevices["mic"] = mac.inputDevices["mic"] == nil ? .init(signal: { _, _ in 0 }) : nil
        case 1: mac.outputDevices[stream] = mac.outputDevices[stream] == nil ? .init(block: 256) : nil
        case 2: mac.outputDevices[desk] = mac.outputDevices[desk] == nil ? .init(drift: 35) : nil
        case 3: mac.freezeInputs()
        default: rig.engine.setBufferFrames(oneIn(2) ? 128 : 1024)
        }
    }

    private func upsetApps() {
        let mac = rig.mac, kind = Int(upTo(6))
        log.append("app \(kind)")
        switch kind {
        case 0: mac.apps = mac.apps.filter { $0.value.identity.bundleID != "music" }
        case 1: launch("music")
        case 2: launch("chat")
        case 3:
            mac.captureAllowed = mac.captureAllowed == false
            mac.captureWorks = mac.captureAllowed != false
        case 4: mac.stopHearing()
        default: rig.engine.reconnect("music")
        }
    }

    private func launch(_ name: String) {
        nextProcess += 1
        rig.mac.apps[nextProcess] = .init(name) { _, _ in 0 }
    }

    /// What happened before something was heard on the call, or nil if nothing was.
    func run(steps: Int) -> String? {
        rig.mac.captureAllowed = true
        rig.mac.soundAt = { [unowned self] name, time in
            // This one is always playing, and never on the call. It keeps the others company.
            guard let history = history[name] else { return 0.1 }
            return history.last { $0.since <= time }?.isAllowed == true ? 0 : 0.5
        }
        // Opening can take a while, and people don't wait.
        rig.mac.whileOpeningTap = { [unowned self] in
            guard oneIn(3) else { return }
            rig.mac.wait(upTo(0.1))
            if oneIn(2) { editAnything() }
            rig.mac.wait(upTo(0.1))
            if oneIn(3) { editAnything() }
        }
        change { _ in }
        // Not everyone starts out unmuted, or waits before touching anything.
        for _ in 0 ..< Int(upTo(4)) {
            editAnything()
        }
        applyPending()
        if oneIn(2) { rig.run(0.5) }
        for _ in 0 ..< steps {
            if oneIn(3) { upset() } else { editAnything() }
            if oneIn(4) { rig.mac.wait(upTo(0.02)) }
            applyPending()
            rig.run(oneIn(2) ? upTo(0.03) : upTo(0.4))
            let heard = max(peak(rig.mac.players[stream]?.left ?? []), rig.mac.closedPeaks[stream] ?? 0)
            if heard > 0.001 { return "\(heard) after " + log.suffix(6).joined(separator: ", ") }
            rig.mac.forget()
        }
        return nil
    }
}
