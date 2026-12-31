import Foundation
import MixerRemote

#if DEBUG
    /// `-demo busy -show source` opens a made-up mix on one screen, for pictures.
    enum Launch {
        static var demo: RemoteMix? {
            switch UserDefaults.standard.string(forKey: "demo") {
            case "busy": .busyDemo
            case "empty": .emptyDemo
            case "stopped": stopped
            case nil: nil
            default: .demo
            }
        }

        static var show: String? {
            UserDefaults.standard.string(forKey: "show")
        }

        private static var stopped: RemoteMix {
            var mix = RemoteMix.demo
            mix.isMixing = false
            return mix
        }
    }
#endif
