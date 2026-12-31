import AppKit
import Sparkle
import SwiftUI

@main
enum UsageNotchApp {
    @MainActor
    static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }
}

@MainActor
private final class AppDelegate: NSObject, NSApplicationDelegate {
    private let store = UsageStore()
    private var notch: NotchPanel?
    private var refreshTimer: Timer?
    private var menuBarTimer: Timer?
    private var statusObservation = MenuObservation()
    private var appObservation = MenuObservation()

    func applicationDidFinishLaunching(_ notification: Notification) {
        notch = NotchPanel(store: store)
        notch?.installMainMenu()
        notch?.displayChanged()
        notch?.playFirstLaunchMark()
        refresh()

        NotificationCenter.default.addObserver(
            self, selector: #selector(screenChanged), name: NSApplication.didChangeScreenParametersNotification, object: nil
        )
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(wokeUp), name: NSWorkspace.didWakeNotification, object: nil
        )
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(menuBarChanged), name: NSWorkspace.didActivateApplicationNotification, object: nil
        )
        let timer = Timer(timeInterval: 60, target: self, selector: #selector(refresh), userInfo: nil, repeats: true)
        timer.tolerance = 2
        RunLoop.main.add(timer, forMode: .common)
        refreshTimer = timer
        // Status items can appear or move without a screen change (e.g. screen sharing).
        let menuBarTimer = Timer(timeInterval: 2, target: self, selector: #selector(menuBarChanged), userInfo: nil, repeats: true)
        menuBarTimer.tolerance = 0.3
        RunLoop.main.add(menuBarTimer, forMode: .common)
        self.menuBarTimer = menuBarTimer
        observeMenus()
        notch?.startUpdates()
    }

    func applicationWillTerminate(_ notification: Notification) {
        statusObservation.stop()
        appObservation.stop()
        refreshTimer?.invalidate()
        menuBarTimer?.invalidate()
        store.stopWatching()
        notch?.stopMonitoringMouse()
        CLIConnection.stopAll()
    }

    @objc private func menuBarChanged() {
        observeMenus()
        notch?.refreshMenuBar()
    }

    private func observeMenus() {
        guard #available(macOS 27, *) else { return }
        let trusted = AXIsProcessTrusted()
        statusObservation.watch(trusted ? MenuBarSpace.statusAgent : nil, events: [kAXMovedNotification])
        let owner = trusted && MenuBarSpace.showsMenusOnHover ? NSWorkspace.shared.menuBarOwningApplication : nil
        appObservation.watch(owner?.processIdentifier, events: [kAXMenuOpenedNotification, kAXMenuClosedNotification])
    }

    private struct MenuObservation {
        private var current: (pid: pid_t, observer: AXObserver)?

        mutating func watch(_ pid: pid_t?, events: [String]) {
            guard current?.pid != pid else { return }
            stop()
            guard let pid else { return }
            var observer: AXObserver?
            let result = AXObserverCreate(pid, { _, _, notification, _ in
                let moved = notification as String == kAXMovedNotification
                MainActor.assumeIsolated {
                    guard let delegate = NSApp.delegate as? AppDelegate else { return }
                    if moved {
                        // A single change moves many items. Advance the next check only once per burst.
                        let soon = Date(timeIntervalSinceNow: 0.05)
                        if let timer = delegate.menuBarTimer, timer.fireDate > soon { timer.fireDate = soon }
                    } else {
                        delegate.notch?.refreshMenuBar()
                    }
                }
            }, &observer)
            guard result == .success, let observer else { return }
            let app = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(app, 0.1)
            var registered = false
            for event in events {
                if AXObserverAddNotification(observer, app, event as CFString, nil) == .success { registered = true }
            }
            guard registered else { return }
            current = (pid, observer)
            CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
        }

        mutating func stop() {
            guard let current else { return }
            CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(current.observer), .commonModes)
            self.current = nil
        }
    }

    @objc private func screenChanged() { notch?.displayChanged() }
    @objc private func refresh() {
        store.refresh()
    }
    @objc private func wokeUp() {
        notch?.displayChanged()
        refresh()
    }
}

@MainActor
private final class NotchPanel: NSObject, @preconcurrency SPUStandardUserDriverDelegate {
    private let displayName = Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String ?? "On pace."
    private let store: UsageStore
    private let panel = PassivePanel(
        contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false
    )
    private let surface = NotchSurface()
    private var overlay = StationaryOverlay()
    private let presentation = NotchPresentation()
    private lazy var updateController = SPUStandardUpdaterController(
        startingUpdater: false, updaterDelegate: nil, userDriverDelegate: self
    )
    private let updateSettings = UpdateSettings()
    private var updateObservations: [NSKeyValueObservation] = []
    private var placement: Placement?
    private var measurement: Task<Void, Never>?
    private var menuOwner: pid_t?
    private static let movementKey = "strip-placement"
    private var compactWidth: CGFloat = 0
    private var menuMeasurement = MenuBarSpace.Measurement.unavailable
    private var hoverTask: Task<Void, Never>?
    private var displayLink: CADisplayLink?
    private var globalMouseMonitor: Any?
    private var localMouseMonitor: Any?
    private var inside = false
    private var expanded: Bool { presentation.expanded }
    private var pinned: Bool { presentation.pinned }
    private var menuOpen = false
    private var aboutWindow: NSWindow?
    private var settingsWindow: NSWindow?
    private var opensOnHover: Bool {
        store.preferences.opensOnHover
    }

    init(store: UsageStore) {
        self.store = store
        super.init()
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = false
        panel.hidesOnDeactivate = false
        panel.ignoresMouseEvents = true
        panel.acceptsMouseMovedEvents = true
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel.title = displayName
        panel.contentView = surface

        let movement: NSEvent.EventTypeMask = [.mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged]
        globalMouseMonitor = NSEvent.addGlobalMonitorForEvents(matching: movement) { [weak self] _ in
            MainActor.assumeIsolated { self?.updatePointer() }
        }
        localMouseMonitor = NSEvent.addLocalMonitorForEvents(matching: movement) { [weak self] event in
            self?.updatePointer()
            return event
        }
    }

    func startUpdates() {
        updateController.startUpdater()
        if updateController.updater.automaticallyChecksForUpdates {
            updateController.updater.checkForUpdatesInBackground()
        }
    }

    func stopMonitoringMouse() {
        measurement?.cancel()
        stopTrackingShape()
        panel.orderOut(nil)
        overlay = nil
        if let globalMouseMonitor { NSEvent.removeMonitor(globalMouseMonitor) }
        if let localMouseMonitor { NSEvent.removeMonitor(localMouseMonitor) }
        globalMouseMonitor = nil
        localMouseMonitor = nil
    }

    func playFirstLaunchMark() {
        let defaults = UserDefaults.standard
        guard !defaults.bool(forKey: "hasSeenTrailLaunch") else { return }
        defaults.set(true, forKey: "hasSeenTrailLaunch")
        presentation.showsLaunchMark = true
        Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(650))
            self?.presentation.showsLaunchMark = false
        }
    }

    func displayChanged() {
        menuMeasurement = .unavailable
        presentation.availableWidth = 0
        reposition()
        refreshMenuBar()
    }

    func refreshMenuBar() {
        measurement?.cancel()
        presentation.hasAccessibilityAccess = AXIsProcessTrusted()
        guard presentation.hasAccessibilityAccess, let menu = placement?.menu,
              let owner = NSWorkspace.shared.menuBarOwningApplication?.processIdentifier else {
            menuOwner = nil
            applyMeasurement(.unavailable)
            return
        }
        // Yield the menu immediately, but don't lay out an intermediate pill while measuring.
        if owner != menuOwner {
            menuOwner = nil
            updatePointer()
        }
        measurement = Task { [weak self] in
            let widths = await menu.measure(owner: owner)
            guard let self, !Task.isCancelled else { return }
            let current = NSWorkspace.shared.menuBarOwningApplication?.processIdentifier
            self.menuOwner = current == owner ? owner : nil
            self.applyMeasurement(current == owner ? widths : .unavailable)
        }
    }

    private func applyMeasurement(_ widths: MenuBarSpace.Measurement) {
        defer { updatePointer() }
        guard menuMeasurement != widths else { return }
        menuMeasurement = widths
        // Only a physical camera separates the strip into two independent sides.
        if case .notch = panel.screen?.compactStyle {
            presentation.availableWidth = widths.resting
        } else {
            presentation.availableWidth = widths.revealed
        }
        reposition()
    }

    private func reposition() {
        guard let screen = NSScreen.usageDisplay(in: NSScreen.screens, preferred: store.preferences.preferredDisplay) else {
            placement = nil
            panel.orderOut(nil)
            return
        }
        let placement = Placement(screen, presentation: presentation, pillWidth: compactWidth)
        guard placement != self.placement else { return }
        let previous = self.placement
        hoverTask?.cancel()
        stopTrackingShape()
        self.placement = placement
        inside = false
        presentation.animates = false
        presentation.expanded = pinned || (expanded && opensOnHover)
        if panel.level != .normal { panel.level = .statusBar }
        panel.setFrame(placement.frame, display: false)
        let host = NotchHostingView(rootView: NotchView(
            store: store, compactStyle: placement.compactStyle, detailSize: placement.detailSize,
            presentation: presentation,
            togglePin: { [weak self] in self?.togglePin() },
            openSettings: { [weak self] in self?.settingsMenu() },
            compactWidthChanged: { [weak self] in self?.updateCompactWidth($0) },
            readingWidthChanged: { [weak self] width in
                guard let self, self.presentation.readingWidth != width else { return }
                self.presentation.readingWidth = width
                self.reposition()
            }
        ))
        host.sizingOptions = []
        surface.install(host)
        showShape(on: placement, animated: false)
        panel.orderFrontRegardless()
        overlay?.pin(panel)
        surface.layer?.removeAnimation(forKey: Self.movementKey)
        if let previous, previous.menu == placement.menu, previous.top != placement.top,
           !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            // Keep the readings visible when a longer app menu needs the top row.
            let slide = CABasicAnimation(keyPath: "transform.translation.y")
            slide.fromValue = min(previous.top - placement.top, 6)
            slide.toValue = 0
            slide.duration = 0.24
            slide.timingFunction = CAMediaTimingFunction(name: .easeOut)
            surface.layer?.add(slide, forKey: Self.movementKey)
        }
        updatePointer()
        scheduleHover()
    }

    private func updateCompactWidth(_ width: CGFloat) {
        guard let placement, width > 0, width != compactWidth else { return }
        compactWidth = width
        if case .pill = placement.compactStyle {
            reposition()
            guard compactWidth == width else { return }
        }
        showShape(on: placement, animated: false)
        updatePointer()
    }

    private func showShape(on placement: Placement, animated: Bool) {
        surface.show(compactWidth: compactWidth, detailSize: placement.detailSize, style: placement.compactStyle,
                     expanded: expanded, animated: animated)
    }

    private func updatePointer() {
        guard let placement else { return }
        let screenPoint = NSEvent.mouseLocation
        // A fast move can leave the pointer exactly on the screen's top edge.
        let inStripRow = screenPoint.y >= placement.top - placement.compactStyle.height
        let inMenu = inStripRow && !placement.isBelowMenu && screenPoint.y <= placement.top
            && screenPoint.x >= placement.menu.frame.minX && screenPoint.x < placement.menu.frame.maxX
        let hideLeft = !placement.isBelowMenu && menuMeasurement.yieldsLeft(width: compactWidth, hovering: inMenu)
        surface.reserveLeftMenu(height: hideLeft ? placement.compactStyle.height : 0)
        let waitingForMenu = inMenu && menuOwner == nil
        let hit = !waitingForMenu && NSMouseInRect(screenPoint, panel.frame, false)
            && surface.contains(panel.convertPoint(fromScreen: screenPoint))
        // A measured strip stays readable while the system status items slide past.
        // Yield to the new menu until its bounds are known, and to open popovers.
        let onStrip = hit && inStripRow
        if panel.level != .normal {
            let level: NSWindow.Level
            if expanded && !onStrip {
                level = .floating
            } else if menuOwner != nil && !placement.isBelowMenu {
                level = .init(rawValue: NSWindow.Level.statusBar.rawValue + 1)
            } else {
                level = onStrip ? .statusBar : .mainMenu
            }
            if panel.level != level { panel.level = level }
        }
        if panel.ignoresMouseEvents == hit { panel.ignoresMouseEvents = !hit }
        guard inside != hit else { return }
        inside = hit
        if onStrip && presentation.hasAccessibilityAccess { refreshMenuBar() }
        scheduleHover()
    }

    private func scheduleHover() {
        hoverTask?.cancel()
        guard opensOnHover, !pinned, !menuOpen, inside != expanded else { return }
        let entered = inside
        hoverTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(entered ? 100 : 155))
            guard !Task.isCancelled, let self, self.inside == entered, !self.pinned, !self.menuOpen else { return }
            self.setExpanded(entered)
        }
    }

    private func togglePin() {
        hoverTask?.cancel()
        presentation.pinned.toggle()
        setExpanded(pinned || (opensOnHover && inside))
    }

    private func setExpanded(_ expanded: Bool) {
        guard let placement, expanded != self.expanded else { return }
        let animated = panel.isVisible && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        surface.layer?.removeAnimation(forKey: Self.movementKey)
        presentation.animates = animated
        presentation.expanded = expanded
        showShape(on: placement, animated: animated)
        if animated {
            if displayLink == nil {
                let link = surface.displayLink(target: self, selector: #selector(trackMovingShape(_:)))
                link.add(to: .main, forMode: .common)
                displayLink = link
            }
        } else {
            stopTrackingShape()
        }
        updatePointer()
    }

    @objc private func trackMovingShape(_ link: CADisplayLink) {
        // Only hit testing runs on AppKit's display link. Core Animation owns rendering.
        updatePointer()
        if !surface.isAnimating { stopTrackingShape() }
    }

    private func stopTrackingShape() {
        displayLink?.invalidate()
        displayLink = nil
    }

    private func settingsMenu() {
        let menu = NSMenu()
        menu.autoenablesItems = false
        item("Settings…", action: #selector(showSettings), in: menu).keyEquivalent = ","
        menu.addItem(.separator())
        item("About \(displayName)", action: #selector(showAbout), in: menu)
        let version = presentation.updateVersion
        let updateTitle = version.map { "Update Available (\($0))…" } ?? "Check for Updates…"
        let updateItem = item(updateTitle, action: #selector(checkForUpdates), in: menu)
        updateItem.isEnabled = updateController.updater.canCheckForUpdates
        if version != nil {
            let row = UpdateMenuItemView(item: updateItem)
            updateItem.view = row
            menu.delegate = row
        }
        item("Quit \(displayName)", action: #selector(quit), in: menu).keyEquivalent = "q"
        showMenu(menu)
    }

    @objc private func checkForUpdates() {
        guard updateController.updater.canCheckForUpdates else { return }
        // The notch sits above Sparkle's normal and modal windows.
        panel.level = .normal
        updateController.checkForUpdates(nil)
    }

    var supportsGentleScheduledUpdateReminders: Bool { true }

    func standardUserDriverShouldHandleShowingScheduledUpdate(_ update: SUAppcastItem,
                                                             andInImmediateFocus immediateFocus: Bool) -> Bool {
        false
    }

    func standardUserDriverWillHandleShowingUpdate(_ handleShowingUpdate: Bool, forUpdate update: SUAppcastItem,
                                                  state: SPUUserUpdateState) {
        if !handleShowingUpdate { presentation.updateVersion = update.displayVersionString }
    }

    func standardUserDriverWillFinishUpdateSession() {
        presentation.updateVersion = nil
        panel.level = .statusBar
    }

    @discardableResult
    private func item(_ title: String, action: Selector, in menu: NSMenu) -> NSMenuItem {
        let item = menu.addItem(withTitle: title, action: action, keyEquivalent: "")
        item.target = self
        return item
    }

    private func showMenu(_ menu: NSMenu) {
        hoverTask?.cancel()
        menuOpen = true
        let frame = panel.frame
        let menuTop = frame.maxY - (placement?.compactStyle.height ?? 0) - 39
        let anchor = NSPoint(x: frame.maxX - NotchShape.shadowSide - 80, y: menuTop)
        menu.popUp(positioning: nil, at: anchor, in: nil)
        menuOpen = false
        updatePointer()
        scheduleHover()
    }

    @objc private func showSettings() {
        if settingsWindow == nil {
            let updater = updateController.updater
            let settings = updateSettings
            // Sparkle changes these KVO properties on the main thread.
            updateObservations = [
                updater.observe(\.automaticallyChecksForUpdates, options: [.initial, .new]) { updater, _ in
                    MainActor.assumeIsolated { settings.automaticallyChecks = updater.automaticallyChecksForUpdates }
                },
                updater.observe(\.canCheckForUpdates, options: [.initial, .new]) { updater, _ in
                    MainActor.assumeIsolated { settings.canCheck = updater.canCheckForUpdates }
                },
                updater.observe(\.lastUpdateCheckDate, options: [.initial, .new]) { updater, _ in
                    MainActor.assumeIsolated { settings.lastCheck = updater.lastUpdateCheckDate }
                },
            ]
            let window = NSWindow(
                contentRect: NSRect(origin: .zero, size: SettingsView.size),
                styleMask: [.titled, .closable, .miniaturizable], backing: .buffered, defer: false
            )
            window.title = "General"
            window.isReleasedWhenClosed = false
            window.appearance = NSAppearance(named: .darkAqua)
            window.contentViewController = NSHostingController(rootView: SettingsView(
                store: store,
                updates: settings,
                presentation: presentation,
                setAutomaticChecks: { updater.automaticallyChecksForUpdates = $0 },
                checkForUpdates: { [weak self] in self?.checkForUpdates() },
                generalChanged: { [weak self] in self?.settingsChanged() },
                titleChanged: { [weak window] title in window?.title = title }
            ))
            window.center()
            settingsWindow = window
        }
        NSApp.activate(ignoringOtherApps: true)
        settingsWindow?.makeKeyAndOrderFront(nil)
    }

    private func settingsChanged() {
        displayChanged()
        if !opensOnHover && !pinned { setExpanded(false) }
        scheduleHover()
    }

    func installMainMenu() {
        let main = NSMenu()
        let application = NSMenu()
        let root = NSMenuItem()
        root.submenu = application
        main.addItem(root)
        item("About \(displayName)", action: #selector(showAbout), in: application)
        application.addItem(.separator())
        item("Settings…", action: #selector(showSettings), in: application).keyEquivalent = ","
        application.addItem(.separator())
        item("Quit \(displayName)", action: #selector(quit), in: application).keyEquivalent = "q"
        NSApp.mainMenu = main
    }

    @objc private func showAbout() {
        let window = aboutWindow ?? NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 300, height: 182),
            styleMask: [.titled, .closable, .fullSizeContentView], backing: .buffered, defer: false
        )
        if !window.isVisible {
            window.title = "About \(displayName)"
            window.titleVisibility = .hidden
            window.titlebarAppearsTransparent = true
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: AboutOnPace())
            window.center()
        }
        aboutWindow = window
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    @objc private func quit() { NSApp.terminate(nil) }
}

private final class UpdateMenuItemView: NSView, NSMenuDelegate {
    private weak var item: NSMenuItem?
    private let font = NSFont.menuFont(ofSize: 0)
    private let inset: CGFloat = 12
    private let dotSize: CGFloat = 6
    private var highlighted = false

    init(item: NSMenuItem) {
        self.item = item
        let titleWidth = (item.title as NSString).size(withAttributes: [.font: font]).width
        super.init(frame: NSRect(x: 0, y: 0, width: ceil(titleWidth) + 2 * inset + 22 + dotSize, height: 24))
        autoresizingMask = [.width]
        setAccessibilityElement(false)
    }

    required init?(coder: NSCoder) { nil }

    override func draw(_ dirtyRect: NSRect) {
        guard let item else { return }
        if highlighted {
            NSColor.selectedContentBackgroundColor.setFill()
            NSBezierPath(roundedRect: bounds, xRadius: 5, yRadius: 5).fill()
        }
        let color: NSColor = if !item.isEnabled {
            .disabledControlTextColor
        } else if highlighted {
            .alternateSelectedControlTextColor
        } else {
            .labelColor
        }
        let title = NSAttributedString(string: item.title, attributes: [.font: font, .foregroundColor: color])
        title.draw(at: NSPoint(x: inset, y: (bounds.height - title.size().height) / 2))

        let lime = TrailGeometry.lime
        NSColor(srgbRed: lime.red, green: lime.green, blue: lime.blue, alpha: 1).setFill()
        NSBezierPath(ovalIn: NSRect(x: bounds.maxX - inset - dotSize, y: bounds.midY - dotSize / 2,
                                    width: dotSize, height: dotSize)).fill()
    }

    func menu(_ menu: NSMenu, willHighlight item: NSMenuItem?) {
        highlighted = self.item === item && item?.isEnabled == true
        needsDisplay = true
    }

    override func mouseDown(with event: NSEvent) {}

    override func mouseUp(with event: NSEvent) {
        guard bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
        activate()
    }

    override func keyDown(with event: NSEvent) {
        switch event.charactersIgnoringModifiers {
        case "\r", "\u{3}", " ": activate()
        default: super.keyDown(with: event)
        }
    }

    private func activate() {
        guard let item, item.isEnabled, let menu = item.menu else { return }
        menu.cancelTracking()
        menu.performActionForItem(at: menu.index(of: item))
    }
}

private final class NotchHostingView: NSHostingView<NotchView> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

/// AppKit's stationary flag applies to Mission Control, but the compositor still
/// translates the window during Space swipes. Use a single application-owned
/// overlay when SkyLight supports it, otherwise keep AppKit's all-Spaces panel.
@MainActor
private final class StationaryOverlay {
    private typealias MainConnection = @convention(c) () -> Int32
    private typealias Create = @convention(c) (Int32, Int32, CFDictionary?) -> UInt64
    private typealias SetLevel = @convention(c) (Int32, UInt64, Int32) -> Int32
    private typealias Visibility = @convention(c) (Int32, CFArray) -> Void
    private typealias Attach = @convention(c) (Int32, UInt64, CFArray, Int32) -> Int32
    private typealias Destroy = @convention(c) (Int32, UInt64) -> Void

    private let connection: Int32
    private let space: UInt64
    private let attach: Attach
    private let hide: Visibility
    private let destroy: Destroy

    init?() {
        guard let process = dlopen(nil, RTLD_LAZY) else { return nil }
        defer { dlclose(process) }
        func resolve<F>(_ name: String, as type: F.Type) -> F? {
            guard let symbol = dlsym(process, name) else { return nil }
            return unsafeBitCast(symbol, to: type)
        }
        guard let main = resolve("SLSMainConnectionID", as: MainConnection.self),
              let create = resolve("SLSSpaceCreate", as: Create.self),
              let setLevel = resolve("SLSSpaceSetAbsoluteLevel", as: SetLevel.self),
              let show = resolve("SLSShowSpaces", as: Visibility.self),
              let hide = resolve("SLSHideSpaces", as: Visibility.self),
              let destroy = resolve("SLSSpaceDestroy", as: Destroy.self),
              let attach = resolve("SLSSpaceAddWindowsAndRemoveFromSpaces", as: Attach.self) else { return nil }

        let connection = main()
        guard connection != 0 else { return nil }
        let space = create(connection, 1, nil) // Application-owned overlay.
        guard space > 0, space < UInt32.max else { return nil }
        guard setLevel(connection, space, 0) == 0 else {
            destroy(connection, space)
            return nil
        }
        self.connection = connection
        self.space = space
        self.attach = attach
        self.hide = hide
        self.destroy = destroy
        show(connection, [space] as CFArray)
    }

    func pin(_ panel: NSPanel) {
        // Replace ordinary, other and implicit Space memberships for this window only.
        _ = attach(connection, space, [panel.windowNumber] as CFArray, 7)
    }

    deinit {
        hide(connection, [space] as CFArray)
        destroy(connection, space)
    }
}

private final class PassivePanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    // Placement already accounts for the menu. AppKit otherwise pushes floating panels
    // down a second time when the desktop transition finishes.
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        frameRect
    }
}

private struct Placement: Equatable {
    let centerX: CGFloat
    let top: CGFloat
    let compactStyle: CompactStyle
    let detailSize: CGSize
    let menu: MenuBarSpace
    let isBelowMenu: Bool

    var frame: NSRect {
        let width = detailSize.width + 2 * NotchShape.shadowSide
        let height = compactStyle.height + detailSize.height + NotchShape.shadowBottom
        return NSRect(x: centerX - width / 2, y: top - height, width: width, height: height)
    }

    @MainActor
    init(_ screen: NSScreen, presentation: NotchPresentation, pillWidth: CGFloat) {
        if let left = screen.auxiliaryTopLeftArea, let right = screen.auxiliaryTopRightArea,
           right.minX > left.maxX {
            centerX = (left.maxX + right.minX) / 2
        } else {
            centerX = screen.frame.midX
        }
        let style = screen.compactStyle
        let inset = max(screen.safeAreaInsets.top, screen.frame.maxY - screen.visibleFrame.maxY)
        let menuHeight = inset > 0 ? inset : style.height
        let menuFrame = CGRect(x: screen.frame.minX, y: CGDisplayBounds(CGMainDisplayID()).height - screen.frame.maxY,
                               width: screen.frame.width, height: menuHeight)
        menu = MenuBarSpace(frame: menuFrame, centerX: centerX)
        isBelowMenu = !style.fits(in: presentation.availableWidth, pillWidth: pillWidth,
                                  readingWidth: presentation.readingWidth)
        compactStyle = isBelowMenu ? .pill : style
        top = screen.frame.maxY - (isBelowMenu ? menuHeight : 0)
        detailSize = CGSize(width: min(NotchShape.expandedWidth, screen.frame.width - 20),
                            height: min(NotchShape.expandedHeight, top - screen.frame.minY - compactStyle.height))
    }
}
