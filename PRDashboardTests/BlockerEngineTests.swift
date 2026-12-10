import XCTest
@testable import PRDashboard

/// Table-driven coverage of `BlockerEngine`.
///
/// Every case is `(snapshot, rules, viewer, now, calendar) -> (stage, blockers, actor)`.
/// The engine must depend on nothing else, so the same input has to produce the
/// same output on any machine; a couple of cases assert that explicitly.
final class BlockerEngineTests: XCTestCase {

    private let viewer = ViewerContext(login: "viewer")
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    /// Fixed calendar: no dependence on the machine's locale or time zone.
    private var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        calendar.locale = Locale(identifier: "en_US_POSIX")
        return calendar
    }

    private func newYorkCalendar() -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "America/New_York")!
        calendar.locale = Locale(identifier: "en_US_POSIX")
        return calendar
    }

    private func date(
        _ year: Int, _ month: Int, _ day: Int, _ hour: Int = 0, _ minute: Int = 0,
        in calendar: Calendar? = nil
    ) -> Date {
        var components = DateComponents()
        components.year = year
        components.month = month
        components.day = day
        components.hour = hour
        components.minute = minute
        // Force-unwrap: a broken fixture should fail loudly, not silently fall back.
        return (calendar ?? self.calendar).date(from: components)!
    }

    private func evaluate(
        _ pr: PRSnapshot,
        rules: BlockerRules = BlockerRules(),
        viewer: ViewerContext? = nil,
        now: Date? = nil,
        calendar: Calendar? = nil
    ) -> BlockerAssessment {
        BlockerEngine.evaluate(
            pr: pr,
            rules: rules,
            viewer: viewer ?? self.viewer,
            now: now ?? self.now,
            calendar: calendar ?? self.calendar
        )
    }

    /// A PR that satisfies every merge condition: the baseline for each table.
    private func readyPR() -> PRSnapshot {
        var pr = PRSnapshot()
        pr.authorLogin = "author"
        pr.createdAt = now.addingTimeInterval(-6 * 3600)
        pr.updatedAt = now
        pr.lastHumanActivityAt = now.addingTimeInterval(-3600)
        pr.lastHumanActivitySource = .comment
        pr.lastCommitPushedAt = now.addingTimeInterval(-3600)
        pr.readyForReviewAt = now.addingTimeInterval(-5 * 3600)
        pr.timelineInspected = true
        pr.mergeable = .mergeable
        pr.mergeStateStatus = .clean
        pr.reviewDecision = .approved
        pr.latestReviewerStates = ["reviewer-bob": ReviewerVerdict(state: .approved)]
        return pr
    }

    private func blocker(_ assessment: BlockerAssessment, _ kind: BlockerKind) -> BlockerItem? {
        assessment.blockers.first { $0.kind == kind }
    }

    private func kinds(_ assessment: BlockerAssessment) -> Set<BlockerKind> {
        Set(assessment.blockers.map(\.kind))
    }

    // MARK: - Evidence that cannot prove one direction cannot prove the other

    /// An incomplete review read must not raise a hard block out of the same fold it is not
    /// allowed to use for "approved". This was asymmetric: the approval side was gated and the
    /// objection side was not.
    func testAnIncompleteReviewReadCannotRaiseAChangesRequestedBlock() {
        var pr = readyPR()
        pr.reviewDecision = nil
        pr.incompleteSources = [.reviews]
        pr.latestReviewerStates = ["reviewer-bob": ReviewerVerdict(state: .changesRequested)]

        let assessment = evaluate(pr)

        XCTAssertNil(blocker(assessment, .changesRequested), "the fold is not usable evidence here")
        XCTAssertNotNil(blocker(assessment, .awaitingReview), "but 'someone should look' still holds")
        XCTAssertNotEqual(assessment.stage, .ready)
    }

    /// The other half: when GitHub itself says changes were requested, the block stands even
    /// though the fold is incomplete — but nothing about who or since is claimed from it.
    func testAnExplicitReviewDecisionKeepsTheBlockWithoutBorrowingAttribution() {
        var pr = readyPR()
        pr.reviewDecision = .changesRequested
        pr.incompleteSources = [.reviews]
        pr.latestReviewerStates = ["reviewer-bob": ReviewerVerdict(state: .changesRequested)]

        let assessment = evaluate(pr)

        let item = blocker(assessment, .changesRequested)
        XCTAssertEqual(item?.isBlocking, true)
        XCTAssertNil(item?.count, "GitHub did not say how many reviewers, and the fold is not usable")
        XCTAssertNotEqual(assessment.stage, .ready)
    }

    /// Jonathan's second acceptance: without per-person evidence, a push and a re-request must not
    /// hand the ball to the reviewer. The timing data may be sitting right there — it simply cannot
    /// be believed, so the conservative attribution stands.
    func testMissingPerPersonEvidenceKeepsTheBallWithTheAuthor() {
        var pr = readyPR()
        pr.reviewDecision = .changesRequested
        pr.incompleteSources = [.reviews]
        pr.latestReviewerStates = ["reviewer-bob": ReviewerVerdict(state: .changesRequested)]
        pr.latestChangesRequestedAt = ["reviewer-bob": now.addingTimeInterval(-7200)]
        pr.lastCommitPushedAt = now.addingTimeInterval(-3600)
        pr.requestedReviewerLogins = ["reviewer-bob"]

        let assessment = evaluate(pr)

        let item = blocker(assessment, .changesRequested)
        XCTAssertEqual(item?.isBlocking, true, "the objection stands; only its attribution is unknown")
        XCTAssertNil(item?.count)
        XCTAssertNil(item?.since)
        XCTAssertEqual(item?.actor, .author, "no reviewer was named, so the author keeps the ball")
    }

    /// And when the read is complete, attribution is back — the gate is about trust, not about
    /// permanently refusing to name reviewers.
    func testACompleteReviewReadStillNamesTheReviewer() {
        var pr = readyPR()
        pr.reviewDecision = nil
        pr.latestReviewerStates = ["reviewer-bob": ReviewerVerdict(state: .changesRequested)]

        let assessment = evaluate(pr)

        let item = blocker(assessment, .changesRequested)
        XCTAssertEqual(item?.count, 1)
        XCTAssertEqual(item?.isBlocking, true)
    }

    /// An unread review source with an old creation date must not become "超过 Nh 无人 Review".
    /// The reviewer list is empty because nobody could read it, and that is the read's gap.
    func testAnUnreadReviewSourceDoesNotClaimNobodyReviewed() {
        var pr = readyPR()
        pr.reviewDecision = nil
        pr.latestReviewerStates = [:]
        pr.incompleteSources = [.reviews]
        pr.timelineInspected = true
        pr.readyForReviewAt = now.addingTimeInterval(-72 * 3600)
        pr.createdAt = now.addingTimeInterval(-72 * 3600)

        let assessment = evaluate(pr)

        XCTAssertNil(blocker(assessment, .unassignedReview),
                     "an unread source cannot prove nobody reviewed")
        XCTAssertNotNil(blocker(assessment, .awaitingReview), "but it still needs someone to look")
    }

    /// The same shape with a **complete** read does claim it — that is #17's accepted behaviour and
    /// the gate must not quietly remove it.
    func testACompleteReadWithNoReviewerStillReportsAnUnreviewedPR() {
        var pr = readyPR()
        pr.reviewDecision = nil
        pr.latestReviewerStates = [:]
        pr.timelineInspected = true
        // The clock starts at the ready-for-review transition when there is one.
        pr.readyForReviewAt = now.addingTimeInterval(-72 * 3600)
        pr.createdAt = now.addingTimeInterval(-72 * 3600)

        let assessment = evaluate(pr)

        let item = blocker(assessment, .unassignedReview)
        XCTAssertEqual(item?.isBlocking, true)
        XCTAssertEqual(item?.count, 72)
    }

    // MARK: - Table 1: stage short-circuit

    func testStageShortCircuitPriority() {
        let merged: (inout PRSnapshot) -> Void = { pr in
            pr.state = .merged
            pr.mergeable = .conflicting
            pr.mergeStateStatus = .dirty
            pr.reviewDecision = .changesRequested
        }
        let closed: (inout PRSnapshot) -> Void = { pr in
            pr.state = .closed
            pr.mergeable = .conflicting
            pr.mergeStateStatus = .dirty
            pr.reviewDecision = .changesRequested
        }
        let draft: (inout PRSnapshot) -> Void = { pr in
            pr.isDraft = true
            pr.mergeStateStatus = .draft
            pr.reviewDecision = nil
        }
        let conflict: (inout PRSnapshot) -> Void = { pr in
            pr.mergeable = .conflicting
            pr.mergeStateStatus = .dirty
        }
        let pendingCI: (inout PRSnapshot) -> Void = { pr in
            pr.checks = [CheckSnapshot(name: "build", state: .pending, isRequired: true)]
        }
        let unknownMerge: (inout PRSnapshot) -> Void = { pr in
            pr.mergeable = .unknown
            pr.mergeStateStatus = .unknown
        }

        let cases: [(name: String, configure: (inout PRSnapshot) -> Void, rules: BlockerRules, stage: PRStage, kinds: Set<BlockerKind>)] = [
            ("merged wins over conflicts and reviews", merged, BlockerRules(), .merged, []),
            ("closed wins over conflicts and reviews", closed, BlockerRules(), .closed, []),
            ("draft stays its own stage by default", draft, BlockerRules(), .draft, []),
            ("strict view blocks drafts", draft, BlockerRules(treatDraftAsBlocked: true), .blocked, [.draftInMilestone]),
            ("conflict blocks", conflict, BlockerRules(), .blocked, [.mergeConflict]),
            ("running CI is in review", pendingCI, BlockerRules(), .inReview, [.ciPending]),
            ("unknown mergeability is in review", unknownMerge, BlockerRules(), .inReview, [.mergeabilityPending]),
            ("all conditions met is ready", { _ in }, BlockerRules(), .ready, [])
        ]

        for item in cases {
            var pr = readyPR()
            item.configure(&pr)
            let assessment = evaluate(pr, rules: item.rules)
            XCTAssertEqual(assessment.stage, item.stage, item.name)
            XCTAssertEqual(kinds(assessment), item.kinds, item.name)
        }
    }

    // MARK: - Table 2: CI required tri-state

    func testCIRequiredTriState() {
        struct Expectation {
            let stage: PRStage
            let failedCount: Int?
            let optionalCount: Int?
            let optionalBlocking: Bool
            let actor: NextActor?
        }

        let cases: [(name: String, checks: [CheckSnapshot], status: MergeStateStatus, rules: BlockerRules, expect: Expectation)] = [
            (
                "only optional failure still ready",
                [CheckSnapshot(name: "coverage", state: .failure, isRequired: false)],
                .unstable, BlockerRules(),
                Expectation(stage: .ready, failedCount: nil, optionalCount: 1, optionalBlocking: false, actor: .author)
            ),
            (
                "optional failure blocks when the view says so",
                [CheckSnapshot(name: "coverage", state: .failure, isRequired: false)],
                .unstable, BlockerRules(treatOptionalCIFailureAsBlocked: true),
                Expectation(stage: .blocked, failedCount: nil, optionalCount: 1, optionalBlocking: true, actor: .author)
            ),
            (
                "mixed metadata in a complete snapshot falls back",
                [
                    CheckSnapshot(name: "unit", state: .failure, isRequired: true),
                    CheckSnapshot(name: "coverage", state: .failure, isRequired: false),
                    CheckSnapshot(name: "legacy", state: .failure, isRequired: nil)
                ],
                .clean, BlockerRules(),
                Expectation(stage: .blocked, failedCount: 2, optionalCount: 1, optionalBlocking: false, actor: .author)
            ),
            (
                "explicit required failure is never downgraded by unstable",
                [CheckSnapshot(name: "unit", state: .failure, isRequired: true)],
                .unstable, BlockerRules(),
                Expectation(stage: .blocked, failedCount: 1, optionalCount: nil, optionalBlocking: false, actor: .author)
            ),
            (
                "unstable turns nil failures into optional",
                [CheckSnapshot(name: "legacy", state: .failure, isRequired: nil)],
                .unstable, BlockerRules(),
                Expectation(stage: .ready, failedCount: nil, optionalCount: 1, optionalBlocking: false, actor: .author)
            ),
            (
                "timeout on every required check is infra",
                [
                    CheckSnapshot(name: "unit", state: .timedOut, isRequired: true),
                    CheckSnapshot(name: "e2e", state: .timedOut, isRequired: true)
                ],
                .clean, BlockerRules(),
                Expectation(stage: .blocked, failedCount: 2, optionalCount: nil, optionalBlocking: false, actor: .infra)
            )
        ]

        for item in cases {
            var pr = readyPR()
            pr.mergeStateStatus = item.status
            pr.checks = item.checks
            let assessment = evaluate(pr, rules: item.rules)
            XCTAssertEqual(assessment.stage, item.expect.stage, item.name)
            XCTAssertEqual(blocker(assessment, .ciFailed)?.count, item.expect.failedCount, item.name)
            XCTAssertEqual(blocker(assessment, .ciOptionalFailed)?.count, item.expect.optionalCount, item.name)
            if item.expect.optionalCount != nil {
                XCTAssertEqual(
                    blocker(assessment, .ciOptionalFailed)?.isBlocking,
                    item.expect.optionalBlocking,
                    item.name
                )
            }
            if let failedCount = item.expect.failedCount, failedCount > 0 {
                XCTAssertEqual(blocker(assessment, .ciFailed)?.isBlocking, true, item.name)
                XCTAssertEqual(blocker(assessment, .ciFailed)?.actor, item.expect.actor, item.name)
            }
        }
    }

    func testNilFallbackDependsOnlyOnCISourceCompleteness() {
        // Same true/false/nil set, two provenance stories. A complete `.ci` source can
        // only be an old cache without per-check metadata, so `nil` falls back to
        // `mergeStateStatus`; an incomplete one is a failed requiredness query, so the
        // `nil` entries stay details and are neither required nor optional.
        func mixed(incompleteCI: Bool) -> PRSnapshot {
            var pr = readyPR()
            pr.mergeStateStatus = .clean
            pr.rollupState = .failure
            pr.checks = [
                CheckSnapshot(id: "1", name: "unit", state: .failure, isRequired: true),
                CheckSnapshot(id: "2", name: "lint", state: .failure, isRequired: false),
                CheckSnapshot(id: "3", name: "overflow", state: .failure, isRequired: nil)
            ]
            pr.incompleteSources = incompleteCI ? [.ci] : []
            return pr
        }

        let cached = evaluate(mixed(incompleteCI: false))
        XCTAssertEqual(cached.stage, .blocked)
        XCTAssertEqual(blocker(cached, .ciFailed)?.count, 2) // .clean fallback treats nil as required
        XCTAssertEqual(blocker(cached, .ciOptionalFailed)?.count, 1)

        let live = evaluate(mixed(incompleteCI: true))
        XCTAssertEqual(live.stage, .blocked)
        XCTAssertEqual(blocker(live, .ciFailed)?.count, 1) // only the confirmed required failure
        XCTAssertEqual(blocker(live, .ciOptionalFailed)?.count, 1)

        // Only the unknown failure: the cache blocks through the fallback, the degraded
        // live result says nothing and must stay out of `ready`.
        func unknownOnly(incompleteCI: Bool) -> PRSnapshot {
            var pr = mixed(incompleteCI: incompleteCI)
            pr.checks = [CheckSnapshot(id: "3", name: "overflow", state: .failure, isRequired: nil)]
            pr.rollupState = .success
            return pr
        }
        XCTAssertEqual(evaluate(unknownOnly(incompleteCI: false)).stage, .blocked)
        let unknownLive = evaluate(unknownOnly(incompleteCI: true))
        XCTAssertEqual(unknownLive.stage, .inReview)
        XCTAssertNil(blocker(unknownLive, .ciFailed))
        XCTAssertNil(blocker(unknownLive, .ciOptionalFailed))

        // A red rollup with unknown details still blocks, with the aggregate summary.
        var unknownRed = unknownOnly(incompleteCI: true)
        unknownRed.rollupState = .failure
        let aggregate = evaluate(unknownRed)
        XCTAssertEqual(aggregate.stage, .blocked)
        XCTAssertEqual(blocker(aggregate, .ciFailed)?.summary, "CI 汇总失败，必需检查明细未知")
    }

    func testEmptyChecksWithFailedRollupIsABlocker() {
        var pr = readyPR()
        pr.rollupState = .failure
        pr.checks = []
        let assessment = evaluate(pr)
        XCTAssertEqual(assessment.stage, .blocked)
        XCTAssertEqual(blocker(assessment, .ciFailed)?.count, 1)
        XCTAssertEqual(blocker(assessment, .ciFailed)?.isBlocking, true)
    }

    // MARK: - Table 3: effective review verdict

    func testReviewDecisionFallbacks() {
        // Same reviewer rejected, then approved: no rejection survives.
        var reReviewed = readyPR()
        reReviewed.reviewDecision = .approved
        reReviewed.latestReviewerStates = ["reviewer-bob": ReviewerVerdict(state: .approved)]
        XCTAssertEqual(evaluate(reReviewed).stage, .ready)
        XCTAssertFalse(kinds(evaluate(reReviewed)).contains(.changesRequested))

        // No branch protection: reviewDecision is nil, one approval is enough.
        var noProtection = readyPR()
        noProtection.reviewDecision = nil
        noProtection.latestReviewerStates = ["reviewer-bob": ReviewerVerdict(state: .approved)]
        XCTAssertEqual(evaluate(noProtection).stage, .ready)

        // GitHub explicitly asks for review: allow-without-review does not win.
        var required = readyPR()
        required.reviewDecision = .reviewRequired
        let requiredAssessment = evaluate(required, rules: BlockerRules(allowReadyWithoutReview: true))
        XCTAssertEqual(requiredAssessment.stage, .inReview)
        XCTAssertEqual(blocker(requiredAssessment, .awaitingReview)?.isBlocking, false)

        // Nothing requested, nothing reviewed, view accepts it: ready, no waiting item.
        var unreviewed = readyPR()
        unreviewed.reviewDecision = nil
        unreviewed.latestReviewerStates = [:]

        let unreviewedStrict = evaluate(unreviewed)
        XCTAssertEqual(unreviewedStrict.stage, .inReview)
        XCTAssertNotNil(blocker(unreviewedStrict, .awaitingReview))

        let unreviewedRelaxed = evaluate(unreviewed, rules: BlockerRules(allowReadyWithoutReview: true))
        XCTAssertEqual(unreviewedRelaxed.stage, .ready)
        XCTAssertNil(blocker(unreviewedRelaxed, .awaitingReview))
    }

    // MARK: - Table 4: unresolved threads

    func testUnresolvedThreadActors() {
        func pr(threads: [ReviewThreadSnapshot], requested: Set<String> = []) -> PRSnapshot {
            var pr = readyPR()
            pr.requestedReviewerLogins = requested
            pr.reviewThreads = threads
            return pr
        }

        let resolved = ReviewThreadSnapshot(id: "1", isResolved: true, lastCommentAuthor: "reviewer-bob")
        let outdated = ReviewThreadSnapshot(id: "2", isOutdated: true, lastCommentAuthor: "reviewer-bob")
        let botOnly = ReviewThreadSnapshot(id: "3", isBotOnly: true, lastCommentAuthor: "dependabot[bot]")

        // Confirmed-empty and filtered-out threads never produce a blocker.
        XCTAssertNil(blocker(evaluate(pr(threads: [])), .unresolvedThreads))
        XCTAssertNil(blocker(evaluate(pr(threads: [resolved, outdated, botOnly])), .unresolvedThreads))

        // Bot threads count when the view does not ignore them.
        let botKept = evaluate(pr(threads: [botOnly]), rules: BlockerRules(ignoreBotOnlyThreads: false))
        XCTAssertEqual(blocker(botKept, .unresolvedThreads)?.isBlocking, true)

        // Reviewer spoke last -> the author owes a reply.
        let reviewerLast = ReviewThreadSnapshot(id: "4", lastCommentAuthor: "reviewer-bob")
        XCTAssertEqual(blocker(evaluate(pr(threads: [reviewerLast])), .unresolvedThreads)?.actor, .author)

        // Author replied last -> the reviewer owes an answer.
        let authorLast = ReviewThreadSnapshot(id: "5", lastCommentAuthor: "author")
        XCTAssertEqual(blocker(evaluate(pr(threads: [authorLast])), .unresolvedThreads)?.actor, .reviewer)

        // ... and when the viewer is that reviewer, it is on their plate.
        let viewerRequested = evaluate(
            pr(threads: [authorLast], requested: ["viewer"]),
            viewer: ViewerContext(login: "viewer")
        )
        XCTAssertEqual(blocker(viewerRequested, .unresolvedThreads)?.actor, .me)
    }

    // MARK: - Table 5: re-request responsibility flip

    func testReRequestActorFlip() {
        let rejection = now.addingTimeInterval(-6 * 3600)
        let pushedAfter = now.addingTimeInterval(-3600)

        func pr(
            reviewDecision: PRReviewDecision = .changesRequested,
            requested: Set<String> = ["reviewer-bob"],
            teams: Set<String> = [],
            lastPush: Date? = nil,
            states: [String: ReviewerVerdict] = ["reviewer-bob": ReviewerVerdict(state: .changesRequested)],
            rejections: [String: Date] = ["reviewer-bob": rejection]
        ) -> PRSnapshot {
            var pr = readyPR()
            pr.reviewDecision = reviewDecision
            pr.requestedReviewerLogins = requested
            pr.hasTeamReviewRequest = !teams.isEmpty
            pr.lastCommitPushedAt = lastPush
            pr.latestReviewerStates = states
            pr.latestChangesRequestedAt = rejections
            return pr
        }

        // Re-requested and pushed after the rejection: the reviewer owes a re-review,
        // the blocker stays, and `reviewDecision` is not rewritten.
        let flipped = evaluate(pr(lastPush: pushedAfter))
        XCTAssertEqual(flipped.stage, .blocked)
        XCTAssertEqual(blocker(flipped, .changesRequested)?.isBlocking, true)
        XCTAssertEqual(blocker(flipped, .changesRequested)?.actor, .reviewer)

        // Viewer is that reviewer.
        let flippedToMe = evaluate(pr(lastPush: pushedAfter), viewer: ViewerContext(login: "reviewer-bob"))
        XCTAssertEqual(blocker(flippedToMe, .changesRequested)?.actor, .me)

        // Re-requested but no push evidence: the ball stays with the author.
        XCTAssertEqual(blocker(evaluate(pr(lastPush: nil)), .changesRequested)?.actor, .author)
        XCTAssertEqual(blocker(evaluate(pr(lastPush: rejection)), .changesRequested)?.actor, .author)

        // Never re-requested.
        XCTAssertEqual(
            blocker(evaluate(pr(requested: [], lastPush: pushedAfter)), .changesRequested)?.actor,
            .author
        )

        // Two reviewers rejected, only one re-requested with fresh code: author overall.
        let mixed = evaluate(pr(
            requested: ["reviewer-bob"],
            lastPush: pushedAfter,
            states: [
                "reviewer-bob": ReviewerVerdict(state: .changesRequested),
                "reviewer-alice": ReviewerVerdict(state: .changesRequested)
            ],
            rejections: ["reviewer-bob": rejection, "reviewer-alice": rejection]
        ))
        XCTAssertEqual(blocker(mixed, .changesRequested)?.actor, .author)
        XCTAssertEqual(blocker(mixed, .changesRequested)?.count, 2)

        // Team-only request: no individual flip rule, author stays responsible.
        let teamOnly = evaluate(pr(requested: [], teams: ["team-core"], lastPush: pushedAfter))
        XCTAssertEqual(blocker(teamOnly, .changesRequested)?.actor, .author)

        // GitHub never told us who rejected: author stays responsible.
        let unknownReviewer = evaluate(pr(lastPush: pushedAfter, states: [:], rejections: [:]))
        XCTAssertEqual(blocker(unknownReviewer, .changesRequested)?.actor, .author)
    }

    // MARK: - Table 6: staleness, weekends, DST

    func testWeekendExclusionAndDST() {
        let shanghai = calendar
        let friday = date(2026, 12, 18, 18, 0, in: shanghai)
        let monday = date(2026, 12, 21, 10, 0, in: shanghai)

        // Friday 18:00 -> Monday 10:00 counts 6h + 10h.
        XCTAssertEqual(
            BlockerEngine.effectiveHours(from: friday, to: monday, excludeWeekends: true, calendar: shanghai),
            16
        )
        // Without the weekend rule it is the plain duration.
        XCTAssertEqual(
            BlockerEngine.effectiveHours(from: friday, to: monday, excludeWeekends: false, calendar: shanghai),
            64
        )

        // Public holidays are not excluded: Friday -> Tuesday across a Monday holiday.
        let tuesday = date(2026, 12, 22, 10, 0, in: shanghai)
        XCTAssertEqual(
            BlockerEngine.effectiveHours(from: friday, to: tuesday, excludeWeekends: true, calendar: shanghai),
            40
        )

        // Unknown activity time is "not judgeable": nil, never zero and never a fake stall.
        XCTAssertNil(
            BlockerEngine.effectiveHours(from: nil, to: monday, excludeWeekends: true, calendar: shanghai)
        )

        // DST: a New York Friday in March must not be measured with 24h days.
        let newYork = newYorkCalendar()
        let dstFriday = date(2026, 3, 6, 18, 0, in: newYork)
        let dstMonday = date(2026, 3, 9, 10, 0, in: newYork)
        let dstHours = BlockerEngine.effectiveHours(
            from: dstFriday, to: dstMonday, excludeWeekends: true, calendar: newYork
        )
        XCTAssertEqual(dstHours, 16)
        XCTAssertNotEqual(dstHours, 15) // UTC day boundaries would produce this.
        XCTAssertNotEqual(dstHours, 63) // No weekend handling at all.
    }

    func testStalenessOnlyWhenNotReadyAndTimeIsKnown() {
        // Pending CI keeps it out of ready, so staleness is evaluated.
        var stalled = readyPR()
        stalled.lastHumanActivityAt = now.addingTimeInterval(-60 * 3600)
        stalled.lastCommitPushedAt = nil
        stalled.checks = [CheckSnapshot(name: "build", state: .pending, isRequired: true)]
        XCTAssertEqual(blocker(evaluate(stalled), .stale)?.isBlocking, true)

        // Weekend-aware: Friday -> Monday is inside the 48h budget in working hours.
        let friday = date(2026, 12, 18, 18, 0)
        let monday = date(2026, 12, 21, 10, 0)
        var weekend = readyPR()
        weekend.lastHumanActivityAt = friday
        weekend.checks = [CheckSnapshot(name: "build", state: .pending, isRequired: true)]
        let weekendAssessment = evaluate(weekend, now: monday)
        XCTAssertEqual(weekendAssessment.stage, .inReview)
        XCTAssertNil(blocker(weekendAssessment, .stale))

        // Unknown activity time: no stall, everything else unchanged.
        var unknownActivity = readyPR()
        unknownActivity.lastHumanActivityAt = nil
        unknownActivity.checks = [CheckSnapshot(name: "build", state: .pending, isRequired: true)]
        XCTAssertNil(blocker(evaluate(unknownActivity, now: now.addingTimeInterval(1000 * 3600)), .stale))

        // A ready PR is never "stalled".
        XCTAssertNil(blocker(evaluate(readyPR()), .stale))
    }

    func testUnassignedReviewNeedsAKnownStart() {
        // Never a draft: the clock starts at creation.
        var neverDraft = readyPR()
        neverDraft.createdAt = now.addingTimeInterval(-48 * 3600)
        neverDraft.readyForReviewAt = nil
        neverDraft.timelineInspected = true
        neverDraft.reviewDecision = .reviewRequired
        neverDraft.requestedReviewerLogins = ["reviewer-bob"]
        neverDraft.latestReviewerStates = [:]
        XCTAssertEqual(blocker(evaluate(neverDraft), .unassignedReview)?.isBlocking, true)

        // Was a draft, but the transition time is missing: start unknown, no guess.
        var draftHistoryUnknown = neverDraft
        draftHistoryUnknown.createdAt = now.addingTimeInterval(-96 * 3600)
        draftHistoryUnknown.timelineInspected = false
        XCTAssertNil(blocker(evaluate(draftHistoryUnknown), .unassignedReview))

        // Known transition time wins over creation time.
        draftHistoryUnknown.readyForReviewAt = now.addingTimeInterval(-48 * 3600)
        XCTAssertEqual(blocker(evaluate(draftHistoryUnknown), .unassignedReview)?.isBlocking, true)
    }

    // MARK: - Incomplete data

    func testEmptyVersusIncompleteCollection() {
        // Confirmed empty: the repo has no CI at all, so it can be ready.
        var noCI = readyPR()
        noCI.rollupState = nil
        noCI.checks = []
        noCI.incompleteSources = []
        XCTAssertEqual(evaluate(noCI).stage, .ready)
        XCTAssertTrue(evaluate(noCI).blockers.isEmpty)

        // Confirmed empty with a successful rollup: also ready.
        var emptyWithSuccessRollup = noCI
        emptyWithSuccessRollup.rollupState = .success
        XCTAssertEqual(evaluate(emptyWithSuccessRollup).stage, .ready)
        XCTAssertTrue(evaluate(emptyWithSuccessRollup).blockers.isEmpty)

        // Not collected: unknown can never become ready.
        var notCollected = noCI
        notCollected.incompleteSources = [.ci]
        XCTAssertEqual(evaluate(notCollected).stage, .inReview)

        // Known blocker still applies when data is incomplete.
        var knownBlocker = notCollected
        knownBlocker.reviewThreads = [ReviewThreadSnapshot(id: "1", lastCommentAuthor: "reviewer-bob")]
        XCTAssertEqual(evaluate(knownBlocker).stage, .blocked)

        // Incomplete data does not invent a mergeability blocker.
        XCTAssertNil(blocker(evaluate(notCollected), .mergeabilityPending))
    }

    // MARK: - Determinism, ordering, scoring

    func testDeterminismAndOrdering() {
        var busy = readyPR()
        busy.lastHumanActivityAt = now.addingTimeInterval(-100 * 3600)
        busy.lastCommitPushedAt = now.addingTimeInterval(-10 * 3600)
        busy.mergeable = .conflicting
        busy.mergeStateStatus = .dirty
        busy.reviewDecision = .changesRequested
        busy.requestedReviewerLogins = ["reviewer-bob"]
        busy.latestReviewerStates = ["reviewer-bob": ReviewerVerdict(state: .changesRequested)]
        busy.latestChangesRequestedAt = ["reviewer-bob": now.addingTimeInterval(-50 * 3600)]
        busy.reviewThreads = [ReviewThreadSnapshot(id: "1", lastCommentAuthor: "reviewer-bob")]
        busy.checks = [CheckSnapshot(name: "unit", state: .failure, isRequired: true)]

        let first = evaluate(busy)
        let second = evaluate(busy)
        XCTAssertEqual(first, second)

        // Severity is non-increasing, and the primary actor is the top item's actor.
        let severities = first.blockers.map(\.severity)
        XCTAssertEqual(severities, severities.sorted(by: >))
        XCTAssertEqual(first.primaryActor, first.blockers.first?.actor)
        XCTAssertEqual(first.stage, .blocked)
        XCTAssertEqual(first.blockers.first?.kind, .mergeConflict)

        // A single conflict outranks a pile of lower-severity blockers.
        var conflictOnly = readyPR()
        conflictOnly.mergeable = .conflicting
        conflictOnly.mergeStateStatus = .dirty
        let conflictScore = evaluate(conflictOnly).severityScore
        XCTAssertEqual(conflictScore, 100 * 100 + 5) // top severity step + one blocking item

        var pile = readyPR()
        pile.mergeable = .mergeable
        pile.mergeStateStatus = .clean
        pile.lastHumanActivityAt = now.addingTimeInterval(-100 * 3600)
        pile.reviewDecision = .changesRequested
        pile.latestReviewerStates = ["reviewer-bob": ReviewerVerdict(state: .changesRequested)]
        pile.latestChangesRequestedAt = ["reviewer-bob": now.addingTimeInterval(-50 * 3600)]
        pile.reviewThreads = [ReviewThreadSnapshot(id: "1", lastCommentAuthor: "reviewer-bob")]
        pile.checks = [CheckSnapshot(name: "unit", state: .failure, isRequired: true)]
        let pileAssessment = evaluate(pile)
        XCTAssertEqual(pileAssessment.stage, .blocked)
        XCTAssertEqual(pileAssessment.blockers.count, 4)
        XCTAssertEqual(pileAssessment.severityScore, 90 * 100 + 20) // lower step, four blockers
        XCTAssertGreaterThan(conflictScore, pileAssessment.severityScore)

        // Within one severity band, a blocker that needs the viewer sorts first.
        // Asserted as ordering, not as a score delta: the delta is an implementation
        // detail that every future weight change would invalidate.
        let conflictTheirs = conflictOnly
        var conflictMine = conflictOnly
        conflictMine.authorLogin = "viewer"
        XCTAssertEqual(evaluate(conflictTheirs).primaryActor, .author)
        XCTAssertEqual(evaluate(conflictMine).primaryActor, .me)
        let sameBand = [evaluate(conflictTheirs), evaluate(conflictMine)]
            .sorted { $0.severityScore > $1.severityScore }
        XCTAssertEqual(sameBand.first?.primaryActor, .me)

        // Inside a band the two tiebreaks are ordered: one blocker that needs me
        // outranks two that someone else owns.
        var mineOnly = conflictOnly
        mineOnly.authorLogin = "viewer"
        var theirsMore = conflictOnly
        theirsMore.reviewDecision = .changesRequested
        theirsMore.latestReviewerStates = ["reviewer-bob": ReviewerVerdict(state: .changesRequested)]
        let theirsMoreAssessment = evaluate(theirsMore)
        XCTAssertEqual(theirsMoreAssessment.blockers.filter(\.isBlocking).count, 2)
        XCTAssertEqual(theirsMoreAssessment.primaryActor, .author)
        let tiebreak = [theirsMoreAssessment, evaluate(mineOnly)]
            .sorted { $0.severityScore > $1.severityScore }
        XCTAssertEqual(tiebreak.first?.primaryActor, .me)

        // Across bands the top severity always wins: a CI failure that needs the
        // viewer, piled on three more blockers, still ranks behind a single conflict
        // someone else must resolve.
        var minePile = pile
        minePile.authorLogin = "viewer"
        let minePileAssessment = evaluate(minePile)
        XCTAssertEqual(minePileAssessment.primaryActor, .me)
        XCTAssertEqual(minePileAssessment.blockers.first?.severity, 90)
        let crossBand = [evaluate(conflictTheirs), minePileAssessment]
            .sorted { $0.severityScore > $1.severityScore }
        XCTAssertEqual(crossBand.first?.blockers.first?.kind, .mergeConflict)
    }

    // MARK: - Incomplete CI source

    func testDegradedCIKeepsUnknownRequiredOutOfBlocking() {
        // Degraded re-query returned details but no `isRequired`, rollup explicitly red:
        // aggregate failure, and the unknown checks are not counted as confirmed required.
        var degradedRed = readyPR()
        degradedRed.mergeStateStatus = .clean
        degradedRed.rollupState = .failure
        degradedRed.checks = [CheckSnapshot(id: "1", name: "unit", state: .failure, isRequired: nil)]
        degradedRed.incompleteSources = [.ci]

        let red = evaluate(degradedRed)
        XCTAssertEqual(red.stage, .blocked)
        let failed = blocker(red, .ciFailed)
        XCTAssertEqual(failed?.isBlocking, true)
        XCTAssertEqual(failed?.count, 1)
        XCTAssertEqual(failed?.summary, "CI 汇总失败，必需检查明细未知")

        // Same details, rollup not red: no invented blocker, just no `ready`.
        var degradedGreen = degradedRed
        degradedGreen.rollupState = .success
        let green = evaluate(degradedGreen)
        XCTAssertEqual(green.stage, .inReview)
        XCTAssertNil(blocker(green, .ciFailed))

        // Query error on a repo that is otherwise unstable must not turn a failed
        // check into "optional" and reach ready.
        var degradedUnstable = degradedRed
        degradedUnstable.mergeStateStatus = .unstable
        degradedUnstable.rollupState = .success
        let unstable = evaluate(degradedUnstable)
        XCTAssertEqual(unstable.stage, .inReview)
        XCTAssertNil(blocker(unstable, .ciOptionalFailed))

        // Without details an incomplete CI source says nothing at all.
        var noDetails = readyPR()
        noDetails.checks = []
        noDetails.rollupState = .failure
        noDetails.incompleteSources = [.ci]
        // Red rollup without any detail is still a failure, not an unknown.
        let noDetailsAssessment = evaluate(noDetails)
        XCTAssertEqual(noDetailsAssessment.stage, .blocked)
        XCTAssertEqual(blocker(noDetailsAssessment, .ciFailed)?.summary, "CI 汇总失败，必需检查明细未知")
    }

    func testThreadGapDoesNotChangeCIVerdict() {
        // CI is a complete old snapshot with unknown required metadata, and the thread
        // source is incomplete. Only the stage is capped; the CI attribution still
        // falls back to `mergeStateStatus` (.unstable -> optional).
        var pr = readyPR()
        pr.mergeStateStatus = .unstable
        pr.checks = [CheckSnapshot(id: "1", name: "legacy", state: .failure, isRequired: nil)]
        pr.incompleteSources = [.reviewThreads]

        let assessment = evaluate(pr)
        XCTAssertEqual(assessment.stage, .inReview)
        XCTAssertEqual(blocker(assessment, .ciOptionalFailed)?.isBlocking, false)
        XCTAssertNil(blocker(assessment, .ciFailed))
    }

    // MARK: - Team requests

    func testTeamOnlyRequestWaitsForAReviewer() {
        var pr = readyPR()
        pr.reviewDecision = .reviewRequired
        pr.requestedReviewerLogins = []
        pr.hasTeamReviewRequest = true
        pr.latestReviewerStates = [:]

        let assessment = evaluate(pr)
        XCTAssertEqual(assessment.stage, .inReview)
        let awaiting = blocker(assessment, .awaitingReview)
        XCTAssertEqual(awaiting?.isBlocking, false)
        XCTAssertEqual(awaiting?.actor, .reviewer)
    }

    // MARK: - Timeline three states

    func testTimelineStatesDriveTheUnassignedClock() {
        func pr(timelineInspected: Bool, readyAt: Date?) -> PRSnapshot {
            var pr = readyPR()
            pr.createdAt = now.addingTimeInterval(-96 * 3600)
            pr.readyForReviewAt = readyAt
            pr.timelineInspected = timelineInspected
            pr.reviewDecision = .reviewRequired
            pr.requestedReviewerLogins = ["reviewer-bob"]
            pr.latestReviewerStates = [:]
            return pr
        }

        // Inspected, event found.
        let readyEvent = pr(timelineInspected: true, readyAt: now.addingTimeInterval(-48 * 3600))
        XCTAssertEqual(blocker(evaluate(readyEvent), .unassignedReview)?.isBlocking, true)

        // Inspected, no event (never left draft): clock starts at creation.
        let neverDraft = pr(timelineInspected: true, readyAt: nil)
        XCTAssertEqual(blocker(evaluate(neverDraft), .unassignedReview)?.isBlocking, true)

        // Not inspected: unknown start, so no unassigned clock at all.
        let failed = pr(timelineInspected: false, readyAt: nil)
        XCTAssertNil(blocker(evaluate(failed), .unassignedReview))
    }

    func testMissingAuthorIsNeverTheViewer() {
        var pr = readyPR()
        pr.authorLogin = nil
        pr.mergeStateStatus = .dirty
        pr.mergeable = .conflicting
        pr.reviewThreads = [ReviewThreadSnapshot(id: "1", lastCommentAuthor: "someone")]

        let assessment = evaluate(pr, viewer: ViewerContext(login: "viewer"))
        XCTAssertEqual(blocker(assessment, .mergeConflict)?.actor, .author)
        XCTAssertEqual(blocker(assessment, .unresolvedThreads)?.actor, .author)
    }

    func testQueueShortCircuit() {
        // In the merge queue: SLA is skipped, pending queue checks stay as a hint,
        // and the stage is ready.
        var queued = readyPR()
        queued.lastHumanActivityAt = now.addingTimeInterval(-500 * 3600)
        queued.inMergeQueue = true
        queued.checks = [CheckSnapshot(name: "queue", state: .pending, isRequired: true)]
        let assessment = evaluate(queued)
        XCTAssertEqual(assessment.stage, .ready)
        XCTAssertNil(blocker(assessment, .stale))
        XCTAssertNotNil(blocker(assessment, .ciPending))
        XCTAssertEqual(assessment.primaryActor, .infra)
        XCTAssertTrue(assessment.isQueuedOrAutoMerge)

        // Hard blockers still win inside the queue.
        var queuedWithConflict = queued
        queuedWithConflict.mergeable = .conflicting
        queuedWithConflict.mergeStateStatus = .dirty
        XCTAssertEqual(evaluate(queuedWithConflict).stage, .blocked)

        // An incomplete merge-decision source forbids `ready` even in the queue:
        // the flag stays, the SLA shortcut stays, the verdict does not.
        var queuedWithGap = queued
        queuedWithGap.mergeStateStatus = .clean
        queuedWithGap.checks = []
        queuedWithGap.incompleteSources = [.reviewThreads]
        let gapAssessment = evaluate(queuedWithGap)
        XCTAssertEqual(gapAssessment.stage, .inReview)
        XCTAssertTrue(gapAssessment.isQueuedOrAutoMerge)
        XCTAssertNil(blocker(gapAssessment, .stale))
    }

    func testDraftScoresUseTheSameScaleAsEverythingElse() {
        // A blocked draft must outrank an ordinary in-review PR: the early returns use
        // the same layered encoding, so scores stay comparable across PRs.
        var blockedDraft = readyPR()
        blockedDraft.isDraft = true
        let draftBlocked = evaluate(blockedDraft, rules: BlockerRules(treatDraftAsBlocked: true))
        XCTAssertEqual(draftBlocked.stage, .blocked)

        var pending = readyPR()
        pending.checks = [CheckSnapshot(name: "unit", state: .pending, isRequired: true)]
        let inReview = evaluate(pending)
        XCTAssertEqual(inReview.stage, .inReview)
        XCTAssertGreaterThan(draftBlocked.severityScore, inReview.severityScore)

        // A plain draft still ranks below any in-review PR.
        let draftOnly = evaluate(blockedDraft)
        XCTAssertEqual(draftOnly.stage, .draft)
        XCTAssertLessThan(draftOnly.severityScore, inReview.severityScore)
    }

    func testMissingReviewDecisionNeedsACompleteReviewSource() {
        // No `reviewDecision` and an unread reviews source: an old approval in the
        // per-reviewer cache may hide a later rejection, so it cannot count.
        var partial = readyPR()
        partial.reviewDecision = nil
        partial.incompleteSources = [.reviews]
        let assessment = evaluate(partial)
        XCTAssertEqual(assessment.stage, .inReview)
        XCTAssertEqual(blocker(assessment, .awaitingReview)?.actor, .reviewer)

        // Same snapshot with a complete reviews source: the cache proves approval.
        var complete = partial
        complete.incompleteSources = []
        XCTAssertEqual(evaluate(complete).stage, .ready)
    }
}
