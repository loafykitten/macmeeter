import Foundation
import MixerEngine
import MixerRemote

extension Mix {
    /// This mix as the engine needs it. It says nothing about what is connected, so an unplugged device or closed app
    /// keeps its place and comes back as it was.
    var routePlan: RoutePlan {
        let ordered = sources
        var planSources: [RoutePlan.Source] = []
        planSources.reserveCapacity(ordered.count)
        var routable: [(source: Source, channel: Channel)] = []
        routable.reserveCapacity(ordered.count)

        for source in ordered {
            let channel = channels[source]
            if let bundleID = source.bundleID {
                planSources.append(RoutePlan.Source(id: source.rawValue, kind: .app(
                    bundleID: bundleID, everyCopy: channel?.everyCopy == true
                )))
                if let channel { routable.append((source, channel)) }
            } else if let channel, source == .desktop {
                planSources.append(RoutePlan.Source(id: source.rawValue, kind: .desktop))
                routable.append((source, channel))
            } else if let channel, let device = channel.device, let selection = usableChannels(source),
                      let layout = channel.pickedFrom {
                planSources.append(RoutePlan.Source(
                    id: source.rawValue,
                    kind: .input(uid: device.id, channels: selection, layout: layout)
                ))
                routable.append((source, channel))
            }
        }

        let allBuses = buses
        var planOutputs: [RoutePlan.Output] = []
        planOutputs.reserveCapacity(allBuses.count)
        for bus in allBuses {
            guard let output = outputs[bus] else { continue }
            let destination: RoutePlan.Destination
            if case let .virtual(id) = bus {
                destination = .endpoint(id: id)
            } else if let device = output.device {
                destination = .device(uid: device.id)
            } else {
                continue
            }
            let exclusions = output.exclusions
            let excluded: Set<String> = exclusions.isEmpty ? [] : Set(exclusions.map(\.rawValue))
            var sends: [RoutePlan.Send] = []
            sends.reserveCapacity(routable.count)
            for (source, channel) in routable {
                guard let route = channel.sends[bus], route.enabled,
                      exclusions.isEmpty || !exclusions.contains(source) else { continue }
                sends.append(RoutePlan.Send(
                    source: source.rawValue,
                    gain: channel.muted ? 0 : Float(route.level) / 100
                ))
            }
            planOutputs.append(RoutePlan.Output(
                id: bus.key,
                destination: destination,
                gain: output.muted ? 0 : Float(output.level) / 100,
                excluded: excluded,
                sends: sends
            ))
        }
        return RoutePlan(sources: planSources, outputs: planOutputs)
    }

    /// Whether any input is being sent somewhere, which needs microphone access.
    var usesMicrophone: Bool {
        sources.contains { source in
            source.isInput && usableChannels(source) != nil && buses.contains { send(source, $0).enabled }
        }
    }
}

extension Bus {
    var key: String {
        switch self {
        case .personal: "personal"
        case .room: "room"
        case .third: "third"
        case let .virtual(id): Self.virtualPrefix + id
        }
    }

    private static let virtualPrefix = "virtual:"

    init?(key: String) {
        if key.hasPrefix(Self.virtualPrefix) {
            self = .virtual(String(key.dropFirst(Self.virtualPrefix.count)))
        } else if let slot = Self.physicalSlots.first(where: { $0.key == key }) {
            self = slot
        } else {
            return nil
        }
    }
}

// MARK: What is heard where

extension Mix {
    func gain(_ source: Source, _ bus: Bus) -> Double {
        let route = send(source, bus)
        let output = busMix(bus)
        guard route.enabled, !isProtected(source, bus), channels[source]?.muted == false,
              !output.muted, connected(bus), unavailableReason(source) == nil else { return 0 }
        return Double(route.level * output.level) / 10000
    }

    /// The outputs a source comes out of, or would if it and they were connected.
    func outputs(hearing source: Source) -> Set<Bus> {
        guard channels[source]?.muted == false else { return [] }
        return Set(buses.filter { bus in
            let route = send(source, bus), output = busMix(bus)
            return route.enabled && route.level > 0 && output.level > 0 && !output.muted && !isProtected(source, bus)
        })
    }

    /// Where an input comes out.
    struct Listener: Hashable {
        let bus: Bus
        let device: String?
    }

    func listeners(to source: Source) -> Set<Listener> {
        Set(outputs(hearing: source).map { Listener(bus: $0, device: busMix($0).device?.id) })
    }

    struct HeardInput: Hashable {
        let source: Source
        let channels: RemoteChannelChoice?
    }

    /// The inputs that come out of an output.
    func inputs(heardIn bus: Bus) -> Set<HeardInput> {
        Set(sources.filter { $0.isInput && outputs(hearing: $0).contains(bus) }.map {
            HeardInput(source: $0, channels: pickedChannels(of: $0))
        })
    }

    /// Whether starting over with an app that seems silent could help. Nobody can tell whether Desktop audio misses
    /// one.
    func canReconnect(_ source: Source) -> Bool {
        source == .desktop || session.waiting.contains(source) || session.quiet.contains(source)
    }

    func summary(_ bus: Bus) -> String {
        guard connected(bus) else { return "Not connected" }
        if busMix(bus).muted { return "Muted" }
        let names = sources.filter { gain($0, bus) > 0 }.map { name($0) }
        return names.isEmpty ? "Silence" : names.joined(separator: " + ")
    }
}
