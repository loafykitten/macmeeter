import CoreAudio
import Foundation
import MixerKernel

/// Everything the engine needs from Core Audio. Tests replace it with devices on simulated clocks.
package protocol AudioBackend: AnyObject {
    /// Called on the engine's queue when an open device has changed and needs another look.
    var onChange: () -> Void { get set }
    /// Called on the engine's queue when a process starts or stops playing or recording. Only while `watchesProcesses`.
    var onProcessChange: () -> Void { get set }
    /// Called with that process before `onProcessChange`, on a thread that mustn't wait, even while the queue is busy.
    var onProcessChangeAtOnce: @Sendable (AudioObjectID) -> Void { get set }
    var watchesProcesses: Bool { get set }
    /// Frames per callback. Smaller is quicker to be heard and costs more CPU. Other apps keep their own size.
    var bufferFrames: Int { get set }
    /// False while the installed driver isn't the one this version works with.
    var canUseEndpoints: Bool { get set }

    var processes: [AudioProcess] { get }
    /// The audio server restarted, and what was known about processes no longer applies.
    func forgetProcesses()
    var microphoneAllowed: Bool { get }
    /// Whether macOS lets MacMeeter capture other apps, or nil if it won't say.
    var captureAllowed: Bool? { get }
    /// Processes that are recording from an endpoint's microphone right now, or that may be. Nil if macOS won't say.
    func listeners(to endpoint: String) -> Set<AudioObjectID>?
    func isConnected(_ destination: RoutePlan.Destination) -> Bool
    func isConnected(input uid: String) -> Bool

    /// Open a destination and start playing its mix. It starts empty, so silent.
    func openOutput(_ destination: RoutePlan.Destination) throws -> OutputUnit
    /// Fails unless these are still the channels that were picked. See `stillHave`.
    func openInput(uid: String, channels: InputChannels, layout: [String]) throws -> CaptureUnit
    /// Capture what these processes play. While a muting tap is open, they make no sound of their own.
    func openTap(on processes: Set<AudioObjectID>, muting: Bool) throws -> CaptureUnit

    /// Let audio run for a moment, so a fade can finish.
    func wait(_ seconds: Double)
    /// Seconds on a clock that keeps going up.
    var now: Double { get }
}

/// An audio client process, credited to the app the user would recognise.
package struct AudioProcess: Hashable {
    package let id: AudioObjectID
    package let app: AppIdentity
    package let isPlaying: Bool

    package init(id: AudioObjectID, app: AppIdentity, isPlaying: Bool) {
        self.id = id
        self.app = app
        self.isPlaying = isPlaying
    }
}

package struct AppIdentity: Hashable {
    package let bundleID: String
    package let name: String
    package let url: URL?
    /// False for a part of macOS or a tool that belongs to no app, such as whatever plays alert sounds. Only the
    /// desktop
    /// has those.
    package let isApp: Bool

    package init(bundleID: String, name: String, url: URL?, isApp: Bool = true) {
        self.bundleID = bundleID
        self.name = name
        self.url = url
        self.isApp = isApp
    }
}

package struct AudioFailure: LocalizedError, Equatable {
    package let message: String

    package init(_ message: String) {
        self.message = message
    }

    package var errorDescription: String? {
        message
    }
}

/// An open device and the kernel object its callback runs. Used from one thread at a time.
package class AudioUnit {
    /// False once the device has changed or failed in a way that needs it reopened.
    package var isHealthy: Bool {
        true
    }

    package init() {}

    /// Ask the device to call back with this many frames from now on. Best effort.
    package func setBufferFrames(_: Int) {}

    /// Stop the callback. The kernel object may be freed as soon as this returns.
    package func close() {}
}

package class OutputUnit: AudioUnit {
    package let mixer: OpaquePointer

    package init(mixer: OpaquePointer) {
        self.mixer = mixer
        super.init()
    }

    deinit {
        mm_output_free(mixer)
    }
}

package class CaptureUnit: AudioUnit {
    package let capture: OpaquePointer

    package init(capture: OpaquePointer) {
        self.capture = capture
        super.init()
    }

    deinit {
        mm_capture_free(capture)
    }
}
