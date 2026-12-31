import AudioSimulation
import CoreAudio
@testable import MixerEngine
import MixerKernel

let desk = RoutePlan.Destination.device(uid: "desk")
let room = RoutePlan.Destination.device(uid: "room")
let headset = RoutePlan.Destination.device(uid: "headset")
let stream = RoutePlan.Destination.endpoint(id: "stream")

func app(_ id: String, everyCopy: Bool = false) -> RoutePlan.Source {
    RoutePlan.Source(id: id, kind: .app(bundleID: id, everyCopy: everyCopy))
}

/// An app with a source of its own, called what MacMeeter calls it.
func ownApp(_ bundleID: String) -> RoutePlan.Source {
    RoutePlan.Source(id: RoutePlan.appID(bundleID), kind: .app(bundleID: bundleID, everyCopy: false))
}

let desktop = RoutePlan.Source(id: "desktop", kind: .desktop)

func input(_ id: String, _ channels: InputChannels = .mono(0)) -> RoutePlan.Source {
    // As many unnamed channels as the simulated devices have.
    let layout = Array(repeating: "", count: id == "line" ? 8 : 1)
    return RoutePlan.Source(id: id, kind: .input(uid: id, channels: channels, layout: layout))
}

func output(_ destination: RoutePlan.Destination, gain: Float = 1, _ sends: [String: Float]) -> RoutePlan
    .Output {
    RoutePlan.Output(id: "\(destination)", destination: destination, gain: gain,
                     sends: sends.sorted { $0.key < $1.key }.map { RoutePlan.Send(source: $0.key, gain: $0.value) })
}

struct Rig {
    let mac = SimulatedMac()
    let engine: MixerEngine

    init() {
        engine = MixerEngine(backend: mac)
        mac.onProcessChangeAtOnce = { [levels = engine.levels] in levels.suspect($0) }
        mac.outputDevices = [desk: .init(drift: 35), room: .init(rate: 44100, drift: -50, block: 441),
                             headset: .init(rate: 96000, drift: 80, block: 1024), stream: .init(block: 256)]
        mac.inputDevices = ["mic": .init(drift: 20, signal: tone(400, 0.5)),
                            "line": .init(rate: 96000, channels: 8) { time, channel in
                                channel == 5 ? tone(600, 0.5)(time, 0) : 0.9
                            }]
        mac.apps = [10: .init("music", signal: tone(1000, 0.5)), 20: .init("chat", signal: tone(1500, 0.5))]
    }

    /// Run as the live engine does, ticking as often as it asks.
    func run(_ seconds: Double) {
        let end = mac.now + seconds
        while mac.now < end - 1e-9 {
            mac.wait(min(engine.tickInterval, end - mac.now))
            engine.tick()
        }
    }

    /// The level of a tone in the last second of an output.
    func level(_ destination: RoutePlan.Destination, _ frequency: Double) -> Double {
        guard let player = mac.players[destination] else { return 0 }
        return measure(player.left.suffix(Int(player.nominalRate)), frequency: frequency, rate: player.actualRate)
            .amplitude
    }

    func hears(_ destination: RoutePlan.Destination, _ frequency: Double, at expected: Double) -> Bool {
        abs(level(destination, frequency) - expected) < 0.002
    }
}
