import AppKit

/// Tracks the system states in which animating overlays only wastes power: the screens are
/// asleep, another user session is in front, or Low Power Mode is on.
@MainActor
public final class LifecycleMonitor {
    public enum Reason: Hashable, Sendable {
        case screensAsleep, sessionInactive, lowPowerMode
    }

    /// Called with the new `isPaused` whenever it flips.
    public var onChange: ((Bool) -> Void)?
    public private(set) var reasons: Set<Reason> = []
    public var isPaused: Bool { !reasons.isEmpty }

    private let lowPowerMode: @Sendable () -> Bool
    private var observers: [(NotificationCenter, NSObjectProtocol)] = []

    /// The centers and the Low Power Mode check are parameters only so tests can drive them.
    public init(
        workspace: NotificationCenter = NSWorkspace.shared.notificationCenter,
        system: NotificationCenter = .default,
        lowPowerMode: @escaping @Sendable () -> Bool = { ProcessInfo.processInfo.isLowPowerModeEnabled }
    ) {
        self.lowPowerMode = lowPowerMode
        if lowPowerMode() { reasons.insert(.lowPowerMode) }
        let toggles: [(Notification.Name, Reason, Bool)] = [
            (NSWorkspace.screensDidSleepNotification, .screensAsleep, true),
            (NSWorkspace.screensDidWakeNotification, .screensAsleep, false),
            (NSWorkspace.sessionDidResignActiveNotification, .sessionInactive, true),
            (NSWorkspace.sessionDidBecomeActiveNotification, .sessionInactive, false),
        ]
        for (name, reason, active) in toggles {
            observe(workspace, name) { $0.set(reason, active) }
        }
        // Posted on an arbitrary thread; the closure hops to the main actor.
        observe(system, .NSProcessInfoPowerStateDidChange) { $0.set(.lowPowerMode, $0.lowPowerMode()) }
    }

    isolated deinit {
        for (center, token) in observers { center.removeObserver(token) }
    }

    private func observe(
        _ center: NotificationCenter, _ name: Notification.Name,
        _ update: @escaping @MainActor (LifecycleMonitor) -> Void
    ) {
        let token = center.addObserver(forName: name, object: nil, queue: nil) { [weak self] _ in
            Task { @MainActor in
                if let self { update(self) }
            }
        }
        observers.append((center, token))
    }

    private func set(_ reason: Reason, _ active: Bool) {
        let wasPaused = isPaused
        if active { reasons.insert(reason) } else { reasons.remove(reason) }
        if isPaused != wasPaused { onChange?(isPaused) }
    }
}
