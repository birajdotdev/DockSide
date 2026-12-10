import AppKit
import ApplicationServices

/// One Accessibility observer per running app, reporting window events
/// (created, moved, resized, minimized, focus changes, destroyed).
final class AppObservers {
    var onEvent: ((String, AXUIElement, pid_t) -> Void)?

    private var observers: [pid_t: AXObserver] = [:]

    private static let appNotifications = [
        kAXWindowCreatedNotification,
        kAXWindowMovedNotification,
        kAXWindowResizedNotification,
        kAXWindowMiniaturizedNotification,
        kAXWindowDeminiaturizedNotification,
        kAXFocusedWindowChangedNotification,
        kAXApplicationHiddenNotification,
        kAXApplicationShownNotification,
    ]

    func observe(_ pid: pid_t, attempt: Int = 0) {
        guard observers[pid] == nil else { return }
        var observer: AXObserver?
        let callback: AXObserverCallback = { _, element, name, refcon in
            let me = Unmanaged<AppObservers>.fromOpaque(refcon!).takeUnretainedValue()
            me.received(name as String, element)
        }
        guard AXObserverCreate(pid, callback, &observer) == .success, let observer else { return }
        let app = AXUIElement.app(pid)
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        var ok = false
        for name in Self.appNotifications {
            if AXObserverAddNotification(observer, app, name as CFString, refcon) == .success { ok = true }
        }
        // Apps that are still starting up refuse at first; try again shortly.
        guard ok else {
            if attempt < 10 {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
                    self?.observe(pid, attempt: attempt + 1)
                }
            }
            return
        }
        for window in app.windows { watchDestroyed(window, observer) }
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
        observers[pid] = observer
    }

    func forget(_ pid: pid_t) {
        guard let observer = observers.removeValue(forKey: pid) else { return }
        CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
    }

    private func watchDestroyed(_ window: AXUIElement, _ observer: AXObserver) {
        AXObserverAddNotification(observer, window, kAXUIElementDestroyedNotification as CFString,
                                  Unmanaged.passUnretained(self).toOpaque())
    }

    private func received(_ name: String, _ element: AXUIElement) {
        let pid = element.pid
        if name == kAXWindowCreatedNotification as String, let observer = observers[pid] {
            watchDestroyed(element, observer)
        }
        onEvent?(name, element, pid)
    }
}
