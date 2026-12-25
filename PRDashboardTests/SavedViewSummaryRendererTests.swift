import XCTest
@testable import PRDashboard

/// Golden tests for the Markdown summaries. Every fixture pins its calendar, so a machine in
/// another time zone renders the same bytes; a failing test here means the format changed, not
/// the machine.
final class SavedViewSummaryRendererTests: XCTestCase {

    private var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        calendar.locale = Locale(identifier: "en_US_POSIX")
        return calendar
    }

    private func options(
        _ template: SavedViewSummaryTemplate = .release,
        includeMerged: Bool = false,
        limit: Int? = nil
    ) -> SavedViewSummaryOptions {
        SavedViewSummaryOptions(
            template: template,
            includeMerged: includeMerged,
            limit: limit,
            excludeWeekends: false,
            calendar: calendar
        )
    }

    private func date(_ iso: String) -> Date {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: iso)!
    }

    private func url(_ repository: String, _ number: Int) -> URL {
        URL(string: "https://github.com/\(repository)/pull/\(number)")!
    }

    private func blocker(
        _ kind: BlockerKind,
        blocking: Bool = true,
        severity: Int = 70,
        count: Int? = nil,
        since: Date? = nil
    ) -> BlockerItem {
        BlockerItem(
            kind: kind,
            isBlocking: blocking,
            severity: severity,
            actor: .author,
            summary: "summary",
            count: count,
            since: since,
            actionURL: nil
        )
    }

    private func pr(
        _ repository: String,
        _ number: Int,
        title: String = "Some change",
        author: String? = "alice",
        stage: PRStage,
        actor: NextActor = .author,
        blockers: [BlockerItem] = [],
        updatedAt: Date? = nil,
        mergedAt: Date? = nil
    ) -> SavedViewSummaryPR {
        SavedViewSummaryPR(
            repository: repository,
            number: number,
            title: title,
            authorLogin: author,
            url: url(repository, number),
            stage: stage,
            primaryActor: actor,
            blockers: blockers,
            updatedAt: updatedAt ?? date("2026-12-08T10:00:00Z"),
            mergedAt: mergedAt
        )
    }

    /// Raw-string fixture: the only way to build a stage, turn or kind this build does not know.
    private func prRaw(
        _ repository: String,
        _ number: Int,
        title: String = "Some change",
        stage: String,
        actor: String,
        blockers: [SavedViewSummaryBlocker] = []
    ) -> SavedViewSummaryPR {
        SavedViewSummaryPR(
            repository: repository, number: number, title: title, authorLogin: "alice",
            url: url(repository, number), stageRaw: stage, actorRaw: actor,
            blockers: blockers, updatedAt: date("2026-12-08T10:00:00Z")
        )
    }

    // MARK: - Release

    func testReleaseSummaryListsBlockersWithCodesAndAge() {
        let input = SavedViewSummaryInput(
            viewID: "release-3-10",
            viewName: "Release 3.10",
            kind: .milestone,
            generatedAt: date("2026-12-09T02:00:00Z"),
            progress: SavedViewMilestoneProgress(
                repository: "SampleOrg/sampleorg",
                title: "3.10.0",
                dueOn: date("2026-12-12T00:00:00Z"),
                mergedCount: 17,
                openCount: 8,
                closedUnmergedCount: 2
            ),
            prs: [
                pr("SampleOrg/sampleorg", 14201, title: "Fix proxy cache race", stage: .blocked, blockers: [
                    blocker(.ciFailed, severity: 90, count: 3, since: date("2026-12-07T01:00:00Z")),
                    blocker(.unresolvedThreads, severity: 80, count: 2, since: date("2026-12-08T02:00:00Z"))
                ]),
                pr("SampleOrg/sampleorg", 14218, title: "Upgrade OpenResty patch", author: "bob", stage: .blocked, blockers: [
                    blocker(.mergeConflict, severity: 70, since: date("2026-12-08T20:00:00Z"))
                ]),
                pr("SampleOrg/sampleorg", 14205, title: "Docs", stage: .ready),
                pr("SampleOrg/sampleorg", 14220, title: "Admin API", stage: .inReview)
            ]
        )

        XCTAssertEqual(
            SavedViewSummaryRenderer.render(input, options: options()),
            """
            ## SampleOrg/sampleorg 3.10.0 — Release blockers
            17/25 Merged (68%) · due 2026-12-12 · 2 blocked · 1 ready to merge

            ### Blocked (2)
            - [SampleOrg/sampleorg#14201](https://github.com/SampleOrg/sampleorg/pull/14201) Fix proxy cache race · @alice · `ci_failed:3` · `unresolved_threads:2` · 2d
            - [SampleOrg/sampleorg#14218](https://github.com/SampleOrg/sampleorg/pull/14218) Upgrade OpenResty patch · @bob · `merge_conflict` · 6h

            ### Ready to merge (1)
            - [SampleOrg/sampleorg#14205](https://github.com/SampleOrg/sampleorg/pull/14205) Docs · @alice

            ### In review (1)
            - [SampleOrg/sampleorg#14220](https://github.com/SampleOrg/sampleorg/pull/14220) Admin API · @alice
            """
        )
    }

    func testNonBlockingSignalsNeverEnterTheSummary() {
        let input = SavedViewSummaryInput(
            viewID: "v",
            viewName: "Mine",
            kind: .search,
            generatedAt: date("2026-12-09T02:00:00Z"),
            prs: [
                pr("SampleOrg/sampleorg", 1, stage: .blocked, blockers: [
                    blocker(.ciFailed, severity: 90),
                    blocker(.ciPending, blocking: false, severity: 20),
                    blocker(.awaitingReview, blocking: false, severity: 10)
                ])
            ]
        )
        let markdown = SavedViewSummaryRenderer.render(input, options: options())
        XCTAssertTrue(markdown.contains("`ci_failed`"))
        XCTAssertFalse(markdown.contains("ci_pending"))
        XCTAssertFalse(markdown.contains("awaiting_review"))
    }

    func testClosedWithoutMergingIsNotShown() {
        let input = SavedViewSummaryInput(
            viewID: "v", viewName: "Mine", kind: .search,
            generatedAt: date("2026-12-09T02:00:00Z"),
            prs: [pr("SampleOrg/sampleorg", 1, stage: .closed), pr("SampleOrg/sampleorg", 2, stage: .ready)]
        )
        let markdown = SavedViewSummaryRenderer.render(input, options: options())
        XCTAssertFalse(markdown.contains("#1]"))
        XCTAssertTrue(markdown.contains("#2]"))
    }

    func testMergedSectionRequiresTheFlag() {
        let input = SavedViewSummaryInput(
            viewID: "v", viewName: "Mine", kind: .search,
            generatedAt: date("2026-12-09T02:00:00Z"),
            prs: [pr("SampleOrg/sampleorg", 3, stage: .merged, mergedAt: date("2026-12-08T20:00:00Z"))]
        )
        XCTAssertFalse(SavedViewSummaryRenderer.render(input, options: options()).contains("#3]"))
        let withMerged = SavedViewSummaryRenderer.render(input, options: options(includeMerged: true))
        XCTAssertTrue(withMerged.contains("### Merged (1)"))
    }

    func testEmptyViewSaysSo() {
        let input = SavedViewSummaryInput(
            viewID: "v", viewName: "Mine", kind: .search,
            generatedAt: date("2026-12-09T02:00:00Z"),
            prs: []
        )
        XCTAssertEqual(
            SavedViewSummaryRenderer.render(input, options: options()),
            """
            ## Mine — Release blockers
            0 blocked · 0 ready to merge

            No pull requests match this view.
            """
        )
    }

    func testIncompleteSourcesAreNamedInAFixedOrder() {
        let input = SavedViewSummaryInput(
            viewID: "v", viewName: "Mine", kind: .search,
            generatedAt: date("2026-12-09T02:00:00Z"),
            prs: [pr("SampleOrg/sampleorg", 1, stage: .ready)],
            // Deliberately unsorted, and a Set: the note must still come out in allCases order.
            incompleteSources: [.reviewThreads, .ci, .header]
        )
        let markdown = SavedViewSummaryRenderer.render(input, options: options())
        XCTAssertTrue(markdown.contains("_Data incomplete: header, reviewThreads, ci_"))
    }

    func testNumbersSortNumericallyAndRepositoriesGroup() {
        let input = SavedViewSummaryInput(
            viewID: "v", viewName: "Mine", kind: .search,
            generatedAt: date("2026-12-09T02:00:00Z"),
            prs: [
                pr("SampleOrg/zeta", 7, stage: .blocked, blockers: [blocker(.ciFailed)]),
                pr("SampleOrg/alpha", 100, stage: .blocked, blockers: [blocker(.ciFailed)]),
                pr("SampleOrg/alpha", 99, stage: .blocked, blockers: [blocker(.ciFailed)]),
                pr("SampleOrg/alpha", 7, stage: .blocked, blockers: [blocker(.ciFailed)])
            ]
        )
        let markdown = SavedViewSummaryRenderer.render(input, options: options())
        let order = ["SampleOrg/alpha#7", "SampleOrg/alpha#99", "SampleOrg/alpha#100", "SampleOrg/zeta#7"]
        let positions = order.map { markdown.range(of: $0)!.lowerBound }
        XCTAssertEqual(positions, positions.sorted())
    }

    func testLongAndMultilineTitlesAreFlattenedAndTruncated() {
        let long = String(repeating: "word ", count: 40)
        let input = SavedViewSummaryInput(
            viewID: "v", viewName: "Mine", kind: .search,
            generatedAt: date("2026-12-09T02:00:00Z"),
            prs: [pr("SampleOrg/sampleorg", 1, title: "line one\nline two", stage: .ready),
                  pr("SampleOrg/sampleorg", 2, title: long, stage: .ready)]
        )
        let markdown = SavedViewSummaryRenderer.render(input, options: options())
        XCTAssertTrue(markdown.contains("line one line two"))
        XCTAssertFalse(markdown.contains("line one\nline two"))
        let longLine = String(markdown.split(separator: "\n").first { $0.contains("#2]") }!)
        XCTAssertTrue(longLine.contains("…"), longLine)
        XCTAssertLessThan(longLine.count, 220)
    }

    func testZeroDenominatorOmitsThePercentage() {
        let input = SavedViewSummaryInput(
            viewID: "v", viewName: "Milestone", kind: .milestone,
            generatedAt: date("2026-12-09T02:00:00Z"),
            progress: SavedViewMilestoneProgress(
                repository: "SampleOrg/sampleorg", title: "3.11.0", mergedCount: 0, openCount: 0, closedUnmergedCount: 4
            ),
            prs: [pr("SampleOrg/sampleorg", 1, stage: .ready)]
        )
        let markdown = SavedViewSummaryRenderer.render(input, options: options())
        XCTAssertTrue(markdown.contains("0 merged"))
        XCTAssertFalse(markdown.contains("%"))
    }

    func testProgressCountsOnlyMergedOverMergedPlusOpen() {
        let input = SavedViewSummaryInput(
            viewID: "v", viewName: "Milestone", kind: .milestone,
            generatedAt: date("2026-12-09T02:00:00Z"),
            progress: SavedViewMilestoneProgress(
                repository: "SampleOrg/sampleorg", title: "3.10.0", mergedCount: 3, openCount: 1, closedUnmergedCount: 96
            ),
            prs: [pr("SampleOrg/sampleorg", 1, stage: .ready)]
        )
        // 96 abandoned PRs must not drag the number down, and truncating the list must not move it.
        let markdown = SavedViewSummaryRenderer.render(input, options: options(limit: 1))
        XCTAssertTrue(markdown.contains("3/4 Merged (75%)"))
    }

    /// The rounding Jonathan asked to pin: 2/3 is 66.67%, and the line must say 67%, not 66%.
    func testTwoOfThreeRendersAsSixtySevenPercent() {
        let input = SavedViewSummaryInput(
            viewID: "v", viewName: "Milestone", kind: .milestone,
            generatedAt: date("2026-12-09T02:00:00Z"),
            progress: SavedViewMilestoneProgress(
                repository: "SampleOrg/sampleorg", title: "3.12.0", mergedCount: 2, openCount: 1
            ),
            prs: [pr("SampleOrg/sampleorg", 1, stage: .ready)]
        )
        let markdown = SavedViewSummaryRenderer.render(input, options: options())
        XCTAssertTrue(markdown.contains("2/3 Merged (67%)"), markdown)
    }

    // MARK: - Truncation

    func testTruncationDistinguishesShownFromMatched() {
        let prs = (1...7).map { pr("SampleOrg/sampleorg", $0, stage: $0 <= 5 ? .blocked : .ready, blockers: $0 <= 5 ? [blocker(.ciFailed)] : []) }
        let input = SavedViewSummaryInput(
            viewID: "v", viewName: "Mine", kind: .search,
            generatedAt: date("2026-12-09T02:00:00Z"),
            prs: prs
        )
        let markdown = SavedViewSummaryRenderer.render(input, options: options(limit: 3))
        XCTAssertTrue(markdown.contains("### Blocked (3 of 5)"), markdown)
        // The budget ran out inside Blocked, but the heading still tells the reader that two
        // PRs are waiting to be merged. Dropping a section is not how a limit should truncate.
        XCTAssertTrue(markdown.contains("### Ready to merge (0 of 2)"), markdown)
        XCTAssertTrue(markdown.contains("_Showing 3 of 7._"), markdown)
    }

    func testALimitLargerThanTheViewChangesNothing() {
        let prs = [pr("SampleOrg/sampleorg", 1, stage: .blocked, blockers: [blocker(.ciFailed)])]
        let input = SavedViewSummaryInput(
            viewID: "v", viewName: "Mine", kind: .search,
            generatedAt: date("2026-12-09T02:00:00Z"), prs: prs
        )
        XCTAssertEqual(
            SavedViewSummaryRenderer.render(input, options: options(limit: 50)),
            SavedViewSummaryRenderer.render(input, options: options())
        )
    }

    // MARK: - Standup

    func testStandupBucketsByStageThenActor() {
        let input = SavedViewSummaryInput(
            viewID: "standup",
            viewName: "My plate",
            kind: .search,
            generatedAt: date("2026-12-09T02:00:00Z"),
            prs: [
                pr("SampleOrg/sampleorg", 1, title: "Needs my review", stage: .inReview, actor: .me,
                   blockers: [blocker(.awaitingReview, blocking: false, severity: 10)]),
                pr("SampleOrg/sampleorg", 2, title: "Waiting on author", stage: .inReview, actor: .author),
                pr("SampleOrg/sampleorg", 3, title: "Ready", stage: .ready),
                pr("SampleOrg/sampleorg", 4, title: "Unknown turn", stage: .inReview, actor: .none),
                pr("SampleOrg/sampleorg", 5, title: "My draft", stage: .draft, actor: .me),
                pr("SampleOrg/sampleorg", 6, title: "Stale draft", stage: .draft, actor: .none)
            ]
        )
        let markdown = SavedViewSummaryRenderer.render(input, options: options(.standup))
        XCTAssertEqual(
            markdown,
            """
            ## My plate — Standup 2026-12-09

            ### Waiting on me (2)
            - [SampleOrg/sampleorg#1](https://github.com/SampleOrg/sampleorg/pull/1) Needs my review · @alice
            - [SampleOrg/sampleorg#5](https://github.com/SampleOrg/sampleorg/pull/5) My draft · @alice

            ### Waiting on others (1)
            - [SampleOrg/sampleorg#2](https://github.com/SampleOrg/sampleorg/pull/2) Waiting on author · @alice

            ### Ready to merge (1)
            - [SampleOrg/sampleorg#3](https://github.com/SampleOrg/sampleorg/pull/3) Ready · @alice

            ### In review (1)
            - [SampleOrg/sampleorg#4](https://github.com/SampleOrg/sampleorg/pull/4) Unknown turn · @alice

            ### Draft (1)
            - [SampleOrg/sampleorg#6](https://github.com/SampleOrg/sampleorg/pull/6) Stale draft · @alice
            """
        )
    }

    func testStandupMergedSectionUsesRealMergeTime() {
        let input = SavedViewSummaryInput(
            viewID: "standup", viewName: "My plate", kind: .search,
            generatedAt: date("2026-12-09T02:00:00Z"),
            prs: [
                pr("SampleOrg/sampleorg", 1, title: "Fresh", stage: .merged, mergedAt: date("2026-12-09T00:00:00Z")),
                pr("SampleOrg/sampleorg", 2, title: "Old", stage: .merged, mergedAt: date("2026-12-05T00:00:00Z")),
                pr("SampleOrg/sampleorg", 3, title: "Unknown merge time", stage: .merged),
                pr("SampleOrg/sampleorg", 4, title: "Future merge time", stage: .merged, mergedAt: date("2026-12-10T00:00:00Z"))
            ]
        )
        let markdown = SavedViewSummaryRenderer.render(input, options: options(.standup, includeMerged: true))
        XCTAssertTrue(markdown.contains("Fresh"))
        XCTAssertFalse(markdown.contains("Old"))
        XCTAssertFalse(markdown.contains("Unknown merge time"))
        XCTAssertFalse(markdown.contains("Future merge time"))
    }

    func testStandupNeverPutsAClosedUnmergedPRUnderReady() {
        let input = SavedViewSummaryInput(
            viewID: "standup", viewName: "My plate", kind: .search,
            generatedAt: date("2026-12-09T02:00:00Z"),
            prs: [pr("SampleOrg/sampleorg", 1, title: "Abandoned", stage: .closed, actor: .none)]
        )
        let markdown = SavedViewSummaryRenderer.render(input, options: options(.standup))
        XCTAssertFalse(markdown.contains("Abandoned"))
        XCTAssertTrue(markdown.contains("No pull requests match this view."))
    }

    func testTheSummaryIsDeterministicForTheSameInput() {
        let input = SavedViewSummaryInput(
            viewID: "v", viewName: "Mine", kind: .search,
            generatedAt: date("2026-12-09T02:00:00Z"),
            prs: (1...12).map {
                pr("SampleOrg/\($0 % 3)", $0, stage: $0 % 2 == 0 ? .blocked : .inReview,
                   actor: $0 % 4 == 0 ? .me : .author,
                   blockers: $0 % 2 == 0 ? [blocker(.ciFailed, count: $0)] : [])
            },
            incompleteSources: [.ci, .reviews]
        )
        let first = SavedViewSummaryRenderer.render(input, options: options(.standup))
        for _ in 0..<5 {
            XCTAssertEqual(SavedViewSummaryRenderer.render(input, options: options(.standup)), first)
        }
    }

    func testANonMilestoneReleaseShowsItsCounts() {
        let input = SavedViewSummaryInput(
            viewID: "v", viewName: "Mine", kind: .search,
            generatedAt: date("2026-12-09T02:00:00Z"),
            prs: [
                pr("SampleOrg/sampleorg", 1, stage: .blocked, blockers: [blocker(.ciFailed)]),
                pr("SampleOrg/sampleorg", 2, stage: .ready)
            ]
        )
        let markdown = SavedViewSummaryRenderer.render(input, options: options())
        XCTAssertTrue(markdown.contains("1 blocked · 1 ready to merge"), markdown)
    }

    func testAStandupBlockedPRWithUnknownTurnKeepsItsOwnHeading() {
        let input = SavedViewSummaryInput(
            viewID: "standup", viewName: "My plate", kind: .search,
            generatedAt: date("2026-12-09T02:00:00Z"),
            prs: [pr("SampleOrg/sampleorg", 1, title: "Nobody knows", stage: .blocked, actor: .none)]
        )
        let markdown = SavedViewSummaryRenderer.render(input, options: options(.standup))
        XCTAssertTrue(markdown.contains("### Blocked (1)"), markdown)
        XCTAssertTrue(markdown.contains("Nobody knows"), markdown)
    }

    func testPartialMilestoneCountsNeverInventTheMissingHalf() {
        let onlyMerged = SavedViewSummaryInput(
            viewID: "v", viewName: "Milestone", kind: .milestone,
            generatedAt: date("2026-12-09T02:00:00Z"),
            progress: SavedViewMilestoneProgress(
                repository: "SampleOrg/sampleorg", title: "3.10.0", mergedCount: 4, openCount: nil
            ),
            prs: [pr("SampleOrg/sampleorg", 1, stage: .ready)]
        )
        let mergedLine = SavedViewSummaryRenderer.render(onlyMerged, options: options())
        XCTAssertTrue(mergedLine.contains("4 merged"), mergedLine)
        XCTAssertFalse(mergedLine.contains("%"), mergedLine)

        let onlyOpen = SavedViewSummaryInput(
            viewID: "v", viewName: "Milestone", kind: .milestone,
            generatedAt: date("2026-12-09T02:00:00Z"),
            progress: SavedViewMilestoneProgress(
                repository: "SampleOrg/sampleorg", title: "3.10.0", mergedCount: nil, openCount: 6
            ),
            prs: [pr("SampleOrg/sampleorg", 1, stage: .ready)]
        )
        let openLine = SavedViewSummaryRenderer.render(onlyOpen, options: options())
        XCTAssertTrue(openLine.contains("6 open"), openLine)
        XCTAssertFalse(openLine.contains("%"), openLine)
    }

    func testARenderedMergedOnlyViewSaysNoMatchesWhenTheSectionIsOff() {
        let input = SavedViewSummaryInput(
            viewID: "v", viewName: "Mine", kind: .search,
            generatedAt: date("2026-12-09T02:00:00Z"),
            prs: [pr("SampleOrg/sampleorg", 1, stage: .merged, mergedAt: date("2026-12-09T00:00:00Z"))]
        )
        XCTAssertTrue(
            SavedViewSummaryRenderer.render(input, options: options())
                .contains("No pull requests match this view.")
        )
        XCTAssertTrue(
            SavedViewSummaryRenderer.render(input, options: options(includeMerged: true))
                .contains("### Merged (1)")
        )
    }

    // MARK: - Values this build does not know

    private func makeInput(prs: [SavedViewSummaryPR]) -> SavedViewSummaryInput {
        SavedViewSummaryInput(
            viewID: "v",
            viewName: "Mine",
            kind: .search,
            generatedAt: date("2026-12-09T02:00:00Z"),
            prs: prs
        )
    }

    func testReleaseGivesAnUnknownStageItsOwnHeadingInsteadOfDroppingIt() {
        let md = SavedViewSummaryRenderer.render(
            makeInput(prs: [prRaw("SampleOrg/sampleorg", 1, title: "Reopened by hand", stage: "reopened", actor: "author")]),
            options: .init(template: .release)
        )
        XCTAssertTrue(md.contains("### Other (1)"), md)
        XCTAssertTrue(md.contains("stage reopened"), md)
        XCTAssertFalse(md.contains("No pull requests match this view."), md)
    }

    func testStandupPutsAnUnknownStageWithAKnownOwnerInThatOwnersGroupExactlyOnce() {
        let md = SavedViewSummaryRenderer.render(
            makeInput(prs: [prRaw("SampleOrg/sampleorg", 1, title: "Reopened by hand", stage: "reopened", actor: "me")]),
            options: .init(template: .standup)
        )
        XCTAssertTrue(md.contains("### Waiting on me (1)"), md)
        XCTAssertTrue(md.contains("stage reopened"), md)
        XCTAssertFalse(md.contains("### Other"), "a known owner must not also appear under Other")
        XCTAssertEqual(md.components(separatedBy: "SampleOrg/sampleorg#1").count - 1, 1, md)
    }

    func testStandupGivesAnUnknownStageAndUnknownOwnerItsOwnHeading() {
        let md = SavedViewSummaryRenderer.render(
            makeInput(prs: [prRaw("SampleOrg/sampleorg", 2, title: "Nobody knows", stage: "reopened", actor: "nobody")]),
            options: .init(template: .standup)
        )
        XCTAssertTrue(md.contains("### Other (1)"), md)
        XCTAssertTrue(md.contains("stage reopened"), md)
        XCTAssertTrue(md.contains("owner nobody"), md)
        XCTAssertFalse(md.contains("Waiting on"), md)
    }

    func testAnUnknownBlockerKindIsShownAsItself() {
        let blocker = SavedViewSummaryBlocker(kind: "flaky_quota", isBlocking: true, severity: 90)
        let md = SavedViewSummaryRenderer.render(
            makeInput(prs: [prRaw("SampleOrg/sampleorg", 3, stage: "blocked", actor: "me", blockers: [blocker])]),
            options: .init(template: .release)
        )
        XCTAssertTrue(md.contains("`flaky_quota`"), md)
        XCTAssertFalse(md.contains("stale"), "an unknown reason must never be relabelled")
    }

    func testAKnownNobodyTurnIsNotTheSameAsAnUnknownOwner() {
        // `none` is a value this build knows: the PR has no owner, which is different from a turn
        // whose name we cannot read. Only the latter prints `owner …`.
        let known = SavedViewSummaryRenderer.render(
            makeInput(prs: [prRaw("SampleOrg/sampleorg", 4, stage: "reopened", actor: "none")]),
            options: .init(template: .standup)
        )
        XCTAssertTrue(known.contains("### Other (1)"), known)
        XCTAssertFalse(known.contains("owner none"), known)

        let unknown = SavedViewSummaryRenderer.render(
            makeInput(prs: [prRaw("SampleOrg/sampleorg", 5, stage: "reopened", actor: "nobody")]),
            options: .init(template: .standup)
        )
        XCTAssertTrue(unknown.contains("owner nobody"), unknown)
    }
}
