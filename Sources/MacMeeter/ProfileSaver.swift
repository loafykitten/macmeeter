import AppKit
import Combine
import Foundation

/// Saves once edits pause, or every `maxDelay` while they don't, and before the app can quit or lose focus.
@MainActor
final class ProfileSaver {
    private let store: ProfileStore
    private let delay: Duration
    private let maxDelay: Duration
    private var pending: Profiles?
    private var pendingSince: ContinuousClock.Instant?
    private var task: Task<Void, Never>?
    private var cancellables: Set<AnyCancellable> = []

    init(
        store: ProfileStore,
        delay: Duration = .milliseconds(400),
        maxDelay: Duration = .seconds(2),
        center: NotificationCenter = .default
    ) {
        self.store = store
        self.delay = delay
        self.maxDelay = maxDelay
        for name in [
            NSApplication.willTerminateNotification,
            NSApplication.willResignActiveNotification,
            NSWindow.willCloseNotification
        ] {
            center.publisher(for: name)
                .sink { [weak self] _ in
                    // AppKit posts these on the main thread. Flush before returning, or quitting wins the race.
                    MainActor.assumeIsolated { self?.flush() }
                }
                .store(in: &cancellables)
        }
    }

    func schedule(_ profiles: Profiles) {
        let now = ContinuousClock.now
        let started = pendingSince ?? now
        pending = profiles
        pendingSince = started
        let remaining = maxDelay - (now - started)
        if remaining <= .zero {
            flush()
            return
        }
        let wait = min(delay, remaining)
        task?.cancel()
        task = Task { [weak self] in
            try? await Task.sleep(for: wait)
            guard let self, !Task.isCancelled else { return }
            self.flush()
        }
    }

    func flush() {
        task?.cancel()
        task = nil
        pendingSince = nil
        guard let profiles = pending else { return }
        pending = nil
        store.save(profiles)
    }
}
