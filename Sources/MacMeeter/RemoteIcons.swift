import AppKit

/// App icons as remotes get them, made once each off the main thread.
@MainActor
enum RemoteIcons {
    private static var icons: [String: Data?] = [:]
    private static var waiting: [String: [@MainActor (Data?) -> Void]] = [:]
    private static let queue = DispatchQueue(label: "MacMeeter.RemoteIcons", qos: .utility)

    /// Nil for an app without an icon. Calls `completion` right away when cached.
    static func load(for bundleID: String, completion: @escaping @MainActor (Data?) -> Void) {
        if let known = icons[bundleID] {
            completion(known)
            return
        }
        if waiting[bundleID] != nil {
            waiting[bundleID]?.append(completion)
            return
        }
        waiting[bundleID] = [completion]
        queue.async {
            let icon = render(for: bundleID)
            DispatchQueue.main.async {
                icons[bundleID] = .some(icon)
                let callbacks = waiting.removeValue(forKey: bundleID) ?? []
                for callback in callbacks {
                    callback(icon)
                }
            }
        }
    }

    static func resetCache() {
        icons = [:]
        waiting = [:]
    }

    private nonisolated static func render(for bundleID: String) -> Data? {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else { return nil }
        return NSWorkspace.shared.icon(forFile: url.path).png(side: 128)
    }
}

private extension NSImage {
    nonisolated func png(side: Int) -> Data? {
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
