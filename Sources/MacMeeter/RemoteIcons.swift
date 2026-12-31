import AppKit

/// App icons as remotes get them, made once each.
@MainActor
enum RemoteIcons {
    private static var icons: [String: Data?] = [:]

    /// Nil for an app without an icon.
    static func png(for bundleID: String) -> Data? {
        if let known = icons[bundleID] { return known }
        let icon = AppIcons.icon(for: bundleID)?.png(side: 128)
        icons[bundleID] = .some(icon)
        return icon
    }
}

private extension NSImage {
    func png(side: Int) -> Data? {
        guard let bitmap = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: side, pixelsHigh: side, bitsPerSample: 8, samplesPerPixel: 4,
            hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ) else { return nil }
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
        NSGraphicsContext.current?.imageInterpolation = .high
        draw(in: NSRect(x: 0, y: 0, width: side, height: side))
        return bitmap.representation(using: .png, properties: [:])
    }
}
