import XCTest
@testable import PRDashboard

/// Milestone counters, at the seam between what GitHub reported and what a view reports.
///
/// The interesting failures here are all the same one: a number that nobody read being displayed as
/// a number. So the tests are mostly about absence — an unread count, an unfetched view, a failed
/// refresh — and each of them has to survive as absence rather than become a zero. The rest are
/// about a second way to be wrong: presenting one milestone's counts as another's.
@MainActor
final class SavedViewMilestonesTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_700_000_000)

    private nonisolated func summary(
        merged: Int? = 3, open: Int? = 5, closedUnmerged: Int? = 1,
        title: String = "1.6", dueOn: Date? = nil, listTruncated: Bool = false,
        fetchedAt: Date? = Date(timeIntervalSince1970: 1_700_000_000)
    ) -> MilestoneSummary {
        MilestoneSummary(
            repoFullName: "SampleOrg/sampleorg", number: 82, title: title, state: .open, dueOn: dueOn,
            openCount: open, mergedCount: merged, closedUnmergedCount: closedUnmerged,
            listTruncated: listTruncated, fetchedAt: fetchedAt
        )
    }

    private nonisolated func milestoneView(
        id: String = "release", repo: String = "SampleOrg/sampleorg", number: Int? = 82
    ) -> SavedViewDefinition {
        SavedViewDefinition(
            id: id, name: id, kind: .milestone,
            source: SavedViewSource(milestone: MilestoneBinding(repo: repo, title: "1.6", number: number))
        )
    }

    // MARK: - Carrying the numbers

    func testTheThreeCountsAreCarriedWithoutRecomputation() {
        let progress = SavedViewMilestoneProgress(summary: summary(merged: 3, open: 5, closedUnmerged: 1))
        XCTAssertEqual(progress.repository, "SampleOrg/sampleorg")
        XCTAssertEqual(progress.title, "1.6")
        XCTAssertEqual(progress.mergedCount, 3)
        XCTAssertEqual(progress.openCount, 5)
        XCTAssertEqual(progress.closedUnmergedCount, 1)
        XCTAssertEqual(progress.denominator, 8)
        XCTAssertEqual(progress.completion, 3.0 / 8.0)
        XCTAssertEqual(progress.fetchedAt, now, "the reading keeps the time it was read")
    }

    /// Closed-without-merging is reported and stays outside the denominator: giving up on a PR does
    /// not move a milestone towards done.
    func testClosedUnmergedIsReportedButNotCountedTowardsProgress() {
        let withGiveUps = SavedViewMilestoneProgress(summary: summary(merged: 3, open: 5, closedUnmerged: 9))
        let without = SavedViewMilestoneProgress(summary: summary(merged: 3, open: 5, closedUnmerged: 0))
        XCTAssertEqual(withGiveUps.completion, without.completion)
        XCTAssertEqual(withGiveUps.denominator, without.denominator)
        XCTAssertEqual(withGiveUps.closedUnmergedCount, 9)
    }

    /// One unread count makes both the denominator and the percentage unknown — never a smaller
    /// denominator, and never 0%.
    func testAnUnknownCountLeavesBothTheDenominatorAndThePercentageUnknown() {
        for (merged, open) in [(nil, 5), (3, nil), (nil, nil)] as [(Int?, Int?)] {
            let progress = SavedViewMilestoneProgress(summary: summary(merged: merged, open: open))
            XCTAssertNil(progress.completion, "merged=\(String(describing: merged)) open=\(String(describing: open))")
            XCTAssertNil(progress.denominator, "merged=\(String(describing: merged)) open=\(String(describing: open))")
        }
    }

    /// Both halves known but an empty milestone: there is no share to report, and 0/0 is not 0%.
    func testAnEmptyMilestoneHasNoPercentage() {
        let progress = SavedViewMilestoneProgress(summary: summary(merged: 0, open: 0))
        XCTAssertEqual(progress.denominator, 0)
        XCTAssertNil(progress.completion)
    }

    /// The third field being unknown says nothing about the first two: progress still shows.
    func testAnUnknownClosedUnmergedCountDoesNotHideKnownProgress() {
        let known = SavedViewMilestoneProgress(summary: summary(merged: 3, open: 5, closedUnmerged: nil))
        XCTAssertEqual(known.mergedCount, 3)
        XCTAssertEqual(known.openCount, 5)
        XCTAssertNil(known.closedUnmergedCount)
        XCTAssertEqual(known.denominator, 8)
        XCTAssertEqual(known.completion, 3.0 / 8.0)
    }

    /// Truncating the displayed list must not move any counter: they come from `totalCount`, so the
    /// flag is presentation only.
    func testATruncatedListChangesNoCount() {
        let truncated = SavedViewMilestoneProgress(summary: summary(listTruncated: true))
        let whole = SavedViewMilestoneProgress(summary: summary(listTruncated: false))
        XCTAssertEqual(truncated.mergedCount, whole.mergedCount)
        XCTAssertEqual(truncated.openCount, whole.openCount)
        XCTAssertEqual(truncated.closedUnmergedCount, whole.closedUnmergedCount)
        XCTAssertEqual(truncated.completion, whole.completion)
    }

    // MARK: - What the cache will hand to a request

    func testOnlyViewsThatWereReadReportCounters() {
        let cache = SavedViewMilestoneCache()
        let read = milestoneView(id: "read")
        // A different milestone: two views on the *same* one share a reading on purpose.
        let unread = milestoneView(id: "unread", number: 99)
        cache.store(SavedViewMilestoneProgress(summary: summary()), key: "SampleOrg/sampleorg#82", at: now)

        let progress = cache.progress(for: [read, unread], now: now)
        XCTAssertEqual(Set(progress.keys), ["read"])
        XCTAssertNil(progress["unread"], "an unfetched view is unavailable, not 0%")
    }

    func testANonMilestoneViewIsNeverGivenCounters() {
        let cache = SavedViewMilestoneCache()
        let builtin = SavedViewDefinition(id: "mine", name: "mine", kind: .builtin)
        cache.store(SavedViewMilestoneProgress(summary: summary()), key: "SampleOrg/sampleorg#82", at: now)
        XCTAssertTrue(cache.progress(for: [builtin], now: now).isEmpty)
    }

    /// The cache is keyed by the milestone, so pointing a view at another milestone cannot show the
    /// previous one's numbers — and the freshness window must not delay reading the new binding.
    func testChangingTheBindingDropsTheOldCountsAndIsReadAtOnce() {
        let cache = SavedViewMilestoneCache()
        let before = milestoneView(id: "release", number: 82)
        cache.store(SavedViewMilestoneProgress(summary: summary()), key: "SampleOrg/sampleorg#82", at: now)

        let after = milestoneView(id: "release", number: 99)
        XCTAssertTrue(cache.progress(for: [after], now: now).isEmpty,
                      "the old milestone's counts do not describe the new one")
        XCTAssertEqual(cache.definitionsNeedingRefresh([after], now: now).map(\.id), ["release"],
                       "and a fresh reading of the old milestone is no reason to wait")
    }

    /// Two views bound to the same milestone are the same question, asked twice.
    func testTwoViewsBoundToTheSameMilestoneShareOneRead() async {
        final class Counter: @unchecked Sendable {
            private let lock = NSLock()
            private var value = 0
            func bump() { lock.lock(); value += 1; lock.unlock() }
            var count: Int { lock.lock(); defer { lock.unlock() }; return value }
        }
        let counter = Counter()
        let runtime = SavedViewsRuntime()
        let first = milestoneView(id: "release")
        let second = milestoneView(id: "release-team", number: 82)

        await runtime.refreshMilestones([first, second], now: now) { _, _ in
            counter.bump()
            return summary()
        }

        XCTAssertEqual(counter.count, 1)
        let progress = runtime.milestoneCache.progress(for: [first, second], now: now)
        XCTAssertEqual(Set(progress.keys), ["release", "release-team"])
    }

    /// A response that was already in flight when the binding changed lands under the milestone it
    /// answered for, and cannot become the new binding's answer.
    func testALateResponseForTheOldBindingDoesNotFeedTheNewOne() async {
        let runtime = SavedViewsRuntime()
        let old = milestoneView(id: "release", number: 82)
        // The refresh for the old binding completes; the view then moves to 99.
        await runtime.refreshMilestones([old], now: now) { _, _ in summary(merged: 3, open: 5) }
        let moved = milestoneView(id: "release", number: 99)

        XCTAssertTrue(runtime.milestoneCache.progress(for: [moved], now: now).isEmpty)
        XCTAssertEqual(runtime.milestoneCache.entries["SampleOrg/sampleorg#82"]?.progress.mergedCount, 3,
                       "the old reading is still filed under the old milestone")
    }

    // MARK: - Refresh

    func testOnlyMilestoneViewsWithARepositoryAndNumberAreFetched() {
        let cache = SavedViewMilestoneCache()
        let titleOnly = milestoneView(id: "titleonly", number: nil)
        let malformedRepo = milestoneView(id: "malformed", repo: "sampleorg", number: 82)
        let fine = milestoneView(id: "fine")

        let wanted = cache.definitionsNeedingRefresh([titleOnly, malformedRepo, fine], now: now)
        XCTAssertEqual(wanted.map(\.id), ["fine"],
                       "a title is display-only and may have been renamed; only the number is a key")
    }

    func testAFreshReadingIsNotFetchedAgainButAnOldOneIs() async {
        let cache = SavedViewMilestoneCache()
        let view = milestoneView()
        cache.store(SavedViewMilestoneProgress(summary: summary()), key: "SampleOrg/sampleorg#82", at: now)

        XCTAssertTrue(cache.definitionsNeedingRefresh([view], now: now.addingTimeInterval(60)).isEmpty)
        XCTAssertEqual(
            cache.definitionsNeedingRefresh(
                [view], now: now.addingTimeInterval(SavedViewMilestoneCache.maxAge + 1)
            ).map(\.id),
            ["release"]
        )
    }

    func testRefreshStoresWhatItRead() async {
        let runtime = SavedViewsRuntime()
        let view = milestoneView()
        await runtime.refreshMilestones([view], now: now) { repo, number in
            XCTAssertEqual(repo, "SampleOrg/sampleorg")
            XCTAssertEqual(number, 82)
            return summary()
        }

        let progress = runtime.milestoneCache.progress(for: [view], now: now)
        XCTAssertEqual(progress["release"]?.mergedCount, 3)
        XCTAssertEqual(runtime.milestoneCache.fetchedAt(for: [view])["release"], now)
    }

    /// A failed read must not overwrite good numbers, and must not be recorded as a reading of zero.
    func testAFailedRefreshKeepsThePreviousNumbersAndTheirTimestamp() async {
        let runtime = SavedViewsRuntime()
        let view = milestoneView()
        await runtime.refreshMilestones([view], now: now) { _, _ in summary(merged: 7, open: 3) }
        XCTAssertEqual(runtime.milestoneCache.entries["SampleOrg/sampleorg#82"]?.progress.mergedCount, 7)

        let later = now.addingTimeInterval(SavedViewMilestoneCache.maxAge + 1)
        await runtime.refreshMilestones([view], now: later) { _, _ in throw URLError(.timedOut) }

        let entry = runtime.milestoneCache.entries["SampleOrg/sampleorg#82"]
        XCTAssertEqual(entry?.progress.mergedCount, 7, "the old reading stands; it is not replaced by zeroes")
        XCTAssertEqual(entry?.fetchedAt, now, "and it keeps its own timestamp, so it is visibly older")
    }

    func testAFirstRefreshThatFailsLeavesTheViewUnknown() async {
        let runtime = SavedViewsRuntime()
        let view = milestoneView()
        await runtime.refreshMilestones([view], now: now) { _, _ in throw URLError(.timedOut) }
        XCTAssertTrue(runtime.milestoneCache.progress(for: [view], now: now).isEmpty)
    }

    /// The counters reach the model the service renders, and a view that was never read keeps
    /// reporting nothing rather than a zero.
    func testEvaluationCarriesCollectedCountersAndLeavesUnreadViewsEmpty() async {
        let runtime = SavedViewsRuntime()
        let read = milestoneView(id: "read")
        let unread = milestoneView(id: "unread", number: 99)
        await runtime.refreshMilestones([read], now: now) { _, _ in summary() }

        let evaluation = runtime.evaluation(
            views: [read, unread], snapshot: nil, viewer: nil, now: now
        )
        XCTAssertEqual(evaluation.views.first { $0.id == "read" }?.progress?.mergedCount, 3)
        XCTAssertNil(evaluation.views.first { $0.id == "unread" }?.progress)
    }

    /// The boundary is the definition: a label whose threshold is never tested is a label nobody
    /// knows the edge of. Exactly at the window counts as old; one second short does not.
    func testTheStalenessBoundaryIsPinned() {
        let readAt = now
        let exactly = readAt.addingTimeInterval(SavedViewMilestoneCache.staleAfter)
        let justUnder = exactly.addingTimeInterval(-1)
        XCTAssertEqual(SavedViewMilestoneCache.staleness(fetchedAt: readAt, answeredAt: exactly), true)
        XCTAssertEqual(SavedViewMilestoneCache.staleness(fetchedAt: readAt, answeredAt: justUnder), false)
        XCTAssertNil(SavedViewMilestoneCache.staleness(fetchedAt: nil, answeredAt: exactly),
                     "unknown reading time is not 'not old'")
    }

    // MARK: - The real entry point

    private nonisolated func service(_ evaluation: SavedViewsEvaluation) -> SavedViewsService {
        SavedViewsService(
            evaluate: { evaluation },
            search: { _ in
                .failure(.dataUnavailable(details: LocalAPIErrorDetails(
                    viewID: nil, repository: nil, milestone: nil, cachedAt: nil, stale: nil
                )))
            },
            detail: { _ in
                SavedViewAPIDetailBuilder.detail(checks: [], threads: [])
            }
        )
    }

    /// Jonathan's interception: the milestone command used to stop at the membership gate before it
    /// could report counters that were already known. This walks the production path — runtime, its
    /// bridge, the service — instead of hand-building an evaluation with membership known.
    func testAMilestoneAnswersCountsWithoutClaimingMembership() throws {
        let runtime = SavedViewsRuntime()
        let view = milestoneView(id: "release")
        let counting = expectation(description: "counters collected")
        Task { @MainActor in
            await runtime.refreshMilestones([view], now: now) { _, _ in summary(merged: 3, open: 5) }
            counting.fulfill()
        }
        wait(for: [counting], timeout: 5)

        // No snapshot: a milestone view's membership comes from a GitHub search this build does not
        // perform, so the production bridge reports it as unknown — which is the case under test.
        let evaluation = runtime.evaluation(
            views: [view], snapshot: nil, viewer: ViewerContext(login: "viewer"), now: now
        )
        XCTAssertFalse(evaluation.views[0].membershipKnown)

        let subject = service(evaluation)
        let request = LocalAPIRequest(
            command: "milestone_summary", repository: nil, number: nil, review: nil,
            viewKind: nil, viewID: view.id, query: nil, milestone: nil, filters: nil,
            detailLevel: nil, scope: nil, limit: nil, includeMerged: nil, includeLocalNote: nil,
            template: nil, refresh: nil
        )
        let response = subject.respond(to: request, command: .milestoneSummary)

        guard let payload = response.milestone, response.ok else {
            XCTFail("counts that were read must be answerable: \(response.error?.message ?? "no error")")
            return
        }
        XCTAssertEqual(payload.mergedCount, 3)
        XCTAssertEqual(payload.openCount, 5)
        XCTAssertEqual(payload.fetchedAt, now, "with the reading's own time")
        XCTAssertEqual(payload.stale, false)
        XCTAssertEqual(payload.membershipKnown, false, "counts known, members not")
        XCTAssertTrue(payload.stageCounts.isEmpty)
        XCTAssertTrue(payload.risks.isEmpty)
        XCTAssertTrue(payload.blockingPrs.isEmpty)
        // No snapshot means every source is a gap: with no member list there is nothing the details
        // could be complete against. The fixture records this same set, so the two cannot drift.
        let everySource = Set(SourceKind.allCases.map(\.rawValue))
        XCTAssertEqual(Set(payload.incompleteSources), everySource, "\(payload.incompleteSources)")
        XCTAssertEqual(payload.incompleteSources.count, everySource.count, "no source listed twice")
    }

    /// The gate was relaxed for the counter command only: a command that needs the members must still
    /// refuse rather than answer from an empty list.
    func testACommandThatNeedsTheMembersStillRefusesForAMilestoneView() async {
        let runtime = SavedViewsRuntime()
        let view = milestoneView(id: "release")
        await runtime.refreshMilestones([view], now: now) { _, _ in summary() }
        let evaluation = runtime.evaluation(
            views: [view], snapshot: nil, viewer: ViewerContext(login: "viewer"), now: now
        )
        let subject = service(evaluation)
        let request = LocalAPIRequest(
            command: "view_query", repository: nil, number: nil, review: nil,
            viewKind: nil, viewID: view.id, query: nil, milestone: nil, filters: nil,
            detailLevel: nil, scope: nil, limit: nil, includeMerged: nil, includeLocalNote: nil,
            template: nil, refresh: nil
        )
        let response = subject.respond(to: request, command: .viewQuery)
        XCTAssertEqual(response.error?.code, "data_unavailable")
    }

    // MARK: - Staleness is visible

    /// An old reading says how old it is, in the output people read. `lastSyncedAt` cannot stand in:
    /// that is when the PR list was read, not when these counters were.
    func testAnOldReadingIsRenderedWithItsReadingTime() throws {
        let readAt = Date(timeIntervalSince1970: 1_700_000_000)
        let stale = SavedViewAPIMilestone(
            generatedAt: readAt.addingTimeInterval(SavedViewMilestoneCache.maxAge + 60),
            repository: "SampleOrg/sampleorg", title: "1.6", dueOn: nil,
            mergedCount: 3, openCount: 5, closedUnmergedCount: 1,
            fetchedAt: readAt, stale: true,
            stageCounts: [:], risks: [], blockingPrs: [], incompleteSources: []
        )
        let text = try SavedViewCLI.render(
            .success(milestone: stale), for: SavedViewCLICommand.milestone(
                target: "release", risksOnly: true, format: .table, limit: nil, refresh: false
            )
        )
        XCTAssertTrue(text.contains("counts read 2023-11-14T22:13:20Z"), text)
    }

    /// Only a reader that actually looked at the members may report "no risks". Unknown says so;
    /// absent says nothing at all and must not be borrowed as "none".
    func testOnlyAKnownMembershipMaySayThereAreNoRisks() throws {
        func render(_ membership: Bool?) throws -> String {
            let payload = SavedViewAPIMilestone(
                generatedAt: now, repository: "SampleOrg/sampleorg", title: "1.6", dueOn: nil,
                mergedCount: 3, openCount: 5, closedUnmergedCount: 1,
                fetchedAt: now, stale: false, membershipKnown: membership,
                stageCounts: [:], risks: [], blockingPrs: [], incompleteSources: []
            )
            return try SavedViewCLI.render(
                .success(milestone: payload), for: SavedViewCLICommand.milestone(
                    target: "release", risksOnly: true, format: .table, limit: nil, refresh: false
                )
            )
        }
        XCTAssertTrue(try render(true).contains("Risks: none"))
        let unknown = try render(false)
        XCTAssertFalse(unknown.contains("Risks: none"))
        XCTAssertTrue(unknown.contains("Membership unknown"))
        let absent = try render(nil)
        XCTAssertFalse(absent.contains("Risks: none"), "a missing flag is unknown, never complete")
        XCTAssertTrue(absent.contains("Membership unknown"), "and it says so, rather than reading as empty")
    }

    /// The table path, all four cells: only a known membership may render a member list, and an
    /// unknown one must not borrow either of the two "there is nothing" sentences.
    func testTheMilestoneTableOnlyAppearsWhenMembershipIsKnown() throws {
        func render(
            _ membership: Bool?, items: [SavedViewAPIItem] = [], gaps: [String] = []
        ) throws -> String {
            let payload = SavedViewAPIMilestone(
                generatedAt: now, repository: "SampleOrg/sampleorg", title: "1.6", dueOn: nil,
                mergedCount: 3, openCount: 5, closedUnmergedCount: 1,
                fetchedAt: now, stale: false, membershipKnown: membership,
                stageCounts: [:], risks: [], blockingPrs: items, incompleteSources: gaps
            )
            return try SavedViewCLI.render(
                .success(milestone: payload), for: SavedViewCLICommand.milestone(
                    target: "release", risksOnly: false, format: .table, limit: nil, refresh: false
                )
            )
        }

        for membership in [false, nil] as [Bool?] {
            let text = try render(membership)
            XCTAssertTrue(text.contains("Membership unknown"), text)
            XCTAssertTrue(text.contains("3/8 merged"), "the counts are still the answer: \(text)")
            XCTAssertFalse(text.contains("No pull requests."), "unknown must not claim there are none")
            XCTAssertFalse(text.contains("Risks: none"))
        }

        // Known membership and nothing to show: now all three sentences are true statements. They
        // live in one test on purpose — each may only appear when the membership is known, so one
        // payload shape keeps them from being changed apart.
        let empty = try render(true)
        XCTAssertTrue(empty.contains("No pull requests."), empty)
        XCTAssertTrue(empty.contains("Risks: none"))
        XCTAssertFalse(empty.contains("PR details incomplete"), "nothing is missing here")
        // The mirror of the cells above: those loop over the unknown values and check the positive
        // sentence appears. Without this line, making the unknown sentence unconditional would print
        // it next to "Risks: none" — a known membership denying itself — and stay green.
        XCTAssertFalse(empty.contains("Membership unknown"), "a known membership is not unknown")

        // And with a member, the table appears.
        let item = SavedViewAPIItem(
            repository: "SampleOrg/sampleorg", number: 7, title: "Fix 7", authorLogin: "alice",
            url: URL(string: "https://github.com/SampleOrg/sampleorg/pull/7")!,
            stage: "blocked", primaryActor: "author", blockers: [], updatedAt: now
        )
        XCTAssertTrue(try render(true, items: [item]).contains("#7"), "a known member is listed")

        // The third sentence that needs a known membership: the detail gaps. Unknown does not print
        // them (there is no member list to be complete against); known names them.
        for membership in [false, nil] as [Bool?] {
            let text = try render(membership, gaps: ["ci", "reviews"])
            XCTAssertFalse(text.contains("PR details incomplete"), text)
        }
        let knownWithGaps = try render(true, gaps: ["ci", "reviews"])
        XCTAssertTrue(knownWithGaps.contains("PR details incomplete: ci, reviews"))
        // The mirror again, on this cell rather than the empty one: a fix that let the unknown
        // sentence print whenever there are gaps would look well-meaning and would say
        // "Membership unknown" next to a complete member list. Only this line notices.
        XCTAssertFalse(knownWithGaps.contains("Membership unknown"), knownWithGaps)
    }

    /// A fresh reading says nothing extra: the field is evidence of age, not decoration.
    func testAFreshReadingIsRenderedWithoutAReadingTime() throws {
        let readAt = Date(timeIntervalSince1970: 1_700_000_000)
        let fresh = SavedViewAPIMilestone(
            generatedAt: readAt.addingTimeInterval(60),
            repository: "SampleOrg/sampleorg", title: "1.6", dueOn: nil,
            mergedCount: 3, openCount: 5, closedUnmergedCount: 1,
            fetchedAt: readAt, stale: false,
            stageCounts: [:], risks: [], blockingPrs: [], incompleteSources: []
        )
        let text = try SavedViewCLI.render(
            .success(milestone: fresh), for: SavedViewCLICommand.milestone(
                target: "release", risksOnly: true, format: .table, limit: nil, refresh: false
            )
        )
        XCTAssertFalse(text.contains("counts read"), text)
        XCTAssertTrue(text.contains("3/8 merged (38%)"), text)
    }
}

/// Quick input for the milestone field: the titles this app has already collected.
///
/// The pool is the snapshot itself, so every test here is really about one question — whether a
/// title is something the collection actually *answered* for that repository, as opposed to a
/// title kept for display or a milestone from a different repository.
@MainActor
final class MilestoneSuggestionsTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_700_000_000)

    private func row(
        number: Int,
        repository: String = "SampleOrg/sampleorg",
        section: LocalPRSection = .authored,
        milestoneTitle: String?,
        milestoneKnown: Bool? = true
    ) -> LocalPRSnapshot {
        var row = LocalPRSnapshot(
            id: number, section: section, repository: repository, number: number,
            title: "A PR", author: "author", url: "https://github.com/\(repository)/pull/\(number)",
            state: "open", isDraft: false, isPinned: false, hasBaseConflicts: false,
            unresolvedCount: 0, ciStatus: nil, checkSuccessCount: 0, checkFailureCount: 0,
            checkPendingCount: 0, ciIsRunning: false, approvalCount: 0, changesRequestedCount: nil,
            myReviewStatus: nil, jiraTicket: nil, ciWorkflows: nil, updatedAt: now,
            mergedAt: section == .merged ? now : nil
        )
        row.milestoneTitle = milestoneTitle
        row.milestoneKnown = milestoneKnown
        return row
    }

    private func snapshot(
        authored: [LocalPRSnapshot] = [],
        mentioned: [LocalPRSnapshot] = [],
        merged: [LocalPRSnapshot] = []
    ) -> LocalSnapshot {
        LocalSnapshot(
            schemaVersion: LocalAPIProtocol.schemaVersion,
            generatedAt: now,
            app: LocalAppSnapshot(version: "1", build: "1", bundleIdentifier: "b"),
            auth: LocalAuthSnapshot(isAuthenticated: true, username: "viewer", method: "oauth"),
            refresh: LocalRefreshSnapshot(status: "idle", isLoading: false, lastUpdated: now, error: nil),
            rateLimit: LocalRateLimitSnapshot(limit: 5000, remaining: 4000, resetAt: now, isLow: false),
            summary: LocalSummarySnapshot(
                authored: authored.count, reviewRequests: 0, mentioned: mentioned.count,
                directMentions: 0, mergedLast24h: merged.count, totalUnresolved: 0,
                authoredUnresolved: 0, readyToMerge: 0, changesRequested: 0, ciFailing: 0,
                ciRunning: 0, waitingForMyReview: 0
            ),
            pullRequests: LocalPRSectionsSnapshot(
                authored: authored, reviewRequests: [], mentioned: mentioned,
                directMentions: [], mergedLast24h: merged
            )
        )
    }

    func testOnlyTheNamedRepositorysTitlesAreOffered() {
        let subject = snapshot(authored: [
            row(number: 1, milestoneTitle: "v2.4"),
            row(number: 2, repository: "SampleOrg/other", milestoneTitle: "v9.9")
        ])
        XCTAssertEqual(MilestoneSuggestions.titles(in: subject, repository: "sampleorg/SAMPLEORG"), ["v2.4"],
                       "the repository is matched the way filtering compares it, case-insensitively")
        XCTAssertEqual(MilestoneSuggestions.titles(in: subject, repository: "SampleOrg/other"), ["v9.9"])
        XCTAssertEqual(MilestoneSuggestions.titles(in: subject, repository: "SampleOrg/absent"), [])
        XCTAssertEqual(MilestoneSuggestions.titles(in: subject, repository: "  "), [],
                       "an empty repository field has nothing to offer")
    }

    func testTitlesAreDeduplicatedCaseInsensitivelyAndSorted() {
        let subject = snapshot(authored: [
            row(number: 1, milestoneTitle: "v2.5"),
            row(number: 2, milestoneTitle: "V2.4"),
            row(number: 3, milestoneTitle: "v2.4")
        ])
        XCTAssertEqual(MilestoneSuggestions.titles(in: subject, repository: "SampleOrg/sampleorg"), ["V2.4", "v2.5"],
                       "one suggestion per milestone, keeping the spelling first seen, in a stable order")
    }

    func testAnUnansweredTitleIsNotOffered() {
        let subject = snapshot(authored: [
            row(number: 1, milestoneTitle: "v2.4", milestoneKnown: true),
            row(number: 2, milestoneTitle: "kept-for-display", milestoneKnown: nil),
            row(number: 3, milestoneTitle: "stale-after-a-rejection", milestoneKnown: false)
        ])
        XCTAssertEqual(MilestoneSuggestions.titles(in: subject, repository: "SampleOrg/sampleorg"), ["v2.4"],
                       "a title kept for display is not something the collection answered")
    }

    func testACollectedMergedPullRequestContributesItsTitle() {
        let subject = snapshot(merged: [row(number: 7, section: .merged, milestoneTitle: "api-2.4.1")])
        XCTAssertEqual(MilestoneSuggestions.titles(in: subject, repository: "SampleOrg/sampleorg"), ["api-2.4.1"],
                       "the pool is every collected section, so a milestone only a merged PR carried is still offered")
    }
}
