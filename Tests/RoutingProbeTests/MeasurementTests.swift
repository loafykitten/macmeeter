import Foundation
import MixerKernel
@testable import RoutingProbe
import Testing

// The live test decides whether the mixer works, so check that it notices when it doesn't.

private let tones = [997.0, 1499, 2203]
private let level = 0.001

private func quarterSecond(_ gains: [Double], change: (Int, Double) -> Double = { $1 }) -> [Double] {
    (0 ..< 12000).map { frame in
        let sample = zip(tones, gains)
            .reduce(0) { $0 + $1.1 * level * sin(2 * .pi * $1.0 * Double(frame) / 48000 + 0.7) }
        return change(frame, sample)
    }
}

@MainActor
@Test func measuresEachToneAndNothingElse() {
    let reading = Listener.measure(quarterSecond([0.25, 0, 1]), tones, rate: 48000)
    #expect(zip(reading.tones, [0.25, 0, 1]).allSatisfy { abs($0 - $1 * level) < level * 0.001 })
    #expect(reading.residual < level * 0.0001)
}

@MainActor
@Test(arguments: [0, 5000, 11970])
func noticesHalfAMillisecondOfSilence(at start: Int) {
    let samples = quarterSecond([1, 0, 0]) { frame, sample in (start ..< start + 24).contains(frame) ? 0 : sample }
    #expect(Listener.measure(samples, tones, rate: 48000).residual > level * 0.025)
}

@MainActor
@Test func noticesASkipAndAClick() {
    let whole = quarterSecond([1, 0, 0])
    // Seven frames missing, as after a small resync.
    let skipped = Array(whole[..<6000] + whole[6007...]) + whole.suffix(7)
    #expect(Listener.measure(skipped, tones, rate: 48000).residual > level * 0.03)
    let clicked = quarterSecond([1, 0, 0]) { frame, sample in frame == 6000 ? sample + level * 5 : sample }
    #expect(Listener.measure(clicked, tones, rate: 48000).residual > level * 0.03)
}

@MainActor
@Test func countsRoutesThatStopOrStartOver() {
    var send = mm_send_stats()
    send.running = true
    send.starts = 1
    var watch = RouteWatch()
    for _ in 0 ..< 3 {
        watch.observe([send])
    }
    #expect(watch.interruptions == 0)
    // Rebuilt: a new route that counts from the beginning again.
    send.starts = 0
    watch.observe([send])
    #expect(watch.interruptions == 1)
    send.dropouts = 1
    watch.observe([send])
    watch.observe(nil)
    watch.observe([])
    #expect(watch.interruptions == 4)
}
