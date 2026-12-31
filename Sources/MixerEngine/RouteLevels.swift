import MixerKernel
import Synchronization

/// The level of every open route.
///
/// The engine's queue can be busy for a while, opening a device or waiting for someone to answer a permission prompt.
/// Turning something down can't wait for that: the window already shows it as muted. So each new plan sets a limit here
/// at once, and nothing the engine is still doing for an older plan can go over it.
package final class RouteLevels: Sendable {
    private struct Route: @unchecked Sendable {
        let send: OpaquePointer
        let destination: RoutePlan.Destination
        let source: String
        let kind: RoutePlan.Kind
        /// What the engine asked for.
        var level: Float = 0
    }

    private struct Limits {
        let kinds: [String: RoutePlan.Kind]
        let levels: [RoutePlan.Destination: [String: Float]]

        func limit(_ route: Route) -> Float {
            // The same source can stand for another channel or device now.
            guard kinds[route.source] == route.kind else { return 0 }
            return levels[route.destination]?[route.source] ?? 0
        }
    }

    private let state = Mutex<(routes: [Int: Route], limits: Limits?)>(([:], nil))

    /// Hold every route to what this plan allows, from now on. Any thread, and it never waits for the engine. A plan
    /// that will be refused changes nothing.
    package func limit(to plan: RoutePlan) {
        guard plan.problem == nil else { return }
        let limits = Limits(
            kinds: Dictionary(uniqueKeysWithValues: plan.sources.map { ($0.id, $0.kind) }),
            levels: Dictionary(uniqueKeysWithValues: plan.outputs.map { ($0.destination, $0.levels) })
        )
        state.withLock { state in
            state.limits = limits
            for route in state.routes.values {
                mm_send_set_gain(route.send, min(route.level, limits.limit(route)))
            }
        }
    }

    func add(_ id: Int, send: OpaquePointer, to destination: RoutePlan.Destination, from source: String,
             _ kind: RoutePlan.Kind) {
        let route = Route(send: send, destination: destination, source: source, kind: kind)
        state.withLock { $0.routes[id] = route }
    }

    func set(_ id: Int, to level: Float) {
        state.withLock { state in
            guard var route = state.routes[id] else { return }
            route.level = level
            state.routes[id] = route
            mm_send_set_gain(route.send, min(level, state.limits?.limit(route) ?? level))
        }
    }

    /// Once this returns, nothing here uses the send any more.
    func remove(_ id: Int) {
        state.withLock { $0.routes[id] = nil }
    }
}
