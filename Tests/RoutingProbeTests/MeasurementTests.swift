import Foundation
import MixerEngine
import MixerKernel
@testable import RoutingProbe
import Testing

// The live test decides whether the mixer works, so check that it notices when it doesn't.

private let tones = [997.0, 1499, 2203]
private let level = 0.001

private func stretch(_ gains: [Double], change: (Int, Double) -> Double = { $1 }) -> [Double] {
    (0 ..< 6000).map { frame in
        let sample = zip(tones, gains)
            .reduce(0) { $0 + $1.1 * level * sin(2 * .pi * $1.0 * Double(frame) / 48000 + 0.7) }
        return change(frame, sample)
    }
}

@MainActor private let fit = ToneFit(tones, frames: 6000, rate: 48000)

/// The levels the long run uses: a quarter on one output, a half on the other, with or without the third app.
private let mixes: [[Double]] = [[0.25, 0, 0], [0.25, 0, 1], [0, 0.5, 0], [0, 0.5, 1]]

@MainActor
private func passes(_ samples: [Double], _ gains: [Double]) -> Bool {
    fit.measure(samples).matches(gains.map { $0 * level })
}

@MainActor
@Test(arguments: mixes)
func cleanMixPasses(gains: [Double]) {
    #expect(passes(stretch(gains), gains))
    // 200 parts per million apart, as two devices' clocks can be.
    let drifting = (0 ..< 6000).map { frame in
        zip(tones, gains).reduce(0) {
            $0 + $1.1 * level * sin(2 * .pi * $1.0 * 1.0002 * Double(frame) / 48000 + 0.7)
        }
    }
    #expect(passes(drifting, gains))
}

/// From one missing 32-frame block up to a long one, wherever it falls, in each mix.
@MainActor
@Test(arguments: mixes, [32, 128, 256, 1024])
func missingBlocksFail(gains: [Double], frames: Int) {
    for start in stride(from: 0, through: 6000 - frames, by: 331) {
        let samples = stretch(gains) { frame, sample in
            // The mix drops out. The third app plays on, because it isn't part of it.
            guard (start ..< start + frames).contains(frame) else { return sample }
            return gains[2] * level * sin(2 * .pi * tones[2] * Double(frame) / 48000 + 0.7)
        }
        #expect(!passes(samples, gains), "missing \(frames) at \(start)")
    }
}

@MainActor
@Test(arguments: mixes)
func skipsClicksAndWrongLevelsFail(gains: [Double]) {
    let whole = stretch(gains)
    #expect(!passes(Array(whole[..<3000] + whole[3007...]) + whole.suffix(7), gains))
    #expect(!passes(stretch(gains) { frame, sample in frame == 3000 ? sample + level : sample }, gains))
    #expect(!passes(stretch(gains.map { $0 * 1.05 }), gains))
    #expect(!passes(stretch([0, 0, 0]), gains))
    // Something that shouldn't be here at all.
    #expect(!passes(stretch([0.25, 0.5, gains[2]]), gains))
}

@MainActor
@Test func countsRoutesThatStopOrAreReplaced() {
    func route(_ id: Int, starts: UInt64 = 1, dropouts: UInt64 = 0, running: Bool = true) -> [OutputStatistics.Route] {
        var send = mm_send_stats()
        send.running = running
        send.starts = starts
        send.dropouts = dropouts
        return [OutputStatistics.Route(id: id, source: "app", send: send)]
    }
    var watch = RouteWatch()
    for _ in 0 ..< 3 {
        watch.observe(route(1))
    }
    #expect(watch.interruptions == 0)
    // Replaced between two looks by one with exactly the same counts.
    watch.observe(route(2))
    #expect(watch.interruptions == 1)
    watch.observe(route(2, starts: 2, dropouts: 1))
    watch.observe(route(2, starts: 2, dropouts: 1, running: false))
    watch.observe(nil)
    watch.observe([])
    #expect(watch.interruptions == 5)
}
