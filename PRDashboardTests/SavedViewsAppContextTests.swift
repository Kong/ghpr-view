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

    /// §2.6's production entry, not a hand-set scope: activating B must move which profile's
    /// filter is read, and activating A again must bring A's back. Regression from `b2b914f`.
    func testActivatingAnotherProfileMovesTheUIStateScopeAndBackAgain() {
        let controller = SavedViewUIStateController(store: SavedViewUIStateStore(directory: directory))
        let context = SavedViewsAppContext(
            store: SavedViewsStore(directory: directory),
            controller: controller
        )

        context.activateProfile("profile-a", profileCount: 2, behaviors: [:])
        XCTAssertEqual(controller.profileID, "profile-a")
        controller.setFilter(SavedViewQuickFilter(text: "keep"), for: "alpha")

        context.activateProfile("profile-b", profileCount: 2, behaviors: [:])
        XCTAssertEqual(controller.profileID, "profile-b")
        XCTAssertEqual(controller.filter(for: "alpha"), SavedViewQuickFilter(),
                       "B must not inherit A's filter")

        context.activateProfile("profile-a", profileCount: 2, behaviors: [:])
        XCTAssertEqual(controller.profileID, "profile-a")
        XCTAssertEqual(controller.filter(for: "alpha").text, "keep", "switching back restores A")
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
        // The switch back to A cleared the screen, so the late round's rejection leaves nothing
        // behind — in particular not B's round, which is what used to stay there.
        XCTAssertNil(shown(context), "the switch cleared B's round; the discarded one must not fill the gap")
        XCTAssertNil(context.coordinator.rendered(viewID: "alpha", on: .menuBar))

        context.refresh(evaluation: round([evaluation("alpha", prs: [3])]))
        XCTAssertEqual(shown(context), [3], "and a round of the current activation is still accepted")
        XCTAssertEqual(context.discardedRounds, 1)
    }

    /// Codex review on PR #38: the gate drops a round that arrives late, but nothing took the round
    /// already on screen down. So a switch showed A's rows, counts and Team Ops under B's name
    /// until B's first round landed — and forever if B's refresh failed. The activation now clears
    /// every profile-owned surface before it returns.
    func testARealSwitchTakesThePreviousProfilesRoundOffEverySurface() {
        let context = freshnessContext()
        context.activateProfile("a", profileCount: 2, behaviors: [:])
        let first = round([evaluation("alpha", prs: [1, 2])])
        context.refresh(
            evaluation: first,
            slotReadings: ["alpha": SlotReading.total(of: first.views[0].prs)],
            teamOps: teamOpsRound("a", asOf: Date(timeIntervalSince1970: 1_700_000_004))
        )
        XCTAssertEqual(shown(context), [2, 1])
        XCTAssertNotNil(context.menuBarReading(for: "alpha"))
        XCTAssertTrue(context.workspace.hasTeamOps)

        XCTAssertTrue(context.activateProfile("b", profileCount: 2, behaviors: [:]))

        XCTAssertNil(shown(context), "B must not draw A's rows while B's own round is in flight")
        XCTAssertNil(context.coordinator.rendered(viewID: "alpha", on: .menuBar))
        XCTAssertNil(context.menuBarReading(for: "alpha"), "the slot numbers are A's too")
        XCTAssertFalse(context.workspace.hasTeamOps)
        XCTAssertNil(context.statusItemBadgeCount, "and the badge does not keep counting A")
    }

    /// §2.6: the catalog is per profile, so the activation re-reads it. B's views replace A's in the
    /// same step that clears A's answer — not one refresh later.
    func testASwitchReadsTheNewProfilesCatalogAndDrawsNoneOfTheOldAnswer() throws {
        let profiles = ProfileStore(directory: directory)
        var document = ProfilesDocument(profiles: [
            Profile(id: "profile-a", name: "A", kind: .personal),
            Profile(id: "profile-b", name: "B", kind: .personal),
        ])
        document.profiles[0].views = [definition("alpha")]
        document.profiles[1].views = [definition("beta")]
        document.activeProfileID = "profile-a"
        try profiles.applyProfiles(document, expectedRevision: profiles.snapshot().revision)

        let controller = SavedViewUIStateController(store: SavedViewUIStateStore(directory: directory))
        controller.load()
        let views = ProfileViewsStore(store: profiles, profileID: { profiles.snapshot().activeProfileID })
        let context = SavedViewsAppContext(store: views, controller: controller)
        context.reloadViews()
        XCTAssertEqual(context.views.map(\.id), ["alpha"])
        context.activateProfile("profile-a", profileCount: 2, behaviors: [:])
        context.refresh(evaluation: round([evaluation("alpha", prs: [1])]))
        XCTAssertEqual(shown(context), [1])

        // The switch is committed first — that is the pill's path, and the re-read answers from the
        // same document — then the activation runs.
        var switched = profiles.snapshot().document
        switched.activeProfileID = "profile-b"
        try profiles.applyProfiles(switched, expectedRevision: profiles.snapshot().revision)

        XCTAssertTrue(context.activateProfile("profile-b", profileCount: 2, behaviors: [:]))

        XCTAssertEqual(context.views.map(\.id), ["beta"], "the activation read B's catalog")
        XCTAssertNil(context.coordinator.rendered(viewID: "alpha", on: .menuBar), "A's answer left with A's catalog")
        XCTAssertEqual(context.coordinator.switcherItems(on: .menuBar).map(\.viewID), ["beta"])
    }

    /// Codex review ①, at the level where it hurt. A damaged `profiles.json` used to reach this
    /// context as an authoritative empty catalog — the bytes are revisioned, so the read looked
    /// complete — and the panel's filter, pin order and scroll anchor for the active profile were
    /// pruned for good. They now survive until a **clean** read says the view is gone.
    func testADamagedProfilesFileDoesNotPruneTheProfilesUIState() throws {
        let profiles = ProfileStore(directory: directory)
        var document = ProfilesDocument(profiles: [Profile(id: "profile-a", name: "A", kind: .personal)])
        document.profiles[0].views = [definition("alpha")]
        document.activeProfileID = "profile-a"
        try profiles.applyProfiles(document, expectedRevision: profiles.snapshot().revision)

        let controller = SavedViewUIStateController(
            store: SavedViewUIStateStore(directory: directory),
            profileID: "profile-a"
        )
        controller.load()
        let context = SavedViewsAppContext(
            store: ProfileViewsStore(store: profiles, profileID: { profiles.snapshot().activeProfileID }),
            controller: controller
        )
        context.reloadViews()

        let ref = SavedViewRowRef(repository: "sampleorg/sampleorg", number: 7)
        controller.setFilter(SavedViewQuickFilter(text: "keep"), for: "alpha")
        controller.togglePin(ref, in: "alpha")
        controller.setScrollAnchor(ref, for: "alpha")
        controller.commitScrollAnchors()

        try Data("not json".utf8).write(to: directory.appendingPathComponent(ProfilesDocument.fileName))
        context.reloadViews()

        XCTAssertEqual(context.lastLoad?.problem, .unreadable(backupURL: nil), "the read failure reaches the surfaces")
        XCTAssertEqual(controller.filter(for: "alpha").text, "keep", "a damaged file says nothing about deletions")
        XCTAssertTrue(controller.pinOrder(for: "alpha").contains(ref))
        XCTAssertEqual(controller.scrollAnchor(for: "alpha"), ref)

        // The contrast that keeps the guard from being blanket: a clean read that really omits the
        // view still prunes it.
        var withoutAlpha = document
        withoutAlpha.profiles[0].views = []
        try ProfilesCodec.encode(withoutAlpha).write(to: directory.appendingPathComponent(ProfilesDocument.fileName))
        context.reloadViews()

        XCTAssertNil(context.lastLoad?.problem)
        XCTAssertEqual(controller.filter(for: "alpha"), SavedViewQuickFilter(), "a complete catalog may prune")
        XCTAssertFalse(controller.pinOrder(for: "alpha").contains(ref))
        XCTAssertNil(controller.scrollAnchor(for: "alpha"))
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

    /// Jonathan's gap on the merge tree: Team Ops used to be pushed *after* `refresh` returned, so a
    /// round the gate discarded still overwrote the window with the previous activation's numbers.
    /// It now travels with the round: a discarded round publishes nothing, a presented one brings its
    /// own numbers, and a real switch clears the previous profile's until its round arrives.
    func testTeamOpsTravelsWithThePresentedRoundAndNeverWithADiscardedOne() {
        let context = freshnessContext()
        context.activateProfile("a", profileCount: 2, behaviors: [:])
        let whileOnA = context.currentRefreshTicket()

        // The accepted round publishes its Team Ops, stamped with that round's clock.
        let firstA = Date(timeIntervalSince1970: 1_700_000_001)
        context.refresh(evaluation: round([evaluation("alpha", prs: [1])]),
                        teamOps: teamOpsRound("a", asOf: firstA))
        XCTAssertTrue(context.workspace.hasTeamOps)
        XCTAssertEqual(context.workspace.teamOps(for: "alpha")?.asOf, firstA)

        // A → B is a real switch: A's numbers must not stay under B's name.
        context.activateProfile("b", profileCount: 2, behaviors: [:])
        XCTAssertFalse(context.workspace.hasTeamOps, "a real switch clears the previous profile's Team Ops")

        // The first A's round arrives late, carrying Team Ops of its own. It is discarded whole, so
        // its Team Ops must not reach the window either.
        let lateA = Date(timeIntervalSince1970: 1_700_000_009)
        context.refresh(evaluation: round([evaluation("alpha", prs: [9])]),
                        ticket: whileOnA, teamOps: teamOpsRound("a", asOf: lateA))
        XCTAssertEqual(context.discardedRounds, 1)
        XCTAssertFalse(context.workspace.hasTeamOps, "a discarded round cannot publish its Team Ops")

        // B's own round is accepted and brings B's numbers.
        let onB = Date(timeIntervalSince1970: 1_700_000_002)
        context.refresh(evaluation: round([evaluation("alpha", prs: [2])]),
                        teamOps: teamOpsRound("b", asOf: onB))
        XCTAssertTrue(context.workspace.hasTeamOps)
        XCTAssertEqual(context.workspace.teamOps(for: "alpha")?.asOf, onB,
                       "the presented round's Team Ops is the one on screen")
    }

    /// A no-op switch (same id) is not a switch: it must not blank numbers that are still valid.
    func testSwitchingToTheProfileAlreadyActiveKeepsTheRoundsTeamOps() {
        let context = freshnessContext()
        context.activateProfile("a", profileCount: 2, behaviors: [:])
        let published = Date(timeIntervalSince1970: 1_700_000_003)
        context.refresh(evaluation: round([evaluation("alpha", prs: [1])]),
                        teamOps: teamOpsRound("a", asOf: published))
        XCTAssertTrue(context.workspace.hasTeamOps)

        context.activateProfile("a", profileCount: 2, behaviors: [:])
        XCTAssertTrue(context.workspace.hasTeamOps, "a no-op switch keeps the round's Team Ops")
        XCTAssertEqual(context.workspace.teamOps(for: "alpha")?.asOf, published)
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
                    repository: "sampleorg/sampleorg",
                    number: number,
                    title: "PR \(number)",
                    authorLogin: "alice",
                    url: URL(string: "https://github.com/sampleorg/sampleorg/pull/\(number)")!,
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

    /// A Team Ops round whose only identifier is its clock: `TeamOpsSummary.asOf` mirrors `now`, so
    /// asserting on `asOf` says exactly which round's numbers are on screen.
    private func teamOpsRound(
        _ profileID: String, asOf: Date, prs: [Int] = []
    ) -> SavedViewWorkspaceModel.TeamOpsRound {
        SavedViewWorkspaceModel.TeamOpsRound(
            profileID: profileID,
            teamContext: TeamContext(memberSource: .manual, members: [TeamMemberEntry(login: "alice")]),
            allPRs: prs.map { PRSnapshot(repo: "sampleorg/sampleorg", number: $0) },
            openSetComplete: true,
            rules: BlockerRules(),
            syncOutcome: .notAttempted,
            now: asOf,
            calendar: Calendar(identifier: .gregorian)
        )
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
        let row = SavedViewRowRef(repository: "SampleOrg/sampleorg", number: 42)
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
