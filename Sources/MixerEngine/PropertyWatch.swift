import CoreAudio
import Foundation

/// Passes on changes to one Core Audio property until it is cancelled or goes away.
///
/// Core Audio calls listeners from the thread that also announces new devices and taps, and sometimes waits for them.
/// If that wait lands on a queue that is busy opening a tap, each waits for the other and the tap never opens. So
/// listeners get a queue where nothing ever blocks, and only hand the news on.
package final class PropertyWatch {
    /// Removal matches by block identity. A plain Swift closure becomes a new block on every call, so keep this one.
    private typealias Listener = @convention(block) (UInt32, UnsafePointer<AudioObjectPropertyAddress>) -> Void

    private static let listeners = DispatchQueue(label: "MacMeeter.listeners", qos: .userInitiated)

    private let object: AudioObjectID
    private let address: AudioObjectPropertyAddress
    private var listener: Listener?

    /// `onChange` runs on `queue`, some time after the change. Nil if the object has no such property.
    package init?(_ object: AudioObjectID, _ address: AudioObjectPropertyAddress, queue: DispatchQueue,
                  onChange: @escaping () -> Void) {
        self.object = object
        self.address = address
        nonisolated(unsafe) let onChange = onChange
        let listener: Listener = { _, _ in queue.async { onChange() } }
        var address = address
        guard AudioObjectAddPropertyListenerBlock(object, &address, Self.listeners, listener) == noErr
        else { return nil }
        self.listener = listener
    }

    package func cancel() {
        guard let listener else { return }
        var address = address
        AudioObjectRemovePropertyListenerBlock(object, &address, Self.listeners, listener)
        self.listener = nil
    }

    deinit {
        cancel()
    }
}
