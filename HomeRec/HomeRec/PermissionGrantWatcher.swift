import AppKit
import Combine

/// One Settings visit permits one short verification sequence. Merely opening
/// a system alert, dismissing it or switching apps does not start a poll.
@MainActor
final class PermissionGrantWatcher {
    private let clock: PollClock
    private var settingsObserver: AnyCancellable?
    private enum Visit { case idle, inSettings, deferred }
    private var visit: Visit = .idle
    var hasDeferredReturn: Bool { visit == .deferred }
    private var retries: Task<Void, Never>?

    init(clock: PollClock) {
        self.clock = clock
    }

    /// The system prompt can open Settings itself. Only observe that trip
    /// following a user request, never on launch or indefinitely after denial.
    func expectSettings() {
        cancel()
        let deadline = ContinuousClock.now + .seconds(120)
        settingsObserver = NSWorkspace.shared.notificationCenter
            .publisher(for: NSWorkspace.didActivateApplicationNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] notification in
                guard ContinuousClock.now < deadline else {
                    self?.settingsObserver = nil
                    return
                }
                let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
                self?.applicationActivated(app?.bundleIdentifier)
            }
    }

    func applicationActivated(_ bundleID: String?) {
        guard settingsObserver != nil, bundleID == "com.apple.systempreferences" else { return }
        settingsOpened()
    }

    func deferReturnIfNeeded() {
        if visit == .inSettings { visit = .deferred }
    }

    /// Also called for the explicit fallback, including when Settings was open.
    func settingsOpened() {
        cancel()
        visit = .inSettings
    }

    /// Check once on return. A just-written grant can take a moment to arrive.
    /// Only retry a completed denial, with no parallel or background requests.
    func returned(check: @escaping @MainActor () async -> Bool) {
        guard visit != .idle else { return }
        visit = .idle
        retries = Task { [clock] in
            for delay in [0.0, 0.35, 1.0] {
                if delay > 0 {
                    do { try await clock.sleep(for: delay) } catch { return }
                }
                guard !Task.isCancelled, await check() else { return }
            }
        }
    }

    func stopRetries() {
        if visit == .deferred { visit = .inSettings }
        retries?.cancel()
        retries = nil
    }

    func cancel() {
        stopRetries()
        settingsObserver = nil
        visit = .idle
    }

    isolated deinit { cancel() }
}
