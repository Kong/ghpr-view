import XCTest
@testable import PRDashboard

final class SavedViewRowSnapshotLookupTests: XCTestCase {

    /// Copied argument-for-argument from the already-compiled `PRPanelPresentationTests.makePR`, and
    /// checked against `PullRequest`'s current declaration: eight of its parameters have no default,
    /// so a hand-written subset does not compile. Only the repository and number vary here.
    private func pullRequest(number: Int = 7, owner: String = "acme", name: String = "api") -> PullRequest {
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

    private func list(_ pullRequests: [PullRequest], mentioned: [PullRequest] = []) -> PRList {
        PRList(
            lastUpdated: Date(timeIntervalSince1970: 2_000),
            pullRequests: pullRequests,
            mentionedPullRequests: mentioned,
            directMentionPullRequests: [],
            mergedPullRequests: [],
            isLoading: false,
            error: nil
        )
    }

    func testAPullRequestInTheRoundIsFoundByRepositoryAndNumber() {
        let index = SavedViewRowSnapshotLookup.index(list([pullRequest()]))
        XCTAssertEqual(index.pullRequest(repository: "acme/api", number: 7)?.number, 7)
    }

    /// The number alone is not an identity — the same number exists in every repository.
    func testMatchingNeedsTheRepositoryToo() {
        let index = SavedViewRowSnapshotLookup.index(list([pullRequest(number: 7)]))
        XCTAssertNil(index.pullRequest(repository: "other/repo", number: 7))
    }

    func testAPullRequestOnlyListedUnderMentionsIsStillFound() {
        let index = SavedViewRowSnapshotLookup.index(list([], mentioned: [pullRequest(number: 7)]))
        XCTAssertEqual(index.pullRequest(repository: "acme/api", number: 7)?.number, 7)
    }

    /// Not being in the round is `nil`, never a zero-valued row: the caller must be able to tell that
    /// nothing was read from this pull request.
    func testAnUnlistedPullRequestReturnsNilRatherThanADefault() {
        let index = SavedViewRowSnapshotLookup.index(list([pullRequest()]))
        XCTAssertNil(index.pullRequest(repository: "acme/api", number: 99))
        XCTAssertNil(SavedViewRowSnapshotLookup.index(list([])).pullRequest(repository: "acme/api", number: 7))
    }

    /// One index, many rows: the same instance answers every query for the round.
    func testOneIndexAnswersEveryRowOfARound() {
        let index = SavedViewRowSnapshotLookup.index(list([pullRequest(number: 1), pullRequest(number: 2)]))
        XCTAssertEqual(index.pullRequest(repository: "acme/api", number: 1)?.number, 1)
        XCTAssertEqual(index.pullRequest(repository: "acme/api", number: 2)?.number, 2)
    }
}
