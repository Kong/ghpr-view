import XCTest
@testable import PRDashboard

/// When the rail cross-fades, and when it must not.
///
/// The rule is narrow on purpose: a transition is a Profile switch and nothing else, keyed on the
/// Profile id. The cases below pin each branch so a later change cannot quietly turn a Profile switch
/// into a width interpolation, or an in-Profile filter change into a remount that cuts the glass
/// slide short.
final class SavedViewsRailTransitionTests: XCTestCase {
    func testFirstDrawHasNothingToTransitionFrom() {
        XCTAssertEqual(
            SavedViewsRailTransitionPlanner.plan(fromProfileID: nil, toProfileID: "work", reduceMotion: false),
            .none
        )
    }

    func testSameProfileRedrawDoesNotRemount() {
        // A filter change inside one Profile: the rail must keep its identity so the glass slides.
        XCTAssertEqual(
            SavedViewsRailTransitionPlanner.plan(fromProfileID: "work", toProfileID: "work", reduceMotion: false),
            .none
        )
    }

    func testSwitchingProfileCrossDissolves() {
        XCTAssertEqual(
            SavedViewsRailTransitionPlanner.plan(fromProfileID: "work", toProfileID: "personal", reduceMotion: false),
            .crossDissolve
        )
    }

    func testReduceMotionSwitchesInstantly() {
        XCTAssertEqual(
            SavedViewsRailTransitionPlanner.plan(fromProfileID: "work", toProfileID: "personal", reduceMotion: true),
            .instant
        )
    }

    func testReduceMotionDoesNotChangeTheFirstDraw() {
        // The first draw is `.none` for the same reason with or without Reduce Motion: there is no
        // earlier arrangement, so Reduce Motion has nothing to switch off here.
        XCTAssertEqual(
            SavedViewsRailTransitionPlanner.plan(fromProfileID: nil, toProfileID: "work", reduceMotion: true),
            .none
        )
    }
}
