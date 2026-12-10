import Foundation

// Private Dock API (HIServices). Flips "Automatically hide and show the Dock"
// in ~1 ms and persists like the System Settings switch. The public route,
// AppleScript through System Events, measured 3–290 ms — long enough for an
// app to draw its window above the Dock before the Dock got out of the way.
@_silgen_name("CoreDockSetAutoHideEnabled") private func _CoreDockSetAutoHideEnabled(_ flag: Bool)
@_silgen_name("CoreDockGetAutoHideEnabled") private func _CoreDockGetAutoHideEnabled() -> Bool

enum CoreDock {
    static var autoHide: Bool {
        get { _CoreDockGetAutoHideEnabled() }
        set { _CoreDockSetAutoHideEnabled(newValue) }
    }
}
