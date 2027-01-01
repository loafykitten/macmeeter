import MixerRemote
import SwiftUI

/// Which Mac this device controls, and everything that lives as long as that does.
@Observable
final class AppModel {
    /// One Mac, or the demo, and what is known of its mixer.
    final class Session: Identifiable {
        let store: MixerStore
        /// Nil in the demo.
        let client: RemoteClient?
        let meters: Meters
        private var demoTimer: Timer?

        init(_ mac: PairedMac) {
            store = MixerStore()
            meters = Meters(store)
            let client = RemoteClient(mac, store: store)
            self.client = client
            meters.onWanted = { client.showMeters($0) }
        }

        init(demo: RemoteMix) {
            store = MixerStore(demo: demo)
            meters = Meters(store)
            client = nil
            meters.onWanted = { [weak self] in self?.playDemo($0) }
        }

        private func playDemo(_ play: Bool) {
            demoTimer?.invalidate()
            guard play else { return }
            demoTimer = Timer.scheduledTimer(withTimeInterval: 1 / 15, repeats: true) { [weak store] _ in
                MainActor.assumeIsolated {
                    if let frame = store?.latest?.demoMeters(at: CACurrentMediaTime()) { store?.receive(frame) }
                }
            }
        }

        isolated deinit {
            demoTimer?.invalidate()
        }
    }

    private(set) var macs: [PairedMac] = []
    /// What went wrong with the list of Macs, until the user has seen it.
    var problem: String?
    /// Nil until the user has chosen a Mac or the demo.
    private(set) var session: Session? {
        didSet { session?.meters.isInForeground = isInForeground }
    }

    /// Whether to show the list of Macs, even though there is a session.
    var isChoosing = false

    /// Whether the keychain has said which Macs there are.
    @ObservationIgnored private var isLoaded = false
    @ObservationIgnored private var isInForeground = false
    /// Whether a watch is using the connection.
    @ObservationIgnored private var isRelaying = false

    /// Tests keep theirs apart.
    private static let macKey = "mac" + (Keychain.pairings.map { "." + $0 } ?? "")

    init() {
        if let mix = Launch.demo {
            session = Session(demo: mix)
            return
        }
        loadIfNeeded()
    }

    /// A watch can start the app before the phone has been unlocked, when the keychain stays shut.
    private func loadIfNeeded() {
        guard !isLoaded, let saved = Keychain.load() else { return }
        isLoaded = true
        macs = saved
        guard session == nil else { return }
        let last = UserDefaults.standard.string(forKey: Self.macKey)
        if let mac = macs.first(where: { $0.id.uuidString == last }) ?? macs.first { session = Session(mac) }
    }

    /// What the Mac calls this device. iOS only tells apps what kind it is.
    static var deviceName: String {
        UIDevice.current.name
    }

    // MARK: Choosing

    func choose(_ mac: PairedMac) {
        isChoosing = false
        UserDefaults.standard.set(mac.id.uuidString, forKey: Self.macKey)
        guard session?.client?.mac != mac else { return }
        session?.client?.stop()
        session = Session(mac)
        connectIfNeeded()
    }

    func paired(with mac: PairedMac) {
        let isSaved = change { macs in
            macs.removeAll { $0.id == mac.id }
            macs.append(mac)
        }
        if isSaved {
            choose(mac)
        } else {
            problem = "This device couldn’t save its key for \(mac.mac.name). Remove it on your Mac, then pair again."
        }
    }

    /// Changes the list as it is in the keychain, and only if it will still be so next time.
    private func change(_ edit: (inout [PairedMac]) -> Void) -> Bool {
        loadIfNeeded()
        guard isLoaded else { return false }
        var new = macs
        edit(&new)
        guard Keychain.save(new) else { return false }
        macs = new
        return true
    }

    /// Forget a Mac's key. The Mac still lists this device until it is removed there too.
    func forget(_ mac: PairedMac) {
        guard change({ macs in macs.removeAll { $0.id == mac.id } }) else {
            problem = "\(mac.mac.name) couldn’t be forgotten. Try again."
            return
        }
        guard session?.client?.mac.id == mac.id else { return }
        session?.client?.stop()
        session = nil
    }

    func startDemo() {
        isChoosing = false
        session?.client?.stop()
        session = Session(demo: .demo)
    }

    func leaveDemo() {
        session = macs.first.map(Session.init)
        connectIfNeeded()
    }

    // MARK: The screen

    /// The windows that want the screen to stay on. An iPad can show several.
    @ObservationIgnored private var awake: Set<UUID> = []

    func keepAwake(_ keep: Bool, for window: UUID) {
        if keep { awake.insert(window) } else { awake.remove(window) }
        UIApplication.shared.isIdleTimerDisabled = !awake.isEmpty
    }

    // MARK: Connecting

    func enterForeground() {
        // Only a watch can have asked for anything meanwhile, and it has shown what became of it.
        if !isInForeground { session?.store.refusal = nil }
        isInForeground = true
        session?.meters.isInForeground = true
        connectIfNeeded()
    }

    func enterBackground() {
        isInForeground = false
        session?.meters.isInForeground = false
        disconnectIfUnused()
    }

    func setRelaying(_ isRelaying: Bool) {
        self.isRelaying = isRelaying
        if isRelaying { connectIfNeeded() } else { disconnectIfUnused() }
    }

    private func connectIfNeeded() {
        loadIfNeeded()
        if isInForeground || isRelaying { session?.client?.start() }
    }

    private func disconnectIfUnused() {
        if !isInForeground, !isRelaying { session?.client?.stop() }
    }
}
