import AppKit
import Combine
import CoreImage
import ImageIO
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

@MainActor
final class ScreenBreakController: NSObject, ObservableObject, NSMenuDelegate {
    nonisolated static let enabledKey = "screenBreakEnabled"
    nonisolated static let intervalKey = "screenBreakInterval"
    nonisolated static let durationKey = "screenBreakDuration"

    static let defaultIntervalMinutes = 20
    static let defaultDurationSeconds = 20
    static let intervalOptions = [15, 20, 30, 45, 60]
    static let durationOptions = [20, 30, 60]
    static let snoozeMinutes = 5
    static let warningLeadSeconds = 30
    static let finalCountdownSeconds = 5

    static let wallpaperURL = URL.applicationSupportDirectory
        .appending(path: "Dayboard/screen-break-wallpaper.jpg")

    @Published var enabled: Bool {
        didSet {
            guard isInitialized, enabled != oldValue else { return }
            preferences.set(enabled, forKey: Self.enabledKey)
            handleEnabledChanged()
        }
    }

    @Published var intervalMinutes: Int {
        didSet {
            guard isInitialized else { return }
            let clamped = max(1, min(180, intervalMinutes))
            if intervalMinutes != clamped {
                intervalMinutes = clamped
                return
            }
            guard clamped != oldValue else { return }
            preferences.set(clamped, forKey: Self.intervalKey)
            if enabled && !isBreakActive && warningSeconds == nil && !isDeferring {
                scheduleNextBreak(inMinutes: clamped)
            } else if !enabled {
                nextBreakSeconds = nil
            }
        }
    }

    @Published var durationSeconds: Int {
        didSet {
            guard isInitialized else { return }
            let clamped = max(5, min(600, durationSeconds))
            if durationSeconds != clamped {
                durationSeconds = clamped
                return
            }
            guard clamped != oldValue else { return }
            preferences.set(clamped, forKey: Self.durationKey)
            if !isBreakActive {
                remaining = clamped
                breakTotalSeconds = clamped
            }
        }
    }

    @Published var remaining: Int
    @Published var warningSeconds: Int?
    @Published var finalSeconds: Int?
    @Published var nextBreakSeconds: Int?
    @Published var isBreakActive = false
    @Published var isPomodoroBreak = false
    @Published private(set) var isDeferring = false
    @Published private(set) var breakTotalSeconds: Int
    @Published private(set) var hasCustomWallpaper: Bool
    @Published private(set) var wallpaperRevision = 0

    private let preferences: UserDefaults
    private let shouldDefer: () -> Bool
    private var isInitialized = false

    private var ticker: Timer?
    private var nextBreakDate: Date?
    private var breakDeadline: Date?
    private var finalDeadline: Date?
    private var warningPanel: DesktopPanel?
    private var breakPanels: [ScreenBreakPanel] = []
    private var wallpaperPickerWindow: NSWindow?

    private weak var activePomodoroTimer: SessionTimer?
    private var pomodoroCancellables: Set<AnyCancellable> = []

    private let ciContext = CIContext(options: [.useSoftwareRenderer: false])
    private var blurCache: [String: NSImage] = [:]

    private lazy var woop: NSSound? = {
        if let url = Bundle.main.url(forResource: "BreakWoop", withExtension: "wav"),
           let sound = NSSound(contentsOf: url, byReference: true) {
            return sound
        }
        return NSSound(named: NSSound.Name("Submarine")) ?? NSSound(named: NSSound.Name("Glass"))
    }()

    init(shouldDefer: @escaping () -> Bool = { false }) {
        let defaults = UserDefaults.standard
        let savedEnabled = defaults.object(forKey: Self.enabledKey) as? Bool ?? true
        let savedInterval = max(1, min(180, defaults.object(forKey: Self.intervalKey) as? Int ?? Self.defaultIntervalMinutes))
        let savedDuration = max(5, min(600, defaults.object(forKey: Self.durationKey) as? Int ?? Self.defaultDurationSeconds))

        self.preferences = defaults
        self.shouldDefer = shouldDefer
        self.enabled = savedEnabled
        self.intervalMinutes = savedInterval
        self.durationSeconds = savedDuration
        self.remaining = savedDuration
        self.breakTotalSeconds = savedDuration
        self.hasCustomWallpaper = FileManager.default.fileExists(atPath: Self.wallpaperURL.path)

        super.init()
        self.isInitialized = true

        let workspaceCenter = NSWorkspace.shared.notificationCenter
        workspaceCenter.addObserver(
            self,
            selector: #selector(handleScreensDidSleep),
            name: NSWorkspace.screensDidSleepNotification,
            object: nil
        )
        workspaceCenter.addObserver(
            self,
            selector: #selector(handleScreensDidWake),
            name: NSWorkspace.screensDidWakeNotification,
            object: nil
        )

        start()
    }

    nonisolated deinit {
        NSWorkspace.shared.notificationCenter.removeObserver(self)
    }

    var breakProgress: Double {
        guard breakTotalSeconds > 0 else { return 0 }
        let elapsed = Double(breakTotalSeconds - remaining)
        return min(1, max(0, elapsed / Double(breakTotalSeconds)))
    }

    // MARK: - Lifecycle

    func start() {
        guard enabled else {
            nextBreakDate = nil
            nextBreakSeconds = nil
            if !isBreakActive { stopTicker() }
            return
        }
        if nextBreakDate == nil && !isBreakActive && warningSeconds == nil && !isDeferring {
            scheduleNextBreak(inMinutes: intervalMinutes)
        }
        ensureTicker()
    }

    func stop() {
        stopTicker()
        dismissWarningPanel(animated: false)
        clearWarningState()
        if isBreakActive {
            closeBreakPanels(animated: false)
            clearPomodoroBinding()
            isBreakActive = false
            isPomodoroBreak = false
        }
        nextBreakDate = nil
        nextBreakSeconds = nil
        breakDeadline = nil
    }

    func resetAfterAway() {
        if isBreakActive && !isPomodoroBreak {
            finishBreak(snooze: false, animated: false)
        }
        dismissWarningPanel(animated: false)
        clearWarningState()
        if enabled {
            scheduleNextBreak(inMinutes: intervalMinutes)
            ensureTicker()
        } else {
            nextBreakDate = nil
            nextBreakSeconds = nil
            if !isBreakActive { stopTicker() }
        }
    }

    func displaysChanged() {
        blurCache.removeAll()
        if isBreakActive {
            rebuildBreakPanels(animated: false)
        }
        if let warningPanel, warningPanel.isVisible, let frame = warningPanelFrame() {
            warningPanel.setFrame(frame, display: true)
        }
    }

    // MARK: - Starting & Finishing Breaks

    func startManualBreak() {
        guard !isBreakActive else { return }
        dismissWarningPanel(animated: false)
        clearWarningState()
        beginBreak(duration: durationSeconds, pomodoroTimer: nil)
    }

    func startPomodoroBreak(_ timer: SessionTimer) {
        dismissWarningPanel(animated: false)
        clearWarningState()
        if isBreakActive {
            closeBreakPanels(animated: false)
            clearPomodoroBinding()
        }
        let duration = max(1, timer.seconds > 0 ? timer.seconds : timer.minutes(for: .rest) * 60)
        beginBreak(duration: duration, pomodoroTimer: timer)
    }

    func finishBreak(snooze: Bool = false, animated: Bool = true) {
        finishBreakInternal(snooze: snooze, animated: animated, userInitiated: true)
    }

    func skipWarning() {
        dismissWarningPanel(animated: true)
        clearWarningState()
        if enabled {
            scheduleNextBreak(inMinutes: intervalMinutes)
            ensureTicker()
        } else {
            nextBreakDate = nil
            nextBreakSeconds = nil
            stopTicker()
        }
    }

    func snoozeWarning() {
        postponeWarning(byMinutes: Self.snoozeMinutes)
    }

    func postponeWarning(byMinutes minutes: Int) {
        dismissWarningPanel(animated: true)
        clearWarningState()
        if enabled {
            scheduleNextBreak(inMinutes: max(1, minutes))
            ensureTicker()
        } else {
            nextBreakDate = nil
            nextBreakSeconds = nil
            stopTicker()
        }
    }

    // MARK: - Wallpaper Override

    func showWallpaperPicker() {
        if wallpaperPickerWindow == nil {
            let root = BreakWallpaperPicker(controller: self) { [weak self] in
                self?.wallpaperPickerWindow?.orderOut(nil)
            }
            let controller = NSHostingController(rootView: root)
            let window = NSWindow(contentViewController: controller)
            window.title = "Screen Break Wallpaper"
            window.styleMask = [.titled, .closable]
            window.isReleasedWhenClosed = false
            window.center()
            wallpaperPickerWindow = window
        }
        NSApp.activate()
        wallpaperPickerWindow?.makeKeyAndOrderFront(nil)
    }

    func clearWallpaperOverride() {
        try? FileManager.default.removeItem(at: Self.wallpaperURL)
        hasCustomWallpaper = false
        blurCache.removeAll()
        wallpaperRevision += 1
    }

    func storeWallpaper(_ source: CGImageSource) throws {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 3840
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
                ?? CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            throw WallpaperError.unreadable
        }

        let directory = Self.wallpaperURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        guard let destination = CGImageDestinationCreateWithURL(
            Self.wallpaperURL as CFURL,
            UTType.jpeg.identifier as CFString,
            1,
            nil
        ) else {
            throw WallpaperError.writeFailed
        }

        let properties: [CFString: Any] = [
            kCGImageDestinationLossyCompressionQuality: 0.88
        ]
        CGImageDestinationAddImage(destination, cgImage, properties as CFDictionary)
        guard CGImageDestinationFinalize(destination) else {
            throw WallpaperError.writeFailed
        }

        hasCustomWallpaper = true
        blurCache.removeAll()
        wallpaperRevision += 1
    }

    func currentPreviewImage() -> NSImage? {
        if FileManager.default.fileExists(atPath: Self.wallpaperURL.path),
           let custom = NSImage(contentsOf: Self.wallpaperURL) {
            return custom
        }
        if let screen = NSScreen.main ?? NSScreen.screens.first,
           let url = NSWorkspace.shared.desktopImageURL(for: screen),
           let image = NSImage(contentsOf: url) {
            return image
        }
        return nil
    }

    func blurredWallpaper(for screen: NSScreen) -> NSImage? {
        let sourceURL: URL?
        if FileManager.default.fileExists(atPath: Self.wallpaperURL.path) {
            sourceURL = Self.wallpaperURL
        } else {
            sourceURL = NSWorkspace.shared.desktopImageURL(for: screen)
        }

        guard let sourceURL else { return nil }
        let cacheKey = "\(sourceURL.path)#\(wallpaperRevision)#\(Int(screen.frame.width))x\(Int(screen.frame.height))"
        if let cached = blurCache[cacheKey] {
            return cached
        }

        guard let ciImage = loadCIImage(from: sourceURL) else { return nil }
        let extent = ciImage.extent
        guard !extent.isEmpty else { return nil }

        let clamped = ciImage.clampedToExtent()
        guard let blur = CIFilter(name: "CIGaussianBlur") else { return nil }
        blur.setValue(clamped, forKey: kCIInputImageKey)
        blur.setValue(38.0, forKey: kCIInputRadiusKey)

        guard let output = blur.outputImage?.cropped(to: extent),
              let cgImage = ciContext.createCGImage(output, from: extent) else {
            return nil
        }

        let result = NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
        blurCache[cacheKey] = result
        return result
    }

    // MARK: - Menus (NSMenuDelegate)

    func menu() -> NSMenu {
        let menu = NSMenu(title: "Screen Break")
        menu.delegate = self
        populateMenu(menu)
        return menu
    }

    func settingsMenu() -> NSMenu {
        let menu = NSMenu(title: "Screen break options")
        menu.delegate = self
        populateMenu(menu)
        return menu
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        populateMenu(menu)
    }

    private func populateMenu(_ menu: NSMenu) {
        menu.removeAllItems()

        let statusTitle: String
        if isBreakActive {
            statusTitle = "Break in progress"
        } else if !enabled {
            statusTitle = "Automatic reminders off"
        } else {
            let secs = nextBreakSeconds ?? (intervalMinutes * 60)
            statusTitle = "Next screen break in \(Self.formatStatusCountdown(secs))"
        }
        let statusItem = NSMenuItem(title: statusTitle, action: nil, keyEquivalent: "")
        statusItem.isEnabled = false
        menu.addItem(statusItem)

        menu.addItem(.separator())

        let autoItem = NSMenuItem(
            title: "Automatic reminders",
            action: #selector(toggleAutomaticReminders),
            keyEquivalent: ""
        )
        autoItem.target = self
        autoItem.state = enabled ? .on : .off
        menu.addItem(autoItem)

        let intervalItem = NSMenuItem(title: "Interval", action: nil, keyEquivalent: "")
        let intervalSubmenu = NSMenu(title: "Interval")
        for minutes in Self.intervalOptions {
            let item = NSMenuItem(
                title: "\(minutes) min",
                action: #selector(selectInterval(_:)),
                keyEquivalent: ""
            )
            item.target = self
            item.tag = minutes
            item.state = intervalMinutes == minutes ? .on : .off
            intervalSubmenu.addItem(item)
        }
        intervalItem.submenu = intervalSubmenu
        menu.addItem(intervalItem)

        let durationItem = NSMenuItem(title: "Duration", action: nil, keyEquivalent: "")
        let durationSubmenu = NSMenu(title: "Duration")
        for seconds in Self.durationOptions {
            let item = NSMenuItem(
                title: "\(seconds) sec",
                action: #selector(selectDuration(_:)),
                keyEquivalent: ""
            )
            item.target = self
            item.tag = seconds
            item.state = durationSeconds == seconds ? .on : .off
            durationSubmenu.addItem(item)
        }
        durationItem.submenu = durationSubmenu
        menu.addItem(durationItem)

        menu.addItem(.separator())

        let takeBreakItem = NSMenuItem(
            title: "Take a break now",
            action: #selector(takeBreakNowAction),
            keyEquivalent: ""
        )
        takeBreakItem.target = self
        takeBreakItem.isEnabled = !isBreakActive
        menu.addItem(takeBreakItem)

        menu.addItem(.separator())

        let chooseWallpaperItem = NSMenuItem(
            title: "Choose wallpaper…",
            action: #selector(chooseWallpaperAction),
            keyEquivalent: ""
        )
        chooseWallpaperItem.target = self
        menu.addItem(chooseWallpaperItem)

        let useMacOSWallpaperItem = NSMenuItem(
            title: "Use macOS wallpaper",
            action: #selector(useMacOSWallpaperAction),
            keyEquivalent: ""
        )
        useMacOSWallpaperItem.target = self
        useMacOSWallpaperItem.isEnabled = hasCustomWallpaper
        menu.addItem(useMacOSWallpaperItem)
    }

    @objc private func toggleAutomaticReminders() {
        enabled.toggle()
    }

    @objc private func selectInterval(_ sender: NSMenuItem) {
        intervalMinutes = sender.tag
    }

    @objc private func selectDuration(_ sender: NSMenuItem) {
        durationSeconds = sender.tag
    }

    @objc private func takeBreakNowAction() {
        startManualBreak()
    }

    @objc private func chooseWallpaperAction() {
        showWallpaperPicker()
    }

    @objc private func useMacOSWallpaperAction() {
        clearWallpaperOverride()
    }

    // MARK: - Sleep / Wake

    @objc private func handleScreensDidSleep() {
        if isBreakActive && !isPomodoroBreak {
            finishBreakInternal(snooze: false, animated: false, userInitiated: false)
        }
        dismissWarningPanel(animated: false)
        clearWarningState()
    }

    @objc private func handleScreensDidWake() {
        resetAfterAway()
    }

    // MARK: - Internal Scheduling & State Machine

    private func handleEnabledChanged() {
        if enabled {
            if !isBreakActive {
                scheduleNextBreak(inMinutes: intervalMinutes)
                ensureTicker()
            }
        } else {
            dismissWarningPanel(animated: true)
            clearWarningState()
            nextBreakDate = nil
            nextBreakSeconds = nil
            if !isBreakActive {
                stopTicker()
            }
        }
    }

    private func scheduleNextBreak(inMinutes minutes: Int, from now: Date = .now) {
        let seconds = max(1, minutes) * 60
        nextBreakDate = now.addingTimeInterval(TimeInterval(seconds))
        nextBreakSeconds = seconds
    }

    private func clearWarningState() {
        warningSeconds = nil
        finalSeconds = nil
        finalDeadline = nil
        isDeferring = false
    }

    private func ensureTicker() {
        guard ticker == nil else { return }
        let timer = Timer(timeInterval: 0.25, repeats: true) { [weak self] timer in
            MainActor.assumeIsolated {
                guard let self else {
                    timer.invalidate()
                    return
                }
                self.tick()
            }
        }
        ticker = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func stopTicker() {
        ticker?.invalidate()
        ticker = nil
    }

    private func tick(now: Date = .now) {
        if isBreakActive {
            if isPomodoroBreak {
                if let timer = activePomodoroTimer {
                    if timer.phase != .rest || timer.seconds <= 0 {
                        finishBreakInternal(snooze: false, animated: true, userInitiated: false)
                    } else if remaining != timer.seconds {
                        remaining = timer.seconds
                    }
                } else {
                    finishBreakInternal(snooze: false, animated: true, userInitiated: false)
                }
            } else if let breakDeadline {
                let left = max(0, Int(ceil(breakDeadline.timeIntervalSince(now))))
                if remaining != left {
                    remaining = left
                }
                if left == 0 {
                    playWoop()
                    NSHapticFeedbackManager.defaultPerformer.perform(.levelChange, performanceTime: .now)
                    finishBreakInternal(snooze: false, animated: true, userInitiated: false)
                }
            }
            return
        }

        guard enabled else { return }

        if let finalDeadline {
            if shouldDefer() {
                self.finalDeadline = nil
                finalSeconds = nil
                isDeferring = true
                return
            }
            let left = max(0, Int(ceil(finalDeadline.timeIntervalSince(now))))
            if finalSeconds != left {
                finalSeconds = left
            }
            if warningSeconds != left {
                warningSeconds = left
            }
            nextBreakSeconds = left
            if left == 0 {
                dismissWarningPanel(animated: false)
                clearWarningState()
                beginBreak(duration: durationSeconds, pomodoroTimer: nil)
            }
            return
        }

        if isDeferring {
            if !shouldDefer() {
                isDeferring = false
                finalDeadline = now.addingTimeInterval(TimeInterval(Self.finalCountdownSeconds))
                finalSeconds = Self.finalCountdownSeconds
                warningSeconds = Self.finalCountdownSeconds
                nextBreakSeconds = Self.finalCountdownSeconds
            }
            return
        }

        guard let nextBreakDate else { return }
        let left = max(0, Int(ceil(nextBreakDate.timeIntervalSince(now))))
        if nextBreakSeconds != left {
            nextBreakSeconds = left
        }

        let lead = min(Self.warningLeadSeconds, max(Self.finalCountdownSeconds, intervalMinutes * 60))
        if left <= lead {
            presentWarningPanelIfNeeded()
            if left == 0 {
                if shouldDefer() {
                    isDeferring = true
                    warningSeconds = 0
                    finalSeconds = nil
                } else {
                    dismissWarningPanel(animated: false)
                    clearWarningState()
                    beginBreak(duration: durationSeconds, pomodoroTimer: nil)
                }
            } else if left <= Self.finalCountdownSeconds && !shouldDefer() {
                warningSeconds = left
                finalSeconds = left
            } else {
                warningSeconds = left
                finalSeconds = nil
            }
        }
    }

    private func beginBreak(duration: Int, pomodoroTimer: SessionTimer?) {
        let total = max(1, duration)
        isPomodoroBreak = pomodoroTimer != nil
        activePomodoroTimer = pomodoroTimer
        breakTotalSeconds = total
        remaining = total
        isBreakActive = true
        nextBreakDate = nil
        nextBreakSeconds = nil

        if let pomodoroTimer {
            breakDeadline = nil
            bindPomodoroTimer(pomodoroTimer)
        } else {
            breakDeadline = Date.now.addingTimeInterval(TimeInterval(total))
        }

        playWoop()
        NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
        rebuildBreakPanels(animated: true)
        ensureTicker()
    }

    private func finishBreakInternal(snooze: Bool, animated: Bool, userInitiated: Bool) {
        guard isBreakActive else { return }

        let pomodoroTimer = activePomodoroTimer
        let wasPomodoro = isPomodoroBreak
        clearPomodoroBinding()

        breakDeadline = nil
        isBreakActive = false
        isPomodoroBreak = false

        closeBreakPanels(animated: animated)

        if wasPomodoro, userInitiated, let pomodoroTimer, pomodoroTimer.phase == .rest {
            pomodoroTimer.skipRest()
        }

        if enabled {
            scheduleNextBreak(inMinutes: snooze ? Self.snoozeMinutes : intervalMinutes)
            ensureTicker()
        } else {
            nextBreakDate = nil
            nextBreakSeconds = nil
            stopTicker()
        }
    }

    private func bindPomodoroTimer(_ timer: SessionTimer) {
        clearPomodoroBinding()
        activePomodoroTimer = timer

        timer.$seconds
            .receive(on: RunLoop.main)
            .sink { [weak self] secs in
                guard let self, self.isBreakActive, self.isPomodoroBreak else { return }
                if self.remaining != secs {
                    self.remaining = secs
                }
                if secs <= 0 {
                    self.finishBreakInternal(snooze: false, animated: true, userInitiated: false)
                }
            }
            .store(in: &pomodoroCancellables)

        timer.$phase
            .receive(on: RunLoop.main)
            .sink { [weak self] phase in
                guard let self, self.isBreakActive, self.isPomodoroBreak else { return }
                if phase != .rest {
                    self.finishBreakInternal(snooze: false, animated: true, userInitiated: false)
                }
            }
            .store(in: &pomodoroCancellables)
    }

    private func clearPomodoroBinding() {
        pomodoroCancellables.removeAll()
        activePomodoroTimer = nil
    }

    private func playWoop() {
        woop?.stop()
        woop?.play()
    }

    // MARK: - Warning Panel Management

    private func warningPanelFrame() -> NSRect? {
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) }
            ?? NSScreen.main
            ?? NSScreen.screens.first
        guard let screen else { return nil }
        let visible = screen.visibleFrame
        let width: CGFloat = 340
        let height: CGFloat = 120
        let margin: CGFloat = 22
        return NSRect(
            x: visible.maxX - width - margin,
            y: visible.minY + margin,
            width: width,
            height: height
        )
    }

    private func presentWarningPanelIfNeeded() {
        if let warningPanel, warningPanel.isVisible {
            return
        }
        guard let frame = warningPanelFrame() else { return }

        let panel = DesktopPanel(
            contentRect: frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.title = "Dayboard Break Reminder"
        panel.level = .floating
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.becomesKeyOnlyIfNeeded = true
        panel.appearance = NSAppearance(named: .darkAqua)
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        panel.onCancel = { [weak self] in self?.skipWarning() }

        let hosting = NSHostingView(rootView: ScreenBreakWarning(controller: self))
        hosting.frame = NSRect(origin: .zero, size: frame.size)
        panel.contentView = hosting

        warningPanel = panel
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if reduceMotion {
            panel.setFrame(frame, display: true)
            panel.alphaValue = 1
            panel.orderFrontRegardless()
        } else {
            panel.alphaValue = 0
            panel.setFrameOrigin(NSPoint(x: frame.minX, y: frame.minY - 10))
            panel.orderFrontRegardless()
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.28
                context.timingFunction = CAMediaTimingFunction(name: .easeOut)
                panel.animator().setFrame(frame, display: true)
                panel.animator().alphaValue = 1
            }
        }
    }

    private func dismissWarningPanel(animated: Bool) {
        guard let panel = warningPanel else { return }
        warningPanel = nil
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if animated && !reduceMotion {
            NSAnimationContext.runAnimationGroup({ context in
                context.duration = 0.2
                context.timingFunction = CAMediaTimingFunction(name: .easeIn)
                panel.animator().alphaValue = 0
            }, completionHandler: {
                MainActor.assumeIsolated {
                    panel.orderOut(nil)
                }
            })
        } else {
            panel.orderOut(nil)
        }
    }

    // MARK: - Full-Screen Break Panels

    private func rebuildBreakPanels(animated: Bool) {
        for panel in breakPanels {
            panel.orderOut(nil)
        }
        breakPanels.removeAll()

        let windowTitle = isPomodoroBreak ? "Dayboard Pomodoro Break" : "Dayboard Screen Break"
        let breakLabel = isPomodoroBreak ? "Pomodoro break" : "Screen break"
        let canSnooze = enabled && !isPomodoroBreak
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion

        for screen in NSScreen.screens {
            let panel = ScreenBreakPanel(
                contentRect: screen.frame,
                styleMask: [.borderless, .nonactivatingPanel],
                backing: .buffered,
                defer: false
            )
            panel.title = windowTitle
            panel.level = .screenSaver
            panel.appearance = NSAppearance(named: .darkAqua)
            panel.isOpaque = false
            panel.backgroundColor = .clear
            panel.hasShadow = false
            panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
            panel.hidesOnDeactivate = false
            panel.isReleasedWhenClosed = false
            panel.onCancel = { [weak self] in
                self?.finishBreak(snooze: false, animated: true)
            }

            let effectView = NSVisualEffectView(frame: NSRect(origin: .zero, size: screen.frame.size))
            effectView.blendingMode = .behindWindow
            effectView.material = .fullScreenUI
            effectView.state = .active

            let wallpaper = blurredWallpaper(for: screen)
            let view = ScreenBreakView(
                controller: self,
                title: breakLabel,
                canSnooze: canSnooze,
                wallpaper: wallpaper
            )
            let hosting = NSHostingView(rootView: view)
            hosting.frame = effectView.bounds
            hosting.autoresizingMask = [.width, .height]
            effectView.addSubview(hosting)

            panel.contentView = effectView
            panel.setFrame(screen.frame, display: true)
            panel.alphaValue = (animated && !reduceMotion) ? 0 : 1
            panel.orderFrontRegardless()

            breakPanels.append(panel)
        }

        let mouse = NSEvent.mouseLocation
        let keyPanel = breakPanels.first { NSMouseInRect(mouse, $0.frame, false) } ?? breakPanels.first
        keyPanel?.makeKey()

        if animated && !reduceMotion {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.45
                context.timingFunction = CAMediaTimingFunction(name: .easeOut)
                for panel in breakPanels {
                    panel.animator().alphaValue = 1
                }
            }
        }
    }

    private func closeBreakPanels(animated: Bool) {
        let panels = breakPanels
        breakPanels.removeAll()
        guard !panels.isEmpty else { return }

        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if animated && !reduceMotion {
            NSAnimationContext.runAnimationGroup({ context in
                context.duration = 0.32
                context.timingFunction = CAMediaTimingFunction(name: .easeIn)
                for panel in panels {
                    panel.animator().alphaValue = 0
                }
            }, completionHandler: {
                MainActor.assumeIsolated {
                    for panel in panels {
                        panel.orderOut(nil)
                    }
                }
            })
        } else {
            for panel in panels {
                panel.orderOut(nil)
            }
        }
    }

    // MARK: - Helpers

    private func loadCIImage(from url: URL) -> CIImage? {
        if let direct = CIImage(contentsOf: url) {
            return direct
        }
        if let nsImage = NSImage(contentsOf: url),
           let tiff = nsImage.tiffRepresentation,
           let ci = CIImage(data: tiff) {
            return ci
        }
        return nil
    }

    static func formatStatusCountdown(_ seconds: Int) -> String {
        let clamped = max(0, seconds)
        if clamped < 60 {
            return "\(clamped) sec"
        }
        let minutes = Int(ceil(Double(clamped) / 60.0))
        return "\(minutes) min"
    }

    static func formatIndicatorCountdown(_ seconds: Int) -> String {
        let clamped = max(0, seconds)
        let minutes = clamped / 60
        let secs = clamped % 60
        return String(format: "%d:%02d", minutes, secs)
    }

    enum WallpaperError: Error {
        case unreadable
        case writeFailed
    }
}

// MARK: - Full-Screen Break Panel

private final class ScreenBreakPanel: NSPanel {
    var onCancel: (() -> Void)?

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func cancelOperation(_ sender: Any?) {
        if let onCancel {
            onCancel()
        } else {
            super.cancelOperation(sender)
        }
    }
}

// MARK: - Pre-Break Warning Popup

private struct ReminderSurface<S: InsettableShape>: ViewModifier {
    let shape: S

    func body(content: Content) -> some View {
        content
            .background(Color.black.opacity(0.84), in: shape)
            .overlay {
                shape
                    .strokeBorder(Color.white.opacity(0.10), lineWidth: 1)
                    .allowsHitTesting(false)
            }
    }
}

private struct ReminderButtonStyle: ViewModifier {
    func body(content: Content) -> some View {
        content
            .buttonStyle(.bordered)
            .tint(.white)
    }
}

private struct ScreenBreakWarning: View {
    @ObservedObject var controller: ScreenBreakController
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var timeLabel: String {
        if controller.isDeferring {
            return "…"
        }
        let secs = max(0, controller.finalSeconds ?? controller.warningSeconds ?? 0)
        if secs >= 60 {
            return String(format: "%d:%02d", secs / 60, secs % 60)
        }
        return "\(secs)s"
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 20, style: .continuous)
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .center, spacing: 12) {
                Image(systemName: "leaf")
                    .font(.system(size: 16, weight: .medium))
                    .foregroundStyle(Color(red: 0.72, green: 0.83, blue: 0.74))
                    .frame(width: 38, height: 38)
                    .background(Color.white.opacity(0.09), in: Circle())
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 2) {
                    Text(controller.finalSeconds != nil ? "Starting screen break" : "Screen break soon")
                        .font(.system(size: 13, weight: .semibold))
                    Text(controller.isDeferring ? "Waiting for a pause" : "Look away when you’re ready.")
                        .font(.system(size: 11))
                        .foregroundStyle(Color.white.opacity(0.73))
                }

                Spacer()

                Text(timeLabel)
                    .font(.system(size: 17, weight: .medium))
                    .monospacedDigit()
                    .contentTransition(.numericText(countsDown: true))
                    .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: timeLabel)
            }

            HStack(spacing: 6) {
                Button("Start now") {
                    controller.startManualBreak()
                }

                Spacer()

                ForEach([1, 5, 15], id: \.self) { minutes in
                    Button("+\(minutes) min") {
                        controller.postponeWarning(byMinutes: minutes)
                    }
                    .accessibilityLabel("Postpone by \(minutes) minutes")
                }
            }
            .font(.system(size: 11, weight: .medium))
            .modifier(ReminderButtonStyle())
            .controlSize(.small)
        }
        .padding(14)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .foregroundStyle(Color.white)
        .modifier(ReminderSurface(shape: shape))
        .preferredColorScheme(.dark)
    }
}

// MARK: - Full-Screen Break View

private struct ScreenBreakView: View {
    @ObservedObject var controller: ScreenBreakController
    let title: String
    let canSnooze: Bool
    let wallpaper: NSImage?

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private var appeared = SwiftUI.State<Bool>(wrappedValue: false)

    private let accent = Color(red: 0.70, green: 0.80, blue: 0.72)
    private let textPrimary = Color(red: 0.95, green: 0.92, blue: 0.90)
    private let textSecondary = Color(red: 0.77, green: 0.74, blue: 0.73)

    private var formattedTime: String {
        let clamped = max(0, controller.remaining)
        return String(format: "%02d:%02d", clamped / 60, clamped % 60)
    }

    var body: some View {
        let isShown = appeared.wrappedValue || reduceMotion
        VStack(alignment: .leading) {
            Label(title, systemImage: "leaf")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(textSecondary)

            Spacer()

            VStack(spacing: 28) {
                VStack(spacing: 8) {
                    Text("Rest your eyes")
                        .font(.system(size: 32, weight: .medium))
                        .foregroundStyle(textPrimary)
                        .accessibilityAddTraits(.isHeader)

                    Text("Look at something in the distance.")
                        .font(.system(size: 15))
                        .foregroundStyle(textSecondary)
                }
                .opacity(isShown ? 1 : 0)
                .offset(y: isShown ? 0 : 8)
                .animation(reduceMotion ? nil : .easeOut(duration: 0.35).delay(0.23), value: appeared.wrappedValue)

                ZStack {
                    Circle()
                        .strokeBorder(Color.white.opacity(0.16), lineWidth: 1)

                    Circle()
                        .trim(from: 0, to: controller.breakProgress)
                        .stroke(accent, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                        .rotationEffect(.degrees(-90))

                    Text(formattedTime)
                        .font(.system(size: 30, weight: .regular))
                        .monospacedDigit()
                        .foregroundStyle(textPrimary)
                        .contentTransition(.numericText(countsDown: true))
                        .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: controller.remaining)
                        .accessibilityLabel("\(controller.remaining) seconds remaining")
                }
                .frame(width: 122, height: 122)
                .opacity(isShown ? 1 : 0)
                .animation(reduceMotion ? nil : .easeOut(duration: 0.31).delay(0.435), value: appeared.wrappedValue)
            }
            .frame(maxWidth: .infinity)

            Spacer()

            HStack(spacing: 10) {
                Spacer()

                if canSnooze {
                    Button("Snooze 5 min") {
                        controller.finishBreak(snooze: true, animated: true)
                    }
                }

                Button("Skip break") {
                    controller.finishBreak(snooze: false, animated: true)
                }
                .keyboardShortcut(.cancelAction)
            }
            .font(.system(size: 13, weight: .medium))
            .controlSize(.large)
            .buttonStyle(.bordered)
            .tint(accent)
            .opacity(isShown ? 1 : 0)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.25).delay(0.56), value: appeared.wrappedValue)
        }
        .padding(40)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .preferredColorScheme(.dark)
        .background {
            ZStack {
                GeometryReader { proxy in
                    if let wallpaper {
                        Image(nsImage: wallpaper)
                            .resizable()
                            .aspectRatio(contentMode: .fill)
                            .frame(width: proxy.size.width, height: proxy.size.height)
                            .clipped()
                    }
                }

                Color.black.opacity(wallpaper != nil ? 0.48 : 0.25)

                RadialGradient(
                    colors: [Color.black.opacity(0.36), .clear],
                    center: .center,
                    startRadius: 65,
                    endRadius: 420
                )
            }
            .ignoresSafeArea()
        }
        .onAppear {
            appeared.wrappedValue = true
        }
    }
}

// MARK: - Wallpaper Picker Window

struct BreakWallpaperPicker: View {
    @ObservedObject var controller: ScreenBreakController
    let close: () -> Void

    private var selectedPhoto = SwiftUI.State<PhotosPickerItem?>(wrappedValue: nil)
    private var errorMessage = SwiftUI.State<String?>(wrappedValue: nil)

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Use the same photo you chose for your desktop.")

            HStack(spacing: 10) {
                PhotosPicker("Choose from Photos", selection: selectedPhoto.projectedValue, matching: .images)
                Button("Choose image file…") {
                    chooseFile()
                }
            }

            if let message = errorMessage.wrappedValue {
                Text(message)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(20)
        .frame(width: 360)
        .onChange(of: selectedPhoto.wrappedValue) { _, item in
            guard let item else { return }
            Task { @MainActor in
                await importPhotoItem(item)
            }
        }
    }

    private func chooseFile() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        panel.canChooseDirectories = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else {
            errorMessage.wrappedValue = "Couldn’t open this file. Try another image."
            return
        }
        do {
            try controller.storeWallpaper(source)
            errorMessage.wrappedValue = nil
            close()
        } catch {
            errorMessage.wrappedValue = "Couldn’t open this file. Try another image."
        }
    }

    private func importPhotoItem(_ item: PhotosPickerItem) async {
        defer { selectedPhoto.wrappedValue = nil }
        do {
            guard let data = try await item.loadTransferable(type: Data.self),
                  let source = CGImageSourceCreateWithData(data as CFData, nil) else {
                errorMessage.wrappedValue = "Couldn’t open this photo. Try another image."
                return
            }
            try controller.storeWallpaper(source)
            errorMessage.wrappedValue = nil
            close()
        } catch {
            errorMessage.wrappedValue = "Couldn’t open this photo. Try another image."
        }
    }
}

// MARK: - Footer Countdown Indicator

struct ScreenBreakIndicator: View {
    @ObservedObject var controller: ScreenBreakController
    private var anchorView = SwiftUI.State<NSView?>(wrappedValue: nil)

    private var labelText: String? {
        if controller.isBreakActive {
            return ScreenBreakController.formatIndicatorCountdown(controller.remaining)
        }
        guard controller.enabled, let seconds = controller.nextBreakSeconds else {
            return nil
        }
        return ScreenBreakController.formatIndicatorCountdown(seconds)
    }

    private var accessibilityCountdown: String {
        let seconds = controller.isBreakActive ? controller.remaining : (controller.nextBreakSeconds ?? 0)
        let clamped = max(0, seconds)
        return "\(clamped / 60) minutes, \(clamped % 60) seconds"
    }

    var body: some View {
        Button {
            popUpMenu()
        } label: {
            if let labelText {
                Label(labelText, systemImage: "eye")
                    .monospacedDigit()
                    .fixedSize()
            } else {
                Image(systemName: "eye.slash")
            }
        }
        .buttonStyle(.plain)
        .background(MenuAnchorBridge(anchor: anchorView.projectedValue))
        .help("Time until the next screen break")
        .accessibilityLabel("Next screen break")
        .accessibilityValue(labelText != nil ? accessibilityCountdown : "Off")
    }

    private func popUpMenu() {
        let menu = controller.menu()
        if let view = anchorView.wrappedValue {
            let point = NSPoint(x: 0, y: view.bounds.height + 4)
            menu.popUp(positioning: nil, at: point, in: view)
        } else {
            menu.popUp(positioning: nil, at: NSEvent.mouseLocation, in: nil)
        }
    }
}

private struct MenuAnchorBridge: NSViewRepresentable {
    @Binding var anchor: NSView?

    func makeNSView(context: Context) -> NSView {
        let view = NSView(frame: .zero)
        DispatchQueue.main.async {
            anchor = view
        }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        if anchor !== nsView {
            DispatchQueue.main.async {
                anchor = nsView
            }
        }
    }
}
