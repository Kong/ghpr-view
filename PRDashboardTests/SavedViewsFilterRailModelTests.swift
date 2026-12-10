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

    // MARK: - The glyph inside a number

    /// The table is the only place a symbol is chosen, so it is the only place a symbol can be
    /// wrong. Each built-in is named with the symbol the owner asked for; the fixed whole-list cell
    /// has none, and a view the app did not design gets the one shared glyph rather than a guess.
    func testEachBuiltInNumberCarriesItsOwnGlyph() {
        XCTAssertEqual(SavedViewsRail.badgeSymbol(for: BuiltinViews.authoredID), "bubble.left.fill")
        XCTAssertEqual(SavedViewsRail.badgeSymbol(for: BuiltinViews.reviewRequestedID), "checklist")
        XCTAssertEqual(SavedViewsRail.badgeSymbol(for: BuiltinViews.mentionsID), "at")
        XCTAssertEqual(SavedViewsRail.badgeSymbol(for: BuiltinViews.blockedID), "exclamationmark.octagon.fill")
        XCTAssertEqual(SavedViewsRail.badgeSymbol(for: BuiltinViews.readyID), "checkmark.circle.fill")
        XCTAssertEqual(SavedViewsRail.badgeSymbol(for: BuiltinViews.ciFailingID), "xmark.circle.fill")
        XCTAssertEqual(SavedViewsRail.badgeSymbol(for: BuiltinViews.unassignedID), "person.badge.clock")
        XCTAssertEqual(SavedViewsRail.badgeSymbol(for: BuiltinViews.draftsID), "clock.fill")
    }

    /// The whole-list cell counts everything and means nothing narrower, so it carries no glyph.
    /// Asserted as a nil, not as "some other symbol": an empty pill is the decision.
    func testTheWholeListCellCarriesNoGlyph() {
        XCTAssertNil(SavedViewsRail.badgeSymbol(for: PinnedSlots.allID))
    }

    /// A view the user made is not a rule the app designed, so it takes the shared glyph instead of
    /// borrowing one from a rule it resembles.
    func testAViewTheAppDidNotDesignSharesOneGlyph() {
        XCTAssertEqual(SavedViewsRail.badgeSymbol(for: "user-milestone-1"), "exclamationmark.triangle.fill")
        XCTAssertEqual(SavedViewsRail.badgeSymbol(for: "user-search-1"), "exclamationmark.triangle.fill")
        // The two must not drift into different symbols by accident.
        XCTAssertEqual(SavedViewsRail.badgeSymbol(for: "user-milestone-1"),
                       SavedViewsRail.badgeSymbol(for: "user-search-1"))
    }

    /// The cell carries what the table says, and only when it has a number to put it beside.
    func testACellCarriesTheGlyphOnlyBesideANumber() {
        let row = slots([BuiltinViews.blockedID])
        let laid = items(row, readings: [allID: reading(count: 4, hasSubFilter: false)])
        XCTAssertEqual(laid.count, 2)
        XCTAssertNil(laid[0].badgeSymbol, "The whole-list cell counts everything; it carries no glyph")
        XCTAssertEqual(laid[1].badgeSymbol, "exclamationmark.octagon.fill")
        XCTAssertNil(laid[1].countText, "No reading means no digits")
        XCTAssertFalse(laid[1].hasSubFilter, "And no number means nothing to click")
    }

}

/// The Settings page's two drop gestures, decided from the payload alone.
///
/// Both bugs these cover were payload bugs: a pool row that announced itself as `pool<id>`
/// (no separator) and a removal area that looked up the whole `bar:<id>` string in a slot
/// list of bare ids. Each test therefore asserts on the string the gesture actually carries
/// and on the decision that follows from it, not on a helper that could drift from both.
final class SettingsViewsDropTests: XCTestCase {
    func testAPoolRowNamesItsOriginTheWayTheRailReadsIt() {
        let payload = SettingsViewsDrop.poolPayload("builtin-authored")
        XCTAssertEqual(payload, "pool:builtin-authored",
            "A pool drag has to carry the separator the shared decoder splits on")
        XCTAssertEqual(SavedViewsRail.DragPayload.split(payload).origin, .pool,
            "Without the separator the preview cannot tell a pool drag from a bar cell")
        XCTAssertEqual(SavedViewsRail.DragPayload.split(payload).id, "builtin-authored")
    }

    func testDroppingACellFromTheBarUnpinsIt() {
        let payload = SavedViewsRail.DragPayload.encode("builtin-ready", from: .bar)
        XCTAssertEqual(SettingsViewsDrop.viewToUnpin(payload), "builtin-ready",
            "The removal area has to look up the decoded id, not the payload")
    }

    func testTheRemovalAreaIgnoresEveryOtherDrag() {
        XCTAssertNil(SettingsViewsDrop.viewToUnpin(SettingsViewsDrop.poolPayload("custom-1")),
            "Reordering a pool row is not a request to unpin it")
        XCTAssertNil(SettingsViewsDrop.viewToUnpin(SavedViewsRail.DragPayload.encode("label", from: .template)))
        XCTAssertNil(SettingsViewsDrop.viewToUnpin("builtin-ready"),
            "A bare id from somewhere else names no gesture")
        XCTAssertNil(SettingsViewsDrop.viewToUnpin(SavedViewsRail.DragPayload.encode("", from: .bar)),
            "An empty id must not resolve to slot zero")
    }

    func testOnlyAPoolRowMovesOnAPoolDrop() {
        XCTAssertEqual(SettingsViewsDrop.viewToMove(SettingsViewsDrop.poolPayload("custom-2")), "custom-2")
        XCTAssertNil(SettingsViewsDrop.viewToMove(SavedViewsRail.DragPayload.encode("custom-2", from: .bar)),
            "A cell dragged off the bar is not a reorder")
        XCTAssertNil(SettingsViewsDrop.viewToMove("custom-2"))
    }
}
