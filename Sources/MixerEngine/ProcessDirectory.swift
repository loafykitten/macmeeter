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
        guard let processes = try? AudioHardwareSystem.shared.processes else { return last }
        var seen: [AudioObjectID: Entry] = [:]
        last = processes.compactMap { process -> AudioProcess? in
            let old = known[process.id]
            guard let pid = (try? process.pid) ?? old?.pid, pid > 0, pid != getpid() else { return nil }
            let entry = old.flatMap { $0.pid == pid ? $0 : nil } ?? Entry(pid: pid, app: Self.app(for: pid))
            // Look again next time at one that couldn't be identified. It may have been starting up.
            if entry.app != nil { seen[process.id] = entry }
            guard let app = entry.app, app.bundleID != Bundle.main.bundleIdentifier else { return nil }
            return AudioProcess(id: process.id, app: app, isPlaying: (try? process.isRunningOutput) ?? false)
        }
        known = seen
        return last
    }

    /// The app itself, then the app whose bundle it runs from, and only then whoever macOS holds responsible. An app
    /// started from a terminal is its own app, though macOS holds the terminal responsible for it.
    static func app(for pid: pid_t) -> AppIdentity? {
        let responsible = responsiblePID(for: pid)
        return regularApp(pid) ?? bundledApp(pid) ?? responsible.flatMap { regularApp($0) ?? bundledApp($0) }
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
        let buffer = UnsafeMutableBufferPointer<CChar>.allocate(capacity: 4 * Int(MAXPATHLEN))
        defer { buffer.deallocate() }
        guard let path = buffer.baseAddress, proc_pidpath(pid, path, UInt32(buffer.count)) > 0 else { return nil }
        return bundleURL(inPath: String(cString: path))
    }

    static func bundleURL(inPath path: String) -> URL? {
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        guard let index = parts.firstIndex(where: { $0.hasSuffix(".app") }) else { return nil }
        return URL(filePath: parts[...index].joined(separator: "/"), directoryHint: .isDirectory)
    }

    /// The process macOS holds responsible for another, which is how permission prompts name the right app.
    /// It has no public header, so do without it if it ever goes away.
    private static func responsiblePID(for pid: pid_t) -> pid_t? {
        typealias Function = @convention(c) (pid_t) -> pid_t
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "responsibility_get_pid_responsible_for_pid")
        else {
            return nil
        }
        let result = unsafeBitCast(symbol, to: Function.self)(pid)
        return result > 0 ? result : nil
    }
}
