import AppKit
import CoreGraphics

@MainActor
final class CanapeOcclusion {
    static let bundleIdentifier = "com.henrikruscon.Canape"

    private let panels: () -> [NSPanel]
    private var timer: Timer?
    private var observers: [NSObjectProtocol] = []
    private var occluded = false

    init(panels: @escaping () -> [NSPanel]) {
        self.panels = panels
    }

    func start() {
        guard timer == nil else { return }
        let workspaceCenter = NSWorkspace.shared.notificationCenter
        let names: [NSNotification.Name] = [
            NSWorkspace.didLaunchApplicationNotification,
            NSWorkspace.didTerminateApplicationNotification,
            NSWorkspace.didWakeNotification
        ]
        observers = names.map { name in
            workspaceCenter.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.update()
                }
            }
        }
        let pollTimer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.update()
            }
        }
        RunLoop.main.add(pollTimer, forMode: .common)
        timer = pollTimer
        update()
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        let workspaceCenter = NSWorkspace.shared.notificationCenter
        for observer in observers {
            workspaceCenter.removeObserver(observer)
        }
        observers.removeAll()
        if occluded {
            occluded = false
            fade(panels(), to: 1)
        }
    }

    func update() {
        let shouldOcclude = isOccludingDesktop()
        guard shouldOcclude != occluded else { return }
        occluded = shouldOcclude
        fade(panels(), to: shouldOcclude ? 0 : 1)
    }

    private func isOccludingDesktop() -> Bool {
        let running = !NSRunningApplication.runningApplications(withBundleIdentifier: Self.bundleIdentifier).isEmpty
        guard running else { return false }
        let threshold = desktopIdleThreshold()
        guard threshold > 0 else { return false }
        let anyInputEvent = CGEventType(rawValue: ~0) ?? .null
        let idleSeconds = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: anyInputEvent)
        return idleSeconds >= threshold
    }

    private func desktopIdleThreshold() -> TimeInterval {
        guard let defaults = UserDefaults(suiteName: Self.bundleIdentifier),
              let value = defaults.object(forKey: "desktopIdleDuration") as? NSNumber else {
            return 10
        }
        return value.doubleValue
    }

    private func fade(_ targets: [NSPanel], to alpha: CGFloat) {
        let hidden = alpha < 0.01
        NSAnimationContext.runAnimationGroup { context in
            context.duration = hidden ? 0.35 : 0.2
            context.allowsImplicitAnimation = true
            for panel in targets {
                panel.ignoresMouseEvents = hidden
                panel.animator().alphaValue = alpha
            }
        }
    }
}
