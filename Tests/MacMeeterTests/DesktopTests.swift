import Foundation
@testable import MacMeeter
import MixerEngine
import Testing

@Test func desktopIsOneSourceBetweenAppsAndInputs() throws {
    var mix = Mix(hardware: .fixture)
    mix.addDesktop()
    mix.addDesktop()
    mix.addInput(.capture)
    mix.add(.music)
    #expect(mix.sources == [.music, .desktop, .input(.capture)])
    #expect(mix.inputCount == 1 && !Source.desktop.isInput && Source.desktop.bundleID == nil)
    // Like an app, it starts on the first output only.
    #expect(mix.send(.desktop, .personal) == Send(enabled: true, level: 100))
    #expect(mix.buses.filter { mix.send(.desktop, $0).enabled } == [.personal])
    let plan = mix.routePlan
    #expect(plan.problem == nil)
    #expect(plan.sources.first { $0.id == Source.desktop.rawValue }?.kind == .desktop)
    #expect(plan.outputs.first?.sends.map(\.source).contains(Source.desktop.rawValue) == true)

    let saved = try JSONDecoder().decode(Mix.self, from: JSONEncoder().encode(mix))
    #expect(saved.sources == mix.sources && saved.name(.desktop) == "Desktop audio")
    mix.remove(.desktop)
    #expect(!mix.hasDesktop && mix.sources == [.music, .input(.capture)])
}

@Test func desktopCanBeExcludedFromAMicrophone() {
    var mix = Mix(hardware: .fixture)
    mix.addDesktop()
    mix.setEnabled(true, .desktop, .virtualMic)
    #expect(mix.summary(.virtualMic) == "Desktop audio")
    mix.configureVirtual(.virtualMic, name: "Mic", excluding: [.desktop])
    mix.setEnabled(true, .desktop, .virtualMic)
    #expect(mix.summary(.virtualMic) == "Silence")
    #expect(mix.routePlan.problem == nil)
}

/// The engine recognises an app by this name when it leaves the desktop for a source of its own.
@Test func appsGoByTheSameNameInTheEngine() {
    #expect(Source.app("a.b").rawValue == RoutePlan.appID("a.b"))
    #expect(Source.app("a.b").rawValue == "app:a.b")
    #expect(Source(rawValue: "app:a.b").bundleID == "a.b")
}

@MainActor
@Test func desktopShowsWhatTheEngineSays() {
    var mix = Mix(hardware: .fixture)
    mix.addDesktop()
    func state(_ reported: EngineStatus.SourceState) -> SourceState {
        var report = LiveEngine.Report()
        report.driver = .ready
        report.status.isMixing = true
        report.status.sources = [Source.desktop.rawValue: reported]
        mix.session = Session(report: report, mix: mix)
        return SourceState(source: .desktop, mix: mix, animate: false)
    }
    #expect(state(.running).note == nil && state(.running).unavailableReason == nil)
    #expect(state(.waiting).note == .waiting)
    #expect(state(.noSignal).unavailableReason == "Not captured")
    #expect(state(.failed("No.")).unavailableReason == "Couldn’t open")
}
