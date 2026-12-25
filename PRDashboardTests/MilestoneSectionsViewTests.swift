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

    private func pullRequest(
        owner: String,
        name: String,
        number: Int,
        title: String = "t",
        state: PRState = .open,
        updatedAt: Date? = nil,
        ciStatus: CIStatus = .success
    ) -> PullRequest {
        let date = updatedAt ?? Date(timeIntervalSince1970: 1_000)
        return PullRequest(
            id: number, number: number, title: title, author: "someone", authorAvatarURL: nil,
            repositoryOwner: owner, repositoryName: name,
            url: URL(string: "https://example.invalid/\(owner)/\(name)/pull/\(number)")!,
            state: state, isDraft: false, createdAt: date, updatedAt: date,
            mergedAt: nil, body: nil, conversationComments: [], lastCommitAt: date,
            headCommitOid: "fixed-sha",
            reviewThreads: [], category: .authored, hasBaseConflicts: false, ciStatus: ciStatus,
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
        state.toggle(profileID: "alpha", sectionID: "milestone:sampleorg/sampleorg#9")

        XCTAssertTrue(state.isCollapsed(profileID: "alpha", sectionID: "milestone:sampleorg/sampleorg#9"))
        XCTAssertFalse(state.isCollapsed(profileID: "beta", sectionID: "milestone:sampleorg/sampleorg#9"),
                       "another profile starts with its own fold state")
        XCTAssertFalse(state.isCollapsed(profileID: "alpha", sectionID: "milestone:sampleorg/sampleorg#10"))

        state.toggle(profileID: "alpha", sectionID: "milestone:sampleorg/sampleorg#9")
        XCTAssertFalse(state.isCollapsed(profileID: "alpha", sectionID: "milestone:sampleorg/sampleorg#9"))

        state.setCollapsed(true, profileID: "beta", sectionID: "milestone:sampleorg/gateway#title:3.10.0")
        XCTAssertEqual(state.collapsedSectionIDs(profileID: "beta"),
                       ["milestone:sampleorg/gateway#title:3.10.0"])
        XCTAssertTrue(state.collapsedSectionIDs(profileID: "alpha").isEmpty)
    }

    func testCollapseStateKeepsASectionFoldedWhenRoundsReorderSections() {
        var state = MilestoneSectionCollapseState()
        let firstOrder = ["milestone:sampleorg/sampleorg#9", "milestone:sampleorg/sampleorg#10"]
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
            id: "milestone:sampleorg/sampleorg#9",
            repository: "SampleOrg/sampleorg",
            title: "3.10.0",
            dueOn: now,
            openCount: 2,
            cachedOpenCount: 7,
            rows: [
                row("SampleOrg/sampleorg", 42, isBlocked: true),
                row("SampleOrg/sampleorg", 43)
            ],
            isTracked: true
        )
        XCTAssertEqual(section.openCount, 2, "header count is the local collected rows, not the cache")
        XCTAssertEqual(section.cachedOpenCount, 7, "the cached total stays separately available")
        XCTAssertEqual(section.blockedCount, 1)
        XCTAssertEqual(section.rows.map(\.identity), ["sampleorg/sampleorg#42", "sampleorg/sampleorg#43"])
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
            rows: [localSnapshot("SampleOrg/SampleOrg-EE", 42)],
            tracked: [MilestoneSections.TrackedMilestone(repository: "SampleOrg/SampleOrg-EE", title: "3.10.0")],
            evaluations: [
                "SampleOrg/SampleOrg-EE#42": SavedViewEvaluationInput(
                    stageRaw: "blocked",
                    actorRaw: "me",
                    blockers: [blocker]
                )
            ],
            isBlocked: { _ in true }
        )
        let data = MilestoneViewData(result)
        XCTAssertEqual(data.sections.first?.repository, "SampleOrg/SampleOrg-EE")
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
                    id: "milestone:sampleorg/sampleorg#9",
                    repository: "SampleOrg/sampleorg",
                    title: "3.10.0",
                    dueOn: nil,
                    openCount: 2,
                    cachedOpenCount: 7,
                    rows: [row("SampleOrg/sampleorg", 42), row("SampleOrg/sampleorg", 43)],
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
            priorityIdentities: [PullRequestIdentity(repository: "SAMPLEORG/SAMPLEORG", number: 43)]
        )
        XCTAssertEqual(priority.sections.first?.rows.map(\.number), [43])
    }

    func testMilestoneRowsResolveThroughExistingNativeLookupAndCarryBlockers() {
        let index = SavedViewRowSnapshotLookup.index(
            PRList(
                lastUpdated: now,
                pullRequests: [pullRequest(owner: "SampleOrg", name: "SampleOrg-EE", number: 42)],
                mentionedPullRequests: [],
                directMentionPullRequests: [],
                mergedPullRequests: [],
                isLoading: false,
                error: nil
            )
        )
        let snapshot = localSnapshot("SampleOrg/SampleOrg-EE", 42)
        let blocker = SavedViewAPIBlocker(
            kind: "ci_failing", isBlocking: true, severity: 50, count: 1, since: now
        )
        let row = MilestoneRowViewData(
            identity: "sampleorg/sampleorg-ee#42",
            repository: "SampleOrg/SampleOrg-EE",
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
        XCTAssertEqual(saved.ref.repository, "SampleOrg/SampleOrg-EE")
    }

    func testStageActorAndPinStateComeFromTheRoundInputAndProfilePinOrder() {
        let result = MilestoneSections.build(
            rows: [localSnapshot("SampleOrg/sampleorg", 42), localSnapshot("SampleOrg/sampleorg", 43)],
            tracked: [MilestoneSections.TrackedMilestone(repository: "SampleOrg/sampleorg", title: "3.10.0")],
            evaluations: [
                "SampleOrg/sampleorg#42": SavedViewEvaluationInput(
                    stageRaw: PRStage.blocked.rawValue,
                    actorRaw: NextActor.me.rawValue,
                    blockers: [
                        SavedViewAPIBlocker(
                            kind: "ci_failing", isBlocking: true, severity: 50, count: 1, since: now
                        )
                    ]
                ),
                "SampleOrg/sampleorg#43": SavedViewEvaluationInput(
                    stageRaw: PRStage.ready.rawValue,
                    actorRaw: NextActor.author.rawValue,
                    blockers: []
                )
            ],
            isBlocked: { $0.number == 42 }
        )
        let data = MilestoneViewData(result)
        let ref42 = SavedViewRowRef(repository: "SampleOrg/sampleorg", number: 42)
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
            pullRequests: [pullRequest(owner: "SampleOrg", name: "SampleOrg-EE", number: 42)],
            mentionedPullRequests: [],
            directMentionPullRequests: [],
            mergedPullRequests: [],
            isLoading: false,
            error: nil
        )
        let index = SavedViewRowSnapshotLookup.index(list)
        let snapshot = localSnapshot("SampleOrg/SampleOrg-EE", 42)
        let row = MilestoneRowViewData(
            identity: "sampleorg/sampleorg-ee#42",
            repository: "SampleOrg/SampleOrg-EE",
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
                    id: "milestone:sampleorg/sampleorg#9",
                    repository: "SampleOrg/sampleorg",
                    title: "3.10.0",
                    dueOn: nil,
                    openCount: 2,
                    cachedOpenCount: nil,
                    rows: [row("SampleOrg/sampleorg", 42), row("SampleOrg/sampleorg", 43)],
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

    // MARK: - Winning observation across card, filter and blocker order

    private func observationRow(
        _ number: Int,
        section: LocalPRSection,
        title: String,
        milestone: String?,
        milestoneKnown: Bool? = true,
        isDraft: Bool,
        updatedAt: Date,
        ciStatus: String? = nil,
        repository: String = "SampleOrg/sampleorg"
    ) -> LocalPRSnapshot {
        LocalPRSnapshot(
            id: number, section: section, repository: repository, number: number, title: title,
            author: "ann", url: "https://github.com/\(repository)/pull/\(number)",
            state: PRState.open.rawValue, isDraft: isDraft, isPinned: false,
            hasBaseConflicts: false, unresolvedCount: 0, ciStatus: ciStatus, checkSuccessCount: 0,
            checkFailureCount: 0, checkPendingCount: 0, ciIsRunning: false, approvalCount: 0,
            changesRequestedCount: nil, myReviewStatus: nil, jiraTicket: nil,
            milestoneTitle: milestone, milestoneKnown: milestoneKnown, ciWorkflows: nil,
            updatedAt: updatedAt, mergedAt: nil
        )
    }

    private func roundSnapshot(
        authored: [LocalPRSnapshot],
        mentioned: [LocalPRSnapshot]
    ) -> LocalSnapshot {
        LocalSnapshot(
            schemaVersion: LocalAPIProtocol.schemaVersion,
            generatedAt: now,
            app: LocalAppSnapshot(version: "1", build: "1", bundleIdentifier: "b"),
            auth: LocalAuthSnapshot(isAuthenticated: true, username: "viewer", method: "oauth"),
            refresh: LocalRefreshSnapshot(status: "idle", isLoading: false, lastUpdated: now, error: nil),
            rateLimit: LocalRateLimitSnapshot(limit: 5000, remaining: 4000, resetAt: now, isLow: false),
            summary: LocalSummarySnapshot(
                authored: authored.count, reviewRequests: 0, mentioned: mentioned.count,
                directMentions: 0, mergedLast24h: 0, totalUnresolved: 0, authoredUnresolved: 0,
                readyToMerge: 0, changesRequested: 0, ciFailing: 0, ciRunning: 0,
                waitingForMyReview: 0
            ),
            pullRequests: LocalPRSectionsSnapshot(
                authored: authored, reviewRequests: [], mentioned: mentioned,
                directMentions: [], mergedLast24h: []
            )
        )
    }

    @MainActor
    func testMilestoneRoundUsesTheWinningObservationForCardFilterAndBlockedOrder() {
        let older = now.addingTimeInterval(-3_600)
        // Both pull requests have an older draft/ready copy in `authored` and a newer opposite copy
        // in `mentioned`, so `allRows` (first copy) and the section builder (newest) disagree.
        let snapshot = roundSnapshot(
            authored: [
                observationRow(1, section: .authored, title: "Old alpha", milestone: "Alpha",
                               isDraft: true, updatedAt: older),
                observationRow(2, section: .authored, title: "Old beta", milestone: "Beta",
                               isDraft: false, updatedAt: older)
            ],
            mentioned: [
                observationRow(1, section: .mentioned, title: "New alpha", milestone: "Alpha",
                               isDraft: false, updatedAt: now),
                observationRow(2, section: .mentioned, title: "New beta", milestone: "Beta",
                               isDraft: true, updatedAt: now)
            ]
        )
        var definition = BuiltinViews.definitions.first { $0.id == BuiltinViews.milestonesID }!
        definition.blockerRules.treatDraftAsBlocked = true
        let profile = Profile(id: "team", name: "Team", kind: .team, views: [definition])
        let runtime = SavedViewsRuntime()
        let viewer = ViewerContext(login: "viewer")
        let evaluation = runtime.evaluation(
            views: [definition],
            snapshot: snapshot,
            viewer: viewer,
            profileRules: BlockerRules(),
            openSetComplete: true,
            lastCollectionAt: now
        )
        let data = MilestoneRoundBuilder.make(
            runtime: runtime,
            profile: profile,
            snapshot: snapshot,
            evaluation: evaluation,
            profileRules: BlockerRules(),
            viewer: viewer,
            now: now,
            calendar: calendar
        )

        XCTAssertEqual(data.sections.map(\.title), ["Beta", "Alpha"],
                       "section order follows the winning observation's blocked count")
        let alpha = data.sections.first { $0.title == "Alpha" }
        let beta = data.sections.first { $0.title == "Beta" }
        XCTAssertEqual(alpha?.blockedCount, 0)
        XCTAssertEqual(beta?.blockedCount, 1)
        XCTAssertEqual(alpha?.rows.first?.snapshot.title, "New alpha")
        XCTAssertEqual(alpha?.rows.first?.isBlocked, false)
        XCTAssertEqual(beta?.rows.first?.snapshot.title, "New beta")
        XCTAssertEqual(beta?.rows.first?.isBlocked, true)
        XCTAssertEqual(beta?.rows.first?.blockers.contains {
            $0.kind == BlockerKind.draftInMilestone.rawValue && $0.isBlocking
        }, true)

        let blocked = data.filtered(by: SavedViewQuickFilter(stages: [PRStage.blocked.rawValue]))
        XCTAssertEqual(blocked.sections.flatMap(\.rows).map(\.number), [2],
                       "the stage filter reads the winning observation, not the older authored copy")
        let draft = data.filtered(by: SavedViewQuickFilter(stages: [PRStage.draft.rawValue]))
        XCTAssertTrue(draft.sections.flatMap(\.rows).isEmpty)
        let inReview = data.filtered(by: SavedViewQuickFilter(stages: [PRStage.inReview.rawValue]))
        XCTAssertEqual(inReview.sections.flatMap(\.rows).map(\.number), [1])
    }

    @MainActor
    func testKnownMilestoneSectionsKeepWinningEvaluationWhenAnotherRowIsUnplaced() {
        let snapshot = roundSnapshot(
            authored: [
                observationRow(1, section: .authored, title: "Old", milestone: "Alpha",
                               isDraft: false, updatedAt: now.addingTimeInterval(-600)),
                observationRow(2, section: .authored, title: "No evidence", milestone: nil,
                               milestoneKnown: nil, isDraft: false, updatedAt: now)
            ],
            mentioned: [
                observationRow(1, section: .mentioned, title: "New", milestone: "Alpha",
                               isDraft: true, updatedAt: now)
            ]
        )
        var definition = BuiltinViews.definitions.first { $0.id == BuiltinViews.milestonesID }!
        definition.blockerRules.treatDraftAsBlocked = true
        let profile = Profile(id: "team", name: "Team", kind: .team, views: [definition])
        let runtime = SavedViewsRuntime()
        let viewer = ViewerContext(login: "viewer")
        let evaluation = runtime.evaluation(
            views: [definition],
            snapshot: snapshot,
            viewer: viewer,
            profileRules: BlockerRules(),
            openSetComplete: true,
            lastCollectionAt: now
        )
        XCTAssertEqual(evaluation.views.first?.membershipKnown, false,
                       "an unplaced row withholds the view's membership")

        let data = MilestoneRoundBuilder.make(
            runtime: runtime,
            profile: profile,
            snapshot: snapshot,
            evaluation: evaluation,
            profileRules: BlockerRules(),
            viewer: viewer,
            now: now,
            calendar: calendar
        )
        XCTAssertEqual(data.unplacedRowCount, 1)
        XCTAssertEqual(data.sections.count, 1)
        XCTAssertEqual(data.sections.first?.rows.first?.snapshot.title, "New")
        XCTAssertEqual(data.sections.first?.blockedCount, 1)
        XCTAssertEqual(data.sections.first?.rows.first?.isBlocked, true)
    }

    @MainActor
    func testMilestoneNativeLookupUsesWinningObservationNotTheLastSectionCopy() throws {
        let older = pullRequest(
            owner: "SampleOrg", name: "sampleorg", number: 42, title: "Old copy", state: .open,
            updatedAt: now.addingTimeInterval(-600)
        )
        let newer = pullRequest(
            owner: "SampleOrg", name: "sampleorg", number: 42, title: "New copy", state: .open,
            updatedAt: now
        )
        // The newer copy comes first and the older one in a later section: the existing
        // `pullRequest(repository:number:)` lookup keeps the older copy, as other views expect.
        let list = PRList(
            lastUpdated: now,
            pullRequests: [newer],
            mentionedPullRequests: [],
            directMentionPullRequests: [older],
            mergedPullRequests: [],
            isLoading: false,
            error: nil
        )
        let index = SavedViewRowSnapshotLookup.index(list)
        XCTAssertEqual(index.pullRequest(repository: "SampleOrg/sampleorg", number: 42)?.title, "Old copy")

        let winning = observationRow(
            42, section: .mentioned, title: "New copy", milestone: "Alpha",
            isDraft: false, updatedAt: now
        )
        XCTAssertEqual(index.pullRequest(matching: winning)?.title, "New copy",
                       "Milestones asks for the copy matching its winning observation")

        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("milestone-winner-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let controller = SavedViewUIStateController(store: SavedViewUIStateStore(directory: directory))
        controller.load()
        let workspace = SavedViewWorkspaceModel(coordinator: SavedViewsUICoordinator(controller: controller))
        workspace.setRowIndex(index)
        XCTAssertEqual(workspace.matchedMilestonePR(for: winning)?.title, "New copy")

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
        XCTAssertEqual(panel.milestoneSnapshotRow?(winning)?.title, "New copy")
        XCTAssertEqual(panel.snapshotRow?("SampleOrg/sampleorg", 42)?.title, "Old copy")
    }

    @MainActor
    func testTiedObservationsWithDifferentCIChooseTheSameCopyForSectionsAndNativeCard() {
        // Same `updatedAt` and state in both sections, but the CI reading differs: the aggregation
        // keeps the first observation in section order (authored before mentions), so the native
        // card must come from that same authored copy instead of the later mention's.
        let authored = pullRequest(
            owner: "SampleOrg", name: "sampleorg", number: 7, title: "Tied", state: .open,
            updatedAt: now, ciStatus: .success
        )
        let mentioned = pullRequest(
            owner: "SampleOrg", name: "sampleorg", number: 7, title: "Tied", state: .open,
            updatedAt: now, ciStatus: .failure
        )
        let list = PRList(
            lastUpdated: now,
            pullRequests: [authored],
            mentionedPullRequests: [mentioned],
            directMentionPullRequests: [],
            mergedPullRequests: [],
            isLoading: false,
            error: nil
        )
        let index = SavedViewRowSnapshotLookup.index(list)
        XCTAssertEqual(index.pullRequest(repository: "SampleOrg/sampleorg", number: 7)?.ciStatus, .failure,
                       "the existing lookup still keeps the last copy for other views")

        let snapshot = roundSnapshot(
            authored: [observationRow(
                7, section: .authored, title: "Tied", milestone: "Alpha", isDraft: false,
                updatedAt: now, ciStatus: CIStatus.success.rawValue
            )],
            mentioned: [observationRow(
                7, section: .mentioned, title: "Tied", milestone: "Alpha", isDraft: false,
                updatedAt: now, ciStatus: CIStatus.failure.rawValue
            )]
        )
        let definition = BuiltinViews.definitions.first { $0.id == BuiltinViews.milestonesID }!
        let profile = Profile(id: "team", name: "Team", kind: .team, views: [definition])
        let runtime = SavedViewsRuntime()
        let sections = runtime.milestoneSections(profile: profile, snapshot: snapshot)
        let winning = sections.sections.first?.rows.first?.snapshot
        XCTAssertEqual(winning?.ciStatus, CIStatus.success.rawValue,
                       "a tie keeps the first observation, the authored copy")
        XCTAssertEqual(sections.sections.first?.rows.count, 1)

        XCTAssertEqual(index.pullRequest(matching: winning!)?.ciStatus, .success,
                       "the native card asks for the same copy the sections drew")
        XCTAssertEqual(index.pullRequest(matching: winning!)?.title, "Tied")
    }
}

/// The status/emptiness wording shared by the panel and the Workspace, and the rule that a partial
/// or unknown round never turns into "No milestones yet".
@MainActor
final class MilestoneSectionsMessagesTests: XCTestCase {
    private func section(
        _ title: String,
        rows: [MilestoneRowViewData] = []
    ) -> MilestoneSectionViewData {
        MilestoneSectionViewData(
            id: "sampleorg/sampleorg#\(title)",
            repository: "sampleorg/sampleorg",
            title: title,
            dueOn: nil,
            openCount: rows.count,
            cachedOpenCount: nil,
            rows: rows,
            isTracked: true
        )
    }

    private func row(_ number: Int) -> MilestoneRowViewData {
        MilestoneRowViewData(
            identity: "sampleorg/sampleorg#\(number)",
            repository: "sampleorg/sampleorg",
            number: number,
            snapshot: LocalPRSnapshot(
                id: number, section: .authored, repository: "sampleorg/sampleorg", number: number,
                title: "PR \(number)", author: "ann", url: "https://example.com", state: "OPEN",
                isDraft: false, isPinned: false, hasBaseConflicts: false, unresolvedCount: 0,
                ciStatus: nil, checkSuccessCount: 0, checkFailureCount: 0, checkPendingCount: 0,
                ciIsRunning: false, approvalCount: 0, changesRequestedCount: nil,
                myReviewStatus: nil, jiraTicket: nil, milestoneTitle: "Alpha", milestoneKnown: true,
                ciWorkflows: nil, updatedAt: Date(timeIntervalSince1970: 1_000), mergedAt: nil
            ),
            isBlocked: false
        )
    }

    func testMembershipUnknownWithZeroSectionsShowsUnknownNotNoMilestones() {
        let data = MilestoneViewData.empty
        let phase = SavedViewPhase.membershipUnknown

        XCTAssertEqual(MilestoneSectionsMessages.membershipNotice(for: phase),
                       MilestoneSectionsMessages.membershipUnknown)
        XCTAssertNil(MilestoneSectionsMessages.sourcesNotice(for: phase))
        XCTAssertNil(MilestoneSectionsMessages.emptyState(for: phase, isFilterActive: false),
                     "zero sections while membership is unknown must not say 'No milestones yet'")
        XCTAssertEqual(MilestoneSectionsMessages.emptyState(for: phase, isFilterActive: true)?.title,
                       MilestoneSectionsMessages.filteredEmpty,
                       "an active filter still reports the filter, not the empty state")
        XCTAssertTrue(data.sections.isEmpty)
    }

    func testPartialSourcesKeepTheSourceNoticeAndKnownRowsInTheirSections() {
        let phase = SavedViewPhase.incomplete(["github", "jira"])
        XCTAssertEqual(MilestoneSectionsMessages.sourcesNotice(for: phase),
                       "Some sources were not read: github, jira")
        XCTAssertNil(MilestoneSectionsMessages.membershipNotice(for: phase))

        let data = MilestoneViewData(
            sections: [section("Alpha", rows: [row(1)])],
            unplacedRowCount: 0,
            droppedTrackedMilestones: 0,
            excludedClosedMilestones: 0
        )
        let shown = data.filtered(by: SavedViewQuickFilter())
        XCTAssertEqual(shown.sections.count, 1, "known sections stay visible when sources are partial")
        XCTAssertEqual(shown.sections.first?.rows.map(\.number), [1])

        let emptyData = MilestoneViewData.empty
        let empty = MilestoneSectionsMessages.emptyState(for: phase, isFilterActive: false)
        XCTAssertEqual(empty?.title, MilestoneSectionsMessages.partialEmpty,
                       "partial sources with no known rows must not claim there are no milestones")
        XCTAssertNotEqual(empty?.title, MilestoneSectionsMessages.noMilestones)
        XCTAssertTrue(emptyData.sections.isEmpty)
    }

    func testOnlyFullyKnownEmptyRoundSaysNoMilestonesYet() {
        XCTAssertEqual(
            MilestoneSectionsMessages.emptyState(for: .ready, isFilterActive: false)?.title,
            MilestoneSectionsMessages.noMilestones
        )
        XCTAssertEqual(
            MilestoneSectionsMessages.emptyState(for: .ready, isFilterActive: true)?.title,
            MilestoneSectionsMessages.filteredEmpty
        )
        XCTAssertEqual(
            MilestoneSectionsMessages.emptyState(for: .incomplete(["github"]), isFilterActive: true)?.title,
            MilestoneSectionsMessages.filteredEmpty
        )
        XCTAssertEqual(
            MilestoneSectionsMessages.emptyState(for: .membershipUnknown, isFilterActive: true)?.title,
            MilestoneSectionsMessages.filteredEmpty
        )
        XCTAssertEqual(
            MilestoneSectionsMessages.sectionEmptyMessage(isFilterActive: true),
            MilestoneSectionsMessages.filteredEmpty
        )
        XCTAssertEqual(
            MilestoneSectionsMessages.sectionEmptyMessage(isFilterActive: false),
            MilestoneSectionsMessages.sectionEmpty
        )
    }
}
