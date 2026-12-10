import CoreGraphics
import Foundation

// The parts of the early-hide decision that don't touch the system, kept
// separate so they can be tested: what a launch window says about its app,
// how much Dockside trusts that an app opens filled, and the per-app holds.

/// What an app's launch window says about whether the app needs the Dock's space.
enum LaunchWindowClass: Equatable {
    /// Top-aligned and reaching the Dock: the app opens filled.
    case filled
    /// Fits above the Dock: hiding it early was wasted.
    case small
    /// Anchored to the bottom edge without being top-aligned (a bottom tile):
    /// says nothing either way.
    case ambiguous
}

/// Screen geometry needed to classify, in top-left global coordinates.
struct LaunchGeometry {
    var menuBottom: CGFloat
    var dockTop: CGFloat
    var screenHeight: CGFloat
    var tol: CGFloat = 14
}

/// nil for windows too tiny to be an app's real window; those are ignored
/// rather than counted as small. Fixed-size apps (Calculator) do count: they
/// can never need the Dock's space, and leaving them out would hide the Dock
/// for every launch.
func classifyLaunchWindow(_ f: CGRect, _ g: LaunchGeometry) -> LaunchWindowClass? {
    guard f.width >= 150, f.height >= 100 else { return nil }
    if f.minY - g.menuBottom <= g.tol && f.maxY >= g.dockTop - g.tol { return .filled }
    if f.maxY >= g.screenHeight - 2 { return .ambiguous }
    return .small
}

/// How sure Dockside is that an app opens filled, per bundle ID, from -2 to +2.
/// 0 is unknown. A filled window sets +2; each small launch window takes 1
/// off, so an unknown app stops being hidden early after one small launch,
/// while a known-filled app needs about three before it does.
struct AppScores {
    static let range = -2...2
    private(set) var values: [String: Int]

    init(_ values: [String: Int] = [:]) { self.values = values }

    func score(_ id: String) -> Int { values[id] ?? 0 }

    /// Launches are hidden early from 0 up (unknown apps only when the user
    /// just started them; see Engine).
    func hidesLaunch(_ id: String) -> Bool { score(id) >= 0 }

    /// Seen filled recently: trusted even without a user action, and for
    /// reopen / unminimize clicks.
    func isKnownFilled(_ id: String) -> Bool { score(id) >= 1 }

    /// Returns whether the score changed.
    @discardableResult
    mutating func observe(_ id: String, _ c: LaunchWindowClass) -> Bool {
        let old = score(id)
        let new: Int
        switch c {
        case .filled: new = Self.range.upperBound
        case .small: new = max(Self.range.lowerBound, old - 1)
        case .ambiguous: return false
        }
        guard new != old else { return false }
        values[id] = new
        return true
    }

    mutating func removeAll() { values.removeAll() }
}

/// Keeping the Dock hidden while an app opens, one entry per app (bundle ID),
/// so launches that overlap don't cut each other's holds short.
struct LaunchHolds {
    enum Kind: String { case launch, reopen }

    struct Hold {
        var pid: pid_t?
        var deadline: Date
        var kind: Kind
    }

    private(set) var holds: [String: Hold] = [:]

    /// Adds a hold, or merges into an existing one for the same app (a Dock
    /// click then the launch it causes): the later deadline wins and a known
    /// pid is kept.
    mutating func add(_ id: String, pid: pid_t?, until deadline: Date, kind: Kind) {
        if var h = holds[id] {
            h.deadline = max(h.deadline, deadline)
            h.pid = pid ?? h.pid
            if kind == .launch { h.kind = .launch }
            holds[id] = h
        } else {
            holds[id] = Hold(pid: pid, deadline: deadline, kind: kind)
        }
    }

    /// Shortens (never extends) a hold, e.g. to linger briefly after a filled window.
    mutating func shorten(_ id: String, to deadline: Date) {
        guard var h = holds[id], deadline < h.deadline else { return }
        h.deadline = deadline
        holds[id] = h
    }

    mutating func end(_ id: String) { holds[id] = nil }
    mutating func endAll() { holds.removeAll() }

    func contains(_ id: String) -> Bool { holds[id] != nil }

    /// Any hold still running.
    func active(at now: Date) -> Bool { holds.values.contains { $0.deadline > now } }

    /// Drops holds that have run out; returns their IDs.
    @discardableResult
    mutating func expire(at now: Date) -> [String] {
        let done = holds.filter { $0.value.deadline <= now }.map(\.key)
        for id in done { holds[id] = nil }
        return done
    }

    var nextDeadline: Date? { holds.values.map(\.deadline).min() }
}
