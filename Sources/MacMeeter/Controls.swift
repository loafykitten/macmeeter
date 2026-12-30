import AppKit
import SwiftUI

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

struct SourceIcon: View {
    let source: Source
    let inputIcon: DeviceIcon?

    private var tile: (symbol: String, tint: Color) {
        switch source {
        case .music: ("music.note", .pink)
        case .chat: ("bubble.left.and.bubble.right.fill", .indigo)
        case .browser: ("globe", .blue)
        case .player: ("play.fill", .orange)
        case .gameApp: ("gamecontroller.fill", .purple)
        default: source.isInput ? (inputIcon?.rawValue ?? "waveform", Palette.track) : ("app.fill", .gray)
        }
    }

    var body: some View {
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

struct LevelControl: View {
    @Binding var level: Int
    let color: Color
    let name: String
    var isOutput = false
    @FocusState private var focused: Bool
    @State private var hovering = false

    var body: some View {
        HStack(spacing: 8) {
            GeometryReader { proxy in
                let radius: CGFloat = isOutput ? 7 : 6
                let width = max(1, proxy.size.width - 2 * radius)
                let position = width * CGFloat(level) / 100
                let thickness: CGFloat = isOutput ? 7 : 5
                ZStack(alignment: .leading) {
                    Capsule().fill(Palette.track).frame(height: thickness)
                    Capsule().fill(color).frame(width: position + radius, height: thickness)
                    Circle().fill(.white)
                        .background(Circle().fill(color.opacity(isOutput ? 0.32 : 0)).padding(-2))
                        .overlay(Circle().stroke(.black.opacity(0.14), lineWidth: 0.5))
                        .shadow(color: .black.opacity(0.24), radius: 1.5, y: 1)
                        .frame(width: radius * 2, height: radius * 2)
                        .scaleEffect(hovering ? 1.18 : 1)
                        .offset(x: position)
                }
                .frame(maxHeight: .infinity)
                .contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 0).onChanged { drag in
                    let fraction = (drag.location.x - radius) / width
                    level = Int((fraction * 100).rounded()).clampedToPercent
                    focused = true
                })
                .onHover { hovering = $0 }
            }
            .frame(height: 28)
            Text("\(level)%")
                .monospacedDigit()
                .font(.system(size: 13, weight: .medium))
                .frame(width: 39, alignment: .trailing)
        }
        .focusable(true, interactions: .activate)
        .focused($focused)
        .onKeyPress(phases: [.down, .repeat]) { key in
            let direction = switch key.key {
            case .leftArrow, .downArrow: -1
            case .rightArrow, .upArrow: 1
            default: 0
            }
            guard direction != 0 else { return .ignored }
            level = (level + direction * (key.modifiers.contains(.shift) ? 10 : 1)).clampedToPercent
            return .handled
        }
        .accessibilityRepresentation {
            Slider(value: Binding(get: { Double(level) }, set: { level = Int($0) }), in: 0 ... 100, step: 1) {
                Text(name)
            }
            .accessibilityValue("\(level) percent")
        }
    }
}
