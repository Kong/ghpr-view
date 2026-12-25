import XCTest
@testable import PRDashboard

/// The per-view pin order: the one thing the app's existing `Set<String>` pins cannot express.
final class SavedViewPinOrderTests: XCTestCase {

    private func ref(_ number: Int, repository: String = "k/sampleorg") -> SavedViewRowRef {
        SavedViewRowRef(repository: repository, number: number)
    }

    // MARK: - Pin and unpin

    func testPinningAppendsInTheOrderTheUserPinned() {
        var order = SavedViewPinOrder()
        order.pin(ref(3))
        order.pin(ref(1))
        order.pin(ref(2))

        XCTAssertEqual(order.pinned, [ref(3), ref(1), ref(2)])
        XCTAssertEqual(order.count, 3)
        XCTAssertEqual(order.index(of: ref(1)), 1)
    }

    func testPinningTwiceKeepsTheEarlierPlacementInsteadOfMovingTheRow() {
        var order = SavedViewPinOrder(pinned: [ref(1), ref(2)])

        order.pin(ref(1))

        XCTAssertEqual(order.pinned, [ref(1), ref(2)])
    }

    func testAPinCanBePlacedAtAPositionAndIsClampedIntoRange() {
        var order = SavedViewPinOrder(pinned: [ref(1), ref(2), ref(3)])

        order.pin(ref(9), at: 1)
        order.pin(ref(10), at: 99)

        XCTAssertEqual(order.pinned, [ref(1), ref(9), ref(2), ref(3), ref(10)])
    }

    func testUnpinningRemovesOnlyThatRow() {
        var order = SavedViewPinOrder(pinned: [ref(1), ref(2), ref(3)])

        order.unpin(ref(2))

        XCTAssertEqual(order.pinned, [ref(1), ref(3)])
        XCTAssertFalse(order.contains(ref(2)))
    }

    func testUnpinningSomethingNotPinnedChangesNothing() {
        var order = SavedViewPinOrder(pinned: [ref(1)])

        order.unpin(ref(7))

        XCTAssertEqual(order.pinned, [ref(1)])
    }

    func testAnEmptyOrderIsNotStored() {
        XCTAssertTrue(SavedViewPinOrder().isEmpty)
        XCTAssertFalse(SavedViewPinOrder(pinned: [ref(1)]).isEmpty)
    }

    func testDuplicateRowsInTheGivenListAreCollapsed() {
        let order = SavedViewPinOrder(pinned: [ref(1), ref(1), ref(2)])

        XCTAssertEqual(order.pinned, [ref(1), ref(2)])
    }

    // MARK: - Reorder

    func testMovingARowReordersRatherThanInserts() {
        var order = SavedViewPinOrder(pinned: [ref(1), ref(2), ref(3)])

        order.move(ref(1), to: 2)

        XCTAssertEqual(order.pinned, [ref(2), ref(3), ref(1)])
    }

    func testMovingANonPinnedRowIsIgnored() {
        var order = SavedViewPinOrder(pinned: [ref(1)])

        order.move(ref(5), to: 0)

        XCTAssertEqual(order.pinned, [ref(1)])
    }

    func testMovingPastTheEndClampsToTheEnd() {
        var order = SavedViewPinOrder(pinned: [ref(1), ref(2), ref(3)])

        order.move(ref(1), to: 99)

        XCTAssertEqual(order.pinned, [ref(2), ref(3), ref(1)])
    }

    // MARK: - Display arrangement

    func testPinnedRowsComeFirstInStoredOrderAndTheRestKeepTheGivenOrder() {
        let order = SavedViewPinOrder(pinned: [ref(3), ref(1)])

        let arrangement = order.ordered([ref(1), ref(2), ref(3), ref(4)])

        XCTAssertEqual(arrangement.pinned, [ref(3), ref(1)])
        XCTAssertEqual(arrangement.unpinned, [ref(2), ref(4)])
        XCTAssertEqual(arrangement.allRows, [ref(3), ref(1), ref(2), ref(4)])
        XCTAssertTrue(arrangement.absentPinned.isEmpty)
    }

    func testAPinMissingFromThisRoundKeepsItsPlaceAndIsReportedRatherThanDropped() {
        let order = SavedViewPinOrder(pinned: [ref(7), ref(1)])

        let arrangement = order.ordered([ref(1), ref(2)])

        XCTAssertEqual(arrangement.pinned, [ref(1)])
        XCTAssertEqual(arrangement.unpinned, [ref(2)])
        // Reported, so the surface can say one pinned PR is not in this view right now…
        XCTAssertEqual(arrangement.absentPinned, [ref(7)])
        // …and the stored order still holds it, so the pin is not silently lost.
        XCTAssertEqual(order.pinned, [ref(7), ref(1)])
    }

    func testTheSameRowsAlwaysProduceTheSameArrangement() {
        let order = SavedViewPinOrder(pinned: [ref(2)])
        let refs = [ref(1), ref(2), ref(3)]

        XCTAssertEqual(order.ordered(refs), order.ordered(refs))
        XCTAssertEqual(order.ordered(refs).pinned, [ref(2)])
    }

    func testDuplicateRowsInTheGivenListAppearOnce() {
        let arrangement = SavedViewPinOrder(pinned: [ref(1)]).ordered([ref(1), ref(1), ref(2), ref(2)])

        XCTAssertEqual(arrangement.allRows, [ref(1), ref(2)])
    }

    func testAnEmptyOrderLeavesTheGivenOrderAlone() {
        let arrangement = SavedViewPinOrder().ordered([ref(2), ref(1)])

        XCTAssertTrue(arrangement.pinned.isEmpty)
        XCTAssertEqual(arrangement.unpinned, [ref(2), ref(1)])
    }

    // MARK: - Pruning

    func testPruningDropsOnlyTheRowsTheCallerSaysAreGone() {
        var order = SavedViewPinOrder(pinned: [ref(1), ref(2), ref(3)])

        order.prune(keeping: [ref(1), ref(3)])

        XCTAssertEqual(order.pinned, [ref(1), ref(3)])
    }

    // MARK: - Persistence

    func testTheOrderSurvivesACodableRoundTrip() throws {
        let order = SavedViewPinOrder(pinned: [ref(3), ref(1)])

        let data = try JSONEncoder().encode(order)
        let decoded = try JSONDecoder().decode(SavedViewPinOrder.self, from: data)

        XCTAssertEqual(decoded, order)
    }
}

// MARK: - Dropping a view on a slot (insert before, never overwrite while there is room)

final class PinnedSlotsDropTests: XCTestCase {
    private func slots(_ pinned: [String]) -> PinnedSlots {
        PinnedSlots(pinning: pinned, fixed: PinnedSlots.allID, resolving: { _ in true })
    }

    private func bar(_ slots: PinnedSlots) -> [String] { slots.pinnedViewIDs() }

    /// The case the owner hit by hand: dragging slot 3 onto slot 2 must put it before, and the view
    /// that was there shifts back — nobody leaves the bar.
    func testMovingWithinAFullBarInsertsBeforeAndKeepsEveryView() {
        let before = slots(["a", "b", "c"])
        let after = before.dropping("c", on: 2, fromPool: false)

        XCTAssertEqual(before.dropEffect(of: "c", on: 2, fromPool: false), .moves)
        XCTAssertEqual(bar(after), ["a", "c", "b"])
        XCTAssertEqual(Set(bar(after)), Set(["a", "b", "c"]), "a reorder must not drop a view")
    }

    /// A full bar only lets something from the pool take a slot, and the view that held it leaves.
    func testDroppingFromThePoolOnAFullBarReplacesThatSlot() {
        let before = slots(["a", "b", "c"])
        let after = before.dropping("d", on: 2, fromPool: true)

        XCTAssertEqual(before.dropEffect(of: "d", on: 2, fromPool: true), .replaces)
        XCTAssertEqual(bar(after), ["a", "d", "c"])
        XCTAssertFalse(bar(after).contains("b"), "the replaced view leaves the bar, not the list")
    }

    /// With room in the bar, something from the pool takes the slot and the rest shift along.
    func testDroppingFromThePoolWithRoomInsertsAndShiftsTheRest() {
        let before = slots(["a", "b"])
        let after = before.dropping("d", on: 2, fromPool: true)

        XCTAssertEqual(before.dropEffect(of: "d", on: 2, fromPool: true), .inserts)
        XCTAssertEqual(bar(after), ["a", "d", "b"])
    }

    /// The fixed cell is not a target, and dropping a view on itself changes nothing.
    func testTheFixedSlotAndTheSameSlotAreNotDrops() {
        let before = slots(["a", "b"])

        XCTAssertEqual(before.dropEffect(of: "b", on: 0, fromPool: false), .none)
        XCTAssertEqual(before.dropEffect(of: "b", on: 2, fromPool: false), .none)
        XCTAssertEqual(before.dropping("b", on: 0, fromPool: false), before)
        XCTAssertEqual(before.dropping("b", on: 2, fromPool: false), before)
    }

    /// A full bar that is reordered keeps three views wherever the drop lands, including the last
    /// slot: this is the boundary that "insert before" gets wrong if it truncates instead of packing.
    /// Dropping a on c inserts a *before* c, so the order is b, a, c — not "a goes last".
    func testReorderingInsideAFullBarNeverTruncatesTheLastSlot() {
        let before = slots(["a", "b", "c"])
        let after = before.dropping("a", on: 3, fromPool: false)

        XCTAssertEqual(bar(after), ["b", "a", "c"])
        XCTAssertEqual(bar(after).count, 3)
    }

    /// A drag that started in the bar but whose view was removed meanwhile must do nothing: the old
    /// path would insert it and then cut the last view off a full bar.
    func testADragFromTheBarForAViewThatIsGoneIsNotADrop() {
        let before = slots(["a", "b", "c"])

        XCTAssertNil(before.slot(of: "gone"))
        XCTAssertEqual(before.dropEffect(of: "gone", on: 2, fromPool: false), .none)
        XCTAssertEqual(before.dropping("gone", on: 2, fromPool: false), before)
    }

    /// A pinned view dragged out of the pool is a move, not a second copy: it must not push anyone.
    func testAPinnedViewDraggedFromThePoolMovesInsteadOfReplacing() {
        let before = slots(["a", "b", "c"])
        let after = before.dropping("c", on: 2, fromPool: true)

        XCTAssertEqual(before.dropEffect(of: "c", on: 2, fromPool: true), .moves)
        XCTAssertEqual(bar(after), ["a", "c", "b"])
        XCTAssertEqual(bar(after).count, 3, "a move never makes room by dropping someone")
    }
}
