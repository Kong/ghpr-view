import XCTest
@testable import PRDashboard

/// `All` composed from the profile that is active and the views that profile pinned.
///
/// Every case here is a rule the person can see: which sections exist, in what order, what a
/// section's number means, and what the bar's own total says. The projection is pure, so each one
/// is decidable without a window, a clock or a request.
final class AllOverviewProjectionTests: XCTestCase {

    // MARK: - Personal

    func testPersonalDrawsMyPRsFirstThenThePinnedSlotsInBarOrder() {
        let views = catalog(pinning: ["blocked-view", "custom-ready"])
        let overview = project(views: views, kind: .personal, evaluations: [
            BuiltinViews.authoredID: evaluation(BuiltinViews.authoredID, [row("sampleorg/gateway", 1)]),
            "blocked-view": evaluation("blocked-view", [row("sampleorg/gateway", 2)]),
            "custom-ready": evaluation("custom-ready", [row("sampleorg/gateway", 3)])
        ])

        XCTAssertEqual(overview.sections.map(\.viewID), [BuiltinViews.authoredID, "blocked-view", "custom-ready"])
        XCTAssertEqual(overview.sections.map(\.slot), [nil, 2, 3])
        XCTAssertEqual(overview.sections.first?.source, .myPRs)
        XCTAssertEqual(overview.setup, .configured)
        XCTAssertEqual(overview.totalCount, 3)
    }

    func testPersonalKeepsMyPRsFirstWhenItIsAlsoPinnedWhileTeamFollowsSlotOrder() {
        // Pinning `My PRs` into a later slot must neither move the fixed Personal section nor draw
        // the same view a second time; a Team profile has no fixed section and follows the slots.
        let views = catalog(pinning: [
            BuiltinViews.reviewRequestedID, BuiltinViews.authoredID, BuiltinViews.milestonesID
        ])
        let evaluations = [
            BuiltinViews.authoredID: evaluation(BuiltinViews.authoredID, [row("sampleorg/gateway", 1)]),
            BuiltinViews.reviewRequestedID: evaluation(BuiltinViews.reviewRequestedID, [row("sampleorg/gateway", 2)]),
            BuiltinViews.milestonesID: evaluation(BuiltinViews.milestonesID, [row("sampleorg/gateway", 3)])
        ]
        let milestones = milestoneData([milestoneRow("sampleorg/gateway", 3)])

        let personal = AllOverviewProjection.project(AllOverviewInput(
            profileID: "profile-a",
            profileKind: .personal,
            views: views,
            evaluations: evaluations,
            milestones: milestones
        ))
        XCTAssertEqual(
            personal.sections.map(\.viewID),
            [BuiltinViews.authoredID, BuiltinViews.reviewRequestedID, BuiltinViews.milestonesID],
            "Personal always draws My PRs first, then the other pinned slots in bar order"
        )
        XCTAssertEqual(personal.sections.map(\.slot), [nil, 2, 4])
        XCTAssertEqual(personal.sections.first?.source, .myPRs)
        XCTAssertEqual(personal.totalCount, 3, "the pinned copy of My PRs adds no duplicate count")

        let team = AllOverviewProjection.project(AllOverviewInput(
            profileID: "profile-a",
            profileKind: .team,
            views: views,
            evaluations: evaluations,
            milestones: milestones
        ))
        XCTAssertEqual(
            team.sections.map(\.viewID),
            [BuiltinViews.reviewRequestedID, BuiltinViews.authoredID, BuiltinViews.milestonesID],
            "Team has no fixed first section and follows the slots as pinned"
        )
        XCTAssertEqual(team.sections.map(\.slot), [2, 3, 4])
        XCTAssertEqual(
            team.sections[1].source,
            .pinned(slot: 3, viewID: BuiltinViews.authoredID)
        )
    }

    func testAKnownEmptyMyPRsSectionIsHiddenButAnUnknownOneIsKept() {
        let views = catalog(pinning: ["blocked-view"])
        let empty = project(views: views, kind: .personal, evaluations: [
            BuiltinViews.authoredID: evaluation(BuiltinViews.authoredID, []),
            "blocked-view": evaluation("blocked-view", [row("sampleorg/gateway", 2)])
        ])
        XCTAssertEqual(empty.sections.map(\.viewID), ["blocked-view"])
        XCTAssertEqual(empty.totalCount, 1)

        let unknown = project(views: views, kind: .personal, evaluations: [
            BuiltinViews.authoredID: evaluation(BuiltinViews.authoredID, [], membershipKnown: false),
            "blocked-view": evaluation("blocked-view", [row("sampleorg/gateway", 2)])
        ])
        XCTAssertEqual(
            unknown.sections.map(\.viewID), [BuiltinViews.authoredID, "blocked-view"],
            "not knowing whether the person has PRs is not the same as knowing they have none"
        )
        XCTAssertNil(unknown.totalCount, "a total that silently drops an unknown section is a wrong number")
    }

    func testACustomViewNamedMyPRsKeepsADistinctSectionIdentity() {
        // The first section's identity is the authored view's id; a user's own view that happens to
        // be called `my-prs` must neither collide with it nor replace it.
        let views = catalog(pinning: ["my-prs"])
        let overview = project(views: views, kind: .personal, evaluations: [
            BuiltinViews.authoredID: evaluation(BuiltinViews.authoredID, [row("sampleorg/gateway", 1)]),
            "my-prs": evaluation("my-prs", [row("sampleorg/gateway", 2)])
        ])

        XCTAssertEqual(overview.sections.map(\.viewID), [BuiltinViews.authoredID, "my-prs"])
        XCTAssertEqual(overview.sections.map(\.id), [BuiltinViews.authoredID, "my-prs"])
        XCTAssertEqual(Set(overview.sections.map(\.id)).count, 2, "shared list keys must stay unique")
        XCTAssertEqual(overview.totalCount, 2)
    }

    // MARK: - Team

    func testTeamDrawsOnlyTheSlotsUnlessMyPRsWasPinnedItself() {
        let views = catalog(pinning: ["blocked-view", "custom-ready"])
        let unpinned = project(views: views, kind: .team, evaluations: [
            BuiltinViews.authoredID: evaluation(BuiltinViews.authoredID, [row("sampleorg/gateway", 9)]),
            "blocked-view": evaluation("blocked-view", [row("sampleorg/gateway", 2)])
        ])
        XCTAssertEqual(
            unpinned.sections.map(\.viewID),
            ["blocked-view", "custom-ready"],
            "a team profile draws configured slots without adding fixed My PRs"
        )

        let pinned = project(
            views: catalog(pinning: [BuiltinViews.authoredID, "blocked-view"]),
            kind: .team,
            evaluations: [
                BuiltinViews.authoredID: evaluation(BuiltinViews.authoredID, [row("sampleorg/gateway", 9)]),
                "blocked-view": evaluation("blocked-view", [row("sampleorg/gateway", 2)])
            ]
        )
        XCTAssertEqual(pinned.sections.map(\.viewID), [BuiltinViews.authoredID, "blocked-view"])
        XCTAssertEqual(pinned.sections.first?.source, .pinned(slot: 2, viewID: BuiltinViews.authoredID))
    }

    func testAKnownEmptyPinnedViewIsHiddenButAnUnfinishedOneIsKept() throws {
        let views = catalog(pinning: ["blocked-view", "custom-ready"])
        let overview = project(views: views, kind: .team, evaluations: [
            "blocked-view": evaluation("blocked-view", []),
            "custom-ready": evaluation("custom-ready", [row("sampleorg/gateway", 3)])
        ])
        XCTAssertEqual(
            overview.sections.map(\.viewID), ["custom-ready"],
            "a pinned view this round answered with zero rows is hidden like the fixed first section"
        )
        XCTAssertEqual(overview.totalCount, 1)
        XCTAssertEqual(overview.setup, .configured, "guidance follows the pinned slots, not the drawn sections")

        let unfinished = project(
            views: views,
            kind: .team,
            evaluations: [:],
            loads: ["blocked-view": .loading, "custom-ready": .loading]
        )
        XCTAssertEqual(
            unfinished.sections.map(\.viewID), ["blocked-view", "custom-ready"],
            "a section still loading has not said it is empty"
        )
        XCTAssertNil(unfinished.totalCount)

        let incomplete = project(views: views, kind: .team, evaluations: [
            "blocked-view": evaluation("blocked-view", [], incompleteSources: [SourceKind.ci.rawValue]),
            "custom-ready": evaluation("custom-ready", [])
        ])
        XCTAssertEqual(
            incomplete.sections.map(\.viewID), ["blocked-view"],
            "incomplete is kept, known empty is the only answer that hides"
        )
        XCTAssertEqual(incomplete.total, .incomplete(partial: 0))
    }

    func testMilestonesWithPartialGroupingIsKeptEvenWithZeroRows() throws {
        let views = catalog(pinning: [BuiltinViews.milestonesID])
        let partial = MilestoneViewData(
            sections: [],
            unplacedRowCount: 2,
            droppedTrackedMilestones: 0,
            excludedClosedMilestones: 0
        )
        let overview = AllOverviewProjection.project(AllOverviewInput(
            profileID: "profile-a",
            profileKind: .team,
            views: views,
            evaluations: [BuiltinViews.milestonesID: evaluation(BuiltinViews.milestonesID, [])],
            milestones: partial
        ))
        XCTAssertEqual(overview.sections.map(\.viewID), [BuiltinViews.milestonesID])
        XCTAssertNil(overview.totalCount, "a partial grouping is not a final zero")

        let complete = AllOverviewProjection.project(AllOverviewInput(
            profileID: "profile-a",
            profileKind: .team,
            views: views,
            evaluations: [BuiltinViews.milestonesID: evaluation(BuiltinViews.milestonesID, [])],
            milestones: .empty
        ))
        XCTAssertTrue(complete.sections.isEmpty, "a complete answer of zero hides the aggregate")
        XCTAssertEqual(complete.total, .complete(0))
    }

    // MARK: - Only All

    func testOnlyAllReportsWhichGuidanceTheProfileNeeds() {
        let personal = project(views: catalog(pinning: []), kind: .personal, evaluations: [
            BuiltinViews.authoredID: evaluation(BuiltinViews.authoredID, [row("sampleorg/gateway", 1)])
        ])
        XCTAssertEqual(personal.setup, .singleSlotPersonal)
        XCTAssertEqual(personal.sections.map(\.viewID), [BuiltinViews.authoredID], "Personal keeps My PRs with guidance")

        let team = project(views: catalog(pinning: []), kind: .team)
        XCTAssertEqual(team.setup, .singleSlotTeam)
        XCTAssertTrue(team.sections.isEmpty, "a team with nothing pinned has no section to draw")
        XCTAssertEqual(team.totalCount, 0)
    }

    // MARK: - Counting

    func testTheTotalIsTheUnionOfTheSectionsAndCountsOnePullRequestOnce() {
        let views = catalog(pinning: ["blocked-view", "custom-ready"])
        let overview = project(views: views, kind: .personal, evaluations: [
            BuiltinViews.authoredID: evaluation(BuiltinViews.authoredID, [
                row("sampleorg/gateway", 1), row("sampleorg/gateway", 2)
            ]),
            // The same PR 1 in a second section, plus one of its own.
            "blocked-view": evaluation("blocked-view", [row("SampleOrg/Gateway", 1), row("sampleorg/gateway", 3)]),
            "custom-ready": evaluation("custom-ready", [row("sampleorg/gateway", 2)])
        ])

        XCTAssertEqual(overview.sections.map { $0.count.total }, [2, 2, 1])
        XCTAssertEqual(
            overview.totalCount, 3,
            "repository spelling must not make one pull request count twice, and overlaps count once"
        )
    }

    func testAnUnknownSectionMakesTheTotalUnknownRatherThanSmaller() {
        let views = catalog(pinning: ["blocked-view", "custom-ready"])
        let overview = project(views: views, kind: .personal, evaluations: [
            BuiltinViews.authoredID: evaluation(BuiltinViews.authoredID, [row("sampleorg/gateway", 1)]),
            "blocked-view": evaluation("blocked-view", [row("sampleorg/gateway", 2)], membershipKnown: false),
            "custom-ready": evaluation("custom-ready", [row("sampleorg/gateway", 3)])
        ])

        XCTAssertNil(overview.totalCount)
        XCTAssertEqual(overview.sections.first { $0.viewID == "blocked-view" }?.phase, .membershipUnknown)
        XCTAssertEqual(overview.sections.first { $0.viewID == "blocked-view" }?.rows, [])
    }

    // MARK: - Phases the surface can draw

    func testAViewWithNoEvaluationKeepsTheSurfaceLoadStateAsItsPhase() throws {
        let views = catalog(pinning: ["blocked-view"])
        let overview = project(
            views: views,
            kind: .team,
            evaluations: [:],
            loads: ["blocked-view": .loading]
        )

        let section = try XCTUnwrap(overview.sections.first)
        XCTAssertEqual(section.phase, .loading)
        XCTAssertNil(section.count.total)
        XCTAssertNil(overview.totalCount)
    }

    func testAFailedViewKeepsItsReasonInsteadOfLookingEmpty() {
        let views = catalog(pinning: ["blocked-view"])
        let overview = project(
            views: views,
            kind: .team,
            evaluations: [:],
            loads: ["blocked-view": .failed("rate limited")]
        )

        XCTAssertEqual(overview.sections.first?.phase, .failed("rate limited"))
    }

    func testAnIncompleteViewStillDrawsTheRowsItHas() {
        let views = catalog(pinning: ["blocked-view"])
        let overview = project(views: views, kind: .team, evaluations: [
            "blocked-view": evaluation(
                "blocked-view",
                [row("sampleorg/gateway", 2)],
                incompleteSources: [SourceKind.ci.rawValue]
            )
        ])

        XCTAssertEqual(overview.sections.first?.phase, .incomplete([SourceKind.ci.rawValue]))
        XCTAssertEqual(overview.sections.first?.rows.count, 1)
        XCTAssertNil(overview.totalCount)
        XCTAssertEqual(overview.total, .incomplete(partial: 1))
    }

    // MARK: - Section identity

    func testRepinningReordersSectionsWithoutChangingTheirIdentity() {
        let before = project(
            views: catalog(pinning: ["blocked-view", "custom-ready"]),
            kind: .personal,
            evaluations: [
                BuiltinViews.authoredID: evaluation(BuiltinViews.authoredID, []),
                "blocked-view": evaluation("blocked-view", [row("sampleorg/gateway", 2)]),
                "custom-ready": evaluation("custom-ready", [row("sampleorg/gateway", 3)])
            ]
        )
        let after = project(
            views: catalog(pinning: ["custom-ready", "blocked-view"]),
            kind: .personal,
            evaluations: [
                BuiltinViews.authoredID: evaluation(BuiltinViews.authoredID, []),
                "blocked-view": evaluation("blocked-view", [row("sampleorg/gateway", 2)]),
                "custom-ready": evaluation("custom-ready", [row("sampleorg/gateway", 3)])
            ]
        )

        XCTAssertEqual(before.sections.map(\.viewID), ["blocked-view", "custom-ready"])
        XCTAssertEqual(after.sections.map(\.viewID), ["custom-ready", "blocked-view"])
        XCTAssertEqual(Set(before.sections.map(\.id)), Set(after.sections.map(\.id)))
        XCTAssertEqual(after.sections.first?.slot, 2)
    }

    func testPinnedSlotsRetainAnIdentifierThisCatalogCannotResolve() {
        var views = catalog(pinning: [])
        views.append(SavedViewDefinition(
            id: "custom-future",
            name: "Future",
            kind: .search,
            display: ViewDisplay(pinned: true)
        ))
        // The definition exists but the pinned order names one this build does not have: emulate by
        // pinning through slots with a resolver that does not know it.
        let slots = PinnedSlots(
            pinning: ["custom-missing"],
            fixed: PinnedSlots.allID,
            resolving: { id in views.contains { $0.id == id } }
        )
        XCTAssertEqual(slots.occupants[1], .unknown("custom-missing"))

    }

    func testAHiddenPinnedViewIsNotASection() {
        var views = catalog(pinning: ["blocked-view"])
        let index = try? XCTUnwrap(views.firstIndex { $0.id == "blocked-view" })
        if let index {
            views[index].isHidden = true
        }

        let overview = project(views: views, kind: .team, evaluations: [
            "blocked-view": evaluation("blocked-view", [row("sampleorg/gateway", 2)])
        ])
        XCTAssertTrue(overview.sections.isEmpty, "the bar already leaves a hidden pinned view out")
        XCTAssertEqual(overview.setup, .singleSlotTeam)
    }

    func testTheMilestoneAggregateIsRecognisableAsOneParentSection() throws {
        let views = catalog(pinning: [BuiltinViews.milestonesID])
        let milestoneRows = [milestoneRow("sampleorg/gateway", 4)]
        let overview = AllOverviewProjection.project(AllOverviewInput(
            profileID: "profile-a",
            profileKind: .team,
            views: views,
            evaluations: [BuiltinViews.milestonesID: evaluation(BuiltinViews.milestonesID, [row("sampleorg/gateway", 4)])],
            milestones: milestoneData(milestoneRows)
        ))

        let section = try XCTUnwrap(overview.sections.first)
        XCTAssertTrue(section.isMilestoneAggregate)
        XCTAssertEqual(section.rows.count, 1)
        XCTAssertEqual(section.milestones?.sections.first?.rows, milestoneRows)
    }

    func testMilestoneKnownGroupsStayVisibleWhenOverallMembershipIsUnknown() throws {
        let views = catalog(pinning: [BuiltinViews.milestonesID])
        let milestoneRows = [milestoneRow("sampleorg/gateway", 4)]
        let overview = AllOverviewProjection.project(AllOverviewInput(
            profileID: "profile-a",
            profileKind: .team,
            views: views,
            evaluations: [
                BuiltinViews.milestonesID: evaluation(
                    BuiltinViews.milestonesID,
                    [],
                    membershipKnown: false
                )
            ],
            milestones: milestoneData(milestoneRows)
        ))
        let section = try XCTUnwrap(overview.section(viewID: BuiltinViews.milestonesID))

        XCTAssertEqual(section.phase, .membershipUnknown)
        XCTAssertNil(section.count.total)
        XCTAssertEqual(section.milestones?.sections.flatMap(\.rows).map(\.number), [4])
        XCTAssertEqual(section.identities.count, 1)
        XCTAssertEqual(overview.total, .incomplete(partial: 1))
        XCTAssertNil(overview.totalCount)
    }

    func testMilestoneChildRowsDriveItsCountAndTheDeduplicatedAllTotal() throws {
        let views = catalog(pinning: [BuiltinViews.milestonesID, "blocked-view"])
        let milestoneRows = [
            milestoneRow("sampleorg/gateway", 1),
            milestoneRow("sampleorg/gateway", 2)
        ]
        let data = milestoneData(milestoneRows)
        let evaluations = [
            BuiltinViews.milestonesID: evaluation(BuiltinViews.milestonesID, [
                row("sampleorg/gateway", 1), row("sampleorg/gateway", 2)
            ]),
            "blocked-view": evaluation("blocked-view", [
                row("SampleOrg/Gateway", 1), row("sampleorg/gateway", 3)
            ])
        ]

        let unfiltered = AllOverviewProjection.project(AllOverviewInput(
            profileID: "profile-a",
            profileKind: .team,
            views: views,
            evaluations: evaluations,
            milestones: data
        ))
        let unfilteredMilestones = try XCTUnwrap(unfiltered.section(viewID: BuiltinViews.milestonesID))
        XCTAssertEqual(unfilteredMilestones.count.total, 2)
        XCTAssertEqual(unfiltered.totalCount, 3, "PR 1 overlaps the other view and is counted once")
        XCTAssertEqual(unfilteredMilestones.milestones, data.filtered(by: SavedViewQuickFilter()))

        var pinOrder = SavedViewPinOrder()
        pinOrder.pin(SavedViewRowRef(repository: "sampleorg/gateway", number: 2))
        let filter = SavedViewQuickFilter(text: "#2")
        let filtered = AllOverviewProjection.project(AllOverviewInput(
            profileID: "profile-a",
            profileKind: .team,
            views: views,
            evaluations: evaluations,
            filters: [BuiltinViews.milestonesID: filter],
            pinOrders: [BuiltinViews.milestonesID: pinOrder],
            milestones: data
        ))
        let filteredMilestones = try XCTUnwrap(filtered.section(viewID: BuiltinViews.milestonesID))
        let expected = data.filtered(by: filter, pinOrder: pinOrder)
        XCTAssertEqual(filteredMilestones.milestones, expected)
        XCTAssertEqual(filteredMilestones.milestones?.sections.flatMap(\.rows).map(\.number), [2])
        XCTAssertEqual(filteredMilestones.milestones?.sections.flatMap(\.rows).map(\.isPinned), [true])
        XCTAssertEqual(filteredMilestones.rows.map(\.ref.number), [2])
        XCTAssertEqual(filteredMilestones.count.total, 1)
        XCTAssertEqual(filtered.totalCount, 3, "overlap and filtering both use the rendered child rows")
    }

    // MARK: - Filters

    func testASectionsRowsAndCountFollowTheSameFilterItsTabUses() {
        let views = catalog(pinning: ["blocked-view"])
        let evaluations = [
            BuiltinViews.authoredID: evaluation(BuiltinViews.authoredID, []),
            "blocked-view": evaluation("blocked-view", [
                row("sampleorg/gateway", 2, updatedAt: Date(timeIntervalSince1970: 200)),
                row("sampleorg/gateway", 5, updatedAt: Date(timeIntervalSince1970: 100))
            ])
        ]
        let unfiltered = project(views: views, kind: .personal, evaluations: evaluations)
        let filtered = project(
            views: views,
            kind: .personal,
            evaluations: evaluations,
            filters: ["blocked-view": SavedViewQuickFilter(text: "#5")]
        )

        XCTAssertEqual(unfiltered.sections.last?.rows.map(\.ref.number), [2, 5])
        XCTAssertEqual(unfiltered.sections.last?.count.total, 2)
        XCTAssertEqual(filtered.sections.last?.rows.map(\.ref.number), [5])
        XCTAssertEqual(filtered.sections.last?.count.total, 1)
        XCTAssertEqual(filtered.totalCount, 1)
    }

    // MARK: - Fixtures

    private func project(
        views: [SavedViewDefinition],
        kind: ProfileKind,
        evaluations: [String: SavedViewEvaluation] = [:],
        loads: [String: SavedViewLoadState] = [:],
        filters: [String: SavedViewQuickFilter] = [:]
    ) -> AllOverview {
        AllOverviewProjection.project(AllOverviewInput(
            profileID: "profile-a",
            profileKind: kind,
            views: views,
            evaluations: evaluations,
            loads: loads,
            filters: filters,
            pinOrders: [:]
        ))
    }

    /// The built-in catalog plus the two custom views these cases pin.
    private func catalog(pinning pattern: [String]) -> [SavedViewDefinition] {
        var views = BuiltinViews.normalized(BuiltinViews.definitions)
        for id in ["my-prs", "blocked-view", "custom-ready"] where !views.contains(where: { $0.id == id }) {
            views.append(SavedViewDefinition(
                id: id,
                name: id == "blocked-view" ? "Blocked" : (id == "custom-ready" ? "Ready" : "Custom My PRs"),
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
        return PinnedSlotsAdapter.applying(slots, to: views)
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

    private func row(
        _ repository: String,
        _ number: Int,
        updatedAt: Date = Date(timeIntervalSince1970: 1_000)
    ) -> SavedViewEvaluationPR {
        SavedViewEvaluationPR(
            repository: repository,
            number: number,
            title: "\(repository)#\(number)",
            authorLogin: "octocat",
            url: URL(string: "https://github.com/\(repository)/pull/\(number)")!,
            stageRaw: PRStage.inReview.rawValue,
            actorRaw: NextActor.me.rawValue,
            blockers: [],
            updatedAt: updatedAt,
            mergedAt: nil
        )
    }

    private func milestoneRow(_ repository: String, _ number: Int) -> MilestoneRowViewData {
        MilestoneRowViewData(
            identity: "\(repository)#\(number)".lowercased(),
            repository: repository,
            number: number,
            snapshot: LocalPRSnapshot(
                id: number,
                section: .authored,
                repository: repository,
                number: number,
                title: "PR \(number)",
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
            ),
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
