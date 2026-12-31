import Foundation

/// What could be added or chosen on the Mac right now. Sent apart from the mix, because it is long and rarely changes.
public struct RemoteOptions: Codable, Equatable, Sendable {
    /// An app, a device or a microphone, by the name the user knows.
    public struct Choice: Codable, Equatable, Identifiable, Sendable {
        public let id: String
        public var name: String

        public init(id: String, name: String) {
            self.id = id
            self.name = name
        }
    }

    /// An input's channels, and the ones it uses. Nil if the user has to choose.
    public struct Channels: Codable, Equatable, Sendable {
        public var names: [String]
        public var picked: [Int]?
        /// Channels that carry the Mac's own sound.
        public var loopback: [Int]

        public init(names: [String], picked: [Int]?, loopback: [Int]) {
            self.names = names
            self.picked = picked
            self.loopback = loopback
        }
    }

    public var canAddDesktop = false
    /// Apps by bundle identifier.
    public var apps: [Choice] = []
    /// Devices nothing uses yet.
    public var inputs: [Choice] = []
    public var outputs: [Choice] = []
    public var canAddPhysicalOutput = false
    public var canAddVirtualOutput = false
    /// Whether a new microphone can be made, rather than only shared.
    public var canAddMicrophone = false
    /// Other profiles' microphones.
    public var sharedMicrophones: [Choice] = []
    public var suggestedMicrophoneName = ""
    /// Which device each physical output is.
    public var devices: [String: Choice] = [:]
    /// By source. Only inputs with something to choose.
    public var channels: [String: Channels] = [:]
    /// Symbols for inputs and outputs.
    public var symbols: [String] = []

    public init() {}
}
