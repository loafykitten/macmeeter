import MixerRemote
import Observation

/// What the app shows and changes. In a design draft nothing is connected, so every change just happens here.
@Observable
final class MixerStore {
    var mix: RemoteMix

    init(_ mix: RemoteMix = .demo) {
        self.mix = mix
    }

    func setLevel(_ level: Int, from source: String, to output: String) {
        change(source) { $0.sends[output, default: RemoteSend()].level = min(100, max(0, level)) }
    }

    func setOn(_ isOn: Bool, from source: String, to output: String) {
        change(source) { $0.sends[output, default: RemoteSend()].isOn = isOn }
    }

    func setMuted(_ isMuted: Bool, source: String) {
        change(source) { $0.isMuted = isMuted }
    }

    func setLevel(_ level: Int, output: String) {
        change(output: output) { $0.level = min(100, max(0, level)) }
    }

    func setMuted(_ isMuted: Bool, output: String) {
        change(output: output) { $0.isMuted = isMuted }
    }

    private func change(_ source: String, _ edit: (inout RemoteSource) -> Void) {
        guard let index = mix.sources.firstIndex(where: { $0.id == source }) else { return }
        edit(&mix.sources[index])
    }

    private func change(output: String, _ edit: (inout RemoteOutput) -> Void) {
        guard let index = mix.outputs.firstIndex(where: { $0.id == output }) else { return }
        edit(&mix.outputs[index])
    }
}
