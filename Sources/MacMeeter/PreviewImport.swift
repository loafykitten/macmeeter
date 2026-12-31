import Foundation

/// Profiles from the preview app, which had made-up apps and no real audio.
struct PreviewProfiles: Decodable {
    struct Item: Decodable {
        let id: UUID
        let name: String
        let mix: Mix.Preview
    }

    let items: [Item]
    let selected: UUID

    var converted: Profiles? {
        Profiles(items: items.map { Profile($0.name, mix: Mix(preview: $0.mix), id: $0.id) }, selected: selected)
    }
}

extension Mix {
    /// A mix saved by the preview app.
    struct Preview: Decodable {
        fileprivate let channels: [Source: Channel]
        fileprivate let outputs: [Bus: BusMix]
        fileprivate let virtualBuses: [Bus]
        fileprivate let inputOrder: [Source]
        fileprivate let cachedOutputStyles: [String: OutputStyle]?
    }

    /// Keep outputs, inputs, labels, icons, levels and exclusions. The preview's apps weren't real, and its routes were
    /// only an example, so every send starts off. Nothing it saved may open a microphone.
    init(preview: Preview) {
        let inputs = preview.inputOrder.filter { $0.isInput && preview.channels[$0] != nil }
        let channels = inputs.reduce(into: [Source: Channel]()) { channels, source in
            channels[source] = preview.channels[source]
            channels[source]?.sends = preview.channels[source]?.sends.mapValues { Send(level: $0.level) } ?? [:]
        }
        let outputs = preview.outputs.mapValues { output in
            var output = output
            output.exclusions = output.exclusions.filter(\.isInput)
            return output
        }
        self.init(channels: channels, order: inputs, outputs: outputs,
                  virtualBuses: preview.virtualBuses.filter { outputs[$0] != nil }, styles: preview.cachedOutputStyles)
    }
}
