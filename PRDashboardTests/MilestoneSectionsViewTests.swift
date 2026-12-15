import XCTest
@testable import PRDashboard

@MainActor
final class MilestoneSectionsViewTests: XCTestCase {
    private let now = ISO8601DateFormatter().date(from: "2026-12-15T12:00:00Z")!
    private var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        return calendar
    }

    private func row(
        _ repo: String,
        _ number: Int,
        updatedAt: Date? = nil,
        isBlocked: Bool = false
    ) -> MilestoneRowViewData {
        MilestoneRowViewData(
            identity: "\(repo)#\(number)".lowercased(),
            repository: repo,
            number: number,
            snapshot: LocalPRSnapshot(
                id: number, section: .authored, repository: repo, number: number, title: "PR \(number)",
                author: "ann", url: "https://example.com", state: "open", isDraft: false,
                isPinned: false, hasBaseConflicts: false, unresolvedCount: 0, ciStatus: nil,
                checkSuccessCount: 0, checkFailureCount: 0, checkPendingCount: 0, ciIsRunning: false,
                approvalCount: 0, changesRequestedCount: nil, myReviewStatus: nil, jiraTicket: nil,
                ciWorkflows: nil, updatedAt: updatedAt ?? now, mergedAt: nil
            ),
            isBlocked: isBlocked
        )
    }

    private func localSnapshot(
        _ repo: String,
        _ number: Int,
        updatedAt: Date? = nil
    ) -> LocalPRSnapshot {
        LocalPRSnapshot(
            id: number, section: .authored, repository: repo, number: number, title: "PR \(number)",
            author: "ann", url: "https://example.com", state: "OPEN", isDraft: false,
            isPinned: false, hasBaseConflicts: false, unresolvedCount: 0, ciStatus: nil,
            checkSuccessCount: 0, checkFailureCount: 0, checkPendingCount: 0, ciIsRunning: false,
            approvalCount: 0, changesRequestedCount: nil, myReviewStatus: nil, jiraTicket: nil,
            milestoneTitle: "3.10.0", milestoneKnown: true, ciWorkflows: nil,
            updatedAt: updatedAt ?? now, mergedAt: nil
        )
    }

    private func pullRequest(owner: String, name: String, number: Int) -> PullRequest {
        let date = Date(timeIntervalSince1970: 1_000)
        return PullRequest(
            id: number, number: number, title: "t", author: "someone", authorAvatarURL: nil,
            repositoryOwner: owner, repositoryName: name,
            url: URL(string: "https://example.invalid/\(owner)/\(name)/pull/\(number)")!,
            state: .open, isDraft: false, createdAt: date, updatedAt: date,
            mergedAt: nil, body: nil, conversationComments: [], lastCommitAt: date,
            headCommitOid: "fixed-sha",
            reviewThreads: [], category: .authored, hasBaseConflicts: false, ciStatus: .success,
            checkSuccessCount: 1, checkFailureCount: 0, checkPendingCount: 0, githubCIState: "success",
            myLastReviewState: nil, myLastReviewAt: nil, reviewRequestedAt: nil,
            myThreadsAllResolved: false, approvalCount: 0, changesRequestedCount: 0, ciExtendedInfo: nil
        )
    }

    private func milestoneEvaluation() -> SavedViewEvaluation {
        SavedViewEvaluation(
            id: BuiltinViews.milestonesID,
            name: "Milestones",
            kind: SavedViewKind.builtin.rawValue,
            scope: SavedViewScope.personal.rawValue,
            isPinned: false,
            isHidden: false,
            lastSyncedAt: now,
            prs: [],
            membershipKnown: true,
            progress: nil,
            incompleteSources: []
        )
    }

    private func milestoneContext() -> (SavedViewsAppContext, URL) {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("milestone-wiring-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let definition = BuiltinViews.definitions.first { $0.id == BuiltinViews.milestonesID }!
        let context = SavedViewsAppContext.applyingFixture(
            SavedViewsFixtureSeed(
                views: [definition],
                evaluations: [BuiltinViews.milestonesID: milestoneEvaluation()],
                load: .received
            ),
            directory: directory,
            clock: { self.now }
        )
        return (context, directory)
    }

    func testCollapseStateIsIsolatedByProfileAndSectionID() {
        var state = MilestoneSectionCollapseState()
        state.toggle(profileID: "alpha", sectionID: "milestone:kong/kong#9")

        XCTAssertTrue(state.isCollapsed(profileID: "alpha", sectionID: "milestone:kong/kong#9"))
        XCTAssertFalse(state.isCollapsed(profileID: "beta", sectionID: "milestone:kong/kong#9"),
                       "another profile starts with its own fold state")
        XCTAssertFalse(state.isCollapsed(profileID: "alpha", sectionID: "milestone:kong/kong#10"))

        state.toggle(profileID: "alpha", sectionID: "milestone:kong/kong#9")
        XCTAssertFalse(state.isCollapsed(profileID: "alpha", sectionID: "milestone:kong/kong#9"))

        state.setCollapsed(true, profileID: "beta", sectionID: "milestone:kong/gateway#title:3.10.0")
        XCTAssertEqual(state.collapsedSectionIDs(profileID: "beta"),
                       ["milestone:kong/gateway#title:3.10.0"])
        XCTAssertTrue(state.collapsedSectionIDs(profileID: "alpha").isEmpty)
    }

    func testCollapseStateKeepsASectionFoldedWhenRoundsReorderSections() {
        var state = MilestoneSectionCollapseState()
        let firstOrder = ["milestone:kong/kong#9", "milestone:kong/kong#10"]
        state.toggle(profileID: "alpha", sectionID: firstOrder[1])

        let reordered = [firstOrder[1], firstOrder[0]]
        XCTAssertTrue(state.isCollapsed(profileID: "alpha", sectionID: reordered[0]))
        XCTAssertFalse(state.isCollapsed(profileID: "alpha", sectionID: reordered[1]))
    }

    func testDueLabelUsesTheInjectedNowAndCalendar() {
        let utc = calendar
        let today = ISO8601DateFormatter().date(from: "2026-12-15T09:00:00Z")!
        XCTAssertEqual(MilestoneDueLabel.text(dueOn: today, now: now, calendar: utc), "Due today")

        let tomorrow = ISO8601DateFormatter().date(from: "2026-12-16T23:00:00Z")!
        XCTAssertEqual(MilestoneDueLabel.text(dueOn: tomorrow, now: now, calendar: utc), "Due tomorrow")

        let inFive = ISO8601DateFormatter().date(from: "2026-12-20T01:00:00Z")!
        XCTAssertEqual(MilestoneDueLabel.text(dueOn: inFive, now: now, calendar: utc), "Due in 5d")

        let yesterday = ISO8601DateFormatter().date(from: "2026-12-14T23:00:00Z")!
        XCTAssertEqual(MilestoneDueLabel.text(dueOn: yesterday, now: now, calendar: utc), "Due 1d ago")

        XCTAssertNil(MilestoneDueLabel.text(dueOn: nil, now: now, calendar: utc))
    }

    func testViewDataCountsLocalRowsAndCachedTotalSeparately() {
        let section = MilestoneSectionViewData(
            id: "milestone:kong/kong#9",
            repository: "Kong/kong",
            title: "3.10.0",
            dueOn: now,
            openCount: 2,
            cachedOpenCount: 7,
            rows: [
                row("Kong/kong", 42, isBlocked: true),
                row("Kong/kong", 43)
            ],
            isTracked: true
        )
        XCTAssertEqual(section.openCount, 2, "header count is the local collected rows, not the cache")
        XCTAssertEqual(section.cachedOpenCount, 7, "the cached total stays separately available")
        XCTAssertEqual(section.blockedCount, 1)
        XCTAssertEqual(section.rows.map(\.identity), ["kong/kong#42", "kong/kong#43"])
    }

    func testGroupingIncompleteFlagCoversUnplacedRowsAndDroppedBindingsOnly() {
        let complete = MilestoneViewData(
            sections: [],
            unplacedRowCount: 0,
            droppedTrackedMilestones: 0,
            excludedClosedMilestones: 2
        )
        XCTAssertFalse(complete.groupingMayBeIncomplete,
                       "closed milestones omitted by evidence are not an incomplete grouping")

        let unplaced = MilestoneViewData(
            sections: [],
            unplacedRowCount: 3,
            droppedTrackedMilestones: 0,
            excludedClosedMilestones: 0
        )
        XCTAssertTrue(unplaced.groupingMayBeIncomplete)

        let dropped = MilestoneViewData(
            sections: [],
            unplacedRowCount: 0,
            droppedTrackedMilestones: 1,
            excludedClosedMilestones: 0
        )
        XCTAssertTrue(dropped.groupingMayBeIncomplete)
    }

    func testViewDataMapsBlockerLookupByNormalizedRowIdentity() {
        let blocker = SavedViewAPIBlocker(
            kind: "ci_failing", isBlocking: true, severity: 50, count: 1, since: now
        )
        let result = MilestoneSections.build(
            rows: [localSnapshot("Kong/Kong-EE", 42)],
            tracked: [MilestoneSections.TrackedMilestone(repository: "Kong/Kong-EE", title: "3.10.0")],
            evaluations: [
                "Kong/Kong-EE#42": SavedViewEvaluationInput(
                    stageRaw: "blocked",
                    actorRaw: "me",
                    blockers: [blocker]
                )
            ],
            isBlocked: { _ in true }
        )
        let data = MilestoneViewData(result)
        XCTAssertEqual(data.sections.first?.repository, "Kong/Kong-EE")
        XCTAssertEqual(data.sections.first?.cachedOpenCount, nil)
        XCTAssertEqual(data.sections.first?.rows.first?.blockers, [blocker])
        XCTAssertEqual(data.sections.first?.rows.first?.savedViewRow.stage, .blocked)
        XCTAssertEqual(data.sections.first?.rows.first?.savedViewRow.actor, .me)
        XCTAssertEqual(data.sections.first?.blockedCount, 1)
    }

    func testQuickFilterNarrowsSectionRowsAndClearingRestoresAll() {
        let data = MilestoneViewData(
            sections: [
                MilestoneSectionViewData(
                    id: "milestone:kong/kong#9",
                    repository: "Kong/kong",
                    title: "3.10.0",
                    dueOn: nil,
                    openCount: 2,
                    cachedOpenCount: 7,
                    rows: [row("Kong/kong", 42), row("Kong/kong", 43)],
                    isTracked: true
                )
            ],
            unplacedRowCount: 0,
            droppedTrackedMilestones: 0,
            excludedClosedMilestones: 0
        )
        let filtered = data.filtered(by: SavedViewQuickFilter(text: "42"))
        XCTAssertEqual(filtered.sections.first?.rows.map(\.number), [42])
        XCTAssertEqual(filtered.sections.first?.openCount, 1,
                       "filtering narrows the section's rows and its header count together")

        let cleared = data.filtered(by: SavedViewQuickFilter())
        XCTAssertEqual(cleared.sections.first?.rows.map(\.number), [42, 43])

        let priority = data.filtered(
            by: SavedViewQuickFilter(),
            priorityIdentities: [PullRequestIdentity(repository: "KONG/KONG", number: 43)]
        )
        XCTAssertEqual(priority.sections.first?.rows.map(\.number), [43])
    }

    func testMilestoneRowsResolveThroughExistingNativeLookupAndCarryBlockers() {
        let index = SavedViewRowSnapshotLookup.index(
            PRList(
                lastUpdated: now,
                pullRequests: [pullRequest(owner: "Kong", name: "Kong-EE", number: 42)],
                mentionedPullRequests: [],
                directMentionPullRequests: [],
                mergedPullRequests: [],
                isLoading: false,
                error: nil
            )
        )
        let snapshot = localSnapshot("Kong/Kong-EE", 42)
        let blocker = SavedViewAPIBlocker(
            kind: "ci_failing", isBlocking: true, severity: 50, count: 1, since: now
        )
        let row = MilestoneRowViewData(
            identity: "kong/kong-ee#42",
            repository: "Kong/Kong-EE",
            number: 42,
            snapshot: snapshot,
            isBlocked: true,
            blockers: [blocker],
            stageRaw: PRStage.blocked.rawValue,
            actorRaw: NextActor.me.rawValue
        )
        let saved = row.savedViewRow
        XCTAssertEqual(
            index.pullRequest(repository: row.snapshot.repository, number: row.number)?.number,
            42,
            "the production lookup must receive the snapshot's repository spelling verbatim"
        )
        XCTAssertEqual(saved.stage, .blocked)
        XCTAssertEqual(saved.blockers, [blocker])
        XCTAssertEqual(saved.ref.repository, "Kong/Kong-EE")
    }

    func testStageActorAndPinStateComeFromTheRoundInputAndProfilePinOrder() {
        let result = MilestoneSections.build(
            rows: [localSnapshot("Kong/kong", 42), localSnapshot("Kong/kong", 43)],
            tracked: [MilestoneSections.TrackedMilestone(repository: "Kong/kong", title: "3.10.0")],
            evaluations: [
                "Kong/kong#42": SavedViewEvaluationInput(
                    stageRaw: PRStage.blocked.rawValue,
                    actorRaw: NextActor.me.rawValue,
                    blockers: [
                        SavedViewAPIBlocker(
                            kind: "ci_failing", isBlocking: true, severity: 50, count: 1, since: now
                        )
                    ]
                ),
                "Kong/kong#43": SavedViewEvaluationInput(
                    stageRaw: PRStage.ready.rawValue,
                    actorRaw: NextActor.author.rawValue,
                    blockers: []
                )
            ],
            isBlocked: { $0.number == 42 }
        )
        let data = MilestoneViewData(result)
        let ref42 = SavedViewRowRef(repository: "Kong/kong", number: 42)
        let shown = data.filtered(
            by: SavedViewQuickFilter(stages: [PRStage.blocked.rawValue], actors: [NextActor.me.rawValue]),
            pinOrder: SavedViewPinOrder(pinned: [ref42])
        )
        XCTAssertEqual(shown.sections.first?.rows.map(\.number), [42])
        XCTAssertEqual(shown.sections.first?.rows.first?.savedViewRow.isPinned, true)

        let cleared = data.filtered(by: SavedViewQuickFilter())
        XCTAssertEqual(cleared.sections.first?.rows.map(\.number), [42, 43])
        XCTAssertEqual(cleared.sections.first?.rows.first?.savedViewRow.isPinned, false)
    }

    func testBothSurfaceLookupsResolveTheSameMilestoneRowWithoutChangingSpelling() {
        let list = PRList(
            lastUpdated: now,
            pullRequests: [pullRequest(owner: "Kong", name: "Kong-EE", number: 42)],
            mentionedPullRequests: [],
            directMentionPullRequests: [],
            mergedPullRequests: [],
            isLoading: false,
            error: nil
        )
        let index = SavedViewRowSnapshotLookup.index(list)
        let snapshot = localSnapshot("Kong/Kong-EE", 42)
        let row = MilestoneRowViewData(
            identity: "kong/kong-ee#42",
            repository: "Kong/Kong-EE",
            number: 42,
            snapshot: snapshot,
            isBlocked: false
        ).savedViewRow

        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("milestone-lookup-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let controller = SavedViewUIStateController(store: SavedViewUIStateStore(directory: directory))
        controller.load()
        let coordinator = SavedViewsUICoordinator(controller: controller)
        let workspace = SavedViewWorkspaceModel(coordinator: coordinator)
        workspace.setRowIndex(index)
        XCTAssertEqual(workspace.matchedPR(for: row)?.number, 42,
                       "Workspace reuses the round's native lookup for milestone rows")

        let definition = BuiltinViews.definitions.first { $0.id == BuiltinViews.milestonesID }!
        let context = SavedViewsAppContext.applyingFixture(
            SavedViewsFixtureSeed(
                views: [definition],
                evaluations: [BuiltinViews.milestonesID: milestoneEvaluation()],
                load: .received
            ),
            rows: list,
            directory: directory
        )
        let panel = context.panelContext(openViewsSettings: {})
        XCTAssertEqual(
            panel.snapshotRow?(snapshot.repository, snapshot.number)?.number,
            42,
            "the menu bar panel uses the same lookup as All for milestone rows"
        )
    }

    func testMilestonesTravelWithTheRoundFilterAndClearOnProfileSwitch() {
        let (context, directory) = milestoneContext()
        defer { try? FileManager.default.removeItem(at: directory) }
        context.activateProfile("profile-a", profileCount: 2, behaviors: [:])

        let data = MilestoneViewData(
            sections: [
                MilestoneSectionViewData(
                    id: "milestone:kong/kong#9",
                    repository: "Kong/kong",
                    title: "3.10.0",
                    dueOn: nil,
                    openCount: 2,
                    cachedOpenCount: nil,
                    rows: [row("Kong/kong", 42), row("Kong/kong", 43)],
                    isTracked: true
                )
            ],
            unplacedRowCount: 1,
            droppedTrackedMilestones: 0,
            excludedClosedMilestones: 0
        )
        let evaluation = SavedViewsEvaluation(
            generatedAt: now,
            views: [milestoneEvaluation()]
        )
        context.refresh(evaluation: evaluation, milestones: data)

        XCTAssertEqual(context.workspace.activeMilestoneProfileID, "profile-a")
        let sections = context.workspace.milestones(for: BuiltinViews.milestonesID)
        XCTAssertEqual(sections?.sections.first?.rows.map(\.number), [42, 43])
        XCTAssertEqual(sections?.groupingMayBeIncomplete, true,
                       "unread milestone evidence must keep the incomplete notice visible")

        let panel = context.panelContext(openViewsSettings: {})
        XCTAssertEqual(panel.profileID(), "profile-a")
        XCTAssertEqual(panel.milestones().sections.first?.rows.map(\.number), [42, 43])

        panel.controller.setFilter(SavedViewQuickFilter(text: "42"), for: BuiltinViews.milestonesID)
        XCTAssertEqual(
            context.workspace.milestones(for: BuiltinViews.milestonesID)?.sections.first?.rows.map(\.number),
            [42]
        )
        panel.controller.clearFilter(for: BuiltinViews.milestonesID)
        XCTAssertEqual(
            context.workspace.milestones(for: BuiltinViews.milestonesID)?.sections.first?.rows.map(\.number),
            [42, 43]
        )

        context.activateProfile("profile-b", profileCount: 2, behaviors: [:])
        XCTAssertEqual(context.workspace.activeMilestoneProfileID, "profile-b")
        XCTAssertEqual(context.workspace.milestones(for: BuiltinViews.milestonesID)?.sections.count, 0,
                       "a real profile switch clears the previous profile's sections before the next round")
    }
}
