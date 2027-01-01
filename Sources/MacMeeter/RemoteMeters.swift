import Foundation
import MixerEngine
import MixerRemote
import QuartzCore

extension RemoteControl {
    /// Read levels only while a remote shows them.
    func updateMeters() {
        let areWanted = remotes.values.contains(where: \.showsMeters)
        if !areWanted { (peaks, ticks) = (.init(), 0) }
        if let meters = model.meters {
            if areWanted, meters.onLevels == nil {
                meters.onLevels = { [weak self] in self?.collect($0) }
            } else if !areWanted, meters.onLevels != nil {
                meters.onLevels = nil
            }
        } else if areWanted, demoTimer == nil {
            let timer = Timer(timeInterval: 1 / 30, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.collectDemo() }
            }
            RunLoop.main.add(timer, forMode: .common)
            demoTimer = timer
        } else if !areWanted {
            demoTimer?.invalidate()
            demoTimer = nil
        }
    }

    /// Half as often as the window's meters, with the highest of both. Remotes smooth what is in between.
    private func collect(_ levels: MeterHub.Levels) {
        peaks.sources.merge(levels.sources, uniquingKeysWith: max)
        peaks.outputs.merge(levels.outputs, uniquingKeysWith: max)
        ticks += 1
        guard ticks.isMultiple(of: 2), let mix else { return }
        let bytes = mix.sources.map { MeterFrame.byte(for: peaks.sources[$0.id] ?? 0) }
            + mix.outputs.map { MeterFrame.byte(for: peaks.outputs[$0.id] ?? 0) }
        peaks = .init()
        let frame = Frame.meters(MeterFrame(layout: mix.meterLayout, levels: bytes))
        for remote in remotes.values where remote.showsMeters && remote.channel.unsent == 0 {
            remote.channel.send(frame)
        }
    }

    /// The demo has no engine to read, so make up the same levels its window does.
    private func collectDemo() {
        guard model.isMixing else { return collect(.init()) }
        let mix = model.profiles.mix
        let now = CACurrentMediaTime()
        var levels = MeterHub.Levels()
        for source in mix.sources where mix.unavailableReason(source) == nil && mix.channels[source]?.muted != true {
            levels.sources[source.rawValue] = Float(decibels: source.simulatedLevel(at: now))
        }
        for bus in mix.buses where mix.connected(bus) && !mix.busMix(bus).muted {
            let power = mix.sources.reduce(0.0) { $0 + pow($1.simulatedLevel(at: now) * mix.gain($1, bus), 2) }
            levels.outputs[bus.key] = Float(decibels: min(1, sqrt(power)))
        }
        collect(levels)
    }
}

private extension Float {
    /// The peak that lights this much of a meter.
    init(decibels position: Double) {
        self = position <= 0 ? 0 : Float(pow(10, (position - 1) * 3))
    }
}
