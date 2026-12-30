import Foundation
import MixerEngine

extension Mix {
    /// This mix as the engine needs it. It says nothing about what is connected, so an unplugged device or closed app
    /// keeps its place and comes back as it was.
    var routePlan: RoutePlan {
        RoutePlan(
            sources: sources.compactMap { source in
                if let bundleID = source.bundleID {
                    return RoutePlan.Source(id: source.rawValue, kind: .app(
                        bundleID: bundleID, everyCopy: channels[source]?.everyCopy == true
                    ))
                }
                guard let device = channels[source]?.device,
                      let selection = channels[source]?.inputChannels else { return nil }
                return RoutePlan.Source(id: source.rawValue, kind: .input(uid: device.id, channels: selection))
            },
            outputs: buses.compactMap { bus in
                let output = busMix(bus)
                guard let destination = destination(of: bus) else { return nil }
                return RoutePlan.Output(
                    id: bus.key,
                    destination: destination,
                    gain: output.muted ? 0 : Float(output.level) / 100,
                    excluded: Set(output.exclusions.map(\.rawValue)),
                    // Off means no route at all. Muted and 0% keep the route, silent.
                    sends: sources.compactMap { source in
                        let route = send(source, bus)
                        guard route.enabled, !isProtected(source, bus), canRoute(source) else { return nil }
                        let muted = channels[source]?.muted == true
                        return RoutePlan.Send(source: source.rawValue, gain: muted ? 0 : Float(route.level) / 100)
                    }
                )
            }
        )
    }

    private func destination(of bus: Bus) -> RoutePlan.Destination? {
        if case let .virtual(id) = bus { return .endpoint(id: id) }
        return outputs[bus]?.device.map { .device(uid: $0.id) }
    }

    /// An input can't be used until it is clear which channels to take. Taking the wrong ones could send out the Mac's
    /// own sound.
    func canRoute(_ source: Source) -> Bool {
        !source.isInput || channels[source]?.inputChannels != nil
    }

    /// Whether any input is being sent somewhere, which needs microphone access.
    var usesMicrophone: Bool {
        sources.contains { source in
            source.isInput && canRoute(source) && buses.contains { send(source, $0).enabled }
        }
    }
}

extension Bus {
    var key: String {
        switch self {
        case .personal: "personal"
        case .room: "room"
        case .third: "third"
        case let .virtual(id): "virtual:" + id
        }
    }
}
