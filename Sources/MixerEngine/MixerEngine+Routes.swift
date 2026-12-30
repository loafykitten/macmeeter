import Foundation
import MixerKernel

extension MixerEngine {
    /// Give every open output a route from every capture its sends name, at the level the plan says.
    func connect(_ wanted: RoutePlan) {
        for output in wanted.outputs {
            guard let runtime = outputs[output.destination], let unit = runtime.unit else { continue }
            var old = Dictionary(uniqueKeysWithValues: runtime.routes.map { (ObjectIdentifier($0.capture), $0) })
            var routes: [Route] = []
            var changed = false
            for send in output.sends where !output.excluded.contains(send.source) {
                for capture in sources[send.source]?.captures ?? [] {
                    let route: Route
                    if let existing = old.removeValue(forKey: ObjectIdentifier(capture)) {
                        route = existing
                    } else if let new = Route(capture: capture, output: unit) {
                        route = new
                        changed = true
                    } else {
                        continue
                    }
                    mm_send_set_gain(route.send, capture.isLive ? send.gain : 0)
                    routes.append(route)
                }
            }
            if !old.isEmpty {
                // These sends were switched off. Fade them while the rest carry on, then let them go.
                old.values.forEach { mm_send_set_gain($0.send, 0) }
                setRoutes(routes + old.values, on: runtime)
                var waited = 0.0
                while waited < 0.06, !old.values.allSatisfy({ mm_send_is_silent($0.send) }) {
                    backend.wait(0.005)
                    waited += 0.005
                }
                changed = true
            }
            if changed { setRoutes(routes, on: runtime) }
            mm_output_set_gain(unit.mixer, output.gain)
        }
    }

    func setRoutes(_ routes: [Route], on runtime: OutputRuntime) {
        guard let unit = runtime.unit else {
            runtime.routes = []
            return
        }
        let sends = routes.map(\.send)
        // Returns once the audio thread has let go of the old set, so the old routes can be freed.
        let accepted = sends
            .withUnsafeBufferPointer { mm_output_set_sends(unit.mixer, $0.baseAddress, UInt32($0.count)) }
        if accepted { runtime.routes = routes }
    }

    func publishMeters(_ wanted: RoutePlan) {
        var captures: [String: [OpaquePointer]] = [:]
        for source in wanted.sources {
            captures[source.id] = sources[source.id]?.captures.map(\.unit.capture)
        }
        var mixers: [String: OpaquePointer] = [:]
        for output in wanted.outputs {
            mixers[output.id] = outputs[output.destination]?.unit?.mixer
        }
        meters.update(sources: captures, outputs: mixers)
    }

    func state(of destination: RoutePlan.Destination, isUseful: Bool) -> EngineStatus.OutputState {
        guard backend.isConnected(destination) else { return .disconnected }
        guard isUseful else { return .idle }
        guard let runtime = outputs[destination] else { return .disconnected }
        if let message = runtime.retry.message { return .failed(message) }
        return runtime.unit == nil ? .disconnected : .running
    }
}
