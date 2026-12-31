import AppKit
import Foundation
@testable import MacMeeter
import MixerEngine
@testable import MixerRemote
import SwiftUI
import Testing

/// Draw the mixer off screen, to look at it without opening the app:
///
///     SNAPSHOTS=/tmp/mixer swift test --filter drawsSnapshots
private let folder = ProcessInfo.processInfo.environment["SNAPSHOTS"].map { URL(filePath: $0) }

@MainActor
@Test(.enabled(if: folder != nil))
func drawsSnapshots() async throws {
    let folder = try #require(folder)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    for dark in [true, false] {
        let suffix = dark ? "dark" : "light"
        try await draw(
            .demo(hardware: .fixture),
            nil,
            width: 1040,
            to: folder.appending(path: "running-\(suffix).png"),
            dark: dark
        )

        var busy = Profiles.demo(hardware: .fixture)
        busy.mix.addPhysical(.display)
        busy.mix.configureVirtual(.virtual("b"), name: "Stream mix", excluding: [.chat])
        busy.mix.add(AppInfo(bundleID: "com.apple.Safari", name: "Safari"))
        busy.mix.add(AppInfo(bundleID: "com.apple.Music", name: "Music"))
        busy.mix.toggleMute(.browser)
        var report = LiveEngine.Report()
        report.driver = .missing
        report.status.isMixing = true
        report.status.sources = [Source.music.rawValue: .noSignal, Source.app("com.apple.Safari").rawValue: .notRunning,
                                 "input:usb": .failed("Another app has exclusive use of this device.")]
        report.status.outputs = ["room": .failed("Another app has exclusive use of this device.")]
        try await draw(busy, report, width: 1300, to: folder.appending(path: "problems-\(suffix).png"), dark: dark)
    }
    try await draw(.demo(hardware: .fixture), nil, width: 880, to: folder.appending(path: "narrow.png"), dark: true)
    var desktop = Profiles(hardware: .fixture)
    desktop.mix.add(.chat)
    desktop.mix.addDesktop()
    desktop.mix.setEnabled(true, .desktop, .virtualMic)
    var report = LiveEngine.Report()
    report.driver = .ready
    report.status.isMixing = true
    report.status.sources = [Source.chat.rawValue: .running, Source.desktop.rawValue: .running]
    try await draw(desktop, report, width: 1040, to: folder.appending(path: "desktop.png"), dark: true)
    try await draw(
        Profiles(hardware: Hardware(outputs: [.speakers])),
        nil,
        width: 1040,
        to: folder.appending(path: "fresh.png"),
        dark: true
    )
}

@MainActor
private func draw(
    _ profiles: Profiles,
    _ report: LiveEngine.Report?,
    width: CGFloat,
    to file: URL,
    dark: Bool
) async throws {
    let suite = "MacMeeterTests." + UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let hardware = profiles.mix.hardware
    let store = ProfileStore(defaults: defaults, preview: nil)
    store.save(profiles)
    let model = MixerModel(
        store: store,
        demo: report == nil && !profiles.mix.sources.isEmpty,
        readHardware: { hardware },
        center: NotificationCenter()
    )
    if let report { model.receive(report) }
    let size = NSSize(width: width, height: 640)
    let window = NSWindow(
        contentRect: NSRect(origin: NSPoint(x: -6000, y: -6000), size: size),
        styleMask: [.borderless],
        backing: .buffered,
        defer: false
    )
    window.isReleasedWhenClosed = false
    window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
    let view = NSHostingView(rootView: MixerView(model: model).defaultAppStorage(defaults).frame(
        width: width,
        height: 640
    ))
    defaults.set(dark ? "Dark" : "Light", forKey: "appearance")
    window.contentView = view
    window.orderFrontRegardless()
    try await Task.sleep(for: .milliseconds(500))
    let image = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
    view.cacheDisplay(in: view.bounds, to: image)
    try #require(image.representation(using: .png, properties: [:])).write(to: file)
    window.orderOut(nil)
    window.contentView = nil
}

/// Every state of the sheet that lets devices in. One window shows them all, because closing it stops pairing.
@MainActor
@Test(.enabled(if: folder != nil))
func drawsRemoteSheet() async throws {
    let folder = try #require(folder)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let suite = "MacMeeterTests." + UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let model = MixerModel(store: ProfileStore(defaults: defaults, preview: nil), demo: true,
                           readHardware: { .fixture }, center: NotificationCenter())
    let control = RemoteControl(model: model, defaults: defaults, isLocal: true)
    defer { control.shutDown() }

    let view = NSHostingView(rootView: RemoteSheet(remote: control).background(Palette.surface))
    let window = NSWindow(contentRect: NSRect(x: -6000, y: -6000, width: 400, height: 300), styleMask: [.borderless],
                          backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.appearance = NSAppearance(named: .darkAqua)
    window.contentView = view
    window.orderFrontRegardless()
    defer { window.orderOut(nil) }
    func draw(_ name: String) async throws {
        try await Task.sleep(for: .milliseconds(300))
        window.setContentSize(view.fittingSize)
        let image = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: image)
        try #require(image.representation(using: .png, properties: [:]))
            .write(to: folder.appending(path: name + ".png"))
    }

    try await draw("remote-off")
    control.pairing.start()
    try await draw("remote-waiting")
    let port = try #require(control.ports.pairing)
    let phone = PairingClient(deviceName: "iPhone")
    phone.pair(at: .hostPort(host: "127.0.0.1", port: port), name: "Mac")
    try await draw("remote-code")
    control.pairing.allow()
    try await draw("remote-paired")
    control.pairing.stop()
    try await draw("remote-devices")
}
