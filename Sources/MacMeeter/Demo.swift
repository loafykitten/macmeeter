import Foundation

// The demo runs in previews, in tests, and with `--demo`. It never opens a device or captures anything.

extension Session {
    mutating func toggleConnection(_ bus: Bus) {
        if disconnected.remove(bus) == nil { disconnected.insert(bus) }
    }

    mutating func toggleRunning(_ source: Source) {
        if stopped.remove(source) == nil { stopped.insert(source) }
    }
}

extension AppInfo {
    static let music = Self(bundleID: "demo.music", name: "Music")
    static let chat = Self(bundleID: "demo.chat", name: "Voice Chat")
    static let browser = Self(bundleID: "demo.browser", name: "Browser")
    static let player = Self(bundleID: "demo.player", name: "Media Player")
    static let gameApp = Self(bundleID: "demo.game", name: "Game")
    static let demo: [Self] = [.music, .chat, .browser, .player, .gameApp]
}

extension Source {
    static let music = app(AppInfo.music.bundleID)
    static let chat = app(AppInfo.chat.bundleID)
    static let browser = app(AppInfo.browser.bundleID)
    static let player = app(AppInfo.player.bundleID)
    static let gameApp = app(AppInfo.gameApp.bundleID)

    func simulatedLevel(at time: Double) -> Double {
        let seed = Double(rawValue.utf8.reduce(0) { $0 + Int($1) } % 11) + 1
        let phase = time * (1.3 + seed * 0.2) + seed * 6.4
        let pulse = 0.53 + 0.16 * sin(phase * 1.5) + 0.09 * cos(4.1 * phase) + 0.07 * sin(7.8 * phase)
        return self == .browser ? pulse * 0.42 : pulse
    }
}

extension Profiles {
    static func demo(hardware: Hardware) -> Self {
        Self(starting: Profile("Untitled", mix: .demo(using: hardware)))
    }
}

extension Mix {
    static func demo(using hardware: Hardware) -> Self {
        var mix = Mix(hardware: hardware)
        for app: AppInfo in [.music, .chat, .browser] {
            mix.add(app)
        }
        for device in hardware.inputs.prefix(2) {
            mix.addInput(device)
        }
        var levels: [Source: [Bus: Int]] = [
            .music: [.personal: 65, .room: 45],
            .chat: [.personal: 90],
            .browser: [.personal: 40]
        ]
        if let first = hardware.inputs.first { levels[.input(first)] = [.virtualMic: 85] }
        if let second = hardware.inputs.dropFirst().first { levels[.input(second)] = [.personal: 75, .room: 30] }
        for (source, sends) in levels {
            for (bus, level) in sends {
                mix.setEnabled(true, source, bus)
                mix.setLevel(level, source, bus)
            }
        }
        return mix
    }
}
