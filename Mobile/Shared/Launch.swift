import Foundation
import MixerRemote

/// `-demo busy -show source` opens a made-up mix on one screen, for pictures and tests. It works in every build, so a
/// test never finds itself on someone's real mixer.
enum Launch {
    static var demo: RemoteMix? {
        switch UserDefaults.standard.string(forKey: "demo") {
        case "busy": .busyDemo
        case "crowd": .crowdDemo
        case "crowdQuiet": quiet(.crowdDemo)
        case "empty": .emptyDemo
        case "stopped": quiet(.demo)
        case nil: nil
        default: .demo
        }
    }

    static var show: String? {
        UserDefaults.standard.string(forKey: "show")
    }

    private static func quiet(_ mix: RemoteMix) -> RemoteMix {
        var mix = mix
        mix.isMixing = false
        return mix
    }
}
