import CoreAudio
import Foundation
import Synchronization

/// Passes on changes to one Core Audio property until it is cancelled or goes away.
///
/// Core Audio calls listeners from the thread that also announces new devices and taps. If a listener waits for a queue
/// that is busy opening a tap, each waits for the other and the tap never opens. So listeners only hand the news on.
///
/// This uses the C callback, because a listener block can't be removed from Swift: each call wraps it in a new block,
/// so the one to remove is never found, though Core Audio reports success.
package final class PropertyWatch {
    private struct Listener: @unchecked Sendable {
        let queue: DispatchQueue
        let atOnce: @Sendable () -> Void
        let onChange: () -> Void
    }

    /// By number, so a callback that arrives late finds nothing instead of freed memory.
    private static let listeners = Mutex<(last: Int, active: [Int: Listener])>((0, [:]))

    private static let callback: AudioObjectPropertyListenerProc = { _, _, _, client in
        let number = Int(bitPattern: client)
        guard let listener = listener(number) else { return noErr }
        listener.atOnce()
        listener.queue.async { PropertyWatch.listener(number)?.onChange() }
        return noErr
    }

    private static func listener(_ number: Int) -> Listener? {
        listeners.withLock { $0.active[number] }
    }

    private let object: AudioObjectID
    private let address: AudioObjectPropertyAddress
    private let number: Int

    /// `onChange` runs on `queue`, some time after the change. `atOnce` runs before that, on Core Audio's own thread,
    /// so it must never wait. Nil if the object has no such property.
    package init?(_ object: AudioObjectID, _ address: AudioObjectPropertyAddress, queue: DispatchQueue,
                  atOnce: @escaping @Sendable () -> Void = {}, onChange: @escaping () -> Void) {
        self.object = object
        self.address = address
        let listener = Listener(queue: queue, atOnce: atOnce, onChange: onChange)
        number = Self.listeners.withLock { listeners in
            listeners.last += 1
            listeners.active[listeners.last] = listener
            return listeners.last
        }
        var address = address
        guard AudioObjectAddPropertyListener(object, &address, Self.callback, client) == noErr else {
            Self.forget(number)
            return nil
        }
    }

    /// Nothing more arrives once this returns, if it is called on the watch's queue.
    package func cancel() {
        guard Self.forget(number) else { return }
        var address = address
        AudioObjectRemovePropertyListener(object, &address, Self.callback, client)
    }

    deinit {
        cancel()
    }

    private var client: UnsafeMutableRawPointer? {
        UnsafeMutableRawPointer(bitPattern: number)
    }

    @discardableResult
    private static func forget(_ number: Int) -> Bool {
        // Let go of what it holds after the lock, because that can run anything.
        let listener = listeners.withLock { $0.active.removeValue(forKey: number) }
        return listener != nil
    }
}

/// Tells when any of a set of processes starts or stops playing or recording, or does so on another device.
final class ProcessWatch {
    private let queue: DispatchQueue
    private let atOnce: @Sendable (AudioObjectID) -> Void
    private let onChange: () -> Void
    private var watches: [AudioObjectID: PropertyWatch] = [:]

    /// Both as for `PropertyWatch`.
    init(_ queue: DispatchQueue, atOnce: @escaping @Sendable (AudioObjectID) -> Void,
         onChange: @escaping () -> Void) {
        self.queue = queue
        self.atOnce = atOnce
        self.onChange = onChange
    }

    /// Watch these from now on, and no others.
    func follow(_ processes: [AudioProcess]) {
        let old = watches
        watches = [:]
        let anything = AudioObjectPropertyAddress(
            mSelector: kAudioObjectPropertySelectorWildcard,
            mScope: kAudioObjectPropertyScopeWildcard,
            mElement: kAudioObjectPropertyElementWildcard
        )
        for id in processes.map(\.id) {
            watches[id] = old[id] ??
                PropertyWatch(id, anything, queue: queue, atOnce: { [atOnce] in atOnce(id) }, onChange: onChange)
        }
    }
}
