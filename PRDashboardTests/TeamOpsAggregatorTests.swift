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
        members: [String] = ["alice", "bob", "carol"],
        ciThreshold: Int = 3,
        rules: BlockerRules = BlockerRules()
    ) -> TeamOpsInput {
        TeamOpsInput(
            profileID: "team",
            teamContext: TeamContext(
                memberSource: .manual,
                members: members.map(TeamMemberEntry.init(login:)),
                ciCommonCauseThreshold: ciThreshold
            ),
            allPRs: prs,
            visiblePRIDs: visible ?? Set(prs.map(PRKey.init)),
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
        threads: [ReviewThreadSnapshot] = []
    ) -> PRSnapshot {
        var snapshot = PRSnapshot(repo: "Kong/kong", number: number)
        snapshot.state = state
        snapshot.isDraft = draft
        snapshot.authorLogin = "author"
        snapshot.createdAt = now.addingTimeInterval(-72 * 3600)
        snapshot.timelineInspected = true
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
        if let hours = reviewStartedHoursAgo {
            snapshot.readyForReviewAt = now.addingTimeInterval(-hours * 3600)
        }
        if let hours = mergedHoursAgo {
            snapshot.mergedAt = now.addingTimeInterval(-hours * 3600)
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

    func testReviewLoadRecommendsTheLeastBusyMembersUsingTheFullSet() {
        // Five open reviews for bob meets the "busy" threshold; the filter hides four of them.
        let fixture = (1...5).map { pr($0, reviewers: ["bob"]) }
        let visible = Set([PRKey(fixture[0])])

        let summary = TeamOpsAggregator.summary(input(fixture, visible: visible, members: ["alice", "bob", "carol"]))

        let recommended = summary.reviewLoad.filter(\.isRecommended).map(\.login)
        XCTAssertEqual(recommended, ["alice", "carol"], "bob is busy with work the filter is hiding")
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
}

private extension StandupBuckets {
    var bucketsTotal: Int {
        mergedLast24h.count + readyToMerge.count + blocked.count + inReview.count
    }
}
