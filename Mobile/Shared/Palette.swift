import MixerRemote
import SwiftUI

/// The Mac app's colours. The watch always uses the dark ones.
enum Palette {
    static let base = pair(0xF2F3F5, 0x1A1C20)
    static let surface = pair(0xFFFFFF, 0x23262B)
    static let section = pair(0xF4F5F7, 0x1E2126)
    static let rule = Color.primary.opacity(0.09)
    static let track = pair(0xCDD0D6, 0x51565D)
    static let subdued = pair(0x656972, 0xA9AEB8)
    static let teal = pair(0x007D74, 0x54DACA)
    /// For words and symbols on a teal button.
    static let onTeal = pair(0xFFFFFF, 0x0C2623)
    /// The system's orange and red, but dark enough in light mode to read.
    static let warning = pair(0xA84300, 0xFF9F0A)
    static let muted = pair(0xC9242F, 0xFF4B4B)
    static let indigo = pair(0x5156BD, 0xA1A8FF)
    static let blue = pair(0x24679A, 0x73C4F8)
    static let amber = pair(0xA65C00, 0xF5BB68)
    static let pink = pair(0xB4336B, 0xF297BB)

    /// SwiftUI asks for these on whichever thread it draws, so nothing here may belong to the main one.
    private nonisolated static func pair(_ light: Int, _ dark: Int) -> Color {
        #if os(watchOS)
            Color(hex: dark)
        #else
            Color(uiColor: UIColor { @Sendable traits in
                UIColor(Color(hex: traits.userInterfaceStyle == .dark ? dark : light))
            })
        #endif
    }
}

private extension Color {
    nonisolated init(hex: Int) {
        self.init(.sRGB, red: Double((hex >> 16) & 255) / 255, green: Double((hex >> 8) & 255) / 255,
                  blue: Double(hex & 255) / 255)
    }
}

extension RemoteOutput {
    var color: Color {
        switch tint {
        case .teal: Palette.teal
        case .indigo: Palette.indigo
        case .blue: Palette.blue
        case .amber: Palette.amber
        case .pink: Palette.pink
        }
    }
}
