import MixerRemote
import SwiftUI

/// A level under the crown, lit segment by segment like the Mac's meters.
struct Dial<Actions: View>: View {
    let key: RemoteLevel
    /// Whose sound the meter shows.
    let meter: String
    let title: String
    /// Where it goes, for a send.
    var destination: String?
    let color: Color
    /// Why nothing is heard, if nothing is.
    let problem: String?
    /// Whether the crown belongs to this one.
    let isShown: Bool
    @ViewBuilder let actions: Actions
    @Environment(MixerStore.self) private var store
    @Environment(\.perform) private var perform
    @Environment(\.isLuminanceReduced) private var isLuminanceReduced
    @State private var crown = 0.0
    @State private var isTurning = false
    @FocusState private var isFocused: Bool

    var body: some View {
        let level = store.level(key).value
        VStack(spacing: 4) {
            ZStack {
                Segments(level: level, color: problem == nil ? color : Palette.subdued)
                VStack(spacing: -2) {
                    Text("\(level)%")
                        .font(.system(size: 34, weight: .bold, design: .rounded).monospacedDigit())
                        .contentTransition(.numericText(value: Double(level)))
                    if let destination {
                        Text("in " + destination).font(.system(size: 12, weight: .medium))
                            .foregroundStyle(.secondary).lineLimit(1).minimumScaleFactor(0.8).frame(maxWidth: 88)
                    }
                }
            }
            // In the dial's open end.
            .overlay(alignment: .bottom) {
                if let problem {
                    Text(problem).font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(problem == "Muted" ? Palette.muted : Palette.warning).lineLimit(1)
                        .minimumScaleFactor(0.7)
                } else {
                    LiveMeter(id: meter, color: color).frame(width: 58, height: 5).padding(.bottom, 6)
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(title + (destination.map { " in " + $0 } ?? ""))
            .accessibilityValue("\(level) percent" + (problem.map { ", " + $0 } ?? ""))
            .accessibilityAdjustableAction { direction in
                let next = level + (direction == .increment ? 5 : -5)
                perform(.setLevel(key, min(100, max(0, next))))
            }
            HStack(spacing: 8) { actions }
                .buttonStyle(ActionStyle())
                .padding(.horizontal, 6)
        }
        // Down to the dots that say which page this is.
        .padding(.bottom, 14)
        .ignoresSafeArea(edges: .bottom)
        .navigationTitle { Text(title).foregroundStyle(color) }
        .background {
            RadialGradient(colors: [color.opacity(problem == nil ? 0.26 : 0.08), .clear], center: .center,
                           startRadius: 0, endRadius: 110)
                .opacity(isLuminanceReduced ? 0 : 1).ignoresSafeArea()
        }
        .focusable(isShown)
        .focused($isFocused)
        .digitalCrownRotation(detent: $crown, from: 0, through: 100, by: 1, sensitivity: .medium,
                              isContinuous: false, isHapticFeedbackEnabled: true) { _ in
            isTurning = true
        } onIdle: {
            isTurning = false
            crown = Double(store.level(key).value)
        }
        .onChange(of: crown) {
            // Catching up with the Mac ends at the same level, so that sends nothing back.
            let next = Int(crown.rounded())
            guard next != store.level(key).value else { return }
            if Turn.belongs(to: perform.place) { perform(.setLevel(key, next)) } else { crown = Double(level) }
        }
        .onChange(of: level) { if !isTurning { crown = Double(level) } }
        .onAppear {
            crown = Double(level)
            isFocused = isShown
        }
        .onChange(of: isShown) { isFocused = isShown }
    }
}

/// Someone can put other speakers in an output while the crown is turning. That replaces the dial, but the finger goes
/// on, so the rest of the turn is ignored.
@MainActor
private enum Turn {
    private static var place: RemotePlace?
    private static var last: ContinuousClock.Instant?

    /// Whether a step of the crown is for this mixer: the one its turn began on.
    static func belongs(to shown: RemotePlace?) -> Bool {
        let now = ContinuousClock.now
        if last.map({ now - $0 > .milliseconds(500) }) ?? true { place = shown }
        last = now
        return place == shown
    }
}

/// Lit clockwise from the lower left up to the level, open at the bottom.
private struct Segments: View {
    let level: Int
    let color: Color

    var body: some View {
        Canvas { context, size in
            let count = 33
            let length: CGFloat = 12
            let radius = min(size.width / 2, size.height / 1.6) - 2
            let center = CGPoint(x: size.width / 2, y: radius + 2)
            for index in 0 ..< count {
                let part = Double(index) / Double(count - 1)
                let angle = Angle.degrees(147 + part * 246).radians
                var line = Path()
                line.move(to: CGPoint(x: center.x + cos(angle) * (radius - length),
                                      y: center.y + sin(angle) * (radius - length)))
                line.addLine(to: CGPoint(x: center.x + cos(angle) * radius, y: center.y + sin(angle) * radius))
                let isLit = level > 0 && part * 100 <= Double(level)
                context.stroke(line, with: .color(isLit ? color : Color.white.opacity(0.16)),
                               style: StrokeStyle(lineWidth: 4, lineCap: .round))
            }
        }
        .accessibilityHidden(true)
    }
}

/// Only this redraws when levels arrive.
private struct LiveMeter: View {
    let id: String
    let color: Color
    @Environment(WatchConversation.self) private var link
    @Environment(\.isLuminanceReduced) private var isLuminanceReduced

    var body: some View {
        MeterLine(level: isLuminanceReduced ? 0 : link.meters[id] ?? 0, color: color)
    }
}

/// The Mac's meter.
private struct MeterLine: View {
    let level: Double
    let color: Color

    var body: some View {
        GeometryReader { proxy in
            let style = StrokeStyle(lineWidth: proxy.size.height, dash: [3, 1])
            Line().stroke(Palette.track.opacity(0.64), style: style)
            Line().trim(from: 0, to: level).stroke(color, style: style)
                .animation(.linear(duration: 0.16), value: level)
        }
        .accessibilityHidden(true)
    }

    private nonisolated struct Line: Shape {
        func path(in rect: CGRect) -> Path {
            Path {
                $0.move(to: CGPoint(x: rect.minX, y: rect.midY))
                $0.addLine(to: CGPoint(x: rect.maxX, y: rect.midY))
            }
        }
    }
}

struct MuteButton: View {
    /// A source or an output.
    let id: String
    let name: String
    let isMuted: Bool
    var isMic = false
    /// Said beside the symbol when it mutes more than this screen shows.
    var scope: String?
    let toggle: () -> Void
    @Environment(MixerStore.self) private var store

    var body: some View {
        let symbol = isMic ? "mic" : "speaker"
        let isConfirmed = store.confirmedMutes.contains(id)
        Button(action: toggle) {
            ActionLabel(title: scope.map { isMuted ? "Unmute" : $0 },
                        symbol: isMuted ? symbol + ".slash.fill" : isMic ? "mic.fill"
                            : scope == nil ? "speaker.wave.2.fill" : "speaker.fill",
                        color: isMuted ? Palette.muted : .primary)
        }
        .waiting(isConfirmed != isMuted)
        .accessibilityLabel((isMuted ? "Unmute " : "Mute ") + name)
        .sensoryFeedback(.impact, trigger: isConfirmed)
    }
}

struct ActionLabel: View {
    var title: String?
    let symbol: String
    let color: Color

    var body: some View {
        HStack(spacing: 3) {
            Image(systemName: symbol).font(.system(size: title == nil ? 19 : 13, weight: .semibold))
            if let title { Text(title).font(.system(size: 12, weight: .semibold)).lineLimit(1).fixedSize() }
        }
        .foregroundStyle(color)
    }
}

struct ActionStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 19, weight: .semibold))
            .frame(maxWidth: .infinity, minHeight: 36)
            .background(Color.white.opacity(configuration.isPressed ? 0.26 : 0.14), in: Capsule())
            .contentShape(Capsule())
    }
}
