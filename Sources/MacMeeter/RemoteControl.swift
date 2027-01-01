import AppKit
import MixerEngine
import MixerRemote
import Network
import Observation
import SystemConfiguration

/// Lets paired devices control this mixer over the local network. Off until the user turns it on, and then only for
/// devices they have allowed. Sound never leaves the Mac. Names, levels and app icons do, encrypted.
@MainActor
@Observable
final class RemoteControl {
    private var settings: RemoteSettings
    /// Which devices are connected now.
    private(set) var connected: Set<UUID> = []
    /// Why devices can't connect, if they can't.
    private(set) var problem: String?

    @ObservationIgnored let model: MixerModel
    /// Tests stay on this Mac, and advertise nothing.
    @ObservationIgnored private let isLocal: Bool
    @ObservationIgnored private let name: String
    @ObservationIgnored private var listener: NWListener?
    @ObservationIgnored private var restart: Task<Void, Never>?
    /// Lets new devices in.
    @ObservationIgnored private(set) lazy var pairing = makePairing()
    @ObservationIgnored private(set) var remotes: [ObjectIdentifier: Remote] = [:]

    /// The mix as remotes last knew it.
    @ObservationIgnored private(set) var mix: RemoteMix?
    @ObservationIgnored private var options: RemoteOptions?
    @ObservationIgnored private var isStale = true
    @ObservationIgnored private var isUpdating = false
    @ObservationIgnored private let start = ContinuousClock.now
    @ObservationIgnored var peaks = MeterHub.Levels()
    @ObservationIgnored var ticks = 0
    @ObservationIgnored var demoTimer: Timer?

    private static let connectionLimit = 32

    init(model: MixerModel, defaults: UserDefaults, name: String = RemoteControl.computerName, isLocal: Bool = false) {
        self.model = model
        self.isLocal = isLocal
        self.name = name
        settings = RemoteSettings(defaults: defaults)
        model.onLevel = { [weak self] in self?.levelChanged($0, $1) }
        listen()
    }

    // MARK: Settings

    var isOn: Bool {
        settings.isOn
    }

    var devices: [PairedDevice] {
        settings.devices
    }

    func setOn(_ isOn: Bool) {
        guard isOn != settings.isOn else { return }
        settings.isOn = isOn
        if !isOn {
            pairing.stop()
            disconnectAll()
        }
        listen()
    }

    func remove(_ device: PairedDevice) {
        settings.remove(device)
        // It would keep trying otherwise, when nobody is left to turn it away.
        for remote in remotes.values where remote.device == device.id {
            remote.channel.send(MacMessage.removed)
        }
        listen()
        // A connection only shows that it has some key, not whose. The others are back in a second.
        disconnectAll()
    }

    private func makePairing() -> PairingHost {
        let pairing = PairingHost(mac: PairedName(id: settings.id, name: name)) { [weak self] in
            self?.makeListener(RemoteService.pairingParameters, type: RemoteService.pairing)
        }
        pairing.onPaired = { [weak self] in self?.add($0) ?? $0.name.name }
        return pairing
    }

    private func add(_ device: PairedDevice) -> String {
        settings.isOn = true
        defer { listen() }
        return settings.add(device)
    }

    func shutDown() {
        pairing.stop()
        disconnectAll()
        listener?.cancel()
    }

    // MARK: Listening

    /// Start over with the devices there are now. Connections that are open stay open.
    private func listen() {
        restart?.cancel()
        problem = nil
        let old = listener
        listener = nil
        guard isOn, !devices.isEmpty else {
            old?.cancel()
            return
        }
        guard let old else { return startListening() }
        // Two at once would make the new one take another name.
        old.stateUpdateHandler = { [weak self] state in
            guard case .cancelled = state else { return }
            MainActor.assumeIsolated {
                if self?.listener == nil { self?.startListening() }
            }
        }
        old.cancel()
    }

    private func startListening() {
        guard isOn, !devices.isEmpty,
              let new = makeListener(RemoteService.parameters(keys: devices.map { ($0.id, $0.key) }),
                                     type: RemoteService.control)
        else { return }
        new.newConnectionHandler = { [weak self] connection in
            MainActor.assumeIsolated { self?.accept(connection) }
        }
        new.stateUpdateHandler = { [weak self, weak new] state in
            MainActor.assumeIsolated {
                if let self, let new, self.listener === new { self.listenerChanged(state) }
            }
        }
        listener = new
        new.start(queue: .main)
    }

    private func makeListener(_ parameters: NWParameters, type: String) -> NWListener? {
        if isLocal { parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any) }
        let new = try? NWListener(using: parameters)
        if !isLocal { new?.service = RemoteService.advertisement(name: name, id: settings.id, type: type) }
        return new
    }

    /// Where tests connect, once it is known.
    var ports: (control: NWEndpoint.Port?, pairing: NWEndpoint.Port?) {
        (listener?.port, pairing.port)
    }

    private func listenerChanged(_ state: NWListener.State) {
        switch state {
        case .ready: problem = nil
        case let .waiting(error), let .failed(error):
            problem = Self.explanation(of: error)
            guard case .failed = state else { return }
            listener = nil
            restart = Task { [weak self] in
                try? await Task.sleep(for: .seconds(5))
                if !Task.isCancelled { self?.listen() }
            }
        default: break
        }
    }

    // MARK: Connections

    /// In seconds. Unlike the time of day, nothing sets this one while a remote counts on it.
    private var time: Double {
        (ContinuousClock.now - start) / .seconds(1)
    }

    private func accept(_ connection: NWConnection) {
        // Strangers can fill the room, but not keep anyone out.
        if remotes.count >= Self.connectionLimit {
            guard let stranger = remotes.first(where: { $0.value.device == nil }) else { return connection.cancel() }
            stranger.value.channel.close()
            remotes[stranger.key] = nil
        }
        let remote = Remote(RemoteChannel(connection))
        let key = ObjectIdentifier(remote)
        remotes[key] = remote
        remote.channel.onFrame = { [weak self, weak remote] frame in
            if let self, let remote { self.receive(frame, from: remote) }
        }
        remote.channel.onEnd = { [weak self] _ in self?.drop(key) }
        remote.channel.onIdle = { [weak self, weak remote] in
            if let self, let remote { self.bringUpToDate(remote) }
        }
        remote.channel.start()
        // One without a key can still knock. It mustn't stay.
        Task { [weak self, weak remote] in
            try? await Task.sleep(for: .seconds(10))
            guard let self, let remote, remote.device == nil else { return }
            remote.channel.close()
            self.drop(key)
        }
    }

    private func drop(_ key: ObjectIdentifier) {
        remotes[key] = nil
        remotesChanged()
    }

    private func disconnectAll() {
        remotes.values.forEach { $0.channel.close() }
        remotes = [:]
        remotesChanged()
    }

    private func remotesChanged() {
        let now = Set(remotes.values.compactMap(\.device))
        if now != connected { connected = now }
        updateMeters()
        if remotes.isEmpty {
            mix = nil
            options = nil
            isStale = true
        }
    }

    private func greet(_ remote: Remote, _ data: Data) {
        guard case let .hello(version, device) = try? JSONDecoder().decode(RemoteMessage.self, from: data)
        else { return }
        remote.channel.send(MacMessage.welcome(version: remoteProtocolVersion, name: name, time: time))
        guard version == remoteProtocolVersion else {
            remote.channel.close()
            return drop(ObjectIdentifier(remote))
        }
        remote.device = device
        remotesChanged()
        changed()
    }

    private func receive(_ frame: Frame, from remote: Remote) {
        guard case let .message(data) = frame else { return }
        guard remote.device != nil else { return greet(remote, data) }
        guard let timed = try? JSONDecoder().decode(TimedMessage.self, from: data) else { return }
        switch timed.message {
        case .hello: break
        case .command where time > timed.expires:
            // Start over, so that nothing after it is done either. It may count on this one.
            remote.channel.drop()
            drop(ObjectIdentifier(remote))
        case let .command(command, place, number):
            if let reason = model.perform(command, in: place) {
                // A slider goes back by itself, and one that is being dragged would say so at every step.
                if case .setLevel = command {} else { remote.channel.send(MacMessage.refused(reason)) }
            }
            remote.acknowledged = number
            changed()
        case let .showMeters(show):
            remote.showsMeters = show
            updateMeters()
        case let .icon(bundleID):
            RemoteIcons.load(for: bundleID) { [weak remote] data in
                remote?.channel.send(MacMessage.icon(bundleID: bundleID, data))
            }
        }
    }

    // MARK: Keeping remotes up to date

    /// Look again at what remotes should know, once for however much changes in this turn.
    private func changed() {
        guard !remotes.isEmpty, !isUpdating else { return }
        isUpdating = true
        DispatchQueue.main.async { [weak self] in self?.update() }
    }

    private func update() {
        isUpdating = false
        guard remotes.values.contains(where: { $0.device != nil }) else { return }
        if isStale {
            isStale = false
            let (newMix, newOptions) = withObservationTracking {
                (RemoteMix(model), RemoteOptions(model))
            } onChange: { [weak self] in
                // It runs just before the change, on whichever turn makes it. The model only changes on this actor.
                MainActor.assumeIsolated {
                    self?.isStale = true
                    self?.changed()
                }
            }
            if newMix != mix {
                mix = newMix
                remotes.values.forEach { $0.needsMix = true }
            }
            if newOptions != options {
                options = newOptions
                remotes.values.forEach { $0.needsOptions = true }
            }
        }
        remotes.values.forEach(bringUpToDate)
    }

    private func levelChanged(_ key: LevelKey, _ level: Int) {
        guard !remotes.isEmpty else { return }
        let key = RemoteLevel(key)
        mix?.apply(.setLevel(key, level))
        for remote in remotes.values {
            remote.levels[key] = level
        }
        changed()
    }

    private func bringUpToDate(_ remote: Remote) {
        // If the mix is out of date, `update` is about to run. Until then nothing may count as done.
        if !isStale, let mix { remote.bringUpToDate(with: mix, options) }
    }
}

extension RemoteControl {
    static var computerName: String {
        SCDynamicStoreCopyComputerName(nil, nil) as String? ?? "Mac"
    }

    static func explanation(of error: NWError?) -> String {
        error?.isNotAllowed == true
            ? "macOS is keeping MacMeeter off your network. Allow it in System Settings, under Privacy & Security, "
            + "Local Network."
            : "Devices can’t connect right now. MacMeeter will keep trying."
    }
}

/// One connected device, and what it has yet to hear.
@MainActor
final class Remote {
    let channel: RemoteChannel
    /// Nil until it has introduced itself.
    var device: UUID?
    var showsMeters = false
    var needsMix = true
    var needsOptions = true
    var levels: [RemoteLevel: Int] = [:]
    /// Its last command, and the last one it knows was done.
    var acknowledged = 0
    var told = 0

    init(_ channel: RemoteChannel) {
        self.channel = channel
    }

    /// Send what it doesn't know yet, unless the network is still busy with the last of it.
    func bringUpToDate(with mix: RemoteMix, _ options: RemoteOptions?) {
        guard device != nil, channel.unsent == 0 else { return }
        if needsMix {
            channel.send(MacMessage.mix(mix, acknowledged: acknowledged))
        } else if !levels.isEmpty || acknowledged != told {
            let changes = levels.map { RemoteLevelChange(key: $0.key, level: $0.value) }
            channel.send(MacMessage.levels(changes, acknowledged: acknowledged))
        }
        needsMix = false
        levels = [:]
        told = acknowledged
        if needsOptions, let options {
            needsOptions = false
            channel.send(MacMessage.options(options))
        }
    }
}
