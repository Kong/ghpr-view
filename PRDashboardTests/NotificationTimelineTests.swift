import XCTest
@testable import PRDashboard

final class NotificationTimelineTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_700_000_000)
    private func at(_ seconds: Double) -> Date { t0.addingTimeInterval(seconds) }

    private let pr = NotificationEventPR(
        identity: "sampleorg/sampleorg#42",
        url: URL(string: "https://github.com/SampleOrg/sampleorg/pull/42")!,
        title: "Fix it",
        author: "alice"
    )

    private func event(
        _ id: String,
        reason: NotificationEventReason = .ciFailed,
        at when: Date,
        sent: Bool = true,
        failed: Bool = false,
        suppression: NotificationSuppressionReason = .focusMute,
        resolution: NotificationResolution = .active,
        isBot: Bool = false,
        isSelf: Bool = false
    ) -> NotificationEvent {
        NotificationEvent(
            id: id,
            pr: pr,
            triggeredAt: when,
            reason: reason,
            ruleHit: "ci_failed",
            isSelf: isSelf,
            isBot: isBot,
            deliveries: [
                NotificationDeliveryRecord(
                    channel: .macOS,
                    outcome: sent
                        ? .sent(receipt: "r-\(id)")
                        : (failed ? .failed(message: "boom") : .suppressed(suppression))
                )
            ],
            resolution: resolution
        )
    }

    // MARK: - Notified is delivery evidence, nothing else

    func testASuppressedTwinDoesNotJoinTheDeliveredGroup() {
        let delivered = event("a", at: at(0))
        let suppressedLater = event("b", at: at(60), sent: false)
        let timeline = NotificationTimelineBuilder.build(events: [delivered, suppressedLater])

        XCTAssertEqual(timeline.notified.count, 1)
        XCTAssertEqual(timeline.notified[0].count, 1, "the suppressed twin is not part of what reached the user")
        XCTAssertEqual(timeline.notified[0].triggeredAt, at(0),
                       "the card keeps the delivered moment, not the later suppression")
        XCTAssertEqual(timeline.notified[0].channels, [.macOS])
    }

    func testTheSuppressedTwinStillAppearsInAllEvents() {
        let delivered = event("a", at: at(0))
        let suppressed = event("b", at: at(60), sent: false)
        let timeline = NotificationTimelineBuilder.build(events: [delivered, suppressed])

        XCTAssertEqual(timeline.allEvents.count, 1)
        XCTAssertEqual(timeline.allEvents[0].count, 2, "all events keeps both, for the detail list")
        XCTAssertEqual(timeline.allEvents[0].details.first?.id, "b")
    }

    func testAnEventThatOnlyFailedToSendNeverReadsAsNotified() {
        var failed = event("a", at: at(0), sent: false)
        failed.deliveries = [NotificationDeliveryRecord(channel: .slack, outcome: .failed(message: "timeout"))]
        let timeline = NotificationTimelineBuilder.build(events: [failed])
        XCTAssertTrue(timeline.notified.isEmpty)
        XCTAssertEqual(timeline.allEvents.count, 1)
    }

    // MARK: - The 15-minute window

    func testEventsInsideOneWindowBecomeOneCardWithACount() {
        let timeline = NotificationTimelineBuilder.build(events: [
            event("a", at: at(0)),
            event("b", at: at(300)),
            event("c", at: at(600))
        ])
        XCTAssertEqual(timeline.notified.count, 1)
        XCTAssertEqual(timeline.notified[0].count, 3)
        XCTAssertEqual(timeline.notified[0].triggeredAt, at(600), "the newest trigger is the card's time")
    }

    func testAGapWiderThanTheWindowStartsANewCard() {
        let timeline = NotificationTimelineBuilder.build(events: [
            event("a", at: at(0)),
            event("b", at: at(1000))
        ])
        XCTAssertEqual(timeline.notified.count, 2)
        XCTAssertEqual(timeline.notified.map(\.triggeredAt), [at(1000), at(0)])
    }

    func testADifferentReasonIsADifferentCard() {
        let timeline = NotificationTimelineBuilder.build(events: [
            event("a", reason: .ciFailed, at: at(0)),
            event("b", reason: .mention, at: at(30))
        ])
        XCTAssertEqual(timeline.notified.count, 2)
    }

    // MARK: - Resolution

    func testAMergedPullRequestResolvesEveryReason() {
        for reason in NotificationEventReason.allCases {
            let resolved = NotificationTimelineBuilder.resolved(
                event("a", reason: reason, at: at(0)),
                facts: NotificationCacheFacts(merged: true)
            )
            XCTAssertEqual(resolved, .resolved(.merged), "\(reason)")
        }
    }

    func testACIGreenResolvesOnlyTheCIFailure() {
        let facts = NotificationCacheFacts(ciPassed: true)
        XCTAssertEqual(NotificationTimelineBuilder.resolved(event("a", reason: .ciFailed, at: at(0)), facts: facts),
                       .resolved(.ciPassed))
        XCTAssertEqual(NotificationTimelineBuilder.resolved(event("b", reason: .mention, at: at(0)), facts: facts),
                       .active)
    }

    func testAnApprovalResolvesAChangesRequested() {
        let facts = NotificationCacheFacts(approved: true)
        XCTAssertEqual(
            NotificationTimelineBuilder.resolved(event("a", reason: .changesRequested, at: at(0)), facts: facts),
            .resolved(.approved)
        )
    }

    func testUnknownFactsResolveNothing() {
        let facts = NotificationCacheFacts()
        for reason in NotificationEventReason.allCases {
            XCTAssertEqual(NotificationTimelineBuilder.resolved(event("a", reason: reason, at: at(0)), facts: facts),
                           .active)
        }
        XCTAssertEqual(NotificationTimelineBuilder.resolved(event("a", at: at(0)), facts: nil), .active)
    }

    func testPartialFactsPreserveAConclusionUnlessTheyContradictIt() {
        let ciEvent = event("a", reason: .ciFailed, at: at(0))
        let partialCI = NotificationCacheFacts(ciPassed: false)
        let partialHeader = NotificationCacheFacts(merged: false, closed: false)

        XCTAssertEqual(
            NotificationTimelineBuilder.updatedResolution(
                ciEvent,
                facts: partialCI,
                current: .resolved(.merged)
            ),
            .resolved(.merged),
            "a CI regression cannot contradict the separate merge conclusion"
        )
        XCTAssertEqual(
            NotificationTimelineBuilder.updatedResolution(
                ciEvent,
                facts: partialHeader,
                current: .resolved(.merged)
            ),
            .active,
            "an explicit open PR header contradicts the old merge conclusion"
        )
        XCTAssertEqual(
            NotificationTimelineBuilder.updatedResolution(
                ciEvent,
                facts: NotificationCacheFacts(ciPassed: true),
                current: .resolved(.merged)
            ),
            .resolved(.merged),
            "CI facts alone cannot erase the prior merge conclusion"
        )
        XCTAssertEqual(
            NotificationTimelineBuilder.updatedResolution(
                ciEvent,
                facts: partialCI,
                current: .resolved(.ciPassed)
            ),
            .active,
            "a fresh CI failure contradicts the earlier green result"
        )
        XCTAssertEqual(
            NotificationTimelineBuilder.updatedResolution(
                ciEvent,
                facts: NotificationCacheFacts(),
                current: .resolved(.merged)
            ),
            .resolved(.merged)
        )
    }

    func testResolvedGroupsLeaveTheActiveSections() {
        let resolved = event("a", at: at(0), resolution: .resolved(.merged))
        let active = event("b", reason: .mention, at: at(10))
        let timeline = NotificationTimelineBuilder.build(events: [resolved, active])
        XCTAssertEqual(timeline.notified.map(\.id), ["b"])
        XCTAssertEqual(timeline.allEvents.map(\.id), ["b"])
        XCTAssertEqual(timeline.notifiedResolved.map(\.id), ["a"])
        XCTAssertEqual(timeline.allResolved.map(\.id), ["a"])
    }

    func testANewerActiveEventReopensTheGroupItBelongsTo() {
        // The older event was resolved before; a new failure inside the window means the group is
        // live again, and the newest judgement is the one that counts.
        let older = event("a", at: at(0), resolution: .resolved(.ciPassed))
        let newer = event("b", at: at(60))
        let timeline = NotificationTimelineBuilder.build(events: [older, newer])
        XCTAssertEqual(timeline.notified.count, 1)
        XCTAssertFalse(timeline.notified[0].resolution.isResolved)
        XCTAssertTrue(timeline.notifiedResolved.isEmpty)
        XCTAssertTrue(timeline.allResolved.isEmpty)
    }

    // MARK: - Resolved keeps the range's own grouping

    func testAResolvedCardInNotifiedCountsOnlyTheEventThatReachedThePerson() throws {
        // A held-back event five minutes before a delivered one, same pull request and reason, and the
        // pull request is gone now. Resolving the card must not let the held-back event back into what
        // the person was told.
        let heldBack = event("suppressed", at: at(0), sent: false, resolution: .resolved(.merged))
        let delivered = event("delivered", at: at(300), resolution: .resolved(.merged))
        let timeline = NotificationTimelineBuilder.build(events: [heldBack, delivered])

        XCTAssertTrue(timeline.notified.isEmpty, "both events are closed, so the active section is empty")
        let notified = try XCTUnwrap(timeline.notifiedResolved.first)
        XCTAssertEqual(notified.id, "delivered", "a resolved notification is anchored on the delivery")
        XCTAssertEqual(notified.count, 1, "the held-back event was never part of what reached the person")
        XCTAssertEqual(notified.triggeredAt, at(300), "and it does not move the card's time")
        XCTAssertEqual(notified.details.map(\.id), ["delivered"], "nor does it appear in the detail list")

        let all = try XCTUnwrap(timeline.allResolved.first)
        XCTAssertEqual(all.count, 2, "All events keeps both, so the suppression reason can still be read")
        XCTAssertEqual(all.id, "suppressed", "the earliest recorded event anchors the All events card")
    }

    func testADigestClickResolvesAgainstTheRangeOnScreen() throws {
        let heldBack = event("suppressed", at: at(0), sent: false)
        let delivered = event("delivered", at: at(300))
        let timeline = NotificationTimelineBuilder.build(events: [heldBack, delivered])

        let notifiedCard = try XCTUnwrap(timeline.card(covering: ["delivered"], in: .notified))
        XCTAssertEqual(notifiedCard.id, "delivered")
        let allCard = try XCTUnwrap(timeline.card(covering: ["delivered"], in: .all))
        XCTAssertEqual(allCard.id, "suppressed",
                       "the two ranges anchor the same pull request on different events")
        XCTAssertNotEqual(notifiedCard.id, allCard.id,
                          "searching both sections at once is what made the click land on nothing")

        XCTAssertNil(timeline.card(covering: ["suppressed"], in: .notified),
                     "the held-back event has no card in the Notified range, so the click falls back")
        XCTAssertNil(timeline.card(covering: ["nobody-covered-this"], in: .all))
    }

    // MARK: - What one delivery amounted to

    private func delivering(
        _ outcomes: [(NotificationChannel, NotificationDeliveryRecord.Outcome)],
        id: String = "a"
    ) -> NotificationEvent {
        NotificationEvent(
            id: id,
            pr: pr,
            triggeredAt: at(0),
            reason: .ciFailed,
            isSelf: false,
            isBot: false,
            deliveries: outcomes.map { NotificationDeliveryRecord(channel: $0.0, outcome: $0.1) }
        )
    }

    func testAFailedDeliveryIsAFailureAndNotASuppression() {
        let event = delivering([(.macOS, .failed(message: "the notification centre refused the request"))])

        XCTAssertEqual(event.deliveryStanding, NotificationDeliveryStanding(
            delivered: [],
            failed: [NotificationDeliveryFailure(
                channel: .macOS, message: "the notification centre refused the request"
            )],
            heldBack: nil
        ))
        XCTAssertFalse(event.wasSent, "a failed send is not delivery evidence")
        XCTAssertNil(event.suppressionReason, "and it must not be drawn as a decision to stay quiet")
        XCTAssertFalse(event.deliveryStanding.isObservationOnly)
    }

    func testAFailureBesideASuccessfulChannelStillCountsAsDelivered() {
        let event = delivering([
            (.slack, .failed(message: "500 from the webhook")),
            (.macOS, .sent(receipt: "fixture-receipt"))
        ])

        XCTAssertEqual(event.deliveryStanding.delivered, [.macOS],
                       "it reached the person, so the card counts as notified")
        XCTAssertEqual(event.deliveryStanding.failed, [NotificationDeliveryFailure(
            channel: .slack, message: "500 from the webhook"
        )], "and expanding it still shows the channel that did not get through")
        XCTAssertNil(event.deliveryStanding.heldBack, "a channel that failed is not a rule holding it back")
    }

    func testAChannelThatFailedAndThenSucceededReadsAsDelivered() {
        // The recorder upgrades one channel's record in place rather than appending a second row.
        let event = delivering([(.macOS, .sent(receipt: "retry-receipt"))])
        XCTAssertEqual(event.deliveryStanding.delivered, [.macOS])
        XCTAssertTrue(event.failedDeliveries.isEmpty)
    }

    func testAHeldBackEventKeepsItsReason() {
        let event = delivering([(.macOS, .suppressed(.focusMute))])
        XCTAssertEqual(event.deliveryStanding, NotificationDeliveryStanding(
            delivered: [], failed: [], heldBack: .focusMute
        ))
        XCTAssertFalse(event.wasSent)
        XCTAssertTrue(event.failedDeliveries.isEmpty, "a decision to stay quiet is not a failure")
    }

    func testAnEventWithNoDeliveryAtAllIsAnObservationAndNotAHeldBackOne() {
        // A background status change is recorded so All events can show it; nothing was attempted, so
        // it must not be drawn as a rule that kept a notification quiet.
        let event = delivering([])
        XCTAssertTrue(event.deliveryStanding.isObservationOnly)
        XCTAssertNil(event.deliveryStanding.heldBack)
        XCTAssertFalse(event.wasSent)
    }

    func testAFailureOnOneChannelAndASuppressionOnAnotherShowBoth() {
        // The ledger keeps one row per channel and collapses a same-channel failure-plus-mute to the
        // failure, so in production this shape means two different channels. The card must not drop
        // either half: the one that failed, and the one a rule kept quiet.
        let event = delivering([
            (.macOS, .failed(message: "the notification centre refused the request")),
            (.sound, .suppressed(.focusMute))
        ])
        XCTAssertEqual(event.deliveryStanding.failed.map(\.channel), [.macOS])
        XCTAssertEqual(event.deliveryStanding.heldBack, .focusMute)
        XCTAssertFalse(event.deliveryStanding.isObservationOnly)
        XCTAssertFalse(event.wasSent)
    }

    // MARK: - Filters

    func testBotsAndSelfAreHiddenByDefaultAndKeptOnRequest() {
        let events = [event("bot", at: at(0), isBot: true), event("me", reason: .mention, at: at(5), isSelf: true)]
        let hidden = NotificationTimelineBuilder.build(events: events)
        XCTAssertTrue(hidden.notified.isEmpty)
        XCTAssertTrue(hidden.allEvents.isEmpty)

        let shown = NotificationTimelineBuilder.build(
            events: events,
            options: NotificationTimelineOptions(hideBots: false, hideSelf: false)
        )
        XCTAssertEqual(shown.notified.count, 2)
    }

    // MARK: - Retention

    func testTheRingKeepsTheNewestTwoHundred() {
        let events = (0..<260).map { index in
            event("e\(index)", at: t0.addingTimeInterval(Double(index)))
        }
        let trimmed = NotificationTimelineBuilder.trimmed(events, now: t0.addingTimeInterval(300))
        XCTAssertEqual(trimmed.count, 200)
        XCTAssertEqual(trimmed.first?.id, "e60")
        XCTAssertEqual(trimmed.last?.id, "e259")
    }

    func testEventsOlderThanSevenDaysAreDropped() {
        let old = event("old", at: t0)
        let fresh = event("fresh", reason: .mention, at: t0.addingTimeInterval(8 * 24 * 3600))
        let trimmed = NotificationTimelineBuilder.trimmed(
            [old, fresh],
            now: t0.addingTimeInterval(8 * 24 * 3600)
        )
        XCTAssertEqual(trimmed.map(\.id), ["fresh"])
    }

    // MARK: - Ledger

    func testASecondChannelUpdatesTheSameRecord() {
        var ledger = NotificationEventLedger()
        var first = event("a", at: at(0))
        first.deliveries = [NotificationDeliveryRecord(channel: .macOS, outcome: .sent(receipt: "m"))]
        ledger.record(first, now: at(0))

        var second = first
        second.deliveries = [NotificationDeliveryRecord(channel: .slack, outcome: .sent(receipt: "s"))]
        ledger.record(second, now: at(1))

        XCTAssertEqual(ledger.events.count, 1)
        XCTAssertEqual(Set(ledger.events[0].deliveries.map(\.channel)), [.macOS, .slack])
    }

    func testTwoEventsInTheSameSecondStayTwoRecords() {
        var ledger = NotificationEventLedger()
        ledger.record(event("comment-1", reason: .mention, at: at(0)), now: at(0))
        ledger.record(event("comment-2", reason: .mention, at: at(0)), now: at(0))
        XCTAssertEqual(ledger.events.count, 2, "the id, not the timestamp, is the identity")
    }

    func testReRecordingTheSameEventDoesNotDuplicateIt() {
        var ledger = NotificationEventLedger()
        let once = event("a", at: at(0))
        ledger.record(once, now: at(0))
        ledger.record(once, now: at(0))
        XCTAssertEqual(ledger.events.count, 1)
    }

    /// A channel that already delivered is evidence; a later focus-mute or mute-PR pass on the same
    /// channel must not erase it, or the card silently leaves Notified.
    func testASentReceiptSurvivesALaterSuppression() {
        var ledger = NotificationEventLedger()
        ledger.record(event("a", at: at(0), sent: true), now: at(0))
        ledger.record(event("a", at: at(100), sent: false, suppression: .mutePR), now: at(100))

        XCTAssertEqual(ledger.events.count, 1)
        XCTAssertTrue(ledger.events[0].deliveries.contains { $0.outcome.isSent }, "sent is not downgraded to suppressed")
        XCTAssertEqual(ledger.timeline().notified.count, 1, "the card stays in Notified")
    }

    /// A recorded failure is evidence the send was attempted, so a later focus-mute or mute-PR pass on
    /// the same channel must not erase it and turn the row into a mere suppression. A successful retry
    /// still upgrades it in place.
    func testAFailedReceiptSurvivesALaterSuppressionAndASentRetryUpgradesIt() {
        var ledger = NotificationEventLedger()
        ledger.record(event("a", at: at(0), sent: false, failed: true), now: at(0))
        ledger.record(event("a", at: at(100), sent: false, suppression: .focusMute), now: at(100))

        XCTAssertEqual(ledger.events.count, 1)
        XCTAssertTrue(ledger.events[0].deliveries.contains { if case .failed = $0.outcome { return true }; return false },
                      "a suppression does not erase a recorded failure")
        XCTAssertFalse(ledger.events[0].wasSent, "a failure is never Notified")

        ledger.record(event("a", at: at(200), sent: true), now: at(200))
        XCTAssertTrue(ledger.events[0].wasSent, "a later real receipt upgrades the failure in place")
        XCTAssertEqual(ledger.events[0].deliveries.count, 1)
    }

    /// The reverse order still upgrades: a suppression recorded first is replaced when the same
    /// source is actually sent.
    func testASuppressionThenSentUpgradesToNotified() {
        var ledger = NotificationEventLedger()
        ledger.record(event("a", at: at(0), sent: false, suppression: .focusMute), now: at(0))
        XCTAssertTrue(ledger.timeline().notified.isEmpty, "a suppressed-only record is not notified")

        ledger.record(event("a", at: at(10), sent: true), now: at(10))
        XCTAssertTrue(ledger.events[0].deliveries.contains { $0.outcome.isSent })
        XCTAssertEqual(ledger.timeline().notified.count, 1)
    }

    /// Notified's time is when the person was actually told. A record intercepted first and delivered
    /// later must show the delivery moment; a second channel or a later suppression leaves it alone.
    func testTheFirstRealDeliverySetsTheNotifiedTime() {
        var ledger = NotificationEventLedger()
        ledger.record(event("a", at: at(0), sent: false, suppression: .focusMute), now: at(0))
        ledger.record(event("a", at: at(300), sent: true), now: at(300))

        XCTAssertEqual(ledger.events[0].triggeredAt, at(300), "an interception is not a notification")
        XCTAssertEqual(ledger.timeline().notified.first?.triggeredAt, at(300))

        // A later channel, then a later suppression: the confirmed moment stays.
        ledger.record(event("a", at: at(400), sent: true), now: at(400))
        ledger.record(event("a", at: at(500), sent: false, suppression: .mutePR), now: at(500))
        XCTAssertEqual(ledger.events[0].triggeredAt, at(300))
        XCTAssertEqual(ledger.timeline().notified.first?.triggeredAt, at(300))
    }

    /// A freshly recorded event defaults to `.active`; that default must never reopen a row an earlier
    /// cache fact already resolved. A concrete resolution still overrides, and the next pass re-judges.
    func testAnActiveRecordDoesNotClobberAnExistingResolution() {
        var ledger = NotificationEventLedger()
        ledger.record(event("a", at: at(0), sent: true, resolution: .resolved(.merged)), now: at(0))
        ledger.record(event("a", at: at(1), sent: true, resolution: .active), now: at(1))
        XCTAssertEqual(ledger.events[0].resolution, .resolved(.merged), "active does not reopen a resolved row")

        ledger.record(event("b", at: at(0), sent: true, resolution: .active), now: at(0))
        ledger.record(event("b", at: at(1), sent: true, resolution: .resolved(.merged)), now: at(1))
        XCTAssertEqual(ledger.events[1].resolution, .resolved(.merged), "a concrete resolution overrides")
    }

    func testACardIsReadOnlyWhenEveryEventBehindItIs() {
        let older = event("a", at: at(0))
        let newer = event("b", at: at(60))
        let unread = NotificationTimelineBuilder.build(events: [older, newer])
        XCTAssertFalse(unread.notified[0].isRead)

        var ledger = NotificationEventLedger(events: [older, newer])
        ledger.markRead(ids: ["a"], at: at(120))
        XCTAssertFalse(ledger.timeline().notified[0].isRead, "one unread detail keeps the card unread")

        ledger.markRead(ids: ["b"], at: at(180))
        XCTAssertTrue(ledger.timeline().notified[0].isRead)
    }

    func testMarkingAnUnknownIdDoesNothing() {
        var ledger = NotificationEventLedger(events: [event("a", at: at(0))])
        XCTAssertFalse(ledger.markRead(ids: ["gone"], at: at(60)))
        XCTAssertEqual(ledger.events.count, 1)
    }

    // MARK: - Stable card identity (Activity Center anchor)

    func testCardsAcrossTwoWindowsGetDistinctStableIDs() {
        // The same action item keeps firing. Inside the merge window it is one card; a gap wider than
        // the window opens a second. Both cards previously anchored on the reminder that produced
        // them, so a click on either resolved to the same target. Each card must now own its id.
        let timeline = NotificationTimelineBuilder.build(events: [
            event("a", at: at(0)),
            event("b", at: at(300)),
            // 1300 − 300 = 1000s > the 900s window, so c opens a second card; a and b stay together.
            event("c", at: at(1300))
        ])
        XCTAssertEqual(timeline.notified.count, 2)
        XCTAssertEqual(timeline.notified.map(\.id), ["c", "a"],
                       "c is the later single-event card; the earlier card anchors on its oldest event a")
        XCTAssertEqual(Set(timeline.notified.map(\.id)).count, 2, "the two cards must not share an anchor")
    }

    func testACardsIDDoesNotChangeAsANewEventJoinsItsWindow() {
        // The anchor is the group's oldest event, so an event arriving inside the window grows the
        // card without moving the id a digest click or scroll target is holding.
        let before = event("b", at: at(300))
        let first = NotificationTimelineBuilder.build(events: [event("a", at: at(0)), before])
        XCTAssertEqual(first.notified[0].id, "a")

        let later = event("c", at: at(600))
        let grown = NotificationTimelineBuilder.build(events: [event("a", at: at(0)), before, later])
        XCTAssertEqual(grown.notified.count, 1)
        XCTAssertEqual(grown.notified[0].id, "a", "the anchor stays with the first event of the window")
        XCTAssertEqual(Set(grown.notified[0].eventIDs), ["a", "b", "c"],
                       "every delivered event behind the card stays reachable for the digest to map")
    }

    // MARK: - Facts from the monitor's committed cache

    private func monitoredPR(
        header: MonitorHeaderSnapshot? = nil,
        ci: CheckpointCI? = nil
    ) -> MonitoredPR {
        var pr = MonitoredPR(
            prNodeID: "PR_42",
            reference: PullRequestReference(owner: "SampleOrg", repo: "sample-dashboard", number: 42),
            origins: [.authored],
            lifecycle: .open,
            title: "Fix it",
            headOID: "sha1",
            discoveredAt: t0,
            lastObservedAt: t0
        )
        if let header {
            pr.setCheckpoint(MonitorSourceCheckpoint(header: header), for: .header)
        }
        if let ci {
            pr.setCheckpoint(MonitorSourceCheckpoint(ci: ci), for: .ci)
        }
        return pr
    }

    private func header(
        state: PRState,
        reviewDecision: String? = nil
    ) -> MonitorHeaderSnapshot {
        MonitorHeaderSnapshot(
            state: state,
            isDraft: false,
            title: "Fix it",
            url: URL(string: "https://github.com/SampleOrg/sample-dashboard/pull/42"),
            headOID: "sha1",
            baseRefName: "main",
            headRefName: "fix",
            updatedAt: t0,
            reviewDecision: reviewDecision
        )
    }

    private func check(
        _ id: String,
        status: String = "COMPLETED",
        conclusion: String? = "SUCCESS"
    ) -> CheckpointCheck {
        CheckpointCheck(id: id, origin: .checkRun, name: id, status: status, conclusion: conclusion)
    }

    func testFactsComeFromTheCommittedHeaderAndCIAnswers() throws {
        let pr = monitoredPR(
            header: header(state: .merged, reviewDecision: "APPROVED"),
            ci: CheckpointCI(headOID: "sha1", checks: [check("build")])
        )

        let facts = try XCTUnwrap(NotificationCacheFactsBuilder.facts(for: pr, capture: nil))
        XCTAssertEqual(facts.merged, true)
        XCTAssertEqual(facts.closed, false, "a complete header says which terminal state it is not")
        XCTAssertEqual(facts.approved, true)
        XCTAssertEqual(facts.ciPassed, true)
    }

    func testAMissingHeaderLeavesMergeApprovalAndCloseUnanswered() throws {
        let pr = monitoredPR(ci: CheckpointCI(headOID: "sha1", checks: [check("build", conclusion: "FAILURE")]))

        let facts = try XCTUnwrap(NotificationCacheFactsBuilder.facts(for: pr, capture: nil))
        XCTAssertNil(facts.merged)
        XCTAssertNil(facts.closed)
        XCTAssertNil(facts.approved)
        XCTAssertEqual(facts.ciPassed, false, "a definite failure is an answer even mid-run")
    }

    func testAPendingOrUnreadableCIAnswerIsUnknownRatherThanGreenOrRed() {
        let pending = monitoredPR(ci: CheckpointCI(headOID: "sha1", checks: [check("build", status: "IN_PROGRESS")]))
        XCTAssertNil(NotificationCacheFactsBuilder.facts(for: pending, capture: nil)?.ciPassed)

        let unreadable = monitoredPR(ci: CheckpointCI(headOID: "sha1", checks: [check("build", conclusion: "MYSTERY")]))
        XCTAssertNil(NotificationCacheFactsBuilder.facts(for: unreadable, capture: nil)?.ciPassed)
    }

    func testCIResolutionRequiresEvidenceForTheCurrentHead() throws {
        let oldCheckpoint = monitoredPR(ci: CheckpointCI(headOID: "old-head", checks: [check("build")]))
        var newRevision = oldCheckpoint
        newRevision.headOID = "new-head"
        XCTAssertNil(NotificationCacheFactsBuilder.facts(for: newRevision, capture: nil)?.ciPassed)

        let sameHeadCheckpoint = monitoredPR(ci: CheckpointCI(headOID: "sha1", checks: [check("build")]))
        let pendingCapture = MonitorCICapture(
            prNodeID: "PR_42",
            headOID: "sha1",
            rollupState: "PENDING",
            checks: [],
            evaluationChecks: []
        )
        XCTAssertNil(
            NotificationCacheFactsBuilder.facts(for: sameHeadCheckpoint, capture: pendingCapture)?.ciPassed,
            "a complete pending capture must not borrow an older successful checkpoint"
        )
    }

    func testAnIncompleteCaptureFallsBackToTheLastCompleteCheckpoint() throws {
        let pr = monitoredPR(ci: CheckpointCI(headOID: "sha1", checks: [check("build", conclusion: "FAILURE")]))
        let capture = MonitorCICapture(
            prNodeID: "PR_42",
            headOID: "sha1",
            rollupState: "SUCCESS",
            checks: [],
            evaluationChecks: [],
            incompleteReason: MonitorIncompleteReason(kind: .rateLimited, statusCode: 429, detail: nil)
        )

        let facts = try XCTUnwrap(NotificationCacheFactsBuilder.facts(for: pr, capture: capture))
        XCTAssertEqual(facts.ciPassed, false, "an untrusted capture proves nothing; the checkpoint still answers")
    }

    func testAPullRequestWithNoCommittedAnswersIsAbsentFromTheFacts() {
        let pr = monitoredPR()
        XCTAssertNil(NotificationCacheFactsBuilder.facts(for: pr, capture: nil))

        let facts = NotificationCacheFactsBuilder.facts(prs: [pr])
        XCTAssertTrue(facts.isEmpty, "silence is not evidence, so it must not appear as an entry")
    }

    func testFactsAreKeyedByTheLedgersLowercasedIdentity() {
        let pr = monitoredPR(header: header(state: .merged))
        let facts = NotificationCacheFactsBuilder.facts(prs: [pr])

        XCTAssertEqual(Array(facts.keys), ["sampleorg/sample-dashboard#42"])
    }

}
