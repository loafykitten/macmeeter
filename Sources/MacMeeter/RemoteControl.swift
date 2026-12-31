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
    /// Meeting a new device, while the user has asked for one.
    enum Pairing: Equatable {
        case waiting
        /// The user is comparing codes.
        case comparing(name: String, code: String)
        case paired(name: String)
    }

    private(set) var isOn: Bool
    private(set) var devices: [PairedDevice]
    /// Which devices are connected now.
    private(set) var connected: Set<UUID> = []
    /// Nil unless the user is adding a device.
    private(set) var pairing: Pairing?
    /// Why devices can't connect, if they can't.
    private(set) var problem: String?

    @ObservationIgnored private let model: MixerModel
    @ObservationIgnored private let defaults: UserDefaults
    /// Tests stay on this Mac, and advertise nothing.
    @ObservationIgnored private let isLocal: Bool
    /// How devices find this Mac again, whatever it is called.
    @ObservationIgnored private let id: UUID
    @ObservationIgnored private var listener: NWListener?
    @ObservationIgnored private var restart: Task<Void, Never>?
    @ObservationIgnored private var pairingListener: NWListener?
    @ObservationIgnored private var pairingChannel: RemoteChannel?
    @ObservationIgnored private var exchange: MacPairing?
    @ObservationIgnored private var remotes: [ObjectIdentifier: Remote] = [:]

    /// The mix as remotes last knew it.
    @ObservationIgnored private var mix: RemoteMix?
    @ObservationIgnored private var options: RemoteOptions?
    @ObservationIgnored private var isStale = true
    @ObservationIgnored private var isUpdating = false
    @ObservationIgnored private var icons: [String: Data?] = [:]
    @ObservationIgnored private var peaks = MeterHub.Levels()
    @ObservationIgnored private var ticks = 0
    @ObservationIgnored private var demoTimer: Timer?

    private static let connectionLimit = 32
    private static let onKey = "remoteControl"
    private static let idKey = "remoteControlID"
    private static let devicesKey = "remoteControlDevices"

    /// Keys are kept with the app's other settings, in a file only this user can read. The keychain would ask for a
    /// password after every update, because the app isn't signed by a paid account.
    init(model: MixerModel, defaults: UserDefaults, isLocal: Bool = false) {
        self.model = model
        self.defaults = defaults
        self.isLocal = isLocal
        isOn = defaults.bool(forKey: Self.onKey)
        devices = defaults.data(forKey: Self.devicesKey)
            .flatMap { try? JSONDecoder().decode([PairedDevice].self, from: $0) } ?? []
        id = defaults.string(forKey: Self.idKey).flatMap(UUID.init) ?? UUID()
        defaults.set(id.uuidString, forKey: Self.idKey)
        model.onLevel = { [weak self] in self?.levelChanged($0, $1) }
        listen()
    }

    static var computerName: String {
        SCDynamicStoreCopyComputerName(nil, nil) as String? ?? "Mac"
    }

    // MARK: Settings

    func setOn(_ isOn: Bool) {
        guard isOn != self.isOn else { return }
        self.isOn = isOn
        defaults.set(isOn, forKey: Self.onKey)
        if !isOn {
            stopPairing()
            disconnectAll()
        }
        listen()
    }

    func remove(_ device: PairedDevice) {
        devices.removeAll { $0.id == device.id }
        devicesChanged()
        // A connection only shows that it has some key, not whose. The others are back in a second.
        disconnectAll()
    }

    private func devicesChanged() {
        if let data = try? JSONEncoder().encode(devices) { defaults.set(data, forKey: Self.devicesKey) }
        listen()
    }

    func shutDown() {
        stopPairing()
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
        if !isLocal { new?.service = RemoteService.advertisement(name: Self.computerName, id: id, type: type) }
        return new
    }

    /// Where tests connect, once it is known.
    var ports: (control: NWEndpoint.Port?, pairing: NWEndpoint.Port?) {
        (listener?.port, pairingListener?.port)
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

    private static func explanation(of error: NWError) -> String {
        error.isNotAllowed
            ? "macOS is keeping MacMeeter off your network. Allow it in System Settings, under Privacy & Security, "
            + "Local Network."
            : "Devices can’t connect right now. MacMeeter will keep trying."
    }

    // MARK: Pairing

    /// Let one new device introduce itself. Only while the user is looking.
    func startPairing() {
        guard pairing == nil || pairingListener == nil else { return }
        if !isOn { setOn(true) }
        pairing = .waiting
        guard let new = makeListener(RemoteService.pairingParameters, type: RemoteService.pairing) else { return }
        new.newConnectionHandler = { [weak self] connection in
            MainActor.assumeIsolated { self?.meet(connection) }
        }
        new.stateUpdateHandler = { [weak self] state in
            MainActor.assumeIsolated {
                switch state {
                case .ready: self?.problem = nil
                case let .waiting(error), let .failed(error): self?.problem = Self.explanation(of: error)
                default: break
                }
            }
        }
        pairingListener = new
        new.start(queue: .main)
    }

    func stopPairing() {
        pairingListener?.cancel()
        pairingListener = nil
        dropPairingChannel(saying: exchange == nil ? nil : .declined)
        pairing = nil
    }

    /// One at a time, so the code on screen can only belong to one device.
    private func meet(_ connection: NWConnection) {
        guard pairing == .waiting, pairingChannel == nil else { return connection.cancel() }
        exchange = MacPairing(mac: PairedName(id: id, name: Self.computerName))
        let channel = RemoteChannel(connection, limit: Frame.pairingLimit)
        channel.onFrame = { [weak self] in self?.receivePairing($0) }
        channel.onEnd = { [weak self] _ in self?.pairingEnded() }
        pairingChannel = channel
        channel.start()
        // Someone who connects and says nothing mustn't keep others out.
        Task { [weak self, weak channel] in
            try? await Task.sleep(for: .seconds(10))
            if let self, let channel, self.pairingChannel === channel, self.pairing == .waiting { self.refusePairing() }
        }
    }

    private func receivePairing(_ frame: Frame) {
        guard case let .message(data) = frame, var exchange else { return }
        do {
            let reply = try exchange.receive(JSONDecoder().decode(PairingMessage.self, from: data))
            self.exchange = exchange
            if let reply { pairingChannel?.send(reply) }
            if let phone = exchange.phone, let secret = exchange.secret {
                pairing = .comparing(name: phone.name, code: secret.spacedCode)
            }
        } catch PairingFailure.unsupported {
            dropPairingChannel(saying: .unsupported)
        } catch {
            refusePairing()
        }
    }

    private func pairingEnded() {
        pairingChannel = nil
        exchange = nil
        if case .comparing = pairing { pairing = .waiting }
    }

    func allowPairing() {
        guard case .comparing = pairing, let (new, reply) = exchange?.accept() else { return }
        // An iPhone only says that it is one, so a second needs telling apart.
        let taken = devices.map(\.name.name)
        let name = ([new.name.name] + (2 ... 99).lazy.map { "\(new.name.name) \($0)" })
            .first { !taken.contains($0) } ?? new.name.name
        let device = PairedDevice(name: PairedName(id: new.id, name: name), key: new.key)
        devices.append(device)
        devicesChanged()
        dropPairingChannel(saying: reply)
        pairingListener?.cancel()
        pairingListener = nil
        pairing = .paired(name: name)
    }

    func refusePairing() {
        dropPairingChannel(saying: .declined)
        if pairing != nil { pairing = .waiting }
    }

    private func dropPairingChannel(saying last: PairingMessage?) {
        if let last { pairingChannel?.send(last) }
        pairingChannel?.close()
        pairingChannel = nil
        exchange = nil
    }

    // MARK: Connections

    private func accept(_ connection: NWConnection) {
        guard remotes.count < Self.connectionLimit else { return connection.cancel() }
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

    private func receive(_ frame: Frame, from remote: Remote) {
        guard case let .message(data) = frame, let message = try? JSONDecoder().decode(RemoteMessage.self, from: data)
        else { return }
        switch message {
        case let .hello(version, device):
            remote.channel.send(MacMessage.welcome(version: remoteProtocolVersion, name: Self.computerName))
            guard version == remoteProtocolVersion else {
                remote.channel.close()
                return drop(ObjectIdentifier(remote))
            }
            remote.device = device
            remotesChanged()
            changed()
        case _ where remote.device == nil: break
        case let .command(command, profile, number):
            if let reason = model.perform(command, profile: profile) { remote.channel.send(MacMessage.refused(reason)) }
            remote.acknowledged = number
            changed()
        case let .showMeters(show):
            remote.showsMeters = show
            updateMeters()
        case let .icon(bundleID): remote.channel.send(MacMessage.icon(bundleID: bundleID, icon(for: bundleID)))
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

    /// Send what this remote doesn't know yet, unless the network is still busy with the last of it.
    private func bringUpToDate(_ remote: Remote) {
        guard let mix, remote.device != nil, remote.channel.unsent == 0 else { return }
        if remote.needsMix {
            remote.channel.send(MacMessage.mix(mix, acknowledged: remote.acknowledged))
        } else if !remote.levels.isEmpty || remote.acknowledged != remote.told {
            let changes = remote.levels.map { RemoteLevelChange(key: $0.key, level: $0.value) }
            remote.channel.send(MacMessage.levels(changes, acknowledged: remote.acknowledged))
        }
        remote.needsMix = false
        remote.levels = [:]
        remote.told = remote.acknowledged
        if remote.needsOptions, let options {
            remote.needsOptions = false
            remote.channel.send(MacMessage.options(options))
        }
    }

    /// PNG data, or nil for an app without an icon.
    private func icon(for bundleID: String) -> Data? {
        if let known = icons[bundleID] { return known }
        let icon = AppIcons.icon(for: bundleID)?.png(side: 128)
        icons[bundleID] = .some(icon)
        return icon
    }
}

// MARK: Meters

private extension RemoteControl {
    /// Read levels only while a remote shows them.
    func updateMeters() {
        let areWanted = remotes.values.contains(where: \.showsMeters)
        if let meters = model.meters {
            if areWanted, meters.onLevels == nil {
                meters.onLevels = { [weak self] in self?.collect($0) }
            } else if !areWanted, meters.onLevels != nil {
                meters.onLevels = nil
            }
        } else if areWanted, demoTimer == nil {
            let timer = Timer(timeInterval: 1 / 30, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.collectDemo() }
            }
            RunLoop.main.add(timer, forMode: .common)
            demoTimer = timer
        } else if !areWanted {
            demoTimer?.invalidate()
            demoTimer = nil
        }
    }

    /// Half as often as the window's meters, with the highest of both. Remotes smooth what is in between.
    func collect(_ levels: MeterHub.Levels) {
        peaks.sources.merge(levels.sources, uniquingKeysWith: max)
        peaks.outputs.merge(levels.outputs, uniquingKeysWith: max)
        ticks += 1
        guard ticks.isMultiple(of: 2), let mix else { return }
        let bytes = mix.sources.map { MeterFrame.byte(for: peaks.sources[$0.id] ?? 0) }
            + mix.outputs.map { MeterFrame.byte(for: peaks.outputs[$0.id] ?? 0) }
        peaks = .init()
        let frame = Frame.meters(MeterFrame(layout: mix.meterLayout, levels: bytes))
        for remote in remotes.values where remote.showsMeters && remote.channel.unsent == 0 {
            remote.channel.send(frame)
        }
    }

    /// The demo has no engine to read, so make up the same levels its window does.
    func collectDemo() {
        let mix = model.profiles.mix
        let now = CACurrentMediaTime()
        var levels = MeterHub.Levels()
        for source in mix.sources where mix.unavailableReason(source) == nil && mix.channels[source]?.muted != true {
            levels.sources[source.rawValue] = Float(decibels: source.simulatedLevel(at: now))
        }
        for bus in mix.buses where mix.connected(bus) && !mix.busMix(bus).muted {
            let power = mix.sources.reduce(0.0) { $0 + pow($1.simulatedLevel(at: now) * mix.gain($1, bus), 2) }
            levels.outputs[bus.key] = Float(decibels: min(1, sqrt(power)))
        }
        collect(levels)
    }
}

private extension Float {
    /// The peak that lights this much of a meter.
    init(decibels position: Double) {
        self = position <= 0 ? 0 : Float(pow(10, (position - 1) * 3))
    }
}

/// One connected device, and what it has yet to hear.
@MainActor
private final class Remote {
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
