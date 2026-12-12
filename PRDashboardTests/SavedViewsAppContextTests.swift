import XCTest
@testable import PRDashboard

/// The app-side owner of the feature: one read, one round, two surfaces.
@MainActor
final class SavedViewsAppContextTests: XCTestCase {

    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("cb-app-context-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let directory { try? FileManager.default.removeItem(at: directory) }
    }

    // MARK: - §3.3 the refresh chain

    private func freshnessContext() -> SavedViewsAppContext {
        SavedViewsAppContext.applyingFixture(
            SavedViewsFixtureSeed(views: [definition("alpha")], evaluations: [:], load: .notYetRequested),
            directory: directory
        )
    }

    private func shown(_ context: SavedViewsAppContext) -> [Int]? {
        context.workspace.columns(for: "alpha")?.rows.map(\.ref.number)
    }

    /// A → B → A with the first A's round arriving last: the shape Jonathan asked for by name,
    /// driven through the same `refresh(...)` the app calls. The late round names the profile that
    /// is on screen and belongs to an activation that is over, so anything comparing ids accepts it.
    func testARoundFromThePreviousActivationOfTheSameProfileDoesNotReachTheSurfaces() {
        let context = freshnessContext()
        context.activateProfile("a", profileCount: 2, behaviors: [:])
        let whileOnFirstA = context.currentRefreshTicket()

        context.refresh(evaluation: round([evaluation("alpha", prs: [1])]))
        XCTAssertEqual(shown(context), [1])
        XCTAssertEqual(context.coordinator.rendered(viewID: "alpha", on: .menuBar)?.allRows.map(\.ref.number), [1])

        context.activateProfile("b", profileCount: 2, behaviors: [:])
        context.refresh(evaluation: round([evaluation("alpha", prs: [2])]))
        XCTAssertEqual(shown(context), [2])

        context.activateProfile("a", profileCount: 2, behaviors: [:])
        context.refresh(evaluation: round([evaluation("alpha", prs: [9])]), ticket: whileOnFirstA)

        XCTAssertEqual(context.discardedRounds, 1)
        XCTAssertEqual(shown(context), [2], "the surfaces still show the round of the current activation")
        XCTAssertEqual(context.coordinator.rendered(viewID: "alpha", on: .menuBar)?.allRows.map(\.ref.number), [2])

        context.refresh(evaluation: round([evaluation("alpha", prs: [3])]))
        XCTAssertEqual(shown(context), [3], "and a round of the current activation is still accepted")
        XCTAssertEqual(context.discardedRounds, 1)
    }

    func testActivatingTheProfileAlreadyActiveDoesNotInvalidateAStartedRound() {
        let context = freshnessContext()
        context.activateProfile("a", profileCount: 2, behaviors: [:])
        let started = context.currentRefreshTicket()
        context.activateProfile("a", profileCount: 2, behaviors: [:])

        context.refresh(evaluation: round([evaluation("alpha", prs: [4])]), ticket: started)

        XCTAssertEqual(context.discardedRounds, 0, "a no-op switch is not a switch")
        XCTAssertEqual(shown(context), [4])
    }

    /// A round for a profile that keeps polling may be cached and must still not move anything.
    /// The earlier version of this guard only stopped `.discard` and let this case walk straight
    /// into the presentation path -- the panel would have shown another profile's numbers.
    func testARoundForAnInactiveProfileIsOfferedToItsCacheAndNeverPresented() {
        let context = freshnessContext()
        let behaviors: [String: InactiveBehavior] = ["other": InactiveBehavior(polling: .continue)]

        context.activateProfile("shown", profileCount: 2, behaviors: behaviors)
        context.refresh(evaluation: round([evaluation("alpha", prs: [1])]))
        XCTAssertEqual(shown(context), [1])
        let badgeBefore = context.statusItemBadgeCount

        var handedOver: [(String, [Int])] = []
        var handedOverReadings: [[String: SlotReading]] = []
        context.inactiveRoundSink = { profileID, evaluation, _, slotReadings in
            handedOver.append((profileID, evaluation.views.flatMap { $0.prs.map(\.number) }))
            handedOverReadings.append(slotReadings)
        }

        let inactiveTicket = context.currentRefreshTicket(for: "other")
        let inactiveRound = round([evaluation("alpha", prs: [7, 8])])
        let reading = SlotReading.total(of: inactiveRound.views[0].prs)
        context.refresh(evaluation: inactiveRound, slotReadings: ["alpha": reading], ticket: inactiveTicket)

        XCTAssertEqual(handedOver.count, 1)
        XCTAssertEqual(handedOver.first?.0, "other")
        XCTAssertEqual(handedOver.first?.1, [7, 8], "the round is offered whole, for that profile only")
        XCTAssertEqual(
            handedOverReadings.first?["alpha"]?.count, 2,
            "the slot numbers travel with the round; a profile's own cache needs them too"
        )
        XCTAssertEqual(shown(context), [1], "the workspace still shows the active profile's round")
        XCTAssertEqual(context.coordinator.rendered(viewID: "alpha", on: .menuBar)?.allRows.map(\.ref.number), [1])
        XCTAssertEqual(context.statusItemBadgeCount, badgeBefore, "and the badge counts the active profile only")
        XCTAssertEqual(context.cachedInactiveRounds, 1)
        XCTAssertEqual(context.discardedRounds, 0)

        // With nobody listening the round is lost rather than misplaced, which is the safe side.
        context.inactiveRoundSink = nil
        context.refresh(evaluation: round([evaluation("alpha", prs: [9])]), ticket: inactiveTicket)
        XCTAssertEqual(shown(context), [1])
        XCTAssertEqual(context.cachedInactiveRounds, 2)
    }

    func testOnlyARealSwitchAdvancesTheGenerationAndAsksForARefresh() {
        let context = freshnessContext()
        XCTAssertTrue(context.activateProfile("a", profileCount: 2, behaviors: [:]))
        let generation = context.profileActivation.generation

        XCTAssertFalse(
            context.activateProfile("a", profileCount: 2, behaviors: [:]),
            "the entry must say 'no switch' so the caller does not start a round nothing asked for"
        )
        XCTAssertEqual(context.profileActivation.generation, generation, "same id keeps the generation")

        XCTAssertTrue(context.activateProfile("b", profileCount: 2, behaviors: [:]))
        XCTAssertEqual(context.profileActivation.generation, generation + 1)
    }

    func testARoundNobodyStampedIsAcceptedSoOneProfileBehavesAsBefore() {
        let context = freshnessContext()
        context.refresh(evaluation: round([evaluation("alpha", prs: [5])]))
        XCTAssertEqual(context.discardedRounds, 0)
        XCTAssertEqual(shown(context), [5])
    }

    // MARK: - Fixtures

    private func makeContext() -> SavedViewsAppContext {
        let controller = SavedViewUIStateController(
            store: SavedViewUIStateStore(directory: directory),
            clock: { Date(timeIntervalSince1970: 1_700_000_000) }
        )
        controller.load()
        return SavedViewsAppContext(store: SavedViewsStore(directory: directory), controller: controller)
    }

    private func definition(_ id: String) -> SavedViewDefinition {
        SavedViewDefinition(id: id, name: id.uppercased(), kind: .builtin)
    }

    private func evaluation(_ id: String, prs: [Int] = []) -> SavedViewEvaluation {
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
                    repository: "kong/kong",
                    number: number,
                    title: "PR \(number)",
                    authorLogin: "alice",
                    url: URL(string: "https://github.com/kong/kong/pull/\(number)")!,
                    stageRaw: PRStage.inReview.rawValue,
                    actorRaw: NextActor.reviewer.rawValue,
                    blockers: [],
                    updatedAt: Date(timeIntervalSince1970: 1_700_000_000 + Double(number)),
                    mergedAt: nil
                )
            },
            membershipKnown: true,
            progress: nil,
            incompleteSources: []
        )
    }

    private func round(_ evaluations: [SavedViewEvaluation]) -> SavedViewsEvaluation {
        SavedViewsEvaluation(generatedAt: Date(timeIntervalSince1970: 1_700_001_000), views: evaluations)
    }

    // MARK: - One round reaches both surfaces

    /// A round handed to the context reaches the panel and the workspace through the same push, so
    /// the two surfaces cannot be showing different rounds.
    func testOneRoundReachesBothSurfaces() {
        let context = SavedViewsAppContext.applyingFixture(
            SavedViewsFixtureSeed(views: [definition("alpha")], evaluations: [:], load: .notYetRequested),
            directory: directory
        )
        context.refresh(evaluation: round([evaluation("alpha", prs: [1, 2])]))

        let panel = context.coordinator.rendered(viewID: "alpha", on: .menuBar)
        let workspace = context.workspace.columns(for: "alpha")

        // The adapter orders newest first, and the fixture's `updatedAt` grows with the number.
        XCTAssertEqual(panel?.allRows.map(\.ref.number), [2, 1])
        XCTAssertEqual(workspace?.rows.map(\.ref.number), [2, 1])
        XCTAssertEqual(panel?.phase, .ready)
        XCTAssertEqual(workspace?.detail, nil)
    }

    /// A view this round never evaluated still appears in the switcher, and has no answer to draw:
    /// "no answer for this view" must not disappear from the list of views.
    func testAViewWithoutAnAnswerIsStillListed() {
        let context = SavedViewsAppContext.applyingFixture(
            SavedViewsFixtureSeed(
                views: [definition("alpha"), definition("beta")],
                evaluations: ["alpha": evaluation("alpha")],
                load: .received
            ),
            directory: directory
        )

        XCTAssertEqual(context.coordinator.switcherItems(on: .menuBar).map(\.viewID), ["alpha", "beta"])
        XCTAssertNotNil(context.coordinator.rendered(viewID: "alpha", on: .menuBar))
        XCTAssertNil(context.coordinator.rendered(viewID: "beta", on: .menuBar))
    }

    /// A failed read changes what is drawn, not which views exist: the phase says failed, and the
    /// switcher still offers the view.
    func testAFailedLoadReachesTheSurfacesWithoutHidingTheView() {
        let context = SavedViewsAppContext.applyingFixture(
            SavedViewsFixtureSeed(
                views: [definition("alpha")],
                evaluations: ["alpha": evaluation("alpha")],
                load: .received
            ),
            directory: directory
        )
        context.noteLoad(.failed("read failed"))

        XCTAssertEqual(context.coordinator.rendered(viewID: "alpha", on: .menuBar)?.phase, .failed("read failed"))
        XCTAssertEqual(context.coordinator.switcherItems(on: .menuBar).map(\.viewID), ["alpha"])
    }

    /// The fixture factory builds a seed in code; both surfaces see it and no file is required.
    func testAFixtureSeedIsVisibleToBothSurfaces() {
        let context = SavedViewsAppContext.applyingFixture(
            SavedViewsFixtureSeed(
                views: [definition("alpha")],
                evaluations: ["alpha": evaluation("alpha", prs: [7])],
                load: .received
            ),
            directory: directory
        )

        XCTAssertEqual(context.coordinator.rendered(viewID: "alpha", on: .menuBar)?.allRows.map(\.ref.number), [7])
        XCTAssertEqual(context.workspace.columns(for: "alpha")?.rows.map(\.ref.number), [7])
    }

    func testFallbackCatalogKeepsPersistedCustomUIStateUntilAnAuthoritativeDeletion() throws {
        let store = SavedViewsStore(directory: directory)
        let stateStore = SavedViewUIStateStore(directory: directory)
        let id = "custom-search"
        let definition = SavedViewDefinition(id: id, name: "Custom", kind: .search,
                                             source: SavedViewSource(query: "is:open"))
        try store.upsert(definition)
        let originalCatalog = try Data(contentsOf: store.fileURL)

        let context = makeContext()
        context.reloadViews()
        let controller = context.panelContext(openViewsSettings: {}).controller
        let row = SavedViewRowRef(repository: "Kong/kong", number: 42)
        controller.setFilter(SavedViewQuickFilter(text: "forty-two"), for: id)
        controller.togglePin(row, in: id)
        controller.setScrollAnchor(row, for: id)
        controller.commitScrollAnchors()
        let originalState = try Data(contentsOf: stateStore.fileURL)

        func assertFallbackPreservesState() throws {
            // Repeat the full refresh path so a later fallback cannot accidentally prune it.
            context.reloadViews()
            context.refresh(evaluation: round([]), load: .failed("no catalog"))
            XCTAssertFalse(context.views.contains { $0.id == id })
            XCTAssertEqual(try Data(contentsOf: stateStore.fileURL), originalState)
        }
        try Data("{invalid".utf8).write(to: store.fileURL)
        try assertFallbackPreservesState()
        try Data("{\"version\":999,\"views\":[]}".utf8).write(to: store.fileURL)
        try assertFallbackPreservesState()
        try FileManager.default.removeItem(at: store.fileURL)
        try assertFallbackPreservesState()

        try originalCatalog.write(to: store.fileURL)
        context.reloadViews()
        XCTAssertEqual(controller.filter(for: id).text, "forty-two")
        XCTAssertTrue(controller.pinOrder(for: id).contains(row))
        XCTAssertEqual(controller.scrollAnchor(for: id), row)

        try store.delete(id: id)
        context.reloadViews()
        XCTAssertFalse(controller.filter(for: id).isActive)
        XCTAssertFalse(controller.pinOrder(for: id).contains(row))
        XCTAssertNil(controller.scrollAnchor(for: id))
    }

}
