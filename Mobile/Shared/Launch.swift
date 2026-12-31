import Foundation
import MixerRemote

/// `-screen levels -mix busy` opens one screen with one mix, for screenshots.
enum Launch {
    static var screen: String? {
        UserDefaults.standard.string(forKey: "screen")
    }

    static var mix: RemoteMix {
        switch UserDefaults.standard.string(forKey: "mix") {
        case "busy": .busyDemo
        case "empty": .emptyDemo
        default: .demo
        }
    }
}
