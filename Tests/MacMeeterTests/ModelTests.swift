import Foundation
@testable import MacMeeter
import MixerEngine
import Synchronization
import Testing

private final class RecordingEngine: EngineControl {
    struct Call {
        let plan: RoutePlan?
        let endpoints: [Endpoint]?
    }

    let calls = Mutex<[Call]>([])

    var last: Call? {
        calls.withLock(\.last)
    }

    var count: Int {
        calls.withLock(\.count)
    }

    func apply(_ plan: RoutePlan?, endpoints: [Endpoint]?) {
        calls.withLock { $0.append(Call(plan: plan, endpoints: endpoints)) }
    }

    func retry() {}
    func reconnect(_: String) {}
    func setBufferFrames(_: Int) {}
    func shutDown(timeout _: Double) {}
}

@MainActor
private struct Rig {
    let suite = "MacMeeterTests." + UUID().uuidString
    let engine = RecordingEngine()
    let model: MixerModel

    init(_ profiles: Profiles = Profiles(hardware: .fixture)) throws {
        let store = try ProfileStore(defaults: #require(UserDefaults(suiteName: suite)), preview: nil)
        store.save(profiles)
        model = MixerModel(store: store, readHardware: { .fixture }, center: NotificationCenter())
        model.attach(engine)
    }

    func close() {
        UserDefaults().removePersistentDomain(forName: suite)
    }
}

@MainActor
@Test func everyEditReachesTheEngineAtOnce() throws {
    let rig = try Rig()
    defer { rig.close() }
    #expect(rig.engine.last?.plan?.sources.isEmpty == true)
    rig.model.profiles.mix.add(.music)
    #expect(rig.engine.last?.plan?.sources.map(\.id) == [Source.music.rawValue])
    for level in [10, 20, 30] {
        rig.model.profiles.mix.setLevel(level, .music, .personal)
        #expect(rig.engine.last?.plan?.outputs.first?.sends.first?.gain == Float(level) / 100)
    }
    let count = rig.engine.count
    // Labels are not the engine's business.
    rig.model.profiles.mix.customize(.personal, name: "Desk", icon: .mixer)
    rig.model.profiles.rename("Renamed")
    #expect(rig.engine.count == count)
}

@MainActor
@Test func statusFromTheEngineIsNotAnEdit() throws {
    let rig = try Rig()
    defer { rig.close() }
    rig.model.profiles.mix.add(.music)
    let count = rig.engine.count
    var report = LiveEngine.Report()
    report.status.sources = [Source.music.rawValue: .notRunning]
    rig.model.receive(report)
    #expect(rig.model.profiles.mix.unavailableReason(.music) == "Not running")
    #expect(rig.engine.count == count)
}

@MainActor
@Test func missingDriverShowsInEveryProfileEvenWhileStopped() throws {
    var library = Profiles.demo(hardware: .fixture)
    let first = library.selected
    library.create("Second", copyCurrent: false)
    library.mix.configureVirtual(.virtual("other"), name: "Other")
    let rig = try Rig(library)
    defer { rig.close() }
    rig.model.setMixing(false)
    var report = LiveEngine.Report()
    #expect(rig.model.profiles.mix.connected(.virtual("other")))
    rig.model.receive(report)
    #expect(!rig.model.profiles.mix.connected(.virtual("other")))
    rig.model.profiles.select(first)
    #expect(!rig.model.profiles.mix.connected(.virtualMic))
    report.driver = .ready
    rig.model.receive(report)
    #expect(rig.model.profiles.mix.connected(.virtualMic))
}

@MainActor
@Test func stoppingLastsAcrossLaunchesAndKeepsMicrophonesPublished() throws {
    let rig = try Rig()
    defer { rig.close() }
    rig.model.setMixing(false)
    #expect(rig.engine.last?.plan == nil)
    #expect(rig.engine.last?.endpoints?.map(\.id) == ["primary"])
    let store = try ProfileStore(defaults: #require(UserDefaults(suiteName: rig.suite)), preview: nil)
    let next = MixerModel(store: store, readHardware: { .fixture }, center: NotificationCenter())
    #expect(!next.isMixing)
    rig.model.setMixing(true)
    #expect(rig.engine.last?.plan != nil)
}

@MainActor
@Test func switchingProfilesIsOneChange() throws {
    var library = Profiles.demo(hardware: .fixture)
    let first = library.selected
    library.create("Second", copyCurrent: false)
    let rig = try Rig(library)
    defer { rig.close() }
    let count = rig.engine.count
    rig.model.profiles.select(first)
    #expect(rig.engine.count == count + 1)
    #expect(rig.engine.last?.plan == rig.model.profiles.mix.routePlan)
    #expect(rig.engine.last?.plan?.sources.count == 5)
}

@MainActor
@Test func noticesOfferAWayForward() throws {
    let rig = try Rig(.demo(hardware: .fixture))
    defer { rig.close() }
    #expect(rig.model.notices.isEmpty)
    var report = LiveEngine.Report()
    report.status.isMixing = true
    report.status.sources = [Source.music.rawValue: .noSignal, Source.chat.rawValue: .severalCopies(2)]
    report.status.outputs = ["room": .failed("Another app has exclusive use of this device.")]
    rig.model.receive(report)
    #expect(rig.model.notices.map(\.id) == ["capture", "copies " + Source.chat.rawValue, "failed room"])
    #expect(rig.model.notices.allSatisfy { !$0.actions.isEmpty })
    rig.model.notices[1].actions[0].perform()
    #expect(rig.engine.last?.plan?.sources.contains { $0.kind == .app(bundleID: "demo.chat", everyCopy: true) } == true)
    rig.model.setMixing(false)
    #expect(rig.model.notices.isEmpty)
}

/// An interface can move its channels without leaving, and only the engine notices.
@MainActor
@Test func channelsThatMovedInPlaceShowUp() throws {
    let suite = "MacMeeterTests." + UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    nonisolated(unsafe) var hardware = Hardware.fixture
    hardware.channelNames[Device.line.id] = ["Mic 1", "Mic 2"]
    let model = MixerModel(store: ProfileStore(defaults: defaults, preview: nil), readHardware: { hardware },
                           center: NotificationCenter())
    let source = Source.input(.line)
    model.profiles.mix.addInput(.line)
    model.profiles.mix.setEnabled(true, source, .virtualMic)
    #expect(model.profiles.mix.usableChannels(source) != nil)
    var report = LiveEngine.Report()
    report.status.isMixing = true
    model.receive(report)
    hardware.channelNames[Device.line.id] = ["Loopback 1", "Loopback 2", "Mic 1", "Mic 2"]
    // Something else changed, and then the interface did.
    report.status.sources[source.rawValue] = .running
    model.receive(report)
    #expect(model.profiles.mix.usableChannels(source) != nil)
    report.deviceChanges += 1
    model.receive(report)
    #expect(model.profiles.mix.unavailableReason(source) == "Choose a channel")
    #expect(Draft(.input(source), of: model.profiles).channelNames.count == 4)
    // It wasn't open when it changed back, so nobody noticed until it was sent somewhere again.
    model.profiles.mix.setInputChannels(.mono(2), of: source)
    #expect(model.profiles.mix.usableChannels(source) == .mono(2))
    hardware.channelNames[Device.line.id] = ["Mic 1", "Mic 2"]
    report.status.sources[source.rawValue] = .failed("Its channels have changed.")
    model.receive(report)
    #expect(model.profiles.mix.unavailableReason(source) == "Choose a channel")
}

/// An app that was just added can wait for a permission prompt, and it plays as usual until someone answers.
@MainActor
@Test func appWithoutAReportMayStillPlayOutside() throws {
    let rig = try Rig(.demo(hardware: .fixture))
    defer { rig.close() }
    let apps = rig.model.profiles.mix.sources.filter { !$0.isInput }
    #expect(rig.model.appsMayPlayOutside)
    var report = LiveEngine.Report()
    report.status.isMixing = true
    report.status.sources = Dictionary(uniqueKeysWithValues: apps.map { ($0.rawValue, .running) })
    rig.model.receive(report)
    #expect(!rig.model.appsMayPlayOutside)
    rig.model.profiles.mix.add(AppInfo(bundleID: "new", name: "New"))
    #expect(rig.model.appsMayPlayOutside && rig.model.profiles.mix.session.waiting == [.app("new")])
    report.status.sources[Source.app("new").rawValue] = .running
    rig.model.receive(report)
    #expect(!rig.model.appsMayPlayOutside)
    // An input is never heard outside.
    var inputs = rig.model.profiles.mix
    apps.forEach { inputs.remove($0) }
    inputs.remove(.app("new"))
    rig.model.profiles.mix = inputs
    rig.model.receive(LiveEngine.Report())
    #expect(!rig.model.appsMayPlayOutside)
}

/// Someone may be about to join a call, going by what the window says is in the mix.
@MainActor
@Test func partlyCapturedAppStillCountsAsPlaying() throws {
    let rig = try Rig(.demo(hardware: .fixture))
    defer { rig.close() }
    rig.model.profiles.mix.setEnabled(true, .music, .virtualMic)
    let summary = rig.model.profiles.mix.summary(.virtualMic)
    #expect(summary.contains("Music"))
    var report = LiveEngine.Report()
    report.driver = .ready
    report.status.isMixing = true
    report.status.sources = [Source.music.rawValue: .partial("The tap would not open.")]
    report.status.outputs = [Bus.virtualMic.key: .partial("Some of its sources couldn’t be connected.")]
    rig.model.receive(report)
    #expect(rig.model.profiles.mix.summary(.virtualMic) == summary)
    #expect(rig.model.profiles.mix.unavailableReason(.music) == nil && rig.model.quittingChangesPlayback)
    #expect(rig.model.notices.map(\.id) == ["failed " + Bus.virtualMic.key, "failed " + Source.music.rawValue])
    #expect(!rig.model.notices.contains { $0.text.contains("silent") })
    #expect(rig.model.appsMayPlayOutside)
    // Nothing of it is in the mix, but the app itself isn't silent either.
    report.status.sources = [Source.music.rawValue: .failed("The tap would not open.")]
    rig.model.receive(report)
    #expect(!rig.model.profiles.mix.summary(.virtualMic).contains("Music") && !rig.model.quittingChangesPlayback)
    #expect(rig.model.notices.last?.text.contains("plays as usual") == true)
    #expect(rig.model.appsMayPlayOutside)
    report.status.sources = [Source.music.rawValue: .waiting]
    rig.model.receive(report)
    #expect(rig.model.appsMayPlayOutside)
    for source in rig.model.profiles.mix.sources {
        report.status.sources[source.rawValue] = .running
    }
    rig.model.receive(report)
    #expect(!rig.model.appsMayPlayOutside)
    // An app that has gone quiet is still muted, so quitting would let it go.
    report.status.sources = [Source.music.rawValue: .quiet]
    rig.model.receive(report)
    #expect(rig.model.quittingChangesPlayback)
}

@MainActor
@Test func quittingWarnsOnlyWhenAnAppWouldChange() throws {
    let rig = try Rig(.demo(hardware: .fixture))
    defer { rig.close() }
    #expect(!rig.model.quittingChangesPlayback)
    var report = LiveEngine.Report()
    report.status.sources = [Source.music.rawValue: .waiting, "input:usb": .running]
    rig.model.receive(report)
    #expect(!rig.model.quittingChangesPlayback)
    report.status.sources[Source.music.rawValue] = .running
    rig.model.receive(report)
    #expect(rig.model.quittingChangesPlayback)
}
