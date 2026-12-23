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
        dismissWarningPanel(animated: true)
        clearWarningState()
        if enabled {
            scheduleNextBreak(inMinutes: Self.snoozeMinutes)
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
        guard let screen = NSScreen.main ?? NSScreen.screens.first else { return nil }
        let visible = screen.visibleFrame
        let width: CGFloat = 332
        let height: CGFloat = 136
        let margin: CGFloat = 20
        return NSRect(
            x: visible.maxX - width - margin,
            y: visible.maxY - height - margin,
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
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        panel.hidesOnDeactivate = false
        panel.isMovable = true
        panel.onCancel = { [weak self] in self?.skipWarning() }

        let hosting = NSHostingView(rootView: ScreenBreakWarning(controller: self))
        hosting.frame = NSRect(origin: .zero, size: frame.size)

        if #available(macOS 26, *) {
            let glass = NSGlassEffectView(frame: hosting.frame)
            glass.cornerRadius = 28
            glass.style = .regular
            glass.appearance = NSAppearance(named: .aqua)
            glass.tintColor = NSColor(white: 1.0, alpha: 0.22)
            hosting.autoresizingMask = [.width, .height]
            glass.contentView = hosting
            panel.contentView = glass
        } else {
            panel.contentView = hosting
        }

        warningPanel = panel
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if reduceMotion {
            panel.setFrame(frame, display: true)
            panel.alphaValue = 1
            panel.orderFrontRegardless()
        } else {
            panel.setFrame(frame.offsetBy(dx: 0, dy: 12), display: true)
            panel.alphaValue = 0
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

        let title = isPomodoroBreak ? "Dayboard Pomodoro Break" : "Dayboard Screen Break"
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion

        for screen in NSScreen.screens {
            let panel = ScreenBreakPanel(
                contentRect: screen.frame,
                styleMask: [.borderless, .nonactivatingPanel],
                backing: .buffered,
                defer: false
            )
            panel.title = title
            panel.isOpaque = false
            panel.backgroundColor = .clear
            panel.hasShadow = false
            panel.level = .screenSaver
            panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
            panel.hidesOnDeactivate = false
            panel.onCancel = { [weak self] in
                self?.finishBreak(snooze: false, animated: true)
            }

            let wallpaper = blurredWallpaper(for: screen)
            let view = ScreenBreakView(controller: self, wallpaper: wallpaper)
            panel.contentView = NSHostingView(rootView: view)
            panel.setFrame(screen.frame, display: true)

            if animated && !reduceMotion {
                panel.alphaValue = 0
                panel.orderFrontRegardless()
                NSAnimationContext.runAnimationGroup { context in
                    context.duration = 0.45
                    context.timingFunction = CAMediaTimingFunction(name: .easeOut)
                    panel.animator().alphaValue = 1
                }
            } else {
                panel.alphaValue = 1
                panel.orderFrontRegardless()
            }

            breakPanels.append(panel)
        }

        breakPanels.first?.makeKey()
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
        return String(format: "%02d:%02d", minutes, secs)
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

private struct ScreenBreakWarning: View {
    @ObservedObject var controller: ScreenBreakController
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var headline: String {
        if controller.isDeferring {
            return "Waiting for a pause"
        }
        if controller.finalSeconds != nil {
            return "Starting screen break"
        }
        return "Screen break soon"
    }

    private var badgeText: String {
        if controller.isDeferring {
            return "Paused"
        }
        let secs = controller.finalSeconds ?? controller.warningSeconds ?? 0
        return "\(secs)s"
    }

    var body: some View {
        if #available(macOS 26, *) {
            content
        } else {
            content
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 28, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 28, style: .continuous)
                        .strokeBorder(.black.opacity(0.08), lineWidth: 1)
                        .allowsHitTesting(false)
                }
        }
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .center, spacing: 10) {
                Image(systemName: "eye")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.primary)
                    .frame(width: 28, height: 28)

                VStack(alignment: .leading, spacing: 2) {
                    Text(headline)
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Text("Look away when you’re ready.")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                Spacer(minLength: 4)

                countdownBadge
            }

            actionButtons
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 16)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .environment(\.colorScheme, .light)
    }

    @ViewBuilder
    private var countdownBadge: some View {
        let label = Text(badgeText)
            .font(.system(size: 11.5, weight: .semibold, design: .rounded))
            .monospacedDigit()
            .contentTransition(.numericText(countsDown: true))
            .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: badgeText)
            .foregroundStyle(.primary)
            .padding(.horizontal, 9)
            .padding(.vertical, 4)

        if #available(macOS 26, *) {
            label
                .glassEffect(.regular, in: Capsule())
        } else {
            label
                .background(.black.opacity(0.07), in: Capsule())
        }
    }

    @ViewBuilder
    private var actionButtons: some View {
        if #available(macOS 26, *) {
            GlassEffectContainer(spacing: 8) {
                HStack(spacing: 8) {
                    Button("Start Now") {
                        controller.startManualBreak()
                    }
                    .buttonStyle(.glassProminent)
                    .controlSize(.regular)

                    Button("Snooze 5m") {
                        controller.snoozeWarning()
                    }
                    .buttonStyle(.glass)
                    .controlSize(.regular)

                    Button("Skip") {
                        controller.skipWarning()
                    }
                    .buttonStyle(.glass)
                    .controlSize(.regular)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        } else {
            HStack(spacing: 8) {
                Button("Start Now") {
                    controller.startManualBreak()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.regular)

                Button("Snooze 5m") {
                    controller.snoozeWarning()
                }
                .buttonStyle(.bordered)
                .controlSize(.regular)

                Button("Skip") {
                    controller.skipWarning()
                }
                .buttonStyle(.bordered)
                .controlSize(.regular)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

// MARK: - Full-Screen Break View

private struct ScreenBreakView: View {
    @ObservedObject var controller: ScreenBreakController
    let wallpaper: NSImage?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private let accent = Color(red: 0.62, green: 0.86, blue: 0.80)
    private let ringDiameter: CGFloat = 172

    private var formattedPrimaryTime: String {
        if controller.remaining >= 60 {
            let mins = controller.remaining / 60
            let secs = controller.remaining % 60
            return String(format: "%d:%02d", mins, secs)
        }
        return "\(controller.remaining)s"
    }

    var body: some View {
        ZStack {
            backgroundLayer
            hudCard
                .padding(32)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .ignoresSafeArea()
        .environment(\.colorScheme, .dark)
    }

    @ViewBuilder
    private var backgroundLayer: some View {
        ZStack {
            if let wallpaper {
                Image(nsImage: wallpaper)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .clipped()
            } else {
                LinearGradient(
                    colors: [
                        Color(red: 0.08, green: 0.11, blue: 0.16),
                        Color(red: 0.05, green: 0.07, blue: 0.11)
                    ],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
            }

            Color.black.opacity(0.32)
        }
    }

    @ViewBuilder
    private var hudCard: some View {
        if #available(macOS 26, *) {
            GlassEffectContainer(spacing: 16) {
                cardContent
                    .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 32, style: .continuous))
            }
        } else {
            cardContent
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 32, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 32, style: .continuous)
                        .strokeBorder(.white.opacity(0.18), lineWidth: 1)
                        .allowsHitTesting(false)
                }
        }
    }

    private var cardContent: some View {
        VStack(spacing: 22) {
            Label(
                controller.isPomodoroBreak ? "Pomodoro Break" : "Screen Break",
                systemImage: controller.isPomodoroBreak ? "cup.and.saucer" : "eye"
            )
            .font(.system(size: 12, weight: .semibold, design: .monospaced))
            .tracking(1.2)
            .textCase(.uppercase)
            .foregroundStyle(.white.opacity(0.78))

            progressRing

            VStack(spacing: 6) {
                Text("Look at something in the distance.")
                    .font(.system(size: 22, weight: .medium, design: .rounded))
                    .foregroundStyle(.white)
                    .multilineTextAlignment(.center)

                Text("\(controller.remaining) seconds remaining")
                    .font(.system(size: 14, weight: .regular))
                    .monospacedDigit()
                    .foregroundStyle(.white.opacity(0.76))
                    .contentTransition(.numericText(countsDown: true))
                    .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: controller.remaining)
            }

            controlsRow
        }
        .padding(.horizontal, 40)
        .padding(.vertical, 34)
        .frame(minWidth: 380, maxWidth: 440)
    }

    private var progressRing: some View {
        ZStack {
            Circle()
                .stroke(.white.opacity(0.16), lineWidth: 6)

            Circle()
                .trim(from: 0, to: controller.breakProgress)
                .stroke(accent, style: StrokeStyle(lineWidth: 6, lineCap: .round))
                .rotationEffect(.degrees(-90))
                .animation(reduceMotion ? nil : .easeOut(duration: 0.35), value: controller.breakProgress)

            Text(formattedPrimaryTime)
                .font(.system(size: 44, weight: .light, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(.white)
                .contentTransition(.numericText(countsDown: true))
                .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: formattedPrimaryTime)
        }
        .frame(width: ringDiameter, height: ringDiameter)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Break countdown")
        .accessibilityValue("\(controller.remaining) seconds remaining")
    }

    @ViewBuilder
    private var controlsRow: some View {
        if #available(macOS 26, *) {
            GlassEffectContainer(spacing: 10) {
                HStack(spacing: 10) {
                    if !controller.isPomodoroBreak {
                        Button("Snooze 5m") {
                            controller.finishBreak(snooze: true, animated: true)
                        }
                        .buttonStyle(.glass)
                        .controlSize(.large)
                    }

                    Button("Skip") {
                        controller.finishBreak(snooze: false, animated: true)
                    }
                    .buttonStyle(.glass)
                    .controlSize(.large)

                    Button("End Break") {
                        controller.finishBreak(snooze: false, animated: true)
                    }
                    .buttonStyle(.glassProminent)
                    .controlSize(.large)
                    .tint(accent)
                }
            }
        } else {
            HStack(spacing: 10) {
                if !controller.isPomodoroBreak {
                    Button("Snooze 5m") {
                        controller.finishBreak(snooze: true, animated: true)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.large)
                }

                Button("Skip") {
                    controller.finishBreak(snooze: false, animated: true)
                }
                .buttonStyle(.bordered)
                .controlSize(.large)

                Button("End Break") {
                    controller.finishBreak(snooze: false, animated: true)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .tint(accent)
            }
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
        VStack(alignment: .leading, spacing: 16) {
            previewArea

            VStack(alignment: .leading, spacing: 4) {
                Text("Screen Break Wallpaper")
                    .font(.headline)
                Text("Use the same photo you chose for your desktop.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }

            if let message = errorMessage.wrappedValue {
                Text(message)
                    .font(.callout)
                    .foregroundStyle(.red)
            }

            pickerButtons
        }
        .padding(22)
        .frame(width: 380)
        .onChange(of: selectedPhoto.wrappedValue) { _, item in
            guard let item else { return }
            Task { @MainActor in
                await importPhotoItem(item)
            }
        }
    }

    private var previewArea: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(.quaternary)

            if let image = controller.currentPreviewImage() {
                Image(nsImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    .frame(height: 170)
                    .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
            } else {
                VStack(spacing: 8) {
                    Image(systemName: "photo")
                        .font(.system(size: 28))
                        .foregroundStyle(.secondary)
                    Text("macOS Wallpaper")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .frame(height: 170)
        .id(controller.wallpaperRevision)
        .overlay {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(.primary.opacity(0.1), lineWidth: 1)
                .allowsHitTesting(false)
        }
    }

    @ViewBuilder
    private var pickerButtons: some View {
        if #available(macOS 26, *) {
            GlassEffectContainer(spacing: 8) {
                VStack(spacing: 8) {
                    PhotosPicker(selection: selectedPhoto.projectedValue, matching: .images) {
                        Label("Choose from Photos", systemImage: "photo.on.rectangle")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.glassProminent)
                    .controlSize(.large)

                    HStack(spacing: 8) {
                        Button {
                            chooseImageFile()
                        } label: {
                            Label("Choose image file…", systemImage: "folder")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.glass)
                        .controlSize(.regular)

                        Button("Use macOS wallpaper") {
                            errorMessage.wrappedValue = nil
                            controller.clearWallpaperOverride()
                        }
                        .buttonStyle(.glass)
                        .controlSize(.regular)
                        .disabled(!controller.hasCustomWallpaper)
                    }
                }
            }
        } else {
            VStack(spacing: 8) {
                PhotosPicker(selection: selectedPhoto.projectedValue, matching: .images) {
                    Label("Choose from Photos", systemImage: "photo.on.rectangle")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)

                HStack(spacing: 8) {
                    Button {
                        chooseImageFile()
                    } label: {
                        Label("Choose image file…", systemImage: "folder")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.regular)

                    Button("Use macOS wallpaper") {
                        errorMessage.wrappedValue = nil
                        controller.clearWallpaperOverride()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.regular)
                    .disabled(!controller.hasCustomWallpaper)
                }
            }
        }
    }

    private func chooseImageFile() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.prompt = "Choose"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else {
            errorMessage.wrappedValue = "Couldn’t open this file. Try another image."
            return
        }
        do {
            try controller.storeWallpaper(source)
            errorMessage.wrappedValue = nil
        } catch {
            errorMessage.wrappedValue = "Couldn’t open this file. Try another image."
        }
    }

    private func importPhotoItem(_ item: PhotosPickerItem) async {
        do {
            guard let data = try await item.loadTransferable(type: Data.self),
                  let source = CGImageSourceCreateWithData(data as CFData, nil) else {
                errorMessage.wrappedValue = "Couldn’t open this photo. Try another image."
                return
            }
            try controller.storeWallpaper(source)
            errorMessage.wrappedValue = nil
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
            return "\(controller.remaining)s"
        }
        guard controller.enabled, let seconds = controller.nextBreakSeconds else {
            return nil
        }
        return ScreenBreakController.formatIndicatorCountdown(seconds)
    }

    private var symbolName: String {
        controller.enabled || controller.isBreakActive ? "eye" : "eye.slash"
    }

    var body: some View {
        Button {
            popUpMenu()
        } label: {
            if let labelText {
                Label(labelText, systemImage: symbolName)
                    .monospacedDigit()
            } else {
                Image(systemName: symbolName)
            }
        }
        .buttonStyle(.plain)
        .background(MenuAnchorBridge(anchor: anchorView.projectedValue))
        .accessibilityLabel("Next screen break")
        .accessibilityValue(labelText ?? "Off")
        .help("Time until the next screen break")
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
