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

/// The user's own "Automatically hide and show the Dock" setting from before
/// Dockside took over. Toggling the Dock persists like the System Settings
/// switch, so it's put back when Dockside quits or is turned off. It stays
/// saved while Dockside runs: a run that didn't exit cleanly leaves it behind,
/// and the next launch restores from it instead of from Dockside's last toggle.
enum UserDockSetting {
    private static let key = "autoHideBeforeDockside"

    static func capture() {
        let d = UserDefaults.standard
        if d.object(forKey: key) == nil { d.set(CoreDock.autoHide, forKey: key) }
    }

    static var autoHide: Bool { UserDefaults.standard.object(forKey: key) as? Bool ?? false }

    /// Puts the user's setting back; `forget` drops it (on a clean quit).
    static func restore(forget: Bool) {
        CoreDock.autoHide = autoHide
        if forget { UserDefaults.standard.removeObject(forKey: key) }
    }
}
