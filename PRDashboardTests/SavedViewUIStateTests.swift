import XCTest
@testable import PRDashboard

/// The shared document both surfaces read: selection, filters, pins, anchors and the view catalog.
final class SavedViewUIStateTests: XCTestCase {

    private let profile = SavedViewUIState.defaultProfileID

    // MARK: - Fixtures

    private func catalog(
        _ entries: [(id: String, pinned: Bool, hidden: Bool)]
    ) -> [SavedViewListItem] {
        entries.enumerated().map { index, entry in
            SavedViewListItem(id: entry.id, order: index, isPinned: entry.pinned, isHidden: entry.hidden)
        }
    }

    /// Entries stored for the default profile; a missing profile reads as empty, so the count is
    /// nil-tolerant rather than defaulting the dictionary to nothing.
    private func filterCount(_ state: SavedViewUIState) -> Int {
        state.filterByProfile[profile]?.count ?? 0
    }

    private let threeViews = [
        ("alpha", false, false),
        ("beta", true, false),
        ("gamma", false, true),
    ]

    // MARK: - Selection is per surface

    func testEachSurfaceKeepsItsOwnSelectionWhileFiltersStayShared() {
        var state = SavedViewUIState()
        state.select("alpha", on: .menuBar, for: profile)
        state.select("beta", on: .workspace, for: profile)
        state.setFilter(SavedViewQuickFilter(text: "ci"), for: "alpha", in: profile)

        // Glancing at the popover must not move the workspace.
        XCTAssertEqual(state.selectedViewID(for: profile, on: .menuBar), "alpha")
        XCTAssertEqual(state.selectedViewID(for: profile, on: .workspace), "beta")
        // …and the same view carries one filter into both surfaces.
        XCTAssertEqual(state.filter(for: "alpha", in: profile).text, "ci")
        XCTAssertEqual(state.filter(for: "beta", in: profile), SavedViewQuickFilter())
    }

    func testSelectingNilClearsOnlyThatSurface() {
        var state = SavedViewUIState()
        state.select("alpha", on: .menuBar, for: profile)
        state.select("alpha", on: .workspace, for: profile)

        state.select(nil, on: .menuBar, for: profile)

        XCTAssertNil(state.selectedViewID(for: profile, on: .menuBar))
        XCTAssertEqual(state.selectedViewID(for: profile, on: .workspace), "alpha")
    }

    // MARK: - Resolution and fallback

    func testAValidSelectionResolvesToItselfWithNoFallback() {
        var state = SavedViewUIState()
        state.select("beta", on: .menuBar, for: profile)

        let selection = state.selection(
            for: profile,
            on: .menuBar,
            available: catalog(threeViews))

        XCTAssertEqual(selection.storedViewID, "beta")
        XCTAssertEqual(selection.viewID, "beta")
        XCTAssertNil(selection.fallback)
        XCTAssertFalse(selection.didFallBack)
    }

    func testAMissingSelectionFallsBackToTheFirstVisiblePinnedViewAndKeepsTheStoredID() {
        var state = SavedViewUIState()
        state.select("deleted-in-settings", on: .menuBar, for: profile)

        let selection = state.selection(
            for: profile,
            on: .menuBar,
            available: catalog(threeViews))

        // `beta` is pinned; `alpha` comes first but is not pinned.
        XCTAssertEqual(selection.viewID, "beta")
        XCTAssertEqual(selection.storedViewID, "deleted-in-settings")
        XCTAssertEqual(selection.fallback, .selectedViewMissing("deleted-in-settings"))
        // The stored id is untouched, so the view comes back when it reappears.
        XCTAssertEqual(state.selectedViewID(for: profile, on: .menuBar), "deleted-in-settings")
    }

    func testAMissingSelectionFallsBackToTheFirstVisibleViewWhenNoneIsPinned() {
        var state = SavedViewUIState()
        state.select("gone", on: .workspace, for: profile)

        let selection = state.selection(
            for: profile,
            on: .workspace,
            available: catalog([("alpha", false, false), ("beta", false, false)])
        )

        XCTAssertEqual(selection.viewID, "alpha")
        XCTAssertEqual(selection.fallback, .selectedViewMissing("gone"))
    }

    func testAHiddenViewIsNotAValidTargetButItsStateSurvives() {
        var state = SavedViewUIState()
        state.select("gamma", on: .menuBar, for: profile)
        state.setFilter(SavedViewQuickFilter(onlyBlocking: true), for: "gamma", in: profile)

        let selection = state.selection(
            for: profile,
            on: .menuBar,
            available: catalog(threeViews))

        XCTAssertEqual(selection.viewID, "beta")
        XCTAssertEqual(selection.fallback, .selectedViewMissing("gamma"))
        XCTAssertTrue(state.filter(for: "gamma", in: profile).onlyBlocking)
    }

    func testNothingSelectedReportsItRatherThanPretendingAChoiceWasMade() {
        let selection = SavedViewUIState().selection(
            for: profile,
            on: .menuBar,
            available: catalog(threeViews))

        XCTAssertNil(selection.storedViewID)
        XCTAssertEqual(selection.viewID, "beta")
        XCTAssertEqual(selection.fallback, .nothingSelected)
    }

    func testAnEmptyCatalogSelectsNothingInsteadOfAnEmptyView() {
        var state = SavedViewUIState()
        state.select("alpha", on: .menuBar, for: profile)

        let selection = state.selection(
            for: profile,
            on: .menuBar,
            available: [])

        XCTAssertNil(selection.viewID)
        XCTAssertEqual(selection.fallback, .selectedViewMissing("alpha"))
    }

    func testACatalogOfOnlyHiddenViewsSelectsNothing() {
        let selection = SavedViewUIState().selection(
            for: profile,
            on: .menuBar,
            available: catalog([("gamma", true, true)])
        )

        XCTAssertNil(selection.viewID)
    }

    // MARK: - Filters

    func testStoringAnEmptyFilterRemovesTheEntrySoUnusedViewsDoNotAccumulateKeys() {
        var state = SavedViewUIState()
        state.setFilter(SavedViewQuickFilter(text: "x"), for: "alpha", in: profile)
        XCTAssertEqual(filterCount(state), 1)

        state.setFilter(SavedViewQuickFilter(text: "   "), for: "alpha", in: profile)

        XCTAssertEqual(filterCount(state), 0)
        XCTAssertEqual(state.filter(for: "alpha", in: profile), SavedViewQuickFilter())
    }

    // MARK: - Pruning

    func testPruningDropsDeletedViewsAndKeepsEverythingElse() {
        var state = SavedViewUIState()
        state.setFilter(SavedViewQuickFilter(text: "a"), for: "alpha", in: profile)
        state.setFilter(SavedViewQuickFilter(text: "b"), for: "beta", in: profile)
        state.setScrollAnchor(SavedViewRowRef(repository: "k/sampleorg", number: 1), for: "alpha", in: profile)
        state.setPinOrder(SavedViewPinOrder(pinned: [SavedViewRowRef(repository: "k/sampleorg", number: 2)]), for: "beta", in: profile)

        state.pruneViewsDeletedFromCatalog(keeping: ["alpha"], in: profile)

        XCTAssertEqual(state.filter(for: "alpha", in: profile).text, "a")
        XCTAssertEqual(state.scrollAnchor(for: "alpha", in: profile), SavedViewRowRef(repository: "k/sampleorg", number: 1))
        XCTAssertEqual(state.filter(for: "beta", in: profile), SavedViewQuickFilter())
        XCTAssertTrue(state.pinOrder(for: "beta", in: profile).isEmpty)
    }

    func testPruningKeepsAHiddenViewsSelectionSoItReturnsWhenUnhidden() {
        var state = SavedViewUIState()
        state.select("gamma", on: .menuBar, for: profile)

        // A hidden view is still in the catalog: pruning must not touch it.
        state.pruneViewsDeletedFromCatalog(keeping: ["alpha", "beta", "gamma"], in: profile)

        XCTAssertEqual(state.selectedViewID(for: profile, on: .menuBar), "gamma")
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

    // MARK: - Version 2: one scope per profile (§2.6 / §3.1)

    /// The four global keys a v1 file holds, in the shape v1 wrote them.
    private struct LegacyV1Document: Encodable {
        let version = 1
        let selectedBySurface: [String: String]
        let filterByView: [String: SavedViewQuickFilter]
        let pinOrderByView: [String: SavedViewPinOrder]
        let scrollAnchorByView: [String: SavedViewRowRef]
    }

    func testAVersion1DocumentMigratesEveryGlobalKeyUnderTheDefaultProfile() throws {
        let legacy = LegacyV1Document(
            selectedBySurface: ["menuBar": "alpha", "workspace": "beta"],
            filterByView: ["alpha": SavedViewQuickFilter(text: "ci")],
            pinOrderByView: ["beta": SavedViewPinOrder(pinned: [SavedViewRowRef(repository: "k/sampleorg", number: 4)])],
            scrollAnchorByView: ["beta": SavedViewRowRef(repository: "k/sampleorg", number: 9)]
        )
        let state = try JSONDecoder().decode(SavedViewUIState.self, from: JSONEncoder().encode(legacy))

        // Migrated in memory, all four keys, and the version says so.
        XCTAssertEqual(state.version, SavedViewUIState.currentVersion)
        XCTAssertEqual(state.selectedViewID(for: profile, on: .menuBar), "alpha")
        XCTAssertEqual(state.selectedViewID(for: profile, on: .workspace), "beta")
        XCTAssertEqual(state.filter(for: "alpha", in: profile).text, "ci")
        XCTAssertEqual(state.pinOrder(for: "beta", in: profile).pinned.map(\.number), [4])
        XCTAssertEqual(state.scrollAnchor(for: "beta", in: profile)?.number, 9)
    }

    func testAProfileThatNeverHadStateStartsEmptyInsteadOfInheritingTheGlobalOne() throws {
        let legacy = LegacyV1Document(
            selectedBySurface: ["menuBar": "alpha"],
            filterByView: ["alpha": SavedViewQuickFilter(text: "ci")],
            pinOrderByView: [:],
            scrollAnchorByView: [:]
        )
        let state = try JSONDecoder().decode(SavedViewUIState.self, from: JSONEncoder().encode(legacy))

        XCTAssertNil(state.selectedViewID(for: "team-profile", on: .menuBar))
        XCTAssertEqual(state.filter(for: "alpha", in: "team-profile"), SavedViewQuickFilter())
        XCTAssertTrue(state.pinOrder(for: "alpha", in: "team-profile").isEmpty)
        XCTAssertNil(state.scrollAnchor(for: "alpha", in: "team-profile"))
    }

    func testStateWrittenForOneProfileIsInvisibleToAnotherAndSurvivesAWriteThroughIt() {
        var state = SavedViewUIState()
        state.select("alpha", on: .menuBar, for: "team-a")
        state.setFilter(SavedViewQuickFilter(text: "a"), for: "alpha", in: "team-a")
        state.setScrollAnchor(SavedViewRowRef(repository: "k/sampleorg", number: 1), for: "alpha", in: "team-a")

        state.select("beta", on: .workspace, for: "team-b")
        state.setFilter(SavedViewQuickFilter(text: "b"), for: "beta", in: "team-b")

        XCTAssertEqual(state.selectedViewID(for: "team-a", on: .menuBar), "alpha")
        XCTAssertNil(state.selectedViewID(for: "team-b", on: .menuBar), "surfaces are separate inside a profile too")
        XCTAssertEqual(state.filter(for: "alpha", in: "team-b"), SavedViewQuickFilter())
        XCTAssertEqual(state.filter(for: "beta", in: "team-a"), SavedViewQuickFilter())

        // Clearing a profile's scope leaves the other profile's state alone.
        state.select(nil, on: .menuBar, for: "team-a")
        state.setFilter(SavedViewQuickFilter(), for: "alpha", in: "team-a")
        state.setScrollAnchor(nil, for: "alpha", in: "team-a")
        XCTAssertEqual(state.filter(for: "beta", in: "team-b").text, "b")
        XCTAssertEqual(state.selectedViewID(for: "team-b", on: .workspace), "beta")
    }

    func testPruningOneProfileDoesNotTouchAnotherProfilesViews() {
        var state = SavedViewUIState()
        state.setFilter(SavedViewQuickFilter(text: "a"), for: "alpha", in: "team-a")
        state.setFilter(SavedViewQuickFilter(text: "b"), for: "beta", in: "team-b")

        state.pruneViewsDeletedFromCatalog(keeping: ["others"], in: "team-a")

        XCTAssertEqual(state.filter(for: "alpha", in: "team-a"), SavedViewQuickFilter(), "deleted view is pruned here")
        XCTAssertEqual(state.filter(for: "beta", in: "team-b").text, "b", "the other profile keeps its filter")
    }

    func testEncodingWritesTheVersion2NestedKeysAndNotTheVersion1GlobalOnes() throws {
        var state = SavedViewUIState()
        state.select("alpha", on: .menuBar, for: "team-a")

        let data = try JSONEncoder().encode(state)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])

        XCTAssertEqual(object["version"] as? Int, 2)
        XCTAssertNotNil(object["selectionByProfile"])
        XCTAssertNil(object["selectedBySurface"], "v1 keys are read for the migration and never written again")
        XCTAssertNil(object["filterByView"])
    }

    func testTheDocumentRoundTripsThroughJSON() throws {
        var state = SavedViewUIState()
        state.select("alpha", on: .menuBar, for: profile)
        state.select("beta", on: .workspace, for: profile)
        state.setFilter(
            SavedViewQuickFilter(text: "ci", stages: ["ready"], actors: ["me"], onlyBlocking: true, includeMerged: false),
            for: "alpha",
            in: profile
        )
        state.setPinOrder(
            SavedViewPinOrder(pinned: [
                SavedViewRowRef(repository: "k/sampleorg", number: 12),
                SavedViewRowRef(repository: "k/sampleorg", number: 3),
            ]),
            for: "alpha",
            in: profile
        )
        state.setScrollAnchor(SavedViewRowRef(repository: "k/sampleorg", number: 3), for: "alpha", in: profile)

        let data = try JSONEncoder().encode(state)
        let decoded = try JSONDecoder().decode(SavedViewUIState.self, from: data)

        XCTAssertEqual(decoded, state)
    }

    func testAnUnknownSurfaceKeyIsIgnoredRatherThanFailingTheWholeDocument() throws {
        let json = """
        {"version":1,"selectedBySurface":{"menuBar":"alpha","carPlay":"beta"}}
        """
        let state = try JSONDecoder().decode(SavedViewUIState.self, from: Data(json.utf8))

        XCTAssertEqual(state.selectedViewID(for: profile, on: .menuBar), "alpha")
        XCTAssertEqual(state.selectionByProfile[profile]?.count, 1)
    }

    func testAnEmptyDocumentDecodesToDefaults() throws {
        let state = try JSONDecoder().decode(SavedViewUIState.self, from: Data("{}".utf8))

        XCTAssertEqual(state, SavedViewUIState())
        XCTAssertEqual(state.version, SavedViewUIState.currentVersion)
    }

    // MARK: - Row references

    func testARowReferenceParsesTheIdentifierFormUsedByAnchorsAndPins() {
        XCTAssertEqual(SavedViewRowRef(identifier: "sampleorg/sampleorg#123"), SavedViewRowRef(repository: "sampleorg/sampleorg", number: 123))
        XCTAssertEqual(SavedViewRowRef(repository: "sampleorg/sampleorg", number: 123).identifier, "sampleorg/sampleorg#123")
        XCTAssertNil(SavedViewRowRef(identifier: "sampleorg/sampleorg"))
        XCTAssertNil(SavedViewRowRef(identifier: "sampleorg/sampleorg#0"))
        XCTAssertNil(SavedViewRowRef(identifier: "#12"))
        XCTAssertNil(SavedViewRowRef(identifier: "sampleorg/sampleorg#abc"))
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
