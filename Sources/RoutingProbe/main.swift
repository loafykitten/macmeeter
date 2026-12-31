import AppKit
import CoreAudio
import MixerEngine
import MixerKernel

// The live audio test: two apps, two outputs, one bystander, real devices. Run it with scripts/live-test.sh.
//
//   list                                     show devices and audio apps, without opening anything
//   run --minutes N --first UID --second UID --report FILE
//       --loopback                           also measure what the default output really plays, if it can offer that.
//                                            Its tones are faintly audible
//   devices --input UID --outputs UID[;UID…] --minutes N --report FILE
//                                            real devices only; captures no apps
//   hold --first UID --second UID            mix until killed, for the force-quit check

let arguments = CommandLine.arguments
setvbuf(stdout, nil, _IOLBF, 0)
func option(_ name: String) -> String? {
    guard let index = arguments.firstIndex(of: name), index + 1 < arguments.count else { return nil }
    return arguments[index + 1]
}

func pause(_ seconds: Double) async {
    try? await Task.sleep(for: .seconds(seconds))
}

/// Peak level of the test tones. At 110 dB under full scale nobody can hear them, whatever the headphones, and digital
/// measurement doesn't mind. The loopback check has to pick them out from other apps' sound, so it needs 60 dB, and
/// that can be heard through a sensitive interface.
let level = arguments.contains("--loopback") ? 0.001 : 0.00000316
let folder = Bundle.main.bundleURL.deletingLastPathComponent()
let first = ToneApp(name: "ToneOne", frequency: 997, level: level, folder: folder)
let second = ToneApp(name: "ToneTwo", frequency: 1499, level: level, folder: folder)
let bystander = ToneApp(name: "ToneThree", frequency: 2203, level: level, folder: folder)
let tones = [first, second, bystander]

func plan(_ one: String, _ two: String, gains: (Float, Float), outputs: (Float, Float) = (1, 1)) -> RoutePlan {
    RoutePlan(
        sources: [first, second].map { .init(id: $0.bundleID, kind: .app(bundleID: $0.bundleID, everyCopy: false)) },
        outputs: [
            .init(
                id: "one",
                destination: .device(uid: one),
                gain: outputs.0,
                sends: [.init(source: first.bundleID, gain: gains.0)]
            ),
            .init(
                id: "two",
                destination: .device(uid: two),
                gain: outputs.1,
                sends: [.init(source: second.bundleID, gain: gains.1)]
            )
        ]
    )
}

func list() {
    print("Inputs")
    for device in (try? AudioHardwareSystem.shared.devices) ?? [] {
        let channels = ((try? device.inputStreamConfiguration) ?? []).reduce(0) { $0 + $1.mNumberChannels }
        guard channels > 0, let uid = try? device.uid, let name = try? device.name else { continue }
        print("\(uid)\t\(name)\t\(channels) channels")
    }
    print("\nOutputs")
    for device in (try? AudioHardwareSystem.shared.devices) ?? [] {
        let outputs = ((try? device.outputStreamConfiguration) ?? []).map(\.mNumberChannels)
        guard !outputs.isEmpty, let uid = try? device.uid, let name = try? device.name else { continue }
        print("\(uid)\t\(name)\t\((try? device.nominalSampleRate) ?? 0) Hz")
    }
    print("\nApps")
    for process in ProcessDirectory().read().filter(\.app.isApp).sorted(by: { $0.app.name < $1.app.name }) {
        print("\(process.app.bundleID)\t\(process.app.name)\(process.isPlaying ? "\tplaying" : "")")
    }
}

func hold(_ one: String, _ two: String) async {
    let engine = LiveEngine(bufferFrames: 256) { print($0.status) }
    engine.apply(plan(one, two, gains: (0.5, 0.5)), endpoints: nil)
    while true {
        await pause(60)
    }
}

switch arguments.dropFirst().first {
case "list":
    list()
case "hold":
    guard let one = option("--first"), let two = option("--second") else { exit(64) }
    await hold(one, two)
case "run":
    guard let one = option("--first"), let two = option("--second"), one != two, let file = option("--report") else {
        print("run needs --first, --second and --report")
        exit(64)
    }
    do {
        let test = try LiveTest(first: one, second: two, usesLoopback: arguments.contains("--loopback"))
        let minutes = Double(option("--minutes") ?? "1") ?? 1
        let failures = try await test.run(minutes: minutes, to: URL(filePath: file))
        exit(failures == 0 ? 0 : 1)
    } catch {
        tones.forEach { $0.quit() }
        print("Stopped: \(error.localizedDescription)")
        exit(2)
    }
case "devices":
    guard let input = option("--input"), let list = option("--outputs"), let file = option("--report") else {
        print("devices needs --input, --outputs and --report")
        exit(64)
    }
    do {
        let test = DeviceTest(input: input, outputs: list.split(separator: ";").map(String.init))
        let minutes = Double(option("--minutes") ?? "1") ?? 1
        let failures = try await test.run(minutes: minutes, to: URL(filePath: file))
        exit(failures == 0 ? 0 : 1)
    } catch {
        print("Stopped: \(error.localizedDescription)")
        exit(2)
    }
case "hear":
    do {
        let isRight = try await MicrophoneTest.hear(seconds: Double(option("--seconds") ?? "1") ?? 1)
        exit(isRight ? 0 : 1)
    } catch {
        print(error.localizedDescription)
        exit(2)
    }
case "feed":
    do { try await MicrophoneTest.feed() } catch { exit(2) }
case "tidy":
    do { try MicrophoneTest.tidy() } catch { exit(2) }
case "microphone":
    guard let file = option("--report") else {
        print("microphone needs --report")
        exit(64)
    }
    do {
        let failures = try await MicrophoneTest().run(minutes: Double(option("--minutes") ?? "1") ?? 1,
                                                      to: URL(filePath: file))
        exit(failures == 0 ? 0 : 1)
    } catch {
        tones.forEach { $0.quit() }
        print("Stopped: \(error.localizedDescription)")
        exit(2)
    }
default:
    print("Use list, run, devices, microphone or hold. scripts/live-test.sh explains.")
}
