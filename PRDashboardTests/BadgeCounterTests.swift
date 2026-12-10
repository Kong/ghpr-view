import XCTest
@testable import PRDashboard

final class BadgeCounterTests: XCTestCase {

    private func pr(
        _ id: String,
        _ stage: PRStage = .inReview,
        actor: NextActor = .author
    ) -> BadgePR {
        BadgePR(id: id, stage: stage, primaryActor: actor)
    }

    private func view(_ id: String, hidden: Bool = false, _ prs: [BadgePR]) -> BadgeViewInput {
        BadgeViewInput(id: id, isHidden: hidden, prs: prs)
    }

    // MARK: - Policy configuration

    func testNoPolicyLeavesTheBadgeToTheCaller() {
        let views = [view("inbox", [pr("a", actor: .me)])]
        XCTAssertNil(BadgeCounter.count(policy: nil, views: views), "no policy is not the same as zero")
    }

    func testExplicitlyEmptySelectionCountsNothing() {
        let policy = BadgePolicy(includeViewIds: [], countMode: .allOpen)
        let views = [view("inbox", [pr("a", actor: .me)])]
        XCTAssertEqual(BadgeCounter.count(policy: policy, views: views), 0)
    }

    // MARK: - Count modes

    func testCountModesOverOneFixedFixture() {
        let policy = BadgePolicy(includeViewIds: ["v"], countMode: .actionRequired)
        let views = [
            view("v", [
                pr("ready-mine", .ready, actor: .me),
                pr("blocked-mine", .blocked, actor: .me),
                pr("blocked-author", .blocked, actor: .author),
                pr("ready-none", .ready, actor: .none),
                pr("in-review-reviewer", .inReview, actor: .reviewer),
                pr("draft-mine", .draft, actor: .me),
                pr("merged-mine", .merged, actor: .me),
                pr("closed-mine", .closed, actor: .me)
            ])
        ]

        // Only open PRs whose next step is mine: ready/blocked/draft count, merged and
        // closed never do, and being ready is not enough on its own.
        XCTAssertEqual(BadgeCounter.count(policy: policy, views: views), 3)

        let allOpen = BadgePolicy(includeViewIds: ["v"], countMode: .allOpen)
        XCTAssertEqual(BadgeCounter.count(policy: allOpen, views: views), 6, "everything but merged and closed")

        let blockedOnly = BadgePolicy(includeViewIds: ["v"], countMode: .blockedOnly)
        XCTAssertEqual(BadgeCounter.count(policy: blockedOnly, views: views), 2)
    }

    func testReadyAloneDoesNotRaiseTheBadge() {
        let policy = BadgePolicy(includeViewIds: ["v"], countMode: .actionRequired)
        let views = [view("v", [pr("ready", .ready, actor: .none)])]
        XCTAssertEqual(BadgeCounter.count(policy: policy, views: views), 0)
    }

    // MARK: - Views

    func testTheSamePRAcrossViewsCountsOnce() {
        let policy = BadgePolicy(includeViewIds: ["a", "b"], countMode: .actionRequired)
        let views = [
            view("a", [pr("shared", actor: .me), pr("only-a", actor: .me)]),
            view("b", [pr("shared", actor: .me), pr("only-b", actor: .author)])
        ]
        XCTAssertEqual(BadgeCounter.count(policy: policy, views: views), 2)
    }

    func testViewsOutsideTheSelectionAndHiddenViewsAreIgnored() {
        let policy = BadgePolicy(includeViewIds: ["a", "hidden"], countMode: .allOpen)
        let views = [
            view("a", [pr("counted")]),
            view("not-selected", [pr("x"), pr("y")]),
            view("hidden", hidden: true, [pr("z")])
        ]
        XCTAssertEqual(BadgeCounter.count(policy: policy, views: views), 1)
    }

    func testMissingViewIDsCountNothing() {
        let policy = BadgePolicy(includeViewIds: ["gone"], countMode: .allOpen)
        XCTAssertEqual(BadgeCounter.count(policy: policy, views: [view("a", [pr("x")])]), 0)
    }

    func testTheSamePRCountsUnderOneRuleAndNotAnother() {
        // One view asks about CI, the other about review: each PR is worth a badge under a
        // different policy, which is the case the digest and badge must agree on.
        let shared = BadgePR(id: "shared", stage: .blocked, primaryActor: .author)
        let mine = BadgePR(id: "mine", stage: .blocked, primaryActor: .me)
        let views = [view("a", [shared, mine])]
        XCTAssertEqual(
            BadgeCounter.count(policy: BadgePolicy(includeViewIds: ["a"], countMode: .blockedOnly), views: views),
            2
        )
        XCTAssertEqual(
            BadgeCounter.count(policy: BadgePolicy(includeViewIds: ["a"], countMode: .actionRequired), views: views),
            1
        )
    }

    func testStatusFallbackUsesTheCountedSetNotTheClickedSubset() {
        let first = SlotReading.read(
            rows: [row("Owner/Repo", 1), row("Owner/Repo", 2)],
            coverage: .known, isCounted: { _ in true }, isHighlighted: { _ in false }
        )
        let second = SlotReading.read(
            rows: [row("owner/repo", 2), row("other/repo", 2)],
            coverage: .known, isCounted: { _ in true }
        )
        XCTAssertEqual(BadgeCounter.statusItemCount(policy: nil, views: [], pinnedReadings: [first, second]), 3)
    }

    func testStatusFallbackSeparatesAnUnavailableSlotFromNoPins() {
        XCTAssertNil(BadgeCounter.statusItemCount(policy: nil, views: [], pinnedReadings: [nil]))
        XCTAssertEqual(BadgeCounter.statusItemCount(policy: nil, views: [], pinnedReadings: []), 0)
    }

    func testStatusExplicitPolicyCanSelectMoreThanThreeUnpinnedViews() {
        let views = (1...5).map { evaluation("view-\($0)", [row("org/project", $0)]) }
        let policy = BadgePolicy(includeViewIds: views.map(\.id), countMode: .allOpen)
        XCTAssertEqual(BadgeCounter.statusItemCount(policy: policy, views: views, pinnedReadings: [nil]), 5)
        XCTAssertEqual(BadgeCounter.statusItemCount(policy: BadgePolicy(), views: views, pinnedReadings: [nil]), 0)
    }

    func testStatusExplicitPolicyDoesNotCallUnknownMembershipZero() {
        let coverageGap = evaluation("unknown", [], membershipKnown: false)
        let policy = BadgePolicy(includeViewIds: [coverageGap.id], countMode: .allOpen)
        XCTAssertNil(BadgeCounter.statusItemCount(policy: policy, views: [coverageGap], pinnedReadings: []))
    }

    private func row(_ repo: String, _ number: Int) -> SavedViewEvaluationPR {
        SavedViewEvaluationPR(repository: repo, number: number, title: "PR \(number)", authorLogin: nil,
                              url: URL(string: "https://example.invalid/\(repo)/pull/\(number)")!,
                              stageRaw: PRStage.ready.rawValue, actorRaw: NextActor.me.rawValue,
                              blockers: [], updatedAt: .distantPast, mergedAt: nil)
    }

    private func evaluation(_ id: String, _ rows: [SavedViewEvaluationPR],
                            membershipKnown: Bool = true) -> SavedViewEvaluation {
        SavedViewEvaluation(id: id, name: id, kind: "search", scope: "personal", isPinned: false,
                            isHidden: false, lastSyncedAt: nil, prs: rows,
                            membershipKnown: membershipKnown, progress: nil, incompleteSources: [])
    }
}
