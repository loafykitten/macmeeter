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
@Test func countsEverythingAListenerCouldNotice() {
    /// A healthy output after `step` looks.
    func healthy(_ step: UInt64, output: Int = 1, route: Int = 1) -> OutputStatistics {
        var send = mm_send_stats()
        send.running = true
        send.starts = 1
        var capture = mm_capture_stats()
        capture.frames = 24000 * step
        var mixer = mm_output_stats()
        mixer.callbacks = 94 * step
        mixer.busy_ticks = 1000 * step
        return OutputStatistics(
            id: output,
            mixer: mixer,
            routes: [.init(id: route, source: "a", send: send, capture: capture)]
        )
    }
    func changed(_ from: OutputStatistics,
                 _ change: (inout mm_send_stats, inout mm_capture_stats) -> Void) -> OutputStatistics {
        var send = from.routes[0].send, capture = from.routes[0].capture
        change(&send, &capture)
        return OutputStatistics(id: from.id, mixer: from.mixer,
                                routes: [.init(id: from.routes[0].id, source: "a", send: send, capture: capture)])
    }
    func interruptions(_ sequence: [OutputStatistics?]) -> Int {
        var watch = RouteWatch()
        sequence.forEach { watch.observe($0) }
        return watch.interruptions
    }
    #expect(interruptions([healthy(1), healthy(2), healthy(3)]) == 0)
    // Replaced between two looks, by something that counts from the beginning with the same numbers.
    #expect(interruptions([healthy(5), healthy(1, route: 2)]) == 1)
    #expect(interruptions([healthy(5), healthy(1, output: 2, route: 2)]) == 1)
    // A block the input skipped, which the mixer fills with silence and plays straight through.
    #expect(interruptions([healthy(1), changed(healthy(2)) { $1.gaps = 1 }]) == 1)
    #expect(interruptions([healthy(1), changed(healthy(2)) { send, _ in send.dropouts = 1 }]) == 1)
    #expect(interruptions([healthy(1), changed(healthy(2)) { send, _ in send.starts = 2 }]) == 1)
    #expect(interruptions([healthy(1), changed(healthy(2)) { send, _ in send.running = false }]) == 1)
    // Nothing moved at all.
    #expect(interruptions([healthy(2), healthy(2)]) == 1)
    #expect(interruptions([healthy(1), nil, healthy(3)]) == 1)
    var watch = RouteWatch()
    [healthy(8), healthy(9), healthy(1, output: 2, route: 2), healthy(2, output: 2, route: 2)]
        .forEach { watch.observe($0) }
    #expect(watch.frames == 48000 && watch.callbacks == 188 && watch.interruptions == 1)
}
