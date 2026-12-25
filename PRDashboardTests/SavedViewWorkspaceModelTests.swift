import XCTest
@testable import PRDashboard

/// The workspace's three columns, and the one piece of state only it has: the open row.
@MainActor
final class SavedViewWorkspaceModelTests: XCTestCase {

    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("cb-workspace-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let directory { try? FileManager.default.removeItem(at: directory) }
    }

    // MARK: - Fixtures

    private func makeModel() -> (SavedViewWorkspaceModel, SavedViewsUICoordinator, SavedViewUIStateController) {
        let store = SavedViewUIStateStore(directory: directory)
        let controller = SavedViewUIStateController(store: store, clock: { Date(timeIntervalSince1970: 1_700_000_000) })
        controller.load()
        let coordinator = SavedViewsUICoordinator(controller: controller)
        return (SavedViewWorkspaceModel(coordinator: coordinator), coordinator, controller)
    }

    private func definition(_ id: String) -> SavedViewDefinition {
        SavedViewDefinition(id: id, name: id.uppercased(), kind: .builtin)
    }

    /// Team Ops appears only for a team profile, and its cards follow the view's filter hit set
    /// (`visiblePRIDs`) rather than every PR in the pass — the contract's split between cards and
    /// team-wide tables.
    func testTeamOpsFollowsTheOpenViewsHitSetAndIsAbsentWithoutATeamRound() {
        let (model, coordinator, _) = makeModel()
        coordinator.update(
            views: [definition("alpha")],
            evaluation: SavedViewsEvaluation(
                generatedAt: Date(timeIntervalSince1970: 1_700_000_000),
                views: [evaluation("alpha", prs: [1])]
            ),
            load: .received
        )
        XCTAssertFalse(model.hasTeamOps)
        XCTAssertNil(model.teamOps(for: "alpha"), "no round, no Team Ops — not an empty team")

        model.setTeamOpsRound(SavedViewWorkspaceModel.TeamOpsRound(
            profileID: "team",
            teamContext: TeamContext(memberSource: .manual, members: [TeamMemberEntry(login: "alice")]),
            allPRs: [PRSnapshot(repo: "sampleorg/sampleorg", number: 1), PRSnapshot(repo: "sampleorg/sampleorg", number: 2)],
            openSetComplete: true,
            rules: BlockerRules(),
            syncOutcome: .notAttempted,
            now: Date(timeIntervalSince1970: 1_700_000_000),
            calendar: Calendar(identifier: .gregorian)
        ))

        XCTAssertTrue(model.hasTeamOps)
        let summary = model.teamOps(for: "alpha")
        XCTAssertNotNil(summary)
        XCTAssertEqual(summary.map { TeamOpsCardFormat.text($0.cards.active) }, "1",
                       "only the view's row counts as active; #2 is outside this view's hit set")
    }

    /// Codex review on PR #38: the four phases that draw no rows hand the same empty hit set to the
    /// aggregator as a genuinely empty view. Reading them as "nothing is blocked" is a false
    /// reassurance, so the cards and standup must be `—` — while the team-wide tables stay.
    func testTeamOpsOfAnUnreadViewIsUnknownRatherThanZero() {
        let (model, coordinator, _) = makeModel()
        model.setTeamOpsRound(SavedViewWorkspaceModel.TeamOpsRound(
            profileID: "team",
            teamContext: TeamContext(memberSource: .manual, members: [TeamMemberEntry(login: "alice")]),
            allPRs: [PRSnapshot(repo: "sampleorg/sampleorg", number: 1)],
            openSetComplete: true,
            rules: BlockerRules(),
            syncOutcome: .notAttempted,
            now: Date(timeIntervalSince1970: 1_700_000_000),
            calendar: Calendar(identifier: .gregorian)
        ))

        let phases: [(String, SavedViewLoadState, Bool)] = [
            ("not yet evaluated", .notYetRequested, true),
            ("loading", .loading, true),
            ("failed", .failed("boom"), true),
            ("membership unknown", .received, false),
        ]
        for (name, load, membershipKnown) in phases {
            coordinator.update(
                views: [definition("alpha")],
                evaluation: round([evaluation("alpha", prs: [], membershipKnown: membershipKnown)]),
                load: load
            )

            let summary = model.teamOps(for: "alpha")
            XCTAssertNotNil(summary, name)
            XCTAssertEqual(TeamOpsCardFormat.text(summary?.cards.active ?? .value(0)), "—", name)
            XCTAssertEqual(TeamOpsCardFormat.text(summary?.cards.blocked ?? .value(0)), "—", name)
            XCTAssertEqual(summary?.standupBuckets.isUnknown, true, name)
            XCTAssertEqual(summary?.reviewLoad.map(\.login), ["alice"],
                           "\(name): the team-wide table does not depend on the view's rows")
        }
    }

    /// The other side of the same coin: a view that really matched nothing is known to be empty,
    /// so `0` is the answer — and a view whose rows arrived with a gap keeps the rows it has.
    func testTeamOpsOfAKnownEmptyOrGappedViewStillHasNumbers() {
        let (model, coordinator, _) = makeModel()
        model.setTeamOpsRound(SavedViewWorkspaceModel.TeamOpsRound(
            profileID: "team",
            teamContext: TeamContext(memberSource: .manual, members: [TeamMemberEntry(login: "alice")]),
            allPRs: [PRSnapshot(repo: "sampleorg/sampleorg", number: 1)],
            openSetComplete: true,
            rules: BlockerRules(),
            syncOutcome: .notAttempted,
            now: Date(timeIntervalSince1970: 1_700_000_000),
            calendar: Calendar(identifier: .gregorian)
        ))

        coordinator.update(
            views: [definition("alpha")],
            evaluation: round([evaluation("alpha", prs: [])]),
            load: .received
        )
        let knownEmpty = model.teamOps(for: "alpha")
        XCTAssertEqual(TeamOpsCardFormat.text(knownEmpty?.cards.active ?? .incomplete), "0")
        XCTAssertEqual(knownEmpty?.standupBuckets.isUnknown, false)

        coordinator.update(
            views: [definition("alpha")],
            evaluation: round([evaluation("alpha", prs: [1], incompleteSources: ["ci"])]),
            load: .received
        )
        let gapped = model.teamOps(for: "alpha")
        XCTAssertEqual(TeamOpsCardFormat.text(gapped?.cards.active ?? .incomplete), "1",
                       "the row is there; its count is a fact even when another source is missing")
        XCTAssertEqual(gapped?.standupBuckets.isUnknown, false)
    }

    // MARK: - Workspace selection follows the profile (Codex review on PR #38)

    /// The window used to keep the selected id in its own `@State`, so switching to a profile that
    /// did not have that view left it asking for an id the new profile could never answer —
    /// "This view has not been read yet" for good. The selection now lives in the profile-scoped
    /// controller and is resolved against the catalog in hand.
    func testWorkspaceSelectionFollowsTheProfileAndComesBack() {
        let controller = SavedViewUIStateController(
            store: SavedViewUIStateStore(directory: directory),
            profileID: "profile-a"
        )
        controller.load()
        let coordinator = SavedViewsUICoordinator(controller: controller)
        let model = SavedViewWorkspaceModel(coordinator: coordinator)
        let aViews = [definition("alpha"), definition("beta")]

        coordinator.update(
            views: aViews,
            evaluation: round([evaluation("alpha", prs: []), evaluation("beta", prs: [])]),
            load: .received
        )
        model.selectWorkspace("beta")
        XCTAssertEqual(model.workspaceSelection.storedViewID, "beta")
        XCTAssertNil(model.workspaceSelection.fallback)

        // profile-b has never chosen a view, and its catalog has neither of A's.
        controller.setProfileScope("profile-b")
        coordinator.update(
            views: [definition("gamma")],
            evaluation: round([evaluation("gamma", prs: [])]),
            load: .received
        )
        XCTAssertEqual(model.workspaceSelection.viewID, "gamma", "B shows B's first view, not A's id")
        XCTAssertNil(model.workspaceSelection.storedViewID)
        XCTAssertEqual(model.columns(for: "gamma")?.phase, .ready)
        XCTAssertNil(model.columns(for: "beta"), "and nothing asks B for a view B does not have")

        // Back to A: A's own choice is still there, in A's own profile.
        controller.setProfileScope("profile-a")
        coordinator.update(
            views: aViews,
            evaluation: round([evaluation("alpha", prs: []), evaluation("beta", prs: [])]),
            load: .received
        )
        XCTAssertEqual(model.workspaceSelection.viewID, "beta", "a profile keeps the view it was on")
    }

    /// A stored view that the catalog no longer carries falls back to a visible one, and says that
    /// it fell back — the stored id is kept so a catalog that comes back can restore it.
    func testAStoredWorkspaceViewThatDisappearsFallsBackAndKeepsItsId() {
        let controller = SavedViewUIStateController(
            store: SavedViewUIStateStore(directory: directory),
            profileID: "profile-a"
        )
        controller.load()
        let coordinator = SavedViewsUICoordinator(controller: controller)
        let model = SavedViewWorkspaceModel(coordinator: coordinator)

        coordinator.update(
            views: [definition("alpha"), definition("beta")],
            evaluation: round([evaluation("alpha", prs: []), evaluation("beta", prs: [])]),
            load: .received
        )
        model.selectWorkspace("beta")

        coordinator.update(
            views: [definition("alpha")],
            evaluation: round([evaluation("alpha", prs: [])]),
            load: .received
        )

        XCTAssertEqual(model.workspaceSelection.viewID, "alpha", "the middle column gets a view it can draw")
        XCTAssertEqual(model.workspaceSelection.storedViewID, "beta", "the choice is not overwritten by the fallback")
        XCTAssertEqual(model.workspaceSelection.fallback, .selectedViewMissing("beta"))
    }

    /// A *plain* open (menubar "Activity", the digest) shows the view the profile was already on and
    /// leaves the stored choice alone; only a *named* request writes. This pins the regression where
    /// opening Activity with "the first offered view" wrote over every profile's remembered choice.
    func testAPlainOpenFollowsTheRememberedSelectionWhileANamedRequestPersists() {
        let controller = SavedViewUIStateController(
            store: SavedViewUIStateStore(directory: directory),
            profileID: "profile-a"
        )
        controller.load()
        let coordinator = SavedViewsUICoordinator(controller: controller)
        let model = SavedViewWorkspaceModel(coordinator: coordinator)

        coordinator.update(
            views: [definition("alpha"), definition("beta")],
            evaluation: round([evaluation("alpha", prs: []), evaluation("beta", prs: [])]),
            load: .received
        )
        // A named request (the socket's `.workspace(viewID)`, a menu item) persists.
        model.selectWorkspace("beta")
        XCTAssertEqual(model.workspaceSelection.storedViewID, "beta")

        // A plain open (no named view) shows the resolved selection — the remembered view, not the
        // first offered one ("alpha") — and, never writing, leaves the stored choice untouched.
        XCTAssertEqual(model.workspaceSelection.viewID, "beta", "plain open shows the view the profile was on")
        XCTAssertEqual(model.workspaceSelection.storedViewID, "beta", "plain open does not rewrite the choice")

        // When the remembered view is gone, a plain open still lands on a view it can draw, but the
        // stored id stays so the choice comes back with the catalog.
        coordinator.update(
            views: [definition("alpha")],
            evaluation: round([evaluation("alpha", prs: [])]),
            load: .received
        )
        XCTAssertEqual(model.workspaceSelection.viewID, "alpha", "plain open falls back to a visible view")
        XCTAssertEqual(model.workspaceSelection.storedViewID, "beta", "the fallback is not written over the choice")

        // A named request is the only thing that writes: it persists the new choice.
        model.selectWorkspace("alpha")
        XCTAssertEqual(model.workspaceSelection.storedViewID, "alpha", "a named request persists the choice")
    }

    private func evaluation(_ id: String, prs: [Int], blockersAt: Set<Int> = [],
                            membershipKnown: Bool = true, incompleteSources: [String] = []) -> SavedViewEvaluation {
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
                    blockers: blockersAt.contains(number)
                        ? [SavedViewAPIBlocker(kind: BlockerKind.ciFailed.rawValue, isBlocking: true, severity: 2, count: nil, since: nil)]
                        : [],
                    updatedAt: Date(timeIntervalSince1970: 1_700_000_000 + Double(number)),
                    mergedAt: nil
                )
            },
            membershipKnown: membershipKnown,
            progress: nil,
            incompleteSources: incompleteSources
        )
    }

    private func round(_ evaluations: [SavedViewEvaluation]) -> SavedViewsEvaluation {
        SavedViewsEvaluation(generatedAt: Date(timeIntervalSince1970: 1_700_001_000), views: evaluations)
    }

    private func ref(_ number: Int) -> SavedViewRowRef {
        SavedViewRowRef(repository: "sampleorg/sampleorg", number: number)
    }

    // MARK: - The three columns

    /// Nil means one thing: this round has no evaluation for the view. An evaluated but empty
    /// view must come back with empty lists rather than nil, or "nothing here" and "no answer yet"
    /// become the same drawing.
    func testNoEvaluationIsNilButAnEvaluatedEmptyViewIsNot() {
        let (model, coordinator, _) = makeModel()
        coordinator.update(views: [definition("alpha"), definition("beta")], evaluation: round([evaluation("beta", prs: [])]), load: .received)

        XCTAssertNil(model.columns(for: "alpha"))

        let empty = model.columns(for: "beta")
        XCTAssertNotNil(empty)
        XCTAssertEqual(empty?.phase, .ready)
        XCTAssertEqual(empty?.rows, [])
        XCTAssertNil(empty?.detail)
    }

    /// The left column comes from the same switcher the menu bar uses, so a view cannot appear in
    /// one surface's list and not the other's.
    func testLeftColumnMatchesTheSwitcher() {
        let (model, coordinator, _) = makeModel()
        coordinator.update(views: [definition("alpha"), definition("beta")], evaluation: round([evaluation("alpha", prs: [1]), evaluation("beta", prs: [2])]), load: .received)

        XCTAssertEqual(model.columns(for: "alpha")?.views, coordinator.switcherItems(on: .workspace))
        XCTAssertEqual(model.columns(for: "alpha")?.views.map(\.viewID), ["alpha", "beta"])
    }

    // MARK: - The open row

    /// Opening a row fills the third column with that row, taken from this round's answer.
    func testOpeningARowFillsTheThirdColumn() {
        let (model, coordinator, _) = makeModel()
        coordinator.update(views: [definition("alpha")], evaluation: round([evaluation("alpha", prs: [1, 2])]), load: .received)

        XCTAssertNil(model.columns(for: "alpha")?.detail)

        model.open(ref(2), in: "alpha")

        XCTAssertEqual(model.columns(for: "alpha")?.detail?.ref, ref(2))
        model.closeDetail(in: "alpha")
        XCTAssertNil(model.columns(for: "alpha")?.detail)
    }

    /// The detail is resolved against the row list every time, so a row the list no longer shows
    /// closes the third column instead of leaving a stale copy on screen.
    func testAnOpenRowThatLeavesTheListClosesTheDetail() {
        let (model, coordinator, _) = makeModel()
        coordinator.update(views: [definition("alpha")], evaluation: round([evaluation("alpha", prs: [1, 2])]), load: .received)
        model.open(ref(2), in: "alpha")
        XCTAssertEqual(model.columns(for: "alpha")?.detail?.ref, ref(2))

        // The next round simply no longer contains PR 2: nothing here knows about filters or
        // refreshes, only about what the adapter was handed.
        coordinator.update(views: [definition("alpha")], evaluation: round([evaluation("alpha", prs: [1])]), load: .received)

        XCTAssertNil(model.columns(for: "alpha")?.detail)
        XCTAssertEqual(model.columns(for: "alpha")?.rows.map(\.ref.number), [1])
    }

    /// One view's open row must not open in another view: switching in the left column is a
    /// different list, and carrying the selection across would show a row the user never opened.
    func testTheOpenRowIsScopedToOneView() {
        let (model, coordinator, _) = makeModel()
        coordinator.update(
            views: [definition("alpha"), definition("beta")],
            evaluation: round([evaluation("alpha", prs: [1]), evaluation("beta", prs: [1])]),
            load: .received
        )

        model.open(ref(1), in: "alpha")

        XCTAssertEqual(model.columns(for: "alpha")?.detail?.ref, ref(1))
        XCTAssertNil(model.columns(for: "beta")?.detail)
    }

    func testColumnsPreserveUnknownIncompleteAndFailedPhases() {
        let (model, coordinator, _) = makeModel()
        let views = [definition("alpha"), definition("beta")]
        let answer = round([evaluation("alpha", prs: [], membershipKnown: false),
                            evaluation("beta", prs: [1], incompleteSources: ["ci"])])
        coordinator.update(views: views, evaluation: answer, load: .received)
        XCTAssertEqual(model.columns(for: "alpha")?.phase, .membershipUnknown)
        XCTAssertEqual(model.columns(for: "beta")?.phase, .incomplete(["ci"]))
        XCTAssertEqual(model.columns(for: "beta")?.rows.map(\.ref.number), [1])

        coordinator.update(views: views, evaluation: answer, load: .failed("read failed"))
        XCTAssertEqual(model.columns(for: "beta")?.phase, .failed("read failed"))
        coordinator.update(views: views, evaluation: nil, load: .failed("no catalog"))
        XCTAssertNil(model.columns(for: "beta"))
        XCTAssertEqual(model.unevaluatedPhase, .failed("no catalog"))
    }

    func testPanelFilterAndPinsInvalidateAnOpenWorkspaceWithoutANewRound() {
        let (model, coordinator, controller) = makeModel()
        coordinator.update(views: [definition("alpha")], evaluation: round([evaluation("alpha", prs: [1, 2])]), load: .received)
        model.open(ref(2), in: "alpha")
        let beforePin = model.revision
        controller.togglePin(ref(1), in: "alpha")
        XCTAssertGreaterThan(model.revision, beforePin)
        XCTAssertEqual(model.columns(for: "alpha")?.rows.map(\.ref.number), [1, 2])

        let beforeFilter = model.revision
        controller.setFilter(SavedViewQuickFilter(text: "1"), for: "alpha")
        XCTAssertGreaterThan(model.revision, beforeFilter)
        XCTAssertEqual(model.columns(for: "alpha")?.rows.map(\.ref.number), [1])
        XCTAssertEqual(model.columns(for: "alpha")?.views.first?.hasFilter, true)
        XCTAssertNil(model.columns(for: "alpha")?.detail)
    }

    func testTeamOpsSetupComesFromTheRoundAndDisappearsWithTheTeamRound() {
        let (model, _, _) = makeModel()
        XCTAssertNil(model.teamOpsSetup, "no round, no setup guide — a personal profile never sees it")

        model.setTeamOpsRound(SavedViewWorkspaceModel.TeamOpsRound(
            profileID: "team",
            teamContext: TeamContext(memberSource: .manual, members: []),
            allPRs: [],
            openSetComplete: true,
            rules: BlockerRules(),
            syncOutcome: .notAttempted,
            now: Date(timeIntervalSince1970: 1_700_000_000),
            calendar: Calendar(identifier: .gregorian),
            profileKind: .team,
            views: BuiltinViews.normalized([])
        ))
        let beforeSetup = model.teamOpsSetup
        XCTAssertEqual(beforeSetup?.needsOnboarding, true)
        XCTAssertEqual(beforeSetup?.hasTeamViews, false)

        model.setTeamOpsRound(SavedViewWorkspaceModel.TeamOpsRound(
            profileID: "team",
            teamContext: TeamContext(
                memberSource: .manual,
                members: [TeamMemberEntry(login: "alice")]
            ),
            allPRs: [],
            openSetComplete: true,
            rules: BlockerRules(),
            syncOutcome: .notAttempted,
            now: Date(timeIntervalSince1970: 1_700_000_000),
            calendar: Calendar(identifier: .gregorian),
            profileKind: .team,
            views: RecommendedViews.applying(to: BuiltinViews.normalized([]), preset: .team)
        ))
        XCTAssertEqual(model.teamOpsSetup?.needsOnboarding, false)
        XCTAssertEqual(model.teamOpsSetup?.hasPullRequests, false,
                       "configured with no PRs is a different state from not configured")

        model.setTeamOpsRound(nil)
        XCTAssertNil(model.teamOpsSetup)
    }

    /// The Command Palette filters cached rows with the same quick filter the workspace draws
    /// with, so the row it hands over always opens a detail in the view that owns the hit.
    func testPaletteRowOpensADetailInTheOwningViewWithTheQuickFilterApplied() {
        let (model, coordinator, controller) = makeModel()
        let views = [definition("alpha"), definition("beta")]
        let alphaEvaluation = evaluation("alpha", prs: [1, 2])
        let betaEvaluation = evaluation("beta", prs: [1, 2])
        coordinator.update(
            views: views,
            evaluation: round([alphaEvaluation, betaEvaluation]),
            load: .received
        )
        controller.setFilter(SavedViewQuickFilter(text: "2"), for: "alpha")

        let filters = Dictionary(
            uniqueKeysWithValues: views.map { ($0.id, controller.filter(for: $0.id)) }
        )
        let input = SavedViewPaletteInput(
            views: views,
            evaluations: ["alpha": alphaEvaluation, "beta": betaEvaluation],
            filters: filters
        )
        let result = SavedViewCommandPalette.resolve("PR 1", input: input)
        XCTAssertEqual(result.entries.count, 1)
        guard case .openPR(let viewID, let repository, let number) = result.entries.first?.action else {
            return XCTFail("expected a PR result, got \(String(describing: result.entries.first?.action))")
        }
        XCTAssertEqual(viewID, "beta", "alpha's quick filter hides #1, so beta owns the hit")

        // The real wiring: the palette's action opens a detail through the workspace model.
        let opened = SavedViewRowRef(repository: repository, number: number)
        model.selectWorkspace(viewID)
        model.open(opened, in: viewID)
        XCTAssertEqual(model.columns(for: viewID)?.detail?.ref, opened)

        model.open(opened, in: "alpha")
        XCTAssertNil(
            model.columns(for: "alpha")?.detail,
            "alpha hides #1 behind its quick filter — the reason the palette did not hand it alpha"
        )
    }

    /// A palette `ms` hit on a cached-only milestone narrows the aggregate to that section; any
    /// other view selection clears the focus again.
    func testMilestoneSectionFocusNarrowsTheAggregateAndClearsOnAnotherView() {
        let (model, _, _) = makeModel()
        let first = MilestoneSectionViewData(
            id: "milestone:sampleorg/sampleorg#1", repository: "SampleOrg/sampleorg", title: "1.0", dueOn: nil,
            openCount: 1, cachedOpenCount: nil, rows: [], isTracked: true
        )
        let second = MilestoneSectionViewData(
            id: "milestone:sampleorg/sampleorg#2", repository: "SampleOrg/sampleorg", title: "2.0", dueOn: nil,
            openCount: 0, cachedOpenCount: nil, rows: [], isTracked: false
        )
        model.setMilestones(
            MilestoneViewData(
                sections: [first, second],
                unplacedRowCount: 0,
                droppedTrackedMilestones: 0,
                excludedClosedMilestones: 0
            ),
            profileID: "profile-a"
        )
        XCTAssertEqual(model.milestones(for: BuiltinViews.milestonesID)?.sections.map(\.id), [first.id, second.id])

        model.focusMilestoneSection(sectionID: second.id, title: second.title)
        XCTAssertEqual(model.milestones(for: BuiltinViews.milestonesID)?.sections.map(\.id), [second.id])
        XCTAssertEqual(
            model.milestoneSectionFocus,
            SavedViewWorkspaceModel.MilestoneSectionFocus(sectionID: second.id, title: second.title)
        )
        XCTAssertTrue(model.hasMilestoneFilter(for: BuiltinViews.milestonesID))

        model.clearMilestoneSectionFocus()
        XCTAssertEqual(model.milestones(for: BuiltinViews.milestonesID)?.sections.count, 2)
        XCTAssertFalse(model.hasMilestoneFilter(for: BuiltinViews.milestonesID))

        model.focusMilestoneSection(sectionID: second.id, title: second.title)
        model.selectWorkspace("alpha")
        XCTAssertNil(model.milestoneSectionFocus, "selecting a view starts a fresh landing")
        XCTAssertEqual(model.milestones(for: BuiltinViews.milestonesID)?.sections.count, 2)

        model.focusMilestoneSection(sectionID: second.id, title: second.title)
        model.setMilestones(
            MilestoneViewData(
                sections: [first, second],
                unplacedRowCount: 0,
                droppedTrackedMilestones: 0,
                excludedClosedMilestones: 0
            ),
            profileID: "profile-b"
        )
        XCTAssertNil(model.milestoneSectionFocus, "another profile's section must not narrow this profile's aggregate")
        XCTAssertEqual(model.milestones(for: BuiltinViews.milestonesID)?.sections.map(\.id), [first.id, second.id])
    }

}
