import XCTest
@testable import PRDashboard

/// The single entry both surfaces read from.
@MainActor
final class SavedViewsUICoordinatorTests: XCTestCase {

    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("cb-saved-views-coordinator-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let directory { try? FileManager.default.removeItem(at: directory) }
    }

    // MARK: - Fixtures

    private func makeCoordinator() -> SavedViewsUICoordinator {
        let store = SavedViewUIStateStore(directory: directory)
        let controller = SavedViewUIStateController(store: store, clock: { Date(timeIntervalSince1970: 1_700_000_000) })
        controller.load()
        return SavedViewsUICoordinator(controller: controller)
    }

    private func definition(
        _ id: String,
        name: String? = nil,
        pinned: Bool = false,
        hidden: Bool = false
    ) -> SavedViewDefinition {
        SavedViewDefinition(
            id: id,
            name: name ?? id.uppercased(),
            kind: .builtin,
            display: ViewDisplay(pinned: pinned),
            isHidden: hidden
        )
    }

    private func evaluation(_ id: String, prs: [Int] = [], progress: SavedViewMilestoneProgress? = nil) -> SavedViewEvaluation {
        SavedViewEvaluation(
            id: id,
            name: id.uppercased(),
            kind: "builtin",
            scope: "personal",
            isPinned: false,
            isHidden: false,
            lastSyncedAt: Date(timeIntervalSince1970: 1_700_000_500),
            prs: prs.map { number in
                SavedViewEvaluationPR(
                    repository: "sampleorg/sampleorg",
                    number: number,
                    title: "PR \(number)",
                    authorLogin: "alice",
                    url: URL(string: "https://github.com/sampleorg/sampleorg/pull/\(number)")!,
                    stageRaw: PRStage.inReview.rawValue,
                    actorRaw: NextActor.reviewer.rawValue,
                    blockers: [],
                    updatedAt: Date(timeIntervalSince1970: 1_700_000_000),
                    mergedAt: nil
                )
            },
            membershipKnown: true,
            progress: progress,
            incompleteSources: []
        )
    }

    private func round(_ evaluations: [SavedViewEvaluation]) -> SavedViewsEvaluation {
        SavedViewsEvaluation(generatedAt: Date(timeIntervalSince1970: 1_700_001_000), views: evaluations)
    }

    // MARK: - rendered: nil means "not evaluated this round", nothing else

    /// A view this round never evaluated has no answer. A view whose read failed or is in flight
    /// does — its phase says which — so those must not collapse into the same nil.
    func testOnlyAnUnevaluatedViewIsNilWhileFailedAndLoadingReadsStillRender() {
        let coordinator = makeCoordinator()
        coordinator.update(views: [definition("alpha"), definition("beta")], evaluation: round([evaluation("alpha")]), load: .received)

        XCTAssertNotNil(coordinator.rendered(viewID: "alpha", on: .menuBar))
        XCTAssertNil(coordinator.rendered(viewID: "beta", on: .menuBar))

        let failing = makeCoordinator()
        failing.update(views: [definition("alpha")], evaluation: round([]), load: .failed("read failed"))
        XCTAssertNil(failing.rendered(viewID: "alpha", on: .menuBar))

        let loading = makeCoordinator()
        loading.update(views: [definition("alpha")], evaluation: round([evaluation("alpha")]), load: .loading)
        let rendered = loading.rendered(viewID: "alpha", on: .menuBar)
        XCTAssertEqual(rendered?.phase, .loading)
        XCTAssertFalse(rendered?.phase.rowsAreMeaningful == true)
    }

    /// The same call answers both surfaces identically: one evaluation, no per-surface state.
    func testBothSurfacesGetTheSameAnswerForTheSameView() {
        let coordinator = makeCoordinator()
        coordinator.update(views: [definition("alpha")], evaluation: round([evaluation("alpha", prs: [1, 2])]), load: .received)

        XCTAssertEqual(
            coordinator.rendered(viewID: "alpha", on: .menuBar),
            coordinator.rendered(viewID: "alpha", on: .workspace)
        )
    }

    // MARK: - switcherItems

    /// Hidden views are not offered; the rest keep `views.json` order, which is the catalog's job
    /// and not something this type re-derives.
    func testSwitcherFollowsCatalogOrderAndLeavesHiddenViewsOut() {
        let coordinator = makeCoordinator()
        coordinator.update(
            views: [definition("alpha"), definition("beta", hidden: true), definition("gamma")],
            evaluation: round([evaluation("alpha"), evaluation("gamma")]),
            load: .received
        )

        XCTAssertEqual(coordinator.switcherItems(on: .menuBar).map(\.viewID), ["alpha", "gamma"])
        XCTAssertEqual(coordinator.switcherItems(on: .menuBar).map(\.name), ["ALPHA", "GAMMA"])
    }

    func testBuiltinsPresentLocalizedNamesWithoutRenamingTheirDefinitions() throws {
        let coordinator = makeCoordinator()
        let ids = [BuiltinViews.authoredID, BuiltinViews.reviewRequestedID]
        let builtins = try ids.map { id in try XCTUnwrap(BuiltinViews.definitions.first { $0.id == id }) }
        coordinator.update(views: builtins, evaluation: nil, load: .received)
        let items = coordinator.switcherItems(on: .menuBar)
        XCTAssertEqual(items.map(\.viewID), ids)
        XCTAssertEqual(builtins.map(\.name), ["Authored", "Review Requested"])
        let expected = try builtins.map { view in
            NSLocalizedString(try XCTUnwrap(view.titleKey), value: view.name, comment: "Saved view title")
        }
        XCTAssertEqual(items.map(\.name), expected)
        XCTAssertNotEqual(expected, builtins.map(\.name), "The App title should not be the wire fallback")
    }

    /// A shortcut index exists only for views the menu bar carries, and `hasFilter` comes from the
    /// stored filter — so two surfaces cannot disagree about whether a view is narrowed.
    func testShortcutIndexAndFilterComeFromTheSharedState() {
        let coordinator = makeCoordinator()
        coordinator.update(
            views: [definition("alpha", pinned: true), definition("beta")],
            evaluation: round([evaluation("alpha"), evaluation("beta")]),
            load: .received
        )

        var items = coordinator.switcherItems(on: .menuBar)
        XCTAssertEqual(items.first?.shortcutIndex, 1)
        XCTAssertEqual(items.last?.shortcutIndex, nil)
        XCTAssertEqual(items.map(\.hasFilter), [false, false])

        let store = SavedViewUIStateStore(directory: directory)
        let controller = SavedViewUIStateController(store: store, clock: { Date(timeIntervalSince1970: 1_700_000_000) })
        controller.load()
        controller.setFilter(SavedViewQuickFilter(text: "ci"), for: "beta")
        let withFilter = SavedViewsUICoordinator(controller: controller)
        withFilter.update(
            views: [definition("alpha", pinned: true), definition("beta")],
            evaluation: round([evaluation("alpha"), evaluation("beta")]),
            load: .received
        )
        items = withFilter.switcherItems(on: .menuBar)
        XCTAssertEqual(items.map(\.hasFilter), [false, true])
        // A filter narrows the list; it must not change what the switcher offers.
        XCTAssertEqual(items.map(\.viewID), ["alpha", "beta"])
    }

    /// Pinning decides whether a view has a `Cmd`-number, **not** whether it is offered: a view the
    /// user did not pin must still appear in the switcher, or the menu bar would silently hide work
    /// the user can see in Settings.
    ///
    /// Stated as its own cell because the UI cases depend on it: a seed view that is not pinned is
    /// still reachable on screen, so "missing switcher entry" can only ever mean a broken seed or a
    /// broken list, never a pinning rule.
    func testAnUnpinnedViewIsStillOfferedWhileOnlyPinnedOnesGetAShortcut() {
        let coordinator = makeCoordinator()
        coordinator.update(
            views: [definition("alpha", pinned: true), definition("beta")],
            evaluation: round([evaluation("alpha"), evaluation("beta")]),
            load: .received
        )

        let items = coordinator.switcherItems(on: .menuBar)

        XCTAssertEqual(items.map(\.viewID), ["alpha", "beta"])
        XCTAssertEqual(items.map(\.shortcutIndex), [1, nil])
        XCTAssertEqual(items.map(\.name), ["ALPHA", "BETA"])
    }

    /// Whitespace is not a filter, and a default view has no entries yet: asking for the switcher
    /// before any round ran must still answer with the catalog rather than an empty list.
    func testSwitcherAnswersBeforeAnyRoundWithoutInventingAFilter() {
        let coordinator = makeCoordinator()
        coordinator.update(views: [definition("alpha")], evaluation: nil, load: .notYetRequested)

        XCTAssertEqual(coordinator.switcherItems(on: .menuBar).map(\.viewID), ["alpha"])
        XCTAssertEqual(coordinator.switcherItems(on: .menuBar).map(\.hasFilter), [false])
        XCTAssertNil(coordinator.rendered(viewID: "alpha", on: .menuBar))
    }
}
