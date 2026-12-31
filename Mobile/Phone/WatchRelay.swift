import MixerRemote
import UIKit
import WatchConnectivity

/// Lets a watch use this phone's connection to the Mac, even while the phone's own screen is off.
final class WatchRelay: NSObject {
    private let model: AppModel
    private var feed = WatchFeed()
    /// The mixer the watch is looking at.
    private weak var session: AppModel.Session?
    private var meters: MeterFrame?
    private var wantedIcons: Set<String> = []
    /// Lets go of the Mac when the watch has gone quiet.
    private var expiry: Task<Void, Never>?
    private var background = UIBackgroundTaskIdentifier.invalid

    init(model: AppModel) {
        self.model = model
        super.init()
    }

    func activate() {
        guard WCSession.isSupported() else { return }
        WCSession.default.delegate = self
        WCSession.default.activate()
    }

    private func answer(_ request: WatchRequest) -> WatchUpdate {
        if request.isLast {
            end()
            return WatchUpdate(status: status)
        }
        stayAwake()
        follow()
        if request.needsAll { feed = WatchFeed() }
        request.messages.forEach(pass)
        defer { meters = nil }
        return WatchUpdate(status: status, messages: news(), meters: meters)
    }

    private func pass(_ message: RemoteMessage) {
        guard let store = session?.store else { return }
        switch message {
        case let .command(command, profile, number):
            if store.mix?.profile == profile { store.perform(command) }
            // Done or not, the watch now shows what the phone does.
            feed.acknowledge(number)
        case let .icon(bundleID):
            wantedIcons.insert(bundleID)
            store.wantIcon(bundleID)
        case .hello, .showMeters: break
        }
    }

    private var status: WatchUpdate.Status {
        guard let session = model.session else { return .needsPhone }
        guard let client = session.client else { return .connected(mac: "Demo") }
        return switch client.state {
        case .connected: .connected(mac: client.macName)
        case .connecting, .stopped: .connecting(mac: client.macName)
        case .forgotten, .incompatible, .notAllowed: .needsPhone
        }
    }

    /// Everything the watch doesn't know yet.
    private func news() -> [MacMessage] {
        guard let store = session?.store else { return [] }
        var messages: [MacMessage] = []
        if let message = feed.next(store.latest) { messages.append(message) }
        // One at a time, so a long list of them doesn't hold up the rest.
        if let bundleID = wantedIcons.first(where: { store.icons[$0] != nil }), let icon = store.icons[bundleID] {
            wantedIcons.remove(bundleID)
            messages.append(.icon(bundleID: bundleID, icon.isEmpty ? nil : icon.smallIcon))
        }
        return messages
    }

    // MARK: While the watch is in use

    private func follow() {
        guard session !== model.session else { return }
        session?.meters.onFrame = nil
        session = model.session
        feed = WatchFeed()
        session?.meters.onFrame = { [weak self] in self?.meters = $0 }
    }

    private func stayAwake() {
        expiry?.cancel()
        expiry = Task { [weak self] in
            try? await Task.sleep(for: .seconds(10))
            if !Task.isCancelled { self?.end() }
        }
        model.setRelaying(true)
        guard background == .invalid else { return }
        // The next question asks for more time.
        background = UIApplication.shared.beginBackgroundTask(withName: "Apple Watch") { [weak self] in
            self?.endBackgroundTask()
        }
    }

    private func endBackgroundTask() {
        if background != .invalid { UIApplication.shared.endBackgroundTask(background) }
        background = .invalid
    }

    private func end() {
        expiry?.cancel()
        expiry = nil
        session?.meters.onFrame = nil
        session = nil
        meters = nil
        model.setRelaying(false)
        endBackgroundTask()
    }
}

extension WatchRelay: WCSessionDelegate {
    nonisolated func session(_: WCSession, activationDidCompleteWith _: WCSessionActivationState, error _: Error?) {}

    nonisolated func sessionDidBecomeInactive(_: WCSession) {}

    /// The user has switched to another watch.
    nonisolated func sessionDidDeactivate(_ session: WCSession) {
        session.activate()
    }

    /// It asks on a thread of its own.
    nonisolated func session(_: WCSession, didReceiveMessageData data: Data, replyHandler: @escaping (Data) -> Void) {
        let request = WatchCoder.decode(WatchRequest.self, from: data)
        nonisolated(unsafe) let reply = replyHandler
        DispatchQueue.main.async {
            reply(request.map(self.answer).flatMap(WatchCoder.encode) ?? Data())
        }
    }
}

private extension Data {
    /// A watch shows icons at 30 points.
    var smallIcon: Data {
        let size = CGSize(width: 72, height: 72)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        guard let image = UIImage(data: self) else { return self }
        return UIGraphicsImageRenderer(size: size, format: format).pngData { _ in
            image.draw(in: CGRect(origin: .zero, size: size))
        }
    }
}
