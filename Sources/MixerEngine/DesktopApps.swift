import CoreAudio

/// What the desktop stands for right now.
///
/// It is not one capture of everything. The engine replaces it with the apps it stands for, each with a tap of its own
/// and the desktop's levels. So each app is heard before it is muted, one can be kept out of a single output, and one
/// that gets a source of its own takes its sound along while the others play on.
struct DesktopApps: Equatable {
    /// Bundle identifiers of what has played since the engine started and is still open. Most processes that could play
    /// something never do.
    var apps: [String] = []
    /// Sources of the apps that are recording from each endpoint's microphone. If it isn't certain who is, the endpoint
    /// isn't listed, and the desktop isn't sent there.
    var listeners: [String: Set<String>] = [:]
}

extension RoutePlan {
    /// The desktop's source, if this plan has one.
    var desktopID: String? {
        sources.first { $0.kind == .desktop }?.id
    }

    /// The same plan with the desktop replaced by those of its apps that have no source of their own.
    func replacingDesktop(with desktop: DesktopApps) -> RoutePlan {
        guard let desktopID else { return self }
        let own = Set(sources.map(\.id))
        let apps = desktop.apps.filter { !own.contains(Self.appID($0)) }
        let sources = sources.filter { $0.id != desktopID } + apps.map { bundleID in
            Source(id: Self.appID(bundleID), kind: .app(bundleID: bundleID, everyCopy: true))
        }
        let outputs = outputs.map { output in
            guard let send = output.sends.first(where: { $0.source == desktopID }) else { return output }
            // An exclusion outlives the app's own source. And an app that records from this microphone would hear
            // itself: on a call, everyone would hear their own voice come back.
            var keptOut: Set<String>? = output.excluded
            if case let .endpoint(id) = output.destination {
                keptOut = desktop.listeners[id].map(output.excluded.union)
            }
            let sends = apps.map(Self.appID).compactMap { id in
                keptOut?.contains(id) == false ? Send(source: id, gain: send.gain) : nil
            }
            return Output(id: output.id, destination: output.destination, gain: output.gain, excluded: output.excluded,
                          sends: output.sends.filter { $0.source != desktopID } + sends)
        }
        return RoutePlan(sources: sources, outputs: outputs)
    }
}

extension MixerEngine {
    /// Hear at once of apps that start to play or record, or stop hearing of it. While nobody watches, any app may
    /// start
    /// to record, so what was known counts for nothing.
    func watchDesktop(_ isWatched: Bool) {
        backend.watchesProcesses = isWatched
        desktop = DesktopApps()
        levels.setListeners([:], processes: [:], from: levels.startLooking())
    }

    /// Apps the desktop stands for. One counts from when it first plays until it quits. If it has been heard, it counts
    /// again as soon as it is back, so it is muted before it makes a sound.
    func desktopApps(_ byApp: [String: [AudioProcess]], processApp: [AudioObjectID: String]) -> DesktopApps {
        guard let desktopID = plan.desktopID else { return DesktopApps() }
        let apps = byApp.compactMap { bundleID, processes -> String? in
            let id = RoutePlan.appID(bundleID)
            let counts = sources[id] != nil || proven.contains(id) || processes.contains(where: \.isPlaying)
            return counts ? bundleID : nil
        }
        let sourceOf = processApp.mapValues(RoutePlan.appID)
        let look = levels.startLooking()
        var listeners: [String: Set<String>] = [:]
        for output in plan.outputs where output.sends.contains(where: { $0.source == desktopID }) {
            guard case let .endpoint(id) = output.destination, backend.isConnected(output.destination),
                  let processes = backend.listeners(to: id) else { continue }
            let known = processes.compactMap { sourceOf[$0] }
            // One that belongs to nobody known may be part of any of them.
            if known.count == processes.count { listeners[id] = Set(known) }
        }
        levels.setListeners(listeners, processes: sourceOf, from: look)
        return DesktopApps(apps: apps.sorted(), listeners: listeners)
    }

    /// Whether a destination should carry the desktop but doesn't, because it isn't certain who is recording from it.
    func isDesktopHeldBack(from destination: RoutePlan.Destination) -> Bool {
        guard case let .endpoint(id) = destination, let desktopID = plan.desktopID, !desktop.apps.isEmpty,
              desktop.listeners[id] == nil else { return false }
        return plan.outputs.contains { output in
            output.destination == destination && output.sends.contains { $0.source == desktopID }
        }
    }

    /// One state for all of the desktop's apps.
    var desktopState: EngineStatus.SourceState {
        let states = plan.desktopID.map(runtimes)?.map(\.state) ?? []
        var problem: String?
        var isMixed = false, isRunning = false
        for state in states {
            switch state {
            case .running: isRunning = true
            case .quiet: isMixed = true
            case let .partial(message):
                isRunning = true
                problem = message
            case let .failed(message): problem = message
            default: break
            }
        }
        if isRunning || isMixed { return problem.map { .partial($0) } ?? (isRunning ? .running : .quiet) }
        if backend.captureAllowed == false || states.contains(.noSignal) { return .noSignal }
        return problem.map { .failed($0) } ?? .waiting
    }

    /// What stands for one of the plan's sources: itself, or each of the desktop's apps.
    func runtimes(of source: String) -> [SourceRuntime] {
        guard source == plan.desktopID else { return sources[source].map { [$0] } ?? [] }
        let own = Set(plan.sources.map(\.id))
        return sources.values.filter { $0.isApp && !own.contains($0.id) }.sorted { $0.id < $1.id }
    }
}
