import MixerRemote
import SwiftUI

/// An app's own icon once the Mac has sent it, or a symbol on a tile.
struct SourceIcon: View {
    let source: RemoteSource
    var size: CGFloat = 32
    @Environment(MixerStore.self) private var store

    private var bundleID: String? {
        if case let .app(bundleID) = source.kind { bundleID } else { nil }
    }

    var body: some View {
        Group {
            if let bundleID, let data = store.icon(for: bundleID).data,
               let icon = IconCache.image(for: bundleID, data) {
                // Mac icons have a margin of their own.
                Image(uiImage: icon).resizable().interpolation(.high).frame(width: size * 1.19, height: size * 1.19)
            } else {
                Image(systemName: source.symbol)
                    .font(.system(size: size * 0.53, weight: .medium))
                    .foregroundStyle(source.kind == .input ? Color.primary.opacity(0.82) : .white)
                    .frame(width: size, height: size)
                    .background(tint.gradient, in: RoundedRectangle(cornerRadius: size * 0.28))
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
        .onAppear { if let bundleID { store.wantIcon(bundleID) } }
    }

    private var tint: Color {
        switch bundleID {
        case "demo.music": .pink
        case "demo.chat": .indigo
        case "demo.browser": .blue
        case "demo.player": .orange
        case "demo.game": .purple
        case nil: source.kind == .desktop ? .teal : Palette.track
        default: .gray
        }
    }
}

/// Icons ready to draw, so that isn't done again at every redraw.
private enum IconCache {
    private static var images: [String: UIImage?] = [:]

    static func image(for bundleID: String, _ data: Data) -> UIImage? {
        if let known = images[bundleID] { return known }
        let image = UIImage(data: data)
        images[bundleID] = .some(image)
        return image
    }
}
