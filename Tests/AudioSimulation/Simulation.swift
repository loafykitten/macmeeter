import CoreAudio
import Foundation
import MixerKernel

/// Devices on independent clocks, run in callback order without real time or real hardware.
package final class Simulation {
    package private(set) var devices: [SimulatedDevice] = []
    /// Seconds since the simulation began.
    package private(set) var now = 0.0

    package init() {}

    package func add(_ device: SimulatedDevice) {
        device.start(at: now)
        devices.append(device)
    }

    package func remove(_ device: SimulatedDevice) {
        devices.removeAll { $0 === device }
    }

    package func run(_ seconds: Double) {
        let end = now + seconds
        while let next = devices.min(by: { $0.nextCallback < $1.nextCallback }), next.nextCallback <= end {
            now = next.nextCallback
            next.fire()
        }
        now = end
    }

    package static func ticks(_ seconds: Double) -> UInt64 {
        UInt64((seconds + 1000) * mm_host_ticks_per_second())
    }
}

package class SimulatedDevice {
    package let nominalRate: Double
    package let actualRate: Double
    /// Frames per callback. A change takes effect after the callback that is due.
    package var block: Int
    /// The most a callback may run late, in seconds.
    let jitter: Double
    package private(set) var frame = 0
    private var origin = 0.0
    private var random = SplitMix(seed: 7)
    package private(set) var nextCallback = 0.0
    private var due = 0.0
    private var next = 0

    init(rate: Double, drift ppm: Double = 0, block: Int = 512, jitter: Double = 0) {
        nominalRate = rate
        actualRate = rate * (1 + ppm / 1_000_000)
        self.block = block
        self.jitter = jitter
    }

    func start(at time: Double) {
        origin = time - Double(frame) / actualRate
        schedule()
    }

    private func schedule() {
        next = block
        due = origin + Double(frame + next) / actualRate
        nextCallback = due + jitter * random.next()
    }

    func fire() {
        callback(frame: frame, count: next, dueAt: due, now: nextCallback)
        frame += next
        schedule()
    }

    /// Skip ahead, as a device does after an overload.
    package func skip(_ frames: Int) {
        frame += frames
        schedule()
    }

    /// Count from zero again, as a device that restarted does. Call while it isn't running.
    package func resetClock() {
        frame = 0
    }

    func callback(frame _: Int, count _: Int, dueAt _: Double, now _: Double) {}

    func timestamp(frame: Int, at time: Double) -> AudioTimeStamp {
        var stamp = AudioTimeStamp()
        stamp.mSampleTime = Double(frame)
        stamp.mHostTime = Simulation.ticks(time)
        stamp.mRateScalar = nominalRate / actualRate
        stamp.mFlags = [.sampleTimeValid, .hostTimeValid, .rateScalarValid]
        return stamp
    }
}

/// Plays `signal` into a capture. The signal is a function of the source's own frame count.
package final class SimulatedSource: SimulatedDevice {
    package let capture: OpaquePointer
    private let owned: Bool
    private let channels: Int
    package var signal: (Double, Int) -> Float

    package init(rate: Double, drift: Double = 0, block: Int = 512, jitter: Double = 0, channels: Int = 2,
                 left: Int = 0, right: Int = 1, signal: @escaping (Double, Int) -> Float) {
        self.channels = channels
        self.signal = signal
        let stride = UInt32(channels)
        capture = mm_capture_create(rate, mm_channel(buffer: 0, offset: UInt32(left), stride: stride),
                                    mm_channel(buffer: 0, offset: UInt32(right), stride: stride))!
        owned = true
        super.init(rate: rate, drift: drift, block: block, jitter: jitter)
    }

    /// Feed a capture that belongs to someone else, and outlives this.
    package init(feeding capture: OpaquePointer, drift: Double = 0, block: Int = 512, channels: Int = 2,
                 signal: @escaping (Double, Int) -> Float) {
        self.channels = channels
        self.signal = signal
        self.capture = capture
        owned = false
        super.init(rate: mm_capture_sample_rate(capture), drift: drift, block: block)
    }

    override func callback(frame: Int, count: Int, dueAt due: Double, now: Double) {
        var samples = [Float](repeating: 0, count: count * channels)
        for index in 0 ..< count {
            let time = Double(frame + index) / nominalRate
            for channel in 0 ..< channels {
                samples[index * channels + channel] = signal(time, channel)
            }
        }
        // The first frame of the block was captured a block before the callback was due.
        let stamp = timestamp(frame: frame, at: due - Double(count) / actualRate)
        withBuffers(&samples, channels: channels) { list in
            withUnsafePointer(to: stamp) { mm_capture_process(capture, list, $0, Simulation.ticks(now)) }
        }
    }

    deinit { if owned { mm_capture_free(capture) } }
}

package final class SimulatedOutput: SimulatedDevice {
    package let output: OpaquePointer
    package private(set) var left: [Float] = []
    package private(set) var right: [Float] = []
    private let owned: Bool
    private var sends: [OpaquePointer] = []

    package init(rate: Double, drift: Double = 0, block: Int = 512, jitter: Double = 0, gain: Float = 1) {
        output = Self.makeMixer(rate: rate)
        owned = true
        mm_output_set_gain(output, gain)
        super.init(rate: rate, drift: drift, block: block, jitter: jitter)
    }

    /// Play a mixer that belongs to someone else, and outlives this.
    package init(playing output: OpaquePointer, drift: Double = 0, block: Int = 512) {
        self.output = output
        owned = false
        super.init(rate: mm_output_sample_rate(output), drift: drift, block: block)
    }

    package static func makeMixer(rate: Double) -> OpaquePointer {
        mm_output_create(rate, mm_channel(buffer: 0, offset: 0, stride: 2), mm_channel(buffer: 0, offset: 1, stride: 2),
                         false)!
    }

    @discardableResult
    package func connect(_ source: SimulatedSource, gain: Float = 1) -> OpaquePointer {
        let send = mm_send_create(source.capture, nominalRate)!
        mm_send_set_gain(send, gain)
        sends.append(send)
        publish()
        return send
    }

    package func disconnect(_ send: OpaquePointer) {
        sends.removeAll { $0 == send }
        publish()
        mm_send_free(send)
    }

    private func publish() {
        precondition(sends.withUnsafeBufferPointer { mm_output_set_sends(output, $0.baseAddress, UInt32($0.count)) })
    }

    override func callback(frame: Int, count: Int, dueAt due: Double, now: Double) {
        var samples = [Float](repeating: .nan, count: count * 2)
        // Played one block after the callback was due.
        let stamp = timestamp(frame: frame, at: due + Double(count) / actualRate)
        withBuffers(&samples, channels: 2) { list in
            withUnsafePointer(to: stamp) { mm_output_process(output, list, $0, Simulation.ticks(now)) }
        }
        for index in 0 ..< count {
            left.append(samples[index * 2])
            right.append(samples[index * 2 + 1])
        }
    }

    package func forget() {
        left.removeAll(keepingCapacity: true)
        right.removeAll(keepingCapacity: true)
    }

    deinit {
        guard owned else { return }
        _ = mm_output_set_sends(output, nil, 0)
        sends.forEach(mm_send_free)
        mm_output_free(output)
    }
}

package func withBuffers(
    _ samples: inout [Float],
    channels: Int,
    _ body: (UnsafeMutablePointer<AudioBufferList>) -> Void
) {
    samples.withUnsafeMutableBytes { bytes in
        var list = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(
            mNumberChannels: UInt32(channels), mDataByteSize: UInt32(bytes.count), mData: bytes.baseAddress
        ))
        body(&list)
    }
}

package struct SplitMix {
    private var seed: UInt64

    package init(seed: UInt64) {
        self.seed = seed
    }

    /// From 0 up to 1.
    package mutating func next() -> Double {
        seed &+= 0x9E37_79B9_7F4A_7C15
        var value = seed
        value = (value ^ (value >> 30)) &* 0xBF58_476D_1CE4_E5B9
        value = (value ^ (value >> 27)) &* 0x94D0_49BB_1331_11EB
        return Double((value ^ (value >> 31)) >> 11) / Double(1 << 53)
    }
}

// MARK: Signals and measurement

package func tone(_ frequency: Double, _ amplitude: Float = 0.5) -> (Double, Int) -> Float {
    { time, _ in amplitude * Float(sin(2 * .pi * frequency * time)) }
}

/// The best-fitting sine at `frequency`, and the RMS of everything that isn't it.
package func measure(_ samples: some Collection<Float>, frequency: Double,
                     rate: Double) -> (amplitude: Double, residual: Double) {
    // Least squares on [sin, cos, 1], so the window need not hold whole cycles.
    var matrix = [[Double]](repeating: [Double](repeating: 0, count: 4), count: 3)
    let step = 2 * Double.pi * frequency / rate
    for (index, sample) in samples.enumerated() {
        let basis = [sin(step * Double(index)), cos(step * Double(index)), 1]
        for row in 0 ..< 3 {
            for column in 0 ..< 3 {
                matrix[row][column] += basis[row] * basis[column]
            }
            matrix[row][3] += basis[row] * Double(sample)
        }
    }
    for pivot in 0 ..< 3 {
        for row in 0 ..< 3 where row != pivot {
            let factor = matrix[row][pivot] / matrix[pivot][pivot]
            for column in pivot ..< 4 {
                matrix[row][column] -= factor * matrix[pivot][column]
            }
        }
    }
    let fit = (0 ..< 3).map { matrix[$0][3] / matrix[$0][$0] }
    var residual = 0.0
    for (index, sample) in samples.enumerated() {
        let value = fit[0] * sin(step * Double(index)) + fit[1] * cos(step * Double(index)) + fit[2]
        residual += pow(Double(sample) - value, 2)
    }
    return (hypot(fit[0], fit[1]), sqrt(residual / Double(samples.count)))
}

/// The largest step between neighbouring samples. A click shows up as a step the signal could not make.
package func largestStep(_ samples: some Collection<Float>) -> Float {
    zip(samples, samples.dropFirst()).reduce(0) { max($0, abs($1.1 - $1.0)) }
}

package func peak(_ samples: some Collection<Float>) -> Float {
    samples.reduce(0) { max($0, abs($1)) }
}
