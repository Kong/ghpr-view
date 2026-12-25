import XCTest
@testable import PRDashboard

/// The pure adapter both surfaces render from.
final class SavedViewRowsAdapterTests: XCTestCase {

    // MARK: - Fixtures

    private func blocker(_ kind: String = BlockerKind.ciFailed.rawValue, blocking: Bool = true) -> SavedViewAPIBlocker {
        SavedViewAPIBlocker(kind: kind, isBlocking: blocking, severity: 2, count: nil, since: nil)
    }

    private func pr(
        _ number: Int,
        repository: String = "sampleorg/sampleorg",
        title: String? = nil,
        author: String? = "alice",
        stageRaw: String = PRStage.inReview.rawValue,
        actorRaw: String = NextActor.reviewer.rawValue,
        blockers: [SavedViewAPIBlocker] = [],
        updatedAt: Date = Date(timeIntervalSince1970: 1_700_000_000),
        mergedAt: Date? = nil
    ) -> SavedViewEvaluationPR {
        SavedViewEvaluationPR(
            repository: repository,
            number: number,
            title: title ?? "PR \(number)",
            authorLogin: author,
            url: URL(string: "https://github.com/\(repository)/pull/\(number)")!,
            stageRaw: stageRaw,
            actorRaw: actorRaw,
            blockers: blockers,
            updatedAt: updatedAt,
            mergedAt: mergedAt
        )
    }

    private func evaluation(
        id: String = "alpha",
        prs: [SavedViewEvaluationPR] = [],
        membershipKnown: Bool = true,
        progress: SavedViewMilestoneProgress? = nil,
        incompleteSources: [String] = []
    ) -> SavedViewEvaluation {
        SavedViewEvaluation(
            id: id,
            name: "Alpha",
            kind: "builtin",
            scope: "personal",
            isPinned: true,
            isHidden: false,
            lastSyncedAt: Date(timeIntervalSince1970: 1_700_000_500),
            prs: prs,
            membershipKnown: membershipKnown,
            progress: progress,
            incompleteSources: incompleteSources
        )
    }

    private func render(
        _ evaluation: SavedViewEvaluation,
        load: SavedViewLoadState = .received,
        filter: SavedViewQuickFilter = SavedViewQuickFilter(),
        pinOrder: SavedViewPinOrder = SavedViewPinOrder()
    ) -> SavedViewRenderedView {
        SavedViewRowsAdapter.rendered(evaluation, load: load, filter: filter, pinOrder: pinOrder)
    }

    // MARK: - Phase comes from the load state first

    func testAnEvaluationNobodyAskedForYetIsNotDrawnAsAnAnswer() {
        let rendered = render(evaluation(prs: [pr(1)]), load: .notYetRequested)

        XCTAssertEqual(rendered.phase, .notYetEvaluated)
        XCTAssertFalse(rendered.phase.rowsAreMeaningful)
        XCTAssertTrue(rendered.allRows.isEmpty)
    }

    func testALoadInFlightIsNotThePreviousAnswerEvenWhenOneExists() {
        let rendered = render(evaluation(prs: [pr(1, title: "stale")]), load: .loading)

        XCTAssertEqual(rendered.phase, .loading)
        XCTAssertTrue(rendered.allRows.isEmpty)
    }

    func testAFailedReadShowsItsReasonRatherThanAnEmptyList() {
        let rendered = render(evaluation(), load: .failed("rate limited"))

        XCTAssertEqual(rendered.phase, .failed("rate limited"))
        XCTAssertTrue(rendered.allRows.isEmpty)
    }

    // MARK: - Phase from the evaluation

    func testUnknownMembershipIsItsOwnPhaseAndNeverNoPRs() {
        let rendered = render(evaluation(prs: [], membershipKnown: false))

        XCTAssertEqual(rendered.phase, .membershipUnknown)
        XCTAssertFalse(rendered.phase.rowsAreMeaningful)
        // An unknown count is nil, not zero.
        XCTAssertNil(rendered.count.total)
        XCTAssertNil(rendered.count.blocked)
        XCTAssertFalse(rendered.count.isKnown)
    }

    func testKnownAndGenuinelyEmptyIsReadySoNoPRsCanBeShown() {
        let rendered = render(evaluation(prs: []))

        XCTAssertEqual(rendered.phase, .ready)
        XCTAssertTrue(rendered.phase.rowsAreMeaningful)
        XCTAssertEqual(rendered.count, SavedViewCount(total: 0, blocked: 0))
        XCTAssertTrue(rendered.allRows.isEmpty)
    }

    func testKnownMembershipWithUnreadSourcesIsIncompleteAndStillShowsItsRows() {
        let rendered = render(
            evaluation(prs: [pr(1), pr(2)], incompleteSources: ["reviews", ".ci", "a_header"])
        )

        XCTAssertEqual(rendered.phase, .incomplete([".ci", "a_header", "reviews"]))
        XCTAssertEqual(rendered.unavailableSources, [".ci", "a_header", "reviews"])
        XCTAssertEqual(rendered.allRows.map(\.ref.identifier), ["sampleorg/sampleorg#1", "sampleorg/sampleorg#2"])
    }

    func testTheLoadStateOutranksAPreviouslyKnownMembership() {
        let rendered = render(evaluation(prs: [pr(1)]), load: .loading)

        XCTAssertEqual(rendered.phase, .loading)
    }

    // MARK: - Counts

    func testCountsAreComputedWithoutMaterialisingRowsAndCountBlockedRows() {
        let view = evaluation(prs: [
            pr(1, blockers: [blocker()]),
            pr(2),
            pr(3, blockers: [blocker(blocking: false)]),
        ])

        let rendered = render(view)

        XCTAssertEqual(rendered.count, SavedViewCount(total: 3, blocked: 1))
    }

    func testTheCountFollowsTheFilterBecauseTheSwitcherLabelsWhatTheSurfaceShows() {
        let view = evaluation(prs: [pr(1, blockers: [blocker()]), pr(2)])

        let rendered = render(view, filter: SavedViewQuickFilter(onlyBlocking: true))

        XCTAssertEqual(rendered.count, SavedViewCount(total: 1, blocked: 1))
        XCTAssertEqual(rendered.allRows.map(\.ref.identifier), ["sampleorg/sampleorg#1"])
    }

    func testACountOfAZeroRowViewIsZeroAndNotUnknown() {
        let rendered = render(evaluation(prs: [pr(1, mergedAt: Date(timeIntervalSince1970: 1_700_000_000))]))

        // Merged rows are hidden by default, so the view shows nothing — and says so as a count.
        XCTAssertEqual(rendered.count, SavedViewCount(total: 0, blocked: 0))
    }

    // MARK: - Rows

    func testRowsAreNewestFirstWithATieBreakThatDoesNotDependOnInputOrder() {
        let old = Date(timeIntervalSince1970: 1_000)
        let new = Date(timeIntervalSince1970: 2_000)
        let view = evaluation(prs: [pr(2, updatedAt: new), pr(1, updatedAt: new), pr(3, updatedAt: old)])

        XCTAssertEqual(render(view).allRows.map(\.ref.identifier), ["sampleorg/sampleorg#1", "sampleorg/sampleorg#2", "sampleorg/sampleorg#3"])
    }

    func testPinnedRowsComeFirstAndAbsentPinsAreReported() {
        let view = evaluation(prs: [pr(1), pr(2), pr(3)])
        let pins = SavedViewPinOrder(pinned: [
            SavedViewRowRef(repository: "sampleorg/sampleorg", number: 3),
            SavedViewRowRef(repository: "sampleorg/sampleorg", number: 99),
        ])

        let rendered = render(view, pinOrder: pins)

        XCTAssertEqual(rendered.pinnedRows.map(\.ref.identifier), ["sampleorg/sampleorg#3"])
        XCTAssertEqual(rendered.rows.map(\.ref.identifier), ["sampleorg/sampleorg#1", "sampleorg/sampleorg#2"])
        XCTAssertEqual(rendered.absentPinned.map(\.identifier), ["sampleorg/sampleorg#99"])
        XCTAssertTrue(rendered.pinnedRows.allSatisfy(\.isPinned))
        XCTAssertTrue(rendered.rows.allSatisfy { !$0.isPinned })
    }

    func testAFilteredOutPinIsNotShownAsPinned() {
        let view = evaluation(prs: [pr(1, blockers: [blocker()]), pr(2, blockers: [blocker()])])
        let pins = SavedViewPinOrder(pinned: [SavedViewRowRef(repository: "sampleorg/sampleorg", number: 2)])

        let rendered = render(view, filter: SavedViewQuickFilter(onlyBlocking: true), pinOrder: pins)

        XCTAssertEqual(rendered.pinnedRows.map(\.ref.identifier), ["sampleorg/sampleorg#2"])
        XCTAssertEqual(rendered.allRows.map(\.ref.identifier), ["sampleorg/sampleorg#2", "sampleorg/sampleorg#1"])
    }

    // MARK: - No invented values

    func testAStageThisBuildDoesNotKnowReachesTheRowUnchanged() {
        let rendered = render(evaluation(prs: [pr(1, stageRaw: "brand_new_stage", actorRaw: "new_actor")]))
        let row = rendered.allRows[0]

        XCTAssertEqual(row.stageRaw, "brand_new_stage")
        XCTAssertNil(row.stage)
        XCTAssertEqual(row.actorRaw, "new_actor")
        XCTAssertNil(row.actor)
    }

    func testAKnownStageAndActorAreAlsoTyped() {
        let row = render(evaluation(prs: [pr(1)])).allRows[0]

        XCTAssertEqual(row.stage, .inReview)
        XCTAssertEqual(row.actor, .reviewer)
        XCTAssertEqual(row.stageRaw, PRStage.inReview.rawValue)
    }

    func testARowKeepsItsURLAuthorAndMergedTime() {
        let merged = Date(timeIntervalSince1970: 1_700_000_000)
        let row = render(
            evaluation(prs: [pr(7, author: nil, mergedAt: merged)]),
            filter: SavedViewQuickFilter(includeMerged: true)
        ).allRows[0]

        XCTAssertEqual(row.url.absoluteString, "https://github.com/sampleorg/sampleorg/pull/7")
        XCTAssertNil(row.authorLogin)
        XCTAssertTrue(row.isMerged)
        XCTAssertEqual(row.mergedAt, merged)
    }

    // MARK: - Progress is read, never recomputed

    func testMilestoneProgressIsPassedThroughAndAFilterCannotMoveIt() {
        let progress = SavedViewMilestoneProgress(
            repository: "sampleorg/sampleorg",
            title: "v3.10",
            mergedCount: 3,
            openCount: 1
        )
        let view = evaluation(prs: [pr(1, blockers: [blocker()]), pr(2)], progress: progress)

        let unfiltered = render(view).progress
        let filtered = render(view, filter: SavedViewQuickFilter(onlyBlocking: true)).progress

        XCTAssertEqual(filtered, unfiltered)
        XCTAssertEqual(filtered?.completion, 0.75)
        XCTAssertEqual(filtered?.denominator, 4)
        XCTAssertEqual(filtered?.mergedCount, 3)
        XCTAssertTrue(filtered?.hasPercentage == true)
    }

    // MARK: - The counters' reading time is its own fact

    /// The reading time reaches the surface unchanged, and it stays separate from the view's own
    /// `lastSyncedAt`: they are different reads, so substituting one for the other would let an
    /// old milestone count be drawn as freshly synced.
    func testCountsReadingTimeReachesTheSurfaceWithoutBorrowingTheViewsSyncTime() {
        let readAt = Date(timeIntervalSince1970: 1_700_090_000)
        let progress = SavedViewMilestoneProgress(
            repository: "sampleorg/sampleorg",
            title: "v3.10",
            mergedCount: 2,
            openCount: 1,
            fetchedAt: readAt
        )

        let rendered = render(evaluation(prs: [pr(1)], progress: progress))

        XCTAssertEqual(rendered.progress?.fetchedAt, readAt)
        // The fixture's own sync time is a different instant, so an equal value here would mean
        // the adapter had copied the wrong field.
        XCTAssertNotEqual(rendered.lastSyncedAt, readAt)
    }

    /// Unknown membership hides the rows and the counts, and must not take the progress — with
    /// its reading time — down with them.
    func testUnknownMembershipKeepsProgressAndItsReadingTime() {
        let readAt = Date(timeIntervalSince1970: 1_700_090_000)
        let progress = SavedViewMilestoneProgress(
            repository: "sampleorg/sampleorg",
            title: "v3.10",
            mergedCount: 2,
            openCount: 1,
            fetchedAt: readAt
        )

        let rendered = render(
            evaluation(prs: [pr(1)], membershipKnown: false, progress: progress)
        )

        XCTAssertEqual(rendered.phase, .membershipUnknown)
        XCTAssertNil(rendered.count.total)
        XCTAssertNil(rendered.count.blocked)
        XCTAssertEqual(rendered.progress?.completion.map { ($0 * 100).rounded() }, 67)
        XCTAssertEqual(rendered.progress?.mergedCount, 2)
        XCTAssertEqual(rendered.progress?.openCount, 1)
        XCTAssertEqual(rendered.progress?.fetchedAt, readAt)
    }

    /// A count with no recorded reading time is its own answer: not fresh, not stale — nothing was
    /// recorded to compare against, so `nil` reaches the surface rather than a defaulted `false`.
    func testCountsWithNoReadingTimeAnswerUnknownRatherThanFresh() {
        let progress = SavedViewMilestoneProgress(
            repository: "sampleorg/sampleorg",
            title: "v3.10",
            mergedCount: 2,
            openCount: 1
        )

        let display = render(evaluation(progress: progress)).progress

        XCTAssertNil(display?.fetchedAt)
        XCTAssertNil(display?.isStale(answeredAt: Date(timeIntervalSince1970: 1_700_090_000)))
    }

    /// The threshold and the comparison belong to the app's single rule
    /// (`SavedViewMilestoneCache.staleness`): a reading exactly at the threshold is already stale,
    /// and the immediately earlier instant is not.
    func testStalenessComesFromTheSharedRuleAtItsThreshold() {
        let readAt = Date(timeIntervalSince1970: 1_700_000_000)
        let progress = SavedViewMilestoneProgress(
            repository: "sampleorg/sampleorg",
            title: "v3.10",
            mergedCount: 2,
            openCount: 1,
            fetchedAt: readAt
        )
        let display = render(evaluation(progress: progress)).progress

        let justBefore = readAt.addingTimeInterval(SavedViewMilestoneCache.staleAfter - 1)
        let atThreshold = readAt.addingTimeInterval(SavedViewMilestoneCache.staleAfter)

        XCTAssertEqual(display?.isStale(answeredAt: justBefore), false)
        XCTAssertEqual(display?.isStale(answeredAt: atThreshold), true)
    }

    func testAnUnknownMilestoneCounterGivesNoPercentageRatherThanZero() {
        let progress = SavedViewMilestoneProgress(
            repository: "sampleorg/sampleorg",
            title: "v3.10",
            mergedCount: 3,
            openCount: nil
        )

        let display = render(evaluation(progress: progress)).progress

        XCTAssertNil(display?.completion)
        XCTAssertNil(display?.denominator)
        XCTAssertEqual(display?.mergedCount, 3)
        XCTAssertNil(display?.openCount)
        XCTAssertFalse(display?.hasPercentage == true)
    }

    func testAViewWithoutAMilestoneHasNoProgressBar() {
        XCTAssertNil(render(evaluation()).progress)
    }

    // MARK: - Purity

    func testRenderingTheSameInputsTwiceGivesTheSameAnswer() {
        let view = evaluation(prs: [pr(2), pr(1)], incompleteSources: ["reviews"])

        XCTAssertEqual(render(view), render(view))
        XCTAssertEqual(render(view).lastSyncedAt, view.lastSyncedAt)
    }

    // MARK: - Anchors

    func testAnAnchorResolvesToItsRowWhileItIsStillInTheView() {
        let rendered = render(evaluation(prs: [pr(1), pr(2)]))

        XCTAssertEqual(
            rendered.row(for: SavedViewRowRef(repository: "sampleorg/sampleorg", number: 2))?.ref.identifier,
            "sampleorg/sampleorg#2"
        )
        XCTAssertNil(rendered.row(for: SavedViewRowRef(repository: "sampleorg/sampleorg", number: 42)))
        XCTAssertNil(rendered.row(for: nil))
    }
}
