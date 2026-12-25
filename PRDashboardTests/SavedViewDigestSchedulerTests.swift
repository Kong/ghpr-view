import XCTest
@testable import PRDashboard

final class SavedViewDigestSchedulerTests: XCTestCase {

    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    private let window: TimeInterval = 1800

    // MARK: - Fixtures

    private func blocker(
        _ kind: BlockerKind,
        blocking: Bool = true,
        actor: NextActor = .author
    ) -> BlockerItem {
        BlockerItem(
            kind: kind,
            isBlocking: blocking,
            severity: blocking ? 90 : 10,
            actor: actor,
            summary: kind.rawValue,
            count: nil,
            since: nil,
            actionURL: nil
        )
    }

    private func pr(_ id: String, _ blockers: [BlockerItem], title: String? = nil) -> SavedViewDigestPR {
        SavedViewDigestPR(id: id, title: title ?? "PR \(id)", blockers: blockers)
    }

    private func view(
        _ id: String,
        kind: SavedViewKind = .search,
        subscription: SavedViewDigestSubscription = .enabled,
        triggers: [ViewNotificationTrigger] = [.ciFailed],
        complete: Bool = true,
        _ prs: [SavedViewDigestPR]
    ) -> SavedViewDigestViewInput {
        SavedViewDigestViewInput(
            id: id,
            name: "View \(id)",
            kind: kind,
            subscription: subscription,
            triggers: triggers,
            prs: prs,
            collectionIsComplete: complete
        )
    }

    /// Runs the scheduler until it actually sends, then commits, as the app will once the send
    /// succeeds. Returns the batch and the moment it went out.
    @discardableResult
    private func deliver(
        from now: Date,
        views: [SavedViewDigestViewInput],
        state: inout SavedViewDigestState
    ) -> (batch: SavedViewDigestBatch, sentAt: Date)? {
        guard let planned = plan(from: now, views: views, state: &state) else { return nil }
        state.commit(planned.batch, at: planned.sentAt)
        return planned
    }

    /// The same run, but the caller confirms the batch itself, so it can inspect and change the
    /// state in between — the way a real send leaves the state untouched until it succeeds.
    private func plan(
        from now: Date,
        views: [SavedViewDigestViewInput],
        state: inout SavedViewDigestState
    ) -> (batch: SavedViewDigestBatch, sentAt: Date)? {
        var moment = now
        for _ in 0..<2 {
            let outcome = SavedViewDigestScheduler.evaluate(now: moment, views: views, state: state)
            state = outcome.state
            if case .hold(.coalescing(let remaining)) = outcome.plan {
                moment = moment.addingTimeInterval(remaining)
                continue
            }
            guard let batch = outcome.plan.batch else { return nil }
            return (batch, moment)
        }
        return nil
    }

    // MARK: - Subscription

    func testOnlySubscribedViewsContribute() {
        let views = [
            view("off", subscription: .disabledByConfig, [pr("a", [blocker(.ciFailed)])]),
            view("absent", subscription: .absentThisRound, [pr("b", [blocker(.ciFailed)])]),
            view("on", [pr("c", [blocker(.ciFailed)])])
        ]
        var state = SavedViewDigestState()
        XCTAssertEqual(deliver(from: t0, views: views, state: &state)?.batch.entries.map(\.prID), ["c"])
    }

    func testNothingSubscribedHolds() {
        let views = [view("off", subscription: .disabledByConfig, [pr("a", [blocker(.ciFailed)])])]
        let outcome = SavedViewDigestScheduler.evaluate(now: t0, views: views, state: SavedViewDigestState())
        XCTAssertEqual(outcome.plan, .hold(.noEnabledViews))
    }

    func testSubscribedViewWithoutTriggersCountsAsNothingSubscribed() {
        let views = [view("v", triggers: [], [pr("a", [blocker(.ciFailed)])])]
        let outcome = SavedViewDigestScheduler.evaluate(now: t0, views: views, state: SavedViewDigestState())
        XCTAssertEqual(outcome.plan, .hold(.noEnabledViews))
    }

    // MARK: - Trigger matching

    func testATriggerOnlyFiresForTheBlockersItIsAbout() {
        let views = [
            view("v", triggers: [.ciFailed], [pr("a", [blocker(.ciOptionalFailed, blocking: false)])]),
            view("w", triggers: [.ciFailed], [pr("b", [blocker(.ciOptionalFailed, blocking: true)])])
        ]
        var state = SavedViewDigestState()
        XCTAssertEqual(
            deliver(from: t0, views: views, state: &state)?.batch.entries.map(\.prID),
            ["b"],
            "an optional failure only counts when the view blocks on it"
        )
    }

    func testNeedsMyReviewUsesTheBlockersOwnSide() {
        let views = [
            view(
                "v",
                triggers: [.needsMyReview],
                [
                    pr("mine", [blocker(.awaitingReview, blocking: false, actor: .me)]),
                    pr("theirs", [blocker(.awaitingReview, blocking: false, actor: .reviewer)])
                ]
            )
        ]
        var state = SavedViewDigestState()
        XCTAssertEqual(deliver(from: t0, views: views, state: &state)?.batch.entries.map(\.prID), ["mine"])
    }

    func testANewBlockerTriggerOnlyWorksInAMilestoneView() {
        let prs = [pr("a", [blocker(.mergeConflict)])]
        var searchState = SavedViewDigestState()
        XCTAssertNil(deliver(from: t0, views: [view("s", triggers: [.newBlockerInMilestone], prs)], state: &searchState))

        var milestoneState = SavedViewDigestState()
        let milestone = view("m", kind: .milestone, triggers: [.newBlockerInMilestone], prs)
        XCTAssertEqual(deliver(from: t0, views: [milestone], state: &milestoneState)?.batch.entries.map(\.prID), ["a"])
    }

    func testADraftIsOnlyABlockerInAMilestoneWhenTheRulesSaySo() {
        let draft = [pr("a", [blocker(.draftInMilestone, blocking: true)])]
        var blocked = SavedViewDigestState()
        XCTAssertNotNil(
            deliver(from: t0, views: [view("m", kind: .milestone, triggers: [.newBlockerInMilestone], draft)], state: &blocked)
        )

        let notBlocking = [pr("a", [blocker(.draftInMilestone, blocking: false)])]
        var allowed = SavedViewDigestState()
        XCTAssertNil(
            deliver(from: t0, views: [view("m", kind: .milestone, triggers: [.newBlockerInMilestone], notBlocking)], state: &allowed)
        )
    }

    func testAMilestoneTriggerSkipsNonBlockingStatusSignals() {
        let prs = [pr("a", [blocker(.ciPending, blocking: false)])]
        var state = SavedViewDigestState()
        XCTAssertNil(deliver(from: t0, views: [view("m", kind: .milestone, triggers: [.newBlockerInMilestone], prs)], state: &state))
    }

    func testUnassignedStaleCoversBothSLAKinds() {
        let views = [
            view("v", triggers: [.unassignedStale], [pr("a", [blocker(.stale)]), pr("b", [blocker(.unassignedReview)])])
        ]
        var state = SavedViewDigestState()
        XCTAssertEqual(deliver(from: t0, views: views, state: &state)?.batch.entries.map(\.prID), ["a", "b"])
    }

    func testTheSamePRUnderDifferentViewRulesGivesDifferentResults() {
        let blocked = pr("a", [blocker(.ciFailed), blocker(.mergeConflict)])
        var ciState = SavedViewDigestState()
        XCTAssertEqual(
            deliver(from: t0, views: [view("ci", triggers: [.ciFailed], [blocked])], state: &ciState)?
                .batch.entries.first?.reasons.map(\.kind),
            [.ciFailed]
        )

        var conflictState = SavedViewDigestState()
        XCTAssertNil(deliver(from: t0, views: [view("conflict", triggers: [.mergeConflict], [])], state: &conflictState))
    }

    func testOnePRMatchingSeveralViewsIsOneEntryWithPerReasonOrigins() {
        let views = [
            view("ci", triggers: [.ciFailed], [pr("a", [blocker(.ciFailed)])]),
            view("conflict", triggers: [.mergeConflict], [pr("a", [blocker(.mergeConflict)])])
        ]
        var state = SavedViewDigestState()
        let entry = deliver(from: t0, views: views, state: &state)?.batch.entries.first
        XCTAssertEqual(entry?.reasons, [
            SavedViewDigestReason(kind: .ciFailed, pendingID: 1, reportedBy: ["ci"]),
            SavedViewDigestReason(kind: .mergeConflict, pendingID: 2, reportedBy: ["conflict"])
        ])
        XCTAssertEqual(entry?.reportedBy, ["ci", "conflict"], "the union is for display only")
    }

    // MARK: - Coalescing window

    func testTheFirstBatchWaitsForItsWindow() {
        let views = [view("v", [pr("a", [blocker(.ciFailed)])])]
        var state = SavedViewDigestState()

        let early = SavedViewDigestScheduler.evaluate(now: t0, views: views, state: state)
        XCTAssertEqual(early.plan, .hold(.coalescing(remaining: window)))
        state = early.state

        let mid = SavedViewDigestScheduler.evaluate(now: t0.addingTimeInterval(600), views: views, state: state)
        XCTAssertEqual(mid.plan, .hold(.coalescing(remaining: 1200)))
        state = mid.state

        let due = SavedViewDigestScheduler.evaluate(now: t0.addingTimeInterval(window), views: views, state: state)
        XCTAssertEqual(due.plan.batch?.entries.map(\.prID), ["a"])
    }

    func testRefreshingTheSameDataDoesNotSendTwice() {
        let views = [view("v", [pr("a", [blocker(.ciFailed)])])]
        var state = SavedViewDigestState()
        XCTAssertNotNil(deliver(from: t0, views: views, state: &state))

        let outcome = SavedViewDigestScheduler.evaluate(now: t0.addingTimeInterval(7200), views: views, state: state)
        XCTAssertEqual(outcome.plan, .hold(.nothingNew))
    }

    func testANewReasonOnAnAlreadyAnnouncedPRIsMaterial() {
        var state = SavedViewDigestState()
        XCTAssertNotNil(deliver(from: t0, views: [view("v", [pr("a", [blocker(.ciFailed)])])], state: &state))

        let later = [
            view("v", triggers: [.ciFailed, .mergeConflict], [pr("a", [blocker(.ciFailed), blocker(.mergeConflict)])])
        ]
        let arrived = t0.addingTimeInterval(7200)
        let outcome = SavedViewDigestScheduler.evaluate(now: arrived, views: later, state: state)
        XCTAssertEqual(outcome.plan, .hold(.coalescing(remaining: window)), "a new reason waits its own window")
        XCTAssertEqual(
            SavedViewDigestScheduler.evaluate(now: arrived.addingTimeInterval(window), views: later, state: outcome.state)
                .plan.batch?.entries.first?.reasons.map(\.kind),
            [.mergeConflict]
        )
    }

    func testANewBatchWaitsItsOwnWindowAfterADelivery() {
        var state = SavedViewDigestState()
        XCTAssertNotNil(deliver(from: t0, views: [view("v", [pr("a", [blocker(.ciFailed)])])], state: &state))

        let next = [view("v", [pr("a", [blocker(.ciFailed)]), pr("b", [blocker(.ciFailed)])])]
        let soon = SavedViewDigestScheduler.evaluate(now: t0.addingTimeInterval(2000), views: next, state: state)
        XCTAssertEqual(soon.plan, .hold(.coalescing(remaining: window)))
        let due = SavedViewDigestScheduler.evaluate(now: t0.addingTimeInterval(3800), views: next, state: soon.state)
        XCTAssertEqual(due.plan.batch?.entries.map(\.prID), ["b"])
    }

    func testAReasonArrivingInsideTheWindowJoinsTheSameBatch() {
        let views = [view("v", [pr("a", [blocker(.ciFailed)])])]
        var state = SavedViewDigestState()
        state = SavedViewDigestScheduler.evaluate(now: t0, views: views, state: state).state

        // A second PR shows up 10 minutes in; it must not wait 30 minutes of its own.
        let growing = [view("v", [pr("a", [blocker(.ciFailed)]), pr("b", [blocker(.ciFailed)])])]
        state = SavedViewDigestScheduler.evaluate(now: t0.addingTimeInterval(600), views: growing, state: state).state

        let due = SavedViewDigestScheduler.evaluate(now: t0.addingTimeInterval(window), views: growing, state: state)
        XCTAssertEqual(due.plan.batch?.entries.map(\.prID), ["a", "b"])
    }

    func testANewBlockerAfterALongSilenceStillWaits() {
        var state = SavedViewDigestState()
        XCTAssertNotNil(deliver(from: t0, views: [view("v", [pr("a", [blocker(.ciFailed)])])], state: &state))

        // Three hours after the last digest a new blocker appears: the gate is open, but the
        // rule is a coalescing window, not a rate limit.
        let later = t0.addingTimeInterval(3 * 3600)
        let withNewBlocker = [view("v", [pr("a", [blocker(.ciFailed)]), pr("b", [blocker(.ciFailed)])])]
        let arrived = SavedViewDigestScheduler.evaluate(now: later, views: withNewBlocker, state: state)
        XCTAssertEqual(arrived.plan, .hold(.coalescing(remaining: window)))

        let due = SavedViewDigestScheduler.evaluate(now: later.addingTimeInterval(window), views: withNewBlocker, state: arrived.state)
        XCTAssertEqual(due.plan.batch?.entries.map(\.prID), ["b"])
    }

    // MARK: - Durability across absent or partial rounds

    func testAWaitingReasonSurvivesAnIncompleteRoundWithoutRestartingItsWindow() {
        let views = [view("v", [pr("a", [blocker(.ciFailed)])])]
        var state = SavedViewDigestState()
        state = SavedViewDigestScheduler.evaluate(now: t0, views: views, state: state).state

        // The collection goes partial, then the view disappears entirely: neither may lose the
        // waiting reason nor move its start time.
        state = SavedViewDigestScheduler.evaluate(
            now: t0.addingTimeInterval(600),
            views: [view("v", complete: false, [])],
            state: state
        ).state
        state = SavedViewDigestScheduler.evaluate(
            now: t0.addingTimeInterval(900),
            views: [view("v", subscription: .absentThisRound, [])],
            state: state
        ).state

        XCTAssertEqual(state.pending.count, 1)
        XCTAssertEqual(state.pending.first?.firstSeenAt, t0)

        let outcome = SavedViewDigestScheduler.evaluate(now: t0.addingTimeInterval(window), views: views, state: state)
        XCTAssertEqual(outcome.plan.batch?.entries.map(\.prID), ["a"], "the original window had already passed")
    }

    func testAFailedSendRetriesAfterAnAbsentRound() {
        let views = [view("v", [pr("a", [blocker(.ciFailed)])])]
        var state = SavedViewDigestState()
        state = SavedViewDigestScheduler.evaluate(now: t0, views: views, state: state).state
        let ready = SavedViewDigestScheduler.evaluate(now: t0.addingTimeInterval(window), views: views, state: state)
        let batch = try! XCTUnwrap(ready.plan.batch)
        state = ready.state
        // The send fails, so nothing is committed and the view is absent next round.
        state = SavedViewDigestScheduler.evaluate(
            now: t0.addingTimeInterval(window + 60),
            views: [view("v", subscription: .absentThisRound, [])],
            state: state
        ).state

        let retry = SavedViewDigestScheduler.evaluate(now: t0.addingTimeInterval(window + 120), views: views, state: state)
        XCTAssertEqual(retry.plan.batch?.entries, batch.entries, "the same work is still pending")
    }

    func testAnEmptyBatchDoesNotOpenASilentWindow() {
        let views = [view("v", [pr("a", [blocker(.ciFailed)])])]
        var state = SavedViewDigestState()
        state.commit(SavedViewDigestBatch(entries: [], computedAt: t0), at: t0)
        XCTAssertNil(state.lastDeliveryAt)

        let outcome = SavedViewDigestScheduler.evaluate(now: t0.addingTimeInterval(60), views: views, state: state)
        XCTAssertEqual(outcome.plan, .hold(.coalescing(remaining: window)), "the window starts when the reason appears")
    }

    // MARK: - Snooze

    func testASnoozedPRIsExcludedAndStartsANewWindowAfterwards() {
        let views = [view("v", [pr("a", [blocker(.ciFailed)])])]
        var state = SavedViewDigestState()
        SavedViewDigestScheduler.applySnooze("a", until: t0.addingTimeInterval(3600), state: &state)

        XCTAssertEqual(
            SavedViewDigestScheduler.evaluate(now: t0, views: views, state: state).plan,
            .hold(.nothingNew)
        )
        let afterExpiry = SavedViewDigestScheduler.evaluate(now: t0.addingTimeInterval(3601), views: views, state: state)
        XCTAssertEqual(afterExpiry.plan, .hold(.coalescing(remaining: window)), "a still-present reason waits again")
        XCTAssertEqual(
            SavedViewDigestScheduler.evaluate(now: t0.addingTimeInterval(3601 + window), views: views, state: afterExpiry.state)
                .plan.batch?.entries.map(\.prID),
            ["a"]
        )
    }

    func testSnoozingAnAnnouncedPRMakesItMaterialAgain() {
        let views = [view("v", [pr("a", [blocker(.ciFailed)])])]
        var state = SavedViewDigestState()
        XCTAssertNotNil(deliver(from: t0, views: views, state: &state))

        SavedViewDigestScheduler.applySnooze("a", until: t0.addingTimeInterval(600), state: &state)
        XCTAssertFalse(state.hasDelivered("a", .ciFailed), "the snooze revokes what was announced")
        XCTAssertTrue(state.pending.isEmpty)
    }

    // MARK: - Absence and revocation

    func testAConfirmedAbsenceForgetsTheReasonSoItCanBeAnnouncedAgain() {
        let withItem = [view("v", [pr("a", [blocker(.ciFailed)])])]
        var state = SavedViewDigestState()
        XCTAssertNotNil(deliver(from: t0, views: withItem, state: &state))

        var observed = state
        SavedViewDigestScheduler.recordAbsences(views: [view("v", [])], state: &observed)
        XCTAssertFalse(observed.hasDelivered("a", .ciFailed))

        // Back again: new material with a fresh window.
        let back = SavedViewDigestScheduler.evaluate(now: t0.addingTimeInterval(7200), views: withItem, state: observed)
        XCTAssertEqual(back.plan, .hold(.coalescing(remaining: window)))
    }

    func testAnIncompleteCollectionNeverLooksLikeAnAbsence() {
        let withItem = [view("v", [pr("a", [blocker(.ciFailed)])])]
        var state = SavedViewDigestState()
        XCTAssertNotNil(deliver(from: t0, views: withItem, state: &state))

        var observed = state
        SavedViewDigestScheduler.recordAbsences(views: [view("v", complete: false, [])], state: &observed)
        XCTAssertTrue(observed.hasDelivered("a", .ciFailed))
    }

    func testAFailedCollectionAndAnAbsentViewRecordNoAbsence() {
        let withItem = [view("v", [pr("a", [blocker(.ciFailed)])])]
        var state = SavedViewDigestState()
        XCTAssertNotNil(deliver(from: t0, views: withItem, state: &state))

        var observed = state
        SavedViewDigestScheduler.recordAbsences(views: [], state: &observed)
        SavedViewDigestScheduler.recordAbsences(
            views: [view("v", subscription: .absentThisRound, [])],
            state: &observed
        )
        XCTAssertTrue(observed.hasDelivered("a", .ciFailed))
    }

    func testOriginsAreTrackedPerReasonSoAnUnrelatedViewCannotKeepItAlive() {
        // A announces CI only, B announces the conflict only.
        let a = view("a", triggers: [.ciFailed], [pr("p", [blocker(.ciFailed)])])
        let b = view("b", triggers: [.mergeConflict], [pr("p", [blocker(.mergeConflict)])])
        var state = SavedViewDigestState()
        XCTAssertNotNil(deliver(from: t0, views: [a, b], state: &state))

        // B goes partial and stops listing the PR; A stays complete and confirms CI is gone.
        var observed = state
        SavedViewDigestScheduler.recordAbsences(
            views: [view("a", triggers: [.ciFailed], []), view("b", triggers: [.mergeConflict], complete: false, [])],
            state: &observed
        )
        XCTAssertFalse(observed.hasDelivered("p", .ciFailed), "A proved the CI failure is gone")
        XCTAssertTrue(observed.hasDelivered("p", .mergeConflict), "B could not prove anything")

        let back = [
            view("a", triggers: [.ciFailed], [pr("p", [blocker(.ciFailed)])]),
            view("b", triggers: [.mergeConflict], [pr("p", [blocker(.mergeConflict)])])
        ]
        let outcome = SavedViewDigestScheduler.evaluate(now: t0.addingTimeInterval(7200), views: back, state: observed)
        XCTAssertEqual(outcome.plan, .hold(.coalescing(remaining: window)))
        let batch = SavedViewDigestScheduler.evaluate(
            now: t0.addingTimeInterval(7200 + window),
            views: back,
            state: outcome.state
        ).plan.batch
        XCTAssertEqual(batch?.entries.first?.reasons.map(\.kind), [.ciFailed], "only the resolved reason is repeated")
    }

    func testTurningAViewOffRevokesOnlyWhatNoOtherViewReports() {
        let shared = view("a", triggers: [.ciFailed], [pr("p", [blocker(.ciFailed)]), pr("q", [blocker(.ciFailed)])])
        let alsoShared = view("b", triggers: [.ciFailed], [pr("p", [blocker(.ciFailed)])])
        var state = SavedViewDigestState()
        XCTAssertNotNil(deliver(from: t0, views: [shared, alsoShared], state: &state))

        var observed = state
        SavedViewDigestScheduler.recordAbsences(
            views: [
                view("a", subscription: .disabledByConfig, []),
                view("b", triggers: [.ciFailed], [pr("p", [blocker(.ciFailed)])])
            ],
            state: &observed
        )
        XCTAssertTrue(observed.hasDelivered("p", .ciFailed), "b still reports it")
        XCTAssertFalse(observed.hasDelivered("q", .ciFailed), "a was the only source and is switched off")
    }

    func testReEnablingTheLastSourceStartsANewRound() {
        let single = view("a", [pr("p", [blocker(.ciFailed)])])
        var state = SavedViewDigestState()
        XCTAssertNotNil(deliver(from: t0, views: [single], state: &state))

        var off = state
        SavedViewDigestScheduler.recordAbsences(
            views: [view("a", subscription: .disabledByConfig, [])],
            state: &off
        )
        XCTAssertFalse(off.hasDelivered("p", .ciFailed))

        let reEnabled = SavedViewDigestScheduler.evaluate(now: t0.addingTimeInterval(7200), views: [single], state: off)
        XCTAssertEqual(reEnabled.plan, .hold(.coalescing(remaining: window)), "a fresh window, not an immediate send")
    }

    // MARK: - Cross-round origin bookkeeping

    func testRevokingOneOriginKeepsTheRecordForTheOthers() {
        // Both views report the same reason, so both are origins.
        let a = view("a", triggers: [.ciFailed], [pr("p", [blocker(.ciFailed)])])
        let b = view("b", triggers: [.ciFailed], [pr("p", [blocker(.ciFailed)])])
        var state = SavedViewDigestState()
        XCTAssertNotNil(deliver(from: t0, views: [a, b], state: &state))
        XCTAssertEqual(state.origins(prID: "p", reason: .ciFailed), ["a", "b"])

        // Switching a off removes only a; b still shows the failure, so nothing is repeated.
        var closed = state
        SavedViewDigestScheduler.recordAbsences(
            views: [view("a", subscription: .disabledByConfig, []), b],
            state: &closed
        )
        XCTAssertEqual(closed.origins(prID: "p", reason: .ciFailed), ["b"])
        XCTAssertEqual(
            SavedViewDigestScheduler.evaluate(now: t0.addingTimeInterval(7200), views: [b], state: closed).plan,
            .hold(.nothingNew)
        )

        // Now b collects completely and no longer reports it: the last origin is gone.
        var both = closed
        SavedViewDigestScheduler.recordAbsences(
            views: [view("b", triggers: [.ciFailed], [])],
            state: &both
        )
        XCTAssertNil(both.origins(prID: "p", reason: .ciFailed))
    }

    func testAnotherViewConfirmingAnAnnouncedReasonJoinsTheOrigins() {
        let a = view("a", triggers: [.ciFailed], [pr("p", [blocker(.ciFailed)])])
        var state = SavedViewDigestState()
        XCTAssertNotNil(deliver(from: t0, views: [a], state: &state))
        XCTAssertEqual(state.origins(prID: "p", reason: .ciFailed), ["a"])

        // A second view starts reporting the same reason and joins the origins.
        let b = view("b", triggers: [.ciFailed], [pr("p", [blocker(.ciFailed)])])
        state = SavedViewDigestScheduler.evaluate(now: t0.addingTimeInterval(100), views: [a, b], state: state).state
        XCTAssertEqual(state.origins(prID: "p", reason: .ciFailed), ["a", "b"])

        // Closing a therefore does not repeat the reason b is still showing.
        var closed = state
        SavedViewDigestScheduler.recordAbsences(
            views: [view("a", subscription: .disabledByConfig, []), b],
            state: &closed
        )
        XCTAssertEqual(closed.origins(prID: "p", reason: .ciFailed), ["b"])
        XCTAssertEqual(
            SavedViewDigestScheduler.evaluate(now: t0.addingTimeInterval(7200), views: [b], state: closed).plan,
            .hold(.nothingNew)
        )
    }

    func testWorkWhoseViewIsAbsentWaitsInsteadOfBeingSentByAnotherView() {
        let a = view("a", triggers: [.ciFailed], [pr("p", [blocker(.ciFailed)])])
        let b = view("b", triggers: [.ciFailed], [pr("q", [blocker(.mergeConflict)])])
        var state = SavedViewDigestState()
        state = SavedViewDigestScheduler.evaluate(now: t0, views: [a, b], state: state).state
        XCTAssertEqual(state.pending.map(\.prID), ["p"])

        // Past the window, a is absent and b is fine but does not report p's reason.
        let absent = SavedViewDigestScheduler.evaluate(
            now: t0.addingTimeInterval(window + 60),
            views: [view("a", subscription: .absentThisRound, []), b],
            state: state
        )
        XCTAssertEqual(absent.plan, .hold(.waitingForConfirmation))
        XCTAssertEqual(absent.state.pending.first?.firstSeenAt, t0, "the original timing is kept")

        // a comes back: the window had already passed, so it goes out now.
        let back = SavedViewDigestScheduler.evaluate(
            now: t0.addingTimeInterval(window + 120),
            views: [a, b],
            state: absent.state
        )
        XCTAssertEqual(back.plan.batch?.entries.map(\.prID), ["p"])
    }

    func testAPartialCollectionStillCountsAsPositiveEvidence() {
        let views = [view("v", [pr("p", [blocker(.ciFailed)])])]
        var state = SavedViewDigestState()
        state = SavedViewDigestScheduler.evaluate(now: t0, views: views, state: state).state

        // The view read less than before but it did report the same failure, so it may send.
        let partial = SavedViewDigestScheduler.evaluate(
            now: t0.addingTimeInterval(window),
            views: [view("v", complete: false, [pr("p", [blocker(.ciFailed)])])],
            state: state
        )
        XCTAssertEqual(partial.plan.batch?.entries.map(\.prID), ["p"])
    }

    func testASilentCompleteOriginIsPrunedEvenWhileAnotherViewStillReports() {
        // Both views report the reason, so both become origins.
        let a = view("a", triggers: [.ciFailed], [pr("p", [blocker(.ciFailed)])])
        let b = view("b", triggers: [.ciFailed], [pr("p", [blocker(.ciFailed)])])
        var state = SavedViewDigestState()
        XCTAssertNotNil(deliver(from: t0, views: [a, b], state: &state))
        XCTAssertEqual(state.origins(prID: "p", reason: .ciFailed), ["a", "b"])

        // a collects completely and no longer reports it, while b still does: a's evidence is
        // gone even though the record survives because of b.
        state = SavedViewDigestScheduler.evaluate(now: t0.addingTimeInterval(100), views: [view("a", triggers: [.ciFailed], []), b], state: state).state
        XCTAssertEqual(state.origins(prID: "p", reason: .ciFailed), ["b"])
        assertOriginsAreReportersOrUnknown(state, reporters: ["b"], unknown: ["a"])

        // Next round a is absent and b confirms it is gone: nothing is left, so the reason can
        // be announced again when it comes back.
        var cleared = state
        SavedViewDigestScheduler.recordAbsences(
            views: [view("a", subscription: .absentThisRound, []), view("b", triggers: [.ciFailed], [])],
            state: &cleared
        )
        XCTAssertNil(cleared.origins(prID: "p", reason: .ciFailed))

        let back = SavedViewDigestScheduler.evaluate(now: t0.addingTimeInterval(7200), views: [a, b], state: cleared)
        XCTAssertEqual(back.plan, .hold(.coalescing(remaining: window)))
    }

    /// The invariant the scheduler maintains: no origin is a view that collected completely
    /// and stayed silent, because that view proved the reason is gone.
    private func assertOriginsAreReportersOrUnknown(
        _ state: SavedViewDigestState,
        reporters: Set<String>,
        unknown: Set<String>
    ) {
        for origins in state.delivered.map(\.origins) {
            for origin in origins {
                XCTAssertTrue(
                    reporters.contains(origin) || unknown.contains(origin),
                    "\(origin) is neither reporting nor unknown, so it should have been pruned"
                )
            }
        }
    }

    func testTheSummaryNamesTheViewsThatReportedThisRound() throws {
        let a = view("a", triggers: [.ciFailed], [pr("p", [blocker(.ciFailed)])])
        let b = view("b", triggers: [.ciFailed], [pr("p", [blocker(.ciFailed)])])
        var state = SavedViewDigestState()
        XCTAssertNotNil(deliver(from: t0, views: [a, b], state: &state))

        // A new reason appears while b is absent: the summary must not credit b.
        let later = [
            view("a", triggers: [.ciFailed, .mergeConflict], [pr("p", [blocker(.ciFailed), blocker(.mergeConflict)])]),
            view("b", subscription: .absentThisRound, [])
        ]
        let arrived = t0.addingTimeInterval(7200)
        state = SavedViewDigestScheduler.evaluate(now: arrived, views: later, state: state).state
        let batch = try XCTUnwrap(
            SavedViewDigestScheduler.evaluate(now: arrived.addingTimeInterval(window), views: later, state: state).plan.batch
        )
        XCTAssertEqual(batch.entries.first?.reasons.map(\.kind), [.mergeConflict])
        XCTAssertEqual(batch.entries.first?.reasons.first?.reportedBy, ["a"], "only the view that reported it")
    }

    func testAHitRefreshesTheTitleButKeepsTheFirstSeenTime() {
        let views = [view("v", [pr("p", [blocker(.ciFailed)], title: "Old title")])]
        var state = SavedViewDigestState()
        state = SavedViewDigestScheduler.evaluate(now: t0, views: views, state: state).state

        let renamed = [view("v", [pr("p", [blocker(.ciFailed)], title: "New title")])]
        state = SavedViewDigestScheduler.evaluate(now: t0.addingTimeInterval(300), views: renamed, state: state).state
        XCTAssertEqual(state.pending.first?.title, "New title")
        XCTAssertEqual(state.pending.first?.firstSeenAt, t0)

        let batch = SavedViewDigestScheduler.evaluate(now: t0.addingTimeInterval(window), views: renamed, state: state)
            .plan.batch
        XCTAssertEqual(batch?.entries.first?.title, "New title")
    }

    // MARK: - Confirmation identity

    func testAConfirmationResolvesOnlyTheRecordItWasBuiltFrom() throws {
        let a = view("a", triggers: [.ciFailed], [pr("p", [blocker(.ciFailed)])])
        var state = SavedViewDigestState()
        let planned = try XCTUnwrap(plan(from: t0, views: [a], state: &state))
        XCTAssertEqual(state.pending.count, 1, "the send has not been confirmed yet")

        XCTAssertTrue(state.commit(planned.batch, at: planned.sentAt))
        XCTAssertEqual(state.delivered.map(\.prID), ["p"])
        XCTAssertEqual(state.origins(prID: "p", reason: .ciFailed), ["a"])
        XCTAssertTrue(state.pending.isEmpty)
        XCTAssertEqual(state.lastDeliveryAt, t0.addingTimeInterval(window))
    }

    func testConfirmingTheSameBatchTwiceChangesNothing() throws {
        let a = view("a", triggers: [.ciFailed], [pr("p", [blocker(.ciFailed)])])
        var state = SavedViewDigestState()
        let planned = try XCTUnwrap(plan(from: t0, views: [a], state: &state))
        let sent = planned.sentAt
        state.commit(planned.batch, at: sent)

        XCTAssertFalse(state.commit(planned.batch, at: sent.addingTimeInterval(600)))
        XCTAssertEqual(state.delivered.count, 1, "no duplicate announcement")
        XCTAssertEqual(state.lastDeliveryAt, sent, "the clock does not move again")
    }

    func testALateConfirmationCannotClearWorkThatAppearedAfterTheSend() throws {
        let a = view("a", triggers: [.ciFailed], [pr("p", [blocker(.ciFailed)])])
        var state = SavedViewDigestState()
        let staleBatch = plan(from: t0, views: [a], state: &state)?.batch

        // While the digest is in flight the view is switched off, which revokes the record...
        var revoked = state
        SavedViewDigestScheduler.recordAbsences(
            views: [view("a", subscription: .disabledByConfig, [])],
            state: &revoked
        )
        XCTAssertTrue(revoked.pending.isEmpty)

        // ...and the same failure is then reported again, making a new waiting record.
        let reappeared = t0.addingTimeInterval(3600)
        let again = SavedViewDigestScheduler.evaluate(now: reappeared, views: [a], state: revoked)
        XCTAssertEqual(again.state.pending.count, 1, "material again after the revocation")

        // The stale confirmation arrives now: it matches nothing, so nothing is resolved.
        var late = again.state
        XCTAssertFalse(late.commit(try XCTUnwrap(staleBatch), at: reappeared.addingTimeInterval(60)))
        XCTAssertEqual(late.pending.first?.firstSeenAt, reappeared)
        XCTAssertNil(late.lastDeliveryAt)
        XCTAssertTrue(late.delivered.isEmpty)
    }

    func testAViewRevokedWhileTheDigestIsInFlightIsNotWrittenBack() throws {
        // The same waiting record carries two origins.
        let a = view("a", triggers: [.ciFailed], [pr("p", [blocker(.ciFailed)])])
        let b = view("b", triggers: [.ciFailed], [pr("p", [blocker(.ciFailed)])])
        var state = SavedViewDigestState()
        let batch = try XCTUnwrap(plan(from: t0, views: [a, b], state: &state)).batch
        XCTAssertEqual(state.pending.first?.origins, ["a", "b"])

        // a is switched off mid-flight and b is confirmed to still have it.
        var revoked = state
        SavedViewDigestScheduler.recordAbsences(
            views: [view("a", subscription: .disabledByConfig, []), b],
            state: &revoked
        )
        XCTAssertEqual(revoked.pending.first?.origins, ["b"])

        XCTAssertTrue(revoked.commit(batch, at: t0.addingTimeInterval(window)))
        XCTAssertEqual(revoked.origins(prID: "p", reason: .ciFailed), ["b"])
    }

    func testAMixedBatchCommitsOnlyTheLinesThatStillMatch() throws {
        let a = view("a", triggers: [.ciFailed], [pr("p", [blocker(.ciFailed)])])
        let b = view("b", triggers: [.ciFailed], [pr("q", [blocker(.ciFailed)])])
        var state = SavedViewDigestState()
        let planned = try XCTUnwrap(plan(from: t0, views: [a, b], state: &state))
        XCTAssertEqual(planned.batch.entries.map(\.prID), ["p", "q"])

        // a is switched off while the digest is in flight, so only p's record survives.
        var revoked = state
        SavedViewDigestScheduler.recordAbsences(
            views: [view("a", subscription: .disabledByConfig, []), b],
            state: &revoked
        )
        XCTAssertEqual(revoked.pending.map(\.prID), ["q"])

        let sent = planned.sentAt.addingTimeInterval(90)
        XCTAssertTrue(revoked.commit(planned.batch, at: sent), "the surviving line still counts")
        XCTAssertEqual(revoked.delivered.map(\.prID), ["q"])
        XCTAssertEqual(revoked.lastDeliveryAt, sent, "the real send time is recorded")

        // Losing every line instead leaves the state exactly as it was.
        var nothingLeft = state
        SavedViewDigestScheduler.recordAbsences(
            views: [
                view("a", subscription: .disabledByConfig, []),
                view("b", subscription: .disabledByConfig, [])
            ],
            state: &nothingLeft
        )
        XCTAssertFalse(nothingLeft.commit(planned.batch, at: sent))
        XCTAssertNil(nothingLeft.lastDeliveryAt)
        XCTAssertTrue(nothingLeft.delivered.isEmpty)
    }

    func testAConfirmationWithAnOlderTimestampDoesNotReopenTheWindow() throws {
        let a = view("a", triggers: [.ciFailed], [pr("p", [blocker(.ciFailed)])])
        var state = SavedViewDigestState()
        let first = try XCTUnwrap(plan(from: t0, views: [a], state: &state))
        let firstSent = t0.addingTimeInterval(3000)
        state.commit(first.batch, at: firstSent)
        XCTAssertEqual(state.lastDeliveryAt, firstSent)

        // A second PR becomes material much later.
        let b = view("b", triggers: [.ciFailed], [pr("q", [blocker(.ciFailed)])])
        let appeared = t0.addingTimeInterval(4000)
        let second = try XCTUnwrap(plan(from: appeared, views: [a, b], state: &state))
        state.commit(second.batch, at: appeared.addingTimeInterval(60))
        XCTAssertEqual(state.lastDeliveryAt, appeared.addingTimeInterval(60))

        // A third confirmation arrives stamped earlier than the last delivery: the window must
        // not reopen.
        let c = view("c", triggers: [.ciFailed], [pr("r", [blocker(.ciFailed)])])
        let third = try XCTUnwrap(plan(from: appeared.addingTimeInterval(10000), views: [a, b, c], state: &state))
        let recorded = state.lastDeliveryAt
        XCTAssertTrue(state.commit(third.batch, at: appeared.addingTimeInterval(30)))
        XCTAssertEqual(state.lastDeliveryAt, recorded, "an older timestamp moves nothing")
    }

    // MARK: - Persistence

    func testStateSurvivesARoundTripSoARestartKeepsBothTimers() throws {
        let views = [view("v", [pr("a", [blocker(.ciFailed)])])]
        var state = SavedViewDigestState()
        XCTAssertNotNil(deliver(from: t0, views: views, state: &state))
        SavedViewDigestScheduler.applySnooze("b", until: t0.addingTimeInterval(600), state: &state)
        state = SavedViewDigestScheduler.evaluate(
            now: t0.addingTimeInterval(7200),
            views: [view("v", [pr("a", [blocker(.ciFailed)]), pr("c", [blocker(.ciFailed)])])],
            state: state
        ).state

        let data = try JSONEncoder().encode(state)
        let restored = try JSONDecoder().decode(SavedViewDigestState.self, from: data)
        XCTAssertEqual(restored, state)
        XCTAssertEqual(restored.pending.first?.firstSeenAt, t0.addingTimeInterval(7200))

        let outcome = SavedViewDigestScheduler.evaluate(
            now: t0.addingTimeInterval(7200 + window),
            views: [view("v", [pr("a", [blocker(.ciFailed)]), pr("c", [blocker(.ciFailed)])])],
            state: restored
        )
        XCTAssertEqual(outcome.plan.batch?.entries.map(\.prID), ["c"], "no repeat for a, and no restart for c")
    }

    // MARK: - Ordering

    func testEntriesAndReasonsAreOrderedForAStableDigest() {
        let views = [
            view(
                "v",
                triggers: [.ciFailed, .mergeConflict],
                [
                    pr("SampleOrg/sampleorg#100", [blocker(.ciFailed)]),
                    pr("SampleOrg/sampleorg#99", [blocker(.mergeConflict)]),
                    pr("SampleOrg/sampleorg#7", [blocker(.ciFailed)])
                ]
            )
        ]
        var state = SavedViewDigestState()
        let entries = try! XCTUnwrap(deliver(from: t0, views: views, state: &state)?.batch.entries)
        XCTAssertEqual(entries.map(\.prID), ["SampleOrg/sampleorg#7", "SampleOrg/sampleorg#99", "SampleOrg/sampleorg#100"], "numbers, not strings")
        XCTAssertEqual(entries.last?.reasons.map(\.kind), [.ciFailed])
    }

    // MARK: - Matching table

    func testTheMatchingTableIsExplicitForEveryTrigger() {
        func matches(
            _ trigger: ViewNotificationTrigger,
            kind: BlockerKind,
            blocking: Bool = true,
            actor: NextActor = .author,
            viewKind: SavedViewKind = .search
        ) -> Bool {
            SavedViewDigestScheduler.matches(
                blocker(kind, blocking: blocking, actor: actor),
                view: view("v", kind: viewKind, triggers: [trigger], [])
            )
        }

        XCTAssertTrue(matches(.ciFailed, kind: .ciFailed))
        XCTAssertTrue(matches(.ciFailed, kind: .ciOptionalFailed))
        XCTAssertFalse(matches(.ciFailed, kind: .ciOptionalFailed, blocking: false))
        XCTAssertFalse(matches(.ciFailed, kind: .mergeConflict))

        XCTAssertTrue(matches(.mergeConflict, kind: .mergeConflict))
        XCTAssertFalse(matches(.mergeConflict, kind: .mergeConflict, blocking: false))

        XCTAssertTrue(matches(.needsMyReview, kind: .awaitingReview, blocking: false, actor: .me))
        XCTAssertFalse(matches(.needsMyReview, kind: .awaitingReview, blocking: false, actor: .reviewer))
        XCTAssertFalse(matches(.needsMyReview, kind: .ciFailed, actor: .me))

        XCTAssertTrue(matches(.newBlockerInMilestone, kind: .unresolvedThreads, viewKind: .milestone))
        XCTAssertTrue(matches(.newBlockerInMilestone, kind: .draftInMilestone, viewKind: .milestone))
        XCTAssertFalse(matches(.newBlockerInMilestone, kind: .draftInMilestone, blocking: false, viewKind: .milestone))
        XCTAssertFalse(matches(.newBlockerInMilestone, kind: .unresolvedThreads, viewKind: .search))
        XCTAssertFalse(matches(.newBlockerInMilestone, kind: .ciPending, blocking: false, viewKind: .milestone))

        XCTAssertTrue(matches(.unassignedStale, kind: .stale))
        XCTAssertTrue(matches(.unassignedStale, kind: .unassignedReview))
        XCTAssertFalse(matches(.unassignedStale, kind: .stale, blocking: false))
        XCTAssertFalse(matches(.unassignedStale, kind: .ciFailed))
    }
}
