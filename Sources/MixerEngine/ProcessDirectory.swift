import AppKit
import CoreAudio
import Darwin

/// Lists processes that use audio and credits each to the app a person would recognise. A browser's sound comes
/// from a helper, and Safari's from a system service shared by every app that shows web pages.
package final class ProcessDirectory {
    private struct Entry {
        let pid: pid_t
        let app: AppIdentity?
    }

    private var known: [AudioObjectID: Entry] = [:]
    private var last: [AudioProcess] = []

    package init() {}

    /// The audio server numbers its clients, and gives the same numbers to others when it restarts.
    package func forget() {
        known = [:]
        last = []
    }

    /// If macOS can't answer, assume nothing has changed. Taking a failed read for every app having quit would let
    /// them all play at full volume.
    package func read() -> [AudioProcess] {
        guard let processIDs = Self.processObjectIDs() else { return last }
        let selfPID = getpid()
        let selfBundleID = Bundle.main.bundleIdentifier
        var seen: [AudioObjectID: Entry] = [:]
        seen.reserveCapacity(processIDs.count)
        var resolvedResponsible: [pid_t: AppIdentity?] = [:]
        last = processIDs.compactMap { id -> AudioProcess? in
            let old = known[id]
            guard let pid = Self.pid(of: id) ?? old?.pid, pid > 0, pid != selfPID else { return nil }
            let entry = old.flatMap { $0.pid == pid ? $0 : nil }
                ?? Entry(pid: pid, app: Self.app(for: pid, responsibleCache: &resolvedResponsible))
            // Look again next time at one that couldn't be identified. It may have been starting up.
            if entry.app != nil { seen[id] = entry }
            guard let app = entry.app, app.bundleID != selfBundleID else { return nil }
            return AudioProcess(id: id, app: app, isPlaying: Self.isRunningOutput(id))
        }
        known = seen
        return last
    }

    private static func processObjectIDs() -> [AudioObjectID]? {
        var address = PropertyAddress(kAudioHardwarePropertyProcessObjectList)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(
            AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size
        ) == noErr else { return nil }
        let count = Int(size) / MemoryLayout<AudioObjectID>.stride
        guard count > 0 else { return [] }
        var ids = [AudioObjectID](repeating: 0, count: count)
        let status = ids.withUnsafeMutableBytes { bytes in
            AudioObjectGetPropertyData(
                AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, bytes.baseAddress!
            )
        }
        guard status == noErr else { return nil }
        let actual = Int(size) / MemoryLayout<AudioObjectID>.stride
        if actual < ids.count { ids.removeLast(ids.count - actual) }
        return ids
    }

    private static func pid(of object: AudioObjectID) -> pid_t? {
        var address = PropertyAddress(kAudioProcessPropertyPID)
        var value: pid_t = 0
        var size = UInt32(MemoryLayout<pid_t>.size)
        guard AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value) == noErr else { return nil }
        return value
    }

    private static func isRunningOutput(_ object: AudioObjectID) -> Bool {
        var address = PropertyAddress(kAudioProcessPropertyIsRunningOutput)
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value) == noErr else { return false }
        return value != 0
    }

    /// The app itself, then the app whose bundle it runs from, and only then whoever macOS holds responsible. An app
    /// started from a terminal is its own app, though macOS holds the terminal responsible for it.
    static func app(for pid: pid_t) -> AppIdentity? {
        var cache: [pid_t: AppIdentity?] = [:]
        return app(for: pid, responsibleCache: &cache)
    }

    private static func app(for pid: pid_t, responsibleCache: inout [pid_t: AppIdentity?]) -> AppIdentity? {
        if let direct = regularApp(pid) ?? bundledApp(pid) { return direct }
        guard let responsible = responsiblePID(for: pid), responsible != pid else { return nil }
        if let cached = responsibleCache[responsible] { return cached }
        let resolved = regularApp(responsible) ?? bundledApp(responsible)
        responsibleCache[responsible] = .some(resolved)
        return resolved
    }

    private static func regularApp(_ pid: pid_t) -> AppIdentity? {
        guard let app = NSRunningApplication(processIdentifier: pid), app.activationPolicy == .regular,
              let bundleID = app.bundleIdentifier else { return nil }
        return AppIdentity(bundleID: bundleID, name: app.localizedName ?? bundleID, url: app.bundleURL.map(resolved))
    }

    /// Helpers and menu bar apps have no regular app of their own, so go by the bundle they run from.
    private static func bundledApp(_ pid: pid_t) -> AppIdentity? {
        guard let url = bundleURL(of: pid), !url.path.hasPrefix("/System/Library/"), let bundle = Bundle(url: url),
              let bundleID = bundle.bundleIdentifier else { return nil }
        let name = FileManager.default.displayName(atPath: url.path).replacingOccurrences(of: ".app", with: "")
        return AppIdentity(bundleID: bundleID, name: name, url: resolved(url))
    }

    /// One spelling for each bundle, so one app never looks like two copies.
    private static func resolved(_ url: URL) -> URL {
        URL(filePath: url.resolvingSymlinksInPath().path, directoryHint: .isDirectory)
    }

    /// The outermost app bundle that holds a process's executable.
    private static func bundleURL(of pid: pid_t) -> URL? {
        withUnsafeTemporaryAllocation(of: CChar.self, capacity: 4 * Int(MAXPATHLEN)) { buffer in
            guard let path = buffer.baseAddress, proc_pidpath(pid, path, UInt32(buffer.count)) > 0 else { return nil }
            return bundleURL(inPath: String(cString: path))
        }
    }

    static func bundleURL(inPath path: String) -> URL? {
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        guard let index = parts.firstIndex(where: { $0.hasSuffix(".app") }) else { return nil }
        return URL(filePath: parts[...index].joined(separator: "/"), directoryHint: .isDirectory)
    }

    private typealias ResponsiblePIDFunction = @convention(c) (pid_t) -> pid_t

    private static let lookupResponsiblePID: ResponsiblePIDFunction? = {
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "responsibility_get_pid_responsible_for_pid")
        else { return nil }
        return unsafeBitCast(symbol, to: ResponsiblePIDFunction.self)
    }()

    /// The process macOS holds responsible for another, which is how permission prompts name the right app.
    /// It has no public header, so do without it if it ever goes away.
    private static func responsiblePID(for pid: pid_t) -> pid_t? {
        guard let lookup = lookupResponsiblePID else { return nil }
        let result = lookup(pid)
        return result > 0 ? result : nil
    }
}
