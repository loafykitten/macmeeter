import AppKit
import SwiftUI

enum Appearance: String, CaseIterable {
    case system = "System", light = "Light", dark = "Dark"

    var colorScheme: ColorScheme? {
        switch self {
        case .system: nil
        case .light: .light
        case .dark: .dark
        }
    }
}

enum Palette {
    static let base = pair(0xF2F3F5, 0x1A1C20)
    static let surface = pair(0xFFFFFF, 0x23262B)
    static let section = pair(0xF4F5F7, 0x1E2126)
    static let rule = Color.primary.opacity(0.09)
    static let track = pair(0xCDD0D6, 0x51565D)
    static let subdued = pair(0x656972, 0xA9AEB8)
    static let teal = pair(0x007D74, 0x54DACA)
    static let third = pair(0x24679A, 0x73C4F8)
    static let room = pair(0x5156BD, 0xA1A8FF)
    static let virtualMic = pair(0xA65C00, 0xF5BB68)
    static let virtual = pair(0xB4336B, 0xF297BB)

    static func pair(_ light: Int, _ dark: Int) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            let hex = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light
            return NSColor(
                srgbRed: Double((hex >> 16) & 255) / 255,
                green: Double((hex >> 8) & 255) / 255,
                blue: Double(hex & 255) / 255,
                alpha: 1
            )
        })
    }
}

extension Bus {
    var color: Color {
        switch self {
        case .personal: Palette.teal
        case .third: Palette.third
        case .room: Palette.room
        case .virtualMic: Palette.virtualMic
        case .virtual: Palette.virtual
        }
    }
}

/// App icons, looked up once each. An app that isn't installed is remembered too, because asking again is slow.
@MainActor
enum AppIcons {
    private static var icons: [String: NSImage?] = [:]

    static func icon(for bundleID: String) -> NSImage? {
        if let known = icons[bundleID] { return known }
        let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID)
        let icon = url.map { NSWorkspace.shared.icon(forFile: $0.path) }
        icons[bundleID] = .some(icon)
        return icon
    }

    /// Look again for missing ones, in case an app has been installed since.
    static func forgetMissing() {
        icons = icons.filter { $0.value != nil }
    }
}

extension Source {
    /// What to draw for a source without an app icon.
    func tile(inputIcon: DeviceIcon?) -> (symbol: String, tint: Color) {
        switch self {
        case .music: ("music.note", .pink)
        case .chat: ("bubble.left.and.bubble.right.fill", .indigo)
        case .browser: ("globe", .blue)
        case .player: ("play.fill", .orange)
        case .gameApp: ("gamecontroller.fill", .purple)
        case .desktop: ("macwindow.on.rectangle", .teal)
        default: isInput ? (inputIcon?.rawValue ?? "waveform", Palette.track) : ("app.fill", .gray)
        }
    }
}

struct SourceIcon: View {
    let source: Source
    let inputIcon: DeviceIcon?

    var body: some View {
        let tile = source.tile(inputIcon: inputIcon)
        Group {
            if let bundleID = source.bundleID, let icon = AppIcons.icon(for: bundleID) {
                Image(nsImage: icon).resizable().interpolation(.high).frame(width: 38, height: 38)
            } else {
                Image(systemName: tile.symbol)
                    .font(.system(size: 17, weight: .medium))
                    .foregroundStyle(source.isInput ? Color.primary.opacity(0.82) : .white)
                    .frame(width: 32, height: 32)
                    .background(tile.tint.gradient, in: RoundedRectangle(cornerRadius: 9))
            }
        }
        .frame(width: 39, height: 39)
        .accessibilityHidden(true)
    }
}

struct MuteButton: View {
    let name: String
    let muted: Bool
    var isMic = false
    let toggle: () -> Void
    @State private var hovering = false

    var body: some View {
        let symbol = isMic ? "mic" : "speaker"
        let action = (muted ? "Unmute " : "Mute ") + name + " in this mix"
        Button(action: toggle) {
            Image(systemName: muted ? "\(symbol).slash.fill" : isMic ? "mic.fill" : "speaker.wave.2.fill")
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(muted ? .red : Palette.subdued)
                .frame(width: 28, height: 28)
                .contentShape(Rectangle())
                .background(
                    muted ? .red.opacity(0.14) : Color.primary.opacity(hovering ? 0.14 : 0.055),
                    in: RoundedRectangle(cornerRadius: 8)
                )
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help(action)
        .accessibilityLabel(action)
    }
}
