import XCTest
@testable import PRDashboard

#if DEBUG
/// Each mode says one thing, and `0of0` must say "known and empty" rather than "unknown".
///
/// The distinction is the whole point of the mode: if `0of0` were allowed to be unknown, a UI case
/// showing the empty state would pass whether the app knew there were no PRs or simply had not
/// looked, and the positive case for `-empty` would prove nothing.
@MainActor
final class SavedViewsFixtureModeTests: XCTestCase {

    private func answer(_ mode: SavedViewsFixtureMode) -> SavedViewEvaluation {
        let seed = mode.seed()
        return try! XCTUnwrap(seed.evaluations[SavedViewsFixtureMode.viewID])
    }

    func testZeroOfZeroIsKnownAndEmptyRatherThanUnknown() {
        let seed = SavedViewsFixtureMode.zeroOfZero.seed()
        let evaluation = try! XCTUnwrap(seed.evaluations[SavedViewsFixtureMode.viewID])

        XCTAssertEqual(seed.views.map(\.id), [SavedViewsFixtureMode.viewID])
        XCTAssertTrue(seed.views.allSatisfy { !$0.isHidden })
        XCTAssertTrue(seed.views.allSatisfy { $0.display.pinned })
        XCTAssertTrue(evaluation.membershipKnown, "0of0 must mean 'known to be empty', never 'not looked at'")
        let progress = try! XCTUnwrap(evaluation.progress, "0of0 carries a reading; an absent one is the unknown state")
        XCTAssertEqual(progress.mergedCount, 0)
        XCTAssertEqual(progress.openCount, 0)
        XCTAssertNil(progress.completion)
        XCTAssertNotNil(progress.fetchedAt)
        XCTAssertTrue(evaluation.prs.isEmpty)
    }

    func testTwoOfOneReportsTheShareOfTheKnownCounts() {
        let evaluation = answer(.twoOfOne)
        let progress = try! XCTUnwrap(evaluation.progress)

        XCTAssertTrue(evaluation.membershipKnown)
        XCTAssertEqual(progress.mergedCount, 2)
        XCTAssertEqual(progress.openCount, 1)
        XCTAssertEqual(progress.completion, 2.0 / 3.0)
        XCTAssertEqual(evaluation.prs.count, 3)
    }

    func testMembershipUnknownKeepsItsCounters() {
        let evaluation = answer(.membershipUnknown)

        XCTAssertFalse(evaluation.membershipKnown)
        let progress = try! XCTUnwrap(evaluation.progress, "unknown membership must not erase the counts that were read")
        XCTAssertEqual(progress.mergedCount, 2)
        XCTAssertEqual(progress.openCount, 1)
    }

    func testFilterRowsHasExactlyOneBlockingRow() {
        let rows = answer(.filterRows).prs

        XCTAssertEqual(rows.count, 3)
        XCTAssertEqual(rows.filter { $0.blockers.contains(where: \.isBlocking) }.count, 1)
    }

    /// The shared precondition is being **clickable**, and it is measured where the panel measures
    /// it: the switcher this seed produces must offer the view. That is decided by `isHidden` alone.
    ///
    /// Pinning is asserted too, for a different reason: it is reserved so a future case may assert the
    /// `Cmd`-number. It never decides whether the entry exists, so this cell does not claim it does.
    func testEveryModeAppearsInTheSwitcherAndIsPinnedForFutureShortcutCases() {
        for mode in [SavedViewsFixtureMode.zeroOfZero, .twoOfOne, .membershipUnknown, .filterRows] {
            let seed = mode.seed()
            let coordinator = SavedViewsUICoordinator(controller: SavedViewUIStateController(
                store: SavedViewUIStateStore(directory: FileManager.default.temporaryDirectory.appendingPathComponent("cb-mode-\(mode.rawValue)")),
                clock: { Date(timeIntervalSince1970: 1_700_000_000) }
            ))
            coordinator.update(
                views: seed.views,
                evaluation: SavedViewsEvaluation(
                    generatedAt: Date(timeIntervalSince1970: 1_700_000_000),
                    views: seed.views.compactMap { seed.evaluations[$0.id] }
                ),
                load: seed.load
            )

            let expected = mode == .filterRows
                ? [SavedViewsFixtureMode.viewID, BuiltinViews.mentionsID] : [SavedViewsFixtureMode.viewID]
            XCTAssertEqual(coordinator.switcherItems(on: .menuBar).map(\.viewID), expected, "\(mode.rawValue)")
            XCTAssertEqual(PinnedSlotsAdapter.slots(from: seed.views).pinnedViewIDs(), [SavedViewsFixtureMode.viewID])
            XCTAssertFalse(seed.views[0].isHidden, "\(mode.rawValue)")
            XCTAssertTrue(seed.views[0].display.pinned, "\(mode.rawValue)")
        }
    }

    /// The decision is testable because it returns; only the trap is not covered.
    func testOnlyTheFourNamesAreAccepted() {
        for raw in ["0of0", "2of1", "membershipUnknown", "filterRows"] {
            XCTAssertNotNil(SavedViewsFixtureMode.mode(for: raw), raw)
        }
        XCTAssertEqual(SavedViewsFixtureMode.mode(for: "0of0")?.rawValue, "0of0")
        XCTAssertNil(SavedViewsFixtureMode.mode(for: "0of0x"), "a misspelling must not become a fifth mode")
        XCTAssertNil(SavedViewsFixtureMode.mode(for: ""), "nothing asked for is not an error")
        XCTAssertNil(SavedViewsFixtureMode.mode(for: nil))
    }
}
#endif
