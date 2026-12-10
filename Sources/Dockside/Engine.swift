import AppKit
import ApplicationServices

/// Ubuntu-style "intellihide" for the macOS Dock (bottom Dock, primary display).
///
/// The Dock stays visible until a window needs its space (filled, maximized or
/// dragged over it) and comes back when none does. Everything runs on the main
/// thread, driven by events — no polling.
///
/// The hard part is avoiding a second jump. macOS fits a window to stop above a
/// visible Dock at the moment the window appears, before anyone else hears about
/// it. So the Dock is hidden *before* that moment wherever there is an earlier
/// signal: an app starting to launch, a mouse-down on a Dock icon, the Fill
/// shortcut. Otherwise a filled window is stretched to the bottom edge first and
/// the Dock hidden second, so the Dock slides away over finished content.
final class Engine {
    // Tunables (points / seconds)
    private let tol: CGFloat = 14            // slack around edges
    private let settle: TimeInterval = 0.06  // coalesce bursts of events
    private let dragRate: TimeInterval = 0.10
    private let launchHold: TimeInterval = 10
    private let reopenHold: TimeInterval = 1.0
    private let dockMargin: CGFloat = 6      // macOS's gap above the Dock

    var enabled = true {
        didSet {
            if enabled { schedule() } else { setHidden(false, force: true) }
        }
    }

    private(set) var hidden: Bool
    private var dockTop: CGFloat?
    private var fillApps: Set<String>
    private var holdUntil: Date?
    private var holdTimer: Timer?
    private var launchingPID: pid_t?
    private var launchingID: String?
    private var pending: DispatchWorkItem?
    private var lastDragCheck = Date.distantPast
    private var dockItems: [DockItem] = []
    private var refreshPending: DispatchWorkItem?
    private var fillTimer: Timer?

    private let observers = AppObservers()
    private var eventTap: CFMachPort?
    private let ownPID = ProcessInfo.processInfo.processIdentifier

    init() {
        hidden = CoreDock.autoHide
        let d = UserDefaults.standard
        dockTop = d.object(forKey: "dockTop") as? CGFloat
        fillApps = Set(d.stringArray(forKey: "fillApps") ?? [])
    }

    // MARK: - Start / stop

    func start() {
        measureDock()
        refreshDockItems()
        observers.onEvent = { [weak self] name, element, pid in self?.axEvent(name, element, pid) }
        for app in NSWorkspace.shared.runningApplications where app.activationPolicy == .regular {
            observers.observe(app.processIdentifier)
        }
        subscribeWorkspace()
        startEventTap()
        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification,
                                               object: nil, queue: .main) { [weak self] _ in
            self?.measureDock(); self?.scheduleRefresh(); self?.schedule()
        }
        evaluate()
        Trace.log("started hidden=\(hidden) dockTop=\(dockTop.map { "\($0)" } ?? "nil") learned=\(fillApps.sorted())")
    }

    func forgetLearnedApps() {
        fillApps.removeAll()
        UserDefaults.standard.set([], forKey: "fillApps")
    }

    // MARK: - Dock state

    private func setHidden(_ value: Bool, force: Bool = false) {
        guard force || value != hidden else { return }
        hidden = value
        CoreDock.autoHide = value
        Trace.log("setHidden(\(value))")
        if !value { scheduleRefresh() }
    }

    /// Top edge of the visible Dock = bottom of a filled window while it shows.
    /// Read from the Dock's own list element, which keeps its size while hidden.
    private func measureDock() {
        guard let geo = ScreenGeometry.primary, let list = dockList(),
              let frame = list.frame, frame.height > 20 else { return }
        let top = geo.height - frame.height - dockMargin
        if top != dockTop {
            dockTop = top
            UserDefaults.standard.set(top, forKey: "dockTop")
        }
    }

    private func dockList() -> AXUIElement? {
        guard let dock = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.dock").first
        else { return nil }
        return AXUIElement.app(dock.processIdentifier).elements(kAXChildrenAttribute)
            .first { $0.string(kAXRoleAttribute) == kAXListRole }
    }

    // MARK: - Learned apps

    private func remember(_ pid: pid_t, filled: Bool) {
        guard let id = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier else { return }
        guard fillApps.contains(id) != filled else { return }
        if filled { fillApps.insert(id) } else { fillApps.remove(id) }
        UserDefaults.standard.set(Array(fillApps), forKey: "fillApps")
        Trace.log("\(filled ? "learned" : "forgot") \(id)")
    }

    private func isLearned(_ app: NSRunningApplication?) -> Bool {
        guard let id = app?.bundleIdentifier else { return false }
        return fillApps.contains(id)
    }

    // MARK: - Decide and act

    private struct OnScreenWindow { let pid: pid_t; let frame: CGRect }

    /// Normal, visible windows on the current Space of the primary display.
    /// Window-server data is fast and already excludes hidden, minimized and
    /// other-Space windows; Accessibility is only consulted for candidates.
    private func onScreenWindows(_ geo: ScreenGeometry) -> [OnScreenWindow] {
        guard let info = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                                    kCGNullWindowID) as? [[String: Any]] else { return [] }
        var result: [OnScreenWindow] = []
        for w in info {
            guard (w[kCGWindowLayer as String] as? Int) == 0,
                  let pid = w[kCGWindowOwnerPID as String] as? pid_t, pid != ownPID,
                  ((w[kCGWindowAlpha as String] as? Double) ?? 1) > 0,
                  let b = w[kCGWindowBounds as String] as? NSDictionary,
                  let rect = CGRect(dictionaryRepresentation: b),
                  rect.width >= 100, rect.height >= 100,
                  geo.bounds.contains(CGPoint(x: rect.midX, y: rect.minY + 1))
            else { continue }
            result.append(OnScreenWindow(pid: pid, frame: rect))
        }
        return result
    }

    /// The Accessibility element for an on-screen window, if it's a standard
    /// window, with its frame. While a window animates open, the window server
    /// reports the in-between frame and Accessibility the final one, so match
    /// the closest window rather than an exact frame, and use its AX frame.
    private func axWindow(for w: OnScreenWindow) -> (element: AXUIElement, frame: CGRect)? {
        var best: (element: AXUIElement, frame: CGRect, distance: CGFloat)?
        for el in AXUIElement.app(w.pid).windows {
            guard let f = el.frame else { continue }
            let d = abs(f.minX - w.frame.minX) + abs(f.minY - w.frame.minY)
                + abs(f.maxX - w.frame.maxX) + abs(f.maxY - w.frame.maxY)
            if d < (best?.distance ?? 60) { best = (el, f, d) }
        }
        guard let best, best.element.isStandardWindow, !best.element.isFullScreen else { return nil }
        return (best.element, best.frame)
    }

    func schedule() {
        pending?.cancel()
        let item = DispatchWorkItem { [weak self] in self?.evaluate() }
        pending = item
        DispatchQueue.main.asyncAfter(deadline: .now() + settle, execute: item)
    }

    private var holding: Bool { holdUntil.map { Date() < $0 } ?? false }

    func evaluate() {
        guard enabled, let geo = ScreenGeometry.primary else { return }
        if dockTop == nil { measureDock() }
        guard let dockTop else { return }
        // Never resize under the pointer; the mouse-up re-check finishes the job.
        let dragging = CGEventSource.buttonState(.combinedSessionState, button: .left)

        let windows = onScreenWindows(geo)
        if holding, let w = windows.first(where: { isLaunching($0.pid) }), let ax = axWindow(for: w) {
            launchedWindowAppeared(ax.element)
        }

        var needSpace = false
        var toStretch: [AXUIElement] = []
        for w in windows {
            // Only windows reaching near the Dock are worth asking their app about.
            guard w.frame.maxY > dockTop - 30, let ax = axWindow(for: w) else { continue }
            let f = ax.frame
            let filled = f.minY - geo.menuBottom <= tol && abs(f.maxY - dockTop) <= tol
            let reaches = f.maxY > dockTop + 2
            let fullHeight = f.minY - geo.menuBottom <= tol && f.maxY >= geo.height - 2
            guard f.minY < dockTop, filled || reaches || fullHeight else { continue }
            needSpace = true
            if filled || fullHeight { remember(w.pid, filled: true) }
            if filled && !dragging { toStretch.append(ax.element) }
        }

        if needSpace {
            // Stretch first, then hide: the window extends under the Dock while
            // the Dock is still on top, so the Dock slides away over content.
            for ax in toStretch {
                guard let f = ax.frame else { continue }
                ax.setSize(CGSize(width: f.width, height: geo.height - f.minY))
                Trace.log("stretch pid \(ax.pid) \(Int(f.maxY)) -> \(Int(geo.height))")
            }
            setHidden(true)
        } else if !dragging && !holding {
            setHidden(false)
        }
    }

    // MARK: - Early hide (before macOS places a window)

    private func preHide(pid: pid_t?, bundleID: String?, for seconds: TimeInterval, _ why: String) {
        guard enabled else { return }
        holdUntil = Date().addingTimeInterval(seconds)
        launchingPID = pid
        launchingID = bundleID
        Trace.log("preHide \(bundleID ?? "?") \(seconds)s \(why)")
        setHidden(true)
        holdTimer?.invalidate()
        holdTimer = Timer.scheduledTimer(withTimeInterval: seconds, repeats: false) { [weak self] _ in
            self?.holdUntil = nil
            self?.evaluate()
        }
    }

    private func endHold() {
        holdUntil = nil
        holdTimer?.invalidate()
    }

    private func hasVisibleWindow(_ app: NSRunningApplication) -> Bool {
        if app.isHidden { return false }
        guard let geo = ScreenGeometry.primary else { return false }
        return onScreenWindows(geo).contains { $0.pid == app.processIdentifier }
    }

    private func isLaunching(_ pid: pid_t) -> Bool {
        if let launchingPID { return pid == launchingPID }
        return launchingID != nil && NSRunningApplication(processIdentifier: pid)?.bundleIdentifier == launchingID
    }

    /// A launching/reopened app's first window ends the hold. (Seen either as
    /// a window-created event or, if that was missed while the app was still
    /// starting, on the next check.) While the Dock was hidden early, macOS may
    /// have let a small window open inside the Dock's area: move it up to where
    /// macOS would have put it, so the Dock can return.
    private func launchedWindowAppeared(_ window: AXUIElement) {
        guard holding, isLaunching(window.pid), window.isStandardWindow else { return }
        endHold()
        if let geo = ScreenGeometry.primary, let dockTop, var f = window.frame,
           geo.bounds.contains(CGPoint(x: f.midX, y: f.minY + 1)), f.minY - geo.menuBottom > tol {
            if f.maxY > dockTop && f.minY < dockTop && f.height <= dockTop - geo.menuBottom {
                f.origin.y = dockTop - f.height
                window.setPosition(f.origin)
                Trace.log("moved small window up to \(Int(f.maxY))")
            }
            remember(window.pid, filled: false)
        }
        schedule()
    }

    // MARK: - Events

    private func subscribeWorkspace() {
        let nc = NSWorkspace.shared.notificationCenter
        func on(_ name: Notification.Name, _ handler: @escaping (NSRunningApplication?) -> Void) {
            nc.addObserver(forName: name, object: nil, queue: .main) { note in
                handler(note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)
            }
        }
        on(NSWorkspace.willLaunchApplicationNotification) { [weak self] app in
            guard let self, let app, self.isLearned(app) else { return }
            self.preHide(pid: app.processIdentifier, bundleID: app.bundleIdentifier,
                         for: self.launchHold, "launching")
        }
        on(NSWorkspace.didLaunchApplicationNotification) { [weak self] app in
            guard let self, let app else { return }
            if app.activationPolicy == .regular { self.observers.observe(app.processIdentifier) }
            self.scheduleRefresh(); self.schedule()
            // An app's first window can appear before its events can be observed.
            for delay in [0.5, 1.0, 2.0, 4.0] {
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                    if self?.holding == true { self?.evaluate() }
                }
            }
        }
        on(NSWorkspace.didTerminateApplicationNotification) { [weak self] app in
            guard let self, let app else { return }
            self.observers.forget(app.processIdentifier)
            if self.holding && app.processIdentifier == self.launchingPID { self.endHold() }
            self.scheduleRefresh(); self.schedule()
        }
        // Activation (Cmd-Tab, Spotlight…) is too late to hide the Dock ahead of
        // a returning window: macOS has already placed it. Just re-check.
        for name in [NSWorkspace.didActivateApplicationNotification, NSWorkspace.didHideApplicationNotification, NSWorkspace.didUnhideApplicationNotification,
                     NSWorkspace.activeSpaceDidChangeNotification] {
            on(name) { [weak self] _ in self?.schedule() }
        }
    }

    private func axEvent(_ name: String, _ element: AXUIElement, _ pid: pid_t) {
        if Trace.enabled { Trace.log("ax \(name) pid \(pid)") }
        switch name {
        case kAXWindowCreatedNotification:
            launchedWindowAppeared(element)
            schedule()
            // New windows fade in; the first check can land mid-animation.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in self?.evaluate() }
        case kAXWindowMiniaturizedNotification, kAXWindowDeminiaturizedNotification:
            scheduleRefresh(); schedule()
        default:
            schedule()
        }
    }

    // MARK: - Mouse and keyboard

    private func startEventTap() {
        let types: [CGEventType] = [.leftMouseDown, .leftMouseDragged, .leftMouseUp, .keyDown]
        let mask = types.reduce(CGEventMask(0)) { $0 | (1 << $1.rawValue) }
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        let callback: CGEventTapCallBack = { _, type, event, refcon in
            let engine = Unmanaged<Engine>.fromOpaque(refcon!).takeUnretainedValue()
            return engine.handle(type, event)
        }
        guard let tap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap,
                                          options: .defaultTap, eventsOfInterest: mask,
                                          callback: callback, userInfo: refcon) else {
            Trace.log("event tap unavailable (Accessibility not granted?)")
            return
        }
        eventTap = tap
        let source = CFMachPortCreateRunLoopSource(nil, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
    }

    private func handle(_ type: CGEventType, _ event: CGEvent) -> Unmanaged<CGEvent>? {
        switch type {
        case .tapDisabledByTimeout, .tapDisabledByUserInput:
            if let eventTap { CGEvent.tapEnable(tap: eventTap, enable: true) }
        case .leftMouseDown:
            let pt = event.location
            if enabled, !hidden, let dockTop, pt.y >= dockTop { dockClick(pt) }
        case .leftMouseDragged:
            if Date().timeIntervalSince(lastDragCheck) >= dragRate {
                lastDragCheck = Date(); schedule()
            }
        case .leftMouseUp:
            schedule()
        case .keyDown:
            // Fill shortcut (Globe/fn + Control + F): fill to the bottom edge and
            // hide the Dock in one step, instead of macOS filling to the Dock's edge.
            let flags = event.flags
            if enabled, event.getIntegerValueField(.keyboardEventKeycode) == 3,
               flags.contains(.maskSecondaryFn), flags.contains(.maskControl),
               !flags.contains(.maskCommand), !flags.contains(.maskAlternate), !flags.contains(.maskShift),
               fillFocusedWindow() {
                return nil   // swallowed: macOS's own Fill doesn't run
            }
        default:
            break
        }
        return Unmanaged.passUnretained(event)
    }

    /// Some apps (Finder) won't grow under a visible Dock, so hide it first and
    /// retry until macOS accepts the full height: the window moves once.
    private func fillFocusedWindow() -> Bool {
        guard let geo = ScreenGeometry.primary,
              let app = NSWorkspace.shared.frontmostApplication,
              let focused = AXUIElement.app(app.processIdentifier).value(kAXFocusedWindowAttribute),
              CFGetTypeID(focused) == AXUIElementGetTypeID() else { return false }
        let window = focused as! AXUIElement
        guard window.isStandardWindow, !window.isFullScreen, let f = window.frame,
              geo.bounds.contains(CGPoint(x: f.midX, y: f.minY + 1)) else { return false }
        let target = CGRect(x: 0, y: geo.menuBottom, width: geo.width, height: geo.height - geo.menuBottom)
        Trace.log("fill shortcut")
        setHidden(true)
        var tries = 0
        fillTimer?.invalidate()
        let attempt = { [weak self] in
            window.setFrame(target)
            tries += 1
            let bottom = window.frame?.maxY ?? 0
            if bottom >= target.maxY - 1 || tries >= 30 {
                self?.fillTimer?.invalidate()
                Trace.log("fill done after \(tries) tries, bottom \(Int(bottom))")
            }
        }
        attempt()
        if tries < 30, (window.frame?.maxY ?? 0) < target.maxY - 1 {
            fillTimer = Timer.scheduledTimer(withTimeInterval: 0.01, repeats: true) { _ in attempt() }
        }
        return true
    }

    // MARK: - Dock clicks

    /// macOS clamps a window to stop above a visible Dock at the moment it
    /// reappears (unhide, unminimize, reopen). Hide the Dock on mouse-down over
    /// the icon of a learned app with no window showing; the Dock stays up while
    /// the pointer is over it, and the window comes back at full height.
    /// Icon positions are cached: asking the Dock during the click blocks until
    /// it has already handled the click.
    private struct DockItem {
        let x: ClosedRange<CGFloat>
        let bundleID: String?
        let minimizedOwner: pid_t?
    }

    private func dockClick(_ pt: CGPoint) {
        guard let item = dockItems.first(where: { $0.x.contains(pt.x) }) else { return }
        if let pid = item.minimizedOwner {
            preHide(pid: pid, bundleID: NSRunningApplication(processIdentifier: pid)?.bundleIdentifier,
                    for: reopenHold, "dock click unminimize")
        } else if let id = item.bundleID, fillApps.contains(id) {
            if let app = NSRunningApplication.runningApplications(withBundleIdentifier: id).first {
                if !hasVisibleWindow(app) {
                    preHide(pid: app.processIdentifier, bundleID: id, for: reopenHold, "dock click reopen")
                }
            } else {
                preHide(pid: nil, bundleID: id, for: launchHold, "dock click launch")
            }
        }
    }

    private func scheduleRefresh() {
        refreshPending?.cancel()
        let item = DispatchWorkItem { [weak self] in self?.refreshDockItems() }
        refreshPending = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: item)
    }

    private func refreshDockItems() {
        guard let list = dockList(), let geo = ScreenGeometry.primary else { return }
        var items: [DockItem] = []
        for el in list.elements(kAXChildrenAttribute) {
            guard let f = el.frame else { continue }
            let range = f.minX...f.maxX
            switch el.string(kAXSubroleAttribute) {
            case "AXApplicationDockItem":
                let url = el.value(kAXURLAttribute) as? URL
                items.append(DockItem(x: range, bundleID: url.flatMap { Bundle(url: $0)?.bundleIdentifier },
                                      minimizedOwner: nil))
            case "AXMinimizedWindowDockItem":
                // Only worth acting on if it's a filled window of a learned app.
                let title = el.string(kAXTitleAttribute)
                for id in fillApps {
                    for app in NSRunningApplication.runningApplications(withBundleIdentifier: id) {
                        let match = AXUIElement.app(app.processIdentifier).windows.contains { w in
                            w.isMinimized && w.string(kAXTitleAttribute) == title
                                && (w.frame.map { $0.minY - geo.menuBottom <= tol } ?? false)
                        }
                        if match {
                            items.append(DockItem(x: range, bundleID: id, minimizedOwner: app.processIdentifier))
                        }
                    }
                }
            default:
                break
            }
        }
        dockItems = items
    }
}
