import XCTest
@testable import PRDashboard

/// #89: the Saved Views numbers (the rail's counts and the menu bar badge) blanked for the whole
/// of every refresh — a refresh repaints the live list with half-finished frames and each frame
/// pushes a round with `openSetComplete == false`. The numbers now stay on the last complete
/// published round of this account while the refresh is in flight, and only then.
final class SavedViewsRoundSourceTests: XCTestCase {

    private let retainedAt = Date(timeIntervalSince1970: 1_700_000_000)
    private let currentTicket = RefreshTicket(profileID: "profile-a", generation: 4)

    // MARK: - Fixtures

    private func pr(
        _ number: Int,
        category: PRCategory = .mentioned,
        unreadThread: Bool = false,
        needsReview: Bool = false
    ) -> PullRequest {
        let threads: [ReviewThread] = unreadThread
            ? [ReviewThread(id: "t\(number)", isResolved: false, isOutdated: false, path: "a.swift",
                            line: 1,
                            comments: [ReviewComment(id: "c\(number)", author: "x", body: "hi",
                                                     createdAt: retainedAt)])]
            : []
        return PullRequest(
            id: number, number: number, title: "PR \(number)", author: "tester", authorAvatarURL: nil,
            repositoryOwner: "owner", repositoryName: "repo",
            url: URL(string: "https://github.com/owner/repo/pull/\(number)")!,
            state: .open, isDraft: false,
            createdAt: retainedAt.addingTimeInterval(-3600), updatedAt: retainedAt, mergedAt: nil,
            body: nil, conversationComments: [], lastCommitAt: retainedAt, headCommitOid: "abc",
            reviewThreads: threads, category: category, hasBaseConflicts: false,
            ciStatus: .success, checkSuccessCount: 1, checkFailureCount: 0, checkPendingCount: 0,
            githubCIState: "SUCCESS", myLastReviewState: nil, myLastReviewAt: nil,
            reviewAttention: needsReview ? .needed : .excluded,
            reviewRequestedAt: needsReview ? retainedAt : nil,
            myThreadsAllResolved: false, approvalCount: 0, changesRequestedCount: 0,
            ciExtendedInfo: nil
        )
    }

    private func list(_ prs: [PullRequest], lastUpdated: Date, isLoading: Bool = false) -> PRList {
        PRList(lastUpdated: lastUpdated, pullRequests: prs, isLoading: isLoading, error: nil)
    }

    private var bar: PinnedSlots {
        PinnedSlots(pinning: [BuiltinViews.authoredID, BuiltinViews.reviewRequestedID],
                    fixed: PinnedSlots.allID, resolving: { _ in true })
    }

    /// The readings the rail and the badge are built from for one round.
    private func readings(for round: SavedViewsRoundSource.Round) -> [String: SlotReading] {
        SlotReadings.readings(
            slots: bar,
            pullRequests: round.list.allPRs.filter { $0.state == .open },
            openSetComplete: round.openSetComplete,
            evaluations: []
        )
    }

    /// The complete published round: one authored PR with an unread thread, one review PR waiting
    /// on me. Rail numbers: My PRs 1, Reviews 1, All 2; menu bar badge 2 (union of the pinned slots).
    private var published: PRList {
        list([pr(1, category: .authored, unreadThread: true),
              pr(2, category: .reviewRequest, needsReview: true)], lastUpdated: retainedAt)
    }

    /// What a mid-refresh placeholder frame looks like: the same PRs, heavy fields not filled in
    /// yet, so a number read from this list is not the answer.
    private var placeholderFrame: PRList {
        list([pr(1, category: .authored), pr(2, category: .reviewRequest)],
             lastUpdated: retainedAt.addingTimeInterval(5), isLoading: true)
    }

    // MARK: - While a refresh is in flight

    func testARefreshInFlightKeepsTheLastCompleteNumbers() {
        let live = placeholderFrame
        let round = SavedViewsRoundSource.round(
            live: live, liveOpenSetComplete: false,
            published: published, publishedIsComplete: true,
            publishedTicket: currentTicket, activeTicket: currentTicket, refreshing: true
        )

        XCTAssertTrue(round.isRetained)
        XCTAssertTrue(round.openSetComplete)
        XCTAssertEqual(round.list.pullRequests.map(\.id), [1, 2])
        XCTAssertEqual(round.list.lastUpdated, retainedAt, "the retained round, not the placeholder frame")

        let held = readings(for: round)
        XCTAssertEqual(held[BuiltinViews.authoredID]?.count, 1)
        XCTAssertEqual(held[BuiltinViews.reviewRequestedID]?.count, 1)
        XCTAssertEqual(held[PinnedSlots.allID]?.count, 2)
        XCTAssertEqual(
            BadgeCounter.statusItemCount(
                policy: nil, views: [],
                pinnedReadings: [held[BuiltinViews.authoredID], held[BuiltinViews.reviewRequestedID]]
            ),
            2, "the menu bar badge keeps the previous round's number"
        )

        // The same frame, read the way it was before: every number gone for the whole refresh.
        let blanked = readings(for: SavedViewsRoundSource.Round(
            list: live, openSetComplete: false, isRetained: false
        ))
        XCTAssertNil(blanked[BuiltinViews.authoredID]?.count)
        XCTAssertNil(blanked[BuiltinViews.reviewRequestedID]?.count)
        XCTAssertEqual(blanked[PinnedSlots.allID]?.coverage, .incomplete)
        XCTAssertNil(
            BadgeCounter.statusItemCount(
                policy: nil, views: [],
                pinnedReadings: [blanked[BuiltinViews.authoredID], blanked[BuiltinViews.reviewRequestedID]]
            )
        )
    }

    // MARK: - Nothing complete to keep

    func testAColdStartWithNoPublishedRoundStaysUnknownDuringTheFirstRefresh() {
        let round = SavedViewsRoundSource.round(
            live: placeholderFrame, liveOpenSetComplete: false,
            published: nil, publishedIsComplete: false,
            publishedTicket: nil, activeTicket: currentTicket, refreshing: true
        )

        XCTAssertFalse(round.isRetained)
        XCTAssertFalse(round.openSetComplete)
        XCTAssertNil(readings(for: round)[BuiltinViews.reviewRequestedID]?.count,
                     "nothing complete to keep: the first pass still reads as unknown")
    }

    func testAnotherAccountsPublishedRoundIsNotKept() {
        let round = SavedViewsRoundSource.round(
            live: placeholderFrame, liveOpenSetComplete: false,
            published: published, publishedIsComplete: false,
            publishedTicket: currentTicket, activeTicket: currentTicket, refreshing: true
        )

        XCTAssertFalse(round.isRetained)
        XCTAssertFalse(round.openSetComplete)
        XCTAssertEqual(round.list.lastUpdated, placeholderFrame.lastUpdated)
    }

    func testAFailedRefreshFallsBackToTheLiveIncompleteRound() {
        let stale = list([pr(1, category: .authored, unreadThread: true)],
                         lastUpdated: retainedAt.addingTimeInterval(60))
        let round = SavedViewsRoundSource.round(
            live: stale, liveOpenSetComplete: false,
            published: published, publishedIsComplete: true,
            publishedTicket: currentTicket, activeTicket: currentTicket, refreshing: false
        )

        XCTAssertFalse(round.isRetained, "a failed refresh is not in flight")
        XCTAssertFalse(round.openSetComplete)
        XCTAssertNil(readings(for: round)[BuiltinViews.authoredID]?.count,
                     "a failed round still shows unknown rather than claiming a complete count")
    }

    // MARK: - Outside a refresh

    func testAnIdleCompleteRoundUsesTheLiveListAsBefore() {
        let live = published
        let round = SavedViewsRoundSource.round(
            live: live, liveOpenSetComplete: true,
            published: list([pr(9, category: .authored)], lastUpdated: retainedAt.addingTimeInterval(-300)),
            publishedIsComplete: true,
            publishedTicket: currentTicket, activeTicket: currentTicket, refreshing: false
        )

        XCTAssertFalse(round.isRetained)
        XCTAssertTrue(round.openSetComplete)
        XCTAssertEqual(round.list.lastUpdated, live.lastUpdated)
    }

    func testAnIdleIncompleteRoundIsUnchanged() {
        let round = SavedViewsRoundSource.round(
            live: placeholderFrame, liveOpenSetComplete: false,
            published: published, publishedIsComplete: true,
            publishedTicket: currentTicket, activeTicket: currentTicket, refreshing: false
        )

        XCTAssertFalse(round.isRetained)
        XCTAssertFalse(round.openSetComplete)
        XCTAssertEqual(round.list.lastUpdated, placeholderFrame.lastUpdated)
    }

    // MARK: - Profile activation scoping

    func testAProfileSwitchDoesNotRetainThePreviousProfilesRound() {
        let oldTicket = RefreshTicket(profileID: "profile-a", generation: 4)
        let newTicket = RefreshTicket(profileID: "profile-b", generation: 5)
        let round = SavedViewsRoundSource.round(
            live: placeholderFrame, liveOpenSetComplete: false,
            published: published, publishedIsComplete: true,
            publishedTicket: oldTicket, activeTicket: newTicket, refreshing: true
        )

        XCTAssertFalse(round.isRetained, "switching profiles must not reuse the previous profile's round")
        XCTAssertFalse(round.openSetComplete)
        XCTAssertEqual(round.list.lastUpdated, placeholderFrame.lastUpdated)
        XCTAssertNil(readings(for: round)[BuiltinViews.authoredID]?.count,
                     "the new profile's first refresh reads as unknown, not as the old profile's count")
    }

    func testAReturnedProfileDoesNotRetainAnEarlierActivationsRound() {
        let firstActivation = RefreshTicket(profileID: "profile-a", generation: 4)
        let afterSwitchingBack = RefreshTicket(profileID: "profile-a", generation: 6)
        let round = SavedViewsRoundSource.round(
            live: placeholderFrame, liveOpenSetComplete: false,
            published: published, publishedIsComplete: true,
            publishedTicket: firstActivation, activeTicket: afterSwitchingBack, refreshing: true
        )

        XCTAssertFalse(round.isRetained,
                       "A → B → A is a new activation even though the profile id matches")
        XCTAssertFalse(round.openSetComplete)
    }

    func testAStampedRoundWithoutAnActiveTicketIsNotRetained() {
        let round = SavedViewsRoundSource.round(
            live: placeholderFrame, liveOpenSetComplete: false,
            published: published, publishedIsComplete: true,
            publishedTicket: currentTicket, activeTicket: nil, refreshing: true
        )

        XCTAssertFalse(round.isRetained)
        XCTAssertFalse(round.openSetComplete)
    }
}
