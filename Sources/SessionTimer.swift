import AppKit
import AVFoundation
import SwiftUI

struct AppleBackgroundSound: Identifiable, Hashable {
    let id: String
    let name: String
    let files: [URL]

    static let off = AppleBackgroundSound(id: "", name: "Off", files: [])

    static let bundled: [AppleBackgroundSound] = {
        guard let url = Bundle.main.url(forResource: "40HzBinauralBeats", withExtension: "m4a") else {
            return []
        }
        return [AppleBackgroundSound(id: "Binaural40Hz", name: "40 Hz Focus", files: [url])]
    }()

    private static let assetRoots = [
        "/System/Library/AssetsV2",
        "/Library/Apple/System/Library/AssetsV2",
        "/Library/AssetsV2",
    ]

    private static let assetDirectoryName = "com_apple_MobileAsset_ComfortSoundsAssets"

    private static let audioExtensions: Set<String> = ["m4a", "wav", "caf", "aiff", "aif", "mp3", "aac"]

    private static let knownDisplayNames: [(id: String, name: String)] = [
        ("BrownNoise", "Dark Noise"),
        ("PinkNoise", "Balanced Noise"),
        ("WhiteNoise", "Bright Noise"),
        ("Rain", "Rain"),
        ("RainOnRoof", "Rain on Roof"),
        ("Ocean", "Ocean"),
        ("Stream", "Stream"),
        ("Fire", "Fire"),
        ("Night", "Night"),
        ("QuietNight", "Quiet Night"),
        ("Train", "Train"),
    ]

    private static let displayNameByID: [String: String] = Dictionary(
        uniqueKeysWithValues: knownDisplayNames.map { ($0.id, $0.name) }
    )

    private static let sortOrderByID: [String: Int] = Dictionary(
        uniqueKeysWithValues: knownDisplayNames.enumerated().map { ($0.element.id, $0.offset) }
    )

    static func installed() -> [AppleBackgroundSound] {
        var results = bundled
        var seenIDs = Set(results.map(\.id))
        var systemSounds: [AppleBackgroundSound] = []
        let fm = FileManager.default

        for root in assetRoots {
            let comfortDir = URL(fileURLWithPath: root, isDirectory: true)
                .appendingPathComponent(assetDirectoryName, isDirectory: true)
            guard let entries = try? fm.contentsOfDirectory(
                at: comfortDir,
                includingPropertiesForKeys: [.isDirectoryKey],
                options: [.skipsHiddenFiles]
            ) else { continue }

            for entry in entries where entry.pathExtension == "asset" {
                let infoURL = entry.appendingPathComponent("Info.plist")
                guard let data = try? Data(contentsOf: infoURL),
                      let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
                      let props = plist["MobileAssetProperties"] as? [String: Any],
                      let soundID = props["SoundName"] as? String,
                      !soundID.isEmpty,
                      !seenIDs.contains(soundID)
                else { continue }

                let assetDataURL = entry.appendingPathComponent("AssetData", isDirectory: true)
                guard let assetFiles = try? fm.contentsOfDirectory(
                    at: assetDataURL,
                    includingPropertiesForKeys: [.isRegularFileKey],
                    options: [.skipsHiddenFiles]
                ) else { continue }

                let audioFiles = assetFiles
                    .filter { audioExtensions.contains($0.pathExtension.lowercased()) }
                    .sorted {
                        $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending
                    }
                guard !audioFiles.isEmpty else { continue }

                seenIDs.insert(soundID)
                let displayName = displayNameByID[soundID] ?? fallbackDisplayName(for: soundID)
                systemSounds.append(AppleBackgroundSound(id: soundID, name: displayName, files: audioFiles))
            }
        }

        systemSounds.sort { lhs, rhs in
            let leftRank = sortOrderByID[lhs.id] ?? Int.max
            let rightRank = sortOrderByID[rhs.id] ?? Int.max
            if leftRank != rightRank { return leftRank < rightRank }
            return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
        }

        results.append(contentsOf: systemSounds)
        return results
    }

    private static func fallbackDisplayName(for identifier: String) -> String {
        var spaced = ""
        for scalar in identifier.unicodeScalars {
            if CharacterSet.uppercaseLetters.contains(scalar), !spaced.isEmpty {
                spaced.append(" ")
            }
            spaced.unicodeScalars.append(scalar)
        }
        return spaced
    }
}

@MainActor
final class SessionBackgroundAudio: NSObject, AVAudioPlayerDelegate {
    private var player: AVAudioPlayer?
    private var currentSound: AppleBackgroundSound?
    private var targetVolume: Float = 0.35
    private var lastURL: URL?

    func play(_ sound: AppleBackgroundSound, volume: Double) {
        guard !sound.files.isEmpty else {
            stop()
            return
        }
        let clamped = Self.clampVolume(volume)
        if currentSound == sound, let player, player.isPlaying {
            setVolume(volume)
            return
        }
        stop()
        currentSound = sound
        targetVolume = clamped
        startSegment(fadeIn: true)
    }

    func stop() {
        player?.delegate = nil
        player?.stop()
        player = nil
        currentSound = nil
        lastURL = nil
    }

    func setVolume(_ volume: Double) {
        let clamped = Self.clampVolume(volume)
        targetVolume = clamped
        player?.setVolume(clamped, fadeDuration: 0.15)
    }

    private func startSegment(fadeIn: Bool) {
        guard let sound = currentSound, !sound.files.isEmpty else { return }

        let url: URL
        if sound.files.count == 1 {
            url = sound.files[0]
        } else {
            let candidates = sound.files.filter { $0 != lastURL }
            url = candidates.randomElement() ?? sound.files[0]
        }
        lastURL = url

        guard let nextPlayer = try? AVAudioPlayer(contentsOf: url) else {
            stop()
            return
        }

        nextPlayer.delegate = self
        nextPlayer.numberOfLoops = sound.files.count == 1 ? -1 : 0
        nextPlayer.prepareToPlay()

        player?.delegate = nil
        player?.stop()
        player = nextPlayer

        if fadeIn {
            nextPlayer.volume = 0
            nextPlayer.play()
            nextPlayer.setVolume(targetVolume, fadeDuration: 0.6)
        } else {
            nextPlayer.volume = targetVolume
            nextPlayer.play()
        }
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor [weak self] in
            guard let self, self.player === player, flag, self.currentSound != nil else { return }
            self.startSegment(fadeIn: false)
        }
    }

    private static func clampVolume(_ volume: Double) -> Float {
        Float(min(1, max(0, volume)))
    }
}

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
    static let cycleLength = 4
    static let defaultBackgroundVolume = 0.35

    @Published private(set) var phase: Phase
    @Published private(set) var seconds = 25 * 60
    @Published private(set) var running = false
    @Published private(set) var started = false
    @Published private(set) var completedPhase: Phase?
    @Published private(set) var dailyCount = 0
    @Published private(set) var cycleIndex = 1
    @Published private var durations: [Phase: Int]
    @Published var backgroundSounds: [AppleBackgroundSound]
    @Published var backgroundSoundID: String {
        didSet {
            guard backgroundSoundID != oldValue else { return }
            preferences.set(backgroundSoundID, forKey: backgroundSoundKey)
            if selectedBackgroundSound == .off && previewingSound {
                previewingSound = false
            }
            onBackgroundAudioChanged?()
        }
    }
    @Published var backgroundVolume: Double {
        didSet {
            let clamped = Self.clampVolume(backgroundVolume)
            if backgroundVolume != clamped {
                backgroundVolume = clamped
                return
            }
            guard backgroundVolume != oldValue else { return }
            preferences.set(backgroundVolume, forKey: backgroundVolumeKey)
            onBackgroundAudioChanged?()
        }
    }
    @Published var previewingSound = false
    private(set) var sessionSeconds = 25 * 60

    var onRestStarted: (() -> Void)?
    var onBackgroundAudioChanged: (() -> Void)?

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

        let prefix = phase == .meditation ? "meditationAppleBackground" : "pomodoroAppleBackground"
        let sounds = AppleBackgroundSound.installed()
        self.backgroundSounds = sounds
        let savedSoundID = preferences.string(forKey: "\(prefix)Sound") ?? AppleBackgroundSound.off.id
        if savedSoundID == AppleBackgroundSound.off.id || sounds.contains(where: { $0.id == savedSoundID }) {
            self.backgroundSoundID = savedSoundID
        } else {
            self.backgroundSoundID = AppleBackgroundSound.off.id
        }
        let savedVolume = preferences.object(forKey: "\(prefix)Volume") as? Double
        self.backgroundVolume = Self.clampVolume(savedVolume ?? Self.defaultBackgroundVolume)

        loadDailyStats()
        reset()
    }

    var isMeditation: Bool { phase == .meditation }
    var title: String { isMeditation ? "Meditation" : "Pomodoro" }
    var symbol: String { isMeditation ? "leaf" : "timer" }
    var timeLabel: String { String(format: "%02d:%02d", seconds / 60, seconds % 60) }

    private var backgroundPrefix: String {
        isMeditation ? "meditationAppleBackground" : "pomodoroAppleBackground"
    }
    private var backgroundSoundKey: String { "\(backgroundPrefix)Sound" }
    private var backgroundVolumeKey: String { "\(backgroundPrefix)Volume" }
    private var dailyPrefix: String { isMeditation ? "meditation" : "pomodoro" }
    private var dailyCountKey: String { "\(dailyPrefix)DailyCount" }
    private var dailyDateKey: String { "\(dailyPrefix)DailyDate" }
    private var cycleIndexKey: String { "pomodoroCycleIndex" }

    var selectedBackgroundSound: AppleBackgroundSound {
        backgroundSounds.first { $0.id == backgroundSoundID } ?? .off
    }

    var activeBackgroundSound: (sound: AppleBackgroundSound, volume: Double)? {
        guard running || previewingSound else { return nil }
        let sound = selectedBackgroundSound
        guard sound != .off, !sound.files.isEmpty else { return nil }
        return (sound, backgroundVolume)
    }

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
        ensureToday(now: now)
        if previewingSound {
            previewingSound = false
        }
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
        onBackgroundAudioChanged?()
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

    func skipRest() {
        guard !isMeditation else { return }
        phase = .focus
        reset()
    }

    func refreshBackgroundSounds(_ sounds: [AppleBackgroundSound]? = nil) {
        let updated = sounds ?? AppleBackgroundSound.installed()
        if backgroundSounds != updated {
            backgroundSounds = updated
        }
        if backgroundSoundID != AppleBackgroundSound.off.id,
           !updated.contains(where: { $0.id == backgroundSoundID }) {
            backgroundSoundID = AppleBackgroundSound.off.id
        }
    }

    func toggleSoundPreview() {
        if previewingSound {
            stopSoundPreview()
            return
        }
        let sound = selectedBackgroundSound
        guard sound != .off, !sound.files.isEmpty else { return }
        previewingSound = true
        onBackgroundAudioChanged?()
    }

    func stopSoundPreview() {
        guard previewingSound else { return }
        previewingSound = false
        onBackgroundAudioChanged?()
    }

    func update(now: Date = .now) {
        guard let deadline else { return }
        timeLeft = max(0, deadline.timeIntervalSince(now))
        let remaining = Int(ceil(timeLeft))
        if seconds != remaining { seconds = remaining }
        if remaining == 0 {
            let finished = phase
            let next = phase.next
            if finished == .focus || finished == .meditation {
                recordCompletion(for: finished, now: now)
            }
            phase = next
            reset()
            completedPhase = finished
            completion()
            if finished == .focus && next == .rest {
                onRestStarted?()
            }
        }
    }

    func refreshDailyStatsIfNeeded(now: Date = .now) {
        ensureToday(now: now)
    }

    private func loadDailyStats(now: Date = .now) {
        let today = Self.dayKey(for: now)
        let savedDate = preferences.string(forKey: dailyDateKey)
        if savedDate == today {
            dailyCount = max(0, preferences.integer(forKey: dailyCountKey))
            if !isMeditation {
                let savedCycle = preferences.integer(forKey: cycleIndexKey)
                cycleIndex = (1...Self.cycleLength).contains(savedCycle) ? savedCycle : 1
            } else {
                cycleIndex = 1
            }
        } else {
            dailyCount = 0
            cycleIndex = 1
            preferences.set(today, forKey: dailyDateKey)
            preferences.set(0, forKey: dailyCountKey)
            if !isMeditation {
                preferences.set(1, forKey: cycleIndexKey)
            }
        }
    }

    private func ensureToday(now: Date = .now) {
        let today = Self.dayKey(for: now)
        guard preferences.string(forKey: dailyDateKey) != today else { return }
        dailyCount = 0
        cycleIndex = 1
        preferences.set(today, forKey: dailyDateKey)
        preferences.set(0, forKey: dailyCountKey)
        if !isMeditation {
            preferences.set(1, forKey: cycleIndexKey)
        }
    }

    private func recordCompletion(for finished: Phase, now: Date) {
        ensureToday(now: now)
        dailyCount += 1
        preferences.set(dailyCount, forKey: dailyCountKey)
        if finished == .focus {
            cycleIndex = cycleIndex >= Self.cycleLength ? 1 : cycleIndex + 1
            preferences.set(cycleIndex, forKey: cycleIndexKey)
        }
    }

    private static func dayKey(for date: Date) -> String {
        let formatter = DateFormatter()
        formatter.calendar = Calendar.autoupdatingCurrent
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone.autoupdatingCurrent
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: date)
    }

    private func stop() {
        let wasRunning = running
        ticker?.invalidate()
        ticker = nil
        deadline = nil
        running = false
        if wasRunning {
            onBackgroundAudioChanged?()
        }
    }

    private static func clamp(_ minutes: Int) -> Int {
        min(Self.minuteRange.upperBound, max(Self.minuteRange.lowerBound, minutes))
    }

    private static func clampVolume(_ volume: Double) -> Double {
        min(1, max(0, volume))
    }
}

struct SessionTimerPanel: View {
    private static let appleBackgroundSoundsSettingsURL = URL(
        string: "x-apple.systempreferences:com.apple.Accessibility-Settings.extension?Audio"
    )!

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
        Group {
            if #available(macOS 26, *) {
                GlassEffectContainer(spacing: 12) {
                    content
                }
            } else {
                content
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 28))
            }
        }
        .onAppear {
            timer.refreshDailyStatsIfNeeded()
            timer.refreshBackgroundSounds()
        }
        .onDisappear {
            timer.stopSoundPreview()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            timer.refreshDailyStatsIfNeeded()
            timer.refreshBackgroundSounds()
        }
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: 11) {
            HStack {
                ZStack(alignment: .leading) {
                    PanelDragRegion()
                        .frame(maxWidth: .infinity, minHeight: 25, maxHeight: 25)
                        .accessibilityHidden(true)
                    HStack(spacing: 8) {
                        Text(timer.title)
                            .font(.headline)
                            .accessibilityAddTraits(.isHeader)
                        dailyCountPill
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
            if !timer.isMeditation {
                cycleIndicator
                    .frame(maxWidth: .infinity)
            }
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
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
            }
            backgroundSoundSection
        }
        .padding(20)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .foregroundStyle(.white)
        .environment(\.colorScheme, .dark)
    }

    @ViewBuilder
    private var backgroundSoundSection: some View {
        let hasSound = timer.selectedBackgroundSound != .off
        let sectionContent = VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text("Background sound")
                    .font(.system(size: 12))
                    .foregroundStyle(.white.opacity(0.88))
                    .lineLimit(1)
                Spacer(minLength: 4)
                Picker("Background sound", selection: $timer.backgroundSoundID) {
                    Text("Off").tag(AppleBackgroundSound.off.id)
                    ForEach(timer.backgroundSounds) { sound in
                        Text(sound.name).tag(sound.id)
                    }
                }
                .pickerStyle(.menu)
                .labelsHidden()
                .controlSize(.small)
                .frame(maxWidth: 132)
                .accessibilityLabel("Background sound")

                Button {
                    timer.toggleSoundPreview()
                } label: {
                    Image(systemName: timer.previewingSound ? "stop.fill" : "play.fill")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(.white)
                }
                .modifier(SessionTimerGlassChrome(height: 24, circular: true, prominent: timer.previewingSound))
                .disabled(!hasSound)
                .opacity(hasSound ? 1 : 0.45)
                .accessibilityLabel(timer.previewingSound ? "Stop sound preview" : "Preview background sound")
                .help(timer.previewingSound ? "Stop sound preview" : "Preview background sound")
            }

            HStack(spacing: 8) {
                Image(systemName: "speaker.fill")
                    .font(.system(size: 10))
                    .foregroundStyle(.white.opacity(hasSound ? 0.65 : 0.35))
                    .accessibilityHidden(true)
                Slider(value: $timer.backgroundVolume, in: 0...1)
                    .controlSize(.small)
                    .tint(Self.accent(for: displayedPhase))
                    .disabled(!hasSound)
                    .accessibilityLabel("Background volume")
                Image(systemName: "speaker.wave.3.fill")
                    .font(.system(size: 10))
                    .foregroundStyle(.white.opacity(hasSound ? 0.65 : 0.35))
                    .accessibilityHidden(true)
            }

            Button {
                NSWorkspace.shared.open(Self.appleBackgroundSoundsSettingsURL)
            } label: {
                HStack(spacing: 4) {
                    Text("Open Apple’s Background Sounds settings")
                        .font(.system(size: 10.5))
                    Image(systemName: "arrow.up.forward")
                        .font(.system(size: 9, weight: .medium))
                }
                .foregroundStyle(.white.opacity(0.66))
            }
            .buttonStyle(.plain)
            .help("Open Apple’s Background Sounds settings")
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 9)

        if #available(macOS 26, *) {
            sectionContent
                .glassEffect(
                    .regular.tint(.black.opacity(0.14)),
                    in: RoundedRectangle(cornerRadius: 14, style: .continuous)
                )
        } else {
            sectionContent
                .background(.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .strokeBorder(.white.opacity(0.12), lineWidth: 1)
                        .allowsHitTesting(false)
                }
        }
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
    private var dailyCountPill: some View {
        let label = HStack(spacing: 4) {
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 9))
                .foregroundStyle(Self.accent(for: displayedPhase))
            Text("\(timer.dailyCount) today")
                .font(.system(size: 10, weight: .medium))
                .monospacedDigit()
                .foregroundStyle(.white.opacity(0.88))
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 2.5)

        if #available(macOS 26, *) {
            label
                .glassEffect(.regular.tint(.white.opacity(0.06)), in: Capsule())
        } else {
            label
                .background(.white.opacity(0.08), in: Capsule())
        }
    }

    @ViewBuilder
    private var cycleIndicator: some View {
        let focusAccent = Self.accent(for: .focus)
        let row = HStack(spacing: 8) {
            HStack(spacing: 5) {
                ForEach(1...SessionTimer.cycleLength, id: \.self) { step in
                    let isDone = step < timer.cycleIndex
                    let isCurrent = step == timer.cycleIndex
                    Circle()
                        .fill(isDone ? focusAccent : (isCurrent ? focusAccent.opacity(0.45) : .white.opacity(0.18)))
                        .overlay {
                            if isCurrent {
                                Circle()
                                    .strokeBorder(focusAccent, lineWidth: 1.5)
                            }
                        }
                        .frame(width: 7, height: 7)
                }
            }
            Text("Cycle \(timer.cycleIndex)/\(SessionTimer.cycleLength)")
                .font(.system(size: 10.5, weight: .medium))
                .monospacedDigit()
                .foregroundStyle(.white.opacity(0.82))
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 4)

        if #available(macOS 26, *) {
            row
                .glassEffect(.regular.tint(.black.opacity(0.12)), in: Capsule())
        } else {
            row
                .background(.white.opacity(0.07), in: Capsule())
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

    private var buttonLabel: String {
        if timer.isMeditation {
            if timer.started {
                return timer.dailyCount > 0 ? "\(timer.timeLabel) · \(timer.dailyCount)" : timer.timeLabel
            }
            return "\(timer.dailyCount)"
        } else {
            if timer.started {
                return "\(timer.timeLabel) · \(timer.cycleIndex)/\(SessionTimer.cycleLength)"
            }
            return timer.dailyCount > 0 ? "\(timer.title) · \(timer.dailyCount)" : timer.title
        }
    }

    private var helpSummary: String {
        if timer.isMeditation {
            let base = timer.started ? "\(timer.phase.rawValue) · \(timer.timeLabel)" : "Open \(timer.title) timer"
            return "\(base) · \(timer.dailyCount) today"
        }
        let base = timer.started ? "\(timer.phase.rawValue) · \(timer.timeLabel)" : "Open \(timer.title) timer"
        return "\(base) · Cycle \(timer.cycleIndex)/\(SessionTimer.cycleLength) · \(timer.dailyCount) today"
    }

    var body: some View {
        Button(action: action) {
            if timer.isMeditation && !timer.started && timer.dailyCount == 0 {
                Image(systemName: timer.symbol)
            } else {
                Label(buttonLabel, systemImage: timer.symbol)
                    .monospacedDigit()
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Open \(timer.title) timer")
        .accessibilityValue(timer.started ? buttonLabel : "\(timer.dailyCount) today")
        .help(helpSummary)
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
