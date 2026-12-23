import AppKit
import SwiftUI

@MainActor
final class ScreenBreakManager: ObservableObject {
    enum Phase: Equatable {
        case standby
        case due
        case active
        case completed
    }

    nonisolated static let enabledKey = "screenBreakEnabled"
    nonisolated static let intervalKey = "screenBreakInterval"
    nonisolated static let defaultIntervalMinutes = 20
    nonisolated static let intervalRange = 1...180
    nonisolated static let breakDurationSeconds = 20
    nonisolated static let snoozeMinutes = 5
    nonisolated static let presetIntervals = [15, 20, 30, 45]

    @Published private(set) var enabled: Bool
    @Published private(set) var intervalMinutes: Int
    @Published private(set) var phase: Phase = .standby
    @Published private(set) var secondsRemaining: Int = breakDurationSeconds
    @Published private(set) var secondsUntilNextBreak: Int

    var onDue: (() -> Void)?
    var onEnabledChanged: ((Bool) -> Void)?

    private let preferences: UserDefaults
    private let completionSound: () -> Void
    private var nextBreakDate: Date?
    private var breakDeadline: Date?
    private var ticker: Timer?

    init(
        preferences: UserDefaults = .standard,
        onDue: (() -> Void)? = nil,
        completionSound: @escaping () -> Void = {
            if NSSound(named: "Glass")?.play() != true { NSSound.beep() }
        }
    ) {
        self.preferences = preferences
        self.onDue = onDue
        self.completionSound = completionSound

        let savedEnabled = preferences.object(forKey: Self.enabledKey) as? Bool ?? true
        let savedInterval = preferences.object(forKey: Self.intervalKey) as? Int ?? Self.defaultIntervalMinutes
        let clampedInterval = Self.clamp(savedInterval)

        self.enabled = savedEnabled
        self.intervalMinutes = clampedInterval
        self.secondsUntilNextBreak = clampedInterval * 60
    }

    var breakProgress: Double {
        switch phase {
        case .active:
            let elapsed = Double(Self.breakDurationSeconds - secondsRemaining)
            return min(1, max(0, elapsed / Double(Self.breakDurationSeconds)))
        case .completed:
            return 1
        case .standby, .due:
            return 0
        }
    }

    var nextBreakLabel: String {
        guard enabled else { return "Paused" }
        let minutes = secondsUntilNextBreak / 60
        let seconds = secondsUntilNextBreak % 60
        return String(format: "%02d:%02d", minutes, seconds)
    }

    var menuTitle: String {
        "Screen Break Reminders"
    }

    func start(now: Date = .now) {
        guard enabled else {
            stopTicker()
            nextBreakDate = nil
            return
        }
        if nextBreakDate == nil && phase == .standby {
            scheduleNextBreak(inMinutes: intervalMinutes, from: now)
        }
        ensureTicker()
    }

    func setEnabled(_ newValue: Bool, now: Date = .now) {
        guard enabled != newValue else { return }
        enabled = newValue
        preferences.set(newValue, forKey: Self.enabledKey)
        onEnabledChanged?(newValue)
        if newValue {
            phase = .standby
            breakDeadline = nil
            secondsRemaining = Self.breakDurationSeconds
            scheduleNextBreak(inMinutes: intervalMinutes, from: now)
            ensureTicker()
        } else {
            phase = .standby
            breakDeadline = nil
            nextBreakDate = nil
            secondsRemaining = Self.breakDurationSeconds
            secondsUntilNextBreak = intervalMinutes * 60
            stopTicker()
        }
    }

    func toggleEnabled() {
        setEnabled(!enabled)
    }

    func setIntervalMinutes(_ minutes: Int, now: Date = .now) {
        let clamped = Self.clamp(minutes)
        guard intervalMinutes != clamped else { return }
        intervalMinutes = clamped
        preferences.set(clamped, forKey: Self.intervalKey)
        if enabled && phase == .standby {
            scheduleNextBreak(inMinutes: clamped, from: now)
            ensureTicker()
        } else if !enabled {
            secondsUntilNextBreak = clamped * 60
        }
    }

    func startBreak(now: Date = .now) {
        phase = .active
        nextBreakDate = nil
        secondsRemaining = Self.breakDurationSeconds
        breakDeadline = now.addingTimeInterval(TimeInterval(Self.breakDurationSeconds))
        NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
        ensureTicker()
    }

    func snooze(minutes: Int = snoozeMinutes, now: Date = .now) {
        phase = .standby
        breakDeadline = nil
        secondsRemaining = Self.breakDurationSeconds
        if enabled {
            scheduleNextBreak(inMinutes: minutes, from: now)
            ensureTicker()
        } else {
            nextBreakDate = nil
            secondsUntilNextBreak = intervalMinutes * 60
            stopTicker()
        }
    }

    func skip(now: Date = .now) {
        phase = .standby
        breakDeadline = nil
        secondsRemaining = Self.breakDurationSeconds
        if enabled {
            scheduleNextBreak(inMinutes: intervalMinutes, from: now)
            ensureTicker()
        } else {
            nextBreakDate = nil
            secondsUntilNextBreak = intervalMinutes * 60
            stopTicker()
        }
    }

    func dismiss(now: Date = .now) {
        switch phase {
        case .due, .active:
            skip(now: now)
        case .completed:
            phase = .standby
            secondsRemaining = Self.breakDurationSeconds
            if enabled && nextBreakDate == nil {
                scheduleNextBreak(inMinutes: intervalMinutes, from: now)
                ensureTicker()
            }
        case .standby:
            break
        }
    }

    func handleWake(now: Date = .now) {
        switch phase {
        case .active:
            update(now: now)
        case .standby:
            guard enabled else { return }
            if let nextBreakDate, now >= nextBreakDate {
                scheduleNextBreak(inMinutes: intervalMinutes, from: now)
            } else {
                update(now: now)
            }
        case .due, .completed:
            break
        }
    }

    func update(now: Date = .now) {
        switch phase {
        case .active:
            guard let breakDeadline else { return }
            let remaining = max(0, Int(ceil(breakDeadline.timeIntervalSince(now))))
            if secondsRemaining != remaining {
                secondsRemaining = remaining
            }
            if remaining == 0 {
                self.breakDeadline = nil
                phase = .completed
                completionSound()
                NSHapticFeedbackManager.defaultPerformer.perform(.levelChange, performanceTime: .now)
                if enabled {
                    scheduleNextBreak(inMinutes: intervalMinutes, from: now)
                } else {
                    stopTicker()
                }
            }
        case .standby:
            guard enabled, let nextBreakDate else { return }
            let remaining = max(0, Int(ceil(nextBreakDate.timeIntervalSince(now))))
            if secondsUntilNextBreak != remaining {
                secondsUntilNextBreak = remaining
            }
            if remaining == 0 {
                self.nextBreakDate = nil
                phase = .due
                secondsRemaining = Self.breakDurationSeconds
                onDue?()
            }
        case .completed:
            guard enabled, let nextBreakDate else { return }
            let remaining = max(0, Int(ceil(nextBreakDate.timeIntervalSince(now))))
            if secondsUntilNextBreak != remaining {
                secondsUntilNextBreak = remaining
            }
            if remaining == 0 {
                self.nextBreakDate = nil
                phase = .due
                secondsRemaining = Self.breakDurationSeconds
                onDue?()
            }
        case .due:
            break
        }
    }

    private func scheduleNextBreak(inMinutes minutes: Int, from now: Date) {
        let clamped = max(1, minutes)
        nextBreakDate = now.addingTimeInterval(TimeInterval(clamped * 60))
        secondsUntilNextBreak = clamped * 60
    }

    private func ensureTicker() {
        guard ticker == nil else { return }
        let timer = Timer(timeInterval: 0.25, repeats: true) { [weak self] timer in
            MainActor.assumeIsolated {
                guard let self else {
                    timer.invalidate()
                    return
                }
                self.update()
            }
        }
        ticker = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func stopTicker() {
        ticker?.invalidate()
        ticker = nil
    }

    private static func clamp(_ minutes: Int) -> Int {
        min(intervalRange.upperBound, max(intervalRange.lowerBound, minutes))
    }
}

struct ScreenBreakPanelView: View {
    @ObservedObject var manager: ScreenBreakManager
    let dismiss: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private let accent = Color(red: 0.56, green: 0.86, blue: 0.82)
    private let dialDiameter: CGFloat = 158

    var body: some View {
        if #available(macOS 26, *) {
            content
        } else {
            content
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 28, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 28, style: .continuous)
                        .strokeBorder(.white.opacity(0.18), lineWidth: 1)
                        .allowsHitTesting(false)
                }
        }
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: 14) {
            header
            countdownBadge
                .frame(maxWidth: .infinity)
            actionButtons
            Divider()
                .overlay(.white.opacity(0.12))
            settingsSection
        }
        .padding(22)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .foregroundStyle(.white)
        .environment(\.colorScheme, .dark)
    }

    private var header: some View {
        HStack(spacing: 8) {
            ZStack(alignment: .leading) {
                PanelDragRegion()
                    .frame(maxWidth: .infinity, minHeight: 26, maxHeight: 26)
                    .accessibilityHidden(true)
                Label("Screen Break", systemImage: "eye")
                    .font(.headline)
                    .accessibilityAddTraits(.isHeader)
                    .allowsHitTesting(false)
            }
            closeButton
        }
    }

    @ViewBuilder
    private var closeButton: some View {
        let button = Button {
            manager.dismiss()
            dismiss()
        } label: {
            Image(systemName: "xmark")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 22, height: 22)
        }
        .keyboardShortcut(.cancelAction)
        .accessibilityLabel("Dismiss Screen Break")

        if #available(macOS 26, *) {
            button
                .buttonStyle(.glass)
                .buttonBorderShape(.circle)
                .controlSize(.small)
        } else {
            button
                .buttonStyle(.bordered)
                .buttonBorderShape(.circle)
                .controlSize(.small)
        }
    }

    @ViewBuilder
    private var countdownBadge: some View {
        let ring = Button {
            if manager.phase != .active {
                manager.startBreak()
            }
        } label: {
            ZStack {
                Circle()
                    .strokeBorder(.white.opacity(0.14), lineWidth: 5)
                    .padding(10)

                Circle()
                    .trim(from: 0, to: manager.breakProgress)
                    .stroke(accent, style: StrokeStyle(lineWidth: 5, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                    .padding(10)
                    .animation(reduceMotion ? nil : .easeOut(duration: 0.25), value: manager.breakProgress)

                VStack(spacing: 4) {
                    Image(systemName: centerSymbol)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(accent)

                    Text(primaryReadout)
                        .font(.system(size: 30, weight: .light, design: .rounded))
                        .monospacedDigit()
                        .contentTransition(.numericText(countsDown: manager.phase == .active))
                        .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: primaryReadout)

                    Text(subtitleReadout)
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(.white.opacity(0.76))
                        .multilineTextAlignment(.center)
                        .lineLimit(2)
                        .frame(maxWidth: 112)
                }
            }
            .frame(width: dialDiameter, height: dialDiameter)
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Screen break timer")
        .accessibilityValue("\(primaryReadout), \(subtitleReadout)")

        if #available(macOS 26, *) {
            GlassEffectContainer(spacing: 12) {
                ring
                    .glassEffect(.regular.interactive(), in: Circle())
            }
        } else {
            ring
                .background(.white.opacity(0.08), in: Circle())
                .overlay {
                    Circle()
                        .strokeBorder(.white.opacity(0.18), lineWidth: 1)
                        .allowsHitTesting(false)
                }
        }
    }

    @ViewBuilder
    private var actionButtons: some View {
        if #available(macOS 26, *) {
            GlassEffectContainer(spacing: 8) {
                actionStack
            }
        } else {
            actionStack
        }
    }

    private var actionStack: some View {
        VStack(spacing: 8) {
            primaryActionButton
                .frame(maxWidth: .infinity)

            HStack(spacing: 8) {
                secondaryButton("Snooze 5m", systemImage: "clock.arrow.circlepath") {
                    manager.snooze()
                    dismiss()
                }
                secondaryButton("Skip", systemImage: "forward.end") {
                    manager.skip()
                    dismiss()
                }
                secondaryButton("Dismiss", systemImage: "xmark") {
                    manager.dismiss()
                    dismiss()
                }
            }
        }
    }

    @ViewBuilder
    private var primaryActionButton: some View {
        let config: (title: String, symbol: String, action: () -> Void) = {
            switch manager.phase {
            case .active:
                return ("Resting… \(manager.secondsRemaining)s", "eye", {})
            case .completed:
                return ("Back to Work", "checkmark", {
                    manager.dismiss()
                    dismiss()
                })
            case .due, .standby:
                return ("Start 20s Break", "play.fill", {
                    manager.startBreak()
                })
            }
        }()

        let button = Button(action: config.action) {
            Label(config.title, systemImage: config.symbol)
                .font(.system(size: 13, weight: .semibold))
                .frame(maxWidth: .infinity)
                .padding(.vertical, 4)
        }
        .disabled(manager.phase == .active)
        .tint(accent)

        if #available(macOS 26, *) {
            button
                .buttonStyle(.glassProminent)
                .controlSize(.large)
        } else {
            button
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
        }
    }

    @ViewBuilder
    private func secondaryButton(_ title: String, systemImage: String, action: @escaping () -> Void) -> some View {
        let button = Button(action: action) {
            Label(title, systemImage: systemImage)
                .font(.system(size: 11, weight: .medium))
                .lineLimit(1)
                .frame(maxWidth: .infinity)
        }

        if #available(macOS 26, *) {
            button
                .buttonStyle(.glass)
                .controlSize(.regular)
        } else {
            button
                .buttonStyle(.bordered)
                .controlSize(.regular)
        }
    }

    private var settingsSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Toggle(isOn: Binding(get: { manager.enabled }, set: { manager.setEnabled($0) })) {
                Text("20-20-20 reminders")
                    .font(.system(size: 12, weight: .medium))
            }
            .toggleStyle(.switch)
            .controlSize(.small)

            HStack(spacing: 6) {
                Text("Interval")
                    .font(.system(size: 12))
                    .foregroundStyle(.white.opacity(0.82))
                Spacer()
                Text("\(manager.intervalMinutes) min")
                    .font(.system(size: 12, weight: .medium, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.92))
                Stepper(
                    "Interval in minutes",
                    value: Binding(
                        get: { manager.intervalMinutes },
                        set: { manager.setIntervalMinutes($0) }
                    ),
                    in: ScreenBreakManager.intervalRange
                )
                .labelsHidden()
                .controlSize(.small)
            }

            intervalPresets
        }
    }

    @ViewBuilder
    private var intervalPresets: some View {
        if #available(macOS 26, *) {
            GlassEffectContainer(spacing: 6) {
                HStack(spacing: 6) {
                    ForEach(ScreenBreakManager.presetIntervals, id: \.self) { minutes in
                        let selected = manager.intervalMinutes == minutes
                        Button("\(minutes)m") {
                            manager.setIntervalMinutes(minutes)
                        }
                        .buttonStyle(.plain)
                        .font(.system(size: 11, weight: selected ? .semibold : .medium, design: .monospaced))
                        .foregroundStyle(selected ? accent : .white.opacity(0.80))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 5)
                        .glassEffect(
                            selected ? .regular.tint(accent.opacity(0.28)).interactive() : .regular.interactive(),
                            in: Capsule()
                        )
                    }
                }
            }
        } else {
            HStack(spacing: 6) {
                ForEach(ScreenBreakManager.presetIntervals, id: \.self) { minutes in
                    let selected = manager.intervalMinutes == minutes
                    Button("\(minutes)m") {
                        manager.setIntervalMinutes(minutes)
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 11, weight: selected ? .semibold : .medium, design: .monospaced))
                    .foregroundStyle(selected ? accent : .white.opacity(0.80))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 5)
                    .background(
                        selected ? accent.opacity(0.22) : .white.opacity(0.08),
                        in: Capsule()
                    )
                    .overlay {
                        Capsule()
                            .strokeBorder(selected ? accent.opacity(0.55) : .white.opacity(0.16), lineWidth: 1)
                            .allowsHitTesting(false)
                    }
                }
            }
        }
    }

    private var centerSymbol: String {
        switch manager.phase {
        case .active: "eye"
        case .completed: "checkmark.circle.fill"
        case .due: "sparkles"
        case .standby: manager.enabled ? "eye" : "eye.slash"
        }
    }

    private var primaryReadout: String {
        switch manager.phase {
        case .active:
            return "\(manager.secondsRemaining)s"
        case .completed:
            return "Rested"
        case .due:
            return "20s"
        case .standby:
            return manager.nextBreakLabel
        }
    }

    private var subtitleReadout: String {
        switch manager.phase {
        case .active:
            return "Look 20 ft away"
        case .completed:
            return "Eyes refreshed"
        case .due:
            return "Time to rest your eyes"
        case .standby:
            return manager.enabled ? "Until next break" : "Reminders paused"
        }
    }
}
