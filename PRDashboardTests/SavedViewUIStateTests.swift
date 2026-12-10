import XCTest
@testable import PRDashboard

/// The shared document both surfaces read: selection, filters, pins, anchors and the view catalog.
final class SavedViewUIStateTests: XCTestCase {

    // MARK: - Fixtures

    private func catalog(
        _ entries: [(id: String, pinned: Bool, hidden: Bool)]
    ) -> [SavedViewListItem] {
        entries.enumerated().map { index, entry in
            SavedViewListItem(id: entry.id, order: index, isPinned: entry.pinned, isHidden: entry.hidden)
        }
    }

    private let threeViews = [
        ("alpha", false, false),
        ("beta", true, false),
        ("gamma", false, true),
    ]

    // MARK: - Selection is per surface

    func testEachSurfaceKeepsItsOwnSelectionWhileFiltersStayShared() {
        var state = SavedViewUIState()
        state.select("alpha", on: .menuBar)
        state.select("beta", on: .workspace)
        state.setFilter(SavedViewQuickFilter(text: "ci"), for: "alpha")

        // Glancing at the popover must not move the workspace.
        XCTAssertEqual(state.selectedViewID(on: .menuBar), "alpha")
        XCTAssertEqual(state.selectedViewID(on: .workspace), "beta")
        // …and the same view carries one filter into both surfaces.
        XCTAssertEqual(state.filter(for: "alpha").text, "ci")
        XCTAssertEqual(state.filter(for: "beta"), SavedViewQuickFilter())
    }

    func testSelectingNilClearsOnlyThatSurface() {
        var state = SavedViewUIState()
        state.select("alpha", on: .menuBar)
        state.select("alpha", on: .workspace)

        state.select(nil, on: .menuBar)

        XCTAssertNil(state.selectedViewID(on: .menuBar))
        XCTAssertEqual(state.selectedViewID(on: .workspace), "alpha")
    }

    // MARK: - Resolution and fallback

    func testAValidSelectionResolvesToItselfWithNoFallback() {
        var state = SavedViewUIState()
        state.select("beta", on: .menuBar)

        let selection = state.selection(on: .menuBar, available: catalog(threeViews))

        XCTAssertEqual(selection.storedViewID, "beta")
        XCTAssertEqual(selection.viewID, "beta")
        XCTAssertNil(selection.fallback)
        XCTAssertFalse(selection.didFallBack)
    }

    func testAMissingSelectionFallsBackToTheFirstVisiblePinnedViewAndKeepsTheStoredID() {
        var state = SavedViewUIState()
        state.select("deleted-in-settings", on: .menuBar)

        let selection = state.selection(on: .menuBar, available: catalog(threeViews))

        // `beta` is pinned; `alpha` comes first but is not pinned.
        XCTAssertEqual(selection.viewID, "beta")
        XCTAssertEqual(selection.storedViewID, "deleted-in-settings")
        XCTAssertEqual(selection.fallback, .selectedViewMissing("deleted-in-settings"))
        // The stored id is untouched, so the view comes back when it reappears.
        XCTAssertEqual(state.selectedViewID(on: .menuBar), "deleted-in-settings")
    }

    func testAMissingSelectionFallsBackToTheFirstVisibleViewWhenNoneIsPinned() {
        var state = SavedViewUIState()
        state.select("gone", on: .workspace)

        let selection = state.selection(
            on: .workspace,
            available: catalog([("alpha", false, false), ("beta", false, false)])
        )

        XCTAssertEqual(selection.viewID, "alpha")
        XCTAssertEqual(selection.fallback, .selectedViewMissing("gone"))
    }

    func testAHiddenViewIsNotAValidTargetButItsStateSurvives() {
        var state = SavedViewUIState()
        state.select("gamma", on: .menuBar)
        state.setFilter(SavedViewQuickFilter(onlyBlocking: true), for: "gamma")

        let selection = state.selection(on: .menuBar, available: catalog(threeViews))

        XCTAssertEqual(selection.viewID, "beta")
        XCTAssertEqual(selection.fallback, .selectedViewMissing("gamma"))
        XCTAssertTrue(state.filter(for: "gamma").onlyBlocking)
    }

    func testNothingSelectedReportsItRatherThanPretendingAChoiceWasMade() {
        let selection = SavedViewUIState().selection(on: .menuBar, available: catalog(threeViews))

        XCTAssertNil(selection.storedViewID)
        XCTAssertEqual(selection.viewID, "beta")
        XCTAssertEqual(selection.fallback, .nothingSelected)
    }

    func testAnEmptyCatalogSelectsNothingInsteadOfAnEmptyView() {
        var state = SavedViewUIState()
        state.select("alpha", on: .menuBar)

        let selection = state.selection(on: .menuBar, available: [])

        XCTAssertNil(selection.viewID)
        XCTAssertEqual(selection.fallback, .selectedViewMissing("alpha"))
    }

    func testACatalogOfOnlyHiddenViewsSelectsNothing() {
        let selection = SavedViewUIState().selection(
            on: .menuBar,
            available: catalog([("gamma", true, true)])
        )

        XCTAssertNil(selection.viewID)
    }

    // MARK: - Filters

    func testStoringAnEmptyFilterRemovesTheEntrySoUnusedViewsDoNotAccumulateKeys() {
        var state = SavedViewUIState()
        state.setFilter(SavedViewQuickFilter(text: "x"), for: "alpha")
        XCTAssertEqual(state.filterByView.count, 1)

        state.setFilter(SavedViewQuickFilter(text: "   "), for: "alpha")

        XCTAssertTrue(state.filterByView.isEmpty)
        XCTAssertEqual(state.filter(for: "alpha"), SavedViewQuickFilter())
    }

    // MARK: - Pruning

    func testPruningDropsDeletedViewsAndKeepsEverythingElse() {
        var state = SavedViewUIState()
        state.setFilter(SavedViewQuickFilter(text: "a"), for: "alpha")
        state.setFilter(SavedViewQuickFilter(text: "b"), for: "beta")
        state.setScrollAnchor(SavedViewRowRef(repository: "k/kong", number: 1), for: "alpha")
        state.setPinOrder(SavedViewPinOrder(pinned: [SavedViewRowRef(repository: "k/kong", number: 2)]), for: "beta")

        state.pruneViewsDeletedFromCatalog(keeping: ["alpha"])

        XCTAssertEqual(state.filter(for: "alpha").text, "a")
        XCTAssertEqual(state.scrollAnchor(for: "alpha"), SavedViewRowRef(repository: "k/kong", number: 1))
        XCTAssertEqual(state.filter(for: "beta"), SavedViewQuickFilter())
        XCTAssertTrue(state.pinOrder(for: "beta").isEmpty)
    }

    func testPruningKeepsAHiddenViewsSelectionSoItReturnsWhenUnhidden() {
        var state = SavedViewUIState()
        state.select("gamma", on: .menuBar)

        // A hidden view is still in the catalog: pruning must not touch it.
        state.pruneViewsDeletedFromCatalog(keeping: ["alpha", "beta", "gamma"])

        XCTAssertEqual(state.selectedViewID(on: .menuBar), "gamma")
    }

    // MARK: - Shortcuts

    func testOnlyPinnedVisibleViewsTakeAKeyAndDoSoInCatalogOrder() {
        // Interleaved on purpose: `view1` and `view3` are unpinned, `view2` is hidden, `view11` is
        // pinned but past the cap.
        let entries: [(id: String, pinned: Bool, hidden: Bool)] = [
            ("view0", true, false),
            ("view1", false, false),
            ("view2", true, true),
            ("view3", false, false),
            ("view4", true, false),
            ("view5", true, false),
            ("view6", true, false),
            ("view7", true, false),
            ("view8", true, false),
            ("view9", true, false),
            ("view10", true, false),
            ("view11", true, false),
        ]

        let shortcuts = SavedViewShortcuts.targets(for: catalog(entries))

        XCTAssertEqual(
            shortcuts,
            [
                SavedViewShortcut(index: 1, viewID: "view0"),
                SavedViewShortcut(index: 2, viewID: "view4"),
                SavedViewShortcut(index: 3, viewID: "view5"),
                SavedViewShortcut(index: 4, viewID: "view6"),
                SavedViewShortcut(index: 5, viewID: "view7"),
                SavedViewShortcut(index: 6, viewID: "view8"),
                SavedViewShortcut(index: 7, viewID: "view9"),
                SavedViewShortcut(index: 8, viewID: "view10"),
                SavedViewShortcut(index: 9, viewID: "view11"),
            ]
        )
    }

    func testAnUnpinnedViewTakesNoShortcutEvenWhenItIsTheOnlyOne() {
        let entries: [(id: String, pinned: Bool, hidden: Bool)] = [("alpha", false, false), ("beta", true, false)]

        XCTAssertEqual(
            SavedViewShortcuts.targets(for: catalog(entries)),
            [SavedViewShortcut(index: 1, viewID: "beta")]
        )
    }

    func testFewerThanNinePinnedViewsProduceFewerShortcutsRatherThanGaps() {
        let entries: [(id: String, pinned: Bool, hidden: Bool)] = [
            ("alpha", true, false),
            ("beta", false, false),
            ("gamma", true, false),
        ]

        XCTAssertEqual(
            SavedViewShortcuts.targets(for: catalog(entries)),
            [SavedViewShortcut(index: 1, viewID: "alpha"), SavedViewShortcut(index: 2, viewID: "gamma")]
        )
    }

    func testShortcutsAreEmptyWhenEveryPinnedViewIsHidden() {
        let entries: [(id: String, pinned: Bool, hidden: Bool)] = [("gamma", true, true), ("delta", false, false)]

        XCTAssertTrue(SavedViewShortcuts.targets(for: catalog(entries)).isEmpty)
    }

    func testShortcutLookupIgnoresKeysOutsideOneThroughNineAndUnboundKeys() {
        let items = catalog([("alpha", true, false), ("beta", true, false)])

        XCTAssertEqual(SavedViewShortcuts.viewID(for: 2, in: items), "beta")
        XCTAssertNil(SavedViewShortcuts.viewID(for: 0, in: items))
        XCTAssertNil(SavedViewShortcuts.viewID(for: 10, in: items))
        // Three keys exist as keys, but `beta` is the last bound view, so 3 is unbound.
        XCTAssertNil(SavedViewShortcuts.viewID(for: 3, in: items))
    }

    func testTheCatalogAdapterReadsTheViewsJSONFieldsItClaimsTo() {
        let definition = SavedViewDefinition(
            id: "alpha",
            name: "Alpha",
            kind: .search,
            display: ViewDisplay(pinned: true),
            isHidden: true
        )

        let items = SavedViewListItem.catalog([definition])

        XCTAssertEqual(items.map(\.id), ["alpha"])
        XCTAssertEqual(items.first?.order, 0)
        XCTAssertEqual(items.first?.isPinned, true)
        XCTAssertEqual(items.first?.isHidden, true)
    }

    // MARK: - Round trip

    func testTheDocumentRoundTripsThroughJSON() throws {
        var state = SavedViewUIState()
        state.select("alpha", on: .menuBar)
        state.select("beta", on: .workspace)
        state.setFilter(
            SavedViewQuickFilter(text: "ci", stages: ["ready"], actors: ["me"], onlyBlocking: true, includeMerged: false),
            for: "alpha"
        )
        state.setPinOrder(
            SavedViewPinOrder(pinned: [
                SavedViewRowRef(repository: "k/kong", number: 12),
                SavedViewRowRef(repository: "k/kong", number: 3),
            ]),
            for: "alpha"
        )
        state.setScrollAnchor(SavedViewRowRef(repository: "k/kong", number: 3), for: "alpha")

        let data = try JSONEncoder().encode(state)
        let decoded = try JSONDecoder().decode(SavedViewUIState.self, from: data)

        XCTAssertEqual(decoded, state)
    }

    func testAnUnknownSurfaceKeyIsIgnoredRatherThanFailingTheWholeDocument() throws {
        let json = """
        {"version":1,"selectedBySurface":{"menuBar":"alpha","carPlay":"beta"}}
        """
        let state = try JSONDecoder().decode(SavedViewUIState.self, from: Data(json.utf8))

        XCTAssertEqual(state.selectedViewID(on: .menuBar), "alpha")
        XCTAssertEqual(state.selectedBySurface.count, 1)
    }

    func testAnEmptyDocumentDecodesToDefaults() throws {
        let state = try JSONDecoder().decode(SavedViewUIState.self, from: Data("{}".utf8))

        XCTAssertEqual(state, SavedViewUIState())
        XCTAssertEqual(state.version, SavedViewUIState.currentVersion)
    }

    // MARK: - Row references

    func testARowReferenceParsesTheIdentifierFormUsedByAnchorsAndPins() {
        XCTAssertEqual(SavedViewRowRef(identifier: "kong/kong#123"), SavedViewRowRef(repository: "kong/kong", number: 123))
        XCTAssertEqual(SavedViewRowRef(repository: "kong/kong", number: 123).identifier, "kong/kong#123")
        XCTAssertNil(SavedViewRowRef(identifier: "kong/kong"))
        XCTAssertNil(SavedViewRowRef(identifier: "kong/kong#0"))
        XCTAssertNil(SavedViewRowRef(identifier: "#12"))
        XCTAssertNil(SavedViewRowRef(identifier: "kong/kong#abc"))
    }

    func testRowReferencesSortByRepositoryThenNumerically() {
        let refs = [
            SavedViewRowRef(repository: "b/b", number: 10),
            SavedViewRowRef(repository: "a/a", number: 10),
            SavedViewRowRef(repository: "a/a", number: 9),
        ]

        XCTAssertEqual(refs.sorted().map(\.identifier), ["a/a#9", "a/a#10", "b/b#10"])
    }
}
