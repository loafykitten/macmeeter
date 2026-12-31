import CoreAudio
import Foundation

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

/// A device's channel names, in order.
///
/// Interfaces can offer what the Mac plays as input channels, called loopback. Turning that on or off moves the
/// microphones along, on the same device and while it is in use. So a channel's number doesn't say what it is.
package extension [String] {
    var loopbackChannels: [Int] {
        indices.filter { index in
            self[index].localizedCaseInsensitiveContains("loopback") ||
                self[index].localizedCaseInsensitiveContains("loop back")
        }
    }

    func carryLoopback(_ channels: InputChannels) -> Bool {
        loopbackChannels.contains { $0 == channels.left || $0 == channels.right }
    }

    /// The names of the left and right channel, or nil if there are no such channels.
    func names(of channels: InputChannels) -> [String]? {
        guard indices.contains(channels.left), indices.contains(channels.right) else { return nil }
        return [self[channels.left], self[channels.right]]
    }

    /// Whether these are still the channels that were picked from `before`, when the device had those instead.
    ///
    /// A name of its own says which channel it is. Blanks, plain numbers and names used twice don't, so then nothing
    /// about the device may have changed.
    func stillHave(_ channels: InputChannels, pickedFrom before: [String]) -> Bool {
        guard let names = names(of: channels), names == before.names(of: channels) else { return false }
        return self == before || names.allSatisfy { name in
            !name.isEmpty && Int(name) == nil && [self, before].allSatisfy { $0.count { $0 == name } == 1 }
        }
    }
}
