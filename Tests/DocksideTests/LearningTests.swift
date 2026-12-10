import XCTest
@testable import Dockside

final class ClassifyTests: XCTestCase {
    // 1470×956 screen, menu bar to 33, Dock top at 866.
    let g = LaunchGeometry(menuBottom: 33, dockTop: 866, screenHeight: 956)

    func testFilledAboveDock() {
        XCTAssertEqual(classifyLaunchWindow(CGRect(x: 0, y: 33, width: 1470, height: 833), g), .filled)
    }

    func testFullHeightWithDockHidden() {
        XCTAssertEqual(classifyLaunchWindow(CGRect(x: 0, y: 33, width: 1470, height: 923), g), .filled)
    }

    func testHalfWidthTileIsFilled() {
        // Tiled to the left half: full height, so it still needs the Dock's space.
        XCTAssertEqual(classifyLaunchWindow(CGRect(x: 0, y: 33, width: 735, height: 923), g), .filled)
    }

    func testSmallCenteredWindow() {
        XCTAssertEqual(classifyLaunchWindow(CGRect(x: 400, y: 200, width: 700, height: 500), g), .small)
    }

    func testTallButNotTopAlignedIsSmall() {
        // Fits above the Dock, so hiding it early was wasted.
        XCTAssertEqual(classifyLaunchWindow(CGRect(x: 100, y: 80, width: 900, height: 700), g), .small)
    }

    func testBottomTileIsAmbiguous() {
        XCTAssertEqual(classifyLaunchWindow(CGRect(x: 0, y: 494, width: 1470, height: 462), g), .ambiguous)
    }

    func testFixedSizeUtilityCountsAsSmall() {
        // Calculator-sized: it can never need the Dock's space.
        XCTAssertEqual(classifyLaunchWindow(CGRect(x: 600, y: 300, width: 230, height: 410), g), .small)
    }

    func testTinyWindowsAreIgnored() {
        XCTAssertNil(classifyLaunchWindow(CGRect(x: 600, y: 400, width: 120, height: 300), g))
        XCTAssertNil(classifyLaunchWindow(CGRect(x: 600, y: 400, width: 500, height: 80), g))
    }
}

final class ScoreTests: XCTestCase {
    func testUnknownAppStopsAfterOneSmallLaunch() {
        var s = AppScores()
        XCTAssertTrue(s.hidesLaunch("calc"))
        XCTAssertFalse(s.isKnownFilled("calc"))
        s.observe("calc", .small)
        XCTAssertEqual(s.score("calc"), -1)
        XCTAssertFalse(s.hidesLaunch("calc"))
    }

    func testKnownFilledAppToleratesTwoSmallLaunches() {
        var s = AppScores(["code": 2])
        s.observe("code", .small)
        XCTAssertTrue(s.isKnownFilled("code"))
        s.observe("code", .small)
        XCTAssertTrue(s.hidesLaunch("code"))
        XCTAssertFalse(s.isKnownFilled("code"))
        s.observe("code", .small)
        XCTAssertFalse(s.hidesLaunch("code"))
    }

    func testFilledRestoresFullTrust() {
        var s = AppScores(["xcode": -2])
        XCTAssertTrue(s.observe("xcode", .filled))
        XCTAssertEqual(s.score("xcode"), 2)
    }

    func testClampedAndAmbiguousIgnored() {
        var s = AppScores(["a": -2])
        XCTAssertFalse(s.observe("a", .small))
        XCTAssertEqual(s.score("a"), -2)
        XCTAssertFalse(s.observe("a", .ambiguous))
        XCTAssertFalse(s.observe("b", .ambiguous))
        XCTAssertNil(s.values["b"])
    }
}

final class HoldTests: XCTestCase {
    let t0 = Date(timeIntervalSince1970: 1000)

    func testOverlappingLaunchesKeepTheirOwnHolds() {
        var h = LaunchHolds()
        h.add("code", pid: 1, until: t0 + 10, kind: .launch)
        h.add("calc", pid: 2, until: t0 + 3.5, kind: .launch)
        h.end("calc")
        XCTAssertTrue(h.contains("code"))
        XCTAssertTrue(h.active(at: t0 + 5))
        XCTAssertEqual(h.nextDeadline, t0 + 10)
    }

    func testShortHoldDoesNotCutLongOne() {
        var h = LaunchHolds()
        h.add("code", pid: 1, until: t0 + 10, kind: .launch)
        h.add("calc", pid: 2, until: t0 + 3.5, kind: .launch)
        XCTAssertEqual(h.expire(at: t0 + 4), ["calc"])
        XCTAssertTrue(h.active(at: t0 + 4))
        XCTAssertEqual(h.expire(at: t0 + 10), ["code"])
        XCTAssertFalse(h.active(at: t0 + 10))
    }

    func testDockClickThenLaunchMerge() {
        var h = LaunchHolds()
        h.add("zen", pid: nil, until: t0 + 3.5, kind: .launch)      // Dock click, not running yet
        h.add("zen", pid: 42, until: t0 + 3.2, kind: .launch)       // willLaunch a moment later
        XCTAssertEqual(h.holds.count, 1)
        XCTAssertEqual(h.holds["zen"]?.pid, 42)
        XCTAssertEqual(h.holds["zen"]?.deadline, t0 + 3.5)          // later deadline kept
    }

    func testReopenUpgradedByLaunch() {
        var h = LaunchHolds()
        h.add("a", pid: 1, until: t0 + 1, kind: .reopen)
        h.add("a", pid: 1, until: t0 + 10, kind: .launch)
        XCTAssertEqual(h.holds["a"]?.kind, .launch)
    }

    func testShortenNeverExtends() {
        var h = LaunchHolds()
        h.add("a", pid: 1, until: t0 + 10, kind: .launch)
        h.shorten("a", to: t0 + 0.3)
        XCTAssertEqual(h.holds["a"]?.deadline, t0 + 0.3)
        h.shorten("a", to: t0 + 5)
        XCTAssertEqual(h.holds["a"]?.deadline, t0 + 0.3)
    }
}
