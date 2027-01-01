import Foundation

// Made-up mixes, for previews, tests and looking around without a Mac.

public extension RemoteMix {
    /// The mix in the README's pictures.
    static let demo: Self = {
        let streaming = RemoteProfile(id: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!, name: "Streaming")
        return Self(
            isMixing: true,
            profiles: [
                streaming,
                RemoteProfile(id: UUID(uuidString: "00000000-0000-0000-0000-000000000002")!, name: "Work calls"),
                RemoteProfile(id: UUID(uuidString: "00000000-0000-0000-0000-000000000003")!, name: "Late night")
            ],
            profile: streaming.id,
            sources: [
                .demoApp("music", "Music", "music.note", ["personal": 65, "room": 45, "mic": 35]),
                .demoApp("chat", "Voice Chat", "bubble.left.and.bubble.right.fill", ["personal": 90]),
                .demoApp("game", "Game", "gamecontroller.fill", ["personal": 70, "mic": 60]),
                RemoteSource(id: "desktop", kind: .desktop, name: "Desktop audio", detail: "Everything else",
                             symbol: "macwindow.on.rectangle", sends: ["personal": RemoteSend(isOn: true, level: 40)]),
                RemoteSource(id: "input:mic", kind: .input, name: "Microphone", detail: "Studio USB Interface",
                             symbol: "mic.fill", sends: ["mic": RemoteSend(isOn: true, level: 85)])
            ],
            outputs: [
                RemoteOutput(
                    id: "personal",
                    device: "headphones",
                    name: "Headphones",
                    symbol: "headphones",
                    tint: .teal,
                    level: 85
                ),
                RemoteOutput(
                    id: "room",
                    device: "speakers",
                    name: "Desk Speakers",
                    detail: "LG UltraFine",
                    symbol: "hifispeaker.fill",
                    tint: .indigo,
                    level: 60
                ),
                RemoteOutput(id: "mic", name: "Stream Mic", symbol: "mic.fill", tint: .amber, isVirtual: true,
                             level: 90)
            ],
            footnote: "Every app joins this mix at its first sound."
        )
    }()

    /// As full as a mixer sensibly gets, with something wrong nearly everywhere.
    static let busyDemo: Self = {
        var mix = demo
        mix.sources[1].isMuted = true
        mix.sources[2].status = "2 copies open"
        mix.sources[2].isAvailable = false
        mix.sources.insert(contentsOf: [
            .demoApp("browser", "Browser", "globe", ["personal": 40, "third": 100], status: "Waiting for sound"),
            .demoApp("player", "Media Player", "play.fill", ["room": 80], status: "Not running", isAvailable: false),
            .demoApp("notes", "Interview Recorder Professional", "waveform", ["personal": 0, "mic": 100])
        ], at: 3)
        mix.sources.append(RemoteSource(
            id: "input:guitar", kind: .input, name: "Guitar", detail: "Studio USB Interface", symbol: "guitars.fill",
            status: "Disconnected", isAvailable: false, sends: ["personal": RemoteSend(isOn: true, level: 55)]
        ))
        mix.outputs[1].isMuted = true
        mix.outputs.insert(RemoteOutput(id: "third", name: "Living Room TV", symbol: "display", tint: .blue, level: 75,
                                        isConnected: false, status: "Disconnected"), at: 2)
        mix.outputs.append(RemoteOutput(id: "mic2", name: "Interview Mic", symbol: "mic.fill", tint: .pink,
                                        isVirtual: true, level: 100, excluded: ["app:chat"]))
        mix.notices = [
            RemoteNotice(id: "copies", text: "2 copies of Game are open, so neither is mixed.",
                         actions: ["Mix them all"]),
            RemoteNotice(id: "moved", text: "Another “Living Room TV” is connected. Play Living Room TV on it?",
                         isWarning: false, actions: ["Use for output"])
        ]
        return mix
    }()

    /// A new profile, before anything is added.
    static let emptyDemo: Self = {
        var mix = demo
        mix.sources = []
        mix.outputs.removeAll { $0.id == "room" }
        mix.footnote = "Your Mac plays as usual until you add something."
        return mix
    }()

    /// Twenty-one active sources across five outputs, for stress-testing large mixes.
    static let crowdDemo: Self = {
        var mix = busyDemo
        for index in mix.outputs.indices {
            mix.outputs[index].isMuted = false
            mix.outputs[index].isConnected = true
            mix.outputs[index].status = nil
        }
        for index in mix.sources.indices {
            mix.sources[index].isMuted = false
            mix.sources[index].isAvailable = true
            mix.sources[index].status = nil
        }
        let extra = 21 - mix.sources.count
        for index in 1 ... max(1, extra) {
            mix.sources.append(.demoApp(
                "extra\(index)", "App \(index)", "app.fill",
                ["personal": 50 + index % 40, "room": 40 + index % 30, "mic": 60]
            ))
        }
        return mix
    }()
}

extension RemoteOptions {
    static let demo: Self = {
        var options = Self()
        options.apps = [Choice(id: "demo.browser", name: "Browser"), Choice(id: "demo.player", name: "Media Player")]
        options.inputs = [Choice(id: "guitar", name: "Guitar")]
        options.outputs = [Choice(id: "tv", name: "Living Room TV")]
        options.canAddPhysicalOutput = true
        options.canAddVirtualOutput = true
        options.canAddMicrophone = true
        options.suggestedMicrophoneName = "Virtual Mic 2"
        options.devices = ["personal": Choice(id: "headphones", name: "Headphones"),
                           "room": Choice(id: "speakers", name: "LG UltraFine")]
        options.channels = ["input:mic": Channels(names: ["Mic 1", "Mic 2", "Loopback L", "Loopback R"], picked: [0],
                                                  loopback: [2, 3])]
        options.symbols = ["mic.fill", "headphones", "hifispeaker.fill", "cable.connector", "guitars.fill", "pianokeys",
                           "music.note", "waveform", "gamecontroller.fill", "video.fill", "radio.fill", "opticaldisc",
                           "phone.fill", "laptopcomputer", "display", "slider.horizontal.3"]
        return options
    }()
}

private extension RemoteSource {
    static func demoApp(_ id: String, _ name: String, _ symbol: String, _ levels: [String: Int],
                        status: String? = nil, isAvailable: Bool = true) -> Self {
        Self(id: "app:" + id, kind: .app(bundleID: "demo." + id), name: name, symbol: symbol, status: status,
             isAvailable: isAvailable, sends: levels.mapValues { RemoteSend(isOn: true, level: $0) })
    }
}

public extension RemoteSource {
    /// A made-up level from 0 to 1, before any send.
    func demoLevel(at time: Double) -> Double {
        guard isAvailable, status == nil else { return 0 }
        let seed = Double(id.utf8.reduce(0) { $0 + Int($1) } % 11) + 1
        let phase = time * (1.3 + seed * 0.2) + seed * 6.4
        return 0.53 + 0.16 * sin(phase * 1.5) + 0.09 * cos(4.1 * phase) + 0.07 * sin(7.8 * phase)
    }
}

public extension RemoteMix {
    /// A made-up level from 0 to 1, after the output's own level.
    func demoLevel(of output: RemoteOutput, at time: Double) -> Double {
        guard output.isConnected, !output.isMuted else { return 0 }
        let power = sources.reduce(0.0) { total, source in
            let send = source.send(to: output.id)
            guard send.isOn, !source.isMuted, !output.excluded.contains(source.id) else { return total }
            let sample = source.demoLevel(at: time) * Double(send.level * output.level) / 10000
            return total + sample * sample
        }
        return min(1, sqrt(power))
    }
}

public extension RemoteMix {
    /// Made-up levels for everything in this mix.
    func demoMeters(at time: Double) -> MeterFrame {
        let levels = sources.map { isMixing ? $0.demoLevel(at: time) : 0 }
            + outputs.map { isMixing ? demoLevel(of: $0, at: time) : 0 }
        return MeterFrame(layout: meterLayout, positions: levels)
    }
}
