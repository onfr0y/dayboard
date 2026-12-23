import AppKit
import SwiftUI

@MainActor
final class SessionTimer: ObservableObject {
    enum Phase: String, CaseIterable {
        case focus = "Focus"
        case rest = "Break"
        case meditation = "Meditation"

        var next: Self {
            switch self {
            case .focus: .rest
            case .rest: .focus
            case .meditation: .meditation
            }
        }

        var durationKey: String {
            switch self {
            case .focus: "pomodoroFocusMinutes"
            case .rest: "pomodoroBreakMinutes"
            case .meditation: "meditationMinutes"
            }
        }

        var defaultMinutes: Int {
            switch self {
            case .focus: 25
            case .rest: 5
            case .meditation: 10
            }
        }

        var completionLabel: String { "\(rawValue) complete" }
    }

    static let minuteRange = 1...180

    @Published private(set) var phase: Phase
    @Published private(set) var seconds = 25 * 60
    @Published private(set) var running = false
    @Published private(set) var started = false
    @Published private(set) var completedPhase: Phase?
    @Published private var durations: [Phase: Int]
    private(set) var sessionSeconds = 25 * 60

    private let preferences: UserDefaults
    private let completion: () -> Void
    private var deadline: Date?
    private var timeLeft: TimeInterval = 25 * 60
    private var ticker: Timer?

    init(phase: Phase = .focus, preferences: UserDefaults = .standard,
         completion: @escaping () -> Void = { NSSound.beep() }) {
        self.phase = phase
        self.preferences = preferences
        self.completion = completion
        durations = Dictionary(uniqueKeysWithValues: Phase.allCases.map { phase in
            let saved = preferences.object(forKey: phase.durationKey) as? Int
            return (phase, Self.clamp(saved ?? phase.defaultMinutes))
        })
        reset()
    }

    var isMeditation: Bool { phase == .meditation }
    var title: String { isMeditation ? "Meditation" : "Pomodoro" }
    var symbol: String { isMeditation ? "leaf" : "timer" }
    var timeLabel: String { String(format: "%02d:%02d", seconds / 60, seconds % 60) }

    func minutes(for phase: Phase) -> Int {
        durations[phase] ?? phase.defaultMinutes
    }

    func setMinutes(_ minutes: Int, for phase: Phase) {
        let clamped = Self.clamp(minutes)
        durations[phase] = clamped
        preferences.set(clamped, forKey: phase.durationKey)
        if !started && phase == self.phase { reset() }
    }

    func select(_ phase: Phase) {
        guard !started, !isMeditation, phase != .meditation, phase != self.phase else { return }
        self.phase = phase
        reset()
    }

    func toggleRunning() {
        if running { pause() } else { start() }
    }

    func start(now: Date = .now) {
        guard !running else { return }
        deadline = now.addingTimeInterval(timeLeft)
        completedPhase = nil
        started = true
        running = true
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

    func pause(now: Date = .now) {
        guard running else { return }
        update(now: now)
        stop()
    }

    func reset() {
        stop()
        started = false
        completedPhase = nil
        sessionSeconds = minutes(for: phase) * 60
        seconds = sessionSeconds
        timeLeft = TimeInterval(seconds)
    }

    func update(now: Date = .now) {
        guard let deadline else { return }
        timeLeft = max(0, deadline.timeIntervalSince(now))
        let remaining = Int(ceil(timeLeft))
        if seconds != remaining { seconds = remaining }
        if remaining == 0 {
            let finished = phase
            phase = phase.next
            reset()
            completedPhase = finished
            completion()
        }
    }

    private func stop() {
        ticker?.invalidate()
        ticker = nil
        deadline = nil
        running = false
    }

    private static func clamp(_ minutes: Int) -> Int {
        min(Self.minuteRange.upperBound, max(Self.minuteRange.lowerBound, minutes))
    }
}

struct SessionTimerPanel: View {
    @ObservedObject var timer: SessionTimer
    let dismiss: () -> Void
    @Namespace private var glassNamespace
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var displayedPhase: SessionTimer.Phase { timer.completedPhase ?? timer.phase }
    private var statusText: String? {
        if timer.completedPhase != nil { return "Done" }
        if timer.running { return "Active" }
        if timer.started { return "Paused" }
        return nil
    }

    static func accent(for phase: SessionTimer.Phase) -> Color {
        phase == .focus
            ? Color(red: 0.62, green: 0.77, blue: 0.97)
            : Color(red: 0.68, green: 0.85, blue: 0.73)
    }

    var body: some View {
        if #available(macOS 26, *) {
            GlassEffectContainer(spacing: 12) {
                content
            }
        } else {
            content
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 28))
        }
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: 13) {
            HStack {
                ZStack(alignment: .leading) {
                    PanelDragRegion()
                        .frame(maxWidth: .infinity, minHeight: 25, maxHeight: 25)
                        .accessibilityHidden(true)
                    HStack(spacing: 8) {
                        Text(timer.title)
                            .font(.headline)
                            .accessibilityAddTraits(.isHeader)
                        if let statusText {
                            statusPill(statusText)
                        }
                    }
                    .allowsHitTesting(false)
                }
                Button(action: dismiss) {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.white)
                }
                .modifier(SessionTimerGlassChrome(height: 25, circular: true))
                .keyboardShortcut(.cancelAction)
                .accessibilityLabel("Close \(timer.title)")
            }
            if !timer.isMeditation {
                phasePicker
            }

            SessionDial(timer: timer)
                .frame(maxWidth: .infinity)
            reset
                .frame(maxWidth: .infinity)
            Divider()
                .overlay(.white.opacity(0.12))
            if timer.isMeditation {
                duration("Duration in minutes", phase: .meditation)
                    .disabled(timer.started)
            } else {
                duration("Focus minutes", phase: .focus)
                duration("Break minutes", phase: .rest)
            }
            if timer.started && !timer.isMeditation {
                Text("New lengths apply on reset or next session.")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
        }
        .padding(22)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .foregroundStyle(.white)
        .environment(\.colorScheme, .dark)
    }

    @ViewBuilder
    private func statusPill(_ text: String) -> some View {
        let accent = Self.accent(for: displayedPhase)
        let label = HStack(spacing: 4) {
            Circle()
                .fill(timer.running || timer.completedPhase != nil ? accent : .white.opacity(0.55))
                .frame(width: 5, height: 5)
            Text(text)
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(.white.opacity(0.9))
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 2.5)

        if #available(macOS 26, *) {
            label
                .glassEffect(
                    .regular.tint(accent.opacity(timer.running || timer.completedPhase != nil ? 0.22 : 0.08)),
                    in: Capsule()
                )
        } else {
            label
                .background(.white.opacity(0.10), in: Capsule())
        }
    }

    @ViewBuilder
    private var phasePicker: some View {
        if #available(macOS 26, *) {
            HStack(spacing: 2) {
                ForEach([SessionTimer.Phase.focus, .rest], id: \.self) { phase in
                    let selected = timer.phase == phase
                    Button {
                        withAnimation(reduceMotion ? nil : .spring(response: 0.32, dampingFraction: 0.84)) {
                            timer.select(phase)
                        }
                    } label: {
                        Text(phase.rawValue)
                            .font(.system(size: 12, weight: selected ? .semibold : .medium))
                            .foregroundStyle(selected ? .white : .white.opacity(0.72))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 5)
                            .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .background {
                        if selected {
                            Capsule()
                                .fill(.clear)
                                .glassEffect(
                                    .regular.tint(Self.accent(for: phase).opacity(0.26)).interactive(),
                                    in: Capsule()
                                )
                                .glassEffectID("phaseSelection", in: glassNamespace)
                        }
                    }
                    .accessibilityAddTraits(selected ? .isSelected : [])
                }
            }
            .padding(3)
            .glassEffect(.regular, in: Capsule())
            .opacity(timer.started ? 0.55 : 1)
            .disabled(timer.started)
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Session type")
        } else {
            Picker("Session type", selection: Binding(get: { timer.phase }, set: { timer.select($0) })) {
                ForEach([SessionTimer.Phase.focus, .rest], id: \.self) { phase in
                    Text(phase.rawValue).tag(phase)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .disabled(timer.started)
        }
    }

    private var reset: some View {
        Button { timer.reset() } label: {
            Label("Reset", systemImage: "arrow.counterclockwise")
                .foregroundStyle(.white)
        }
        .modifier(SessionTimerGlassChrome(height: 34))
        .help("Reset to the chosen duration")
    }

    @ViewBuilder
    private func duration(_ label: String, phase: SessionTimer.Phase) -> some View {
        let value = Binding(get: { timer.minutes(for: phase) },
                            set: { timer.setMinutes($0, for: phase) })
        if #available(macOS 26, *) {
            HStack {
                Text(label)
                    .font(.system(size: 12))
                    .foregroundStyle(.white.opacity(0.88))
                Spacer()
                HStack(spacing: 4) {
                    Button {
                        timer.setMinutes(timer.minutes(for: phase) - 1, for: phase)
                    } label: {
                        Image(systemName: "minus")
                            .font(.system(size: 10, weight: .semibold))
                            .frame(width: 22, height: 22)
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .disabled(timer.minutes(for: phase) <= SessionTimer.minuteRange.lowerBound)
                    .accessibilityLabel("Decrease \(label)")

                    TextField(label, value: value, format: .number.grouping(.never))
                        .textFieldStyle(.plain)
                        .labelsHidden()
                        .multilineTextAlignment(.center)
                        .font(.system(size: 12, weight: .medium, design: .monospaced))
                        .monospacedDigit()
                        .frame(width: 36)

                    Button {
                        timer.setMinutes(timer.minutes(for: phase) + 1, for: phase)
                    } label: {
                        Image(systemName: "plus")
                            .font(.system(size: 10, weight: .semibold))
                            .frame(width: 22, height: 22)
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .disabled(timer.minutes(for: phase) >= SessionTimer.minuteRange.upperBound)
                    .accessibilityLabel("Increase \(label)")
                }
                .padding(.horizontal, 5)
                .padding(.vertical, 2)
                .glassEffect(.regular.interactive(), in: Capsule())
            }
        } else {
            HStack {
                Text(label).font(.system(size: 12))
                Spacer()
                TextField(label, value: value, format: .number.grouping(.never))
                    .labelsHidden()
                    .multilineTextAlignment(.trailing)
                    .font(.system(size: 12, design: .monospaced))
                    .frame(width: 45)
                Stepper(label, value: value, in: SessionTimer.minuteRange)
                    .labelsHidden()
            }
        }
    }
}

private struct SessionDial: View {
    @ObservedObject var timer: SessionTimer
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private var feedbackCount = SwiftUI.State<Int>(wrappedValue: 0)

    private let diameter: CGFloat = 176
    private var displayedPhase: SessionTimer.Phase { timer.completedPhase ?? timer.phase }
    private var accent: Color { SessionTimerPanel.accent(for: displayedPhase) }
    private var symbol: String {
        if finished { return "checkmark" }
        switch displayedPhase {
        case .focus: return "timer"
        case .rest: return "cup.and.saucer"
        case .meditation: return "leaf"
        }
    }
    private var holdHint: String {
        if timer.running { return "Hold to pause" }
        return timer.started ? "Hold to resume" : "Hold to start"
    }

    private var finished: Bool { timer.completedPhase != nil }
    private var remaining: Int { finished ? 0 : timer.seconds }
    private var progress: Double { 1 - Double(remaining) / Double(timer.sessionSeconds) }

    var body: some View {
        ZStack {
            if #available(macOS 26, *) {
                Circle()
                    .fill(.clear)
                    .glassEffect(.regular.tint(.black.opacity(0.16)), in: Circle())
            } else {
                Circle()
                    .fill(.black.opacity(0.22))
                Circle()
                    .strokeBorder(.white.opacity(0.16), lineWidth: 1)
            }

            ForEach(0..<60) { position in
                let major = position.isMultiple(of: 5)
                Capsule()
                    .fill(.white.opacity(major ? 0.44 : 0.19))
                    .frame(width: major ? 2 : 1, height: major ? 7 : 4)
                    .offset(y: -(diameter / 2 - 10))
                    .rotationEffect(.degrees(Double(position) * 6))
            }

            Circle()
                .strokeBorder(.white.opacity(0.10), lineWidth: 3)
                .padding(21)
            ZStack {
                Circle()
                    .trim(from: 0, to: progress)
                    .stroke(accent, style: StrokeStyle(lineWidth: 3, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                Circle()
                    .fill(accent)
                    .frame(width: 7, height: 7)
                    .offset(y: -(diameter / 2 - 22.5))
                    .rotationEffect(.degrees(progress * 360))
            }
            .padding(22.5)
            .animation(reduceMotion || !timer.running || progress == 0 ? nil : .linear(duration: 0.9),
                       value: progress)

            if #available(macOS 26, *) {
                Circle()
                    .fill(.clear)
                    .glassEffect(
                        .regular.tint(accent.opacity(timer.running ? 0.18 : 0.08)).interactive(),
                        in: Circle()
                    )
                    .padding(31)
            } else {
                Circle()
                    .fill(.white.opacity(0.055))
                    .overlay { Circle().strokeBorder(.white.opacity(0.12)) }
                    .padding(31)
            }
            VStack(spacing: 4) {
                Image(systemName: symbol)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(accent)
                Text(finished ? "00:00" : timer.timeLabel)
                    .font(.system(size: 32, weight: .light, design: .rounded))
                    .monospacedDigit()
                    .contentTransition(.numericText(countsDown: true))
                    .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: remaining)
                if let phase = timer.completedPhase {
                    Text(phase == .meditation ? "Complete" : phase.completionLabel)
                        .font(.system(size: 10))
                }
                Text(holdHint)
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
            }
        }
        .frame(width: diameter, height: diameter)
        .keyframeAnimator(initialValue: 1.0, trigger: feedbackCount.wrappedValue) { content, scale in
            content.scaleEffect(scale)
        } keyframes: { _ in
            CubicKeyframe(0.96, duration: 0.08)
            CubicKeyframe(1.0, duration: 0.18)
        }
        .allowsHitTesting(false)
        .overlay {
            PanelDragRegion(onPress: pressDial)
                .help("Press and hold to control the timer. Drag to move the panel.")
                .accessibilityHidden(true)
        }
        .focusable()
        .onKeyPress(.space) {
            pressDial()
            return .handled
        }
        .accessibilityElement(children: .ignore)
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { pressDial() }
        .accessibilityLabel(timer.completedPhase?.completionLabel ?? "\(displayedPhase.rawValue) timer")
        .accessibilityValue("\(remaining / 60) minutes, \(remaining % 60) seconds remaining")
    }

    private func pressDial() {
        timer.toggleRunning()
        NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
        if !reduceMotion { feedbackCount.wrappedValue += 1 }
    }
}

struct SessionTimerButton: View {
    @ObservedObject var timer: SessionTimer
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            if timer.isMeditation && !timer.started {
                Image(systemName: timer.symbol)
            } else {
                Label(timer.started ? timer.timeLabel : timer.title, systemImage: timer.symbol)
                    .monospacedDigit()
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Open \(timer.title) timer")
        .accessibilityValue(timer.started ? timer.timeLabel : "")
        .help(timer.started ? "\(timer.phase.rawValue) · \(timer.timeLabel)" : "Open \(timer.title) timer")
    }
}

struct PanelDragRegion: NSViewRepresentable {
    var onPress: (() -> Void)? = nil

    func makeNSView(context: Context) -> DragView { DragView() }

    func updateNSView(_ view: DragView, context: Context) {
        view.onPress = onPress
    }

    final class DragView: NSView {
        var onPress: (() -> Void)?
        private var pointerStart: NSPoint?
        private var windowStart: NSPoint = .zero
        private var hold: Task<Void, Never>?
        private var dragging = false
        private var pressed = false

        override var mouseDownCanMoveWindow: Bool { false }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        override func resetCursorRects() {
            addCursorRect(bounds, cursor: .openHand)
        }

        override func mouseDown(with event: NSEvent) {
            guard let window else { return }
            guard onPress != nil else {
                window.performDrag(with: event)
                return
            }
            pointerStart = window.convertPoint(toScreen: event.locationInWindow)
            windowStart = window.frame.origin
            dragging = false
            pressed = false
            hold?.cancel()
            hold = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(450))
                guard !Task.isCancelled else { return }
                self?.activatePress()
            }
        }

        override func mouseDragged(with event: NSEvent) {
            guard let window, let pointerStart, !pressed else { return }
            let pointer = window.convertPoint(toScreen: event.locationInWindow)
            let dx = pointer.x - pointerStart.x
            let dy = pointer.y - pointerStart.y
            guard dragging || hypot(dx, dy) >= 4 else { return }
            dragging = true
            hold?.cancel()
            window.setFrameOrigin(NSPoint(x: windowStart.x + dx, y: windowStart.y + dy))
        }

        override func mouseUp(with event: NSEvent) {
            hold?.cancel()
            hold = nil
            pointerStart = nil
        }

        private func activatePress() {
            guard window != nil, pointerStart != nil, !dragging, !pressed,
                  NSEvent.pressedMouseButtons & 1 != 0 else { return }
            pressed = true
            hold?.cancel()
            onPress?()
        }
    }
}

private struct SessionTimerGlassChrome: ViewModifier {
    var height: CGFloat
    var circular = false
    var prominent = false

    func body(content: Content) -> some View {
        if #available(macOS 26, *) {
            let sized = content
                .controlSize(height > 25 ? .large : .small)
                .frame(minWidth: circular ? height : nil, minHeight: height)
            if prominent {
                if circular {
                    sized
                        .buttonStyle(.glassProminent)
                        .buttonBorderShape(.circle)
                } else {
                    sized
                        .buttonStyle(.glassProminent)
                        .buttonBorderShape(.capsule)
                }
            } else {
                if circular {
                    sized
                        .buttonStyle(.glass)
                        .buttonBorderShape(.circle)
                } else {
                    sized
                        .buttonStyle(.glass)
                        .buttonBorderShape(.capsule)
                }
            }
        } else {
            let capsule = Capsule()
            content
                .controlSize(height > 25 ? .large : .small)
                .frame(minHeight: height)
                .background(.white.opacity(0.10), in: capsule)
                .overlay {
                    capsule.strokeBorder(.white.opacity(0.24), lineWidth: 1)
                        .allowsHitTesting(false)
                }
                .buttonStyle(.bordered)
        }
    }
}
