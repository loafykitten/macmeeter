import Foundation
@testable import MacMeeter
import MixerEngine
import MixerRemote
import Testing

/// Offer a made-up mixer to phones and simulators on this network, and let in any that ask, for as many seconds:
///
///     REMOTE_HOST=600 swift test --filter hostsAMixer
private let time = ProcessInfo.processInfo.environment["REMOTE_HOST"].flatMap(Double.init)

@MainActor
@Test(.enabled(if: time != nil))
func hostsAMixer() async throws {
    let suite = "MacMeeterTests.host"
    // Kept, so devices that paired once find it again next time.
    let defaults = try #require(UserDefaults(suiteName: suite))
    var profiles = Profiles.demo(hardware: .fixture)
    profiles.rename("Streaming")
    profiles.mix.customize(.personal, name: "Headphones", icon: .headphones)
    profiles.mix.add(.gameApp)
    profiles.mix.addDesktop()
    let store = ProfileStore(defaults: defaults, preview: nil)
    store.save(profiles)
    let model = MixerModel(store: store, demo: true, readHardware: { .fixture }, center: NotificationCenter())
    let control = RemoteControl(model: model, defaults: defaults)
    let end = ContinuousClock.now + .seconds(time ?? 0)
    var shown = ""
    while ContinuousClock.now < end {
        switch control.pairing {
        case nil, .paired: control.startPairing()
        case .comparing: control.allowPairing()
        case .waiting: break
        }
        let mix = model.profiles.mix
        let state = "devices \(control.devices.count), connected \(control.connected.count), "
            + "mixing \(model.isMixing), music \(mix.send(.music, .personal).level)%"
            + (mix.channels[.music]?.muted == true ? " muted" : "") + (control.problem.map { ", " + $0 } ?? "")
        if state != shown { FileHandle.standardError.write(Data(("HOST " + state + "\n").utf8)) }
        shown = state
        try await Task.sleep(for: .milliseconds(50))
    }
    control.shutDown()
}
