import XCTest
@testable import PRDashboard

/// The production path: a monitor pass goes in, a view's answer comes out.
///
/// These tests exist because a mapping that is only reachable from tests is not wired. Every case
/// here starts at `record(outcome:prs:at:)` — the same entry point `AppDelegate` installs on the
/// monitor — and reads the stage through the engine, not through a hand-built `PRSnapshot`.
@MainActor
final class SavedViewsRuntimeTests: XCTestCase {
    private let identifier = "SampleOrg/sampleorg#42"
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func capture(nodeID: String = "PR_42", checks: [MonitorCheckRun]) -> MonitorCICapture {
        MonitorCICapture(
            prNodeID: nodeID, headOID: "sha1", rollupState: "SUCCESS",
            checks: checks, evaluationChecks: checks,
            incompleteReason: nil, requirednessUnavailable: false
        )
    }

    private func check(_ id: String, conclusion: String) -> MonitorCheckRun {
        MonitorCheckRun(
            id: id, origin: .actionsJob, name: id, workflowName: "CI", runID: "9", runAttempt: 1,
            headOID: "sha1", status: "COMPLETED", conclusion: conclusion, url: nil,
            startedAt: nil, completedAt: nil, isRequired: true, databaseID: 1
        )
    }

    private func payload(for source: MonitorSourceKind, number: Int) -> MonitorSourcePayload {
        var payload = source == .header ? headerPayload(number: number) : MonitorSourcePayload()
        switch source {
        case .reviews:
            let approval = MonitorReview(
                id: "R\(number)", author: "bob", authorNodeID: nil, state: "APPROVED", body: "",
                url: nil, submittedAt: now, commitOID: "sha1"
            )
            payload.reviews = [approval]
            payload.latestOpinionatedReviews = [approval]
        case .reviewThreads:
            payload.reviewThreads = []
        case .reviewRequests:
            payload.reviewRequests = MonitorReviewRequestSnapshot(requests: [], events: [])
        case .conversationComments:
            payload.conversationComments = []
        default:
            break
        }
        return payload
    }

    private func headerPayload(number: Int = 42) -> MonitorSourcePayload {
        var payload = MonitorSourcePayload()
        payload.header = MonitorHeaderSnapshot(
            state: .open, isDraft: false, title: "A PR",
            url: URL(string: "https://github.com/SampleOrg/sampleorg/pull/\(number)"),
            headOID: "sha1", baseRefName: "main", headRefName: "feature",
            updatedAt: now, isArchived: false, mergeable: "MERGEABLE",
            mergeStateStatus: "CLEAN", reviewDecision: "APPROVED", headRefOID: "sha1"
        )
        return payload
    }

    private func fullObservation(number: Int = 42) -> MonitorPRObservation {
        MonitorPRObservation(
            prNodeID: "PR_\(number)",
            reference: PullRequestReference(owner: "SampleOrg", repo: "sampleorg", number: number),
            observations: MonitorSourceKind.allCases.map { source in
                MonitorSourceObservation(
                    source: source, isComplete: true, incompleteReason: nil,
                    payload: payload(for: source, number: number), observedAt: now
                )
            },
            capturedHeadOID: "sha1",
            capturedAt: now
        )
    }

    /// A complete pass over a PR GitHub neither approved nor asked a review for, and nobody reviewed:
    /// the one shape where `allowReadyWithoutReview` is the only thing standing between the PR and
    /// `.ready`. Every other fixture is approved, which makes the rule invisible.
    private func unreviewedOutcome(number: Int = 42) -> MonitorSnapshotOutcome {
        let header = MonitorHeaderSnapshot(
            state: .open, isDraft: false, title: "A PR",
            url: URL(string: "https://github.com/SampleOrg/sampleorg/pull/\(number)"),
            headOID: "sha1", baseRefName: "main", headRefName: "feature",
            updatedAt: now, isArchived: false, mergeable: "MERGEABLE",
            mergeStateStatus: "CLEAN", reviewDecision: nil, headRefOID: "sha1"
        )
        let observation = MonitorPRObservation(
            prNodeID: "PR_\(number)",
            reference: PullRequestReference(owner: "SampleOrg", repo: "sampleorg", number: number),
            observations: MonitorSourceKind.allCases.map { source -> MonitorSourceObservation in
                var payload = MonitorSourcePayload()
                switch source {
                case .header:
                    payload.header = header
                case .reviews:
                    payload.reviews = []
                    payload.latestOpinionatedReviews = []
                case .reviewThreads:
                    payload.reviewThreads = []
                case .reviewRequests:
                    payload.reviewRequests = MonitorReviewRequestSnapshot(requests: [], events: [])
                case .conversationComments:
                    payload.conversationComments = []
                default:
                    break
                }
                return MonitorSourceObservation(
                    source: source, isComplete: true, incompleteReason: nil,
                    payload: payload, observedAt: now
                )
            },
            capturedHeadOID: "sha1",
            capturedAt: now
        )
        return MonitorSnapshotOutcome(
            observations: [observation],
            captures: [capture(checks: [check("unit", conclusion: "SUCCESS")])],
            // A complete pass asks the Ready-timeline query, so the fixture must say it did — an
            // absent key is "this pass never asked", which leaves `timelineInspected == false` and
            // makes the PR's stage undecidable. `readyForReviewAt: nil` with `isComplete: true` is
            // "asked, no draft→ready event", so `.timeline` stays out of the gap set and the merge
            // sources remain whole; `isComplete: true` is load-bearing, not decoration.
            // `createdAt: now` is a second safeguard only: what keeps this fixture unblocked is the
            // missing requested reviewer (`needsReview == false`, `BlockerEngine.swift:434-446`),
            // so `unassignedReview` is never evaluated regardless of `createdAt`. If a future edit
            // adds a reviewer here, the wait must stay under 24h or the assertion below becomes 1.
            readyForReview: [identifier: MonitorReadyForReviewCapture(
                readyForReviewAt: nil, createdAt: now, isComplete: true, reason: nil
            )],
            deferralReason: nil
        )
    }

    private func pr(number: Int = 42, headOID: String? = "sha1", isDraft: Bool = false) -> MonitoredPR {
        MonitoredPR(
            prNodeID: "PR_\(number)",
            reference: PullRequestReference(owner: "SampleOrg", repo: "sampleorg", number: number),
            origins: [.authored],
            headOID: headOID,
            discoveredAt: now,
            lastObservedAt: now
        )
    }

    private func row(number: Int = 42, isDraft: Bool = false) -> LocalPRSnapshot {
        LocalPRSnapshot(
            id: number, section: .authored, repository: "SampleOrg/sampleorg", number: number,
            title: "A PR", author: "author", url: "https://github.com/SampleOrg/sampleorg/pull/\(number)",
            state: "open", isDraft: isDraft, isPinned: false, hasBaseConflicts: false,
            unresolvedCount: 0, ciStatus: nil, checkSuccessCount: 0, checkFailureCount: 0,
            checkPendingCount: 0, ciIsRunning: false, approvalCount: 0, changesRequestedCount: nil,
            myReviewStatus: nil, jiraTicket: nil, ciWorkflows: nil, updatedAt: now, mergedAt: nil
        )
    }

    /// A snapshot with the given rows in the given sections, and nothing else.
    private func localSnapshot(
        authored: [LocalPRSnapshot] = [], mentioned: [LocalPRSnapshot] = [], username: String? = "viewer"
    ) -> LocalSnapshot {
        LocalSnapshot(
            schemaVersion: LocalAPIProtocol.schemaVersion,
            generatedAt: now,
            app: LocalAppSnapshot(version: "1", build: "1", bundleIdentifier: "b"),
            auth: LocalAuthSnapshot(isAuthenticated: username != nil, username: username, method: "oauth"),
            refresh: LocalRefreshSnapshot(status: "idle", isLoading: false, lastUpdated: now, error: nil),
            rateLimit: LocalRateLimitSnapshot(limit: 5000, remaining: 4000, resetAt: now, isLow: false),
            summary: LocalSummarySnapshot(
                authored: authored.count, reviewRequests: 0, mentioned: mentioned.count,
                directMentions: 0, mergedLast24h: 0, totalUnresolved: 0, authoredUnresolved: 0,
                readyToMerge: 0, changesRequested: 0, ciFailing: 0, ciRunning: 0, waitingForMyReview: 0
            ),
            pullRequests: LocalPRSectionsSnapshot(
                authored: authored, reviewRequests: [], mentioned: mentioned,
                directMentions: [], mergedLast24h: []
            )
        )
    }

    private func view(id: String, rules: ViewBlockerRules) -> SavedViewDefinition {
        SavedViewDefinition(id: id, name: id, kind: .builtin, blockerRules: rules)
    }

    private func outcome(withObservation: Bool) -> MonitorSnapshotOutcome {
        MonitorSnapshotOutcome(
            observations: withObservation ? [fullObservation()] : [],
            captures: [capture(checks: [check("unit", conclusion: "SUCCESS")])],
            deferralReason: nil
        )
    }

    private func runtime(withPass: Bool) async -> SavedViewsRuntime {
        let subject = SavedViewsRuntime(coordinator: SavedViewsSnapshotCoordinator())
        guard withPass else { return subject }
        await subject.record(outcome: outcome(withObservation: true), prs: [pr()], at: now)
        return subject
    }

    func testBeforeAnyPassNothingIsClaimedReady() async {
        let subject = await runtime(withPass: false)
        let evaluations = subject.evaluations(
            headers: [row()], viewer: ViewerContext(login: "viewer"), now: now,
            calendar: Calendar(identifier: .gregorian)
        )

        let evaluation = evaluations[identifier]
        XCTAssertNotNil(evaluation, "a row the app shows is answered, even if only with 'unknown'")
        XCTAssertNotEqual(evaluation?.stageRaw, PRStage.ready.rawValue,
                          "no pass has read this PR, so it cannot be ready")
        let gaps = subject.snapshots(headers: [row()]).snapshots[identifier]?.incompleteSources ?? []
        XCTAssertTrue(gaps.contains(.reviews), "and the reason is stated, not hidden")
    }

    /// The whole chain, through the entry point the app installs on the monitor.
    func testAPassWithFullEvidenceReachesTheReadyStage() async {
        let subject = await runtime(withPass: true)
        let evaluations = subject.evaluations(
            headers: [row()], viewer: ViewerContext(login: "viewer"), now: now,
            calendar: Calendar(identifier: .gregorian)
        )

        XCTAssertEqual(evaluations[identifier]?.stageRaw, PRStage.ready.rawValue,
                       "blockers: \(evaluations[identifier]?.blockers.map(\.kind) ?? [])")
        XCTAssertEqual(evaluations[identifier]?.actorRaw, NextActor.none.rawValue)
        XCTAssertEqual(evaluations[identifier]?.blockers, [])
    }

    /// A capture the caller asked about a different head is not this pass's answer: the PR must
    /// fall back to "unknown", not carry the other head's CI.
    func testACaptureForAnotherHeadDoesNotBecomeThisPassAnswer() async {
        let subject = SavedViewsRuntime()
        await subject.record(outcome: outcome(withObservation: true), prs: [pr(headOID: "sha2")], at: now)

        let evaluations = subject.evaluations(
            headers: [row()], viewer: ViewerContext(login: "viewer"), now: now,
            calendar: Calendar(identifier: .gregorian)
        )

        XCTAssertNotEqual(evaluations[identifier]?.stageRaw, PRStage.ready.rawValue)
        let snapshot = subject.snapshots(headers: [row()]).snapshots[identifier]
        XCTAssertTrue(snapshot?.incompleteSources.contains(.ci) ?? false,
                      "CI for another head is not CI for this one")
    }

    /// Without a known viewer, "whose move" is a guess, so no evaluation is produced at all.
    func testWithoutAViewerNothingIsEvaluated() async {
        let subject = await runtime(withPass: true)
        XCTAssertEqual(subject.evaluations(headers: [row()], viewer: nil).count, 0)
    }

    /// The bridge half, on the app's own row: the engine's answer is what a view shows, and a PR
    /// with no evaluation still says `unknown` rather than borrowing a neighbour's.
    func testTheBridgeShowsTheEngineStageForItsOwnRowAndUnknownForOthers() async {
        let subject = await runtime(withPass: true)
        let rows = [row(), row(number: 43)]
        let evaluations = subject.evaluations(
            headers: rows, viewer: ViewerContext(login: "viewer"), now: now,
            calendar: Calendar(identifier: .gregorian)
        )
        let snapshot = LocalSnapshot(
            schemaVersion: LocalAPIProtocol.schemaVersion,
            generatedAt: now,
            app: LocalAppSnapshot(version: "1", build: "1", bundleIdentifier: "b"),
            auth: LocalAuthSnapshot(isAuthenticated: true, username: "viewer", method: "oauth"),
            refresh: LocalRefreshSnapshot(status: "idle", isLoading: false, lastUpdated: now, error: nil),
            rateLimit: LocalRateLimitSnapshot(limit: 5000, remaining: 4000, resetAt: now, isLow: false),
            summary: LocalSummarySnapshot(
                authored: 2, reviewRequests: 0, mentioned: 0, directMentions: 0,
                mergedLast24h: 0, totalUnresolved: 0, authoredUnresolved: 0, readyToMerge: 0,
                changesRequested: 0, ciFailing: 0, ciRunning: 0, waitingForMyReview: 0
            ),
            pullRequests: LocalPRSectionsSnapshot(
                authored: rows, reviewRequests: [], mentioned: [], directMentions: [], mergedLast24h: []
            )
        )

        // The same rows the app builds, through the same helper the provider uses.
        let headers = AppDelegate.displayRows(in: snapshot)
        XCTAssertEqual(headers.count, 2, "one row per PR across sections")

        let evaluation = SavedViewsBridge.evaluation(
            views: BuiltinViews.definitions,
            snapshot: snapshot,
            incompleteSources: [],
            evaluations: evaluations
        ).views.first { $0.id == BuiltinViews.authoredID }

        let prs = evaluation?.prs ?? []
        XCTAssertEqual(prs.count, 2)
        XCTAssertEqual(prs.first(where: { $0.number == 42 })?.stageRaw, PRStage.ready.rawValue,
                       "the PR this pass evaluated shows the engine's stage")
        XCTAssertNotEqual(prs.first(where: { $0.number == 43 })?.stageRaw, PRStage.ready.rawValue,
                          "and a PR this pass never read must not inherit its neighbour's verdict")
        XCTAssertEqual(prs.first(where: { $0.number == 43 })?.blockers.filter(\.isBlocking), [],
                       "nor a blocking item it did not earn")
    }

    /// The same PR, two views, two rule sets: the stages differ because the rules differ. Anything
    /// else would mean one view's configuration is quietly deciding another view's answer.
    func testTheSamePRTakesEachViewsOwnRules() async {
        let subject = SavedViewsRuntime()
        var draftRow = row(number: 42)
        draftRow = LocalPRSnapshot(
            id: draftRow.id, section: .authored, repository: draftRow.repository, number: draftRow.number,
            title: draftRow.title, author: draftRow.author, url: draftRow.url, state: draftRow.state,
            isDraft: true, isPinned: false, hasBaseConflicts: false, unresolvedCount: 0,
            ciStatus: nil, checkSuccessCount: 0, checkFailureCount: 0, checkPendingCount: 0,
            ciIsRunning: false, approvalCount: 0, changesRequestedCount: nil, myReviewStatus: nil,
            jiraTicket: nil, ciWorkflows: nil, updatedAt: now, mergedAt: nil
        )
        // The same PR in both views: authored and mentioned.
        let snapshot = localSnapshot(authored: [draftRow], mentioned: [draftRow])
        let strict = view(id: BuiltinViews.authoredID, rules: ViewBlockerRules(treatDraftAsBlocked: true))
        let lenient = view(id: BuiltinViews.mentionsID, rules: ViewBlockerRules(treatDraftAsBlocked: false))

        let evaluation = subject.evaluation(
            views: [strict, lenient], snapshot: snapshot,
            viewer: ViewerContext(login: "viewer"), now: now, calendar: Calendar(identifier: .gregorian)
        )

        let strictStage = evaluation.views.first { $0.id == BuiltinViews.authoredID }?.prs.first?.stageRaw
        let lenientStage = evaluation.views.first { $0.id == BuiltinViews.mentionsID }?.prs.first?.stageRaw
        XCTAssertEqual(strictStage, PRStage.blocked.rawValue, "this view treats a draft as blocked")
        XCTAssertEqual(lenientStage, PRStage.draft.rawValue, "this one leaves it as a draft")
        XCTAssertNotEqual(strictStage, lenientStage)
    }

    /// And a gap in one view does not follow that PR into another view. The data has to make the
    /// two views differ, otherwise a global union would pass this test too: one pass, #42 complete
    /// and trusted, #43 with its reviews read missing.
    func testAGapInOneViewDoesNotPolluteAnotherView() async {
        let subject = SavedViewsRuntime()
        // A draft, so the stage is unambiguous without inventing approvals.
        let draftRow = row(number: 42, isDraft: true)
        let plainRow = row(number: 43)
        let snapshot = localSnapshot(authored: [draftRow], mentioned: [plainRow])

        let outcome = MonitorSnapshotOutcome(
            observations: [
                fullObservation(number: 42),
                // #43: everything but the reviews read.
                MonitorPRObservation(
                    prNodeID: "PR_43",
                    reference: PullRequestReference(owner: "SampleOrg", repo: "sampleorg", number: 43),
                    observations: MonitorSourceKind.allCases.compactMap { source in
                        guard source != .reviews else { return nil }
                        return MonitorSourceObservation(
                            source: source, isComplete: true, incompleteReason: nil,
                            payload: payload(for: source, number: 43), observedAt: now
                        )
                    },
                    capturedHeadOID: "sha1", capturedAt: now
                ),
            ],
            captures: [
                capture(nodeID: "PR_42", checks: [check("unit", conclusion: "SUCCESS")]),
                capture(nodeID: "PR_43", checks: [check("unit", conclusion: "SUCCESS")]),
            ],
            deferralReason: nil
        )
        await subject.record(
            outcome: outcome,
            prs: [pr(number: 42, isDraft: true), pr(number: 43)],
            at: now
        )

        let authored = view(id: BuiltinViews.authoredID, rules: ViewBlockerRules(treatDraftAsBlocked: false))
        let mentioned = view(id: BuiltinViews.mentionsID, rules: ViewBlockerRules(treatDraftAsBlocked: false))
        let evaluation = subject.evaluation(
            views: [authored, mentioned], snapshot: snapshot,
            viewer: ViewerContext(login: "viewer"), now: now, calendar: Calendar(identifier: .gregorian)
        )

        let authoredView = try! XCTUnwrap(evaluation.views.first { $0.id == BuiltinViews.authoredID })
        let mentionedView = try! XCTUnwrap(evaluation.views.first { $0.id == BuiltinViews.mentionsID })

        XCTAssertEqual(authoredView.prs.map(\.number), [42])
        XCTAssertEqual(mentionedView.prs.map(\.number), [43])
        XCTAssertTrue(authoredView.incompleteSources.isEmpty,
                      "#42 was read in full this pass: \(authoredView.incompleteSources)")
        XCTAssertEqual(mentionedView.incompleteSources, [SourceKind.reviews.rawValue],
                       "#43's own gap is the only one it reports")

        // And the digest drawn from the same evaluation tells the same story: no gap note for one
        // view, a gap note naming reviews for the other.
        var options = SavedViewSummaryOptions(template: .standup)
        options.includeMerged = false
        let authoredDigest = SavedViewSummaryRenderer.render(
            summaryInput(authoredView, generatedAt: evaluation.generatedAt), options: options
        )
        let mentionedDigest = SavedViewSummaryRenderer.render(
            summaryInput(mentionedView, generatedAt: evaluation.generatedAt), options: options
        )
        XCTAssertFalse(authoredDigest.contains(SourceKind.reviews.rawValue),
                       "the digest for #42's view must not repeat another view's gap")
        XCTAssertTrue(mentionedDigest.contains(SourceKind.reviews.rawValue),
                      "and #43's digest names its own")
    }

    /// With no viewer, nothing is evaluated **and** every source stays unknown: an empty result
    /// must not be read as "all five sources were complete".
    func testWithoutAViewerSourcesStayUnknownRatherThanComplete() async {
        let subject = SavedViewsRuntime()
        let snapshot = localSnapshot(authored: [row()])
        let definition = view(id: BuiltinViews.authoredID, rules: ViewBlockerRules())

        let evaluation = subject.evaluation(
            views: [definition], snapshot: snapshot, viewer: nil, now: now,
            calendar: Calendar(identifier: .gregorian)
        )

        let authoredView = evaluation.views.first
        XCTAssertEqual(authoredView?.prs.first?.stageRaw, SavedViewsBridge.unknownStage)
        XCTAssertEqual(
            Set(authoredView?.incompleteSources ?? []).count, SourceKind.allCases.count,
            "unknown evidence must not be reported as complete just because nothing was evaluated"
        )
    }

    func testDerivedViewsExposeKnownMembersAndDistinguishAnUnreadRound() async throws {
        let subject = SavedViewsRuntime()
        let draft = row(number: 42, isDraft: true)
        let snapshot = localSnapshot(authored: [draft, row(number: 43)], mentioned: [draft])
        let drafts = view(id: BuiltinViews.draftsID, rules: ViewBlockerRules())
        let failing = view(id: BuiltinViews.ciFailingID, rules: ViewBlockerRules())
        let viewer = ViewerContext(login: "viewer")

        let unread = subject.evaluation(views: [drafts], snapshot: snapshot, viewer: viewer,
                                        now: now, openSetComplete: false)
        XCTAssertFalse(try XCTUnwrap(unread.views.first).membershipKnown)

        let collected = subject.evaluation(views: [drafts, failing], snapshot: snapshot, viewer: viewer,
                                           now: now, openSetComplete: true)
        XCTAssertEqual(collected.views[0].prs.map(\.number), [42])
        XCTAssertTrue(collected.views[0].membershipKnown)
        XCTAssertTrue(collected.views[1].membershipKnown)
        XCTAssertEqual(collected.views[1].prs, [])
        XCTAssertTrue(collected.views[1].incompleteSources.contains(SourceKind.ci.rawValue))
    }

    // MARK: - Builders used by the per-view tests

    private func summaryInput(_ view: SavedViewEvaluation, generatedAt: Date) -> SavedViewSummaryInput {
        SavedViewSummaryInput(
            viewID: view.id,
            viewName: view.name,
            kind: SavedViewKind(rawValue: view.kind) ?? .search,
            generatedAt: generatedAt,
            progress: view.progress,
            prs: view.prs.map { pr in
                SavedViewSummaryPR(
                    repository: pr.repository,
                    number: pr.number,
                    title: pr.title,
                    authorLogin: pr.authorLogin,
                    url: pr.url,
                    stageRaw: pr.stageRaw,
                    actorRaw: pr.actorRaw,
                    blockers: pr.blockers.map {
                        SavedViewSummaryBlocker(
                            kind: $0.kind, isBlocking: $0.isBlocking, severity: $0.severity,
                            count: $0.count, since: $0.since
                        )
                    },
                    updatedAt: pr.updatedAt,
                    mergedAt: pr.mergedAt
                )
            },
            incompleteSources: Set(view.incompleteSources.compactMap(SourceKind.init(rawValue:)))
        )
    }

    // MARK: - The one-PR detail page

    private func ciObservation(number: Int, jobs: [MonitorCheckRun]) -> MonitorPRObservation {
        var observation = fullObservation(number: number)
        observation.observations = observation.observations.map { source in
            guard source.source == .ci else { return source }
            var payload = source.payload ?? MonitorSourcePayload()
            payload.ci = MonitorCISnapshot(headOID: "sha1", checks: jobs, rollupState: nil)
            return MonitorSourceObservation(
                source: .ci, isComplete: true, incompleteReason: nil,
                payload: payload, observedAt: now
            )
        }
        return observation
    }

    /// The detail answer comes from the pass the list came from, and reads the pass's **evaluated**
    /// captures: the REST jobs come from the `.ci` observation (that is where they are read), and
    /// the rollup entries from the capture the pass accepted for this head.
    func testDetailJoinsTheSamePassFromTheObservationsThatCarryTheData() async throws {
        let subject = SavedViewsRuntime()
        let entry = MonitorCheckRun(
            id: "gql-1", origin: .checkRun, name: "unit", workflowName: nil, runID: nil,
            runAttempt: nil, headOID: "sha1", status: "COMPLETED", conclusion: "FAILURE",
            url: nil, startedAt: nil, completedAt: nil, isRequired: true, databaseID: 77
        )
        let job = MonitorCheckRun(
            id: "job-9", origin: .actionsJob, name: "unit", workflowName: "CI", runID: "9",
            runAttempt: 1, headOID: "sha1", status: "completed", conclusion: "failure",
            url: URL(string: "https://github.com/SampleOrg/sampleorg/runs/1"), startedAt: nil,
            completedAt: nil, databaseID: 77
        )
        var capture = self.capture(checks: [entry])
        capture.evaluationChecks = [entry]
        await subject.record(
            outcome: MonitorSnapshotOutcome(
                observations: [ciObservation(number: 42, jobs: [job])],
                captures: [capture],
                deferralReason: nil
            ),
            prs: [pr(number: 42)],
            at: now
        )

        let detail = try XCTUnwrap(subject.detail(repository: "SampleOrg/sampleorg", number: 42))
        XCTAssertEqual(detail.checks.items.map(\.name), ["unit"])
        XCTAssertEqual(detail.checks.items.first?.url?.absoluteString, "https://github.com/SampleOrg/sampleorg/runs/1")
        XCTAssertEqual(detail.checks.total, 1)
        XCTAssertEqual(detail.threads.total, 0, "the source was read and held nothing")
        XCTAssertEqual(detail.incompleteSources, [])
    }

    /// The wire asks by `owner/repo`. Matching the owner alone would answer for a same-numbered PR
    /// in another repository of the same owner — the same number, a different PR.
    func testDetailDoesNotAnswerForASameNumberedPRAfterTheLookupComparesOwnerOnly() async {
        let subject = SavedViewsRuntime()
        await subject.record(
            outcome: MonitorSnapshotOutcome(
                observations: [fullObservation(number: 42)],
                captures: [capture(checks: [])],
                deferralReason: nil
            ),
            prs: [pr(number: 42)],
            at: now
        )
        XCTAssertNotNil(subject.detail(repository: "SampleOrg/sampleorg", number: 42))
        XCTAssertNil(subject.detail(repository: "SampleOrg/other", number: 42), "same owner, same number, other repo")
        XCTAssertNil(subject.detail(repository: "SampleOrg/sampleorg", number: 43), "same repo, other number")
    }

    /// A capture the pass rejected for its head is not in `evaluated`, so its checks must not appear.
    func testACaptureRejectedForItsHeadIsNotShown() async {
        let subject = SavedViewsRuntime()
        await subject.record(
            outcome: MonitorSnapshotOutcome(
                observations: [fullObservation(number: 42)],
                captures: [capture(checks: [check("stale", conclusion: "FAILURE")])],
                deferralReason: nil
            ),
            prs: [pr(number: 42, headOID: "moved-on")],
            at: now
        )
        let detail = subject.detail(repository: "SampleOrg/sampleorg", number: 42)
        XCTAssertNil(detail?.checks.total, "checks for another head are not this PR's")
    }

    /// A partial read shows what it confirmed, and does not turn the number shown into the total.
    func testAPartialCheckReadKeepsItsItemsAndLeavesTheTotalUnknown() async {
        let subject = SavedViewsRuntime()
        var partial = capture(checks: [check("c1", conclusion: "FAILURE")])
        partial.incompleteReason = MonitorIncompleteReason(kind: .rateLimited, statusCode: 403, detail: nil)
        await subject.record(
            outcome: MonitorSnapshotOutcome(
                observations: [fullObservation(number: 42)],
                captures: [partial],
                deferralReason: nil
            ),
            prs: [pr(number: 42)],
            at: now
        )
        let detail = subject.detail(repository: "SampleOrg/sampleorg", number: 42)
        XCTAssertEqual(detail?.checks.items.map(\.name), ["c1"])
        XCTAssertNil(detail?.checks.total, "a stopped read cannot say how many checks exist")
        XCTAssertTrue(detail?.incompleteSources.contains(SavedViewAPISources.ci) == true)
    }

    /// A thread source the pass did not complete is unread, even when it carried the threads it saw.
    func testAnIncompleteThreadReadIsUnreadableNotEmpty() async {
        let subject = SavedViewsRuntime()
        var observation = fullObservation(number: 42)
        observation.observations = observation.observations.map { source in
            guard source.source == .reviewThreads else { return source }
            return MonitorSourceObservation(
                source: .reviewThreads, isComplete: false,
                incompleteReason: MonitorIncompleteReason(kind: .rateLimited, statusCode: 403, detail: nil),
                payload: source.payload, observedAt: now
            )
        }
        await subject.record(
            outcome: MonitorSnapshotOutcome(
                observations: [observation],
                captures: [capture(checks: [])],
                deferralReason: nil
            ),
            prs: [pr(number: 42)],
            at: now
        )
        let detail = subject.detail(repository: "SampleOrg/sampleorg", number: 42)
        XCTAssertNil(detail?.threads.total, "unread, not zero")
        XCTAssertTrue(detail?.incompleteSources.contains(SavedViewAPISources.reviewThreads) == true)
    }

    /// A pass that never covered the PR answers nothing, which the service turns into "unavailable".
    func testDetailForAPRThisPassNeverSawIsNil() async {
        let subject = SavedViewsRuntime()
        await subject.record(
            outcome: MonitorSnapshotOutcome(
                observations: [fullObservation(number: 42)],
                captures: [capture(checks: [])],
                deferralReason: nil
            ),
            prs: [pr(number: 42)],
            at: now
        )
        XCTAssertNil(subject.detail(repository: "SampleOrg/sampleorg", number: 43))
    }

    /// With no snapshot, `generatedAt` is when this answer was built, and `lastSyncedAt` says
    /// nothing was synced. Epoch here would claim the data is from 1970 while the same payload says
    /// it was never synced — two answers to one question, and the reader believes the date.
    func testAnAnswerDoesNotMakeAnUncollectedOrStaleViewFresh() async {
        let subject = SavedViewsRuntime()
        let snapshot = localSnapshot(authored: [row()])
        let definition = view(id: BuiltinViews.authoredID, rules: ViewBlockerRules())
        let viewer = ViewerContext(login: "viewer")
        let collectedAt = now.addingTimeInterval(-600)

        let cold = subject.evaluation(views: [definition], snapshot: snapshot, viewer: viewer)
        XCTAssertNil(cold.views.first?.lastSyncedAt, "the snapshot can exist before a successful collection")
        let cached = subject.evaluation(views: [definition], snapshot: snapshot, viewer: viewer,
                                        openSetComplete: false, lastCollectionAt: collectedAt)
        XCTAssertEqual(cached.views.first?.lastSyncedAt, collectedAt)
        XCTAssertEqual(cached.generatedAt, snapshot.generatedAt)
        XCTAssertNotEqual(cached.views.first?.lastSyncedAt, cached.generatedAt)
    }

    func testWithNoSnapshotGeneratedAtIsNowAndLastSyncedIsNil() async {
        let subject = SavedViewsRuntime()
        let definition = view(id: BuiltinViews.authoredID, rules: ViewBlockerRules())

        let evaluation = subject.evaluation(
            views: [definition], snapshot: nil, viewer: ViewerContext(login: "viewer"),
            now: now, calendar: Calendar(identifier: .gregorian)
        )

        XCTAssertEqual(evaluation.generatedAt, now)
        XCTAssertNil(evaluation.views.first?.lastSyncedAt, "nothing was synced, and the field says so")
    }

    // MARK: - Views use the profile's defaults (Codex #38: Views vs Team Ops disagreed)

    /// The production disagreement this closes: the same PR, evaluated by Team Ops under the
    /// profile's `allowReadyWithoutReview`, and by a view that set nothing. The view must inherit the
    /// profile's rule — an unreviewed PR is `.ready` here exactly as Team Ops calls it — or the app
    /// shows one verdict in the panel and another in the Team Ops panel for the same pull request.
    func testAViewFallBackToProfileDefaultsAgreesWithTeamOpsOnTheSamePR() async throws {
        let subject = SavedViewsRuntime()
        await subject.record(outcome: unreviewedOutcome(), prs: [pr()], at: now)
        let profile = Profile(
            id: "team-sampleorg", name: "SampleOrg", kind: .team,
            views: [view(id: BuiltinViews.authoredID, rules: ViewBlockerRules())],
            defaultBlockerRules: BlockerRules(allowReadyWithoutReview: true)
        )

        let evaluation = subject.evaluation(
            views: profile.views, snapshot: localSnapshot(authored: [row()]),
            viewer: ViewerContext(login: "viewer"),
            profileRules: profile.defaultBlockerRules,
            now: now, calendar: Calendar(identifier: .gregorian)
        )
        let stage = evaluation.views.first?.prs.first?.stageRaw
        XCTAssertEqual(stage, PRStage.ready.rawValue,
                       "the view left the rule unset, so the profile's `allowReadyWithoutReview` applies")

        // Team Ops evaluates the same PR through the same rules; the two surfaces must agree: it is
        // ready, not blocked.
        let mapped = try XCTUnwrap(subject.snapshots(headers: [row()]).snapshots[identifier])
        let teamOps = TeamOpsAggregator.summary(TeamOpsInput(
            profileID: profile.id,
            teamContext: TeamContext(memberSource: .manual, members: [TeamMemberEntry(login: "alice")]),
            allPRs: [mapped],
            openSetComplete: true,
            visiblePRIDs: [PRKey(mapped)],
            visibleMembershipKnown: true,
            rules: profile.defaultBlockerRules,
            syncOutcome: .notAttempted,
            now: now,
            calendar: Calendar(identifier: .gregorian)
        ))
        // Compare the whole `CardCount`, not `.number`: if this ever goes undecidable the failure
        // says `.incomplete` on the spot, instead of `nil` — which is what hid today's fixture gap.
        XCTAssertEqual(teamOps.cards.blocked, .value(0), "Team Ops does not consider it blocked either")
        XCTAssertEqual(teamOps.cards.readyToMerge.number, 1, "and it counts it as ready")
    }

    /// The complement: an explicit view override still wins over the profile. A view that says
    /// "require a review even if the profile does not" must stay `.inReview`, proving the fallback
    /// is a fallback and not a substitution.
    func testAnExplicitViewOverrideBeatsTheStricterProfileDefault() async {
        let subject = SavedViewsRuntime()
        await subject.record(outcome: unreviewedOutcome(), prs: [pr()], at: now)
        let profileRules = BlockerRules(allowReadyWithoutReview: true)
        let strict = view(id: BuiltinViews.authoredID,
                          rules: ViewBlockerRules(allowReadyWithoutReview: false))

        let evaluation = subject.evaluation(
            views: [strict], snapshot: localSnapshot(authored: [row()]),
            viewer: ViewerContext(login: "viewer"),
            profileRules: profileRules,
            now: now, calendar: Calendar(identifier: .gregorian)
        )
        let stage = evaluation.views.first?.prs.first?.stageRaw
        XCTAssertNotEqual(stage, PRStage.ready.rawValue,
                          "the view set `allowReadyWithoutReview: false`, which overrides the profile")
        XCTAssertEqual(stage, PRStage.inReview.rawValue)
    }

    // MARK: - Milestone membership

    private func milestoneRow(
        number: Int,
        repository: String = "SampleOrg/sampleorg",
        milestoneTitle: String?,
        milestoneKnown: Bool? = true
    ) -> LocalPRSnapshot {
        var row = LocalPRSnapshot(
            id: number, section: .authored, repository: repository, number: number,
            title: "A PR", author: "author", url: "https://github.com/\(repository)/pull/\(number)",
            state: "open", isDraft: false, isPinned: false, hasBaseConflicts: false,
            unresolvedCount: 0, ciStatus: nil, checkSuccessCount: 0, checkFailureCount: 0,
            checkPendingCount: 0, ciIsRunning: false, approvalCount: 0, changesRequestedCount: nil,
            myReviewStatus: nil, jiraTicket: nil, ciWorkflows: nil, updatedAt: now, mergedAt: nil
        )
        row.milestoneTitle = milestoneTitle
        row.milestoneKnown = milestoneKnown
        return row
    }

    private func milestoneView(
        id: String = "release", repo: String = "SampleOrg/sampleorg", title: String = "v2.4", number: Int? = nil
    ) -> SavedViewDefinition {
        SavedViewDefinition(
            id: id, name: id, kind: .milestone,
            source: SavedViewSource(milestone: MilestoneBinding(repo: repo, title: title, number: number))
        )
    }

    private func milestoneCopy(
        number: Int, title: String, isDraft: Bool, updatedAt: Date
    ) -> LocalPRSnapshot {
        var copy = LocalPRSnapshot(
            id: number, section: .authored, repository: "SampleOrg/sampleorg", number: number,
            title: "A PR", author: "author", url: "https://github.com/SampleOrg/sampleorg/pull/\(number)",
            state: "open", isDraft: isDraft, isPinned: false, hasBaseConflicts: false,
            unresolvedCount: 0, ciStatus: nil, checkSuccessCount: 0, checkFailureCount: 0,
            checkPendingCount: 0, ciIsRunning: false, approvalCount: 0, changesRequestedCount: nil,
            myReviewStatus: nil, jiraTicket: nil, ciWorkflows: nil, updatedAt: updatedAt, mergedAt: nil
        )
        copy.milestoneTitle = title
        copy.milestoneKnown = true
        return copy
    }

    /// The aggregate must be judged from the winning observation, not the first copy `allRows` kept.
    ///
    /// The same pull request appears twice: an older draft copy written first, and a newer non-draft
    /// copy after it. `allRows` keeps the first (stale draft) per spelling, so an evaluation that
    /// mapped from `allRows` would judge the draft header and read the draft stage. Using the builder's
    /// winning (newer, non-draft) header must never surface the draft stage.
    func testTheMilestoneEvaluationJudgesTheNewestCopyNotTheStaleDraft() {
        let staleDraft = milestoneCopy(number: 1, title: "v2.4", isDraft: true, updatedAt: now)
        let newerClean = milestoneCopy(
            number: 1, title: "v2.4", isDraft: false, updatedAt: now.addingTimeInterval(60)
        )
        let snapshot = localSnapshot(authored: [staleDraft, newerClean])
        let definition = BuiltinViews.definitions.first { $0.id == BuiltinViews.milestonesID }!

        let milestone = SavedViewsRuntime().evaluation(
            views: [definition], snapshot: snapshot, viewer: ViewerContext(login: "viewer")
        ).views.first { $0.id == BuiltinViews.milestonesID }

        XCTAssertEqual(milestone?.prs.map(\.number), [1], "the duplicate collapses to one member")
        XCTAssertNotEqual(milestone?.prs.first?.stageRaw, PRStage.draft.rawValue,
                          "the aggregate is judged from the newer non-draft copy, not the stale draft")
    }

    /// The title alone is not enough: a same-named milestone in another repository is another
    /// milestone, and a sibling milestone in the same repository is not this one.
    func testAMilestoneViewMatchesOnlyItsRepositoryAndTitle() {
        let snapshot = localSnapshot(authored: [
            milestoneRow(number: 1, milestoneTitle: "v2.4"),
            milestoneRow(number: 2, milestoneTitle: "v2.5"),
            milestoneRow(number: 3, repository: "SampleOrg/other", milestoneTitle: "v2.4")
        ])

        let rows = SavedViewsBridge.membershipRows(of: milestoneView(), in: snapshot)

        XCTAssertEqual(rows?.map(\.number), [1])
    }

    /// "No milestone" is a fact worth excluding on; "not collected" is not. Without the evidence
    /// bit, a pull request that moved off the milestone would keep matching forever.
    func testAMilestoneViewExcludesAConfirmedAbsenceButAnUnansweredRowMakesItUnknown() {
        let answered = localSnapshot(authored: [
            milestoneRow(number: 1, milestoneTitle: "v2.4"),
            milestoneRow(number: 2, milestoneTitle: nil)
        ])
        XCTAssertEqual(SavedViewsBridge.membershipRows(of: milestoneView(), in: answered)?.map(\.number), [1],
                       "a pull request the read says has no milestone is not a member")

        let unanswered = localSnapshot(authored: [
            milestoneRow(number: 1, milestoneTitle: "v2.4"),
            milestoneRow(number: 2, milestoneTitle: nil, milestoneKnown: nil)
        ])
        XCTAssertNil(SavedViewsBridge.membershipRows(of: milestoneView(), in: unanswered),
                     "one unread row makes the whole view unknown, never 'not a member'")
    }

    /// The upgrade path, straight through the real converter.
    ///
    /// A cache written before `milestoneEvidence` existed holds a title and no answer. Reading that
    /// title as an answer would put the original bug back for one round: a pull request whose
    /// milestone was removed on GitHub would keep matching until the next detail fetch landed.
    /// The factory has to carry the title as a label and the question as unanswered, and the view
    /// has to treat the round as unknown rather than as a membership.
    func testALegacyCachedTitleWithoutEvidenceReachesTheViewAsUnknown() throws {
        // The shape an older build actually wrote: the key is absent, not an explicit null.
        let legacy = try decodeLegacyPullRequest(title: "v2.4")
        XCTAssertEqual(legacy.githubMilestone?.title, "v2.4", "the label is still there")
        XCTAssertNil(legacy.milestoneEvidence, "and the answer is not")

        let snapshot = LocalSnapshotFactory.makeSnapshot(
            input: LocalSnapshotInput(
                appVersion: "1.9.0",
                buildVersion: "41",
                bundleIdentifier: "com.xiaocang.PRDashboard",
                authState: .empty,
                prList: PRList(lastUpdated: now, pullRequests: [legacy], isLoading: false, error: nil),
                rateLimitInfo: .empty,
                pinnedPRIdentifiers: [],
                minimumApprovalsForReadyToMerge: 1,
                refreshStatus: "idle",
                refreshError: nil
            ),
            now: now
        )
        let row = try XCTUnwrap(snapshot.pullRequests.authored.first)
        XCTAssertEqual(row.id, 1)
        XCTAssertEqual(row.milestoneTitle, "v2.4", "the old title is kept as a label to show")
        XCTAssertNil(row.milestoneKnown, "an old cache is not an answer")
        XCTAssertNil(SavedViewsBridge.membershipRows(of: milestoneView(), in: snapshot),
                     "the view must read the round as unknown, not as a membership")

        // The positive control: the same row with an answer does reach the view, so the `nil` above
        // is about the missing evidence and not about a chain that never matches anything.
        var answered = legacy
        answered.milestoneEvidence = .known
        let answeredSnapshot = LocalSnapshotFactory.makeSnapshot(
            input: LocalSnapshotInput(
                appVersion: "1.9.0",
                buildVersion: "41",
                bundleIdentifier: "com.xiaocang.PRDashboard",
                authState: .empty,
                prList: PRList(lastUpdated: now, pullRequests: [answered], isLoading: false, error: nil),
                rateLimitInfo: .empty,
                pinnedPRIdentifiers: [],
                minimumApprovalsForReadyToMerge: 1,
                refreshStatus: "idle",
                refreshError: nil
            ),
            now: now
        )
        XCTAssertEqual(SavedViewsBridge.membershipRows(of: milestoneView(), in: answeredSnapshot)?.map(\.number),
                       [1])
    }

    /// One pull request as an older build's cache wrote it: a milestone title, no evidence key.
    private func decodeLegacyPullRequest(title: String) throws -> PullRequest {
        var pr = PullRequest(
            id: 1, number: 1, title: "A PR", author: "author", authorAvatarURL: nil,
            repositoryOwner: "SampleOrg", repositoryName: "sampleorg",
            url: URL(string: "https://github.com/SampleOrg/sampleorg/pull/1")!,
            state: .open, isDraft: false, createdAt: now, updatedAt: now, mergedAt: nil,
            body: nil, conversationComments: [], lastCommitAt: now, headCommitOid: "abc123",
            reviewThreads: [], category: .authored, hasBaseConflicts: false,
            ciStatus: .success, checkSuccessCount: 0, checkFailureCount: 0, checkPendingCount: 0,
            githubCIState: "SUCCESS", myLastReviewState: nil, myLastReviewAt: nil,
            reviewRequestedAt: nil, myThreadsAllResolved: false, approvalCount: 0,
            changesRequestedCount: 0, ciExtendedInfo: nil
        )
        pr.githubMilestone = GitHubMilestone(title: title)
        let encoded = try JSONEncoder().encode(pr)
        var object = try XCTUnwrap(try JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        object.removeValue(forKey: "milestoneEvidence")
        return try JSONDecoder().decode(PullRequest.self, from: JSONSerialization.data(withJSONObject: object))
    }

    func testAMilestoneViewForARepositoryWithNoTrackedRowsIsUnknownNotEmpty() {
        let snapshot = localSnapshot(authored: [milestoneRow(number: 1, milestoneTitle: "v2.4")])

        XCTAssertNil(SavedViewsBridge.membershipRows(of: milestoneView(repo: "SampleOrg/never-collected"),
                                                     in: snapshot),
                     "nothing tracked from that repository says nothing about its milestones")
    }

    /// A snapshot written before the field existed carries no evidence, and must read as unknown
    /// rather than as a confident absence.
    func testASnapshotRowWithoutMilestoneFieldsDecodesAsUnknown() throws {
        let encoded = try JSONEncoder().encode(milestoneRow(number: 1, milestoneTitle: "v2.4"))
        var object = try XCTUnwrap(try JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        object.removeValue(forKey: "milestoneTitle")
        object.removeValue(forKey: "milestoneKnown")

        let decoded = try JSONDecoder().decode(
            LocalPRSnapshot.self,
            from: JSONSerialization.data(withJSONObject: object)
        )

        XCTAssertNil(decoded.milestoneKnown, "an old file answered nothing")
        let snapshot = localSnapshot(authored: [decoded])
        XCTAssertNil(SavedViewsBridge.membershipRows(of: milestoneView(), in: snapshot))
    }
}
