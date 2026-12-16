import XCTest
@testable import PRDashboard

/// The `All` overview's fold state, and the only-`All` guide.
///
/// The fold is a small rule with two ways to be wrong that a person would notice: keyed by slot it
/// would forget where they dragged a view to, and keyed by surface it would fold in the popover and
/// unfold in the Workspace. Both are asserted here rather than left to the views.
final class AllSectionStateTests: XCTestCase {

    private let profile = SavedViewUIState.defaultProfileID
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("pf-all-section-state-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let directory { try? FileManager.default.removeItem(at: directory) }
    }

    // MARK: - The value

    func testASectionStartsOpenAndOnlyTheFoldedOnesAreStored() {
        var state = SavedViewUIState()

        XCTAssertFalse(state.isAllSectionCollapsed(viewID: "builtin-blocked", in: profile))
        state.setAllSectionCollapsed(true, viewID: "builtin-blocked", in: profile)
        XCTAssertTrue(state.isAllSectionCollapsed(viewID: "builtin-blocked", in: profile))
        XCTAssertFalse(state.isAllSectionCollapsed(viewID: "builtin-ready", in: profile))
    }

    /// The key is the view, so a view dragged to another slot keeps its fold. The state has no slot
    /// to key by, and this pins that it stays that way as the section disappears and comes back.
    func testAFoldSurvivesAViewLeavingAndReturningInAnotherSlot() {
        var state = SavedViewUIState()
        state.setAllSectionCollapsed(true, viewID: "builtin-ci-failing", in: profile)

        // The view is not drawn this round (its slot is empty), so its state is pruned only if the
        // catalog says the view is gone — an empty slot alone keeps it.
        state.pruneViewsDeletedFromCatalog(keeping: ["builtin-ci-failing", "builtin-authored"], in: profile)

        XCTAssertTrue(state.isAllSectionCollapsed(viewID: "builtin-ci-failing", in: profile),
                      "a slot move is not a deletion, and the fold follows the view")
    }

    func testFoldsDoNotLeakBetweenProfiles() {
        var state = SavedViewUIState()
        state.setAllSectionCollapsed(true, viewID: "builtin-blocked", in: "team-a")

        XCTAssertFalse(state.isAllSectionCollapsed(viewID: "builtin-blocked", in: "team-b"))
        XCTAssertTrue(state.isAllSectionCollapsed(viewID: "builtin-blocked", in: "team-a"))
    }

    func testUnfoldingRemovesTheEntrySoTheDocumentDoesNotGrow() {
        var state = SavedViewUIState()
        state.setAllSectionCollapsed(true, viewID: "builtin-ready", in: profile)
        state.setAllSectionCollapsed(false, viewID: "builtin-ready", in: profile)

        XCTAssertFalse(state.isAllSectionCollapsed(viewID: "builtin-ready", in: profile))
        XCTAssertEqual(state, SavedViewUIState(), "the last fold leaving must leave no empty bucket")
    }

    func testPruningDropsTheFoldOfADeletedViewAndKeepsTheOthers() {
        var state = SavedViewUIState()
        state.setAllSectionCollapsed(true, viewID: "gone-view", in: profile)
        state.setAllSectionCollapsed(true, viewID: "kept-view", in: profile)

        state.pruneViewsDeletedFromCatalog(keeping: ["kept-view"], in: profile)

        XCTAssertFalse(state.isAllSectionCollapsed(viewID: "gone-view", in: profile))
        XCTAssertTrue(state.isAllSectionCollapsed(viewID: "kept-view", in: profile))
    }

    // MARK: - The document

    func testFoldsRoundTripThroughTheFile() throws {
        var state = SavedViewUIState()
        state.setAllSectionCollapsed(true, viewID: "builtin-blocked", in: profile)

        let store = SavedViewUIStateStore(directory: directory)
        try store.save(state)

        guard case .loaded(let loaded) = store.load() else {
            return XCTFail("expected the document to load, got \(store.load())")
        }
        XCTAssertTrue(loaded.isAllSectionCollapsed(viewID: "builtin-blocked", in: profile))
    }

    func testEncodingWritesTheFoldKey() throws {
        var state = SavedViewUIState()
        state.setAllSectionCollapsed(true, viewID: "builtin-blocked", in: profile)

        let data = try JSONEncoder().encode(state)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])

        XCTAssertEqual(object["version"] as? Int, SavedViewUIState.currentVersion,
                       "a new optional key must not change the document version")
        let folds = try XCTUnwrap(object["collapsedAllSectionsByProfile"] as? [String: [String]])
        XCTAssertEqual(folds[profile], ["builtin-blocked"])
    }

    /// A file written before folds existed: the key is absent and the document still reads, with
    /// nothing folded — the state the overview starts in anyway.
    func testADocumentWithoutTheFoldKeyDecodesWithNothingFolded() throws {
        let json = """
        {"version":2,"filterByProfile":{}}
        """
        let state = try JSONDecoder().decode(SavedViewUIState.self, from: Data(json.utf8))

        XCTAssertFalse(state.isAllSectionCollapsed(viewID: "builtin-blocked", in: profile))
        XCTAssertEqual(state.version, 2)
    }

    func testAVersion1DocumentDecodesWithNothingFolded() throws {
        let json = """
        {"version":1,"selectedBySurface":{"menuBar":"alpha"}}
        """
        let state = try JSONDecoder().decode(SavedViewUIState.self, from: Data(json.utf8))

        XCTAssertEqual(state.version, SavedViewUIState.currentVersion)
        XCTAssertFalse(state.isAllSectionCollapsed(viewID: "alpha", in: profile))
    }

    // MARK: - The controller

    @MainActor
    func testTheControllerPersistsAToggleAndAFreshControllerReadsItBack() {
        let store = SavedViewUIStateStore(directory: directory)
        let controller = SavedViewUIStateController(store: store, profileID: profile)
        controller.load()

        controller.toggleAllSection("builtin-blocked")

        XCTAssertTrue(controller.isAllSectionCollapsed("builtin-blocked"))

        let reloaded = SavedViewUIStateController(store: SavedViewUIStateStore(directory: directory), profileID: profile)
        reloaded.load()
        XCTAssertTrue(reloaded.isAllSectionCollapsed("builtin-blocked"), "a fold is a user action, so it is written at once")
        XCTAssertNil(reloaded.persistError)
    }

    @MainActor
    func testTheControllerAnswersEachProfileItsOwnFolds() {
        let controller = SavedViewUIStateController(store: SavedViewUIStateStore(directory: directory), profileID: "team-a")
        controller.load()
        controller.setAllSectionCollapsed(true, for: "builtin-blocked")

        controller.setProfileScope("team-b")
        XCTAssertFalse(controller.isAllSectionCollapsed("builtin-blocked"))

        controller.setProfileScope("team-a")
        XCTAssertTrue(controller.isAllSectionCollapsed("builtin-blocked"))
    }

    // MARK: - The guide

    func testBothProfileKindsAreOfferedTheSameTwoActionsWithDifferentWording() {
        let personal = AllGuidePresentation.singleSlot(for: .personal)
        let team = AllGuidePresentation.singleSlot(for: .team)

        XCTAssertEqual(personal.actions, [.editViews, .applyRecommendedViews])
        XCTAssertEqual(team.actions, [.editViews, .applyRecommendedViews])
        XCTAssertNotEqual(personal.title, team.title)
        XCTAssertFalse(team.detail.contains("My PRs"), "a team profile has no authored section to name")
    }

    func testTheRecommendedActionSaysItOnlyFillsADraft() {
        XCTAssertTrue(AllGuideAction.applyRecommendedViews.help.lowercased().contains("draft"),
                      "the preset must not read as if the click had already changed All")
        XCTAssertEqual(AllGuideAction.editViews.accessibilityIdentifier, "all-guide-edit-views")
        XCTAssertEqual(AllGuideAction.applyRecommendedViews.accessibilityIdentifier, "all-guide-recommended-views")
    }
}
