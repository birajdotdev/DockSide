import AppKit
import ApplicationServices
import os

/// Ubuntu-style "intellihide" for the macOS Dock (bottom Dock, primary display).
///
/// The Dock stays visible until a window needs its space (filled, maximized or
/// dragged over it) and comes back when none does. Everything runs on the main
/// thread, driven by events, plus a slow re-check while the Dock is hidden for
/// windows that leave without an event (see `startSafetyNet`).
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
    private let launchHold: TimeInterval = 10      // app known to open filled
    private let unknownHold: TimeInterval = 3.5    // app not seen yet (covers cold Electron starts)
    private let reopenHold: TimeInterval = 1.0
    private let userActionWindow: TimeInterval = 1.0  // a launch this soon after a click/key is the user's
    private let startupGrace: TimeInterval = 10    // login items launching alongside Dockside
    private let settleCheck: TimeInterval = 0.15   // launch window frame must hold still this long
    private let filledLinger: TimeInterval = 0.3   // keep the Dock away while a filled window stretches
    private let dockMargin: CGFloat = 6      // macOS's gap above the Dock

    // AX calls wait for the target app to answer; the default limit is ~6 s.
    // Normal answers take milliseconds, so a hung app costs at most this long.
    private let axTimeout: Float = 0.25

    var enabled = true {
        didSet {
            updateKeyTapState()
            if enabled {
                schedule()
            } else {
                endAllHolds()
                UserDockSetting.restore(forget: false)
                hidden = UserDockSetting.autoHide
                lastToggle = Date()
                Trace.log("disabled, Dock autohide back to \(hidden)")
            }
        }
    }

    private(set) var hidden: Bool
    private var lastToggle = Date.distantPast
    private var dockTop: CGFloat?
    private var scores: AppScores
    private var holds = LaunchHolds()
    private var holdTimer: Timer?
    private var classifying: Set<String> = []        // apps whose launch window is being settled
    private var heldWindows: [AXUIElement] = []      // windows that opened while the Dock was held away
    private var startedAt = Date()
    private var pending: DispatchWorkItem?
    private var lastDragCheck = Date.distantPast
    private var dockItems: [DockItem] = []
    private var refreshPending: DispatchWorkItem?
    private var fillTimer: Timer?
    private var safetyTimer: Timer?

    private let observers = AppObservers()
    private var mouseTap: CFMachPort?
    private var keyTap: CFMachPort?          // owned by the key-tap thread
    private let ownPID = ProcessInfo.processInfo.processIdentifier

    /// What the key-tap thread needs from the main thread.
    private struct KeyTapState { var enabled = true; var screen = CGRect.zero }
    private let keyTapState = OSAllocatedUnfairLock(initialState: KeyTapState())

    init() {
        hidden = CoreDock.autoHide
        let d = UserDefaults.standard
        dockTop = d.object(forKey: "dockTop") as? CGFloat
        if let saved = d.dictionary(forKey: "appScores") as? [String: Int] {
            scores = AppScores(saved)
        } else {
            // Earlier versions kept a plain list of apps seen filled.
            let learned = d.stringArray(forKey: "fillApps") ?? []
            scores = AppScores(Dictionary(uniqueKeysWithValues: learned.map { ($0, AppScores.range.upperBound) }))
            d.set(scores.values, forKey: "appScores")
            d.removeObject(forKey: "fillApps")
        }
    }

    // MARK: - Start / stop

    func start() {
        startedAt = Date()
        AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), axTimeout)   // global for all elements
        updateKeyTapState()
        measureDock()
        refreshDockItems()
        observers.onEvent = { [weak self] name, element, pid in self?.axEvent(name, element, pid) }
        for app in NSWorkspace.shared.runningApplications where app.activationPolicy == .regular {
            observers.observe(app.processIdentifier)
        }
        subscribeWorkspace()
        startMouseTap()
        startKeyTap()
        startSafetyNet()
        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification,
                                               object: nil, queue: .main) { [weak self] _ in
            self?.updateKeyTapState(); self?.measureDock(); self?.scheduleRefresh(); self?.schedule()
        }
        evaluate()
        Trace.log("started hidden=\(hidden) dockTop=\(dockTop.map { "\($0)" } ?? "nil") scores=\(scores.values.sorted { $0.key < $1.key })")
    }

    func forgetLearnedApps() {
        scores.removeAll()
        UserDefaults.standard.set(scores.values, forKey: "appScores")
    }

    // MARK: - Dock state

    private func setHidden(_ value: Bool) {
        guard value != hidden else { return }
        hidden = value
        lastToggle = Date()
        CoreDock.autoHide = value
        Trace.log("setHidden(\(value))")
        if !value { scheduleRefresh() }
        // A healthy Dock reports the change at once. A Dock that has stopped
        // applying it (seen once; fixed by restarting the Dock) shows here.
        if Trace.enabled {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
                guard let self, self.hidden == value, CoreDock.autoHide != value else { return }
                Trace.log("Dock ignored autohide=\(value)")
            }
        }
    }

    /// Adopt a change made outside Dockside (System Settings, Option-Command-D),
    /// so a later toggle isn't skipped as "already done". Dockside's own
    /// toggles are given time to land first.
    private func syncHidden() {
        guard Date().timeIntervalSince(lastToggle) > 2 else { return }
        let actual = CoreDock.autoHide
        guard actual != hidden else { return }
        Trace.log("Dock autohide changed outside Dockside: \(actual)")
        hidden = actual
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

    private func learn(_ pid: pid_t, _ c: LaunchWindowClass) {
        guard let id = bundleID(pid), scores.observe(id, c) else { return }
        UserDefaults.standard.set(scores.values, forKey: "appScores")
        Trace.log("score \(id) = \(scores.score(id)) (\(c))")
    }

    private func bundleID(_ pid: pid_t) -> String? {
        NSRunningApplication(processIdentifier: pid)?.bundleIdentifier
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

    private var holding: Bool { holds.active(at: Date()) }

    func evaluate() {
        guard enabled, let geo = ScreenGeometry.primary else { return }
        syncHidden()
        if dockTop == nil { measureDock() }
        guard let dockTop else { return }
        // Never resize under the pointer; the mouse-up re-check finishes the job.
        let dragging = CGEventSource.buttonState(.combinedSessionState, button: .left)

        let windows = onScreenWindows(geo)
        if holding {
            for w in windows where isLaunching(w.pid) {
                if let ax = axWindow(for: w) { launchWindowAppeared(ax.element) }
            }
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
            if filled || fullHeight { learn(w.pid, .filled) }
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

    /// Hide the Dock now and keep it away while `id` opens its window. Holds
    /// are per app; the Dock stays hidden while any is running.
    private func preHide(_ id: String, pid: pid_t?, for seconds: TimeInterval,
                         _ kind: LaunchHolds.Kind, _ why: String) {
        guard enabled else { return }
        holds.add(id, pid: pid, until: Date().addingTimeInterval(seconds), kind: kind)
        Trace.log("preHide \(id) \(seconds)s \(why)")
        setHidden(true)
        rearmHoldTimer()
        if kind == .launch, let pid {
            for delay in [1.0, 2.5] {
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                    self?.endHoldIfBackground(id, pid: pid)
                }
            }
        }
    }

    /// A launch that isn't coming to the front won't show a window: opened in
    /// the background (open -g), turned into a menu-bar app, or relaunched
    /// out of sight (Docker Desktop restarts its UI process when its window is
    /// closed). Don't keep the Dock away for it. An app that's merely slow to
    /// show its window (a cold Electron start) is active by now and keeps its
    /// hold. Checked from the hold itself: didLaunch isn't posted for every
    /// launch that willLaunch is.
    private func endHoldIfBackground(_ id: String, pid: pid_t) {
        guard holds.contains(id) else { return }
        let reason: String
        if let app = NSRunningApplication(processIdentifier: pid), !app.isTerminated {
            if app.activationPolicy != .regular {
                reason = "not a windowed app"
            } else if !app.isActive && !hasVisibleWindow(app) {
                reason = "launched in the background"
            } else {
                return
            }
        } else {
            reason = "process gone"
        }
        Trace.log("hold ended: \(id) \(reason)")
        endHold(id)
    }

    private func rearmHoldTimer() {
        holdTimer?.invalidate()
        guard let next = holds.nextDeadline else { return }
        holdTimer = Timer.scheduledTimer(withTimeInterval: max(0, next.timeIntervalSinceNow), repeats: false) {
            [weak self] _ in
            guard let self else { return }
            let done = self.holds.expire(at: Date())
            if !done.isEmpty { Trace.log("hold ran out: \(done)") }
            self.holdsChanged()
        }
    }

    private func endHold(_ id: String) {
        guard holds.contains(id) else { return }
        holds.end(id)
        holdsChanged()
    }

    private func endAllHolds() {
        holds.endAll()
        holdsChanged()
    }

    private func holdsChanged() {
        rearmHoldTimer()
        if !holding { releaseHeldWindows() }
        schedule()
    }

    private func hasVisibleWindow(_ app: NSRunningApplication) -> Bool {
        if app.isHidden { return false }
        guard let geo = ScreenGeometry.primary else { return false }
        return onScreenWindows(geo).contains { $0.pid == app.processIdentifier }
    }

    private func isLaunching(_ pid: pid_t) -> Bool {
        bundleID(pid).map(holds.contains) ?? false
    }

    /// Whether a launch that's starting should hide the Dock early. Apps seen
    /// filled always do. Unknown apps only when the user just started them (a
    /// click or key press, which covers the Dock, Spotlight, Raycast and
    /// Terminal), so login items, helpers and scripted launches don't flash
    /// the Dock. Apps declared menu-bar-only or background-only never do.
    private func launchHoldDuration(_ app: NSRunningApplication) -> TimeInterval? {
        guard let id = app.bundleIdentifier, app.processIdentifier != ownPID,
              !Self.isBackgroundOnly(app.bundleURL) else { return nil }
        if scores.isKnownFilled(id) { return launchHold }
        guard scores.hidesLaunch(id), Date().timeIntervalSince(startedAt) > startupGrace,
              Self.secondsSinceUserAction() < userActionWindow else { return nil }
        return unknownHold
    }

    private static func secondsSinceUserAction() -> TimeInterval {
        let types: [CGEventType] = [.leftMouseDown, .rightMouseDown, .keyDown]
        return types.map { CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: $0) }.min()
            ?? .infinity
    }

    /// LSUIElement / LSBackgroundOnly in the app's Info.plist. Read from the
    /// bundle because activationPolicy isn't settled yet when a launch starts.
    private static func isBackgroundOnly(_ url: URL?) -> Bool {
        guard let info = url.flatMap({ Bundle(url: $0)?.infoDictionary }) else { return false }
        func flag(_ key: String) -> Bool {
            switch info[key] {
            case let b as Bool: return b
            case let n as NSNumber: return n.boolValue
            case let s as String: return s == "1" || s.lowercased() == "true" || s.lowercased() == "yes"
            default: return false
            }
        }
        return flag("LSUIElement") || flag("LSBackgroundOnly")
    }

    /// A window of an app with a hold appeared (window-created event, or a
    /// later check if that was missed while the app was starting). Once its
    /// frame holds still, classify it: that ends the app's hold and updates
    /// its score. Non-standard windows (most splash screens) are ignored and
    /// leave the hold running; a stray login window that gets through costs a
    /// known app only one point.
    private func launchWindowAppeared(_ window: AXUIElement) {
        guard holding, let id = bundleID(window.pid), holds.contains(id), !classifying.contains(id),
              window.isStandardWindow, !window.isFullScreen, let first = window.frame else { return }
        classifying.insert(id)
        settle(window, id, last: first, tries: 0)
    }

    private func settle(_ window: AXUIElement, _ id: String, last: CGRect, tries: Int) {
        DispatchQueue.main.asyncAfter(deadline: .now() + settleCheck) { [weak self] in
            guard let self else { return }
            guard self.holds.contains(id), let f = window.frame else { self.classifying.remove(id); return }
            let still = abs(f.minX - last.minX) + abs(f.minY - last.minY)
                + abs(f.width - last.width) + abs(f.height - last.height) < 2
            if !still && tries < 6 { return self.settle(window, id, last: f, tries: tries + 1) }
            self.classifying.remove(id)
            self.classify(window, id, f)
        }
    }

    private func classify(_ window: AXUIElement, _ id: String, _ f: CGRect) {
        guard let geo = ScreenGeometry.primary, let dockTop,
              geo.bounds.contains(CGPoint(x: f.midX, y: f.minY + 1)) else { return endHold(id) }
        // The app's main window, or its only one; otherwise wait for that.
        let siblings = AXUIElement.app(window.pid).windows.filter { $0.isStandardWindow && !$0.isMinimized }
        guard window.isMain || siblings.count <= 1 else { return }
        let g = LaunchGeometry(menuBottom: geo.menuBottom, dockTop: dockTop, screenHeight: geo.height, tol: tol)
        guard let c = classifyLaunchWindow(f, g) else { return }
        Trace.log("launch window \(id) \(c) \(Int(f.minY))..\(Int(f.maxY))")
        learn(window.pid, c)
        switch c {
        case .filled:
            holds.shorten(id, to: Date().addingTimeInterval(filledLinger))
            rearmHoldTimer()
        case .small:
            moveAboveDock(window)
            endHold(id)
        case .ambiguous:
            endHold(id)
        }
    }

    /// While the Dock was hidden early, macOS may have let a window open
    /// inside the Dock's area: move it up to where macOS would have put it, so
    /// the Dock can return. Top-aligned windows and windows anchored to the
    /// bottom edge (tiles) are left alone.
    private func moveAboveDock(_ window: AXUIElement) {
        guard let geo = ScreenGeometry.primary, let dockTop, var f = window.frame,
              geo.bounds.contains(CGPoint(x: f.midX, y: f.minY + 1)),
              f.minY - geo.menuBottom > tol, f.maxY < geo.height - 2,
              f.maxY > dockTop, f.minY < dockTop, f.height <= dockTop - geo.menuBottom else { return }
        f.origin.y = dockTop - f.height
        window.setPosition(f.origin)
        Trace.log("moved window of pid \(window.pid) up to \(Int(f.maxY))")
    }

    /// Any app's windows that opened during a hold, once the last hold is over.
    private func releaseHeldWindows() {
        let windows = heldWindows
        heldWindows.removeAll()
        for w in windows where w.isStandardWindow && !w.isMinimized { moveAboveDock(w) }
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
            guard let self, let app, let id = app.bundleIdentifier,
                  let seconds = self.launchHoldDuration(app) else { return }
            self.preHide(id, pid: app.processIdentifier, for: seconds, .launch, "launching")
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
            if let id = app.bundleIdentifier { self.endHold(id) }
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
            if holding { heldWindows.append(element) }
            launchWindowAppeared(element)
            stretchNow([element])
            schedule()
            // New windows fade in; the first check can land mid-animation.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in self?.evaluate() }
        case kAXWindowDeminiaturizedNotification:
            stretchNow([element])
            scheduleRefresh(); schedule()
        case kAXWindowMiniaturizedNotification:
            scheduleRefresh(); schedule()
        case kAXApplicationShownNotification:
            stretchNow(element.windows)
            schedule()
        default:
            schedule()
        }
    }

    /// Stretch a filled window the moment it appears or comes back (created,
    /// unminimized, app unhidden) rather than after the settle delay, so the
    /// stretch lands during its fade-in instead of after it. evaluate() still
    /// follows and handles everything else.
    private func stretchNow(_ windows: [AXUIElement]) {
        guard enabled, let geo = ScreenGeometry.primary, let dockTop,
              !CGEventSource.buttonState(.combinedSessionState, button: .left) else { return }
        var stretched = false
        for w in windows where w.pid != ownPID && w.isStandardWindow && !w.isMinimized && !w.isFullScreen {
            guard let f = w.frame, geo.bounds.contains(CGPoint(x: f.midX, y: f.minY + 1)),
                  f.minY - geo.menuBottom <= tol, abs(f.maxY - dockTop) <= tol else { continue }
            w.setSize(CGSize(width: f.width, height: geo.height - f.minY))
            learn(w.pid, .filled)
            stretched = true
            Trace.log("stretch now pid \(w.pid) \(Int(f.maxY)) -> \(Int(geo.height))")
        }
        if stretched { setHidden(true) }
    }

    /// Some windows leave with no event at all: Electron apps that keep
    /// running in the menu bar (Docker Desktop) hide their window on close
    /// rather than destroying it, and the app is neither hidden nor
    /// deactivated. While the Dock is hidden, look again now and then so it
    /// can't stay hidden for a window that's gone. Nothing runs while it shows.
    private func startSafetyNet() {
        let timer = Timer(timeInterval: 1.5, repeats: true) { [weak self] _ in
            guard let self, self.enabled, self.hidden, !self.holding else { return }
            self.evaluate()
        }
        timer.tolerance = 0.5
        RunLoop.main.add(timer, forMode: .common)
        safetyTimer = timer
    }

    // MARK: - Mouse and keyboard

    // Input is watched by two taps so that Dockside can never hold up the
    // user's clicks or typing:
    // - Mouse: listen-only, on the main thread. The system hands over copies
    //   and doesn't wait, so a busy main thread only delays Dockside.
    // - Keys: an active tap (it must swallow the Fill shortcut) on its own
    //   thread. Every other key passes straight through; only the shortcut
    //   asks the focused app a couple of quick AX questions.

    private func startMouseTap() {
        let types: [CGEventType] = [.leftMouseDown, .leftMouseDragged, .leftMouseUp]
        let mask = types.reduce(CGEventMask(0)) { $0 | (1 << $1.rawValue) }
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        let callback: CGEventTapCallBack = { _, type, event, refcon in
            Unmanaged<Engine>.fromOpaque(refcon!).takeUnretainedValue().handleMouse(type, event)
            return Unmanaged.passUnretained(event)
        }
        guard let tap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap,
                                          options: .listenOnly, eventsOfInterest: mask,
                                          callback: callback, userInfo: refcon) else {
            Trace.log("mouse tap unavailable (Accessibility not granted?)")
            return
        }
        mouseTap = tap
        CFRunLoopAddSource(CFRunLoopGetMain(), CFMachPortCreateRunLoopSource(nil, tap, 0), .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
    }

    private func handleMouse(_ type: CGEventType, _ event: CGEvent) {
        switch type {
        case .tapDisabledByTimeout, .tapDisabledByUserInput:
            if let mouseTap { CGEvent.tapEnable(tap: mouseTap, enable: true) }
        case .leftMouseDown:
            let pt = event.location
            if enabled, !hidden, let dockTop, pt.y >= dockTop { dockClick(pt) }
        case .leftMouseDragged:
            if Date().timeIntervalSince(lastDragCheck) >= dragRate {
                lastDragCheck = Date(); schedule()
            }
        case .leftMouseUp:
            schedule()
            // A click that closes a window (the red button) lands while the
            // window is still on screen, fading out or waiting on its app.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in self?.schedule() }
        default:
            break
        }
    }

    private func updateKeyTapState() {
        let screen = ScreenGeometry.primary?.bounds ?? .zero
        let enabled = enabled
        keyTapState.withLock { $0 = KeyTapState(enabled: enabled, screen: screen) }
    }

    private func startKeyTap() {
        let thread = Thread { [self] in
            let mask = CGEventMask(1 << CGEventType.keyDown.rawValue)
            let refcon = Unmanaged.passUnretained(self).toOpaque()
            let callback: CGEventTapCallBack = { _, type, event, refcon in
                Unmanaged<Engine>.fromOpaque(refcon!).takeUnretainedValue().handleKey(type, event)
            }
            guard let tap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap,
                                              options: .defaultTap, eventsOfInterest: mask,
                                              callback: callback, userInfo: refcon) else {
                Trace.log("key tap unavailable (Accessibility not granted?)")
                return
            }
            keyTap = tap
            CFRunLoopAddSource(CFRunLoopGetCurrent(), CFMachPortCreateRunLoopSource(nil, tap, 0), .commonModes)
            CGEvent.tapEnable(tap: tap, enable: true)
            CFRunLoopRun()
        }
        thread.name = "Dockside key tap"
        thread.qualityOfService = .userInteractive
        thread.start()
    }

    /// Runs on the key-tap thread.
    private func handleKey(_ type: CGEventType, _ event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let keyTap { CGEvent.tapEnable(tap: keyTap, enable: true) }
            return Unmanaged.passUnretained(event)
        }
        // Fill shortcut (Globe/fn + Control + F): fill to the bottom edge and
        // hide the Dock in one step, instead of macOS filling to the Dock's edge.
        let flags = event.flags
        guard type == .keyDown, event.getIntegerValueField(.keyboardEventKeycode) == 3,
              flags.contains(.maskSecondaryFn), flags.contains(.maskControl),
              !flags.contains(.maskCommand), !flags.contains(.maskAlternate), !flags.contains(.maskShift)
        else { return Unmanaged.passUnretained(event) }
        let state = keyTapState.withLock { $0 }
        guard state.enabled, let window = Self.fillableFocusedWindow(on: state.screen) else {
            return Unmanaged.passUnretained(event)   // not ours: macOS's own Fill runs
        }
        if event.getIntegerValueField(.keyboardEventAutorepeat) == 0 {
            DispatchQueue.main.async { [weak self] in self?.fill(window) }
        }
        return nil   // swallowed: macOS's own Fill doesn't run
    }

    /// The focused window, if the Fill shortcut should act on it. AX only, so
    /// it's safe off the main thread.
    private static func fillableFocusedWindow(on screen: CGRect) -> AXUIElement? {
        guard let appRef = AXUIElementCreateSystemWide().value(kAXFocusedApplicationAttribute),
              CFGetTypeID(appRef) == AXUIElementGetTypeID() else { return nil }
        let app = appRef as! AXUIElement
        guard let focused = app.value(kAXFocusedWindowAttribute),
              CFGetTypeID(focused) == AXUIElementGetTypeID() else { return nil }
        let window = focused as! AXUIElement
        guard window.isStandardWindow, !window.isFullScreen, let f = window.frame,
              screen.contains(CGPoint(x: f.midX, y: f.minY + 1)) else { return nil }
        return window
    }

    /// Some apps (Finder) won't grow under a visible Dock, so hide it first and
    /// retry until macOS accepts the full height: the window moves once.
    private func fill(_ window: AXUIElement) {
        guard enabled, let geo = ScreenGeometry.primary else { return }
        let target = CGRect(x: 0, y: geo.menuBottom, width: geo.width, height: geo.height - geo.menuBottom)
        Trace.log("fill shortcut")
        setHidden(true)
        var tries = 0
        fillTimer?.invalidate()
        let attempt = { [weak self] in
            window.setFrame(target)
            tries += 1
            // No frame means the app stopped answering: give up rather than
            // spend up to 30 AX timeouts on it.
            let bottom = window.frame?.maxY
            if bottom.map({ $0 >= target.maxY - 1 }) ?? true || tries >= 30 {
                self?.fillTimer?.invalidate()
                Trace.log("fill done after \(tries) tries, bottom \(bottom.map { "\(Int($0))" } ?? "?")")
            }
        }
        attempt()
        if tries < 30, (window.frame?.maxY ?? 0) < target.maxY - 1 {
            fillTimer = Timer.scheduledTimer(withTimeInterval: 0.01, repeats: true) { _ in attempt() }
        }
    }

    // MARK: - Dock clicks

    /// macOS clamps a window to stop above a visible Dock at the moment it
    /// appears or reappears (launch, unhide, unminimize, reopen). Hide the Dock
    /// on mouse-down over the icon; the Dock stays up while the pointer is
    /// over it, and the window comes back at full height. Launches are hidden
    /// for any app not known to open small; reopening a running app only for
    /// apps known to open filled, since many open no window on reopen.
    /// Icon positions are cached: asking the Dock during the click blocks until
    /// it has already handled the click.
    private struct DockItem {
        let x: ClosedRange<CGFloat>
        let bundleID: String?
        let minimizedOwner: pid_t?
    }

    private func dockClick(_ pt: CGPoint) {
        guard let item = dockItems.first(where: { $0.x.contains(pt.x) }) else { return }
        if let pid = item.minimizedOwner, let id = item.bundleID {
            preHide(id, pid: pid, for: reopenHold, .reopen, "dock click unminimize")
        } else if let id = item.bundleID {
            if let app = NSRunningApplication.runningApplications(withBundleIdentifier: id).first {
                if scores.isKnownFilled(id), !hasVisibleWindow(app) {
                    preHide(id, pid: app.processIdentifier, for: reopenHold, .reopen, "dock click reopen")
                }
            } else if scores.hidesLaunch(id) {
                preHide(id, pid: nil, for: scores.isKnownFilled(id) ? launchHold : unknownHold,
                        .launch, "dock click launch")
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
                // Only worth acting on if it's a filled window of an app known to fill.
                let title = el.string(kAXTitleAttribute)
                for id in scores.values.keys where scores.isKnownFilled(id) {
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
