import CoreAudio
import Foundation

/// Interfaces can offer what the Mac plays as input channels, called loopback. Only the names of the channels tell them
/// from microphones, and an interface's own app can change which are which while it is connected.
package extension AudioHardwareDevice {
    /// What the device calls its input channels. An empty name means it doesn't say.
    var inputChannelNames: [String] {
        let count = ((try? inputStreamConfiguration) ?? []).reduce(0) { $0 + Int($1.mNumberChannels) }
        return (0 ..< count).map { channel in
            // They count from 1 here.
            var address = PropertyAddress(kAudioObjectPropertyElementName, scope: kAudioObjectPropertyScopeInput,
                                          element: AudioObjectPropertyElement(channel + 1))
            var name: Unmanaged<CFString>?
            var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
            guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, &name) == noErr else { return "" }
            return (name?.takeRetainedValue() as String? ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }
}

package extension [String] {
    /// Which of these channels carry the Mac's own sound.
    var loopbackChannels: [Int] {
        indices.filter { index in
            self[index].localizedCaseInsensitiveContains("loopback") ||
                self[index].localizedCaseInsensitiveContains("loop back")
        }
    }

    func carryLoopback(_ channels: InputChannels) -> Bool {
        loopbackChannels.contains { $0 == channels.left || $0 == channels.right }
    }
}
