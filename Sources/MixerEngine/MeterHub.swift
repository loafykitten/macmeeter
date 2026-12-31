import MixerKernel
import Synchronization

/// Lets the interface read levels while the engine opens and closes units on its own thread.
/// The audio threads never touch this lock.
package final class MeterHub: Sendable {
    private struct Taps: @unchecked Sendable {
        var sources: [String: [OpaquePointer]] = [:]
        var outputs: [String: OpaquePointer] = [:]
    }

    package struct Levels: Equatable {
        package var sources: [String: Float] = [:]
        package var outputs: [String: Float] = [:]

        package init(sources: [String: Float] = [:], outputs: [String: Float] = [:]) {
            self.sources = sources
            self.outputs = outputs
        }
    }

    private let taps = Mutex(Taps())

    package init() {}

    /// Call before freeing anything the last update listed.
    func update(sources: [String: [OpaquePointer]], outputs: [String: OpaquePointer]) {
        let new = Taps(sources: sources, outputs: outputs)
        taps.withLock { $0 = new }
    }

    /// The highest levels since the last call: sources before their sends, outputs after their master.
    package func take() -> Levels {
        taps.withLock { taps in
            Levels(
                sources: taps.sources.mapValues { $0.reduce(0) { max($0, mm_capture_take_peak($1)) } },
                outputs: taps.outputs.mapValues { mm_output_take_peak($0) }
            )
        }
    }
}
