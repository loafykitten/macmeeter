import MixerRemote
import UIKit
import WatchConnectivity

/// Lets a watch use this phone's connection to the Mac, even while the phone's own screen is off.
final class WatchRelay: NSObject {
    private let model: AppModel
    /// Serves the mixer the watch is looking at.
    private var desk: WatchDesk?
    private weak var session: AppModel.Session?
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
            _ = desk?.answer(request, status: status)
            end()
            return WatchUpdate(status: status)
        }
        stayAwake()
        follow(wantsMeters: request.wantsMeters)
        return desk?.answer(request, status: status) ?? WatchUpdate(status: status)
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

    // MARK: While the watch is in use

    private func follow(wantsMeters: Bool) {
        if session !== model.session || desk == nil {
            session?.meters.onFrame = nil
            session = model.session
            desk = session.map { WatchDesk($0.store, shrink: \.smallIcon) }
        }
        if wantsMeters {
            if session?.meters.onFrame == nil {
                session?.meters.onFrame = { [weak self] in self?.desk?.meters = $0 }
            }
        } else {
            session?.meters.onFrame = nil
            desk?.meters = nil
        }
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
        desk = nil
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
