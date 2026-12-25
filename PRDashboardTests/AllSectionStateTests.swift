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

    // MARK: - The bar's fixed All slot

    /// The cached round holds more than the sections draw: a filtered-out row and a view nobody
    /// pinned. The bar's All number is the union of what is on screen, not the cache's open count.
    func testAllSlotReadingCountsOnlyTheSectionsUnion() {
        let overview = project(
            pinning: ["blocked-view"],
            evaluations: [
                BuiltinViews.authoredID: evaluation(BuiltinViews.authoredID, [
                    row("sampleorg/gateway", 1), row("sampleorg/gateway", 2)
                ]),
                "blocked-view": evaluation("blocked-view", [row("sampleorg/gateway", 2), row("sampleorg/gateway", 3)]),
                // In the cache this round, in no All section.
                "custom-ready": evaluation("custom-ready", [row("sampleorg/gateway", 99)])
            ]
        )

        let reading = AllSlotReading.reading(for: overview)

        XCTAssertEqual(reading.count, 3)
        XCTAssertEqual(reading.coverage, .known)
        XCTAssertFalse(reading.hasSubFilter, "All has no sub-filter, so clicking its number cannot narrow anything")
        XCTAssertEqual(
            reading.countedIdentities,
            [PullRequestIdentity(repository: "sampleorg/gateway", number: 1),
             PullRequestIdentity(repository: "sampleorg/gateway", number: 2),
             PullRequestIdentity(repository: "sampleorg/gateway", number: 3)]
        )
    }

    /// One pull request in two sections is one pull request in the All number.
    func testAllSlotReadingCountsASharedPullRequestOnce() {
        let overview = project(
            pinning: ["blocked-view"],
            evaluations: [
                BuiltinViews.authoredID: evaluation(BuiltinViews.authoredID, [row("sampleorg/gateway", 7)]),
                "blocked-view": evaluation("blocked-view", [row("SampleOrg/Gateway", 7), row("sampleorg/gateway", 8)])
            ]
        )

        XCTAssertEqual(overview.sections.map { $0.count.total }, [1, 2])
        XCTAssertEqual(AllSlotReading.reading(for: overview).count, 2)
    }

    /// Partial stays a partial number with incomplete coverage; unknown is no number at all.
    func testAllSlotReadingKeepsPartialAndUnknownApart() {
        let partial = project(
            pinning: ["blocked-view"],
            evaluations: [
                BuiltinViews.authoredID: evaluation(BuiltinViews.authoredID, [row("sampleorg/gateway", 1)]),
                "blocked-view": evaluation("blocked-view", [row("sampleorg/gateway", 2)], incompleteSources: ["search"])
            ]
        )
        let partialReading = AllSlotReading.reading(for: partial)
        XCTAssertEqual(partial.total, .incomplete(partial: 2))
        XCTAssertEqual(partialReading.count, 2)
        XCTAssertEqual(partialReading.coverage, .incomplete)

        let unknown = project(
            pinning: ["blocked-view"],
            evaluations: [
                BuiltinViews.authoredID: evaluation(BuiltinViews.authoredID, [row("sampleorg/gateway", 1)]),
                "blocked-view": evaluation("blocked-view", [], membershipKnown: false)
            ]
        )
        let unknownReading = AllSlotReading.reading(for: unknown)
        XCTAssertEqual(unknown.total, .unknown)
        XCTAssertNil(unknownReading.count, "not knowing a section's PRs must not draw a smaller, final-looking number")
        XCTAssertEqual(unknownReading.coverage, .incomplete)
        XCTAssertTrue(unknownReading.countedIdentities.isEmpty)
    }

    /// The rail draws `AllSlotReading`'s coverage too: a partial union reads `2+`, never the same
    /// digits as a complete `2`, and an unknown one draws no number.
    func testAllSlotCountTextMarksPartialAndOmitsUnknown() {
        let slots = PinnedSlots(
            pinning: ["blocked-view"],
            fixed: PinnedSlots.allID,
            resolving: { $0 == "blocked-view" }
        )
        func allSlotText(_ overview: AllOverview) -> String? {
            SavedViewsRail.items(
                slots: slots,
                isPreview: false,
                title: { $0 },
                reading: { id in id == PinnedSlots.allID ? AllSlotReading.reading(for: overview) : nil },
                isSubFilterOn: { _ in false }
            ).first { $0.id == PinnedSlots.allID }?.countText
        }

        let complete = project(
            pinning: ["blocked-view"],
            evaluations: [
                BuiltinViews.authoredID: evaluation(BuiltinViews.authoredID, [row("sampleorg/gateway", 1)]),
                "blocked-view": evaluation("blocked-view", [row("sampleorg/gateway", 2)])
            ]
        )
        XCTAssertEqual(allSlotText(complete), "2")

        let partial = project(
            pinning: ["blocked-view"],
            evaluations: [
                BuiltinViews.authoredID: evaluation(BuiltinViews.authoredID, [row("sampleorg/gateway", 1)]),
                "blocked-view": evaluation("blocked-view", [row("sampleorg/gateway", 2)], incompleteSources: ["search"])
            ]
        )
        XCTAssertEqual(allSlotText(partial), "2+")

        let unknown = project(
            pinning: ["blocked-view"],
            evaluations: [
                BuiltinViews.authoredID: evaluation(BuiltinViews.authoredID, [row("sampleorg/gateway", 1)]),
                "blocked-view": evaluation("blocked-view", [], membershipKnown: false)
            ]
        )
        XCTAssertNil(allSlotText(unknown), "an unknown union draws no number on the bar; the summary line says so")

        let many = project(
            pinning: ["blocked-view"],
            kind: .team,
            evaluations: [
                "blocked-view": evaluation(
                    "blocked-view",
                    (1...100).map { row("sampleorg/gateway", $0) },
                    incompleteSources: ["search"]
                )
            ]
        )
        XCTAssertEqual(allSlotText(many), "99+", "the shared cap already ends in +; a partial big number must not read 99++")
    }

    // MARK: - All's local search

    /// The panel's field narrows every section, and the header number is what is left under it, so
    /// a section can never say "2 PRs" above a single row.
    func testSearchNarrowsEachSectionAndItsHeaderCount() {
        let overview = project(
            pinning: ["blocked-view"],
            evaluations: [
                BuiltinViews.authoredID: evaluation(BuiltinViews.authoredID, [
                    row("sampleorg/gateway", 1), row("sampleorg/gateway", 2)
                ]),
                "blocked-view": evaluation("blocked-view", [row("sampleorg/gateway", 2), row("sampleorg/gateway", 3)])
            ]
        )

        let filtered = AllOverviewSearch.filtered(overview, query: "#2") { _ in nil }

        XCTAssertEqual(filtered.sections.map(\.viewID), [BuiltinViews.authoredID, "blocked-view"],
                       "a section with a matching row stays in place")
        XCTAssertEqual(filtered.sections.map { $0.count.total }, [1, 1])
        XCTAssertEqual(filtered.sections.map { $0.rows.map(\.ref.number) }, [[2], [2]])
        XCTAssertEqual(filtered.total, .complete(1), "the shared row is one PR in the All number")
    }

    /// A section the round answered drops out when nothing matches: an empty heading would read as
    /// a section that matched. Clearing the field restores the round exactly.
    func testSearchDropsAnUnmatchedSectionAndClearingRestoresTheRound() {
        let overview = project(
            pinning: ["blocked-view"],
            evaluations: [
                BuiltinViews.authoredID: evaluation(BuiltinViews.authoredID, [row("sampleorg/gateway", 1)]),
                "blocked-view": evaluation("blocked-view", [row("sampleorg/other", 9)])
            ]
        )

        let filtered = AllOverviewSearch.filtered(overview, query: "gateway") { _ in nil }
        XCTAssertEqual(filtered.sections.map(\.viewID), [BuiltinViews.authoredID])

        XCTAssertEqual(AllOverviewSearch.filtered(overview, query: "") { _ in nil }, overview)
        XCTAssertEqual(AllOverviewSearch.filtered(overview, query: "   ") { _ in nil }, overview,
                       "whitespace is not a query")
        XCTAssertFalse(AllOverviewSearch.isActive("  \n"))
    }

    /// A row whose pull request this round read is matched with the list's own predicate — its live
    /// title, repository, author and number — not with the saved row's copied text.
    func testSearchMatchesARowByItsLivePullRequest() {
        let overview = project(
            pinning: [],
            evaluations: [
                BuiltinViews.authoredID: evaluation(BuiltinViews.authoredID, [row("sampleorg/gateway", 7)])
            ]
        )
        let live = pullRequest(number: 7, title: "Refactor the limiter")

        let filtered = AllOverviewSearch.filtered(overview, query: "limiter") { _ in live }
        XCTAssertEqual(filtered.sections.flatMap(\.rows).map(\.ref.number), [7])

        let unmatched = AllOverviewSearch.filtered(overview, query: "gateway#7") { _ in live }
        XCTAssertTrue(unmatched.sections.isEmpty,
                      "the live row has no text 'gateway#7'; only its own fields are searched")
    }

    /// An unanswered section keeps its unknown count and the total stays unknown: the search cannot
    /// turn "not read" into "no match".
    func testSearchKeepsAnUnansweredSectionUnknown() {
        let overview = project(
            pinning: ["blocked-view"],
            evaluations: [
                BuiltinViews.authoredID: evaluation(BuiltinViews.authoredID, [row("sampleorg/gateway", 1)]),
                "blocked-view": evaluation("blocked-view", [], membershipKnown: false)
            ]
        )

        let filtered = AllOverviewSearch.filtered(overview, query: "gateway") { _ in nil }

        XCTAssertEqual(filtered.sections.map(\.viewID), [BuiltinViews.authoredID, "blocked-view"])
        XCTAssertNil(filtered.sections.last?.count.total, "an unknown count is not narrowed to zero")
        XCTAssertEqual(filtered.total, .unknown)
    }

    /// A facet selection narrows All through the same predicate the list used, with no query at
    /// all: a selected chip that changed nothing would be a filter the panel did not apply.
    func testFacetSelectionNarrowsAllWithoutAQuery() {
        let overview = project(
            pinning: [],
            evaluations: [
                BuiltinViews.authoredID: evaluation(BuiltinViews.authoredID, [
                    row("sampleorg/gateway", 7), row("sampleorg/gateway", 8)
                ])
            ]
        )
        let success = pullRequest(number: 7, title: "Refactor the limiter")
        let keeping: (SavedViewRow) -> PullRequest? = { row in
            row.ref.number == 7 ? success : nil
        }

        XCTAssertTrue(AllOverviewSearch.isActive("", selections: [.ciStatus: [CIStatus.success.rawValue]]))
        let filtered = AllOverviewSearch.filtered(
            overview,
            query: "",
            selections: [.ciStatus: [CIStatus.success.rawValue]],
            pullRequest: keeping
        )
        XCTAssertEqual(filtered.sections.flatMap(\.rows).map(\.ref.number), [7],
                       "PR 8 is unassociated, so it cannot satisfy a facet selection")

        let none = AllOverviewSearch.filtered(
            overview,
            query: "",
            selections: [.ciStatus: [CIStatus.failure.rawValue]],
            pullRequest: keeping
        )
        XCTAssertTrue(none.sections.isEmpty)
        XCTAssertEqual(none.total, .complete(0))
    }

    /// `.incomplete` had rows and may be missing some: zero matches is "none in what was read",
    /// so the section stays and the total stays partial instead of reading as a complete zero.
    func testIncompleteSectionSurvivesAnUnmatchedQuery() {
        let overview = project(
            pinning: ["blocked-view"],
            evaluations: [
                BuiltinViews.authoredID: evaluation(BuiltinViews.authoredID, [row("sampleorg/gateway", 1)]),
                "blocked-view": evaluation("blocked-view", [row("sampleorg/other", 9)], incompleteSources: ["search"])
            ]
        )

        let filtered = AllOverviewSearch.filtered(overview, query: "gateway") { _ in nil }

        XCTAssertEqual(filtered.sections.map(\.viewID), [BuiltinViews.authoredID, "blocked-view"])
        XCTAssertEqual(filtered.sections.last?.phase, .incomplete(["search"]))
        XCTAssertEqual(filtered.sections.last?.count.total, 0)
        XCTAssertEqual(filtered.total, .incomplete(partial: 1))
    }

    /// Milestones' child rows are searched too, and the aggregate's own heading follows them.
    func testSearchReachesMilestoneChildRows() {
        let overview = project(
            pinning: [BuiltinViews.milestonesID],
            kind: .team,
            evaluations: [
                BuiltinViews.milestonesID: evaluation(BuiltinViews.milestonesID, [])
            ],
            milestones: milestoneData([
                milestoneRow("sampleorg/gateway", 11, title: "Release A"),
                milestoneRow("sampleorg/gateway", 12, title: "Release B")
            ])
        )
        XCTAssertEqual(overview.sections.first?.count.total, 2)

        let filtered = AllOverviewSearch.filtered(overview, query: "Release B") { _ in nil }

        XCTAssertEqual(filtered.sections.first?.rows.map(\.ref.number), [12])
        XCTAssertEqual(filtered.sections.first?.count.total, 1)
        XCTAssertEqual(filtered.sections.first?.milestones?.sections.first?.rows.map(\.number), [12])
        XCTAssertEqual(filtered.total, .complete(1))
    }

    // MARK: - Fixtures

    private func project(
        pinning pattern: [String],
        kind: ProfileKind = .personal,
        evaluations: [String: SavedViewEvaluation],
        milestones: MilestoneViewData? = nil
    ) -> AllOverview {
        var views = BuiltinViews.normalized(BuiltinViews.definitions)
        for id in ["blocked-view", "custom-ready"] where !views.contains(where: { $0.id == id }) {
            views.append(SavedViewDefinition(
                id: id,
                name: id == "blocked-view" ? "Blocked" : "Ready",
                icon: "circle",
                kind: .search,
                source: SavedViewSource(query: "is:open")
            ))
        }
        let slots = PinnedSlots(
            pinning: pattern,
            fixed: PinnedSlots.allID,
            resolving: { id in views.contains { $0.id == id } }
        )
        return AllOverviewProjection.project(AllOverviewInput(
            profileID: profile,
            profileKind: kind,
            views: PinnedSlotsAdapter.applying(slots, to: views),
            evaluations: evaluations,
            milestones: milestones
        ))
    }

    private func evaluation(
        _ id: String,
        _ prs: [SavedViewEvaluationPR],
        membershipKnown: Bool = true,
        incompleteSources: [String] = []
    ) -> SavedViewEvaluation {
        SavedViewEvaluation(
            id: id,
            name: id,
            kind: "builtin",
            scope: "personal",
            isPinned: false,
            isHidden: false,
            lastSyncedAt: nil,
            prs: prs,
            membershipKnown: membershipKnown,
            progress: nil,
            incompleteSources: incompleteSources
        )
    }

    private func row(_ repository: String, _ number: Int) -> SavedViewEvaluationPR {
        SavedViewEvaluationPR(
            repository: repository,
            number: number,
            title: "\(repository)#\(number)",
            authorLogin: "octocat",
            url: URL(string: "https://github.com/\(repository)/pull/\(number)")!,
            stageRaw: PRStage.inReview.rawValue,
            actorRaw: NextActor.me.rawValue,
            blockers: [],
            updatedAt: Date(timeIntervalSince1970: 1_000),
            mergedAt: nil
        )
    }

    private func pullRequest(number: Int, title: String) -> PullRequest {
        let updatedAt = Date(timeIntervalSince1970: 1_000)
        return PullRequest(
            id: number,
            number: number,
            title: title,
            author: "octocat",
            authorAvatarURL: nil,
            repositoryOwner: "sampleorg",
            repositoryName: "gateway",
            url: URL(string: "https://github.com/sampleorg/gateway/pull/\(number)")!,
            state: .open,
            isDraft: false,
            createdAt: updatedAt.addingTimeInterval(-3_600),
            updatedAt: updatedAt,
            mergedAt: nil,
            body: nil,
            conversationComments: [],
            lastCommitAt: updatedAt,
            headCommitOid: "abc123",
            reviewThreads: [],
            category: .authored,
            hasBaseConflicts: false,
            ciStatus: .success,
            checkSuccessCount: 1,
            checkFailureCount: 0,
            checkPendingCount: 0,
            githubCIState: CIStatus.success.rawValue,
            myLastReviewState: nil,
            myLastReviewAt: nil,
            reviewRequestedAt: nil,
            myThreadsAllResolved: false,
            approvalCount: 0,
            changesRequestedCount: 0,
            ciExtendedInfo: nil
        )
    }

    private func milestoneRow(_ repository: String, _ number: Int, title: String) -> MilestoneRowViewData {
        let snapshot = LocalPRSnapshot(
            id: number,
            section: .authored,
            repository: repository,
            number: number,
            title: title,
            author: "octocat",
            url: "https://github.com/\(repository)/pull/\(number)",
            state: "OPEN",
            isDraft: false,
            isPinned: false,
            hasBaseConflicts: false,
            unresolvedCount: 0,
            ciStatus: nil,
            checkSuccessCount: 0,
            checkFailureCount: 0,
            checkPendingCount: 0,
            ciIsRunning: false,
            approvalCount: 0,
            changesRequestedCount: nil,
            myReviewStatus: nil,
            jiraTicket: nil,
            milestoneTitle: "Next release",
            milestoneKnown: true,
            ciWorkflows: nil,
            updatedAt: Date(timeIntervalSince1970: 1_000),
            mergedAt: nil
        )
        return MilestoneRowViewData(
            identity: "\(repository)#\(number)",
            repository: repository,
            number: number,
            snapshot: snapshot,
            isBlocked: false
        )
    }

    private func milestoneData(_ rows: [MilestoneRowViewData]) -> MilestoneViewData {
        MilestoneViewData(
            sections: [
                MilestoneSectionViewData(
                    id: "sampleorg/gateway#next-release",
                    repository: "sampleorg/gateway",
                    title: "Next release",
                    dueOn: nil,
                    openCount: rows.count,
                    cachedOpenCount: nil,
                    rows: rows,
                    isTracked: true
                )
            ],
            unplacedRowCount: 0,
            droppedTrackedMilestones: 0,
            excludedClosedMilestones: 0
        )
    }
}
