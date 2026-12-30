import AVFoundation

// A stand-in for an ordinary app: it plays one quiet, steady tone to the default output until it is told to stop.
// SIGUSR1 pauses it and SIGUSR2 resumes it.

func argument(_ name: String) -> Double? {
    guard let index = CommandLine.arguments.firstIndex(of: name),
          index + 1 < CommandLine.arguments.count else { return nil }
    return Double(CommandLine.arguments[index + 1])
}

let frequency = argument("--frequency") ?? 997
let level = Float(argument("--level") ?? 0.001)
let engine = AVAudioEngine()
let rate = engine.outputNode.outputFormat(forBus: 0).sampleRate
nonisolated(unsafe) var frame = 0.0
let source = AVAudioSourceNode { _, _, count, buffers in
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
