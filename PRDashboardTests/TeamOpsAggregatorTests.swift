import XCTest
@testable import PRDashboard

/// The planner window's numbers, and the two ways they lie most easily: counting things the person
/// filtered away, and printing `0` when the data was simply never collected.
final class TeamOpsAggregatorTests: XCTestCase {

    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let calendar = Calendar(identifier: .iso8601)

    private func input(
        _ prs: [PRSnapshot],
        visible: Set<PRKey>? = nil,
        membershipKnown: Bool = true,
        collectionComplete: Bool = true,
        members: [String] = ["alice", "bob", "carol"],
        memberOverrides: [String: MemberOverride] = [:],
        ciThreshold: Int = 3,
        rules: BlockerRules = BlockerRules()
    ) -> TeamOpsInput {
        TeamOpsInput(
            profileID: "team",
            teamContext: TeamContext(
                memberSource: .manual,
                members: members.map(TeamMemberEntry.init(login:)),
                memberOverrides: memberOverrides,
                ciCommonCauseThreshold: ciThreshold
            ),
            allPRs: prs,
            openSetComplete: collectionComplete,
            visiblePRIDs: visible ?? Set(prs.map(PRKey.init)),
            visibleMembershipKnown: membershipKnown,
            rules: rules,
            // Explicit, not a default: a caller must state what the sync did, so "forgot to pass
            // it" cannot masquerade as "no sync was attempted".
            syncOutcome: .notAttempted,
            now: now,
            calendar: calendar
        )
    }

    private func pr(
        _ number: Int,
        state: PRState = .open,
        draft: Bool = false,
        reviewers: [String] = [],
        verdicts: [String: ReviewerVerdict] = [:],
        reviewStartedHoursAgo: Double? = nil,
        mergedHoursAgo: Double? = nil,
        failingCheck: String? = nil,
        incomplete: Set<SourceKind> = [],
        threads: [ReviewThreadSnapshot] = [],
        lastHumanActivityHoursAgo: Double? = nil,
        timelineNeverRequested: Bool = false
    ) -> PRSnapshot {
        var snapshot = PRSnapshot(repo: "SampleOrg/sampleorg", number: number)
        snapshot.state = state
        snapshot.isDraft = draft
        snapshot.authorLogin = "author"
        snapshot.createdAt = now.addingTimeInterval(-72 * 3600)
        // A failed timeline read leaves no usable start (`SavedViewSnapshotMapping` also clears the
        // event), so the fixture must not claim the timeline was inspected in that case.
        snapshot.timelineInspected = !incomplete.contains(.timeline) && !timelineNeverRequested
        snapshot.requestedReviewerLogins = Set(reviewers)
        snapshot.latestReviewerStates = verdicts
        snapshot.reviewThreads = threads
        snapshot.incompleteSources = incomplete
        snapshot.mergeable = .mergeable
        snapshot.mergeStateStatus = .clean
        snapshot.rollupState = failingCheck == nil ? CheckState.success : CheckState.failure
        snapshot.checks = failingCheck.map {
            [CheckSnapshot(id: $0, name: $0, state: .failure, isRequired: true)]
        } ?? [CheckSnapshot(id: "ci", name: "ci", state: .success, isRequired: true)]
        // A failed timeline capture carries no ready-for-review time (`SavedViewSnapshotMapping`
        // clears it), and `reviewStartAt` returns it before its own `timelineInspected` guard, so a
        // gapped or never-requested timeline must not manufacture one.
        if let hours = reviewStartedHoursAgo, snapshot.timelineInspected {
            snapshot.readyForReviewAt = now.addingTimeInterval(-hours * 3600)
        }
        if let hours = mergedHoursAgo {
            snapshot.mergedAt = now.addingTimeInterval(-hours * 3600)
        }
        // Real mapping derives `lastHumanActivityAt` across comments/reviews/threads and leaves it
        // nil when any of those is a gap, so a comment-cleared read must not carry activity.
        if let hours = lastHumanActivityHoursAgo,
           incomplete.isDisjoint(with: [.conversationComments, .reviews, .reviewThreads]) {
            snapshot.lastHumanActivityAt = now.addingTimeInterval(-hours * 3600)
        }
        return snapshot
    }

    // MARK: - #13: "active" is about state, not about the whole list

    func testActiveCountsOnlyOpenPullRequests() {
        let fixture = [
            pr(1),
            pr(2),
            pr(3, draft: true),
            pr(4, state: .merged, mergedHoursAgo: 2),
            pr(5, state: .closed),
        ]

        let summary = TeamOpsAggregator.summary(input(fixture))

        // 1, 2 and the draft are open; merged and closed are not. A implementation that counted
        // everything would say 5, and one that counted "not merged" would say 4.
        XCTAssertEqual(summary.cards.active, .value(3))
    }

    // MARK: - A number that cannot be said must not be said

    func testIncompleteHeaderMakesActiveUnknownRatherThanZero() {
        let fixture = [pr(1, incomplete: [.header])]

        let summary = TeamOpsAggregator.summary(input(fixture))

        XCTAssertEqual(summary.cards.active, .incomplete)
        XCTAssertNil(summary.cards.active.number)
    }

    func testIncompleteMergeSourceBlanksBlockedAndReadyButNotActive() {
        let fixture = [pr(1, incomplete: [.ci])]

        let summary = TeamOpsAggregator.summary(input(fixture))

        XCTAssertEqual(summary.cards.blocked, .incomplete)
        XCTAssertEqual(summary.cards.readyToMerge, .incomplete)
        XCTAssertEqual(summary.cards.active, .value(1), "state is still known; only the verdict is not")
        XCTAssertNoThrow(try XCTUnwrap(summary.cards.blocked.number == nil ? () : nil))
    }

    // MARK: - #14: a median with nothing behind it is not 0h

    func testMedianIsNoSamplesRatherThanZeroWhenNobodyIsWaiting() {
        let fixture = [pr(1), pr(2, state: .merged, mergedHoursAgo: 1)]

        let summary = TeamOpsAggregator.summary(input(fixture))

        XCTAssertEqual(summary.cards.medianReviewWait, .noSamples)
        XCTAssertNil(summary.cards.medianReviewWait.number)
    }

    func testMedianAveragesTheMiddleTwoWhenTheCountIsEven() {
        // Two PRs waiting 10h and 20h: the median is 15h, not one of the two ends.
        let fixture = [
            pr(1, reviewers: ["alice"], reviewStartedHoursAgo: 10),
            pr(2, reviewers: ["bob"], reviewStartedHoursAgo: 20),
        ]

        let summary = TeamOpsAggregator.summary(input(fixture))

        XCTAssertEqual(summary.cards.medianReviewWait, .hours(15))
    }

    func testIncompleteTimelineBlanksTheMedian() {
        let fixture = [pr(1, reviewers: ["alice"], reviewStartedHoursAgo: 10, incomplete: [.timeline])]

        let summary = TeamOpsAggregator.summary(input(fixture))

        XCTAssertEqual(summary.cards.medianReviewWait, .incomplete)
    }

    // MARK: - A completeness fallback is not a review wait

    // The three cases below pin the exact bug: `BlockerEngine` folds a PR with a merge-decision
    // source gap down to `.inReview`, so a failed CI read on an approved, queued PR can silently
    // join the median's sample set and move it to a confident-but-wrong number.

    func testAnApprovedQueuedPRWithFailedCIIsNotAMedianSampleButBlanksTheMedian() {
        // Approved + queued + CI read failed: the engine would have said `.ready`, but the gap forces
        // `.inReview`. Its "wait" is a completeness fallback, so the median must not be a number —
        // the old code counted this as a 12h review wait.
        var queued = pr(1, reviewers: ["alice"], reviewStartedHoursAgo: 12, incomplete: [.ci])
        queued.inMergeQueue = true
        queued.reviewDecision = .approved

        let summary = TeamOpsAggregator.summary(input([queued], members: ["alice"]))

        XCTAssertEqual(summary.cards.medianReviewWait, .incomplete,
                       "a failed CI read must not become a confident median")
    }

    func testAnApprovedQueuedPRWithCompleteSourcesIsNotASampleEither() {
        // Same PR, sources complete: it is genuinely `.ready` and never a review-wait sample, so it
        // cannot move the median. The other PR's 10h wait is the only sample.
        var queued = pr(1, reviewers: ["alice"], reviewStartedHoursAgo: 12)
        queued.inMergeQueue = true
        queued.reviewDecision = .approved
        let waiting = pr(2, reviewers: ["bob"], reviewStartedHoursAgo: 10)

        let summary = TeamOpsAggregator.summary(input([queued, waiting], members: ["alice", "bob"]))

        XCTAssertEqual(summary.cards.medianReviewWait, .hours(10),
                       "the queued PR is ready, not a 12h wait; only the real wait counts")
    }

    func testAGapOnlyInANonMergeSourceKeepsTheSample() {
        // Genuinely in review (requested, not approved) with only `.conversationComments` missing —
        // a non-merge source. The stage is certain, so this stays a sample and the median is a fact.
        let fixture = [pr(1, reviewers: ["alice"], reviewStartedHoursAgo: 6, incomplete: [.conversationComments])]

        let summary = TeamOpsAggregator.summary(input(fixture, members: ["alice"]))

        XCTAssertEqual(summary.cards.medianReviewWait, .hours(6),
                       "a non-merge gap leaves the stage certain, so the sample is kept")
    }

    // MARK: - #15: the filter boundary

    func testCardsFollowTheFilterWhileTablesStayTeamWide() {
        let fixture = (1...5).map { number in
            pr(number, reviewers: number <= 2 ? ["alice"] : ["bob"])
        }
        let visible = Set([PRKey(fixture[0]), PRKey(fixture[1])])

        let summary = TeamOpsAggregator.summary(input(fixture, visible: visible))

        XCTAssertEqual(summary.cards.active, .value(2), "the cards describe what the person is looking at")
        XCTAssertEqual(summary.standupBuckets.bucketsTotal, 2, "the standup follows the filter too")
        let alice = try? XCTUnwrap(summary.reviewLoad.first { $0.login == "alice" })
        let bob = try? XCTUnwrap(summary.reviewLoad.first { $0.login == "bob" })
        XCTAssertEqual(alice?.openReviews, 2)
        // Bob reviews the three PRs that were filtered away: hiding them would make him look free.
        XCTAssertEqual(bob?.openReviews, 3)
    }

    // MARK: - An unread view is not an empty one (Codex review, PR #38)

    /// The workspace hands the aggregator the same empty hit set for "this view filtered everything
    /// out" and "this view was never read". Only `visibleMembershipKnown` tells them apart, and an
    /// unread view must not turn into `0 blocked` — the most reassuring lie on the screen.
    func testAnUnknownViewMembershipBlanksTheCardsAndStandupButNotTheTeamTables() {
        let fixture = (1...3).map { pr($0, reviewers: ["bob"]) }

        let summary = TeamOpsAggregator.summary(
            input(fixture, visible: [], membershipKnown: false, members: ["alice", "bob"])
        )

        XCTAssertEqual(summary.cards.active, .incomplete)
        XCTAssertEqual(summary.cards.blocked, .incomplete)
        XCTAssertEqual(summary.cards.readyToMerge, .incomplete)
        XCTAssertEqual(summary.cards.medianReviewWait, .incomplete)
        XCTAssertTrue(summary.standupBuckets.isUnknown, "empty lists here mean 'no bucket', not 'nothing today'")
        XCTAssertEqual(summary.standupBuckets.bucketsTotal, 0)
        // The team-wide tables never read the filter, so an unknown view cannot take them away.
        XCTAssertEqual(summary.reviewLoad.first { $0.login == "bob" }?.openReviews, 3)
        XCTAssertTrue(summary.incompleteSources.isEmpty, "an unknown filter is not a source gap")
    }

    /// The opposite mistake: a view that really filtered everything out is known to be empty, and
    /// `0` is then the truth. `noSamples` for the median is the existing answer, not `0h`.
    func testAKnownEmptyViewStillReportsZeroAndNoSamples() {
        let fixture = (1...3).map { pr($0, reviewers: ["bob"]) }

        let summary = TeamOpsAggregator.summary(input(fixture, visible: [], membershipKnown: true))

        XCTAssertEqual(summary.cards.active, .value(0))
        XCTAssertEqual(summary.cards.blocked, .value(0))
        XCTAssertEqual(summary.cards.readyToMerge, .value(0))
        XCTAssertEqual(summary.cards.medianReviewWait, .noSamples)
        XCTAssertFalse(summary.standupBuckets.isUnknown)
        XCTAssertEqual(summary.standupBuckets.bucketsTotal, 0)
    }

    /// A view whose rows arrived with a gap is still drawn from those rows: that is a lower bound
    /// the person can act on, and the card's own source gate says which number is unknown. This is
    /// deliberately different from an unknown filter set, which supports no number at all.
    func testAGappedButKnownViewStillShowsTheLowerBoundOfItsRows() {
        let fixture = [pr(1, reviewers: ["bob"], incomplete: [.ci])]
        let visible = Set([PRKey(fixture[0])])

        let summary = TeamOpsAggregator.summary(input(fixture, visible: visible, membershipKnown: true))

        XCTAssertEqual(summary.cards.active, .value(1), "the row exists, so the count is a fact")
        XCTAssertEqual(summary.cards.blocked, .incomplete, "the merge verdict is not known for it")
        XCTAssertFalse(summary.standupBuckets.isUnknown, "the membership is known; only a source is missing")
    }

    func testReviewLoadRecommendsTheLeastBusyMembersUsingTheFullSet() {
        // Five open reviews for bob meets the "busy" threshold; the filter hides four of them.
        let fixture = (1...5).map { pr($0, reviewers: ["bob"]) }
        let visible = Set([PRKey(fixture[0])])

        let summary = TeamOpsAggregator.summary(input(fixture, visible: visible, members: ["alice", "bob", "carol"]))

        let recommended = summary.reviewLoad.filter(\.isRecommended).map(\.login)
        XCTAssertEqual(recommended, ["alice", "carol"], "bob is busy with work the filter is hiding")
    }

    // MARK: - The open set was not collected yet
    //
    // "Not collected" and "collected, and the team is empty" look identical in `allPRs` (both are
    // `[]`) but mean opposite things for a team-wide count: one is "we have not looked", the other
    // is "nobody is busy". The flag must be the collection outcome, never `allPRs.isEmpty`.

    func testBeforeAnyCollectionReviewLoadAndBottlenecksAreUnknownNotZero() {
        let summary = TeamOpsAggregator.summary(
            input([], collectionComplete: false, members: ["alice", "bob", "carol"])
        )
        XCTAssertFalse(summary.reviewLoad.isEmpty)
        XCTAssertTrue(summary.reviewLoad.allSatisfy(\.isUnknown), "an empty pre-collection set is 'not collected', not 'nobody busy'")
        XCTAssertTrue(summary.reviewLoad.allSatisfy { !$0.isRecommended }, "nobody is picked before the set is collected")
        XCTAssertFalse(summary.scope.bottlenecksAreFullSet, "the bottleneck table is not the full set yet")
        XCTAssertFalse(summary.scope.ciCommonCauseIsFullSet)
    }

    func testACollectedEmptyTeamReportsZeroAndMayPick() {
        let summary = TeamOpsAggregator.summary(
            input([], collectionComplete: true, members: ["alice", "bob", "carol"])
        )
        XCTAssertTrue(summary.reviewLoad.allSatisfy { !$0.isUnknown }, "a collected empty team is a real zero")
        XCTAssertTrue(summary.reviewLoad.allSatisfy { $0.openReviews == 0 })
        XCTAssertFalse(summary.reviewLoad.filter(\.isRecommended).isEmpty, "a known-empty team can still say who has room")
        XCTAssertTrue(summary.scope.bottlenecksAreFullSet)
        XCTAssertTrue(summary.scope.ciCommonCauseIsFullSet)
        XCTAssertTrue(summary.bottlenecks.isEmpty, "and 'no blockers' is a true statement here")
    }

    func testACollectedNonEmptyTeamIsUnchangedByTheCompletenessFlag() {
        let fixture = (1...3).map { pr($0, reviewers: ["bob"]) }
        let explicit = TeamOpsAggregator.summary(input(fixture, collectionComplete: true, members: ["alice", "bob", "carol"]))
        let assumed = TeamOpsAggregator.summary(input(fixture, members: ["alice", "bob", "carol"]))
        XCTAssertEqual(explicit, assumed, "with a complete set the flag changes nothing")
        XCTAssertTrue(explicit.scope.bottlenecksAreFullSet)
        XCTAssertEqual(explicit.reviewLoad.first { $0.login == "bob" }?.openReviews, 3)
    }

    func testUnknownViewMembershipWithACompleteCollectionStillShowsTheTeamTables() {
        // The team tables are team-wide facts: an unread *view* blanks only the cards and standup.
        let fixture = (1...3).map { pr($0, reviewers: ["bob"]) }
        let summary = TeamOpsAggregator.summary(
            input(fixture, visible: [], membershipKnown: false, collectionComplete: true, members: ["alice", "bob", "carol"])
        )
        XCTAssertEqual(summary.cards.blocked, .incomplete)
        XCTAssertEqual(summary.cards.active, .incomplete)
        XCTAssertTrue(summary.standupBuckets.isUnknown)
        XCTAssertFalse(summary.reviewLoad.allSatisfy(\.isUnknown), "the team tables stay numeric when the full set is known")
        XCTAssertEqual(summary.reviewLoad.first { $0.login == "bob" }?.openReviews, 3)
    }

    func testAnUncollectedNonEmptyCacheKeepsRowsButMarksThemNotFullSet() {
        // A failed or in-flight refresh keeps last pass's list in the cache while this round did not
        // collect the whole set. The rows are a useful lower bound and stay; what must not happen is
        // the scope claiming they are the full set — the view keys "unknown" off the flags, not off
        // an empty array, so dropping the rows here would throw away information the view could show
        // as a lower bound if it chose to.
        let cached = (1...3).map { pr($0, failingCheck: "Build") }
        let known = TeamOpsAggregator.summary(input(cached, collectionComplete: true, members: ["alice", "bob", "carol"]))
        XCTAssertFalse(known.bottlenecks.isEmpty, "the fixture really produces bottlenecks")
        XCTAssertFalse(known.ciCommonCause.isEmpty, "and a CI common-cause row")
        XCTAssertTrue(known.scope.bottlenecksAreFullSet)

        let stale = TeamOpsAggregator.summary(input(cached, collectionComplete: false, members: ["alice", "bob", "carol"]))
        XCTAssertEqual(stale.bottlenecks, known.bottlenecks, "rows are retained as a lower bound, not blanked")
        XCTAssertEqual(stale.ciCommonCause, known.ciCommonCause, "so is the CI banner")
        XCTAssertFalse(stale.scope.bottlenecksAreFullSet, "but they are not the full set")
        XCTAssertFalse(stale.scope.ciCommonCauseIsFullSet)
        XCTAssertTrue(stale.reviewLoad.allSatisfy(\.isUnknown), "load stays withheld even with a non-empty cache")
    }

    // MARK: - A completed set whose blocker evidence was not read (§ Codex r4904666717)
    //
    // `openSetComplete` says the PR list is whole; it says nothing about whether the sources that
    // can produce a blocker on those PRs were read. A completed list with an unread
    // `.reviewThreads` still shows an empty bottleneck table, which the radar and the report would
    // both print as "No blockers across the team." — the exact claim the cards already refuse.

    func testACompletedSetWithAnUnreadBlockerSourceMakesBottlenecksUnknown() {
        // The PR list is complete, but one PR's review threads were never read. That gap can hide
        // a blocking thread, so "no blockers" is not a claim the data supports.
        //
        // The gap must come from the whole-team union (`incomplete`), never the filtered
        // `visibleIncomplete`: bottlenecks are a team-wide fact, so a filter that hides the one
        // unread PR must not turn "unknown" back into "No blockers".
        let fixture = [
            pr(1, reviewers: ["bob"]),
            pr(2, reviewers: ["bob"], incomplete: [.reviewThreads]),
        ]

        let summary = TeamOpsAggregator.summary(
            input(fixture, collectionComplete: true, members: ["alice", "bob", "carol"])
        )

        XCTAssertFalse(summary.scope.bottlenecksAreFullSet, "a merge-decision source is unread")
        XCTAssertEqual(summary.cards.blocked, .incomplete, "the card and the radar must agree")

        let markdown = TeamOpsRenderer.markdown(summary)
        XCTAssertFalse(markdown.contains("None in this pass."), markdown)
        XCTAssertFalse(markdown.contains("No blockers"), markdown)
        XCTAssertTrue(markdown.contains("Unknown until a complete collection reads every blocker source."), markdown)
    }

    func testRestoringAnUnreadBlockerSourceMakesBottlenecksVisibleAgain() {
        // Same PRs, threads now read: no blocker on any of them, so the radar recovers to a real
        // "none" and the report stops hedging.
        let read = [
            pr(1),
            pr(2),
        ]
        let withGap = [read[0], pr(2, incomplete: [.reviewThreads])]

        let before = TeamOpsAggregator.summary(
            input(withGap, collectionComplete: true, members: ["alice", "bob", "carol"])
        )
        let after = TeamOpsAggregator.summary(
            // The control must be genuinely blocker-free: a fresh PR with nobody assigned and no
            // verdicts would otherwise trip `.unassignedReview`/`.stale` and make `bottlenecks`
            // non-empty for reasons unrelated to the completeness flag under test.
            input(
                read,
                collectionComplete: true,
                members: ["alice", "bob", "carol"],
                rules: BlockerRules(staleHours: 10_000, unassignedReviewHours: 10_000)
            )
        )

        XCTAssertFalse(before.scope.bottlenecksAreFullSet)
        XCTAssertTrue(after.scope.bottlenecksAreFullSet, "the gap was the only reason it was unknown")
        XCTAssertTrue(after.bottlenecks.isEmpty)
        XCTAssertTrue(TeamOpsRenderer.markdown(after).contains("None in this pass."))
    }

    func testAnUnreadCISourceMakesTheCommonCauseBannerUnknown() {
        // The CI common-cause banner has the same failure through `.ci` alone: an unread CI source
        // cannot say there is no shared failing check.
        let fixture = [
            pr(1, failingCheck: "Build"),
            pr(2, failingCheck: "Build", incomplete: [.ci]),
            pr(3, failingCheck: "Build"),
        ]

        let summary = TeamOpsAggregator.summary(
            input(fixture, collectionComplete: true, members: ["alice", "bob", "carol"], ciThreshold: 2)
        )

        XCTAssertFalse(summary.scope.ciCommonCauseIsFullSet, "an unread CI source is not 'no shared failure'")
        let markdown = TeamOpsRenderer.markdown(summary)
        XCTAssertFalse(markdown.contains("No shared failing check."), markdown)
        XCTAssertTrue(markdown.contains("Unknown until a complete collection reads CI status."), markdown)
    }

    func testAnUnreadTimelineHidesTheUnassignedReviewBlockerSoTheRadarGoesUnknown() {
        // Same complete data both times. With the timeline read, a request past the SLA shows as an
        // `unassignedReview` row. Drop the timeline and that row is skipped (`reviewStartAt` needs
        // `timelineInspected`), so an empty table would falsely read as "no blockers" — the radar
        // must say unknown instead.
        let complete = [pr(1, reviewers: ["bob"], reviewStartedHoursAgo: 100)]
        let gapped = [pr(1, reviewers: ["bob"], reviewStartedHoursAgo: 100, incomplete: [.timeline])]

        let shown = TeamOpsAggregator.summary(
            input(complete, collectionComplete: true, members: ["alice", "bob", "carol"])
        )
        XCTAssertTrue(shown.scope.bottlenecksAreFullSet)
        XCTAssertTrue(shown.bottlenecks.contains { $0.kind == .unassignedReview }, "the fixture really produces the row")

        let hidden = TeamOpsAggregator.summary(
            input(gapped, collectionComplete: true, members: ["alice", "bob", "carol"])
        )
        XCTAssertFalse(hidden.scope.bottlenecksAreFullSet, "the row that would prove a blocker cannot be produced")
        XCTAssertFalse(hidden.bottlenecks.contains { $0.kind == .unassignedReview })
        let markdown = TeamOpsRenderer.markdown(hidden)
        XCTAssertFalse(markdown.contains("None in this pass."), markdown)
        XCTAssertTrue(markdown.contains("Unknown until a complete collection reads every blocker source."), markdown)
    }

    func testAnUnreadConversationSourceHidesTheStaleBlockerSoTheRadarGoesUnknown() {
        // The same through `stale`: conversation comments feed `lastHumanActivityAt`; unread, it is
        // unknown and `stale` cannot be judged, so the row disappears rather than reading as
        // "not stalled".
        let complete = [pr(1, reviewers: ["bob"], lastHumanActivityHoursAgo: 100)]
        let gapped = [pr(1, reviewers: ["bob"], incomplete: [.conversationComments], lastHumanActivityHoursAgo: 100)]

        let shown = TeamOpsAggregator.summary(
            input(complete, collectionComplete: true, members: ["alice", "bob", "carol"])
        )
        XCTAssertTrue(shown.bottlenecks.contains { $0.kind == BlockerKind.stale }, "the fixture really produces the stale row")

        let hidden = TeamOpsAggregator.summary(
            input(gapped, collectionComplete: true, members: ["alice", "bob", "carol"])
        )
        XCTAssertFalse(hidden.scope.bottlenecksAreFullSet)
        XCTAssertFalse(hidden.bottlenecks.contains { $0.kind == BlockerKind.stale })
        XCTAssertTrue(TeamOpsRenderer.markdown(hidden)
            .contains("Unknown until a complete collection reads every blocker source."))
    }

    func testATimelineThatWasNeverRequestedAlsoMakesTheRadarUnknown() {
        // A pass that never asked for the timeline keeps `timelineInspected == false` *without*
        // writing a `.timeline` gap, so a gap-set check cannot see it. The row would be missing all
        // the same, so the radar must say unknown; only the per-PR `stageIsDecidable` catches it.
        let fixture = [pr(1, reviewers: ["bob"], reviewStartedHoursAgo: 100, timelineNeverRequested: true)]

        let summary = TeamOpsAggregator.summary(
            input(fixture, collectionComplete: true, members: ["alice", "bob", "carol"])
        )

        XCTAssertTrue(summary.incompleteSources.isEmpty, "no gap was recorded — the read was never asked for")
        XCTAssertFalse(summary.scope.bottlenecksAreFullSet)
        XCTAssertTrue(TeamOpsRenderer.markdown(summary)
            .contains("Unknown until a complete collection reads every blocker source."))
    }

    func testAMergedOrClosedPullRequestWithAMissingSourceDoesNotPinTheRadarToUnknown() {
        // `allPRs` includes PRs merged in the last 24h and closed ones. Those short-circuit in the
        // engine and are not re-observed each pass, so they carry no timeline and often a gap. If
        // the radar judged its evidence on `allPRs`, one would pin it to "unknown" forever — a
        // permanent downgrade worse than the miss it fixes. Only open PRs may decide the verdict.
        let fixture = [
            pr(1, reviewers: ["bob"], reviewStartedHoursAgo: 100),
            pr(2, state: .merged, mergedHoursAgo: 2, incomplete: [.timeline, .reviews]),
            pr(3, state: .closed, incomplete: [.timeline, .reviewThreads]),
        ]

        let summary = TeamOpsAggregator.summary(
            input(fixture, collectionComplete: true, members: ["alice", "bob", "carol"])
        )

        XCTAssertTrue(summary.scope.bottlenecksAreFullSet, "merged/closed gaps must not blank the radar")
        XCTAssertTrue(summary.bottlenecks.contains { $0.kind == .unassignedReview })
    }

    // MARK: - A review source that was not collected
    //
    // An unread review request makes a busy reviewer look free; an unread review list makes a
    // finished request look open. Either one turns "who has room" into a guess that reads like a
    // fact, so the whole table has to say "unknown" and recommend nobody.

    func testAnUnreadReviewRequestListMakesReviewLoadUnknownRatherThanEmpty() {
        // Every reviewer request is missing from this snapshot (the read failed), so a naive count
        // says alice (who is actually reviewing all three) has nothing open and should be picked.
        let fixture = (1...3).map { pr($0, reviewers: [], incomplete: [.reviewRequests]) }

        let summary = TeamOpsAggregator.summary(input(fixture, members: ["alice", "bob", "carol"]))

        XCTAssertFalse(summary.reviewLoad.isEmpty)
        XCTAssertTrue(summary.reviewLoad.allSatisfy(\.isUnknown), "the count is unknown for everyone, not zero")
        XCTAssertTrue(summary.reviewLoad.allSatisfy { !$0.isRecommended }, "nobody is picked from an unknown table")
        XCTAssertTrue(summary.reviewLoad.allSatisfy { $0.openReviews == 0 })
    }

    func testAnUnreadReviewHistoryDoesNotBlankAnOpenCountThatPendingRequestsStillSupport() {
        // The count reads only `requestedReviewerLogins`, so a missing `.reviews` cannot change it.
        // `.reviews` feeds only the "who was involved" set for oversized rosters, so the open
        // count stays a real answer here instead of being blanked for the wrong reason.
        let fixture = [pr(1, reviewers: ["alice"], incomplete: [.reviews])]

        let summary = TeamOpsAggregator.summary(input(fixture, members: ["alice", "bob"]))

        XCTAssertFalse(summary.reviewLoad.contains(where: \.isUnknown))
        XCTAssertEqual(summary.reviewLoad.first { $0.login == "alice" }?.openReviews, 1)
    }

    func testACountedRequestWithoutAStartDatesOnlyTheOverdueFigure() {
        // The request is counted (open is a fact) but `reviewStartAt` is nil because the timeline
        // was not read; "0 overdue" would claim the SLA was met. Only overdue becomes unknown.
        let fixture = [pr(1, reviewers: ["alice"], incomplete: [.timeline])]

        let summary = TeamOpsAggregator.summary(input(fixture, members: ["alice", "bob"]))

        let alice = summary.reviewLoad.first { $0.login == "alice" }
        XCTAssertEqual(alice?.openReviews, 1, "the open count is still evidence-backed")
        XCTAssertEqual(alice?.isOverdueUnknown, true)
        XCTAssertEqual(alice?.isUnknown, false)
    }

    func testAnUndatedRequestOnOneMemberDoesNotBlankAnotherMembersOverdue() {
        // Isolation: bob's request has a start and is genuinely overdue; alice's is undated. Only
        // alice's overdue is unknown — bob still shows a real number.
        let fixture = [
            pr(1, reviewers: ["alice"], incomplete: [.timeline]),
            pr(2, reviewers: ["bob"], reviewStartedHoursAgo: 100),
        ]

        let summary = TeamOpsAggregator.summary(input(fixture, members: ["alice", "bob"]))

        let alice = summary.reviewLoad.first { $0.login == "alice" }
        let bob = summary.reviewLoad.first { $0.login == "bob" }
        XCTAssertEqual(alice?.isOverdueUnknown, true)
        XCTAssertEqual(alice?.overdueReviews, 0)
        XCTAssertEqual(bob?.isOverdueUnknown, false)
        XCTAssertEqual(bob?.overdueReviews, 1, "a dated request still reports its real overdue count")
    }

    func testATimedRequestKeepsTheOriginalOverdueAnswer() {
        // When every counted request has a start, nothing is unknown and the numbers are unchanged.
        let fixture = [
            pr(1, reviewers: ["alice"], reviewStartedHoursAgo: 100),
            pr(2, reviewers: ["alice"], reviewStartedHoursAgo: 1),
        ]

        let summary = TeamOpsAggregator.summary(input(fixture, members: ["alice"]))

        let alice = summary.reviewLoad.first { $0.login == "alice" }
        XCTAssertEqual(alice?.openReviews, 2)
        XCTAssertEqual(alice?.overdueReviews, 1)
        XCTAssertEqual(alice?.isOverdueUnknown, false)
        XCTAssertEqual(alice?.isUnknown, false)
    }

    // MARK: - A member's own SLA wins over the team threshold

    func testAMembersOwnSLACountsARequestTheTeamThresholdWouldCallOnTime() {
        // The exact case in the report: alice's SLA is 8h, the team threshold is 24h, and her request
        // is 12h old. Under the team threshold it is "not overdue", but it is past *her* SLA — which
        // is the number Settings shows next to her — so it must count for her.
        let fixture = [pr(1, reviewers: ["alice"], reviewStartedHoursAgo: 12)]

        let summary = TeamOpsAggregator.summary(input(
            fixture, members: ["alice"], memberOverrides: ["alice": MemberOverride(slaHours: 8)]
        ))

        let alice = summary.reviewLoad.first { $0.login == "alice" }
        XCTAssertEqual(alice?.overdueReviews, 1, "12h is past her 8h SLA")
        XCTAssertEqual(alice?.isOverdueUnknown, false)
    }

    func testWithoutAnOverrideTheTeamThresholdStillDecides() {
        // The fallback: same 12h request, but no per-member SLA, so the team's 24h threshold applies
        // and the request is not overdue. A fix that ignored the absence of an override would break
        // this.
        let fixture = [pr(1, reviewers: ["alice"], reviewStartedHoursAgo: 12)]

        let summary = TeamOpsAggregator.summary(input(fixture, members: ["alice"]))

        let alice = summary.reviewLoad.first { $0.login == "alice" }
        XCTAssertEqual(alice?.overdueReviews, 0, "12h is within the team's 24h threshold")
    }

    func testALenientPersonalSLAExemptsARequestTheTeamThresholdWouldFlag() {
        // The override cuts both ways: bob's SLA is 72h, the team threshold is 24h, and his request is
        // 30h old. Past the team threshold, still within his own — so it is not overdue for him.
        let fixture = [pr(1, reviewers: ["bob"], reviewStartedHoursAgo: 30)]

        let summary = TeamOpsAggregator.summary(input(
            fixture, members: ["bob"], memberOverrides: ["bob": MemberOverride(slaHours: 72)]
        ))

        let bob = summary.reviewLoad.first { $0.login == "bob" }
        XCTAssertEqual(bob?.overdueReviews, 0, "30h is within his 72h SLA")
    }

    func testTheRenderedReportUsesTheMembersOwnSLA() {
        // The overdue number travels into the rendered report unchanged; the same 12h/8h case must
        // print `1 overdue`, not `0 overdue`, or the tables would disagree with Settings.
        let fixture = [pr(1, reviewers: ["alice"], reviewStartedHoursAgo: 12)]
        let summary = TeamOpsAggregator.summary(input(
            fixture, members: ["alice"], memberOverrides: ["alice": MemberOverride(slaHours: 8)]
        ))

        let markdown = TeamOpsRenderer.markdown(summary)
        XCTAssertTrue(markdown.contains("@alice: 1 open, 1 overdue"), markdown)
    }

    func testBusyAndRecommendationDoNotRestOnUnknownOverdue() {
        // `isBusy` and recommendation read the open count, which is known even when overdue is not;
        // an undated request must not be able to hide a busy reviewer.
        let fixture = (1...5).map { pr($0, reviewers: ["bob"], incomplete: [.timeline]) }

        let summary = TeamOpsAggregator.summary(input(fixture, members: ["alice", "bob", "carol"]))

        let bob = summary.reviewLoad.first { $0.login == "bob" }
        XCTAssertEqual(bob?.openReviews, 5)
        XCTAssertEqual(bob?.isBusy, true, "busy is decided by the known open count")
        XCTAssertEqual(bob?.isRecommended, false, "a busy reviewer is never recommended, dated or not")
    }

    func testTheRenderedReportPrintsUnknownReviewLoadAsADashNotZero() {
        let fixture = [pr(1, reviewers: ["alice"], incomplete: [.reviewRequests])]

        let markdown = TeamOpsRenderer.markdown(
            TeamOpsAggregator.summary(input(fixture, members: ["alice", "bob"]))
        )

        XCTAssertFalse(markdown.contains("0 open"))
        XCTAssertTrue(markdown.contains("@alice: — open, — overdue"))
        XCTAssertFalse(markdown.contains("recommended"))
    }

    /// The report has to say the same thing the window does: an unread view is `—`, never four
    /// zeroes, and the reason sits under the numbers instead of being left to the reader.
    func testTheRenderedReportPrintsAnUnknownViewScopeAsADashNotZero() {
        let fixture = [pr(1, reviewers: ["alice"])]

        let markdown = TeamOpsRenderer.markdown(
            TeamOpsAggregator.summary(input(fixture, visible: [], membershipKnown: false, members: ["alice"]))
        )

        XCTAssertTrue(markdown.contains("- active: —"))
        XCTAssertTrue(markdown.contains("- blocked: —"))
        XCTAssertTrue(markdown.contains("- ready to merge: —"))
        XCTAssertTrue(markdown.contains("- median review wait: —"))
        XCTAssertTrue(markdown.contains("- merged (24h): —"), "the standup uses the same placeholder")
        XCTAssertTrue(markdown.contains("- in review: —"))
        XCTAssertFalse(markdown.contains("- active: 0"))
        XCTAssertTrue(markdown.contains("not established for this pass"),
                      "`—` needs its reason, or it reads as nothing to report")
        XCTAssertTrue(markdown.contains("@alice: 1 open"), "the team-wide table is untouched")
    }

    func testTheRenderedReportPrintsOnlyTheUnknownOverdueAsADash() {
        // `open` is known and must be printed; only `overdue` is unknown.
        let fixture = [pr(1, reviewers: ["alice"], incomplete: [.timeline])]

        let markdown = TeamOpsRenderer.markdown(
            TeamOpsAggregator.summary(input(fixture, members: ["alice"]))
        )

        XCTAssertTrue(markdown.contains("@alice: 1 open, — overdue"), markdown)
        XCTAssertFalse(markdown.contains("0 overdue"))
    }

    func testAGapOnAClosedPullRequestDoesNotBlankReviewLoad() {
        // Only open PRs are counted, so a merged PR whose review read failed cannot change today's
        // load; the table stays a real answer.
        let fixture = [
            pr(1, reviewers: ["alice"]),
            pr(2, state: .merged, mergedHoursAgo: 2, incomplete: [.reviews, .reviewRequests]),
        ]

        let summary = TeamOpsAggregator.summary(input(fixture, members: ["alice", "bob"]))

        XCTAssertFalse(summary.reviewLoad.contains(where: \.isUnknown))
        XCTAssertFalse(summary.reviewLoad.contains(where: \.isOverdueUnknown))
        XCTAssertEqual(summary.reviewLoad.first { $0.login == "alice" }?.openReviews, 1)
    }

    func testAnUnreadReviewRequestListDoesNotDropMembersFromAnOversizedRoster() {
        // Above the cap, members with no *visible* involvement are called degraded and hidden. With
        // the request read missing, nobody looks involved, so nobody may be judged degraded.
        let members = (1...13).map { "user\($0)" }
        let fixture = (1...3).map { pr($0, reviewers: [], incomplete: [.reviewRequests]) }

        let summary = TeamOpsAggregator.summary(input(fixture, members: members))

        XCTAssertTrue(summary.degradedMembers.isEmpty, "an incomplete involvement set must not hide members")
        XCTAssertEqual(summary.reviewLoad.count, 13)
    }

    // MARK: - A re-request after an earlier verdict is still open

    func testAReviewerAskedAgainAfterReviewingIsStillCountedAsOpen() {
        // GitHub drops a pending request when the review is submitted, so `requested` and a verdict
        // for the same login means "reviewed, then asked again" — still outstanding. Counting the
        // verdict as completion would hide an open request (and could recommend a busy reviewer).
        let fixture = [
            pr(1, reviewers: ["alice"], verdicts: ["alice": ReviewerVerdict(state: .approved)]),
            pr(2, reviewers: ["alice"]),
            pr(3, reviewers: ["bob"], verdicts: ["bob": ReviewerVerdict(state: .changesRequested)]),
        ]

        let summary = TeamOpsAggregator.summary(input(fixture, members: ["alice", "bob"]))

        XCTAssertEqual(summary.reviewLoad.first { $0.login == "alice" }?.openReviews, 2)
        XCTAssertEqual(summary.reviewLoad.first { $0.login == "bob" }?.openReviews, 1)
    }

    // MARK: - The cards' completeness is the visible set's, not the team's

    func testAGapOnAFilteredOutPullRequestDoesNotBlankTheCards() {
        // A filtered-away PR with no CI cannot change what the visible cards say. Before, its gap
        // blanked blocked/ready for a set where every visible PR had complete evidence.
        let hidden = pr(2, incomplete: [.ci])
        let fixture = [pr(1), hidden]
        let visible = Set([PRKey(fixture[0])])

        let summary = TeamOpsAggregator.summary(input(fixture, visible: visible))
        let visibleOnly = TeamOpsAggregator.summary(input([fixture[0]]))

        // Same visible set, with and without the gapped PR in `allPRs`: the cards must agree.
        XCTAssertEqual(summary.cards.blocked, visibleOnly.cards.blocked)
        XCTAssertEqual(summary.cards.blocked, .value(1), "the visible PR is genuinely blocked (stale, unassigned)")
        XCTAssertEqual(summary.cards.readyToMerge, visibleOnly.cards.readyToMerge)
        XCTAssertEqual(summary.cards.active, .value(1))
        XCTAssertEqual(
            summary.incompleteSources,
            [.ci],
            "the summary still reports the team-wide gap separately"
        )
    }

    func testAGapOnAFilteredOutPullRequestDoesNotBlankTheMedianWait() {
        let hidden = pr(2, reviewers: ["bob"], reviewStartedHoursAgo: 20, incomplete: [.timeline])
        let shown = pr(1, reviewers: ["alice"], reviewStartedHoursAgo: 10)
        let visible = Set([PRKey(shown)])

        let summary = TeamOpsAggregator.summary(input([shown, hidden], visible: visible))

        XCTAssertEqual(summary.cards.medianReviewWait, .hours(10))
    }

    func testAGapOnAVisiblePullRequestStillBlanksTheCards() {
        // The counterpart: scoping completeness to the filter must not stop a visible gap from
        // blanking the card. Otherwise the fix would be "never blank".
        let fixture = [pr(1, incomplete: [.ci])]

        let summary = TeamOpsAggregator.summary(input(fixture))

        XCTAssertEqual(summary.cards.blocked, .incomplete)
        XCTAssertEqual(summary.cards.readyToMerge, .incomplete)
    }

    // MARK: - The Blocked card is a blocker verdict, not just a merge verdict (Codex r4905011794)
    //
    // `blocked` counts blockers, so a gap in any source that can *hide* one — not only the merge
    // sources — makes the count a guess. The radar and standup already judge this per PR through
    // `stageIsDecidable`; the Blocked card must agree with them instead of printing a confident `0`.
    // Ready stays on the merge-source gate: that convergence is a logged follow-up, not this fix.

    func testAVisibleOpenPRWhoseTimelineGappedBlanksTheBlockedCard() {
        // `.timeline` is not a merge source, so the old merge-only gate let a number through — but
        // an unread timeline drops `reviewStartAt`, which hides `unassignedReview`.
        let fixture = [pr(1, reviewers: ["alice"], incomplete: [.timeline])]

        let summary = TeamOpsAggregator.summary(input(fixture))

        XCTAssertEqual(summary.cards.blocked, .incomplete, "a blocker source is unread; '0 blocked' is not a fact")
    }

    func testAVisibleOpenPRWhoseTimelineWasNeverAskedBlanksTheBlockedCard() {
        // The pass never asked for the timeline: no `.timeline` gap is written, so a set-based gate
        // still looks complete. Only the per-PR `stageIsDecidable` catches this state — that is the
        // shape this fix has to have, not a widened source set.
        let fixture = [pr(1, reviewers: ["alice"], timelineNeverRequested: true)]

        let summary = TeamOpsAggregator.summary(input(fixture))

        XCTAssertTrue(summary.incompleteSources.isEmpty, "a never-requested read writes no gap")
        XCTAssertEqual(summary.cards.blocked, .incomplete, "the stage is a guess even with an empty gap set")
    }

    func testAVisibleOpenPRMissingItsConversationReadBlanksTheBlockedCard() {
        // An unread `.conversationComments` clears `lastHumanActivityAt`, which hides `stale`.
        let fixture = [pr(1, reviewers: ["alice"], incomplete: [.conversationComments])]

        let summary = TeamOpsAggregator.summary(input(fixture))

        XCTAssertEqual(summary.cards.blocked, .incomplete)
    }

    func testRestoringTheUnreadTimelineRecoversTheRealBlockedCount() {
        // The same two PRs before and after PR#1's timeline read. PR#1 is genuinely blocked
        // (requested, nobody reviewed, wait past the threshold); PR#2 is a clean review wait short
        // of the threshold and plays a part on both sides:
        //  * gapped  — it has no gap, so `.incomplete` can only come from PR#1's unread timeline;
        //              if the gate were removed the answer would be `.value(0)`, never `—`.
        //  * restored — it guards against widening the blocker surface: counting all visible open
        //              PRs (or "awaiting review") would yield 2 here, so `.value(1)` catches that.
        // Only PR#1's `.timeline` changes between the two halves, so the transition is what is pinned.
        let gapped = [pr(1, reviewers: ["alice"], incomplete: [.timeline]), pr(2, reviewers: ["bob"], reviewStartedHoursAgo: 10)]
        // An unread timeline leaves `reviewStartAt` nil, so `unassignedReview` cannot even fire —
        // removing the gate would print `0 blocked`, not `—`. The assertion has to be `.incomplete`.
        XCTAssertEqual(TeamOpsAggregator.summary(input(gapped)).cards.blocked, .incomplete)

        let restored = [pr(1, reviewers: ["alice"]), pr(2, reviewers: ["bob"], reviewStartedHoursAgo: 10)]
        XCTAssertEqual(TeamOpsAggregator.summary(input(restored)).cards.blocked, .value(1), "exactly PR#1 is blocked")
    }

    func testAGapOnAFilteredOutOpenPRDoesNotBlankTheBlockedCard() {
        // The filtered-away gap is outside what the person is looking at, so it cannot take the
        // number away. `blocked` judges the visible open set, never the team-wide one.
        let hidden = pr(2, reviewers: ["bob"], incomplete: [.timeline])
        let shown = pr(1)
        let visible = Set([PRKey(shown)])

        let summary = TeamOpsAggregator.summary(input([shown, hidden], visible: visible))

        XCTAssertEqual(summary.cards.blocked, .value(1), "only the visible open PR counts")
        XCTAssertEqual(summary.incompleteSources, [.timeline], "the team-wide gap is still reported separately")
    }

    func testAGapOnAMergedOrClosedPRDoesNotBlankTheBlockedCard() {
        // Merged/closed PRs short-circuit in the engine and are not re-observed each pass, so they
        // legitimately carry no timeline and every source reads as missing. Without `state == .open`
        // the card would be pinned to `—` forever; it must stay numeric.
        let fixture = [
            pr(1),
            pr(2, state: .merged, mergedHoursAgo: 2, incomplete: [.ci, .timeline]),
            pr(3, state: .closed, incomplete: [.timeline]),
        ]

        let summary = TeamOpsAggregator.summary(input(fixture))

        XCTAssertEqual(summary.cards.blocked, .value(1), "only the open PR can be blocked")
    }

    func testAGapThatBlanksBlockedStillLeavesReadyNumeric() {
        // Scope lock: only Blocked moved. A ready PR whose merge sources are complete keeps its
        // number even while a missing timeline blanks Blocked. If this ever goes `—`, the shared
        // gate was replaced wholesale instead of split.
        var queued = pr(1, reviewers: ["alice"], timelineNeverRequested: true)
        queued.inMergeQueue = true
        queued.reviewDecision = .approved

        let summary = TeamOpsAggregator.summary(input([queued]))

        XCTAssertEqual(summary.cards.blocked, .incomplete, "the timeline was never asked, so Blocked is unknown")
        XCTAssertEqual(summary.cards.readyToMerge, .value(1), "Ready still gates on the merge sources only")
    }

    // MARK: - CI common cause

    func testSharedFailingCheckBecomesOneBannerRowAboveTheThreshold() {
        let fixture = (1...3).map { pr($0, failingCheck: "unit-tests") }

        let summary = TeamOpsAggregator.summary(input(fixture, ciThreshold: 3))

        XCTAssertEqual(summary.ciCommonCause.map(\.checkName), ["unit-tests"])
        XCTAssertEqual(summary.ciCommonCause.first?.prCount, 3)
    }

    func testBelowThresholdProducesNoBanner() {
        let fixture = (1...2).map { pr($0, failingCheck: "unit-tests") }

        let summary = TeamOpsAggregator.summary(input(fixture, ciThreshold: 3))

        XCTAssertTrue(summary.ciCommonCause.isEmpty)
    }

    // MARK: - Standup

    func testMergedWithoutAMergeTimeIsNotGuessedIntoTheBucket() {
        var merged = pr(1, state: .merged)
        merged.mergedAt = nil
        let withTime = pr(2, state: .merged, mergedHoursAgo: 3)

        let summary = TeamOpsAggregator.summary(input([merged, withTime]))

        XCTAssertEqual(summary.standupBuckets.mergedLast24h, [PRKey(withTime)])
    }

    func testOldMergeFallsOutOfTheLast24hBucket() {
        let old = pr(1, state: .merged, mergedHoursAgo: 30)

        let summary = TeamOpsAggregator.summary(input([old]))

        XCTAssertTrue(summary.standupBuckets.mergedLast24h.isEmpty)
    }

    // A queued, approved PR is `ready` once GitHub has answered every merge-decision source. With a
    // source missing the engine folds it into `.inReview`, so bucketing it would turn a guess into
    // a count — the rows go `—` instead.
    private func queuedApprovedPR(_ number: Int, incomplete: Set<SourceKind> = []) -> PRSnapshot {
        var snapshot = pr(
            number,
            reviewers: ["alice"],
            verdicts: ["alice": ReviewerVerdict(state: .approved)],
            incomplete: incomplete
        )
        snapshot.inMergeQueue = true
        return snapshot
    }

    private func standupSection(_ markdown: String) -> String {
        markdown.components(separatedBy: "## Standup").last ?? ""
    }

    func testAVisibleOpenPRMissingItsCIReadBlanksTheVerdictRowsButNotTheMergedCount() {
        let fixture = [queuedApprovedPR(1, incomplete: [.ci])]

        let summary = TeamOpsAggregator.summary(input(fixture))
        let buckets = summary.standupBuckets

        XCTAssertEqual(buckets.stageUnknownReason, .verdictSourcesUnread(affectedCount: 1))
        XCTAssertFalse(buckets.isUnknown, "the view's membership is known; one member's evidence is not")
        XCTAssertTrue(buckets.readyToMerge.isEmpty, "a folded stage must never be counted as ready")
        XCTAssertTrue(buckets.inReview.isEmpty)

        let standup = standupSection(TeamOpsRenderer.markdown(summary))
        XCTAssertTrue(standup.contains("- ready to merge: —"), standup)
        XCTAssertTrue(standup.contains("- blocked: —"), standup)
        XCTAssertTrue(standup.contains("- in review: —"), standup)
        XCTAssertTrue(standup.contains("- merged (24h): 0"), "merging is decided by state and stays a number")
        XCTAssertTrue(standup.contains("1 open pull request in this view could not be judged"), standup)
    }

    func testCompletingTheUnreadCIReadBringsTheVerdictRowsBack() {
        XCTAssertNotNil(
            TeamOpsAggregator.summary(input([queuedApprovedPR(1, incomplete: [.ci])])).standupBuckets.stageUnknownReason
        )

        let complete = TeamOpsAggregator.summary(input([queuedApprovedPR(1)]))

        XCTAssertNil(complete.standupBuckets.stageUnknownReason)
        XCTAssertEqual(complete.standupBuckets.readyToMerge.map(\.display), ["SampleOrg/sampleorg#1"])
        let standup = standupSection(TeamOpsRenderer.markdown(complete))
        XCTAssertFalse(standup.contains("- ready to merge: —"), standup)
    }

    func testAGapOnAFilteredOutPRDoesNotBlankTheVerdictRows() {
        let visible = pr(1, reviewers: ["alice"])
        let filteredAway = queuedApprovedPR(2, incomplete: [.ci])

        let summary = TeamOpsAggregator.summary(input([visible, filteredAway], visible: [PRKey(visible)]))

        XCTAssertNil(summary.standupBuckets.stageUnknownReason, "a PR nobody is looking at cannot blank the rows")
    }

    func testAMergedPRWithEverySourceMissingLeavesTheVerdictRowsNumbered() {
        // Merged PRs are observed once and then only on rotation, so every source is missing. They
        // are decided by `state`, not by those sources: blanking the rows would make the standup
        // unknown forever for any team that merged something yesterday.
        let merged = pr(1, state: .merged, mergedHoursAgo: 2, incomplete: Set(SourceKind.allCases))

        let summary = TeamOpsAggregator.summary(input([merged]))

        XCTAssertNil(summary.standupBuckets.stageUnknownReason)
        XCTAssertEqual(summary.standupBuckets.mergedLast24h.count, 1)
        let standup = standupSection(TeamOpsRenderer.markdown(summary))
        XCTAssertTrue(standup.contains("- merged (24h): 1"), standup)
        XCTAssertTrue(standup.contains("- ready to merge: 0"), standup)
    }

    func testAnOrdinaryRoundLeavesTheVerdictRowsNumbered() {
        let fixture = [
            queuedApprovedPR(1),
            pr(2, reviewers: ["bob"], verdicts: ["bob": ReviewerVerdict(state: .changesRequested)]),
        ]

        let buckets = TeamOpsAggregator.summary(input(fixture)).standupBuckets

        XCTAssertNil(buckets.stageUnknownReason)
        XCTAssertEqual(buckets.readyToMerge.count, 1)
        XCTAssertEqual(buckets.blocked.count, 1)
        XCTAssertEqual(buckets.inReview.count, 0)
    }

    func testAVisibleOpenPRWhoseTimelineWasNeverAskedBlanksTheVerdictRows() {
        // "Not asked" writes no `.timeline` gap, so the incompleteness set looks clean while
        // `unassignedReview` still cannot be judged. The verdict is a guess either way.
        var snapshot = pr(
            1,
            reviewers: ["alice"],
            verdicts: ["alice": ReviewerVerdict(state: .approved)]
        )
        snapshot.timelineInspected = false

        let summary = TeamOpsAggregator.summary(input([snapshot]))

        XCTAssertEqual(summary.standupBuckets.stageUnknownReason, .verdictSourcesUnread(affectedCount: 1))
        XCTAssertFalse(summary.standupBuckets.isUnknown)
    }

    func testAVisibleOpenPRMissingItsConversationReadBlanksTheVerdictRows() {
        // Without conversation comments `lastHumanActivityAt` is nil, so the `stale` blocker is
        // skipped and a long-idle PR would be counted as if it were fine.
        let summary = TeamOpsAggregator.summary(input([queuedApprovedPR(1, incomplete: [.conversationComments])]))

        XCTAssertEqual(summary.standupBuckets.stageUnknownReason, .verdictSourcesUnread(affectedCount: 1))
    }

    // MARK: - Determinism

    func testSameInputProducesTheSameSummaryTwice() {
        let fixture = (1...6).map { number in
            pr(number, reviewers: ["alice", "bob"], failingCheck: number.isMultiple(of: 2) ? "e2e" : nil)
        }
        let sample = input(fixture)

        XCTAssertEqual(TeamOpsAggregator.summary(sample), TeamOpsAggregator.summary(sample))
        XCTAssertEqual(
            TeamOpsAggregator.summary(sample).reviewLoad.map(\.login),
            TeamOpsAggregator.summary(sample).reviewLoad.map(\.login),
            "array order is part of the answer"
        )
    }

    func testDuplicatePullRequestsAreCountedOnce() {
        let duplicate = pr(1)
        let summary = TeamOpsAggregator.summary(input([duplicate, duplicate]))

        XCTAssertEqual(summary.cards.active, .value(1))
    }

    // MARK: - Which list Team Ops reads

    func testTheTeamTablesReadThePublishedRoundNotTheLiveList() {
        // A marker only the published list carries, so "which list came back" is provable even when
        // both lists are otherwise the same shape: a field-by-field merge would drop it.
        struct PublishedMarker: Error {}
        let published = PRList(
            lastUpdated: Date(timeIntervalSince1970: 100),
            pullRequests: [],
            isLoading: false,
            error: PublishedMarker()
        )
        let live = PRList(
            lastUpdated: Date(timeIntervalSince1970: 200),
            pullRequests: [],
            isLoading: true,
            error: nil
        )
        // A refresh repaints `live` with frames; the tables must keep reading the finished round.
        let chosen = TeamOpsRoundSource.list(published: published, live: live)
        XCTAssertEqual(chosen.lastUpdated, published.lastUpdated)
        XCTAssertTrue(
            chosen.error is PublishedMarker,
            "the whole published list must win — not a field-by-field mix with the live one"
        )
        // No round yet: the live list stands in (the completeness predicate then says "not complete").
        XCTAssertEqual(
            TeamOpsRoundSource.list(published: nil, live: live).lastUpdated,
            live.lastUpdated
        )
    }

    func testAnUnobservedReviewRequestInTheInputMakesLoadsUnknown() {
        // The half of the guarantee that lives in the aggregator: a PR whose review requests the pass
        // has not read yet makes the whole load table "unknown", because it could hide a new request.
        // The other half — keeping such frames out of the input in the first place — is
        // `TeamOpsRoundSource`, nailed above; together they are "an incremental frame never marks a
        // half-finished pass as a full set".
        let lastRound = [pr(7, reviewers: ["alice"])]
        let frames = [pr(7, reviewers: ["alice"]), pr(8, reviewers: ["bob"], incomplete: [.reviewRequests])]

        let fromRound = TeamOpsAggregator.summary(input(lastRound, collectionComplete: true))
        XCTAssertEqual(fromRound.reviewLoad.first { $0.login == "alice" }?.isUnknown, false)
        XCTAssertEqual(fromRound.reviewLoad.first { $0.login == "alice" }?.openReviews, 1)
        let bobInRound = fromRound.reviewLoad.first { $0.login == "bob" }
        XCTAssertEqual(bobInRound?.isUnknown, false)
        XCTAssertEqual(
            bobInRound?.openReviews,
            0,
            "the published round does not contain PR#8 yet, so its reviewer is not counted"
        )

        let fromFrames = TeamOpsAggregator.summary(input(frames, collectionComplete: true))
        XCTAssertTrue(
            fromFrames.reviewLoad.allSatisfy(\.isUnknown),
            "the frame-added PR's unread review requests make the whole table unknown"
        )

        // Once the pass completes and both PRs are published, PR#8's reviewer is counted for real.
        let published = TeamOpsAggregator.summary(input(
            [pr(7, reviewers: ["alice"]), pr(8, reviewers: ["bob"])],
            collectionComplete: true
        ))
        XCTAssertEqual(published.reviewLoad.first { $0.login == "bob" }?.openReviews, 1)
    }
}

private extension StandupBuckets {
    var bucketsTotal: Int {
        mergedLast24h.count + readyToMerge.count + blocked.count + inReview.count
    }
}

/// Team Ops may fill its team-wide tables only from a complete pass of the current account. Each
/// case below is a way that goes wrong: no pass yet, a pass from another account, a pass the new
/// configuration has invalidated. The refresh-in-progress case is the one where "incomplete" would
/// be the wrong answer.
final class TeamOpsRoundCompletenessTests: XCTestCase {
    private func auth(_ username: String?) -> LocalAuthSnapshot {
        LocalAuthSnapshot(isAuthenticated: username != nil, username: username, method: "oauth")
    }

    func testColdStartWithDiskCacheIsNotACompleteRound() {
        // The list may be non-empty from a persisted cache, but no pass has published (the stamp is
        // not persisted), so there is nothing current to describe.
        XCTAssertFalse(TeamOpsRoundCompleteness.isComplete(
            publishedAt: nil,
            publishedUsername: nil,
            auth: auth("alice")
        ))
    }

    func testAPublishedRoundForTheSameAccountIsComplete() {
        XCTAssertTrue(TeamOpsRoundCompleteness.isComplete(
            publishedAt: Date(),
            publishedUsername: "alice",
            auth: auth("alice")
        ))
    }

    func testARefreshInProgressStillCountsAsComplete() {
        // No `isLoading` input on purpose: the team tables read the last *published* round, not the
        // live list a refresh is repainting, so a refresh in progress leaves that round complete and
        // the numbers stay rather than flicker to "unknown".
        XCTAssertTrue(TeamOpsRoundCompleteness.isComplete(
            publishedAt: Date(),
            publishedUsername: "alice",
            auth: auth("alice")
        ))
    }

    func testADirectAccountSwitchIsNotCompleteUntilTheNewAccountPublishes() {
        // A→B: `prList` and the stamp still carry A's complete round while B is signed in. A matching
        // timestamp must not let B inherit A's team-wide numbers.
        XCTAssertFalse(
            TeamOpsRoundCompleteness.isComplete(
                publishedAt: Date(),
                publishedUsername: "alice",
                auth: auth("bob")
            ),
            "B must not inherit A's numbers"
        )
        // B's first pass publishes: now it is B's complete round.
        XCTAssertTrue(TeamOpsRoundCompleteness.isComplete(
            publishedAt: Date(),
            publishedUsername: "bob",
            auth: auth("bob")
        ))
    }

    func testAConfigurationChangeDropsTheRoundUntilANewPassPublishes() {
        // `updateConfiguration` clears the published stamp when the configuration changes, so the
        // surfaces read "unknown" until a round runs under the new configuration.
        XCTAssertFalse(
            TeamOpsRoundCompleteness.isComplete(
                publishedAt: nil,
                publishedUsername: nil,
                auth: auth("alice")
            ),
            "no round under the new configuration yet"
        )
        XCTAssertTrue(TeamOpsRoundCompleteness.isComplete(
            publishedAt: Date(),
            publishedUsername: "alice",
            auth: auth("alice")
        ))
    }

    func testASignedOutUserIsNeverComplete() {
        XCTAssertFalse(TeamOpsRoundCompleteness.isComplete(
            publishedAt: Date(),
            publishedUsername: "alice",
            auth: LocalAuthSnapshot(isAuthenticated: false, username: "alice", method: nil)
        ))
        XCTAssertFalse(TeamOpsRoundCompleteness.isComplete(
            publishedAt: Date(),
            publishedUsername: nil,
            auth: LocalAuthSnapshot(isAuthenticated: false, username: nil, method: nil)
        ))
    }

    func testAPublishedRoundWithNoUsernameIsNotTrustedForASignedInUser() {
        // Guards the nil==nil trap: a signed-in alice with an un-attributed published round must not
        // read as "complete".
        XCTAssertFalse(TeamOpsRoundCompleteness.isComplete(
            publishedAt: Date(),
            publishedUsername: nil,
            auth: auth("alice")
        ))
    }

}

/// The round is only invalidated when the collected set or how it is judged changes. A colour, a
/// Slack template, a notification target — the common save — must not throw a complete round away.
final class CollectionFingerprintTests: XCTestCase {
    func testReorderingOrDuplicatingRepositoriesIsTheSameFingerprint() {
        var a = Configuration.default
        a.repositories = ["sampleorg/a", "sampleorg/b"]
        var b = a
        b.repositories = ["sampleorg/b", "sampleorg/a", "sampleorg/a"]
        XCTAssertEqual(PRManager.collectionFingerprint(a), PRManager.collectionFingerprint(b))
    }

    func testAFieldThatChangesTheSetOrItsJudgementChangesTheFingerprint() {
        let base = PRManager.collectionFingerprint(Configuration.default)
        func changed(_ mutate: (inout Configuration) -> Void) -> String {
            var config = Configuration.default
            mutate(&config)
            return PRManager.collectionFingerprint(config)
        }
        XCTAssertNotEqual(base, changed { $0.repositories = ["sampleorg/only"] })
        XCTAssertNotEqual(base, changed { $0.showDrafts.toggle() })
        XCTAssertNotEqual(base, changed { $0.minimumApprovalsForReadyToMerge += 1 })
        XCTAssertNotEqual(base, changed { $0.ciStatusExcludeFilter = "flaky" })
    }

    func testAnOrdinarySettingSaveKeepsTheFingerprint() {
        let base = PRManager.collectionFingerprint(Configuration.default)
        func changed(_ mutate: (inout Configuration) -> Void) -> String {
            var config = Configuration.default
            mutate(&config)
            return PRManager.collectionFingerprint(config)
        }
        XCTAssertEqual(base, changed { $0.slackMessageTemplate = "on it" })
        XCTAssertEqual(base, changed { $0.notificationsEnabled.toggle() })
        XCTAssertEqual(base, changed { $0.refreshInterval = 900 })
        XCTAssertEqual(base, changed { $0.jiraServerURL = "https://example.atlassian.net" })
    }
}

/// Team Ops' two-step setup: what counts as done, and the states that are not "not set up".
final class TeamOpsSetupTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let defaultViews = BuiltinViews.normalized([])
    private let teamViews = RecommendedViews.applying(
        to: BuiltinViews.normalized([]),
        preset: .team
    )

    private func setup(
        kind: ProfileKind = .team,
        context: TeamContext,
        views: [SavedViewDefinition]? = nil,
        syncOutcome: TeamSyncOutcome = .notAttempted,
        openSetComplete: Bool = true,
        prs: [PRSnapshot] = [PRSnapshot(repo: "sampleorg/sampleorg", number: 1)]
    ) -> TeamOpsSetup {
        TeamOpsSetup.resolve(
            profileKind: kind,
            teamContext: context,
            views: views ?? defaultViews,
            syncOutcome: syncOutcome,
            openSetComplete: openSetComplete,
            allPRs: prs,
            now: now
        )
    }

    func testAPersonalProfileNeverShowsTheTeamGuide() {
        let result = setup(
            kind: .personal,
            context: TeamContext(memberSource: .manual, members: [])
        )
        XCTAssertFalse(result.isTeamProfile)
        XCTAssertFalse(result.needsOnboarding)
    }

    func testATeamWithNoMembersHasBothStepsPending() {
        let result = setup(context: TeamContext(memberSource: .manual, members: []))
        XCTAssertTrue(result.needsOnboarding)
        XCTAssertFalse(result.hasConfiguredRoster)
        XCTAssertFalse(result.hasTeamViews)
        XCTAssertEqual(result.memberCount, 0)
    }

    func testMembersWithoutTeamViewsMarksStepOneCompleteAndStepTwoPending() {
        let result = setup(context: TeamContext(
            memberSource: .manual,
            members: [TeamMemberEntry(login: "alice")]
        ))
        XCTAssertTrue(result.needsOnboarding)
        XCTAssertTrue(result.hasConfiguredRoster)
        XCTAssertFalse(result.hasTeamViews)
        XCTAssertEqual(result.memberCount, 1)
    }

    func testAChosenGitHubTeamIsConfiguredEvenWhenTheSyncFailed() {
        let context = TeamContext(
            memberSource: .githubTeam,
            members: [],
            githubTeam: GitHubTeamCache(
                org: "sampleorg",
                slug: "gateway",
                lastSyncedAt: now.addingTimeInterval(-100),
                logins: [],
                lastFailure: TeamSyncFailure(reason: "forbidden", at: now)
            )
        )
        let result = setup(
            context: context,
            syncOutcome: .failed(reason: "forbidden"),
            prs: []
        )
        XCTAssertTrue(result.hasConfiguredRoster, "choosing a GitHub Team is step one")
        XCTAssertFalse(result.hasMembersAvailable)
        XCTAssertEqual(result.memberCount, 0)
        XCTAssertEqual(result.syncFailureReason, "forbidden",
                       "a chosen team whose sync failed is not 'no members configured'")
    }

    func testApplyingTheTeamPresetMarksStepTwoCompleteAndHidesTheGuide() {
        let result = setup(
            context: TeamContext(
                memberSource: .manual,
                members: [TeamMemberEntry(login: "alice")]
            ),
            views: teamViews
        )
        XCTAssertFalse(result.needsOnboarding)
        XCTAssertTrue(result.hasConfiguredRoster)
        XCTAssertTrue(result.hasTeamViews)
        XCTAssertTrue(result.hasPullRequests)
    }

    func testConfiguredTeamWithoutPullRequestsIsNotOnboarding() {
        let result = setup(
            context: TeamContext(
                memberSource: .manual,
                members: [TeamMemberEntry(login: "alice")]
            ),
            views: teamViews,
            prs: []
        )
        XCTAssertFalse(result.needsOnboarding)
        XCTAssertFalse(result.hasPullRequests)
    }

    func testPinningOnlyMilestonesIsNotTeamViews() {
        let onlyMilestones = BuiltinViews.normalized([]).map { view -> SavedViewDefinition in
            var copy = view
            copy.display.pinned = view.id == BuiltinViews.milestonesID
            return copy
        }
        let result = setup(
            context: TeamContext(
                memberSource: .manual,
                members: [TeamMemberEntry(login: "alice")]
            ),
            views: onlyMilestones
        )
        XCTAssertFalse(result.hasTeamViews, "the Personal preset pins Milestones too")
        XCTAssertTrue(result.needsOnboarding)
        XCTAssertEqual(result.viewsStepAction, .applyTeamViews)
    }

    func testCompletedViewsStepOnlyOpensSettingsAndNeverReappliesThePreset() {
        let withTeamViewsButNoRoster = setup(
            context: TeamContext(memberSource: .manual, members: []),
            views: teamViews
        )
        XCTAssertTrue(withTeamViewsButNoRoster.needsOnboarding)
        XCTAssertTrue(withTeamViewsButNoRoster.hasTeamViews)
        XCTAssertFalse(withTeamViewsButNoRoster.hasConfiguredRoster)
        XCTAssertEqual(withTeamViewsButNoRoster.teamStepAction, .openTeamSettings)
        XCTAssertEqual(withTeamViewsButNoRoster.viewsStepAction, .openViewsSettings,
                       "a completed step only navigates; it must not reorder the draft again")

        let pending = setup(context: TeamContext(memberSource: .manual, members: []))
        XCTAssertEqual(pending.viewsStepAction, .applyTeamViews)
        XCTAssertEqual(pending.teamStepAction, .openTeamSettings)
    }
}
