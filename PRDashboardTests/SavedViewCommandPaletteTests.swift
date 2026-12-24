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
        blockers: [SavedViewAPIBlocker] = []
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
            mergedAt: nil
        )
    }

    private func evaluation(
        id: String,
        name: String = "View",
        kind: String = "search",
        prs: [SavedViewEvaluationPR] = [],
        membershipKnown: Bool = true,
        progress: SavedViewMilestoneProgress? = nil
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
            incompleteSources: []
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
            milestone: MilestoneBinding(repo: "Kong/kong", title: "3.10", number: 42, includeMerged: true, additionalQuery: nil)
        )
        let progress = SavedViewMilestoneProgress(
            repository: "Kong/kong",
            title: "3.10",
            mergedCount: 5,
            openCount: 5
        )
        let evaluation = evaluation(
            id: "release-310",
            name: "Release 3.10",
            kind: "milestone",
            prs: [
                pr("Kong/kong", 1, blockers: [blocker("ci_failed")]),
                pr("Kong/kong", 2),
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
        XCTAssertEqual(entry.subtitle, "Kong/kong #42")
        XCTAssertEqual(entry.detail, "50% · 5 merged / 10 total · 1 blocked")
        XCTAssertEqual(entry.action, .selectView(viewID: "release-310"))
    }

    func testMilestoneWithoutCountsOrMembershipSaysUnknownInsteadOfZero() {
        let definition = view(
            id: "release-310",
            name: "Release 3.10",
            kind: .milestone,
            milestone: MilestoneBinding(repo: "Kong/kong", title: "3.10", number: 42, includeMerged: true, additionalQuery: nil)
        )
        let progress = SavedViewMilestoneProgress(
            repository: "Kong/kong",
            title: "3.10",
            mergedCount: nil,
            openCount: 7
        )
        let evaluation = evaluation(
            id: "release-310",
            kind: "milestone",
            prs: [pr("Kong/kong", 1, blockers: [blocker("ci_failed")])],
            membershipKnown: false,
            progress: progress
        )
        let input = SavedViewPaletteInput(views: [definition], evaluations: ["release-310": evaluation])
        let entry = SavedViewCommandPalette.resolve("ms 3.10", input: input).entries[0]
        XCTAssertEqual(entry.detail, "Progress unknown · Blocked unknown")
    }

    func testZeroDenominatorHasNoProgressToShow() {
        let progress = SavedViewMilestoneProgress(
            repository: "Kong/kong",
            title: "Empty",
            mergedCount: 0,
            openCount: 0
        )
        XCTAssertEqual(SavedViewCommandPalette.progressText(progress), "No progress to show")
    }

    func testUnboundMilestoneSectionSelectsTheAggregateView() {
        let section = MilestoneSectionViewData(
            id: "kong/kong#7",
            repository: "Kong/kong",
            title: "3.10",
            dueOn: nil,
            openCount: 3,
            cachedOpenCount: 12,
            rows: [],
            isTracked: false
        )
        let input = SavedViewPaletteInput(
            views: [],
            evaluations: [:],
            milestones: MilestoneViewData(sections: [section], unplacedRowCount: 0, droppedTrackedMilestones: 0, excludedClosedMilestones: 0)
        )
        let result = SavedViewCommandPalette.resolve("ms 3.10", input: input)
        XCTAssertEqual(result.entries.count, 1)
        XCTAssertEqual(result.entries[0].subtitle, "Kong/kong #7")
        XCTAssertEqual(result.entries[0].detail, "3 open tracked · 12 open on GitHub · 0 blocked")
        XCTAssertEqual(result.entries[0].action, .selectView(viewID: BuiltinViews.milestonesID))
    }

    func testMilestoneViewsTakePrecedenceOverTheSameCachedSection() {
        let definition = view(
            id: "release-310",
            name: "Release 3.10",
            kind: .milestone,
            milestone: MilestoneBinding(repo: "Kong/kong", title: "3.10", number: 7, includeMerged: true, additionalQuery: nil)
        )
        let section = MilestoneSectionViewData(
            id: "kong/kong#7",
            repository: "Kong/kong",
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
        let shared = pr("Kong/kong", 42, blockers: [blocker("ci_failed")])
        let input = SavedViewPaletteInput(
            views: views,
            evaluations: [
                "first": evaluation(id: "first", prs: [shared]),
                "second": evaluation(id: "second", prs: [shared, pr("Kong/kong", 43, title: "Other")]),
            ]
        )
        let result = SavedViewCommandPalette.resolve("ci:fail", input: input)
        XCTAssertEqual(result.mode, .cacheFilter)
        XCTAssertEqual(result.entries.count, 1)
        XCTAssertEqual(result.entries[0].subtitle, "Kong/kong#42")
        XCTAssertEqual(result.entries[0].action, .openPR(viewID: "first", repository: "Kong/kong", number: 42))
        XCTAssertEqual(result.entries[0].detail, "@alice · blocked: ci_failed")
    }

    func testCacheFilterMatchesAuthorStageBlockedAndQuotedPhrases() {
        let input = SavedViewPaletteInput(
            views: [view(id: "v", name: "V")],
            evaluations: ["v": evaluation(id: "v", prs: [
                pr("Kong/kong", 1, title: "fix: auth timeout", author: "alice", stage: "blocked", blockers: [blocker("ci_failed")]),
                pr("Kong/kong", 2, title: "docs only", author: "bob", stage: "ready", blockers: []),
                pr("Kong/kong", 3, title: "fix: auth timeout", author: "bob", stage: "blocked", blockers: [blocker("ci_pending", blocking: false)]),
            ])]
        )

        XCTAssertEqual(
            SavedViewCommandPalette.resolve("@alice", input: input).entries.map(\.subtitle),
            ["Kong/kong#1"]
        )
        XCTAssertEqual(
            SavedViewCommandPalette.resolve("stage:blocked blocked", input: input).entries.map(\.subtitle),
            ["Kong/kong#1"]
        )
        XCTAssertEqual(
            SavedViewCommandPalette.resolve("ci:pending", input: input).entries.map(\.subtitle),
            ["Kong/kong#3"]
        )
        XCTAssertEqual(
            SavedViewCommandPalette.resolve("\"auth timeout\" @bob", input: input).entries.map(\.subtitle),
            ["Kong/kong#3"]
        )
        XCTAssertEqual(
            SavedViewCommandPalette.resolve("2", input: input).entries.map(\.subtitle),
            ["Kong/kong#2"]
        )
    }

    func testCacheFilterSkipsViewsWhoseMembershipIsUnknownAndSaysWhenNothingIsCached() {
        let input = SavedViewPaletteInput(
            views: [view(id: "v", name: "V")],
            evaluations: ["v": evaluation(id: "v", prs: [pr("Kong/kong", 1)], membershipKnown: false)]
        )
        let result = SavedViewCommandPalette.resolve("@alice", input: input)
        XCTAssertTrue(result.entries.isEmpty)
        XCTAssertEqual(result.note, "No cached round yet. Open the panel or refresh to collect pull requests.")
    }

    func testCacheFilterReportsInvalidTokens() {
        XCTAssertEqual(SavedViewCommandPalette.parseFilter("@ alice"), .invalid("@ needs a login, for example @octocat"))
        XCTAssertEqual(SavedViewCommandPalette.parseFilter("ci:broken"), .invalid("ci: accepts fail or pending."))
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
        XCTAssertEqual(result.note, "ci: accepts fail or pending.")
    }
}
