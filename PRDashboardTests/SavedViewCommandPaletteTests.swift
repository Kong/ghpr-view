import XCTest
@testable import PRDashboard

/// The palette is a parser plus a lookup over the round already on screen. These tests pin the
/// three prefixes, the cache-filter grammar, de-duplication and the honest unknown states.
final class SavedViewCommandPaletteTests: XCTestCase {

    // MARK: - Fixtures

    private func view(
        id: String,
        name: String,
        kind: SavedViewKind = .search,
        hidden: Bool = false,
        milestone: MilestoneBinding? = nil
    ) -> SavedViewDefinition {
        SavedViewDefinition(
            id: id,
            name: name,
            kind: kind,
            source: SavedViewSource(query: kind == .search ? "is:pr" : nil, milestone: milestone),
            isHidden: hidden
        )
    }

    private func blocker(_ kind: String, blocking: Bool = true) -> SavedViewAPIBlocker {
        SavedViewAPIBlocker(kind: kind, isBlocking: blocking, severity: blocking ? 50 : 0, count: 1, since: nil)
    }

    private func pr(
        _ repository: String,
        _ number: Int,
        title: String = "Fix the thing",
        author: String? = "alice",
        stage: String = "in_review",
        blockers: [SavedViewAPIBlocker] = [],
        ciStatus: String? = nil
    ) -> SavedViewEvaluationPR {
        SavedViewEvaluationPR(
            repository: repository,
            number: number,
            title: title,
            authorLogin: author,
            url: URL(string: "https://github.com/\(repository)/pull/\(number)")!,
            stageRaw: stage,
            actorRaw: "reviewer",
            blockers: blockers,
            updatedAt: Date(timeIntervalSince1970: 1_800_000_000),
            mergedAt: nil,
            ciStatus: ciStatus
        )
    }

    private func milestonesView(hidden: Bool = false) -> SavedViewDefinition {
        view(id: BuiltinViews.milestonesID, name: "Milestones", kind: .builtin, hidden: hidden)
    }

    private func evaluation(
        id: String,
        name: String = "View",
        kind: String = "search",
        prs: [SavedViewEvaluationPR] = [],
        membershipKnown: Bool = true,
        progress: SavedViewMilestoneProgress? = nil,
        incompleteSources: [String] = []
    ) -> SavedViewEvaluation {
        SavedViewEvaluation(
            id: id,
            name: name,
            kind: kind,
            scope: "personal",
            isPinned: false,
            isHidden: false,
            lastSyncedAt: nil,
            prs: prs,
            membershipKnown: membershipKnown,
            progress: progress,
            incompleteSources: incompleteSources
        )
    }

    private func milestoneRow(_ number: Int, blocked: Bool) -> MilestoneRowViewData {
        MilestoneRowViewData(
            identity: "sampleorg/sampleorg#\(number)",
            repository: "SampleOrg/sampleorg",
            number: number,
            snapshot: LocalPRSnapshot(
                id: number, section: .authored, repository: "SampleOrg/sampleorg", number: number,
                title: "PR \(number)", author: "alice",
                url: "https://github.com/SampleOrg/sampleorg/pull/\(number)", state: "OPEN",
                isDraft: false, isPinned: false, hasBaseConflicts: false, unresolvedCount: 0,
                ciStatus: nil, checkSuccessCount: 0, checkFailureCount: 0, checkPendingCount: 0,
                ciIsRunning: false, approvalCount: 0, changesRequestedCount: 0,
                myReviewStatus: nil, jiraTicket: nil, milestoneTitle: "3.10",
                milestoneKnown: true, ciWorkflows: nil,
                updatedAt: Date(timeIntervalSince1970: 1_800_000_000), mergedAt: nil
            ),
            isBlocked: blocked
        )
    }

    // MARK: - Parsing

    func testParsesTheThreePrefixes() {
        XCTAssertEqual(SavedViewCommandPalette.parse(""), .init(mode: .empty, text: ""))
        XCTAssertEqual(SavedViewCommandPalette.parse("   "), .init(mode: .empty, text: ""))
        XCTAssertEqual(SavedViewCommandPalette.parse("v"), .init(mode: .views, text: ""))
        XCTAssertEqual(SavedViewCommandPalette.parse("v unclaimed"), .init(mode: .views, text: "unclaimed"))
        XCTAssertEqual(SavedViewCommandPalette.parse("V  unclaimed "), .init(mode: .views, text: "unclaimed"))
        XCTAssertEqual(SavedViewCommandPalette.parse("ms"), .init(mode: .milestones, text: ""))
        XCTAssertEqual(SavedViewCommandPalette.parse("ms 3.10"), .init(mode: .milestones, text: "3.10"))
        XCTAssertEqual(SavedViewCommandPalette.parse("MS 3.10"), .init(mode: .milestones, text: "3.10"))
        XCTAssertEqual(SavedViewCommandPalette.parse("v2"), .init(mode: .cacheFilter, text: "v2"))
        XCTAssertEqual(SavedViewCommandPalette.parse("msx"), .init(mode: .cacheFilter, text: "msx"))
        XCTAssertEqual(SavedViewCommandPalette.parse("@alice ci:fail"), .init(mode: .cacheFilter, text: "@alice ci:fail"))
    }

    func testEmptyInputGivesTheHintAndNoRows() {
        let result = SavedViewCommandPalette.resolve("", input: SavedViewPaletteInput(views: [], evaluations: [:]))
        XCTAssertEqual(result.mode, .hint)
        XCTAssertTrue(result.entries.isEmpty)
        XCTAssertNotNil(result.note)
    }

    // MARK: - v

    func testViewQueryMatchesNameOrIDAndHidesHiddenViews() {
        let input = SavedViewPaletteInput(
            views: [
                view(id: "unclaimed", name: "Unclaimed Work"),
                view(id: "review-later", name: "Review Later"),
                view(id: "secret", name: "Unclaimed Secret", hidden: true),
            ],
            evaluations: [:]
        )
        let all = SavedViewCommandPalette.resolve("v", input: input)
        XCTAssertEqual(all.mode, .views)
        XCTAssertEqual(all.entries.map(\.action), [
            .selectView(viewID: "unclaimed"),
            .selectView(viewID: "review-later"),
        ])
        XCTAssertEqual(all.entries.first?.title, "Unclaimed Work")
        XCTAssertEqual(all.entries.first?.detail, "Search")

        let filtered = SavedViewCommandPalette.resolve("v unclaimed", input: input)
        XCTAssertEqual(filtered.entries.map(\.action), [.selectView(viewID: "unclaimed")])

        let byID = SavedViewCommandPalette.resolve("v review-later", input: input)
        XCTAssertEqual(byID.entries.map(\.action), [.selectView(viewID: "review-later")])

        let none = SavedViewCommandPalette.resolve("v zzz", input: input)
        XCTAssertTrue(none.entries.isEmpty)
        XCTAssertNotNil(none.note)
    }

    // MARK: - ms

    func testMilestoneQueryShowsProgressAndBlockedFromCompleteCounts() {
        let definition = view(
            id: "release-310",
            name: "Release 3.10",
            kind: .milestone,
            milestone: MilestoneBinding(repo: "SampleOrg/sampleorg", title: "3.10", number: 42, includeMerged: true, additionalQuery: nil)
        )
        let progress = SavedViewMilestoneProgress(
            repository: "SampleOrg/sampleorg",
            title: "3.10",
            mergedCount: 5,
            openCount: 5
        )
        let evaluation = evaluation(
            id: "release-310",
            name: "Release 3.10",
            kind: "milestone",
            prs: [
                pr("SampleOrg/sampleorg", 1, blockers: [blocker("ci_failed")]),
                pr("SampleOrg/sampleorg", 2),
            ],
            progress: progress
        )
        let input = SavedViewPaletteInput(
            views: [definition],
            evaluations: ["release-310": evaluation]
        )
        let result = SavedViewCommandPalette.resolve("ms 3.10", input: input)
        XCTAssertEqual(result.mode, .milestones)
        XCTAssertEqual(result.entries.count, 1)
        let entry = result.entries[0]
        XCTAssertEqual(entry.title, "3.10")
        XCTAssertEqual(entry.subtitle, "SampleOrg/sampleorg #42")
        XCTAssertEqual(entry.detail, "50% · 5 merged / 10 total · 1 blocked")
        XCTAssertEqual(entry.action, .selectView(viewID: "release-310"))
    }

    func testMilestoneWithoutCountsOrMembershipSaysUnknownInsteadOfZero() {
        let definition = view(
            id: "release-310",
            name: "Release 3.10",
            kind: .milestone,
            milestone: MilestoneBinding(repo: "SampleOrg/sampleorg", title: "3.10", number: 42, includeMerged: true, additionalQuery: nil)
        )
        let progress = SavedViewMilestoneProgress(
            repository: "SampleOrg/sampleorg",
            title: "3.10",
            mergedCount: nil,
            openCount: 7
        )
        let evaluation = evaluation(
            id: "release-310",
            kind: "milestone",
            prs: [pr("SampleOrg/sampleorg", 1, blockers: [blocker("ci_failed")])],
            membershipKnown: false,
            progress: progress
        )
        let input = SavedViewPaletteInput(views: [definition], evaluations: ["release-310": evaluation])
        let entry = SavedViewCommandPalette.resolve("ms 3.10", input: input).entries[0]
        XCTAssertEqual(entry.detail, "Progress unknown · Blocked unknown")
    }

    func testZeroDenominatorHasNoProgressToShow() {
        let progress = SavedViewMilestoneProgress(
            repository: "SampleOrg/sampleorg",
            title: "Empty",
            mergedCount: 0,
            openCount: 0
        )
        XCTAssertEqual(SavedViewCommandPalette.progressText(progress), "No progress to show")
    }

    func testUnboundMilestoneSectionSelectsTheAggregateView() {
        let section = MilestoneSectionViewData(
            id: "sampleorg/sampleorg#7",
            repository: "SampleOrg/sampleorg",
            title: "3.10",
            dueOn: nil,
            openCount: 3,
            cachedOpenCount: 12,
            rows: [],
            isTracked: false
        )
        let input = SavedViewPaletteInput(
            views: [milestonesView()],
            evaluations: [:],
            milestones: MilestoneViewData(sections: [section], unplacedRowCount: 0, droppedTrackedMilestones: 0, excludedClosedMilestones: 0)
        )
        let result = SavedViewCommandPalette.resolve("ms 3.10", input: input)
        XCTAssertEqual(result.entries.count, 1)
        XCTAssertEqual(result.entries[0].subtitle, "SampleOrg/sampleorg #7")
        XCTAssertEqual(result.entries[0].detail, "Progress unknown · 0 blocked")
        XCTAssertEqual(
            result.entries[0].action,
            .openMilestoneSection(sectionID: "sampleorg/sampleorg#7", title: "3.10"),
            "a cached section carries the section it matched, so the aggregate can land narrowed to it"
        )
    }

    func testCachedMilestoneSectionShowsProgressAndBlockedFromTheReadingAndRows() {
        let section = MilestoneSectionViewData(
            id: "SampleOrg/sampleorg#7",
            repository: "SampleOrg/sampleorg",
            title: "3.10",
            dueOn: nil,
            openCount: 2,
            cachedOpenCount: 10,
            rows: [milestoneRow(1, blocked: true), milestoneRow(2, blocked: false)],
            isTracked: false
        )
        let input = SavedViewPaletteInput(
            views: [milestonesView()],
            evaluations: [:],
            milestones: MilestoneViewData(sections: [section], unplacedRowCount: 0, droppedTrackedMilestones: 0, excludedClosedMilestones: 0),
            milestoneProgress: [
                "sampleorg/sampleorg#7": SavedViewMilestoneProgress(
                    repository: "SampleOrg/sampleorg", title: "3.10", mergedCount: 5, openCount: 5
                ),
            ]
        )
        let entry = SavedViewCommandPalette.resolve("ms 3.10", input: input).entries[0]
        XCTAssertEqual(entry.detail, "50% · 5 merged / 10 total · 1 blocked")
        XCTAssertEqual(entry.action, .openMilestoneSection(sectionID: "SampleOrg/sampleorg#7", title: "3.10"))
    }

    func testCachedMilestoneSectionSaysUnknownWhenTheRoundOrReadingIsMissing() {
        let section = MilestoneSectionViewData(
            id: "sampleorg/sampleorg#7",
            repository: "SampleOrg/sampleorg",
            title: "3.10",
            dueOn: nil,
            openCount: 2,
            cachedOpenCount: nil,
            rows: [],
            isTracked: false
        )
        let partialReading = SavedViewMilestoneProgress(
            repository: "SampleOrg/sampleorg", title: "3.10", mergedCount: nil, openCount: 7
        )
        let input = SavedViewPaletteInput(
            views: [milestonesView()],
            evaluations: [:],
            milestones: MilestoneViewData(
                sections: [section],
                unplacedRowCount: 3,
                droppedTrackedMilestones: 0,
                excludedClosedMilestones: 0
            ),
            milestoneProgress: ["sampleorg/sampleorg#7": partialReading]
        )
        let entry = SavedViewCommandPalette.resolve("ms 3.10", input: input).entries[0]
        XCTAssertEqual(entry.detail, "Progress unknown · Blocked unknown")

        // Without an incomplete grouping the blocked count of the cached rows is a fact; without
        // a reading the progress stays unknown instead of borrowing a zero.
        let complete = MilestoneViewData(sections: [section], unplacedRowCount: 0, droppedTrackedMilestones: 0, excludedClosedMilestones: 0)
        let noReading = SavedViewCommandPalette.resolve(
            "ms 3.10",
            input: SavedViewPaletteInput(views: [milestonesView()], evaluations: [:], milestones: complete)
        ).entries[0]
        XCTAssertEqual(noReading.detail, "Progress unknown · 0 blocked")
    }

    func testCachedMilestoneSectionReadingIsMatchedByRepositoryAndNumber() {
        let section = MilestoneSectionViewData(
            id: "sampleorg/sampleorg#7",
            repository: "SampleOrg/sampleorg",
            title: "3.10",
            dueOn: nil,
            openCount: 0,
            cachedOpenCount: nil,
            rows: [],
            isTracked: false
        )
        let otherRepository = SavedViewMilestoneProgress(
            repository: "other/repo", title: "3.10", mergedCount: 3, openCount: 2
        )
        let input = SavedViewPaletteInput(
            views: [milestonesView()],
            evaluations: [:],
            milestones: MilestoneViewData(sections: [section], unplacedRowCount: 0, droppedTrackedMilestones: 0, excludedClosedMilestones: 0),
            milestoneProgress: ["other/repo#7": otherRepository]
        )
        let entry = SavedViewCommandPalette.resolve("ms 3.10", input: input).entries[0]
        XCTAssertEqual(entry.detail, "Progress unknown · 0 blocked", "another repository's #7 is not this milestone")
    }

    func testCachedMilestoneSectionIsNotOfferedWhenTheAggregateViewIsHidden() {
        let section = MilestoneSectionViewData(
            id: "sampleorg/sampleorg#7",
            repository: "SampleOrg/sampleorg",
            title: "3.10",
            dueOn: nil,
            openCount: 0,
            cachedOpenCount: nil,
            rows: [],
            isTracked: false
        )
        let input = SavedViewPaletteInput(
            views: [milestonesView(hidden: true)],
            evaluations: [:],
            milestones: MilestoneViewData(sections: [section], unplacedRowCount: 0, droppedTrackedMilestones: 0, excludedClosedMilestones: 0)
        )
        let result = SavedViewCommandPalette.resolve("ms 3.10", input: input)
        XCTAssertTrue(result.entries.isEmpty, "a hidden aggregate view is not a landing the palette can promise")
        XCTAssertEqual(result.note, "The Milestones view is hidden.")
    }

    func testTitleOnlySectionAndRealNumberedSectionCoexistWithoutSharingProgress() {
        let titleOnly = MilestoneSectionViewData(
            id: "milestone:sampleorg/sampleorg#title:sprint #7",
            repository: "SampleOrg/sampleorg",
            title: "Sprint #7",
            dueOn: nil,
            openCount: 0,
            cachedOpenCount: nil,
            rows: [],
            isTracked: false
        )
        let numbered = MilestoneSectionViewData(
            id: "milestone:sampleorg/sampleorg#7",
            repository: "SampleOrg/sampleorg",
            title: "3.10",
            dueOn: nil,
            openCount: 2,
            cachedOpenCount: nil,
            rows: [],
            isTracked: false
        )
        let input = SavedViewPaletteInput(
            views: [milestonesView()],
            evaluations: [:],
            milestones: MilestoneViewData(sections: [titleOnly, numbered], unplacedRowCount: 0, droppedTrackedMilestones: 0, excludedClosedMilestones: 0),
            milestoneProgress: [
                "sampleorg/sampleorg#7": SavedViewMilestoneProgress(
                    repository: "SampleOrg/sampleorg", title: "Other", mergedCount: 5, openCount: 5
                ),
            ]
        )
        let entries = SavedViewCommandPalette.resolve("ms", input: input).entries
        XCTAssertEqual(entries.map(\.subtitle), ["SampleOrg/sampleorg", "SampleOrg/sampleorg #7"], "the two sections both appear and stay distinct")
        XCTAssertEqual(entries[0].detail, "Progress unknown · 0 blocked",
                       "the #7 inside a title is not the milestone number and must not borrow #7's progress")
        XCTAssertEqual(entries[1].detail, "50% · 5 merged / 10 total · 0 blocked")
        XCTAssertEqual(
            entries.map(\.action),
            [
                .openMilestoneSection(sectionID: "milestone:sampleorg/sampleorg#title:sprint #7", title: "Sprint #7"),
                .openMilestoneSection(sectionID: "milestone:sampleorg/sampleorg#7", title: "3.10"),
            ]
        )
    }

    func testMilestoneViewsTakePrecedenceOverTheSameCachedSection() {
        let definition = view(
            id: "release-310",
            name: "Release 3.10",
            kind: .milestone,
            milestone: MilestoneBinding(repo: "SampleOrg/sampleorg", title: "3.10", number: 7, includeMerged: true, additionalQuery: nil)
        )
        let section = MilestoneSectionViewData(
            id: "sampleorg/sampleorg#7",
            repository: "SampleOrg/sampleorg",
            title: "3.10",
            dueOn: nil,
            openCount: 3,
            cachedOpenCount: 12,
            rows: [],
            isTracked: true
        )
        let input = SavedViewPaletteInput(
            views: [definition],
            evaluations: [:],
            milestones: MilestoneViewData(sections: [section], unplacedRowCount: 0, droppedTrackedMilestones: 0, excludedClosedMilestones: 0)
        )
        let entries = SavedViewCommandPalette.resolve("ms 3.10", input: input).entries
        XCTAssertEqual(entries.count, 1)
        XCTAssertEqual(entries[0].action, .selectView(viewID: "release-310"))
    }

    // MARK: - Cache filter

    func testCacheFilterDeduplicatesAcrossViewsAndKeepsTheFirstOwner() {
        let views = [
            view(id: "first", name: "First"),
            view(id: "second", name: "Second"),
        ]
        let shared = pr("SampleOrg/sampleorg", 42, blockers: [blocker("ci_failed")])
        let input = SavedViewPaletteInput(
            views: views,
            evaluations: [
                "first": evaluation(id: "first", prs: [shared]),
                "second": evaluation(id: "second", prs: [shared, pr("SampleOrg/sampleorg", 43, title: "Other")]),
            ]
        )
        let result = SavedViewCommandPalette.resolve("ci:fail", input: input)
        XCTAssertEqual(result.mode, .cacheFilter)
        XCTAssertEqual(result.entries.count, 1)
        XCTAssertEqual(result.entries[0].subtitle, "SampleOrg/sampleorg#42")
        XCTAssertEqual(result.entries[0].action, .openPR(viewID: "first", repository: "SampleOrg/sampleorg", number: 42))
        XCTAssertEqual(result.entries[0].detail, "@alice · blocked: ci_failed")
    }

    func testCacheFilterMatchesAuthorStageBlockedAndQuotedPhrases() {
        let input = SavedViewPaletteInput(
            views: [view(id: "v", name: "V")],
            evaluations: ["v": evaluation(id: "v", prs: [
                pr("SampleOrg/sampleorg", 1, title: "fix: auth timeout", author: "alice", stage: "blocked", blockers: [blocker("ci_failed")]),
                pr("SampleOrg/sampleorg", 2, title: "docs only", author: "bob", stage: "ready", blockers: [], ciStatus: "SUCCESS"),
                pr("SampleOrg/sampleorg", 3, title: "fix: auth timeout", author: "bob", stage: "blocked", blockers: [blocker("ci_pending", blocking: false)]),
            ])]
        )

        XCTAssertEqual(
            SavedViewCommandPalette.resolve("@alice", input: input).entries.map(\.subtitle),
            ["SampleOrg/sampleorg#1"]
        )
        XCTAssertEqual(
            SavedViewCommandPalette.resolve("stage:blocked blocked", input: input).entries.map(\.subtitle),
            ["SampleOrg/sampleorg#1"]
        )
        XCTAssertEqual(
            SavedViewCommandPalette.resolve("ci:pending", input: input).entries.map(\.subtitle),
            ["SampleOrg/sampleorg#3"]
        )
        XCTAssertEqual(
            SavedViewCommandPalette.resolve("ci:pass", input: input).entries.map(\.subtitle),
            ["SampleOrg/sampleorg#2"],
            "#1's ci_failed and #3's ci_pending are not a pass; #2's own rollup is success"
        )
        XCTAssertEqual(
            SavedViewCommandPalette.resolve("\"auth timeout\" @bob", input: input).entries.map(\.subtitle),
            ["SampleOrg/sampleorg#3"]
        )
        XCTAssertEqual(
            SavedViewCommandPalette.resolve("2", input: input).entries.map(\.subtitle),
            ["SampleOrg/sampleorg#2"]
        )
    }

    func testCacheFilterSkipsViewsWhoseMembershipIsUnknownAndSaysWhenNothingIsCached() {
        let input = SavedViewPaletteInput(
            views: [view(id: "v", name: "V")],
            evaluations: ["v": evaluation(id: "v", prs: [pr("SampleOrg/sampleorg", 1)], membershipKnown: false)]
        )
        let result = SavedViewCommandPalette.resolve("@alice", input: input)
        XCTAssertTrue(result.entries.isEmpty)
        XCTAssertEqual(result.note, "No cached round yet. Open the panel or refresh to collect pull requests.")
    }

    func testCacheFilterReportsInvalidTokens() {
        XCTAssertEqual(SavedViewCommandPalette.parseFilter("@ alice"), .invalid("@ needs a login, for example @octocat"))
        XCTAssertEqual(SavedViewCommandPalette.parseFilter("ci:broken"), .invalid("ci: accepts fail, pass or pending."))
        XCTAssertEqual(SavedViewCommandPalette.parseFilter("stage:"), .invalid("stage: needs a value."))
        XCTAssertEqual(
            SavedViewCommandPalette.parseFilter("@alice @bob"),
            .invalid("Only one @author can be used at a time.")
        )
        XCTAssertEqual(SavedViewCommandPalette.parseFilter("   "), .empty)

        let result = SavedViewCommandPalette.resolve(
            "ci:broken",
            input: SavedViewPaletteInput(views: [], evaluations: [:])
        )
        XCTAssertTrue(result.entries.isEmpty)
        XCTAssertEqual(result.note, "ci: accepts fail, pass or pending.")
    }

    /// The same PR can carry a different stage or blockers per view (view rules differ). The
    /// first view owning it must not consume the row when its own evaluation does not match:
    /// the match comes first, then the first matching owner wins.
    func testCrossViewDedupeKeepsTheFirstViewThatActuallyMatches() {
        let views = [view(id: "first", name: "First"), view(id: "second", name: "Second")]
        let ready = pr("SampleOrg/sampleorg", 42, stage: "ready", blockers: [])
        let blocked = pr("SampleOrg/sampleorg", 42, stage: "blocked", blockers: [blocker("ci_failed")])
        let input = SavedViewPaletteInput(
            views: views,
            evaluations: [
                "first": evaluation(id: "first", prs: [ready]),
                "second": evaluation(id: "second", prs: [blocked]),
            ]
        )

        let result = SavedViewCommandPalette.resolve("blocked", input: input)
        XCTAssertEqual(result.entries.map(\.subtitle), ["SampleOrg/sampleorg#42"])
        XCTAssertEqual(
            result.entries.first?.action,
            .openPR(viewID: "second", repository: "SampleOrg/sampleorg", number: 42),
            "the first view does not match; the second view owns the hit"
        )
        XCTAssertEqual(result.entries.first?.detail, "@alice · blocked: ci_failed")

        // When both views match, the first one still owns the row.
        let both = SavedViewCommandPalette.resolve("ci:fail", input: SavedViewPaletteInput(
            views: views,
            evaluations: [
                "first": evaluation(id: "first", prs: [blocked]),
                "second": evaluation(id: "second", prs: [blocked]),
            ]
        ))
        XCTAssertEqual(both.entries.count, 1)
        XCTAssertEqual(both.entries.first?.action, .openPR(viewID: "first", repository: "SampleOrg/sampleorg", number: 42))
    }

    /// The workspace opens a detail from the view's filtered rows, so the palette must not offer
    /// a row that the owning view's stored quick filter hides.
    func testCacheFilterAppliesEachViewsStoredQuickFilterBeforeChoosingAnOwner() {
        let views = [view(id: "first", name: "First"), view(id: "second", name: "Second")]
        let target = pr("SampleOrg/sampleorg", 42, title: "Fix auth timeout")
        let other = pr("SampleOrg/sampleorg", 43, title: "Other work")
        let filterHidingTarget = SavedViewQuickFilter(text: "zzz-no-match")
        let input = SavedViewPaletteInput(
            views: views,
            evaluations: [
                "first": evaluation(id: "first", prs: [target, other]),
                "second": evaluation(id: "second", prs: [target]),
            ],
            filters: ["first": filterHidingTarget]
        )

        let result = SavedViewCommandPalette.resolve("auth", input: input)
        XCTAssertEqual(result.entries.map(\.subtitle), ["SampleOrg/sampleorg#42"])
        XCTAssertEqual(
            result.entries.first?.action,
            .openPR(viewID: "second", repository: "SampleOrg/sampleorg", number: 42),
            "the filtered-out view does not offer the row; the second view does"
        )

        let hiddenEverywhere = SavedViewPaletteInput(
            views: views,
            evaluations: [
                "first": evaluation(id: "first", prs: [target]),
                "second": evaluation(id: "second", prs: [target]),
            ],
            filters: ["first": filterHidingTarget, "second": filterHidingTarget]
        )
        let none = SavedViewCommandPalette.resolve("auth", input: hiddenEverywhere)
        XCTAssertTrue(none.entries.isEmpty, "a row no view shows has no detail the workspace could open")
        XCTAssertEqual(none.note, "No cached pull requests match.")
    }

    func testCIPassUsesEachRowsReadRollupAndOnlyCIChecksDecidePending() {
        let views = [view(id: "v", name: "V")]
        // One screen with an unread-CI gap still shows a row whose own rollup was read: no
        // checks, unknown, success and a pending row all coexist.
        let mixed = evaluation(id: "v", prs: [
            pr("SampleOrg/sampleorg", 1, blockers: []),
            pr("SampleOrg/sampleorg", 2, blockers: [blocker("ci_failed")], ciStatus: "FAILURE"),
            pr("SampleOrg/sampleorg", 3, blockers: [blocker("ci_optional_failed", blocking: false)], ciStatus: "SUCCESS"),
            pr("SampleOrg/sampleorg", 4, blockers: [blocker("ci_pending", blocking: false)], ciStatus: "PENDING"),
            pr("SampleOrg/sampleorg", 5, blockers: [blocker("mergeability_pending", blocking: false)], ciStatus: "SUCCESS"),
            pr("SampleOrg/sampleorg", 6, blockers: [], ciStatus: "UNKNOWN"),
            pr("SampleOrg/sampleorg", 7, blockers: [], ciStatus: "SUCCESS"),
        ], incompleteSources: ["ci"])
        let input = SavedViewPaletteInput(views: views, evaluations: ["v": mixed])

        XCTAssertEqual(
            SavedViewCommandPalette.resolve("ci:pass", input: input).entries.map(\.subtitle),
            ["SampleOrg/sampleorg#3", "SampleOrg/sampleorg#5", "SampleOrg/sampleorg#7"],
            "only rows whose own rollup is success pass; no checks and unknown do not, and the view-level gap does not hide #7"
        )
        XCTAssertEqual(
            SavedViewCommandPalette.resolve("ci:pending", input: input).entries.map(\.subtitle),
            ["SampleOrg/sampleorg#4"],
            "mergeability pending must not be reported as a CI pending"
        )

        let complete = evaluation(id: "v", prs: [
            pr("SampleOrg/sampleorg", 1, blockers: []),
            pr("SampleOrg/sampleorg", 2, blockers: [], ciStatus: "SUCCESS"),
        ])
        XCTAssertEqual(
            SavedViewCommandPalette.resolve(
                "ci:pass",
                input: SavedViewPaletteInput(views: views, evaluations: ["v": complete])
            ).entries.map(\.subtitle),
            ["SampleOrg/sampleorg#2"],
            "a row read with no checks is not a pass"
        )
    }

    @MainActor
    func testPaletteModelDoesNotActivateAnOldResultAfterTheProfileChanges() {
        let model = CommandPaletteModel()
        var views = [view(id: "alpha", name: "Alpha")]
        var actions: [SavedViewPaletteAction] = []
        model.inputProvider = { SavedViewPaletteInput(views: views, evaluations: [:]) }
        model.onAction = { actions.append($0) }
        model.query = "v"
        XCTAssertEqual(model.result.entries.map(\.title), ["Alpha"])

        views = [view(id: "beta", name: "Beta")]
        // Return on the entry the user saw must not act on the old target or open the replacement.
        model.activateSelection()
        XCTAssertTrue(actions.isEmpty)
        XCTAssertEqual(model.result.entries.map(\.title), ["Beta"])
        model.activateSelection()
        XCTAssertEqual(actions, [.selectView(viewID: "beta")], "a second, deliberate choice opens the refreshed entry")

        // A click goes through the same check and likewise waits after the list changes.
        actions = []
        let betaEntry = model.result.entries[0]
        views = [view(id: "gamma", name: "Gamma")]
        model.activate(betaEntry)
        XCTAssertTrue(actions.isEmpty)
        XCTAssertEqual(model.result.entries.map(\.title), ["Gamma"])
        model.activate(betaEntry)
        XCTAssertTrue(actions.isEmpty, "even a repeated click on the old entry cannot dispatch it")
        model.activate(model.result.entries[0])
        XCTAssertEqual(actions, [.selectView(viewID: "gamma")])
    }

    @MainActor
    func testPaletteModelStillOpensTheTargetWhenTheRefreshedListKeepsIt() {
        let model = CommandPaletteModel()
        var views = [view(id: "alpha", name: "Alpha"), view(id: "beta", name: "Beta")]
        var actions: [SavedViewPaletteAction] = []
        model.inputProvider = { SavedViewPaletteInput(views: views, evaluations: [:]) }
        model.onAction = { actions.append($0) }
        model.query = "v"
        model.move(by: 1)
        XCTAssertEqual(model.result.entries[model.selection].title, "Beta")

        views = [view(id: "beta", name: "Beta"), view(id: "alpha", name: "Alpha")]
        model.activateSelection()
        XCTAssertEqual(actions, [.selectView(viewID: "beta")], "the same target at a new position still opens")

        actions = []
        let alpha = model.result.entries.first { $0.title == "Alpha" }!
        views = [view(id: "alpha", name: "Alpha"), view(id: "gamma", name: "Gamma")]
        model.activate(alpha)
        XCTAssertEqual(actions, [.selectView(viewID: "alpha")], "a click on a target that survived the refresh still opens")
    }
}
