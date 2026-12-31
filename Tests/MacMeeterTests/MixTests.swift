@testable import MacMeeter
import Testing

@Test func independentSendsAndOutputs() {
    var mix = Mix.demo(using: .fixture)
    #expect(mix.gain(.input(.capture), .personal) == 0.6375)
    #expect(mix.gain(.input(.capture), .room) == 0.18)
    mix.setLevel(20, .input(.capture), .personal)
    mix.setOutputLevel(50, .personal)
    #expect(mix.gain(.input(.capture), .personal) == 0.1)
    #expect(mix.gain(.input(.capture), .room) == 0.18)
    #expect(mix.gain(.music, .personal) == 0.325)
    mix.toggleMute(.personal)
    #expect(mix.gain(.input(.capture), .personal) == 0)
    #expect(mix.gain(.input(.capture), .room) == 0.18)
    mix.toggleMute(.input(.capture))
    #expect(mix.buses.allSatisfy { mix.gain(.input(.capture), $0) == 0 })
}

@Test func disablingAndMutingRetainTheLevel() {
    var mix = Mix.demo(using: .fixture)
    mix.setLevel(21, .music, .room)
    mix.setEnabled(false, .music, .room)
    #expect(mix.send(.music, .room) == Send(enabled: false, level: 21))
    #expect(mix.gain(.music, .room) == 0)
    mix.setEnabled(true, .music, .room)
    mix.toggleMute(.music)
    #expect(mix.send(.music, .room).enabled)
    mix.toggleMute(.music)
    #expect(mix.gain(.music, .room) == 0.126)
    mix.setLevel(-5, .music, .room)
    #expect(mix.send(.music, .room) == Send(enabled: true, level: 0))
    mix.setOutputLevel(130, .room)
    #expect(mix.busMix(.room).level == 100)
}

@Test func callCannotHearItsReturn() {
    var mix = Mix.demo(using: .fixture)
    mix.configureVirtual(.virtualMic, name: "Mic", excluding: [.chat])
    mix.setEnabled(true, .input(.capture), .virtualMic)
    mix.setEnabled(true, .chat, .virtualMic)
    mix.setLevel(100, .chat, .virtualMic)
    #expect(!mix.send(.chat, .virtualMic).enabled)
    #expect(mix.gain(.chat, .virtualMic) == 0)
    #expect(mix.summary(.virtualMic) == "Microphone + Capture Card")
    mix.setLevel(0, .input(.capture), .virtualMic)
    #expect(mix.summary(.virtualMic) == "Microphone")
    mix.toggleMute(.input(.interface))
    #expect(mix.summary(.virtualMic) == "Silence")
    mix.toggleMute(.virtualMic)
    #expect(mix.summary(.virtualMic) == "Muted")
    mix.session.disconnected.insert(.virtualMic)
    #expect(mix.summary(.virtualMic) == "Not connected")
}

@Test func newSourcesArePrivateByDefault() {
    var mix = Mix(hardware: .fixture)
    for app in AppInfo.demo {
        let source = Source.app(app.bundleID)
        mix.add(app)
        #expect(mix.send(source, .personal).enabled)
        #expect(!mix.send(source, .virtualMic).enabled)
        #expect(!mix.send(source, .room).enabled)
    }
    mix.setEnabled(true, .music, .virtualMic)
    mix.remove(.music)
    #expect(!mix.sources.contains(.music))
    mix.add(.music)
    #expect(mix.gain(.music, .virtualMic) == 0)
}

@Test func noFallbackWhenDevicesDisappear() {
    var mix = Mix.demo(using: .fixture)
    mix.assign(.speakers, to: .personal)
    mix.assign(.display, to: .virtualMic)
    #expect(mix.busMix(.personal).device == .interface)
    #expect(mix.busMix(.room).device == .speakers)
    #expect(mix.busMix(.virtualMic).device == nil)
    mix.setEnabled(true, .input(.capture), .virtualMic)
    mix.session.missingOutput = .interface
    #expect(mix.gain(.chat, .personal) == 0)
    #expect(mix.gain(.chat, .room) == 0)
    #expect(mix.summary(.virtualMic) == "Capture Card")
    mix.session.disconnected.insert(.virtualMic)
    #expect(mix.gain(.input(.capture), .virtualMic) == 0)
    mix.session.missingOutput = nil
    #expect(mix.gain(.chat, .personal) == 0.765)
    mix.assign(.display, to: .personal)
    #expect(mix.busMix(.personal).device == .display)
}

@Test func appLifecycleAndPermissionDoNotAffectHardware() {
    var mix = Mix.demo(using: .fixture)
    mix.session.stopped.insert(.music)
    #expect(mix.gain(.music, .personal) == 0)
    mix.session.stopped.remove(.music)
    #expect(mix.gain(.music, .personal) > 0)
    mix.session.captureAllowed = false
    #expect(mix.gain(.music, .room) == 0)
    #expect(mix.gain(.input(.interface), .virtualMic) == 0.765)
    mix.session.captureAllowed = true
    #expect(mix.gain(.music, .room) == 0.27)
}

@Test func suggestedVirtualNamesSkipThoseInUse() {
    var mix = Mix()
    #expect(mix.suggestedVirtualName == "Virtual Mic 2")
    mix.configureVirtual(.virtual("custom"), name: "virtual mic 3")
    #expect(mix.suggestedVirtualName == "Virtual Mic 4")
}
