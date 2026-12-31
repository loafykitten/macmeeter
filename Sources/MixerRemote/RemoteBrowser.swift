import Foundation
import Network

/// Watches for Macs on the local network.
@MainActor
final class RemoteBrowser {
    struct Found: Equatable {
        let id: UUID
        let name: String
        let endpoint: NWEndpoint
    }

    /// Called with everything there is, whenever that changes.
    var onChange: (([Found]) -> Void)?
    /// Called with whether the app may look at all. It can change while the user answers a question about it.
    var onAllowed: ((Bool) -> Void)?

    private let type: String
    private var browser: NWBrowser?

    init(type: String) {
        self.type = type
    }

    func start() {
        guard browser == nil else { return }
        let browser = NWBrowser(for: .bonjourWithTXTRecord(type: type, domain: nil), using: NWParameters())
        browser.browseResultsChangedHandler = { [weak self] results, _ in
            let found = results.compactMap(Found.init)
                .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            MainActor.assumeIsolated { self?.onChange?(found) }
        }
        browser.stateUpdateHandler = { [weak self] state in
            MainActor.assumeIsolated { self?.changed(state) }
        }
        browser.start(queue: .main)
        self.browser = browser
    }

    func stop() {
        browser?.cancel()
        browser = nil
    }

    private func changed(_ state: NWBrowser.State) {
        switch state {
        case .ready: onAllowed?(true)
        case let .waiting(error) where error.isNotAllowed: onAllowed?(false)
        case let .failed(error):
            // As when the network service restarts.
            stop()
            if error.isNotAllowed { onAllowed?(false) } else { start() }
        default: break
        }
    }
}

private extension RemoteBrowser.Found {
    init?(_ result: NWBrowser.Result) {
        guard case let .service(name, _, _, _) = result.endpoint, case let .bonjour(record) = result.metadata,
              let id = record[RemoteService.identifierKey].flatMap(UUID.init) else { return nil }
        self.init(id: id, name: name, endpoint: result.endpoint)
    }
}
