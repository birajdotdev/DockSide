import AppKit
import ApplicationServices

// Small helpers over the Accessibility C API. All geometry is in global
// top-left coordinates (origin at the primary screen's top-left), which is what
// AX and CGWindowList use.

extension AXUIElement {
    static func app(_ pid: pid_t) -> AXUIElement { AXUIElementCreateApplication(pid) }

    func value(_ attribute: String) -> CFTypeRef? {
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(self, attribute as CFString, &v) == .success else { return nil }
        return v
    }

    func string(_ attribute: String) -> String? { value(attribute) as? String }
    func bool(_ attribute: String) -> Bool { (value(attribute) as? Bool) ?? false }

    func elements(_ attribute: String) -> [AXUIElement] {
        (value(attribute) as? [AnyObject])?.map { $0 as! AXUIElement } ?? []
    }

    var pid: pid_t {
        var p: pid_t = 0
        AXUIElementGetPid(self, &p)
        return p
    }

    var frame: CGRect? {
        guard let p = value(kAXPositionAttribute), let s = value(kAXSizeAttribute),
              CFGetTypeID(p) == AXValueGetTypeID(), CFGetTypeID(s) == AXValueGetTypeID()
        else { return nil }
        var point = CGPoint.zero, size = CGSize.zero
        AXValueGetValue(p as! AXValue, .cgPoint, &point)
        AXValueGetValue(s as! AXValue, .cgSize, &size)
        return CGRect(origin: point, size: size)
    }

    func setPosition(_ point: CGPoint) {
        var p = point
        if let v = AXValueCreate(.cgPoint, &p) {
            AXUIElementSetAttributeValue(self, kAXPositionAttribute as CFString, v)
        }
    }

    func setSize(_ size: CGSize) {
        var s = size
        if let v = AXValueCreate(.cgSize, &s) {
            AXUIElementSetAttributeValue(self, kAXSizeAttribute as CFString, v)
        }
    }

    func setFrame(_ rect: CGRect) {
        setPosition(rect.origin)
        setSize(rect.size)
        setPosition(rect.origin)   // some apps clamp the size against the old origin
    }

    var isStandardWindow: Bool {
        string(kAXRoleAttribute) == kAXWindowRole && string(kAXSubroleAttribute) == kAXStandardWindowSubrole
    }
    var isMinimized: Bool { bool(kAXMinimizedAttribute) }
    var isMain: Bool { bool(kAXMainAttribute) }
    var isFullScreen: Bool { bool("AXFullScreen") }

    var windows: [AXUIElement] { elements(kAXWindowsAttribute) }
}

/// Geometry of the primary display, in top-left coordinates.
struct ScreenGeometry {
    let width: CGFloat
    let height: CGFloat
    /// Bottom of the menu bar: where a filled window's top edge sits.
    let menuBottom: CGFloat

    static var primary: ScreenGeometry? {
        guard let screen = NSScreen.screens.first else { return nil }
        let full = screen.frame, visible = screen.visibleFrame
        return ScreenGeometry(width: full.width, height: full.height,
                              menuBottom: full.maxY - visible.maxY)
    }

    var bounds: CGRect { CGRect(x: 0, y: 0, width: width, height: height) }
}
