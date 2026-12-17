import XCTest
@testable import PRDashboard

/// End-to-end monitor behavior with a fake acquisition source and fake channels:
/// silent baseline, no duplicate events, source sequences, relevance, action items,
/// digest windowing and per-channel receipts.
@MainActor
final class PRActivityMonitorTests: XCTestCase {
    private var directory: URL!
    private var now = Date(timeIntervalSince1970: 1_700_000_000)
    private let viewer = MonitorViewerIdentity(nodeID: "U_VIEWER", login: "octocat", databaseID: 42)
    private let reference = PullRequestReference(owner: "owner", repo: "repo", number: 42)

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ghpr-monitor-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    // MARK: - Harness

    private func makeMonitor(
        configuration: Configuration = .default,
        store: PRActivityStore? = nil,
        acquisition: FakeMonitorAcquisition? = nil,
        channels: [PRActivityDigestChannel] = [],
        isMuted: @escaping (PullRequestReference) -> Bool = { _ in false },
        notificationMode: @escaping () -> NotificationMode = { .normal }
    ) -> (PRActivityMonitor, FakeMonitorAcquisition) {
        let fake = acquisition ?? FakeMonitorAcquisition(viewer: viewer)
        let monitor = PRActivityMonitor(
            store: store ?? PRActivityStore(directoryURL: directory),
            configuration: configuration,
            clock: { [weak self] in self?.now ?? Date() },
            isMuted: isMuted
        )
        monitor.setAcquisition(fake)
        monitor.setChannels(channels)
        monitor.setNotificationModeProvider(notificationMode)
        monitor.setViewerForTesting(viewer)
        return (monitor, fake)
    }

    private func observation(
        source: MonitorSourceKind,
        payload: MonitorSourcePayload,
        prNodeID: String = "PR_42"
    ) -> MonitorSourceObservation {
        MonitorSourceObservation(
            source: source,
            isComplete: true,
            incompleteReason: nil,
            payload: payload,
            observedAt: now
        )
    }

    private func header(headOID: String = "sha1", state: PRState = .open, title: String = "Add feature") -> MonitorSourcePayload {
        MonitorSourcePayload(header: MonitorHeaderSnapshot(
            state: state,
            isDraft: false,
            title: title,
            url: URL(string: "https://github.com/owner/repo/pull/42"),
            headOID: headOID,
            baseRefName: "main",
            headRefName: "feature",
            updatedAt: now,
            isArchived: false
        ))
    }

    private func review(id: String = "R_1", state: String = "CHANGES_REQUESTED", author: String = "alice", authorNodeID: String = "U_ALICE", commit: String = "sha1") -> MonitorReview {
        MonitorReview(
            id: id,
            author: author,
            authorNodeID: authorNodeID,
            state: state,
            body: "please fix",
            url: URL(string: "https://github.com/owner/repo/pull/42#pullrequestreview-\(id)"),
            submittedAt: now,
            commitOID: commit
        )
    }

    private func thread(id: String = "T_1", resolved: Bool = false, comments: [MonitorThreadComment]) -> MonitorReviewThread {
        MonitorReviewThread(id: id, isResolved: resolved, isOutdated: false, path: "a.swift", line: 3, comments: comments)
    }

    private func comment(id: String, author: String = "alice", authorNodeID: String = "U_ALICE", replyTo: String? = nil, body: String = "text") -> MonitorThreadComment {
        MonitorThreadComment(
            id: id,
            reviewID: "R_1",
            author: author,
            authorNodeID: authorNodeID,
            body: body,
            url: URL(string: "https://github.com/owner/repo/pull/42#discussion_r\(id)"),
            createdAt: now,
            lastEditedAt: nil,
            replyToID: replyTo,
            path: "a.swift",
            line: 3
        )
    }

    private func conversationComment(id: String, body: String = "hello", author: String = "alice", authored: Date? = nil) -> MonitorConversationComment {
        MonitorConversationComment(
            id: id,
            author: author,
            authorNodeID: "U_ALICE",
            body: body,
            url: URL(string: "https://github.com/owner/repo/pull/42#issuecomment-\(id)"),
            createdAt: authored ?? now,
            lastEditedAt: nil
        )
    }

    private func setObservation(_ fake: FakeMonitorAcquisition, _ observations: [MonitorSourceObservation]) {
        fake.observationOutcome = MonitorSnapshotOutcome(
            observations: [
                MonitorPRObservation(
                    prNodeID: "PR_42",
                    reference: reference,
                    observations: observations,
                    capturedHeadOID: "sha1",
                    capturedAt: now
                )
            ],
            deferralReason: nil
        )
    }

    private func discoveredPR(_ fake: FakeMonitorAcquisition, origins: Set<MonitorOrigin> = [.authored]) {
        fake.discoveryOutcome = MonitorDiscoveryOutcome(
            discovered: [
                MonitorDiscoveryOutcome.DiscoveredReference(
                    prNodeID: "PR_42",
                    reference: reference,
                    title: "Add feature",
                    url: URL(string: "https://github.com/owner/repo/pull/42"),
                    lifecycle: .open,
                    headOID: "sha1",
                    updatedAt: now,
                    origins: origins
                )
            ],
            coverage: MonitorDiscoveryCoverage(queries: [], attemptedAt: now)
        )
    }

    // MARK: - Baseline and idempotency

    func testFirstCompleteObservationEstablishesBaselineWithoutEvents() async {
        let (monitor, fake) = makeMonitor()
        discoveredPR(fake)
        setObservation(fake, [
            observation(source: .header, payload: header()),
            observation(source: .reviews, payload: MonitorSourcePayload(reviews: [review()])),
            observation(source: .reviewThreads, payload: MonitorSourcePayload(reviewThreads: [thread(comments: [comment(id: "C_1")])])),
        ])

        await monitor.runPassForTesting()

        let state = try? XCTUnwrap(monitor.currentStateForTesting())
        XCTAssertEqual(state?.events.count, 0, "The first observation must record a baseline instead of replaying history")
        XCTAssertEqual(state?.monitoredPRs.count, 1)
        XCTAssertFalse(state?.monitoredPRs.first?.isExplicitlyTracked ?? true)
        XCTAssertEqual(monitor.snapshot.actionItems.count, 0)
    }

    func testRepeatedIdenticalObservationProducesNoDuplicateEvents() async {
        let (monitor, fake) = makeMonitor()
        discoveredPR(fake)
        let baseline: [MonitorSourceObservation] = [
            observation(source: .header, payload: header()),
            observation(source: .reviews, payload: MonitorSourcePayload(reviews: [review()])),
        ]
        setObservation(fake, baseline)
        await monitor.runPassForTesting()
        setObservation(fake, baseline)
        await monitor.runPassForTesting()

        XCTAssertEqual(monitor.currentStateForTesting()?.events.count, 0, "An unchanged snapshot must not create events")
        XCTAssertEqual(monitor.currentStateForTesting()?.monitoredPRs.first?.sequence(for: .reviews), 0)
    }

    // MARK: - Event derivation

    func testNewReviewRequestsChangesAndBecomesAnActionItem() async {
        let (monitor, fake) = makeMonitor()
        discoveredPR(fake)
        // Production always reads every source on the first pass, so the baseline
        // covers all of them.
        setObservation(fake, [
            observation(source: .header, payload: header()),
            observation(source: .reviews, payload: MonitorSourcePayload(reviews: [])),
            observation(source: .conversationComments, payload: MonitorSourcePayload(conversationComments: [])),
            observation(source: .reviewThreads, payload: MonitorSourcePayload(reviewThreads: [])),
        ])
        await monitor.runPassForTesting()

        setObservation(fake, [
            observation(source: .header, payload: header()),
            observation(source: .reviews, payload: MonitorSourcePayload(reviews: [review()])),
        ])
        await monitor.runPassForTesting()

        let state = try? XCTUnwrap(monitor.currentStateForTesting())
        XCTAssertEqual(state?.events.count, 1, "A first-time review must produce exactly one event")
        XCTAssertEqual(state?.events.first?.kind, .reviewSubmitted)
        XCTAssertEqual(state?.monitoredPRs.first?.sequence(for: .reviews), 1)

        let item = try? XCTUnwrap(state?.actionItems.first)
        XCTAssertEqual(item?.reasons, [.authoredPRReviewFeedback])
        XCTAssertEqual(item?.actionKinds, [.reviewFeedback])
        XCTAssertEqual(item?.state, .open)
    }

    func testThreadResolveReopenResolveProducesThreeDistinctEvents() async {
        let (monitor, fake) = makeMonitor()
        discoveredPR(fake)
        let openThread = thread(resolved: false, comments: [comment(id: "C_1")])
        setObservation(fake, [
            observation(source: .header, payload: header()),
            observation(source: .reviewThreads, payload: MonitorSourcePayload(reviewThreads: [openThread])),
        ])
        await monitor.runPassForTesting()

        for resolved in [true, false, true] {
            setObservation(fake, [
                observation(source: .header, payload: header()),
                observation(source: .reviewThreads, payload: MonitorSourcePayload(reviewThreads: [thread(resolved: resolved, comments: [comment(id: "C_1")])])),
            ])
            await monitor.runPassForTesting()
        }

        let events = monitor.currentStateForTesting()?.events.filter { $0.kind == .threadResolved } ?? []
        XCTAssertEqual(events.count, 2, "Two resolves separated by a reopen are two changes")
        XCTAssertEqual(Set(events.map(\.id)).count, 2, "Each resolve needs its own stable event identity")
        let reopens = monitor.currentStateForTesting()?.events.filter { $0.kind == .threadReopened } ?? []
        XCTAssertEqual(reopens.count, 1)
    }

    func testThreadReplyAndEditedCommentAreDetectedWithoutTouchingCounts() async {
        let (monitor, fake) = makeMonitor()
        discoveredPR(fake, origins: [.reviewed])
        setObservation(fake, [
            observation(source: .header, payload: header()),
            observation(source: .conversationComments, payload: MonitorSourcePayload(conversationComments: [conversationComment(id: "IC_1")])),
            observation(source: .reviewThreads, payload: MonitorSourcePayload(reviewThreads: [thread(comments: [comment(id: "C_1")])])),
        ])
        await monitor.runPassForTesting()

        var edited = conversationComment(id: "IC_1")
        edited.lastEditedAt = now.addingTimeInterval(120)
        setObservation(fake, [
            observation(source: .header, payload: header()),
            observation(source: .conversationComments, payload: MonitorSourcePayload(conversationComments: [edited, conversationComment(id: "IC_2", body: "another")])),
            observation(source: .reviewThreads, payload: MonitorSourcePayload(reviewThreads: [thread(comments: [comment(id: "C_1"), comment(id: "C_2", replyTo: "C_1")])])),
        ])
        await monitor.runPassForTesting()

        let kinds = Set((monitor.currentStateForTesting()?.events ?? []).map(\.kind))
        XCTAssertTrue(kinds.contains(.conversationCommentEdited), "An early comment edit must be detected even when the comment count is unchanged")
        XCTAssertTrue(kinds.contains(.conversationCommentAdded))
        XCTAssertTrue(kinds.contains(.threadReplyAdded), "A reply appended to an existing thread must be detected")
    }

    func testPendingReviewIsNeverStoredAsSubmitted() async {
        let (monitor, fake) = makeMonitor()
        discoveredPR(fake)
        setObservation(fake, [observation(source: .header, payload: header())])
        await monitor.runPassForTesting()

        setObservation(fake, [
            observation(source: .header, payload: header()),
            observation(source: .reviews, payload: MonitorSourcePayload(reviews: [review(state: "PENDING")])),
        ])
        await monitor.runPassForTesting()

        XCTAssertEqual(monitor.currentStateForTesting()?.events.count, 0, "A pending review is not a submitted review")
        XCTAssertEqual(monitor.currentStateForTesting()?.monitoredPRs.first?.checkpoint(for: .reviews)?.reviews?.count, 0)
    }

    func testIncompleteSourceKeepsPreviousCheckpointAndReportsReason() async {
        let (monitor, fake) = makeMonitor()
        discoveredPR(fake)
        setObservation(fake, [
            observation(source: .header, payload: header()),
            observation(source: .reviews, payload: MonitorSourcePayload(reviews: [review()])),
        ])
        await monitor.runPassForTesting()

        setObservation(fake, [
            observation(source: .header, payload: header()),
            MonitorSourceObservation(
                source: .reviews,
                isComplete: false,
                incompleteReason: MonitorIncompleteReason(kind: .repeatedCursor, statusCode: nil, detail: "cursor repeated"),
                payload: nil,
                observedAt: now
            ),
        ])
        await monitor.runPassForTesting()

        let pr = monitor.currentStateForTesting()?.monitoredPRs.first
        XCTAssertEqual(pr?.unhealthyReason(for: .reviews)?.kind, .repeatedCursor)
        XCTAssertEqual(pr?.checkpoint(for: .reviews)?.reviews?.count, 1, "An incomplete read must not replace the checkpoint")
        XCTAssertEqual(pr?.sequence(for: .reviews), 0, "An incomplete read must not advance the source sequence")
        XCTAssertEqual(monitor.currentStateForTesting()?.events.count, 0)
    }

    func testPushedCommitAfterReviewNeedsRereviewAndNotAfterReviewingIt() async {
        let (monitor, fake) = makeMonitor()
        discoveredPR(fake, origins: [.reviewed])
        setObservation(fake, [
            observation(source: .header, payload: header()),
            observation(source: .reviews, payload: MonitorSourcePayload(reviews: [
                review(id: "R_MINE", state: "APPROVED", author: "octocat", authorNodeID: "U_VIEWER", commit: "sha1")
            ])),
        ])
        await monitor.runPassForTesting()

        setObservation(fake, [
            observation(source: .header, payload: header(headOID: "sha2")),
            observation(source: .reviews, payload: MonitorSourcePayload(reviews: [
                review(id: "R_MINE", state: "APPROVED", author: "octocat", authorNodeID: "U_VIEWER", commit: "sha1")
            ])),
        ])
        await monitor.runPassForTesting()

        XCTAssertEqual(
            monitor.currentStateForTesting()?.actionItems.first?.reasons,
            [.myReviewNeedsRereview],
            "Pushing a new revision after the viewer's review needs a re-review"
        )

        // Reviewing the new head retires the item on the next head comparison.
        setObservation(fake, [
            observation(source: .header, payload: header(headOID: "sha2")),
            observation(source: .reviews, payload: MonitorSourcePayload(reviews: [
                review(id: "R_MINE", state: "APPROVED", author: "octocat", authorNodeID: "U_VIEWER", commit: "sha1"),
                review(id: "R_MINE_2", state: "APPROVED", author: "octocat", authorNodeID: "U_VIEWER", commit: "sha2"),
            ])),
        ])
        await monitor.runPassForTesting()

        let events = monitor.currentStateForTesting()?.events ?? []
        let rereviewEvents = events.filter { $0.kind == .pushedNewCommit }
        XCTAssertEqual(rereviewEvents.count, 1, "The stored commit already covers the new head")
    }

    func testDismissedViewerReviewIsActionable() async {
        let (monitor, fake) = makeMonitor()
        discoveredPR(fake, origins: [.reviewed])
        setObservation(fake, [
            observation(source: .header, payload: header()),
            observation(source: .reviews, payload: MonitorSourcePayload(reviews: [
                review(id: "R_MINE", state: "APPROVED", author: "octocat", authorNodeID: "U_VIEWER")
            ])),
        ])
        await monitor.runPassForTesting()

        setObservation(fake, [
            observation(source: .header, payload: header()),
            observation(source: .reviews, payload: MonitorSourcePayload(reviews: [
                review(id: "R_MINE", state: "DISMISSED", author: "octocat", authorNodeID: "U_VIEWER")
            ])),
        ])
        await monitor.runPassForTesting()

        let item = monitor.currentStateForTesting()?.actionItems.first
        XCTAssertEqual(item?.reasons, [.myApprovalDismissed])
        XCTAssertEqual(item?.actionKinds, [.reReview])
    }

    func testViewerActionsAndBotChatterDoNotCreateActionItems() async {
        let (monitor, fake) = makeMonitor()
        discoveredPR(fake)
        setObservation(fake, [
            observation(source: .header, payload: header()),
            observation(source: .conversationComments, payload: MonitorSourcePayload(conversationComments: [])),
            observation(source: .reviews, payload: MonitorSourcePayload(reviews: [])),
        ])
        await monitor.runPassForTesting()

        setObservation(fake, [
            observation(source: .header, payload: header()),
            observation(source: .conversationComments, payload: MonitorSourcePayload(conversationComments: [
                MonitorConversationComment(
                    id: "IC_SELF",
                    author: "octocat",
                    authorNodeID: "U_VIEWER",
                    body: "note to self",
                    url: nil,
                    createdAt: now,
                    lastEditedAt: nil
                ),
                MonitorConversationComment(
                    id: "IC_BOT",
                    author: "dependabot[bot]",
                    authorNodeID: "U_BOT",
                    body: "bumped deps",
                    url: nil,
                    createdAt: now,
                    lastEditedAt: nil
                ),
            ])),
            observation(source: .reviews, payload: MonitorSourcePayload(reviews: [
                review(id: "R_BOT", state: "COMMENTED", author: "codex[bot]", authorNodeID: "U_AGENT")
            ])),
        ])
        await monitor.runPassForTesting()

        let state = monitor.currentStateForTesting()
        XCTAssertEqual(state?.events.count, 3, "History still records the raw activity")
        XCTAssertEqual(state?.actionItems.count, 0, "Neither the viewer's own comment nor bot chatter is actionable")
    }

    func testDirectMentionFromBotStillBecomesAnActionItem() async {
        let (monitor, fake) = makeMonitor()
        discoveredPR(fake, origins: [.reviewed])
        setObservation(fake, [
            observation(source: .header, payload: header()),
            observation(source: .conversationComments, payload: MonitorSourcePayload(conversationComments: [])),
        ])
        await monitor.runPassForTesting()

        setObservation(fake, [
            observation(source: .header, payload: header()),
            observation(source: .conversationComments, payload: MonitorSourcePayload(conversationComments: [
                MonitorConversationComment(
                    id: "IC_MENTION",
                    author: "review-bot[bot]",
                    authorNodeID: "U_BOT",
                    body: "@octocat please confirm the rollout plan",
                    url: nil,
                    createdAt: now,
                    lastEditedAt: nil
                )
            ])),
        ])
        await monitor.runPassForTesting()

        XCTAssertEqual(
            monitor.currentStateForTesting()?.actionItems.first?.reasons,
            [.authoredPRDirectMention],
            "An explicit request to the user must survive bot suppression"
        )
    }

    func testCIFailureOnCurrentHeadIsActionableAndOldHeadFailureIsIgnored() async {
        let (monitor, fake) = makeMonitor()
        discoveredPR(fake)
        setObservation(fake, [
            observation(source: .header, payload: header(headOID: "sha2")),
            observation(source: .ci, payload: MonitorSourcePayload(ci: MonitorCISnapshot(headOID: "sha1", checks: [
                check(id: "job-1", headOID: "sha1", conclusion: "FAILURE")
            ]))),
        ])
        await monitor.runPassForTesting()

        setObservation(fake, [
            observation(source: .header, payload: header(headOID: "sha2")),
            observation(source: .ci, payload: MonitorSourcePayload(ci: MonitorCISnapshot(headOID: "sha2", checks: [
                check(id: "job-1", headOID: "sha1", conclusion: "FAILURE"),
                check(id: "job-2", headOID: "sha2", conclusion: "FAILURE"),
            ]))),
        ])
        await monitor.runPassForTesting()

        let failures = (monitor.currentStateForTesting()?.events ?? []).filter { $0.kind == .ciCheckFailed }
        XCTAssertEqual(failures.count, 1, "A failure from a superseded head must not be reported")
        XCTAssertEqual(failures.first?.revision.headOID, "sha2")
        XCTAssertEqual(monitor.currentStateForTesting()?.actionItems.first?.reasons, [.authoredPRCIFailure])
    }

    func testCIRecoveryRetiresTheFailureItem() async {
        let (monitor, fake) = makeMonitor()
        discoveredPR(fake)
        // Baseline with a passing check, then a failure, then the recovery.
        setObservation(fake, [
            observation(source: .header, payload: header()),
            observation(source: .ci, payload: MonitorSourcePayload(ci: MonitorCISnapshot(headOID: "sha1", checks: [
                check(id: "job-1", headOID: "sha1", conclusion: "SUCCESS")
            ]))),
        ])
        await monitor.runPassForTesting()

        setObservation(fake, [
            observation(source: .header, payload: header()),
            observation(source: .ci, payload: MonitorSourcePayload(ci: MonitorCISnapshot(headOID: "sha1", checks: [
                check(id: "job-1", headOID: "sha1", conclusion: "FAILURE")
            ]))),
        ])
        await monitor.runPassForTesting()
        XCTAssertEqual(monitor.currentStateForTesting()?.actionItems.first?.reasons, [.authoredPRCIFailure])

        setObservation(fake, [
            observation(source: .header, payload: header()),
            observation(source: .ci, payload: MonitorSourcePayload(ci: MonitorCISnapshot(headOID: "sha1", checks: [
                check(id: "job-1", headOID: "sha1", conclusion: "SUCCESS")
            ]))),
        ])
        await monitor.runPassForTesting()

        let state = monitor.currentStateForTesting()
        XCTAssertEqual(state?.events.filter { $0.kind == .ciCheckRecovered }.count, 1)
        XCTAssertEqual(state?.actionItems.first?.state, .recovered)
        XCTAssertFalse(state?.actionItems.first?.isActionable(now: now) ?? true)
    }

    func testRecoveredCIFailureIsNotSentOnTheNextWindow() async {
        let channel = FakeDigestChannel(isAvailable: true, binding: [:], failure: SlackClientError.rateLimited(retryAfter: 30))
        let (monitor, fake) = makeMonitor(configuration: .default, channels: [channel])
        discoveredPR(fake)
        setObservation(fake, [
            observation(source: .header, payload: header()),
            observation(source: .ci, payload: MonitorSourcePayload(ci: MonitorCISnapshot(headOID: "sha1", checks: [
                check(id: "job-1", headOID: "sha1", conclusion: "SUCCESS")
            ]))),
        ])
        await monitor.runPassForTesting()
        setObservation(fake, [
            observation(source: .header, payload: header()),
            observation(source: .ci, payload: MonitorSourcePayload(ci: MonitorCISnapshot(headOID: "sha1", checks: [
                check(id: "job-1", headOID: "sha1", conclusion: "FAILURE")
            ]))),
        ])
        await monitor.runPassForTesting()

        monitor.runDigestForTesting()
        await waitForDelivery(channel)
        XCTAssertEqual(monitor.currentStateForTesting()?.digest.batches.first?.deliveries.first?.status, .failed)

        channel.failure = nil
        setObservation(fake, [
            observation(source: .header, payload: header()),
            observation(source: .ci, payload: MonitorSourcePayload(ci: MonitorCISnapshot(headOID: "sha1", checks: [
                check(id: "job-1", headOID: "sha1", conclusion: "SUCCESS")
            ]))),
        ])
        await monitor.runPassForTesting()
        now = now.addingTimeInterval(PRActivityMonitor.digestWindow + 60)
        let attempts = channel.attemptCount
        monitor.runDigestForTesting()
        try? await Task.sleep(nanoseconds: 200_000_000)

        XCTAssertEqual(channel.attemptCount, attempts, "A CI failure that later passed must not be sent")
        XCTAssertTrue(channel.deliveredBatches.isEmpty)
        XCTAssertEqual(monitor.currentStateForTesting()?.actionItems.first?.state, .recovered)
        XCTAssertEqual(
            monitor.currentStateForTesting()?.digest.batches.first?.deliveries.first?.status,
            .superseded
        )
    }

    func testSuccessfulRerunInvalidatesTheEarlierFailure() async {
        let (monitor, fake) = makeMonitor()
        discoveredPR(fake)
        setObservation(fake, [
            observation(source: .header, payload: header()),
            observation(source: .ci, payload: MonitorSourcePayload(ci: MonitorCISnapshot(headOID: "sha1", checks: []))),
        ])
        await monitor.runPassForTesting()
        setObservation(fake, [
            observation(source: .header, payload: header()),
            observation(source: .ci, payload: MonitorSourcePayload(ci: MonitorCISnapshot(headOID: "sha1", checks: [
                check(id: "job-1", headOID: "sha1", conclusion: "FAILURE")
            ]))),
        ])
        await monitor.runPassForTesting()
        XCTAssertEqual(monitor.currentStateForTesting()?.actionItems.first?.reasons, [.authoredPRCIFailure])

        setObservation(fake, [
            observation(source: .header, payload: header()),
            observation(source: .ci, payload: MonitorSourcePayload(ci: MonitorCISnapshot(headOID: "sha1", checks: [
                check(id: "job-2", headOID: "sha1", conclusion: "SUCCESS")
            ]))),
        ])
        await monitor.runPassForTesting()

        let item = monitor.currentStateForTesting()?.actionItems.first
        XCTAssertEqual(item?.state, .recovered, "A later successful attempt invalidates the earlier failure")
        XCTAssertFalse(item?.isActionable(now: now) ?? true)
    }

    func testOneJobPassingDoesNotInvalidateADifferentFailingJob() async {
        let (monitor, fake) = makeMonitor()
        discoveredPR(fake)
        setObservation(fake, [
            observation(source: .header, payload: header()),
            observation(source: .ci, payload: MonitorSourcePayload(ci: MonitorCISnapshot(headOID: "sha1", checks: []))),
        ])
        await monitor.runPassForTesting()
        setObservation(fake, [
            observation(source: .header, payload: header()),
            observation(source: .ci, payload: MonitorSourcePayload(ci: MonitorCISnapshot(headOID: "sha1", checks: [
                check(id: "job-build", headOID: "sha1", conclusion: "FAILURE", name: "build", runID: "run-build"),
                check(id: "job-lint", headOID: "sha1", conclusion: "FAILURE", name: "lint", runID: "run-lint"),
            ]))),
        ])
        await monitor.runPassForTesting()

        setObservation(fake, [
            observation(source: .header, payload: header()),
            observation(source: .ci, payload: MonitorSourcePayload(ci: MonitorCISnapshot(headOID: "sha1", checks: [
                check(id: "job-build", headOID: "sha1", conclusion: "SUCCESS", name: "build", runID: "run-build"),
                check(id: "job-lint", headOID: "sha1", conclusion: "FAILURE", name: "lint", runID: "run-lint"),
            ]))),
        ])
        await monitor.runPassForTesting()

        let item = monitor.currentStateForTesting()?.actionItems.first
        XCTAssertEqual(item?.state, .open, "A different job that is still failing stays a reminder")
        XCTAssertEqual(item?.pendingEventIDs.count, 1)
    }

    func testUnwatchedRepositoryIsNotMonitoredOrNotified() async {
        var configuration = Configuration.default
        configuration.repositories = ["owner/repo", "example-org/"]
        let channel = deliveredChannel()
        let (monitor, fake) = makeMonitor(configuration: configuration, channels: [channel])
        fake.discoveryOutcome = MonitorDiscoveryOutcome(
            discovered: [
                MonitorDiscoveryOutcome.DiscoveredReference(
                    prNodeID: "PR_42",
                    reference: reference,
                    title: "Add feature",
                    url: URL(string: "https://github.com/owner/repo/pull/42"),
                    lifecycle: .open,
                    headOID: "sha1",
                    updatedAt: now,
                    origins: [.authored]
                ),
                MonitorDiscoveryOutcome.DiscoveredReference(
                    prNodeID: "PR_WIN",
                    reference: PullRequestReference(owner: "xiaocang", repo: "easydict_win32", number: 234),
                    title: "Side project",
                    url: URL(string: "https://github.com/xiaocang/easydict_win32/pull/234"),
                    lifecycle: .open,
                    headOID: "sha1",
                    updatedAt: now,
                    origins: [.authored]
                )
            ],
            coverage: MonitorDiscoveryCoverage(queries: [], attemptedAt: now)
        )
        setObservation(fake, [observation(source: .header, payload: header())])
        await monitor.runPassForTesting()

        let repos = Set(monitor.currentStateForTesting()?.monitoredPRs.map(\.reference.repoFullName) ?? [])
        XCTAssertEqual(repos, ["owner/repo"], "An authored PR outside the PR list filter is not activity")
        XCTAssertFalse(configuration.isRepositoryNotified("xiaocang/easydict_win32"))
        XCTAssertTrue(configuration.isRepositoryNotified("example-org/example-repo"))
        XCTAssertTrue(configuration.collectsActivity(for: "xiaocang/easydict_win32", explicitlyTracked: true))
    }

    func testNarrowingRepositoryFilterCancelsAnUnsentDigestWithoutAnotherPass() async {
        let channel = deliveredChannel()
        let (monitor, _) = makeMonitor(configuration: .default, channels: [channel])
        let side = PullRequestReference(owner: "xiaocang", repo: "easydict_win32", number: 234)
        let event = PRActivityEvent(
            id: "event-side",
            identityKey: "review:R_side:COMMENTED",
            kind: .reviewSubmitted,
            prNodeID: "PR_WIN",
            reference: side,
            actor: "codex",
            actorNodeID: "U_CODEX",
            isFromViewer: false,
            subjectIsViewer: false,
            isBotActor: true,
            containsDirectMention: false,
            occurredAt: now,
            url: nil,
            revision: PRActivityRevision(headOID: "sha1", reviewID: "R_side"),
            sourceChangeSequence: 1
        )
        var state = PRActivityAccountState(
            account: MonitorAccountKey(endpoint: "", viewerNodeID: viewer.nodeID, login: viewer.login),
            updatedAt: now
        )
        state.events = [event]
        state.monitoredPRs = [
            MonitoredPR(
                prNodeID: "PR_WIN",
                reference: side,
                origins: [.authored],
                lifecycle: .open,
                title: "Side project",
                discoveredAt: now,
                lastObservedAt: now
            )
        ]
        state.actionItems = [
            PRActionItem(
                id: "item-side",
                prNodeID: "PR_WIN",
                reference: side,
                reasons: [.authoredPRReviewFeedback],
                actionKinds: [.reviewFeedback],
                eventIDs: [event.id],
                revision: event.revision,
                state: .open,
                createdAt: now,
                stateUpdatedAt: now,
                snoozedUntil: nil,
                coveredEventIDs: [],
                evidenceURLs: []
            )
        ]
        state.digest.batches = [
            DigestBatch(
                id: "digest-side",
                createdAt: now,
                entries: [],
                coveredEventIDs: [event.id],
                coveredActionItemIDs: ["item-side"],
                omittedEntryCount: 0,
                deliveries: [
                    DigestDelivery(
                        channel: .macOS,
                        status: .failed,
                        attemptedAt: now,
                        completedAt: now,
                        receipt: nil,
                        failureMessage: "rate limited",
                        targetWorkspace: nil,
                        targetUserID: nil
                    )
                ]
            )
        ]
        monitor.setStateForTesting(state, viewer: viewer)

        var narrowed = Configuration.default
        narrowed.repositories = ["example-org/other-repo"]
        monitor.applyConfiguration(narrowed)
        monitor.retryDigestBatch(id: "digest-side")
        try? await Task.sleep(nanoseconds: 200_000_000)

        XCTAssertTrue(channel.deliveredBatches.isEmpty, "Retrying after the filter changes must not send the excluded repository")
        XCTAssertEqual(channel.attemptCount, 0)
        XCTAssertEqual(
            monitor.currentStateForTesting()?.digest.batches.first?.deliveries.first?.status,
            .superseded
        )
    }

    func testHandledItemReopensOnlyForNewActivity() async {
        let (monitor, fake) = makeMonitor()
        discoveredPR(fake)
        setObservation(fake, [observation(source: .header, payload: header()), observation(source: .reviews, payload: MonitorSourcePayload(reviews: []))])
        await monitor.runPassForTesting()
        setObservation(fake, [
            observation(source: .header, payload: header()),
            observation(source: .reviews, payload: MonitorSourcePayload(reviews: [review(id: "R_1")])),
        ])
        await monitor.runPassForTesting()

        let item = try? XCTUnwrap(monitor.currentStateForTesting()?.actionItems.first)
        monitor.markHandled(itemID: item?.id ?? "")
        XCTAssertEqual(monitor.currentStateForTesting()?.actionItems.first?.state, .handled)

        // Repeating the same snapshot keeps it handled.
        setObservation(fake, [
            observation(source: .header, payload: header()),
            observation(source: .reviews, payload: MonitorSourcePayload(reviews: [review(id: "R_1")])),
        ])
        await monitor.runPassForTesting()
        XCTAssertEqual(monitor.currentStateForTesting()?.actionItems.first?.state, .handled)

        // A new review reopens it while the handled history stays recorded.
        setObservation(fake, [
            observation(source: .header, payload: header()),
            observation(source: .reviews, payload: MonitorSourcePayload(reviews: [review(id: "R_1"), review(id: "R_2", state: "COMMENTED")])),
        ])
        await monitor.runPassForTesting()

        let reopened = monitor.currentStateForTesting()?.actionItems.first
        XCTAssertEqual(reopened?.state, .open)
        XCTAssertFalse(reopened?.coveredEventIDs.isEmpty ?? true, "The handled version must stay recorded")
        XCTAssertEqual(reopened?.pendingEventIDs.count, 1)
    }

    func testMergedPRSupersedesOpenItems() async {
        let (monitor, fake) = makeMonitor()
        discoveredPR(fake)
        setObservation(fake, [observation(source: .header, payload: header()), observation(source: .reviews, payload: MonitorSourcePayload(reviews: []))])
        await monitor.runPassForTesting()
        setObservation(fake, [
            observation(source: .header, payload: header()),
            observation(source: .reviews, payload: MonitorSourcePayload(reviews: [review()])),
        ])
        await monitor.runPassForTesting()
        XCTAssertEqual(monitor.currentStateForTesting()?.actionItems.first?.state, .open)

        setObservation(fake, [
            observation(source: .header, payload: header(state: .merged)),
            observation(source: .reviews, payload: MonitorSourcePayload(reviews: [review()])),
        ])
        await monitor.runPassForTesting()

        XCTAssertEqual(monitor.currentStateForTesting()?.actionItems.first?.state, .superseded)
        XCTAssertEqual(monitor.snapshot.actionItems.first?.isActionable(now: now), false)
    }

    func testMergeKeepsItsOwnNotificationCandidate() async throws {
        let (monitor, fake) = makeMonitor()
        discoveredPR(fake)
        setObservation(fake, [observation(source: .header, payload: header())])
        await monitor.runPassForTesting()

        setObservation(fake, [observation(source: .header, payload: header(state: .merged))])
        await monitor.runPassForTesting()

        let candidate = monitor.snapshot.actionItems.first { $0.reasons.contains(.pullRequestMerged) }
        XCTAssertTrue(candidate?.isActionable(now: now) == true)
        let state = try XCTUnwrap(monitor.currentStateForTesting())
        XCTAssertNotNil(PRActivityEngine.makeDigest(state: state, configuration: .default, now: now, mutedNodeIDs: []))
        var excluded = Configuration.default
        excluded.notificationEventKinds = [PRActivityEventKind.reviewSubmitted.rawValue]
        XCTAssertNil(PRActivityEngine.makeDigest(state: state, configuration: excluded, now: now, mutedNodeIDs: []))
    }

    func testSubscriptionPersistsPreviouslyUndiscoveredPR() async throws {
        let config = Configuration.default
        let store = PRActivityStore(directoryURL: directory)
        let monitor = PRActivityMonitor(store: store, configuration: config)
        monitor.setPaused(true)
        let account = MonitorAccountKey(endpoint: "", viewerNodeID: viewer.nodeID, login: viewer.login)
        XCTAssertNil(monitor.snapshot.account, "Follow must work before the first observation")
        let reference = PullRequestReference(owner: "owner", repo: "unlisted", number: 7)
        let entry = MonitorDiscoveryOutcome.DiscoveredReference(
            prNodeID: "new-pr", reference: reference, title: "New PR", url: nil,
            lifecycle: .open, headOID: nil, updatedAt: now, origins: [.explicit]
        )
        try monitor.subscribe(entry, viewer: viewer)
        try monitor.subscribe(entry, viewer: viewer)
        XCTAssertTrue(monitor.snapshot.isPaused, "Saving a subscription must respect the observation pause")
        let (reloaded, _) = makeMonitor(configuration: config, store: store)
        XCTAssertTrue(reloaded.loadStateForTesting(account: account))
        let rows = try XCTUnwrap(reloaded.currentStateForTesting()?.monitoredPRs)
        XCTAssertEqual(rows.map(\.reference), [reference])
        XCTAssertTrue(rows.first?.isExplicitlyTracked == true)
    }

    func testFollowDuringFirstObservationSurvivesPassCompletion() async throws {
        let store = PRActivityStore(directoryURL: directory)
        let (monitor, fake) = makeMonitor(store: store)
        defer { monitor.stop() }
        discoveredPR(fake)
        let entry = try XCTUnwrap(fake.discoveryOutcome.discovered.first)
        let account = MonitorAccountKey(endpoint: "", viewerNodeID: viewer.nodeID, login: viewer.login)
        fake.onNextObservation = { [viewer] in
            XCTAssertEqual(monitor.snapshot.account, account, "The account must be published before observation finishes")
            do {
                try monitor.subscribe(entry, viewer: viewer)
            } catch {
                XCTFail("Follow during observation failed: \(error)")
            }
        }

        await monitor.runPassForTesting()

        let rows = try XCTUnwrap(store.load(account: account)).monitoredPRs
        XCTAssertEqual(rows.filter(\.isExplicitlyTracked).map(\.reference), [entry.reference],
                       "The older observation must not overwrite the explicit subscription on disk")
    }

    func testSubscriptionLinkValidation() {
        XCTAssertEqual(PullRequestReference.parseGitHubPRLink("https://github.com/Org/repo/pull/42/files#diff"),
                       PullRequestReference(owner: "Org", repo: "repo", number: 42))
        XCTAssertNil(PullRequestReference.parseGitHubPRLink("https://github.com.example/Org/repo/pull/42"))
        XCTAssertNil(PullRequestReference.parseGitHubPRLink("https://github.com/Org/repo/issues/42"))
    }

    // MARK: - Digests

    private func deliveredChannel(binding: [String: String] = [:]) -> FakeDigestChannel {
        FakeDigestChannel(isAvailable: true, binding: binding)
    }

    private func seedActionableItem(_ monitor: PRActivityMonitor, _ fake: FakeMonitorAcquisition) async {
        discoveredPR(fake)
        setObservation(fake, [observation(source: .header, payload: header()), observation(source: .reviews, payload: MonitorSourcePayload(reviews: []))])
        await monitor.runPassForTesting()
        setObservation(fake, [
            observation(source: .header, payload: header()),
            observation(source: .reviews, payload: MonitorSourcePayload(reviews: [review()])),
        ])
        await monitor.runPassForTesting()
    }

    func testDigestIsDeliveredOncePerWindowAndNotRepeatedWithoutNewWork() async {
        let channel = deliveredChannel()
        let (monitor, fake) = makeMonitor(
            configuration: .default,
            channels: [channel]
        )
        await seedActionableItem(monitor, fake)

        monitor.runDigestForTesting()
        await waitForDelivery(channel)
        XCTAssertEqual(channel.deliveredBatches.count, 1, "One batch must be delivered for the new work")

        let announced = monitor.currentStateForTesting()?.digest.announcedEventIDs.count ?? 0
        XCTAssertGreaterThan(announced, 0, "A delivered batch marks its events as announced")

        monitor.runDigestForTesting()
        try? await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(channel.deliveredBatches.count, 1, "The same work must not be announced twice without a new window and new events")

        now = now.addingTimeInterval(PRActivityMonitor.digestWindow + 60)
        monitor.runDigestForTesting()
        try? await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(channel.deliveredBatches.count, 1, "A later window with no new events must stay silent")
    }

    // MARK: - The active profile's notification mode (contract §2.3)

    /// `focus_mute` on the active profile silences delivery and nothing else: the pass still runs,
    /// still records the event, and no batch is built. This is the state an imported profile is
    /// activated in ("reminders off until asked"), so it must hold for both channels — they both sit
    /// behind `deliverDueDigest`.
    func testFocusMuteSuppressesDeliveryWhileCollectionKeepsRunning() async {
        let channel = deliveredChannel()
        let (monitor, fake) = makeMonitor(
            configuration: .default,
            channels: [channel],
            notificationMode: { .focusMute }
        )
        await seedActionableItem(monitor, fake)
        monitor.runDigestForTesting()
        try? await Task.sleep(nanoseconds: 200_000_000)

        XCTAssertEqual(channel.attemptCount, 0, "A muted profile must not be handed a batch")
        XCTAssertEqual(
            monitor.currentStateForTesting()?.digest.batches.count ?? -1,
            0,
            "No batch is built at all, so there is nothing queued to leak out later"
        )
        XCTAssertEqual(
            monitor.currentStateForTesting()?.events.isEmpty ?? true,
            false,
            "Collection still records the event while delivery is muted"
        )
    }

    /// Muting is a delivery preference, not a collector pause: passes keep running and keep landing
    /// events, and only the announcement is withheld (`lastAutoDigestAt` does not move).
    func testFocusMuteDoesNotStopTheCollectionPass() async throws {
        let channel = deliveredChannel()
        let (monitor, fake) = makeMonitor(
            configuration: .default,
            channels: [channel],
            notificationMode: { .focusMute }
        )
        discoveredPR(fake)
        setObservation(fake, [observation(source: .header, payload: header()), observation(source: .reviews, payload: MonitorSourcePayload(reviews: []))])
        await monitor.runPassForTesting()
        let before = try XCTUnwrap(monitor.currentStateForTesting()).events.count

        setObservation(fake, [
            observation(source: .header, payload: header()),
            observation(source: .reviews, payload: MonitorSourcePayload(reviews: [review()])),
        ])
        await monitor.runPassForTesting()
        monitor.runDigestForTesting()
        try? await Task.sleep(nanoseconds: 200_000_000)

        let state = try XCTUnwrap(monitor.currentStateForTesting())
        XCTAssertGreaterThan(state.events.count, before, "the muted pass still observed and recorded the review request")
        XCTAssertEqual(state.digest.batches.count, 0)
        XCTAssertNil(state.digest.lastAutoDigestAt, "a suppressed digest must not consume the window")
        XCTAssertEqual(channel.attemptCount, 0)
    }

    /// Unmuting resumes on the next digest, and the events collected while muted go out with it:
    /// the window timer never started, so they are not stranded.
    func testUnmutingDeliversTheEventsCollectedWhileMuted() async throws {
        let channel = deliveredChannel()
        var mode: NotificationMode = .focusMute
        let (monitor, fake) = makeMonitor(
            configuration: .default,
            channels: [channel],
            notificationMode: { mode }
        )
        await seedActionableItem(monitor, fake)
        monitor.runDigestForTesting()
        try? await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(channel.attemptCount, 0)

        mode = .normal
        monitor.runDigestForTesting()
        await waitForDelivery(channel)

        XCTAssertEqual(channel.deliveredBatches.count, 1, "unmuting lets the next digest go out")
        let delivered = try XCTUnwrap(channel.deliveredBatches.first)
        XCTAssertFalse(delivered.entries.isEmpty, "the events collected while muted are in that digest")
        XCTAssertNotNil(monitor.currentStateForTesting()?.digest.lastAutoDigestAt)
    }

    func testFailedDeliveryKeepsEventsAnnounceableForTheNextWindow() async {
        let channel = FakeDigestChannel(isAvailable: true, binding: [:], failure: SlackClientError.rateLimited(retryAfter: 30))
        let (monitor, fake) = makeMonitor(configuration: .default, channels: [channel])
        await seedActionableItem(monitor, fake)

        monitor.runDigestForTesting()
        await waitForDelivery(channel)

        let batch = monitor.currentStateForTesting()?.digest.batches.first
        XCTAssertEqual(batch?.deliveries.first?.status, .failed)
        XCTAssertTrue(
            monitor.currentStateForTesting()?.digest.announcedEventIDs.isEmpty ?? false,
            "A failed delivery must not mark the work as announced"
        )

        channel.failure = nil
        now = now.addingTimeInterval(PRActivityMonitor.digestWindow + 60)
        monitor.runDigestForTesting()
        let deadline = Date().addingTimeInterval(2)
        while channel.deliveredBatches.isEmpty, Date() < deadline {
            try? await Task.sleep(nanoseconds: 20_000_000)
        }

        XCTAssertEqual(channel.deliveredBatches.count, 1, "The retried batch must reach the channel")
        XCTAssertEqual(monitor.currentStateForTesting()?.digest.batches.count, 1, "A failed delivery is retried in place, not cloned into a second reminder")
    }

    func testAbandonedSendingDeliveryBecomesUnknownWithoutResending() async throws {
        let channel = FakeDigestChannel(isAvailable: true, binding: [:])
        let store = PRActivityStore(directoryURL: directory)
        try seedDigestBatch(store: store, status: .sending)
        let (monitor, _) = makeMonitor(store: store, channels: [channel])

        await monitor.runPassForTesting()

        XCTAssertEqual(channel.attemptCount, 0, "An interrupted send must not be delivered again on startup")
        let delivery = monitor.currentStateForTesting()?.digest.batches.first?.deliveries.first
        XCTAssertEqual(delivery?.status, .unknown, "A sending delivery without a receipt must become unknown")
        XCTAssertEqual(
            delivery?.failureMessage,
            "Delivery was interrupted before a receipt was saved."
        )
    }

    func testSuccessfulSendStaysDeliveredWhenPausedDuringDelivery() async throws {
        let channel = SuspendingDigestChannel()
        let store = PRActivityStore(directoryURL: directory)
        try seedDigestBatch(store: store, status: .pending, coveredEventIDs: ["E_1"])
        let (monitor, _) = makeMonitor(store: store, channels: [channel])

        await monitor.runPassForTesting()
        let started = Date().addingTimeInterval(2)
        while channel.attemptCount == 0, Date() < started {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertEqual(channel.attemptCount, 1, "The pending delivery should be in flight")
        monitor.setPaused(true)
        channel.resume(with: DigestReceipt(channelID: "C_TEST", workspace: nil, messageTimestamp: "1.0", recipientUserID: nil))

        let deadline = Date().addingTimeInterval(2)
        while monitor.currentStateForTesting()?.digest.batches.first?.deliveries.first?.status != .delivered,
              Date() < deadline {
            try await Task.sleep(nanoseconds: 20_000_000)
        }

        let state = monitor.currentStateForTesting()
        XCTAssertEqual(state?.digest.batches.first?.deliveries.first?.status, .delivered, "A receipt must be kept even if the pass generation changed")
        XCTAssertTrue(
            state?.digest.announcedEventIDs.contains("E_1") ?? false,
            "The covered events must be recorded as announced"
        )
    }

    func testDiscoveryFailureStaysVisible() async {
        let (monitor, fake) = makeMonitor()
        fake.discoveryError = MonitorTransportError.unauthorized

        await monitor.runPassForTesting()

        let coverage = monitor.currentStateForTesting()?.discoveryCoverage
        XCTAssertEqual(coverage?.isComplete, false, "A failed discovery pass must show the incomplete banner")
        let incomplete = Set(coverage?.incompleteOrigins ?? [])
        for origin in MonitorOrigin.allCases {
            XCTAssertTrue(incomplete.contains(origin), "\(origin.rawValue) must be reported incomplete")
        }
    }

    private func seedDigestBatch(
        store: PRActivityStore,
        status: DigestDeliveryStatus,
        coveredEventIDs: [String] = ["E_1"]
    ) throws {
        let account = MonitorAccountKey(endpoint: "", viewerNodeID: viewer.nodeID, login: viewer.login)
        var state = PRActivityAccountState(account: account, updatedAt: now)
        state.digest.batches = [
            DigestBatch(
                id: "batch-1",
                createdAt: now,
                entries: [],
                coveredEventIDs: coveredEventIDs,
                coveredActionItemIDs: [],
                omittedEntryCount: 0,
                deliveries: [
                    DigestDelivery(
                        channel: .macOS,
                        status: status,
                        attemptedAt: status == .sending ? now : nil,
                        completedAt: nil,
                        receipt: nil,
                        failureMessage: nil,
                        targetWorkspace: nil,
                        targetUserID: nil
                    )
                ]
            )
        ]
        try store.persist(state)
    }

    func testExplicitTrackingDoesNotDuplicateAnAlreadyActionableEvent() async {
        let (monitor, fake) = makeMonitor()
        discoveredPR(fake, origins: [.authored])
        setObservation(fake, [
            observation(source: .header, payload: header()),
            observation(source: .reviews, payload: MonitorSourcePayload(reviews: [])),
        ])
        await monitor.runPassForTesting()
        monitor.setExplicitTracking(prNodeID: "PR_42", eventKinds: nil)

        setObservation(fake, [
            observation(source: .header, payload: header()),
            observation(source: .reviews, payload: MonitorSourcePayload(reviews: [review()])),
        ])
        await monitor.runPassForTesting()

        let items = monitor.currentStateForTesting()?.actionItems ?? []
        XCTAssertEqual(items.count, 1, "Tracking must not add a second reminder for an event that is already actionable")
        XCTAssertEqual(items.first?.reasons, [.authoredPRReviewFeedback])
        XCTAssertEqual(items.first?.eventIDs.count, 1)
    }

    func testExplicitTrackingStillRemindsWhenNothingElseMatches() async {
        let (monitor, fake) = makeMonitor()
        discoveredPR(fake, origins: [.reviewed])
        setObservation(fake, [
            observation(source: .header, payload: header()),
            observation(source: .reviews, payload: MonitorSourcePayload(reviews: [])),
        ])
        await monitor.runPassForTesting()
        monitor.setExplicitTracking(prNodeID: "PR_42", eventKinds: nil)

        setObservation(fake, [
            observation(source: .header, payload: header()),
            observation(source: .reviews, payload: MonitorSourcePayload(reviews: [review()])),
        ])
        await monitor.runPassForTesting()

        let items = monitor.currentStateForTesting()?.actionItems ?? []
        XCTAssertEqual(items.count, 1, "A tracked PR still gets one reminder when no more specific reason matches")
        XCTAssertEqual(items.first?.reasons, [.explicitlyTracked])
    }

    func testDigestDoesNotCloneAnEventAlreadyOwnedByABatch() {
        let event = makeStoredEvent(id: "event-1")
        let shared = makeItem(id: "item-review", reason: .authoredPRReviewFeedback, action: .reviewFeedback, eventIDs: [event.id])
        let duplicate = makeItem(id: "item-tracked", reason: .explicitlyTracked, action: .reviewFeedback, eventIDs: [event.id])
        var state = PRActivityAccountState(
            account: MonitorAccountKey(endpoint: "", viewerNodeID: viewer.nodeID, login: viewer.login),
            updatedAt: now
        )
        state.events = [event]
        state.actionItems = [shared, duplicate]
        state.monitoredPRs = [makeMonitoredPR()]

        let digest = PRActivityEngine.makeDigest(
            state: state,
            configuration: .default,
            now: now,
            mutedNodeIDs: []
        )
        XCTAssertEqual(digest?.entries.first?.eventCount, 1, "One event cited by two items is still one change")
        XCTAssertEqual(digest?.coveredEventIDs, [event.id])

        state.digest.batches = [
            DigestBatch(
                id: "digest-old",
                createdAt: now,
                entries: [],
                coveredEventIDs: [event.id],
                coveredActionItemIDs: [shared.id],
                omittedEntryCount: 0,
                deliveries: [
                    DigestDelivery(
                        channel: .macOS,
                        status: .failed,
                        attemptedAt: now,
                        completedAt: now,
                        receipt: nil,
                        failureMessage: "rate limited",
                        targetWorkspace: nil,
                        targetUserID: nil
                    )
                ]
            )
        ]
        XCTAssertNil(
            PRActivityEngine.makeDigest(state: state, configuration: .default, now: now, mutedNodeIDs: []),
            "An event already owned by a batch must not be cloned into another notification"
        )
    }

    /// Data-contract fix from #63: the monitor must judge `isSelf`/`isBot` from the triggering
    /// event's actor, not the pull request's author, and record one ledger entry per upstream source
    /// event so the card can cite the real `PRActivityEvent.id`s the digest covered. A review by
    /// someone else on the viewer's own PR still reaches Notified, and two same-second comments stay
    /// two records rather than folding into one row.
    func testASourceEventPerRecordAndTheCardCitesTheUpstreamDigestIDs() async throws {
        let first = storedEvent(id: "comment-1", kind: .conversationCommentAdded)
        let second = storedEvent(id: "comment-2", kind: .conversationCommentAdded)
        let item = makeItem(id: "item-comment", reason: .authoredPRReviewFeedback, action: .reviewFeedback, eventIDs: [first.id, second.id])
        var state = PRActivityAccountState(
            account: MonitorAccountKey(endpoint: "", viewerNodeID: viewer.nodeID, login: viewer.login),
            updatedAt: now
        )
        state.events = [first, second]
        state.actionItems = [item]
        // The PR author *is* the viewer, but the triggering actor is somebody else. The old code read
        // `followedRow.author` here and wrongly hid both events as "self".
        state.monitoredPRs = [
            MonitoredPR(
                prNodeID: "PR_42",
                reference: reference,
                origins: [.authored],
                lifecycle: .open,
                title: "Add feature",
                followedRow: pullRequestAuthoredBy(viewer.login),
                discoveredAt: now,
                lastObservedAt: now
            )
        ]

        let channel = deliveredChannel()
        let (monitor, _) = makeMonitor(configuration: .default, channels: [channel])
        var recorded: [NotificationEvent] = []
        monitor.onNotificationDecisions = { events, _, _ in recorded.append(contentsOf: events) }
        monitor.setStateForTesting(state, viewer: viewer)

        monitor.runDigestForTesting()
        await waitForDelivery(channel)

        XCTAssertEqual(recorded.count, 2, "Two same-second comments are two source records, not one folded row")
        XCTAssertEqual(Set(recorded.compactMap(\.sourceEventID)), ["comment-1", "comment-2"])
        XCTAssertEqual(Set(recorded.map(\.id)).count, 2, "Each upstream source gets its own ledger key")
        XCTAssertTrue(
            recorded.allSatisfy { !$0.isSelf },
            "An event authored by someone else is not self, even when the PR author is the viewer"
        )
        XCTAssertTrue(recorded.allSatisfy { !$0.isBot })

        let covered = Set(monitor.currentStateForTesting()?.digest.batches.last?.coveredEventIDs ?? [])
        XCTAssertEqual(covered, ["comment-1", "comment-2"], "The digest covers the real upstream event ids")

        let timeline = NotificationTimelineBuilder.build(events: recorded)
        let card = try XCTUnwrap(timeline.notified.first, "A delivered event must reach Notified")
        XCTAssertEqual(card.count, 2)
        XCTAssertEqual(
            Set(card.eventIDs), covered,
            "The card cites the upstream ids the UI intersects with the digest, not the ledger keys"
        )
        XCTAssertTrue(
            Set(recorded.map(\.id)).contains(card.id),
            "The card id stays the ledger anchor used for read state"
        )
        XCTAssertFalse(
            covered.contains(card.id),
            "The ledger anchor must never be mistaken for an upstream event id"
        )
    }

    /// The gap between two windows, driven through the real digest path: two comments more than the
    /// merge window apart are delivered in two batches and stay two cards, each citing its own
    /// upstream id. Delivery time (not the event clock) is what the card groups on.
    func testARealDigestAcrossTwoWindowsKeepsTheGapAsTwoCards() async throws {
        let firstEvent = storedEvent(id: "evt-a", kind: .conversationCommentAdded)
        var state = PRActivityAccountState(
            account: MonitorAccountKey(endpoint: "", viewerNodeID: viewer.nodeID, login: viewer.login),
            updatedAt: now
        )
        state.events = [firstEvent]
        state.actionItems = [makeItem(id: "item-a", reason: .authoredPRReviewFeedback, action: .reviewFeedback, eventIDs: [firstEvent.id])]
        state.monitoredPRs = [makeMonitoredPR()]

        let channel = deliveredChannel()
        let (monitor, _) = makeMonitor(configuration: .default, channels: [channel])
        var recorded: [NotificationEvent] = []
        monitor.onNotificationDecisions = { events, _, _ in recorded.append(contentsOf: events) }
        monitor.setStateForTesting(state, viewer: viewer)

        monitor.runDigestForTesting()
        await waitForDelivery(channel)

        // A second comment arrives well past the window: a fresh batch, a fresh card.
        now = now.addingTimeInterval(PRActivityMonitor.digestWindow + 300)
        let secondEvent = storedEvent(id: "evt-b", kind: .conversationCommentAdded)
        var next = monitor.currentStateForTesting() ?? state
        next.events.append(secondEvent)
        next.actionItems.append(makeItem(id: "item-b", reason: .authoredPRReviewFeedback, action: .reviewFeedback, eventIDs: [secondEvent.id]))
        monitor.setStateForTesting(next, viewer: viewer)
        monitor.runDigestForTesting()
        try? await Task.sleep(nanoseconds: 300_000_000)

        XCTAssertEqual(recorded.count, 2, "Each window delivers its own source record")
        XCTAssertEqual(Set(recorded.compactMap(\.sourceEventID)), ["evt-a", "evt-b"])
        let timeline = NotificationTimelineBuilder.build(events: recorded)
        XCTAssertEqual(timeline.notified.count, 2, "A gap wider than the merge window stays two cards")
        XCTAssertEqual(Set(timeline.notified.flatMap(\.eventIDs)), ["evt-a", "evt-b"])
    }

    /// Only the events the channel actually covered become `sent` rows, attributed by each event's
    /// own PR. `evt-a` was announced in an earlier batch, so it is outside this batch's
    /// `coveredEventIDs`; it must not be rewritten as delivered, and `evt-other` must attach to its
    /// own PR, never to whichever entry the loop happened to be on.
    func testDeliveredRecordsOnlyTheEventsTheChannelActuallyCovered() async throws {
        let otherReference = PullRequestReference(owner: "owner", repo: "repo", number: 99)
        let announced = storedEvent(id: "evt-a", kind: .conversationCommentAdded)
        let fresh = storedEvent(id: "evt-a2", kind: .conversationCommentAdded)
        let other = storedEvent(id: "evt-other", kind: .ciCheckFailed, prNodeID: "PR_99", reference: otherReference)
        var state = PRActivityAccountState(
            account: MonitorAccountKey(endpoint: "", viewerNodeID: viewer.nodeID, login: viewer.login),
            updatedAt: now
        )
        state.events = [announced, fresh, other]
        state.actionItems = [
            makeItem(id: "item-a", reason: .authoredPRReviewFeedback, action: .reviewFeedback, eventIDs: [announced.id, fresh.id]),
            makeItem(id: "item-other", reason: .authoredPRCIFailure, action: .fixCI, eventIDs: [other.id], prNodeID: "PR_99", reference: otherReference)
        ]
        state.monitoredPRs = [
            makeMonitoredPR(),
            MonitoredPR(prNodeID: "PR_99", reference: otherReference, origins: [.authored], lifecycle: .open, title: "Other", discoveredAt: now, lastObservedAt: now)
        ]
        // `evt-a` was already announced, so it is not part of what this batch covers.
        state.digest.announcedEventIDs = [announced.id]

        let channel = deliveredChannel()
        let (monitor, _) = makeMonitor(configuration: .default, channels: [channel])
        var recorded: [NotificationEvent] = []
        monitor.onNotificationDecisions = { events, _, _ in recorded.append(contentsOf: events) }
        monitor.setStateForTesting(state, viewer: viewer)

        monitor.runDigestForTesting()
        await waitForDelivery(channel)

        let covered = Set(monitor.currentStateForTesting()?.digest.batches.last?.coveredEventIDs ?? [])
        XCTAssertEqual(covered, ["evt-a2", "evt-other"], "The batch covers only the unannounced, unfiltered events")
        XCTAssertEqual(Set(recorded.compactMap(\.sourceEventID)), ["evt-a2", "evt-other"])
        XCTAssertFalse(recorded.contains { $0.sourceEventID == "evt-a" }, "An already-announced event is never rewritten as sent")
        let otherRecord = try XCTUnwrap(recorded.first { $0.sourceEventID == "evt-other" })
        XCTAssertEqual(otherRecord.pr.identity, otherReference.repoFullName.lowercased() + "#99",
                       "A covered event attaches to its own PR, not the entry that is iterating")
    }

    /// The decision is stored with the account, so a later round that no longer has the capture cannot
    /// put the same failure back into a new batch.
    func testAProvenNonRequiredCIFailureStaysInterceptedAfterTheCaptureIsGone() async throws {
        let ciEvent = ciFailureEvent(id: "evt-ci", checkID: "job-4321")
        var state = PRActivityAccountState(
            account: MonitorAccountKey(endpoint: "", viewerNodeID: viewer.nodeID, login: viewer.login),
            updatedAt: now
        )
        state.events = [ciEvent]
        state.actionItems = [
            makeItem(id: "item-ci", reason: .authoredPRCIFailure, action: .fixCI, eventIDs: [ciEvent.id])
        ]
        state.monitoredPRs = [makeMonitoredPR()]

        let channel = deliveredChannel()
        let (monitor, _) = makeMonitor(configuration: .default, channels: [channel])
        monitor.onNotificationDecisions = { _, _, _ in }
        monitor.setStateForTesting(state, viewer: viewer)
        monitor.setCICapturesForTesting([
            ciCapture(entries: [rollupEntry(id: "check-900", databaseID: 8123, isRequired: false)])
        ], jobs: ciObservation(jobs: [jobEntry(id: "job-4321", checkRunID: 8123)]))

        monitor.runDigestForTesting()
        try? await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(channel.attemptCount, 0, "nothing to deliver: the only failure is non-required")
        XCTAssertEqual(monitor.currentStateForTesting()?.provenNonRequiredCI ?? [], [ciEvent.id],
                       "the decision is persisted with the account")

        // Next round: the capture is gone. Without the stored decision this would become "unknown" and
        // ship on the next window.
        monitor.setCICapturesForTesting([])
        now = now.addingTimeInterval(PRActivityMonitor.digestWindow + 300)
        monitor.runDigestForTesting()
        try? await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(channel.attemptCount, 0, "a missing capture never resurrects a proven interception")
        XCTAssertTrue(monitor.currentStateForTesting()?.digest.batches.isEmpty ?? false)
    }

    /// The decision belongs to the account that made it: a second account monitoring the same pull
    /// request and head does not inherit it and still gets the failure.
    func testAProvenNonRequiredCIDecisionDoesNotCrossAccounts() async throws {
        let ciEvent = ciFailureEvent(id: "evt-ci", checkID: "job-4321")
        let accountA = MonitorAccountKey(endpoint: "", viewerNodeID: "U_A", login: "a@example.com")
        let accountB = MonitorAccountKey(endpoint: "", viewerNodeID: "U_B", login: "b@example.com")

        var stateA = PRActivityAccountState(account: accountA, updatedAt: now)
        stateA.events = [ciEvent]
        stateA.actionItems = [
            makeItem(id: "item-ci", reason: .authoredPRCIFailure, action: .fixCI, eventIDs: [ciEvent.id])
        ]
        stateA.monitoredPRs = [makeMonitoredPR()]
        stateA.provenNonRequiredCIEventIDs = [ciEvent.id]

        let channel = deliveredChannel()
        let (monitor, _) = makeMonitor(configuration: .default, channels: [channel])
        var recorded: [NotificationEvent] = []
        monitor.onNotificationDecisions = { events, _, _ in recorded.append(contentsOf: events) }
        monitor.setStateForTesting(stateA, viewer: viewer)
        monitor.setCICapturesForTesting([])

        // Same event ids, same head, other account, no capture and no stored decision.
        var stateB = stateA
        stateB.account = accountB
        stateB.provenNonRequiredCIEventIDs = nil
        monitor.setStateForTesting(stateB, viewer: viewer)
        monitor.runDigestForTesting()
        await waitForDelivery(channel)

        XCTAssertEqual(Set(recorded.compactMap(\.sourceEventID)), ["evt-ci"],
                       "account B has no evidence, so the failure stays deliverable for it")
        XCTAssertTrue(recorded.allSatisfy { event in event.deliveries.contains { $0.outcome.isSent } })
    }

    /// A batch queued before the evidence arrived is narrowed on disk, so a failed first channel or a
    /// restart cannot put the proven failure back into the retry.
    func testAQueuedBatchPersistsTheNarrowedCoverage() async throws {
        let ciEvent = ciFailureEvent(id: "evt-ci", checkID: "job-4321")
        let reviewEvent = storedEvent(id: "evt-review", kind: .reviewRequested)
        var state = PRActivityAccountState(
            account: MonitorAccountKey(endpoint: "", viewerNodeID: viewer.nodeID, login: viewer.login),
            updatedAt: now
        )
        state.events = [ciEvent, reviewEvent]
        state.actionItems = [
            makeItem(id: "item-ci", reason: .authoredPRCIFailure, action: .fixCI, eventIDs: [ciEvent.id]),
            makeItem(id: "item-review", reason: .reviewRequestedDirectly, action: .review, eventIDs: [reviewEvent.id])
        ]
        state.monitoredPRs = [makeMonitoredPR()]
        // Built before this pass's capture existed: it still covers both events.
        state.digest.batches = [
            DigestBatch(
                id: "batch-queued",
                createdAt: now,
                entries: [
                    DigestEntry(
                        prNodeID: "PR_42",
                        reference: reference,
                        title: "Add feature",
                        reasons: [.authoredPRCIFailure, .reviewRequestedDirectly],
                        actionKinds: [.fixCI, .review],
                        changeKinds: [.ciCheckFailed, .reviewRequested],
                        eventCount: 2,
                        actionItemIDs: ["item-ci", "item-review"],
                        evidenceURLs: []
                    )
                ],
                coveredEventIDs: [ciEvent.id, reviewEvent.id],
                coveredActionItemIDs: ["item-ci", "item-review"],
                omittedEntryCount: 0,
                deliveries: [
                    DigestDelivery(
                        channel: .macOS,
                        status: .pending,
                        attemptedAt: nil,
                        completedAt: nil,
                        receipt: nil,
                        failureMessage: nil,
                        targetWorkspace: nil,
                        targetUserID: nil
                    )
                ]
            )
        ]

        let channel = deliveredChannel()
        let (monitor, _) = makeMonitor(configuration: .default, channels: [channel])
        monitor.onNotificationDecisions = { _, _, _ in }
        monitor.setStateForTesting(state, viewer: viewer)
        monitor.setCICapturesForTesting([
            ciCapture(entries: [rollupEntry(id: "check-900", databaseID: 8123, isRequired: false)])
        ], jobs: ciObservation(jobs: [jobEntry(id: "job-4321", checkRunID: 8123)]))

        monitor.runDigestForTesting()
        await waitForDelivery(channel)

        let stored = try XCTUnwrap(monitor.currentStateForTesting()?.digest.batches.first { $0.id == "batch-queued" })
        XCTAssertEqual(stored.coveredEventIDs, [reviewEvent.id],
                       "the narrowed coverage is what a retry reads, not the original pair")
        XCTAssertEqual(channel.attemptCount, 1, "and the rest of the batch still went out")
    }

    /// A failure discovered on a real observation pass must be judged and persisted on that pass, even
    /// while delivery is off: a later round may have no capture at all, and it must still know the failure
    /// is non-required. The Actions job lives only in the `.ci` observation, the rollup entry only in the
    /// capture — the real production shape — and the two hops still resolve it.
    func testANewNonRequiredCIFailureIsJudgedAndPersistedOnThePassThatFindsIt() async throws {
        let sharedStore = PRActivityStore(directoryURL: directory)
        var config = Configuration.default
        config.notificationsEnabled = false
        let channel = deliveredChannel()
        let (monitor, fake) = makeMonitor(configuration: config, store: sharedStore, channels: [channel])
        monitor.onNotificationDecisions = { _, _, _ in }
        discoveredPR(fake)

        // Baseline: a passing build on job-4321, and no reviews yet.
        fake.observationOutcome = ciOutcome(checks: [
            check(id: "job-4321", headOID: "sha1", conclusion: "SUCCESS", checkRunID: 8123)
        ], reviews: [], captures: [])
        await monitor.runPassForTesting()

        // A new failure plus a fresh review request. The capture proves the failed check is not required;
        // the REST job is only in the observation's payload, exactly as production reads it.
        let capture = ciCapture(entries: [rollupEntry(id: "check-900", databaseID: 8123, isRequired: false)])
        fake.observationOutcome = ciOutcome(
            checks: [check(id: "job-4321", headOID: "sha1", conclusion: "FAILURE", checkRunID: 8123)],
            reviews: [review()],
            captures: [capture]
        )
        await monitor.runPassForTesting()

        let afterPass = try XCTUnwrap(monitor.currentStateForTesting())
        let ciID = try XCTUnwrap(afterPass.events.first { $0.kind == .ciCheckFailed }?.id)
        let reviewID = try XCTUnwrap(afterPass.events.first { $0.kind == .reviewSubmitted }?.id)
        XCTAssertEqual(afterPass.provenNonRequiredCI, [ciID],
                       "the decision is persisted on the pass that found the failure")
        XCTAssertEqual(channel.attemptCount, 0, "nothing is delivered while notifications are off")

        // Restart: a fresh monitor, notifications on, and no capture at all. The stored decision still
        // intercepts the failure; the review request still ships.
        let account = MonitorAccountKey(endpoint: config.graphQLEndpoint, viewerNodeID: viewer.nodeID, login: viewer.login)
        let retryChannel = deliveredChannel()
        let (restarted, _) = makeMonitor(configuration: .default, store: sharedStore, channels: [retryChannel])
        var recorded: [NotificationEvent] = []
        restarted.onNotificationDecisions = { events, _, _ in recorded.append(contentsOf: events) }
        XCTAssertTrue(restarted.loadStateForTesting(account: account))

        restarted.runDigestForTesting()
        await waitForDelivery(retryChannel)

        let covered = Set(restarted.currentStateForTesting()?.digest.batches.last?.coveredEventIDs ?? [])
        XCTAssertEqual(covered, [reviewID], "only the review request is delivered; the proven failure is intercepted")
        let ciRecord = try XCTUnwrap(recorded.first { $0.sourceEventID == ciID })
        XCTAssertEqual(ciRecord.deliveries.map(\.outcome), [.suppressed(.optionalCI)],
                       "a missing capture never resurrects a proven interception")
        let reviewRecord = try XCTUnwrap(recorded.first { $0.sourceEventID == reviewID })
        XCTAssertTrue(reviewRecord.deliveries.contains { $0.outcome.isSent })
    }

    /// A narrowing write that fails must stop the pass before sending: the queued batch still carries the
    /// proven interception, so a send now would put it back into a retry.
    func testANarrowingWriteFailureStopsThePassWithoutSending() async throws {
        let ciEvent = ciFailureEvent(id: "evt-ci", checkID: "job-4321")
        let reviewEvent = storedEvent(id: "evt-review", kind: .reviewRequested)
        var state = PRActivityAccountState(
            account: MonitorAccountKey(endpoint: "", viewerNodeID: viewer.nodeID, login: viewer.login),
            updatedAt: now
        )
        state.events = [ciEvent, reviewEvent]
        state.actionItems = [
            makeItem(id: "item-ci", reason: .authoredPRCIFailure, action: .fixCI, eventIDs: [ciEvent.id]),
            makeItem(id: "item-review", reason: .reviewRequestedDirectly, action: .review, eventIDs: [reviewEvent.id])
        ]
        state.monitoredPRs = [makeMonitoredPR()]
        // The decision was proven on an earlier pass; this pass has no capture but must still act on it.
        state.provenNonRequiredCIEventIDs = [ciEvent.id]
        state.digest.lastAutoDigestAt = now
        state.digest.batches = [
            DigestBatch(
                id: "batch-pending",
                createdAt: now,
                entries: [
                    DigestEntry(
                        prNodeID: "PR_42",
                        reference: reference,
                        title: "Add feature",
                        reasons: [.authoredPRCIFailure, .reviewRequestedDirectly],
                        actionKinds: [.fixCI, .review],
                        changeKinds: [.ciCheckFailed, .reviewRequested],
                        eventCount: 2,
                        actionItemIDs: ["item-ci", "item-review"],
                        evidenceURLs: []
                    )
                ],
                coveredEventIDs: [ciEvent.id, reviewEvent.id],
                coveredActionItemIDs: ["item-ci", "item-review"],
                omittedEntryCount: 0,
                deliveries: [
                    DigestDelivery(
                        channel: .macOS, status: .pending, attemptedAt: nil, completedAt: nil,
                        receipt: nil, failureMessage: nil, targetWorkspace: nil, targetUserID: nil
                    )
                ]
            )
        ]

        let channel = deliveredChannel()
        let (monitor, _) = makeMonitor(configuration: .default, channels: [channel])
        monitor.onNotificationDecisions = { _, _, _ in }
        monitor.setStateForTesting(state, viewer: viewer)

        // Make the store unwritable so the narrowing commit cannot land.
        let saved = directory.appendingPathExtension("saved")
        try FileManager.default.moveItem(at: directory, to: saved)
        var restored = false
        defer {
            if !restored {
                try? FileManager.default.removeItem(at: directory)
                try? FileManager.default.moveItem(at: saved, to: directory)
            }
        }
        try Data("blocked directory".utf8).write(to: directory)

        monitor.runDigestForTesting()
        try? await Task.sleep(nanoseconds: 300_000_000)

        XCTAssertEqual(channel.attemptCount, 0, "nothing is sent when the narrower coverage cannot be saved")
        let stored = try XCTUnwrap(monitor.currentStateForTesting()?.digest.batches.first { $0.id == "batch-pending" })
        XCTAssertEqual(Set(stored.coveredEventIDs), [ciEvent.id, reviewEvent.id],
                       "the stored batch keeps the intercepted event until the write succeeds")
        XCTAssertEqual(stored.deliveries.first?.status, .pending, "the channel is left pending, not failing the whole batch")

        try FileManager.default.removeItem(at: directory)
        try FileManager.default.moveItem(at: saved, to: directory)
        restored = true
    }

    // MARK: - What may appear in the ledger

    /// Only a channel that returned a receipt becomes a `sent` row. The system sound rides on the macOS
    /// request and the badge is a separate refresh, so neither is an attributable delivery; Raft is a
    /// manual send. None of them may be recorded as sent, and every sent row carries its receipt.
    func testOnlyChannelsWithARealReceiptAreRecordedAsSent() async throws {
        let event = storedEvent(id: "evt-a", kind: .conversationCommentAdded)
        var state = PRActivityAccountState(
            account: MonitorAccountKey(endpoint: "", viewerNodeID: viewer.nodeID, login: viewer.login),
            updatedAt: now
        )
        state.events = [event]
        state.actionItems = [makeItem(id: "item-a", reason: .authoredPRReviewFeedback, action: .reviewFeedback, eventIDs: [event.id])]
        state.monitoredPRs = [makeMonitoredPR()]

        let channel = deliveredChannel()
        let (monitor, _) = makeMonitor(configuration: .default, channels: [channel])
        var recorded: [NotificationEvent] = []
        monitor.onNotificationDecisions = { events, _, _ in recorded.append(contentsOf: events) }
        monitor.setStateForTesting(state, viewer: viewer)

        monitor.runDigestForTesting()
        await waitForDelivery(channel)

        let deliveries = recorded.flatMap(\.deliveries)
        XCTAssertFalse(deliveries.isEmpty)
        XCTAssertEqual(Set(deliveries.map(\.channel)), [.macOS],
                       "the native request is the only channel this path delivered on")
        XCTAssertFalse(deliveries.contains { $0.channel == .sound || $0.channel == .badge || $0.channel == .raft },
                       "a sound, a badge refresh or a manual send is not an attributable delivery")
        for delivery in deliveries {
            guard case .sent(let receipt) = delivery.outcome else { continue }
            XCTAssertNotNil(receipt, "a sent row cites the receipt that proves it")
        }
    }

    /// A channel that was tried and failed gets a `failed` receipt for exactly the events the attempt
    /// covered — never a `sent` one, and only in `All Events`. A later successful retry of the same batch
    /// upgrades that one channel's row to `sent`; it does not add a second row or a second channel.
    func testAFailedDeliveryIsRecordedInAllEventsAndASuccessfulRetryUpgradesIt() async throws {
        let suite = "ghpr-p63-failed-receipt-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let account = MonitorAccountKey(endpoint: "", viewerNodeID: viewer.nodeID, login: viewer.login)
        let recorder = NotificationEventRecorder(store: NotificationEventStore(defaults: defaults))
        recorder.bind(account: account)

        let event = storedEvent(id: "evt-a", kind: .conversationCommentAdded)
        var state = PRActivityAccountState(account: account, updatedAt: now)
        state.events = [event]
        state.actionItems = [makeItem(id: "item-a", reason: .authoredPRReviewFeedback, action: .reviewFeedback, eventIDs: [event.id])]
        state.monitoredPRs = [makeMonitoredPR()]

        let channel = FakeDigestChannel(isAvailable: true, binding: [:], failure: SlackClientError.rateLimited(retryAfter: 30))
        let (monitor, _) = makeMonitor(configuration: .default, channels: [channel])
        monitor.onNotificationDecisions = { events, date, writeAccount in
            recorder.record(events, at: date, account: writeAccount)
        }
        monitor.setStateForTesting(state, viewer: viewer)

        monitor.runDigestForTesting()
        await waitForDelivery(channel)

        let failed = try XCTUnwrap(recorder.ledger.events.first { $0.sourceEventID == "evt-a" })
        XCTAssertFalse(failed.wasSent, "a failed attempt is not a delivery")
        XCTAssertEqual(failed.deliveries.map(\.channel), [.macOS])
        guard case .failed = failed.deliveries[0].outcome else {
            return XCTFail("the failed attempt must be recorded as failed, not suppressed or sent")
        }
        let allEvents = NotificationTimelineBuilder.build(
            events: recorder.ledger.events,
            options: NotificationTimelineOptions(hideBots: false, hideSelf: false)
        )
        XCTAssertTrue(allEvents.allEvents.contains { $0.eventIDs == ["evt-a"] }, "a failure is visible in All Events")
        XCTAssertTrue(NotificationTimelineBuilder.build(events: recorder.ledger.events).notified.isEmpty,
                      "but a failure is never Notified")

        // The next window retries the same batch; a real receipt upgrades the recorded row.
        channel.failure = nil
        now = now.addingTimeInterval(PRActivityMonitor.digestWindow + 60)
        monitor.runDigestForTesting()
        await waitUntil { recorder.ledger.events.first?.wasSent == true }

        let delivered = try XCTUnwrap(recorder.ledger.events.first { $0.sourceEventID == "evt-a" })
        XCTAssertTrue(delivered.wasSent)
        XCTAssertEqual(delivered.deliveries.count, 1, "the failure is upgraded in place, not duplicated")
        guard case .sent = delivered.deliveries[0].outcome else {
            return XCTFail("a real receipt replaces the failed row")
        }
        XCTAssertEqual(NotificationTimelineBuilder.build(events: recorder.ledger.events).notified.flatMap(\.eventIDs), ["evt-a"])
    }

    /// The native channel refusing to schedule is a definite failure, not an unknown one: it records a
    /// `failed` receipt (visible in All Events, never Notified) so the Activity Center can say why nothing
    /// arrived, rather than leaving it looking like a send that may still be in flight.
    func testANativeDeliveryErrorIsRecordedAsAFailureRatherThanUnknown() async throws {
        let suite = "ghpr-p63-native-receipt-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let account = MonitorAccountKey(endpoint: "", viewerNodeID: viewer.nodeID, login: viewer.login)
        let recorder = NotificationEventRecorder(store: NotificationEventStore(defaults: defaults))
        recorder.bind(account: account)

        let event = storedEvent(id: "evt-a", kind: .conversationCommentAdded)
        var state = PRActivityAccountState(account: account, updatedAt: now)
        state.events = [event]
        state.actionItems = [makeItem(id: "item-a", reason: .authoredPRReviewFeedback, action: .reviewFeedback, eventIDs: [event.id])]
        state.monitoredPRs = [makeMonitoredPR()]

        let channel = FakeDigestChannel(isAvailable: true, binding: [:], failure: NotificationDeliveryError.notAuthorized)
        let (monitor, _) = makeMonitor(configuration: .default, channels: [channel])
        monitor.onNotificationDecisions = { events, date, writeAccount in
            recorder.record(events, at: date, account: writeAccount)
        }
        monitor.setStateForTesting(state, viewer: viewer)

        monitor.runDigestForTesting()
        await waitForDelivery(channel)

        // The digest itself is a definite failure, not `.unknown`.
        XCTAssertEqual(monitor.currentStateForTesting()?.digest.batches.last?.deliveries.first?.status, .failed)
        let failed = try XCTUnwrap(recorder.ledger.events.first { $0.sourceEventID == "evt-a" })
        XCTAssertFalse(failed.wasSent)
        guard case .failed = failed.deliveries[0].outcome else {
            return XCTFail("a native delivery error must be recorded as failed, not unknown or suppressed")
        }
        XCTAssertTrue(
            NotificationTimelineBuilder.build(events: recorder.ledger.events, options: NotificationTimelineOptions(hideBots: false, hideSelf: false))
                .allEvents.contains { $0.eventIDs == ["evt-a"] }
        )
        XCTAssertTrue(NotificationTimelineBuilder.build(events: recorder.ledger.events).notified.isEmpty)
    }

    /// A background status change a pass actually observed — a rerun starting — belongs in `All Events`,
    /// but it is never delivered: `wasSent` stays false and it carries no suppression decision. Only
    /// newly derived changes reach the ledger, so an unchanged poll adds nothing, and the record is keyed
    /// by the upstream source event, so the same change is one row.
    func testABackgroundStatusChangeAppearsInAllEventsOnlyAndIsNeverSent() async throws {
        // Notifications off, so nothing this pass produces can be a delivery: the row must come from the
        // observation itself, not from a send.
        var config = Configuration.default
        config.notificationsEnabled = false
        let channel = deliveredChannel()
        let (monitor, fake) = makeMonitor(configuration: config, channels: [channel])
        var recorded: [NotificationEvent] = []
        monitor.onNotificationDecisions = { events, _, _ in recorded.append(contentsOf: events) }
        discoveredPR(fake)

        // Baseline: a failing build on run-1.
        setObservation(fake, [
            observation(source: .header, payload: header()),
            observation(source: .ci, payload: MonitorSourcePayload(ci: MonitorCISnapshot(headOID: "sha1", checks: [
                check(id: "job-1", headOID: "sha1", conclusion: "FAILURE")
            ])))
        ])
        await monitor.runPassForTesting()

        // A new attempt for the same run/name starts (a different check id): a status-only change.
        setObservation(fake, [
            observation(source: .header, payload: header()),
            observation(source: .ci, payload: MonitorSourcePayload(ci: MonitorCISnapshot(headOID: "sha1", checks: [
                check(id: "job-2", headOID: "sha1", conclusion: nil)
            ])))
        ])
        await monitor.runPassForTesting()

        let rerunID = try XCTUnwrap(monitor.currentStateForTesting()?.events.first { $0.kind == .ciCheckRerunStarted }?.id)
        let rerun = try XCTUnwrap(recorded.first { $0.sourceEventID == rerunID })
        XCTAssertFalse(rerun.wasSent, "a background status change is never delivered")
        XCTAssertTrue(rerun.deliveries.isEmpty, "and it carries no suppression decision")
        XCTAssertEqual(rerun.reason, .other)

        let allEvents = NotificationTimelineBuilder.build(
            events: recorded,
            options: NotificationTimelineOptions(hideBots: false, hideSelf: false)
        )
        XCTAssertTrue(allEvents.allEvents.contains { $0.eventIDs.contains(rerunID) }, "it is visible in All Events")
        let notified = NotificationTimelineBuilder.build(events: recorded)
        XCTAssertFalse(notified.notified.contains { $0.eventIDs.contains(rerunID) }, "but it never reaches Notified")
        XCTAssertEqual(channel.attemptCount, 0, "polling is not a notification")

        // An unchanged poll derives nothing new, so the ledger keeps one row for the change.
        setObservation(fake, [
            observation(source: .header, payload: header()),
            observation(source: .ci, payload: MonitorSourcePayload(ci: MonitorCISnapshot(headOID: "sha1", checks: [
                check(id: "job-2", headOID: "sha1", conclusion: nil)
            ])))
        ])
        await monitor.runPassForTesting()
        XCTAssertEqual(recorded.filter { $0.sourceEventID == rerunID }.count, 1,
                       "an unchanged poll cannot add a second row for the same change")
    }

    // MARK: - Non-required CI failures

    /// Requiredness is read from the same rollup Saved Views already evaluated, and stays unknown —
    /// never guessed — when the capture is missing, the head differs, or the entry is ambiguous.
    func testCIFailureRequirednessComesFromTheCapturesOwnRollupEntry() {
        let optional = ciCapture(entries: [rollupEntry(id: "check-900", isRequired: false)])
        XCTAssertEqual(
            CIFailureClassification.requiredness(checkID: "check-900", headOID: "sha1", capture: optional, observationChecks: []),
            .optional
        )

        let required = ciCapture(entries: [rollupEntry(id: "check-900", isRequired: true)])
        XCTAssertEqual(
            CIFailureClassification.requiredness(checkID: "check-900", headOID: "sha1", capture: required, observationChecks: []),
            .required
        )

        // No `isRequired` in the answer stays unknown. `UNSTABLE` describes the merge, not this
        // check's requiredness, so it must not turn a failure into an intercepted one.
        let unstable = ciCapture(entries: [rollupEntry(id: "check-900", isRequired: nil)], rollupState: "UNSTABLE")
        XCTAssertNil(CIFailureClassification.requiredness(checkID: "check-900", headOID: "sha1", capture: unstable, observationChecks: []))
        let clean = ciCapture(entries: [rollupEntry(id: "check-900", isRequired: nil)], rollupState: "CLEAN")
        XCTAssertNil(CIFailureClassification.requiredness(checkID: "check-900", headOID: "sha1", capture: clean, observationChecks: []))

        XCTAssertNil(CIFailureClassification.requiredness(checkID: "check-900", headOID: "sha1", capture: nil, observationChecks: []),
                     "no capture is unknown, not optional")
        XCTAssertNil(CIFailureClassification.requiredness(checkID: "check-900", headOID: "sha2", capture: optional, observationChecks: []),
                     "a capture taken for another head answers about another revision")
    }

    /// An Actions job's identity is `job-<REST job id>`; the rollup joins on the **check-run** id from
    /// that job's `check_run_url`, which is a different number. Two hops, and an ambiguity at either one
    /// is unknown rather than a guess. Production keeps the REST job only in the `.ci` observation and
    /// the rollup entry only in the capture, so this test does the same: the first hop reads the job
    /// from the observation, the second the entry from the capture.
    func testAnActionsJobJoinsItsRollupEntryByItsCheckRunID() {
        let capture = ciCapture(
            entries: [
                rollupEntry(id: "check-900", databaseID: 8123, isRequired: false),
                rollupEntry(id: "check-901", name: "lint", databaseID: 9999, isRequired: true)
            ]
        )
        let jobs = [jobEntry(id: "job-4321", checkRunID: 8123), jobEntry(id: "job-4322", checkRunID: 9999)]
        XCTAssertEqual(
            CIFailureClassification.requiredness(checkID: "job-4321", headOID: "sha1", capture: capture, observationChecks: jobs),
            .optional,
            "the job's check-run id — not its own REST id — finds the rollup entry"
        )
        XCTAssertEqual(
            CIFailureClassification.requiredness(checkID: "job-4322", headOID: "sha1", capture: capture, observationChecks: jobs),
            .required
        )
        // A job that never showed up in the observation cannot resolve, even with a good capture.
        XCTAssertNil(CIFailureClassification.requiredness(checkID: "job-1234", headOID: "sha1", capture: capture, observationChecks: jobs),
                     "a job the observation never read has no requiredness")
        XCTAssertNil(
            CIFailureClassification.requiredness(checkID: "check-8123", headOID: "sha1", capture: capture, observationChecks: jobs),
            "a job's REST id is not a rollup entry id"
        )
        // A job from another head is stale evidence, so it is unknown too.
        let otherHeadJobs = [jobEntry(id: "job-4321", checkRunID: 8123, headOID: "sha2")]
        XCTAssertNil(
            CIFailureClassification.requiredness(checkID: "job-4321", headOID: "sha1", capture: capture, observationChecks: otherHeadJobs),
            "a job observed on another head cannot answer about this one"
        )

        // A re-run leaves two jobs pointing at one check run: neither may borrow the entry.
        let rerun = ciCapture(
            entries: [rollupEntry(id: "check-900", databaseID: 8123, isRequired: false)]
        )
        let rerunJobs = [jobEntry(id: "job-4321", checkRunID: 8123), jobEntry(id: "job-4400", checkRunID: 8123)]
        XCTAssertNil(
            CIFailureClassification.requiredness(checkID: "job-4321", headOID: "sha1", capture: rerun, observationChecks: rerunJobs),
            "two jobs for one check run is an ambiguity, not a match"
        )
    }

    /// The second hop joins a check-run id to a check run. A status context that happens to carry the
    /// same number is a different kind of check, so it answers for nothing — and when both kinds show
    /// the same id, only the check run is the job's entry.
    func testAnActionsJobOnlyJoinsACheckRunNotAStatusContextWithTheSameID() {
        let jobs = [jobEntry(id: "job-4321", checkRunID: 8123)]

        // Only a status context carries that id: the job cannot be resolved, so it stays unknown.
        let statusOnly = ciCapture(entries: [
            rollupEntry(id: "status-1", databaseID: 8123, isRequired: false, origin: .statusContext)
        ])
        XCTAssertNil(
            CIFailureClassification.requiredness(checkID: "job-4321", headOID: "sha1", capture: statusOnly, observationChecks: jobs),
            "a status context is not the job's check run, even with the same number"
        )

        // Both kinds share the id: the check run is the one the job names.
        let both = ciCapture(entries: [
            rollupEntry(id: "status-1", databaseID: 8123, isRequired: false, origin: .statusContext),
            rollupEntry(id: "check-900", databaseID: 8123, isRequired: true, origin: .checkRun)
        ])
        XCTAssertEqual(
            CIFailureClassification.requiredness(checkID: "job-4321", headOID: "sha1", capture: both, observationChecks: jobs),
            .required,
            "the check run, not the status context, answers for the job"
        )
    }

    /// A proven non-required failure is intercepted — visible in All Events, absent from Notified — and
    /// it never blocks the same pull request's other deliverable events.
    func testAProvenNonRequiredCIFailureIsInterceptedWithoutBlockingAnotherEvent() async throws {
        let ciEvent = ciFailureEvent(id: "evt-ci", checkID: "job-4321")
        let reviewEvent = storedEvent(id: "evt-review", kind: .reviewRequested)
        var state = PRActivityAccountState(
            account: MonitorAccountKey(endpoint: "", viewerNodeID: viewer.nodeID, login: viewer.login),
            updatedAt: now
        )
        state.events = [ciEvent, reviewEvent]
        state.actionItems = [
            makeItem(id: "item-ci", reason: .authoredPRCIFailure, action: .fixCI, eventIDs: [ciEvent.id]),
            makeItem(id: "item-review", reason: .reviewRequestedDirectly, action: .review, eventIDs: [reviewEvent.id])
        ]
        state.monitoredPRs = [makeMonitoredPR()]

        let channel = deliveredChannel()
        let (monitor, _) = makeMonitor(configuration: .default, channels: [channel])
        var recorded: [NotificationEvent] = []
        monitor.onNotificationDecisions = { events, _, _ in recorded.append(contentsOf: events) }
        monitor.setStateForTesting(state, viewer: viewer)
        monitor.setCICapturesForTesting([
            ciCapture(
                entries: [
                    rollupEntry(id: "check-900", databaseID: 8123, isRequired: false),
                    rollupEntry(id: "check-901", name: "lint", databaseID: 9999, isRequired: true)
                ]
            )
        ], jobs: ciObservation(jobs: [jobEntry(id: "job-4321", checkRunID: 8123)]))

        monitor.runDigestForTesting()
        await waitForDelivery(channel)

        let covered = Set(monitor.currentStateForTesting()?.digest.batches.last?.coveredEventIDs ?? [])
        XCTAssertEqual(covered, ["evt-review"], "only the review request is delivered")
        XCTAssertEqual(recorded.filter { $0.sourceEventID == "evt-ci" }.map(\.reason), [.ciFailed])
        let ciRecord = try XCTUnwrap(recorded.first { $0.sourceEventID == "evt-ci" })
        XCTAssertEqual(ciRecord.deliveries.map(\.outcome), [.suppressed(.optionalCI)],
                       "the failure is recorded as intercepted, with why")
        let reviewRecord = try XCTUnwrap(recorded.first { $0.sourceEventID == "evt-review" })
        XCTAssertTrue(reviewRecord.deliveries.contains { $0.outcome.isSent }, "the other event still ships")

        let timeline = NotificationTimelineBuilder.build(events: recorded)
        XCTAssertEqual(Set(timeline.notified.flatMap(\.eventIDs)), ["evt-review"])
        let seenInAllEvents = NotificationTimelineBuilder.build(
            events: recorded,
            options: NotificationTimelineOptions(hideBots: false, hideSelf: false)
        )
        XCTAssertEqual(Set(seenInAllEvents.allEvents.flatMap(\.eventIDs)), ["evt-ci", "evt-review"],
                       "the intercepted failure stays visible in All Events")
    }

    /// Unknown requiredness is not an interception: a failure whose capture is missing still ships.
    func testARequirednessTheMonitorCannotProveStillReachesNotified() async throws {
        let ciEvent = ciFailureEvent(id: "evt-ci", checkID: "job-4321")
        var state = PRActivityAccountState(
            account: MonitorAccountKey(endpoint: "", viewerNodeID: viewer.nodeID, login: viewer.login),
            updatedAt: now
        )
        state.events = [ciEvent]
        state.actionItems = [
            makeItem(id: "item-ci", reason: .authoredPRCIFailure, action: .fixCI, eventIDs: [ciEvent.id])
        ]
        state.monitoredPRs = [makeMonitoredPR()]

        let channel = deliveredChannel()
        let (monitor, _) = makeMonitor(configuration: .default, channels: [channel])
        var recorded: [NotificationEvent] = []
        monitor.onNotificationDecisions = { events, _, _ in recorded.append(contentsOf: events) }
        monitor.setStateForTesting(state, viewer: viewer)
        monitor.setCICapturesForTesting([])

        monitor.runDigestForTesting()
        await waitForDelivery(channel)

        XCTAssertEqual(Set(recorded.compactMap(\.sourceEventID)), ["evt-ci"])
        XCTAssertTrue(recorded.allSatisfy { event in event.deliveries.contains { $0.outcome.isSent } })
    }

    /// One `DigestEntry` merges every action kind it holds for a PR, so a CI failure and a review
    /// request ship in one batch. Each source event must still be filed under the reason of the item
    /// that names it — otherwise the review-request event would be recorded as `ci_failed` and lose the
    /// ledger key it already had when the same source was intercepted.
    func testEachSourceEventKeepsTheReasonOfItsOwnActionItemInAMergedBatch() async throws {
        let ciEvent = storedEvent(id: "evt-ci", kind: .ciCheckFailed)
        let reviewEvent = storedEvent(id: "evt-review", kind: .reviewRequested)
        var state = PRActivityAccountState(
            account: MonitorAccountKey(endpoint: "", viewerNodeID: viewer.nodeID, login: viewer.login),
            updatedAt: now
        )
        state.events = [ciEvent, reviewEvent]
        state.actionItems = [
            makeItem(id: "item-ci", reason: .authoredPRCIFailure, action: .fixCI, eventIDs: [ciEvent.id]),
            makeItem(id: "item-review", reason: .reviewRequestedDirectly, action: .review, eventIDs: [reviewEvent.id])
        ]
        state.monitoredPRs = [makeMonitoredPR()]

        let channel = deliveredChannel()
        let (monitor, _) = makeMonitor(configuration: .default, channels: [channel])
        var recorded: [NotificationEvent] = []
        monitor.onNotificationDecisions = { events, _, _ in recorded.append(contentsOf: events) }
        monitor.setStateForTesting(state, viewer: viewer)

        monitor.runDigestForTesting()
        await waitForDelivery(channel)

        XCTAssertEqual(Set(recorded.compactMap(\.sourceEventID)), ["evt-ci", "evt-review"], "Both kinds ship in one batch")
        let ciRecord = try XCTUnwrap(recorded.first { $0.sourceEventID == "evt-ci" })
        let reviewRecord = try XCTUnwrap(recorded.first { $0.sourceEventID == "evt-review" })
        XCTAssertEqual(ciRecord.reason, .ciFailed)
        XCTAssertEqual(reviewRecord.reason, .reviewRequested, "The review request keeps its own heading")
        XCTAssertEqual(reviewRecord.id, "PR_42|review_requested|evt-review",
                       "and the ledger key its suppression record would already have")
        XCTAssertNotEqual(ciRecord.reason, reviewRecord.reason)
    }

    /// A slow channel can return after the person switched both monitor and recorder to another
    /// account. The receipt must land in the sending account's ledger, and its batch/announced
    /// bookkeeping must persist to the sending account — never the account now bound, whose ledger,
    /// batch and announced set stay empty.
    func testALateReceiptAfterAnAccountSwitchStaysWithTheSendingAccount() async throws {
        let suite = "ghpr-p63-account-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let accountA = MonitorAccountKey(endpoint: "", viewerNodeID: "U_VIEWER_A", login: "a@example.com")
        let accountB = MonitorAccountKey(endpoint: "", viewerNodeID: "U_VIEWER_B", login: "b@example.com")
        let recorder = NotificationEventRecorder(store: NotificationEventStore(defaults: defaults))
        recorder.bind(account: accountA)

        let monitorStore = PRActivityStore(directoryURL: directory)
        let channel = SuspendingDigestChannel()
        let (monitor, _) = makeMonitor(configuration: .default, store: monitorStore, channels: [channel])
        monitor.onNotificationDecisions = { events, date, account in
            recorder.record(events, at: date, account: account)
        }
        let event = storedEvent(id: "evt-a", kind: .conversationCommentAdded)
        var stateA = PRActivityAccountState(account: accountA, updatedAt: now)
        stateA.events = [event]
        stateA.actionItems = [makeItem(id: "item-a", reason: .authoredPRReviewFeedback, action: .reviewFeedback, eventIDs: [event.id])]
        stateA.monitoredPRs = [makeMonitoredPR()]
        monitor.setStateForTesting(stateA, viewer: viewer)

        monitor.runDigestForTesting()
        await waitUntil { channel.attemptCount == 1 }

        // A's delivery is in flight; the person switches both the recorder and the monitor to B.
        recorder.bind(account: accountB)
        let viewerB = MonitorViewerIdentity(nodeID: "U_VIEWER_B", login: "b@example.com", databaseID: 99)
        monitor.setStateForTesting(PRActivityAccountState(account: accountB, updatedAt: now), viewer: viewerB)

        channel.resume(with: DigestReceipt(channelID: "C", workspace: "T", messageTimestamp: "1.0", recipientUserID: "U"))
        try? await Task.sleep(nanoseconds: 400_000_000)

        // The ledger receipt stayed with A; B's ledger and the bound ledger are untouched.
        let ledger = NotificationEventStore(defaults: defaults)
        XCTAssertEqual(ledger.load(account: accountA).events.count, 1, "A's receipt stays in A's ledger")
        XCTAssertEqual(ledger.load(account: accountB).events.count, 0, "B's ledger is untouched")
        XCTAssertTrue(recorder.ledger.events.isEmpty, "The bound (B) ledger must not absorb A's late receipt")

        // B's in-memory digest state is untouched: no announced event, no batch.
        let bound = try XCTUnwrap(monitor.currentStateForTesting())
        XCTAssertTrue(bound.account.isSameAccount(as: accountB))
        XCTAssertTrue(bound.digest.announcedEventIDs.isEmpty, "B's announced set is not polluted by A's delivery")
        XCTAssertTrue(bound.digest.batches.isEmpty, "B has no batch from A's delivery")

        // A's own persisted history moved .sending -> .delivered and recorded the announced id.
        let storedA = try XCTUnwrap(try monitorStore.load(account: accountA))
        XCTAssertEqual(storedA.digest.batches.first?.deliveries.first?.status, .delivered, "A's batch is marked delivered")
        XCTAssertTrue(storedA.digest.announcedEventIDs.contains(event.id), "A's announcement is persisted to A")
    }

    // MARK: - Ledger resolution from the committed cache

    /// A pass settles recorded events against the checkpoints it just committed: a PR the header
    /// cache says merged closes its card, while the delivery receipt that proves the person was told
    /// stays exactly as recorded.
    func testAPassAppliesItsCommittedCacheToTheLedger() async throws {
        let suite = "ghpr-p63-resolution-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let account = MonitorAccountKey(endpoint: "", viewerNodeID: viewer.nodeID, login: viewer.login)
        let recorder = NotificationEventRecorder(store: NotificationEventStore(defaults: defaults))
        recorder.bind(account: account)
        recorder.record([notificationRecord(id: "evt-ci", resolution: .active)], at: now, account: account)
        XCTAssertEqual(recorder.ledger.events.first?.resolution, .active)

        let (monitor, fake) = makeMonitor()
        monitor.onNotificationResolution = { facts, date, writeAccount in
            recorder.applyResolution(facts, at: date, account: writeAccount)
        }
        discoveredPR(fake)
        setObservation(fake, [
            observation(source: .header, payload: header(state: .merged)),
            observation(source: .ci, payload: MonitorSourcePayload(ci: MonitorCISnapshot(
                headOID: "sha1",
                checks: [MonitorCheckRun(id: "C_1", origin: .checkRun, name: "build", headOID: "sha1", status: "COMPLETED", conclusion: "SUCCESS")],
                rollupState: "SUCCESS"
            )))
        ])

        await monitor.runPassForTesting()

        let event = try XCTUnwrap(recorder.ledger.events.first { $0.sourceEventID == "evt-ci" })
        XCTAssertEqual(event.resolution, .resolved(.merged), "the committed header closes the card")
        XCTAssertTrue(event.wasSent, "resolving a row never rewrites the delivery that actually happened")
        XCTAssertEqual(event.deliveries.map(\.channel), [.macOS])
    }

    /// A PR that leaves the monitored set — trimmed, untracked, no longer discovered — answers
    /// nothing on the next pass. Silence must not reopen a confirmed merge, and it must not close an
    /// event that was still open either.
    func testAPassWithNoFactsForADepartedPRKeepsItsConclusions() async throws {
        let suite = "ghpr-p63-departed-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let account = MonitorAccountKey(endpoint: "", viewerNodeID: viewer.nodeID, login: viewer.login)
        let recorder = NotificationEventRecorder(store: NotificationEventStore(defaults: defaults))
        recorder.bind(account: account)
        recorder.record([
            notificationRecord(id: "evt-merged", resolution: .active),
            notificationRecord(id: "evt-open", resolution: .active, identity: "owner/other#7")
        ], at: now, account: account)
        recorder.applyResolution(
            [reference.identifier.lowercased(): NotificationCacheFacts(merged: true)],
            at: now,
            account: account
        )

        let (monitor, _) = makeMonitor()
        monitor.onNotificationResolution = { facts, date, writeAccount in
            recorder.applyResolution(facts, at: date, account: writeAccount)
        }
        monitor.setStateForTesting(PRActivityAccountState(account: account, updatedAt: now), viewer: viewer)

        await monitor.runPassForTesting()

        XCTAssertEqual(recorder.ledger.events.first { $0.sourceEventID == "evt-merged" }?.resolution,
                       .resolved(.merged), "a confirmed merge survives the PR leaving the cache")
        XCTAssertEqual(recorder.ledger.events.first { $0.sourceEventID == "evt-open" }?.resolution,
                       .active, "and a missing fact is not a reason to close an open card")
    }

    /// Facts that contradict an older conclusion win: an open header overturns a merge that no
    /// longer holds (a reopened PR), and the same pass leaves every other field alone.
    func testAContradictingFactOverturnsAnOlderConclusion() throws {
        let suite = "ghpr-p63-overturn-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let account = MonitorAccountKey(endpoint: "", viewerNodeID: viewer.nodeID, login: viewer.login)
        let recorder = NotificationEventRecorder(store: NotificationEventStore(defaults: defaults))
        recorder.bind(account: account)
        recorder.record([notificationRecord(id: "evt-ci", resolution: .resolved(.merged))], at: now, account: account)

        recorder.applyResolution(
            [reference.identifier.lowercased(): NotificationCacheFacts(merged: false, closed: false)],
            at: now,
            account: account
        )

        XCTAssertEqual(recorder.ledger.events.first?.resolution, .active,
                       "the cache says the PR is open, so the merge no longer closes the card")
    }

    func testPartialCacheFactsDoNotEraseAnUnrelatedResolution() throws {
        let suite = "ghpr-p63-partial-facts-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let account = MonitorAccountKey(endpoint: "", viewerNodeID: viewer.nodeID, login: viewer.login)
        let recorder = NotificationEventRecorder(store: NotificationEventStore(defaults: defaults))
        recorder.bind(account: account)
        recorder.record([notificationRecord(id: "evt-ci", resolution: .resolved(.merged))], at: now, account: account)

        let cachedPR = makeMonitoredPR()
        var ciOnlyPR = cachedPR
        ciOnlyPR.headOID = "sha1"
        ciOnlyPR.setCheckpoint(
            MonitorSourceCheckpoint(ci: CheckpointCI(
                headOID: "sha1",
                checks: [CheckpointCheck(id: "build", origin: .checkRun, name: "build", status: "COMPLETED", conclusion: "FAILURE")]
            )),
            for: .ci
        )
        let facts = try XCTUnwrap(NotificationCacheFactsBuilder.facts(for: ciOnlyPR, capture: nil))
        recorder.applyResolution([reference.identifier.lowercased(): facts], at: now, account: account)

        XCTAssertEqual(recorder.ledger.events.first?.resolution, .resolved(.merged),
                       "CI-only facts cannot contradict the missing header's prior merge conclusion")
    }

    /// Facts belong to the account whose pass produced them, even when another account is bound.
    func testResolutionFactsStayWithTheAccountThatObservedThem() throws {
        let suite = "ghpr-p63-resolution-accounts-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let accountA = MonitorAccountKey(endpoint: "", viewerNodeID: "U_VIEWER_A", login: "a@example.com")
        let accountB = MonitorAccountKey(endpoint: "", viewerNodeID: "U_VIEWER_B", login: "b@example.com")
        let recorder = NotificationEventRecorder(store: NotificationEventStore(defaults: defaults))
        recorder.bind(account: accountB)
        recorder.record([notificationRecord(id: "evt-a", resolution: .active)], at: now, account: accountA)
        XCTAssertTrue(recorder.ledger.events.isEmpty, "A's record is on disk, not in B's bound ledger")

        recorder.applyResolution(
            [reference.identifier.lowercased(): NotificationCacheFacts(merged: true)],
            at: now,
            account: accountA
        )

        let ledger = NotificationEventStore(defaults: defaults)
        XCTAssertEqual(ledger.load(account: accountA).events.first?.resolution, .resolved(.merged))
        XCTAssertTrue(ledger.load(account: accountB).events.isEmpty, "B's ledger is untouched")
        XCTAssertTrue(recorder.ledger.events.isEmpty, "the bound (B) ledger is not rewritten")
    }

    func testRemindersCollapseItemsThatShareAnEventAndKeepDistinctEventsSeparate() {
        let shared = makeItem(id: "item-review", reason: .authoredPRReviewFeedback, action: .reviewFeedback, eventIDs: ["event-1"])
        let duplicate = makeItem(id: "item-tracked", reason: .explicitlyTracked, action: .reviewFeedback, eventIDs: ["event-1"])
        let other = makeItem(id: "item-ci", reason: .authoredPRCIFailure, action: .fixCI, eventIDs: ["event-2"])

        let collapsed = PRActivityEngine.reminders(from: [shared, duplicate])
        XCTAssertEqual(collapsed.count, 1, "Two items citing the same event are one reminder")
        XCTAssertEqual(Set(collapsed[0].itemIDs), Set([shared.id, duplicate.id]))
        XCTAssertEqual(collapsed[0].eventIDs, ["event-1"])

        let separate = PRActivityEngine.reminders(from: [shared, other])
        XCTAssertEqual(separate.count, 2, "A review and a CI failure stay separate reminders")
    }

    func testUnknownDeliveryOutcomeIsNotRetriedAutomatically() async {
        let channel = FakeDigestChannel(
            isAvailable: true,
            binding: [:],
            failure: SlackClientError.responseLost("timed out")
        )
        let (monitor, fake) = makeMonitor(configuration: .default, channels: [channel])
        await seedActionableItem(monitor, fake)

        monitor.runDigestForTesting()
        await waitForDelivery(channel)

        XCTAssertEqual(monitor.currentStateForTesting()?.digest.batches.first?.deliveries.first?.status, .unknown)

        now = now.addingTimeInterval(PRActivityMonitor.digestWindow + 60)
        let attemptsBefore = channel.attemptCount
        monitor.runDigestForTesting()
        try? await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(channel.attemptCount, attemptsBefore, "An unknown outcome is never retried automatically")
    }

    func testDeliveryRefusesAChangedTargetBinding() async {
        let channel = deliveredChannel(binding: ["workspace": "T_OLD", "user": "U_OLD"])
        let (monitor, fake) = makeMonitor(configuration: .default, channels: [channel])
        await seedActionableItem(monitor, fake)

        monitor.runDigestForTesting()
        // Binding changes between batch creation and delivery: the batch must not be
        // delivered to the new target.
        channel.binding = ["workspace": "T_NEW", "user": "U_NEW"]
        await waitForDelivery(channel)

        XCTAssertTrue(channel.deliveredBatches.isEmpty, "A batch bound to another target must never be delivered")
        XCTAssertEqual(monitor.currentStateForTesting()?.digest.batches.first?.deliveries.first?.status, .failed)
        XCTAssertNotNil(monitor.currentStateForTesting()?.digest.batches.first?.deliveries.first?.failureMessage)
    }

    func testDigestCapsEntriesAndReportsTheOmittedCount() async {
        let channel = deliveredChannel()
        let (monitor, fake) = makeMonitor(configuration: .default, channels: [channel])
        fake.discoveryOutcome = MonitorDiscoveryOutcome(
            discovered: (1...7).map { index in
                MonitorDiscoveryOutcome.DiscoveredReference(
                    prNodeID: "PR_\(index)",
                    reference: PullRequestReference(owner: "owner", repo: "repo", number: index),
                    title: "PR \(index)",
                    url: nil,
                    lifecycle: .open,
                    headOID: "sha1",
                    updatedAt: now,
                    origins: [.authored]
                )
            },
            coverage: MonitorDiscoveryCoverage(queries: [], attemptedAt: now)
        )
        fake.observationOutcome = MonitorSnapshotOutcome(
            observations: (1...7).map { index in
                MonitorPRObservation(
                    prNodeID: "PR_\(index)",
                    reference: PullRequestReference(owner: "owner", repo: "repo", number: index),
                    observations: [
                        observation(source: .reviews, payload: MonitorSourcePayload(reviews: []), prNodeID: "PR_\(index)")
                    ],
                    capturedHeadOID: nil,
                    capturedAt: now
                )
            },
            deferralReason: nil
        )
        await monitor.runPassForTesting()

        fake.observationOutcome = MonitorSnapshotOutcome(
            observations: (1...7).map { index in
                MonitorPRObservation(
                    prNodeID: "PR_\(index)",
                    reference: PullRequestReference(owner: "owner", repo: "repo", number: index),
                    observations: [
                        observation(
                            source: .reviews,
                            payload: MonitorSourcePayload(reviews: [review(id: "R_\(index)")]),
                            prNodeID: "PR_\(index)"
                        )
                    ],
                    capturedHeadOID: nil,
                    capturedAt: now
                )
            },
            deferralReason: nil
        )
        await monitor.runPassForTesting()
        XCTAssertEqual(monitor.currentStateForTesting()?.actionItems.count, 7)

        monitor.runDigestForTesting()
        await waitForDelivery(channel)

        let batch = try? XCTUnwrap(channel.deliveredBatches.first)
        XCTAssertEqual(batch?.entries.count, 5, "A digest shows at most five PRs")
        XCTAssertEqual(batch?.omittedEntryCount, 2)
        XCTAssertEqual(monitor.currentStateForTesting()?.events.count, 7, "Omitted entries stay in local history")
    }

    func testMutedPRIsCollectedButNotDelivered() async {
        let channel = deliveredChannel()
        let (monitor, fake) = makeMonitor(
            configuration: .default,
            channels: [channel],
            isMuted: { _ in true }
        )
        await seedActionableItem(monitor, fake)

        monitor.runDigestForTesting()
        try? await Task.sleep(nanoseconds: 200_000_000)

        XCTAssertTrue(channel.deliveredBatches.isEmpty, "A muted PR must not be delivered")
        XCTAssertEqual(monitor.currentStateForTesting()?.events.count, 1, "Muting must not stop collection")
    }

    func testDigestSkippedWhenNoChannelIsAvailable() async {
        let channel = FakeDigestChannel(isAvailable: false, binding: [:])
        let (monitor, fake) = makeMonitor(configuration: .default, channels: [channel])
        await seedActionableItem(monitor, fake)

        monitor.runDigestForTesting()
        try? await Task.sleep(nanoseconds: 200_000_000)

        XCTAssertTrue(channel.deliveredBatches.isEmpty)
        XCTAssertNil(monitor.currentStateForTesting()?.digest.lastAutoDigestAt, "An unavailable channel must not consume the window")
    }

    // MARK: - Store failure

    func testFailedDismissRetainsReminderAndPublishesErrorUntilRetryCommits() async throws {
        try await assertReminderWriteFailure(snooze: false)
    }

    func testFailedSnoozeRetainsReminderAndPublishesErrorUntilRetryCommits() async throws {
        try await assertReminderWriteFailure(snooze: true)
    }

    private func assertReminderWriteFailure(snooze: Bool) async throws {
        let channel = deliveredChannel()
        let store = PRActivityStore(directoryURL: directory)
        let (monitor, fake) = makeMonitor(store: store, channels: [channel])
        await seedActionableItem(monitor, fake)
        let before = try XCTUnwrap(monitor.snapshot.actionItems.first)
        XCTAssertEqual(before.state, .open)
        let savedDirectory = directory.appendingPathExtension("saved")
        try FileManager.default.moveItem(at: directory, to: savedDirectory)
        var restored = false
        defer {
            if !restored {
                try? FileManager.default.removeItem(at: directory)
                try? FileManager.default.moveItem(at: savedDirectory, to: directory)
            }
        }
        try Data("blocked directory".utf8).write(to: directory)
        now = now.addingTimeInterval(10)
        let until = now.addingTimeInterval(3600)
        if snooze {
            monitor.snooze(itemIDs: [before.id], until: until)
        } else {
            monitor.markHandled(itemIDs: [before.id])
        }
        XCTAssertEqual(monitor.snapshot.actionItems.first, before)
        XCTAssertEqual(monitor.currentStateForTesting()?.actionItems.first, before)
        XCTAssertFalse(monitor.snapshot.errorMessage?.isEmpty ?? true)
        XCTAssertTrue(channel.deliveredBatches.isEmpty)

        try FileManager.default.removeItem(at: directory)
        try FileManager.default.moveItem(at: savedDirectory, to: directory)
        restored = true
        now = now.addingTimeInterval(10)
        if snooze {
            monitor.snooze(itemIDs: [before.id], until: until)
        } else {
            monitor.markHandled(itemIDs: [before.id])
        }
        let committed = try XCTUnwrap(monitor.snapshot.actionItems.first)
        XCTAssertEqual(committed.state, snooze ? .snoozed : .handled)
        XCTAssertEqual(committed.stateUpdatedAt, now)
        XCTAssertEqual(committed.snoozedUntil, snooze ? until : nil)
        XCTAssertEqual(committed.coveredEventIDs, before.eventIDs)
        XCTAssertEqual(Set(committed.coveredEventIDs).count, committed.coveredEventIDs.count)
        XCTAssertEqual(monitor.snapshot.actionItems.count, 1)
        XCTAssertNil(monitor.snapshot.errorMessage)
        let account = try XCTUnwrap(monitor.snapshot.account)
        XCTAssertEqual(try store.load(account: account)?.actionItems, [committed])
        XCTAssertTrue(channel.deliveredBatches.isEmpty)
    }

    func testFailedPersistDoesNotAdvanceCommittedObservation() async throws {
        let unwritableDirectory = URL(fileURLWithPath: "/dev/null/ghpr-activity")
        let brokenStore = PRActivityStore(directoryURL: unwritableDirectory)
        let (monitor, fake) = makeMonitor(store: brokenStore)
        discoveredPR(fake)
        setObservation(fake, [
            observation(source: .header, payload: header()),
            observation(source: .reviews, payload: MonitorSourcePayload(reviews: [review()])),
        ])

        await monitor.runPassForTesting()

        let state = monitor.currentStateForTesting()
        XCTAssertTrue(
            state?.events.isEmpty ?? false,
            "A failed write must not commit the pass's events into memory"
        )
        XCTAssertTrue(
            state?.monitoredPRs.first?.checkpoint(for: .reviews) == nil,
            "A failed write must not commit the pass's checkpoints either"
        )
        XCTAssertNotNil(monitor.snapshot.errorMessage, "The failure must be visible instead of silently swallowed")
    }

    func testCorruptHistoryStopsMonitoringWithAnError() async throws {
        let store = PRActivityStore(directoryURL: directory)
        let key = MonitorAccountKey(endpoint: "", viewerNodeID: viewer.nodeID, login: viewer.login)
        try Data("{ broken".utf8).write(to: store.fileURL(for: key))

        let (monitor, fake) = makeMonitor(store: store)
        discoveredPR(fake)
        setObservation(fake, [observation(source: .header, payload: header())])

        await monitor.runPassForTesting()

        XCTAssertNil(monitor.currentStateForTesting(), "A corrupt history must not be replaced by a fresh empty state")
        XCTAssertNotNil(monitor.snapshot.errorMessage)
    }

    // MARK: - Helpers

    private func check(
        id: String,
        headOID: String?,
        conclusion: String?,
        name: String = "build",
        runID: String = "run-1",
        checkRunID: Int? = nil
    ) -> MonitorCheckRun {
        let databaseID = checkRunID.flatMap {
            MonitorCheckRun.checkRunDatabaseID(from: URL(string: "https://api.github.com/repos/o/r/check-runs/\($0)"))
        }
        return MonitorCheckRun(
            id: id,
            origin: .actionsJob,
            name: name,
            workflowName: "CI",
            runID: runID,
            runAttempt: headOID == "sha2" ? 2 : 1,
            headOID: headOID,
            status: "COMPLETED",
            conclusion: conclusion,
            url: nil,
            startedAt: now,
            completedAt: now,
            databaseID: databaseID
        )
    }

    private func makeStoredEvent(id: String) -> PRActivityEvent {
        PRActivityEvent(
            id: id,
            identityKey: "review:R_1:CHANGES_REQUESTED",
            kind: .reviewSubmitted,
            prNodeID: "PR_42",
            reference: reference,
            actor: "alice",
            actorNodeID: "U_ALICE",
            isFromViewer: false,
            subjectIsViewer: false,
            isBotActor: false,
            containsDirectMention: false,
            occurredAt: now,
            url: nil,
            revision: PRActivityRevision(headOID: "sha1", reviewID: "R_1"),
            sourceChangeSequence: 1
        )
    }

    private func makeItem(
        id: String,
        reason: PRActionReason,
        action: PRActionKind,
        eventIDs: [String],
        prNodeID: String = "PR_42",
        reference: PullRequestReference? = nil
    ) -> PRActionItem {
        PRActionItem(
            id: id,
            prNodeID: prNodeID,
            reference: reference ?? self.reference,
            reasons: [reason],
            actionKinds: [action],
            eventIDs: eventIDs,
            revision: .empty,
            state: .open,
            createdAt: now,
            stateUpdatedAt: now,
            snoozedUntil: nil,
            coveredEventIDs: [],
            evidenceURLs: []
        )
    }

    /// One rollup entry as the monitor captures it: the GraphQL identity, the REST `databaseID` an
    /// Actions job joins by, and the decision about whether it is required.
    private func rollupEntry(
        id: String,
        name: String = "build",
        databaseID: Int? = 900,
        isRequired: Bool?,
        headOID: String? = "sha1",
        conclusion: String = "FAILURE",
        origin: MonitorCheckRun.Origin = .checkRun
    ) -> MonitorCheckRun {
        MonitorCheckRun(
            id: id,
            origin: origin,
            name: name,
            workflowName: nil,
            runID: nil,
            runAttempt: nil,
            headOID: headOID,
            status: "COMPLETED",
            conclusion: conclusion,
            url: nil,
            startedAt: nil,
            completedAt: nil,
            isRequired: isRequired,
            databaseID: databaseID
        )
    }

    /// One Actions job as the monitor captures it: `id` is `job-<REST job id>`, and the `databaseID`
    /// the rollup joins on is the **check-run** id parsed from its `check_run_url` — two different numbers.
    private func jobEntry(
        id: String,
        checkRunID: Int,
        headOID: String? = "sha1"
    ) -> MonitorCheckRun {
        MonitorCheckRun(
            id: id,
            origin: .actionsJob,
            name: "build",
            workflowName: "CI",
            runID: "500",
            runAttempt: 1,
            headOID: headOID,
            status: "COMPLETED",
            conclusion: "FAILURE",
            url: URL(string: "https://api.github.com/repos/o/r/check-runs/\(checkRunID)"),
            startedAt: nil,
            completedAt: nil,
            isRequired: nil,
            databaseID: MonitorCheckRun.checkRunDatabaseID(
                from: URL(string: "https://api.github.com/repos/o/r/check-runs/\(checkRunID)")
            )
        )
    }

    /// A Saved Views CI capture as production builds it: `checks` and `evaluationChecks` hold only the
    /// standalone GraphQL checks/statuses from the rollup. Actions jobs are read separately and live
    /// only in the `.ci` observation — pass them through `ciObservation(jobs:)`, never in the capture.
    private func ciCapture(
        entries: [MonitorCheckRun],
        rollupState: String? = nil,
        head: String? = "sha1"
    ) -> MonitorCICapture {
        MonitorCICapture(
            prNodeID: "PR_42",
            headOID: head,
            rollupState: rollupState,
            checks: entries,
            evaluationChecks: entries
        )
    }

    /// The Actions jobs this pass's `.ci` observation read, keyed by PR node id, as the requiredness
    /// hop expects them (production keeps them out of the capture).
    private func ciObservation(jobs: [MonitorCheckRun], prNodeID: String = "PR_42") -> [String: [MonitorCheckRun]] {
        [prNodeID: jobs]
    }

    /// One pass's snapshot outcome for PR_42 as production shapes it: the standalone checks and the Actions
    /// jobs both ride in the `.ci` observation, while `captures` hold only the rollup's evaluation entries.
    private func ciOutcome(
        checks: [MonitorCheckRun],
        reviews: [MonitorReview]?,
        captures: [MonitorCICapture]
    ) -> MonitorSnapshotOutcome {
        var observations: [MonitorSourceObservation] = [
            observation(source: .header, payload: header()),
            observation(source: .ci, payload: MonitorSourcePayload(ci: MonitorCISnapshot(headOID: "sha1", checks: checks)))
        ]
        if let reviews {
            observations.append(observation(source: .reviews, payload: MonitorSourcePayload(reviews: reviews)))
        }
        return MonitorSnapshotOutcome(
            observations: [
                MonitorPRObservation(
                    prNodeID: "PR_42",
                    reference: reference,
                    observations: observations,
                    capturedHeadOID: "sha1",
                    capturedAt: now
                )
            ],
            captures: captures,
            deferralReason: nil
        )
    }

    /// A CI failure event naming the check the monitor saw — `check-…` for a GraphQL check run,
    /// `job-<REST id>` for an Actions job.
    private func ciFailureEvent(id: String, checkID: String) -> PRActivityEvent {
        PRActivityEvent(
            id: id,
            identityKey: "ci:\(checkID):failed",
            kind: .ciCheckFailed,
            prNodeID: "PR_42",
            reference: reference,
            actor: nil,
            actorNodeID: nil,
            isFromViewer: false,
            subjectIsViewer: false,
            isBotActor: false,
            containsDirectMention: false,
            occurredAt: now,
            url: nil,
            revision: PRActivityRevision(headOID: "sha1", checkID: checkID),
            sourceChangeSequence: 1
        )
    }

    private func makeMonitoredPR() -> MonitoredPR {
        MonitoredPR(
            prNodeID: "PR_42",
            reference: reference,
            origins: [.authored],
            lifecycle: .open,
            title: "Add feature",
            discoveredAt: now,
            lastObservedAt: now
        )
    }

    /// A stored notification row for `PR_42` with a chosen id and resolution, so a ledger test can
    /// seed a receipt that a later pass is expected to settle.
    private func notificationRecord(
        id: String,
        resolution: NotificationResolution,
        identity: String? = nil
    ) -> NotificationEvent {
        NotificationEvent(
            id: "PR_42|ci_failed|\(id)",
            sourceEventID: id,
            pr: NotificationEventPR(
                identity: identity ?? reference.identifier.lowercased(),
                url: URL(string: "https://github.com/owner/repo/pull/42")!,
                title: "Add feature",
                author: "alice"
            ),
            triggeredAt: now,
            reason: .ciFailed,
            ruleHit: "ci_failed",
            deliveries: [NotificationDeliveryRecord(channel: .macOS, outcome: .sent(receipt: "r-\(id)"))],
            resolution: resolution
        )
    }

    /// A stored event with a chosen id and kind, from a non-viewer actor, for the source-record tests.
    private func storedEvent(
        id: String,
        kind: PRActivityEventKind,
        prNodeID: String = "PR_42",
        reference: PullRequestReference? = nil
    ) -> PRActivityEvent {
        PRActivityEvent(
            id: id,
            identityKey: "\(kind.rawValue):\(id)",
            kind: kind,
            prNodeID: prNodeID,
            reference: reference ?? self.reference,
            actor: "alice",
            actorNodeID: "U_ALICE",
            isFromViewer: false,
            subjectIsViewer: false,
            isBotActor: false,
            containsDirectMention: false,
            occurredAt: now,
            url: nil,
            revision: PRActivityRevision(headOID: "sha1", reviewID: nil),
            sourceChangeSequence: 1
        )
    }

    /// A pull request row whose author is `author`, so a test can set `followedRow.author` to the
    /// viewer and prove `isSelf` is judged from the event actor instead.
    private func pullRequestAuthoredBy(_ author: String) -> PullRequest {
        PullRequest(
            id: 42, number: 42, title: "Add feature", author: author, authorAvatarURL: nil,
            repositoryOwner: "owner", repositoryName: "repo",
            url: URL(string: "https://github.com/owner/repo/pull/42")!,
            state: .open, isDraft: false, createdAt: now, updatedAt: now,
            mergedAt: nil, body: nil, conversationComments: [], lastCommitAt: now,
            headCommitOid: "sha1",
            reviewThreads: [], category: .authored, hasBaseConflicts: false, ciStatus: .success,
            checkSuccessCount: 1, checkFailureCount: 0, checkPendingCount: 0, githubCIState: "success",
            myLastReviewState: nil, myLastReviewAt: nil, reviewRequestedAt: nil,
            myThreadsAllResolved: false, approvalCount: 0, changesRequestedCount: 0, ciExtendedInfo: nil
        )
    }

    private func waitForDelivery(_ channel: FakeDigestChannel, timeout: TimeInterval = 2) async {
        let deadline = Date().addingTimeInterval(timeout)
        while channel.attemptCount == 0, Date() < deadline {
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        // Let the monitor's receipt bookkeeping finish.
        try? await Task.sleep(nanoseconds: 100_000_000)
    }

    private func waitUntil(_ condition: @escaping () -> Bool, timeout: TimeInterval = 2) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition(), Date() < deadline {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
    }
}

// MARK: - Fakes

private final class FakeMonitorAcquisition: MonitorAcquisitionProviding {
    var rateLimitHeadroom: RateLimitInfo = RateLimitInfo(limit: 5000, remaining: 5000, resetDate: Date())
    var viewerIdentity: MonitorViewerIdentity?
    var discoveryOutcome = MonitorDiscoveryOutcome(
        discovered: [],
        coverage: MonitorDiscoveryCoverage(queries: [], attemptedAt: Date())
    )
    var observationOutcome: MonitorSnapshotOutcome = .empty
    var discoveryError: Error?
    var onNextObservation: (@MainActor () -> Void)?

    init(viewer: MonitorViewerIdentity) {
        viewerIdentity = viewer
    }

    func fetchViewerIdentity() async throws -> MonitorViewerIdentity {
        guard let viewerIdentity else { throw MonitorTransportError.unauthorized }
        return viewerIdentity
    }

    func fetchMonitorDiscovery(scope: MonitorDiscoveryScope) async throws -> MonitorDiscoveryOutcome {
        if let discoveryError { throw discoveryError }
        return discoveryOutcome
    }

    func fetchMonitorObservations(
        for prs: [MonitoredPR],
        viewer: MonitorViewerIdentity,
        sources: Set<MonitorSourceKind>
    ) async -> MonitorSnapshotOutcome {
        let observe = onNextObservation
        onNextObservation = nil
        await observe?()
        return observationOutcome
    }
}

@MainActor
private final class FakeDigestChannel: PRActivityDigestChannel {
    let channel: DigestChannel = .macOS
    var isAvailable: Bool
    var binding: [String: String]
    var failure: Error?
    private(set) var deliveredBatches: [DigestBatch] = []
    private(set) var attemptCount = 0

    init(isAvailable: Bool, binding: [String: String], failure: Error? = nil) {
        self.isAvailable = isAvailable
        self.binding = binding
        self.failure = failure
    }

    var targetBinding: [String: String] { binding }

    func deliver(_ batch: DigestBatch) async throws -> DigestReceipt {
        attemptCount += 1
        if let failure { throw failure }
        deliveredBatches.append(batch)
        return DigestReceipt(channelID: "C_TEST", workspace: "T_TEST", messageTimestamp: "1.0", recipientUserID: "U_TEST")
    }
}

@MainActor
private final class SuspendingDigestChannel: PRActivityDigestChannel {
    let channel: DigestChannel = .macOS
    var isAvailable = true
    var binding: [String: String] = [:]
    private(set) var attemptCount = 0
    private var continuation: CheckedContinuation<DigestReceipt, Never>?

    var targetBinding: [String: String] { binding }

    func deliver(_ batch: DigestBatch) async throws -> DigestReceipt {
        attemptCount += 1
        return await withCheckedContinuation { continuation in
            self.continuation = continuation
        }
    }

    func resume(with receipt: DigestReceipt) {
        continuation?.resume(returning: receipt)
        continuation = nil
    }
}
