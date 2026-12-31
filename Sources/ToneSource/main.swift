import AVFoundation

// A stand-in for an ordinary app: it plays one quiet, steady tone to the default output until it is told to stop.
// SIGUSR1 pauses it and SIGUSR2 resumes it.

func argument(_ name: String) -> Double? {
    let arguments = CommandLine.arguments
    guard let index = arguments.firstIndex(of: name), index + 1 < arguments.count else { return nil }
    return Double(arguments[index + 1])
}

/// Made outside the main actor, because the audio thread calls it.
nonisolated func makeTone(frequency: Double, level: Float, rate: Double) -> AVAudioSourceNode {
    nonisolated(unsafe) var frame = 0.0
    return AVAudioSourceNode { @Sendable _, _, count, buffers in
        let list = UnsafeMutableAudioBufferListPointer(buffers)
        for index in 0 ..< Int(count) {
            let sample = level * Float(sin(2 * .pi * frequency * (frame + Double(index)) / rate))
            for buffer in list {
                buffer.mData?.assumingMemoryBound(to: Float.self)[index] = sample
            }
        }
        frame += Double(count)
        return noErr
    }
}

let engine = AVAudioEngine()
let rate = engine.outputNode.outputFormat(forBus: 0).sampleRate
let source = makeTone(frequency: argument("--frequency") ?? 997, level: Float(argument("--level") ?? 0.001), rate: rate)
engine.attach(source)
engine.connect(source, to: engine.mainMixerNode, format: AVAudioFormat(standardFormatWithSampleRate: rate, channels: 2))
try engine.start()

for signal in [SIGUSR1, SIGUSR2] {
    Darwin.signal(signal, SIG_IGN)
}

let pause = DispatchSource.makeSignalSource(signal: SIGUSR1, queue: .main)
pause.setEventHandler { engine.pause() }
pause.resume()
let resume = DispatchSource.makeSignalSource(signal: SIGUSR2, queue: .main)
resume.setEventHandler { try? engine.start() }
resume.resume()
dispatchMain()
