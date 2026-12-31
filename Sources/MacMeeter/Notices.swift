import AppKit
import AVFoundation
import MixerEngine
import SwiftUI

/// Something the user should know about, with what they can do about it.
struct MixerNotice: Identifiable {
    struct Action: Identifiable {
        let title: String
        /// Whether it opens something on this Mac, which is no use from another room.
        var isLocal = false
        let perform: () -> Void

        var id: String {
            title
        }
    }

    let id: String
    let text: String
    var isWarning = true
    var actions: [Action] = []
}

extension MixerModel {
    /// Whether what is playing goes through the mixer.
    var footnote: String {
        let mix = profiles.mix
        if isDemo { return "Demo only. Your Mac’s audio is unchanged." }
        if !isMixing { return "Stopped. Added apps play at their own volume." }
        if mix.sources.isEmpty { return "Your Mac plays as usual until you add something." }
        if !mix.session.captureAllowed { return "Added apps are playing outside this mix." }
        if appsMayPlayOutside { return "Some added apps may be playing outside this mix." }
        if mix.hasDesktop { return "Every app joins this mix at its first sound." }
        return "Added apps are heard only through this mix."
    }

    /// The most important first. The mixer shows the first two.
    var notices: [MixerNotice] {
        var result: [MixerNotice] = []
        let mix = profiles.mix
        if let notice { result.append(loadNotice(notice)) }
        if isDemo {
            if !mix.session.captureAllowed {
                result.append(MixerNotice(
                    id: "capture",
                    text: "App audio access denied. Apps play outside the mixer.",
                    actions: [
                        .init(title: "Restore access") { self.profiles.mix.session.captureAllowed = true }
                    ]
                ))
            }
            if let missing = mix.session.missingOutput {
                let text = "\(missing.name) disconnected. Its routes are held in silence."
                result.append(MixerNotice(id: "missing", text: text, actions: [
                    .init(title: "Reconnect") { self.profiles.mix.session.missingOutput = nil }
                ]))
            }
            return result
        }
        guard isMixing else { return result }
        if let refusal = report?.status.refusal {
            result.append(MixerNotice(id: "refusal", text: refusal + " The last working mix is still playing."))
        }
        if !mix.session.captureAllowed {
            let text = "MacMeeter isn’t allowed to capture apps, so they play as usual. "
                + "Turn it on under System Audio Recording."
            result.append(MixerNotice(id: "capture", text: text, actions: [
                .init(title: "Open Settings", isLocal: true) { Self.openPrivacySettings("Privacy_AudioCapture") },
                .init(title: "Try again") { self.retry() }
            ]))
        }
        // Until the user has answered, macOS is already asking.
        if !mix.session.microphoneAllowed, AVCaptureDevice.authorizationStatus(for: .audio) != .notDetermined {
            result.append(MixerNotice(
                id: "microphone",
                text: "MacMeeter can’t use inputs without microphone access.",
                actions: [
                    .init(title: "Open Settings", isLocal: true) { Self.openPrivacySettings("Privacy_Microphone") }
                ]
            ))
        }
        if let problem = report?.endpointProblem {
            let text = "Your virtual microphones couldn’t be updated. \(problem)"
            result.append(MixerNotice(id: "endpoints", text: text, actions: [
                .init(title: "Try again") { self.retry() }
            ]))
        }
        return result + moved(in: mix) + copies(in: mix) + failures(in: mix)
    }

    private func loadNotice(_ notice: ProfileStore.Notice) -> MixerNotice {
        var actions = [MixerNotice.Action(title: "OK") { self.notice = nil }]
        if let key = notice.backupKey {
            actions.insert(.init(title: "Save a copy…", isLocal: true) { self.exportBackup(key) }, at: 0)
        }
        return MixerNotice(id: "load", text: notice.message, isWarning: notice != .importedPreview, actions: actions)
    }

    private func moved(in mix: Mix) -> [MixerNotice] {
        // One interface can be both, and reconnecting a microphone is a different thing to agree to.
        let outputs = mix.physicalBuses.compactMap { bus in
            mix.possibleReplacement(for: bus).map { device in
                // An answer to one offer mustn't accept another. It is another one as soon as other inputs would be
                // heard.
                let inputs = mix.inputs(heardIn: bus).map { "\($0.source.rawValue) \($0.channels as Any)" }.sorted()
                return MixerNotice(
                    id: "moved \(bus.key) \(device.id) \(inputs)",
                    text: "Another “\(device.name)” is connected. Play \(mix.busMix(bus).name) on it?",
                    isWarning: false,
                    actions: [.init(title: "Use for output") {
                        self.profiles.mix.replaceDevice(of: bus, with: device)
                    }]
                )
            }
        }
        let inputs = mix.sources.compactMap { source in
            mix.possibleReplacement(for: source).map { device in
                let outputs = mix.outputs(hearing: source).map(\.key).sorted()
                return MixerNotice(
                    id: "moved \(source.rawValue) \(device.id) \(outputs)",
                    text: "Another “\(device.name)” is connected. Use its input for \(mix.name(source))?",
                    isWarning: false,
                    actions: [.init(title: "Use for input") {
                        self.profiles.mix.replaceDevice(of: source, with: device)
                    }]
                )
            }
        }
        return outputs + inputs
    }

    private func copies(in mix: Mix) -> [MixerNotice] {
        mix.sources.compactMap { source in
            guard case let .severalCopies(count) = mix.session.problems[source] else { return nil }
            let name = mix.name(source)
            return MixerNotice(
                id: "copies " + source.rawValue,
                text: "\(count) copies of \(name) are open, so neither is mixed.",
                actions: [.init(title: "Mix them all") { self.profiles.mix.allowEveryCopy(of: source) }]
            )
        }
    }

    private func failures(in mix: Mix) -> [MixerNotice] {
        func notice(_ id: String, _ text: String, _ message: String) -> MixerNotice {
            MixerNotice(id: "failed " + id, text: "\(text) \(message)", actions: [
                .init(title: "Try again") { self.retry() }
            ])
        }
        let outputs = mix.buses.compactMap { bus -> MixerNotice? in
            let name = mix.busMix(bus).name
            if let message = mix.session.outputProblems[bus] { return notice(bus.key, "\(name) is silent.", message) }
            return mix.session.partial[bus.key].map { notice(bus.key, "\(name) is playing, but not everything.", $0) }
        }
        let sources = mix.sources.compactMap { source -> MixerNotice? in
            let name = mix.name(source)
            if case let .failed(message) = mix.session.problems[source] {
                let text = source.isInput ? "\(name) is silent." : "\(name) plays as usual, outside the mix."
                return notice(source.rawValue, text, message)
            }
            return mix.session.partial[source.rawValue]
                .map { notice(source.rawValue, "Some of \(name) may be missing or playing outside the mix.", $0) }
        }
        return outputs + sources
    }

    private static func openPrivacySettings(_ pane: String) {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?" + pane) else { return }
        NSWorkspace.shared.open(url)
    }

    private func exportBackup(_ key: String) {
        guard let data = backup(key) else { return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "MacMeeter profiles.json"
        panel.allowedContentTypes = [.json]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try data.write(to: url)
        } catch {
            NSAlert(error: error).runModal()
        }
    }
}

struct NoticeBar: View {
    let notice: MixerNotice

    var body: some View {
        let color: Color = notice.isWarning ? .orange : Palette.teal
        HStack {
            Image(systemName: notice.isWarning ? "exclamationmark.triangle.fill" : "info.circle.fill")
                .foregroundStyle(color)
            Text(notice.text).fixedSize(horizontal: false, vertical: true)
            Spacer()
            ForEach(notice.actions) { action in
                Button(action.title, action: action.perform)
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
        .background(color.opacity(0.11), in: RoundedRectangle(cornerRadius: 10))
        .padding(.bottom, 10)
        .accessibilityElement(children: .contain)
    }
}

/// Opens the installers that come with the app. macOS asks for the password, never MacMeeter.
@MainActor
enum DriverInstaller {
    static func install() {
        open("MacMeeterDriver")
    }

    static func remove() {
        open("RemoveMacMeeterDriver")
    }

    private static func open(_ name: String) {
        if let url = Bundle.main.url(forResource: name, withExtension: "pkg") {
            NSWorkspace.shared.open(url)
            return
        }
        let alert = NSAlert()
        alert.messageText = "This build has no driver installer."
        alert.informativeText = "Build the app with scripts/build.sh to include it."
        alert.runModal()
    }
}
