import XCTest
@testable import PRDashboard

/// The row the menu bar and Settings' preview both draw: which cells exist, and what each one
/// is allowed to show.
final class SavedViewsFilterRailModelTests: XCTestCase {
    private let allID = PinnedSlots.allID

    private func slots(_ pinned: [String], unresolvable: Set<String> = []) -> PinnedSlots {
        PinnedSlots(pinning: pinned, fixed: allID, resolving: { !unresolvable.contains($0) })
    }

    private func reading(
        count: Int?,
        coverage: SlotReading.Coverage = .known,
        hasSubFilter: Bool = true
    ) -> SlotReading {
        SlotReading(
            count: count,
            coverage: coverage,
            countedIdentities: [],
            filterIdentities: [],
            hasSubFilter: hasSubFilter
        )
    }

    private func items(
        _ slots: PinnedSlots,
        isPreview: Bool = false,
        readings: [String: SlotReading] = [:],
        subFilterOn: Set<String> = []
    ) -> [SavedViewsRailItem] {
        SavedViewsRail.items(
            slots: slots,
            isPreview: isPreview,
            title: { $0 },
            reading: { readings[$0] },
            isSubFilterOn: { subFilterOn.contains($0) }
        )
    }

    /// The fixed cell is the list itself: no number to click, whatever a reading for that id says.
    func testFixedCellNeverOffersASubFilter() {
        let rail = items(
            slots(["my-prs"]),
            readings: [allID: reading(count: 42, hasSubFilter: true)]
        )

        XCTAssertEqual(rail.first?.kind, .all)
        XCTAssertEqual(rail.first?.id, allID)
        XCTAssertEqual(rail.first?.count, 42, "the fixed cell may still show the round's total")
        XCTAssertFalse(rail.first?.hasSubFilter == true, "All has no sub-filter to click")
        XCTAssertFalse(rail.first?.isSubFilterOn == true)
    }

    /// A cell whose round did not answer shows no number and offers no hit area — zero is a
    /// different answer and is drawn as `0`.
    func testUnknownNumberIsAbsentAndZeroIsDrawn() {
        let rail = items(
            slots(["zero", "unasked", "incomplete"]),
            readings: [
                "zero": reading(count: 0),
                "incomplete": reading(count: nil, coverage: .incomplete),
            ]
        )

        let zero = rail.first { $0.id == "zero" }
        XCTAssertEqual(zero?.count, 0)
        XCTAssertEqual(zero?.countText, "0")
        XCTAssertTrue(zero?.hasSubFilter == true, "a known zero still has rows behind it to filter")

        let unasked = rail.first { $0.id == "unasked" }
        XCTAssertNil(unasked?.count)
        XCTAssertNil(unasked?.countText)
        XCTAssertFalse(unasked?.hasSubFilter == true)

        let incomplete = rail.first { $0.id == "incomplete" }
        XCTAssertNil(incomplete?.count)
        XCTAssertNil(incomplete?.countText, "a number cannot exist without a count")
        XCTAssertFalse(incomplete?.hasSubFilter == true)
    }

    /// A pinned view this build cannot resolve keeps its place; drawing it as empty would invite
    /// a drag that silently replaces a choice the user still has.
    func testUnresolvableViewKeepsItsSlotWithoutANumber() {
        let rail = items(
            slots(["gone"], unresolvable: ["gone"]),
            readings: ["gone": reading(count: 7)]
        )

        let cell = rail.first { $0.id == "gone" }
        XCTAssertEqual(cell?.kind, .unresolvable)
        XCTAssertEqual(cell?.title, "gone", "the id is a better label than a blank cell")
        XCTAssertNil(cell?.count)
        XCTAssertFalse(cell?.hasSubFilter == true)
        XCTAssertEqual(cell?.canReceiveDrop, false, "an unresolvable cell must not swallow a drag")
    }

    /// The preview keeps the free slots so they can be dropped on; the real bar omits them,
    /// because a cell that cannot be clicked is just a hole.
    func testPreviewKeepsEmptySlotsAndTheBarOmitsThem() {
        let slots = self.slots(["my-prs"])

        let bar = items(slots)
        let preview = items(slots, isPreview: true)

        XCTAssertEqual(bar.map(\.id), [allID, "my-prs"])
        XCTAssertEqual(preview.map(\.id), [allID, "my-prs", "empty:2", "empty:3"])
        XCTAssertEqual(preview.filter { $0.kind == .empty }.count, 2)
        XCTAssertFalse(bar.contains { $0.kind == .empty })
        XCTAssertTrue(preview.allSatisfy { $0.kind == .empty || $0.isSelectable })
        XCTAssertEqual(preview.filter { $0.kind == .empty }.map(\.canReceiveDrop), [true, true])
    }

    /// The digit goes through the one shared 99+ formatter, so the bar and the status badge cannot
    /// disagree about what a large number looks like.
    func testCountTextUsesTheSharedFormatter() {
        let rail = items(slots(["big"]), readings: ["big": reading(count: 1234)])
        XCTAssertEqual(rail.first { $0.id == "big" }?.countText, badgeCountText(1234))
        XCTAssertEqual(rail.first { $0.id == "big" }?.countText, "99+")
    }

    /// An active sub-filter is reported for the cell it belongs to, and only when the cell can
    /// actually be filtered.
    func testSubFilterOnFollowsTheCellThatHasOne() {
        let rail = items(
            slots(["reviews"]),
            readings: ["reviews": reading(count: 5)],
            subFilterOn: ["reviews"]
        )

        XCTAssertTrue(rail.first { $0.id == "reviews" }?.isSubFilterOn == true)

        let noNumber = items(
            slots(["reviews"]),
            readings: ["reviews": reading(count: nil, coverage: .incomplete)],
            subFilterOn: ["reviews"]
        )
        XCTAssertFalse(noNumber.first { $0.id == "reviews" }?.isSubFilterOn == true,
                       "with no number shown there is nothing to mark as filtered")
    }

    /// The payload carries where the drag started. A missing prefix means "we do not know", not
    /// "treat it as new": guessing there is what would drop a view out of a full bar.
    func testTheDragPayloadKeepsItsOriginAndToleratesABareID() {
        XCTAssertEqual(SavedViewsRail.DragPayload.encode("abc", from: .pool), "pool:abc")
        let pooled = SavedViewsRail.DragPayload.split("pool:abc")
        XCTAssertEqual(pooled.origin, .pool)
        XCTAssertEqual(pooled.id, "abc")

        let unknown = SavedViewsRail.DragPayload.split("abc")
        XCTAssertNil(unknown.origin)
        XCTAssertEqual(unknown.id, "abc", "a bare id keeps its whole text")
    }

    /// A template's own id already contains the prefix, so splitting must not eat a second one.
    func testATemplatePayloadIsNotMistakenForAView() {
        let template = SavedViewsRail.DragPayload.split("template:label")
        XCTAssertEqual(template.origin, .template)
        XCTAssertEqual(template.id, "label")

        let encoded = SavedViewsRail.DragPayload.encode("builtin-authored", from: .bar)
        XCTAssertEqual(encoded, "bar:builtin-authored")
        XCTAssertEqual(SavedViewsRail.DragPayload.split(encoded).id, "builtin-authored")
    }
}
