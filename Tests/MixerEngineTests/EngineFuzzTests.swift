import AudioSimulation
import Foundation
@testable import MixerEngine
import Testing

/// Whatever happens to devices, apps, permission and the mix, a call hears a source only while it is sent there. Here
/// each source makes a sound only while it isn't, so the call has to stay silent.
///
///     FUZZ=20 swift test -c release -Xswiftc -enable-testing --filter 'nothingReaches|nothingEscapes|appsAreAlways'
@Test(arguments: 0 ..< 8)
func nothingReachesACallUninvited(group: Int) {
    for seed in 0 ..< 12 * rounds {
        let fuzz = EngineFuzz(seed: UInt64(group * 1_000_000 + seed))
        let leak = fuzz.run(steps: 60)
        #expect(leak == nil, "seed \(group * 1_000_000 + seed): \(leak ?? "")")
    }
}

/// An added app is in the mix or plays as usual: never heard twice, and silent for no longer than it takes to notice
/// that a tap doesn't work.
@Test(arguments: 0 ..< 8)
func appsAreAlwaysHeardOnce(group: Int) {
    for seed in 0 ..< 4 * rounds {
        let fuzz = AppFuzz(seed: UInt64(group * 1_000_000 + seed))
        let problem = fuzz.run(steps: 12)
        #expect(problem == nil, "seed \(group * 1_000_000 + seed): \(problem ?? "")")
    }
}

private final class AppFuzz {
    private let rig = Rig()
    private var random: SplitMix
    private var nextProcess: UInt32 = 100
    private var log: [String] = []
    /// Each process has a tone of its own, so that how loud that is says how often it is heard.
    private var tones: [UInt32: Double] = [10: 1000, 11: 700, 20: 1500]
    /// In every other run, apps move in and out of the desktop.
    private let hasDesktop: Bool
    private var own: Set<String> = ["music", "chat"]

    init(seed: UInt64) {
        random = SplitMix(seed: seed)
        hasDesktop = seed % 2 == 1
        // One of the apps has a helper. Together they stay under the limiter.
        rig.mac.apps = [10: .init("music", signal: tone(1000, 0.3)), 11: .init("music", signal: tone(700, 0.3)),
                        20: .init("chat", signal: tone(1500, 0.3))]
    }

    private func oneIn(_ count: Int) -> Bool {
        Int(random.next() * Double(count)) == 0
    }

    private func upsetTaps(_ kind: Int) {
        switch kind {
        case 0: rig.mac.failing.formSymmetricDifference(["tap"])
        case 1: rig.mac.breakTaps()
        case 2: rig.mac.freezeTaps()
        case 3: rig.mac.newTapsAreFrozen.toggle()
        default: rig.engine.reconnect(hasDesktop && oneIn(3) ? "desktop" : RoutePlan.appID(oneIn(2) ? "music" : "chat"))
        }
    }

    private var plan: RoutePlan {
        let sources = own.sorted().map(ownApp) + (hasDesktop ? [desktop] : [])
        return RoutePlan(sources: sources, outputs: [
            output(desk, Dictionary(uniqueKeysWithValues: sources.map { ($0.id, 1) })),
            output(stream, own.contains("chat") ? [RoutePlan.appID("chat"): 1] : [:])
        ])
    }

    private func upsetTheRest(_ kind: Int) {
        let mac = rig.mac
        switch kind {
        case 5:
            mac.captureAllowed = mac.captureAllowed == false
            mac.captureWorks = mac.captureAllowed != false
        case 6, 7:
            // Relaunched, or a helper was.
            let old: UInt32 = mac.apps.keys.sorted()[Int(random.next() * 3)]
            nextProcess += 1
            mac.apps[nextProcess] = mac.apps.removeValue(forKey: old)
            tones[nextProcess] = tones[old]
        case 8: mac.outputDevices[stream] = mac.outputDevices[stream] == nil ? .init(block: 256) : nil
        case 9: rig.engine.setBufferFrames(oneIn(2) ? 128 : 1024)
        default:
            own.formSymmetricDifference([oneIn(2) ? "music" : "chat"])
            rig.engine.levels.limit(to: plan)
            rig.engine.apply(plan)
        }
    }

    /// How each app was heard in the last second, unless it was handed over meanwhile.
    private func listen() -> (silent: [String], twice: [String]) {
        let before = Set(rig.mac.apps.keys.filter(rig.mac.playsDirectly))
        rig.run(1.2)
        var silent: [String] = [], twice: [String] = []
        for (process, playing) in rig.mac.apps where before.contains(process) == rig.mac.playsDirectly(process) {
            let mixed = rig.level(desk, tones[process] ?? 0)
            let name = "\(playing.identity.bundleID) \(tones[process] ?? 0)"
            if before.contains(process), mixed > 0.01 { twice.append(name) }
            if !before.contains(process), abs(mixed - 0.3) > 0.01 { silent.append(name) }
        }
        return (silent, twice)
    }

    /// What happened before an app was lost or heard twice, or nil if none was.
    func run(steps: Int) -> String? {
        rig.mac.captureAllowed = true
        // Some devices take their time, and a permission prompt waits for someone to answer.
        rig.mac.whileOpeningTap = { [unowned self] in
            if oneIn(6) { rig.mac.wait(random.next() * 5) }
        }
        rig.engine.apply(plan)
        for _ in 0 ..< steps {
            let kind = Int(random.next() * (hasDesktop ? 13 : 10))
            log.append("\(kind)")
            if kind < 5 { upsetTaps(kind) } else { upsetTheRest(kind) }
            rig.run(random.next() * 6)
            let first = listen()
            if !first.twice.isEmpty { return "\(first.twice) twice after \(log.joined(separator: " "))" }
            guard !first.silent.isEmpty else { continue }
            rig.run(3)
            let silent = listen().silent.filter(first.silent.contains)
            if !silent.isEmpty { return "\(silent) silent after \(log.joined(separator: " "))" }
        }
        return nil
    }
}

/// How much longer than usual to look.
private let rounds = ProcessInfo.processInfo.environment["FUZZ"].flatMap { Int($0) } ?? 1

private final class EngineFuzz {
    private struct Mix {
        /// By source: its level on the call, nil if it isn't sent there, and whether the call excludes it.
        var sends: [String: Float?] = ["mic": 1, "app:music": 1]
        var excluded: Set<String> = []
        var isCallMuted = false
        var callExists = true
        var hasDesktop = false
        /// Apps with a source of their own. The others are part of the desktop, or not mixed.
        var own: Set<String> = ["music"]
        /// Whether one of them is on the call itself.
        var gameIsListening = false

        /// Whether the call may hear a sound from the microphone or one of the apps.
        func allows(_ sound: String) -> Bool {
            let id = sound == "mic" ? sound : RoutePlan.appID(sound)
            let isPartOfDesktop = sound != "mic" && !own.contains(sound)
            if isPartOfDesktop, !hasDesktop || (sound == "game" && gameIsListening) { return false }
            let source = isPartOfDesktop ? "desktop" : id
            return callExists && !isCallMuted && excluded.isDisjoint(with: [source, id]) &&
                (sends[source].flatMap(\.self) ?? 0) > 0
        }

        var plan: RoutePlan {
            var call: [RoutePlan.Send] = []
            let sources = [input("mic"), ownApp("chat")] + own.sorted().map(ownApp) + (hasDesktop ? [desktop] : [])
            let ids = Set(sources.map(\.id))
            for (source, level) in sends.sorted(by: { $0.key < $1.key })
                where ids.contains(source) && !excluded.contains(source) {
                if let level { call.append(.init(source: source, gain: level)) }
            }
            var levels: [String: Float] = ["mic": 0.5]
            for source in ids where source != "mic" {
                levels[source] = 1
            }
            let outputs = [output(desk, levels)] + (callExists ? [
                RoutePlan.Output(id: "call", destination: stream, gain: isCallMuted ? 0 : 1, excluded: excluded,
                                 sends: call)
            ] : [])
            return RoutePlan(sources: sources, outputs: outputs)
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
        guard seed % 2 == 1 else { return }
        // Every other run has a desktop as well.
        mix.hasDesktop = true
        mix.sends["desktop"] = 1
        mix.sends["app:game"] = 1
        rig.mac.apps[30] = .init("game") { _, _ in 0 }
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
        record()
        rig.engine.levels.limit(to: mix.plan)
        pending = mix.plan
    }

    private func record() {
        for sound in ["mic", "music", "game"] where history[sound]?.last?.isAllowed != mix.allows(sound) {
            history[sound, default: []].append((rig.mac.now, mix.allows(sound)))
        }
    }

    private func applyPending() {
        guard let plan = pending else { return }
        pending = nil
        rig.engine.apply(plan)
    }

    private func editAnything() {
        let app = mix.hasDesktop && oneIn(2) ? "game" : "music"
        let source = mix.hasDesktop && oneIn(2) ? "desktop" : oneIn(2) ? "mic" : RoutePlan.appID(app)
        let kind = Int(upTo(mix.hasDesktop ? 6 : 5))
        log.append("edit \(kind) \(source)")
        change { mix in
            switch kind {
            case 0: mix.sends[source] = .some((mix.sends[source].flatMap(\.self) ?? 0) > 0 ? 0 : 0.8)
            case 1: mix.sends[source] = .some(mix.sends[source].flatMap(\.self) == nil ? 1 : nil)
            case 2: mix.excluded.formSymmetricDifference([source])
            case 3: mix.isCallMuted.toggle()
            case 4: mix.callExists.toggle()
            default: mix.own.formSymmetricDifference([app])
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
        let mac = rig.mac, kind = Int(upTo(mix.hasDesktop ? 9 : 6))
        log.append("app \(kind)")
        switch kind {
        case 0: mac.apps = mac.apps.filter { $0.value.identity.bundleID != "music" }
        case 1: launch("music")
        case 2: launch("chat")
        case 3:
            mac.captureAllowed = mac.captureAllowed == false
            mac.captureWorks = mac.captureAllowed != false
        case 4: mac.stopHearing()
        case 5: rig.engine.reconnect(mix.hasDesktop && oneIn(2) ? "desktop" : "app:music")
        case 6: launch("game")
        case 7: mac.apps = mac.apps.filter { $0.value.identity.bundleID != "game" }
        default: joinOrLeaveCall()
        }
    }

    private func launch(_ name: String) {
        nextProcess += 1
        let app = SimulatedMac.App(name) { _, _ in 0 }
        if name == "game", mix.gameIsListening { app.listensTo = "stream" }
        rig.mac.apps[nextProcess] = app
    }

    /// The app may be on the call until macOS says that it records, but no longer, however busy the engine is.
    private func joinOrLeaveCall() {
        let endpoint = mix.gameIsListening ? nil : "stream"
        if endpoint == nil { change { $0.gameIsListening = false } }
        for (process, app) in rig.mac.apps where app.identity.bundleID == "game" {
            rig.mac.record(process, from: endpoint)
        }
        if endpoint != nil {
            mix.gameIsListening = true
            record()
        }
        if oneIn(2) { rig.mac.wait(upTo(0.1)) }
        rig.engine.somethingChanged()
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
