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
    /// Which of them are recording from each endpoint's microphone.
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
            var listeners: Set<String> = []
            if case let .endpoint(id) = output.destination { listeners = desktop.listeners[id] ?? [] }
            let sends = apps.compactMap { bundleID -> Send? in
                // An exclusion outlives the app's own source. And an app that records from this microphone would hear
                // itself: on a call, everyone would hear their own voice come back.
                let id = Self.appID(bundleID)
                guard !output.excluded.contains(id), !listeners.contains(bundleID) else { return nil }
                return Send(source: id, gain: send.gain)
            }
            return Output(id: output.id, destination: output.destination, gain: output.gain, excluded: output.excluded,
                          sends: output.sends.filter { $0.source != desktopID } + sends)
        }
        return RoutePlan(sources: sources, outputs: outputs)
    }
}

extension MixerEngine {
    /// Apps the desktop stands for. One counts from when it first plays until it quits. If it has been heard, it counts
    /// again as soon as it is back, so it is muted before it makes a sound.
    func desktopApps(_ byApp: [String: [AudioProcess]], processApp: [AudioObjectID: String]) -> DesktopApps {
        guard let desktopID = plan.desktopID else { return DesktopApps() }
        let apps = byApp.compactMap { bundleID, processes -> String? in
            let id = RoutePlan.appID(bundleID)
            let counts = sources[id] != nil || proven.contains(id) || processes.contains(where: \.isPlaying)
            return counts ? bundleID : nil
        }
        var listeners: [String: Set<String>] = [:]
        for output in plan.outputs where output.sends.contains(where: { $0.source == desktopID }) {
            guard case let .endpoint(id) = output.destination, backend.isConnected(output.destination) else { continue }
            listeners[id] = Set(backend.listeners(to: id).compactMap { processApp[$0] })
        }
        return DesktopApps(apps: apps.sorted(), listeners: listeners)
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
