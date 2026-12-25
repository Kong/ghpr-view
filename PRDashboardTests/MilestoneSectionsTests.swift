import XCTest
@testable import PRDashboard

/// `#59`: the `builtin-milestones` aggregate is a pure function of what the app already knows.
/// Every case here is an answer that would look plausible if it were guessed instead of read.
final class MilestoneSectionsTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_700_000_000)
    private func day(_ offset: Double) -> Date { t0.addingTimeInterval(offset * 86_400) }

    private func row(
        _ number: Int,
        repository: String = "SampleOrg/sampleorg",
        state: String = "OPEN",
        milestone: String? = "3.10.0",
        evidenceKnown: Bool? = true,
        updatedAt: Date? = nil,
        section: LocalPRSection = .authored
    ) -> LocalPRSnapshot {
        LocalPRSnapshot(
            id: number, section: section, repository: repository, number: number,
            title: "Fix \(number)", author: "alice",
            url: "https://github.com/\(repository)/pull/\(number)", state: state,
            isDraft: false, isPinned: false, hasBaseConflicts: false, unresolvedCount: 0,
            ciStatus: nil, checkSuccessCount: 0, checkFailureCount: 0, checkPendingCount: 0,
            ciIsRunning: false, approvalCount: 0, changesRequestedCount: 0,
            myReviewStatus: nil, jiraTicket: nil, milestoneTitle: milestone,
            milestoneKnown: evidenceKnown, ciWorkflows: nil,
            updatedAt: updatedAt ?? t0, mergedAt: nil
        )
    }

    private func progress(
        _ repository: String,
        _ title: String,
        dueOn: Date? = nil,
        openCount: Int? = nil,
        state: MilestoneSummary.State? = nil
    ) -> SavedViewMilestoneProgress {
        SavedViewMilestoneProgress(
            repository: repository, title: title, dueOn: dueOn,
            state: state, mergedCount: nil, openCount: openCount
        )
    }

    // MARK: - One observation per pull request

    func testANewerMergedObservationOutvotesAnOlderOpenOneInEitherOrder() {
        let olderOpen = row(1, state: "OPEN", updatedAt: t0)
        let newerMerged = row(1, state: "MERGED", updatedAt: day(1))
        for rows in [[olderOpen, newerMerged], [newerMerged, olderOpen]] {
            let result = MilestoneSections.build(rows: rows)
            XCTAssertEqual(result.sections.count, 0, "a merged pull request is not work left in a milestone")
        }
    }

    func testANewerClearedMilestoneOutvotesAnOlderTitleInEitherOrder() {
        let olderFiled = row(1, milestone: "3.10.0", updatedAt: t0)
        let newerCleared = row(1, milestone: nil, updatedAt: day(1))
        for rows in [[olderFiled, newerCleared], [newerCleared, olderFiled]] {
            let result = MilestoneSections.build(rows: rows)
            XCTAssertEqual(result.sections.count, 0, "a cleared milestone is not a section")
            XCTAssertEqual(result.unplacedRowCount, 0, "a cleared answer is an answer")
        }
    }

    func testACollectionRoundBreaksAnUpdatedAtTie() {
        let earlier = row(1, state: "OPEN", updatedAt: t0)
        let later = row(1, state: "MERGED", updatedAt: t0)
        let result = MilestoneSections.build(
            rows: [later, earlier],
            observationRound: { $0.state.caseInsensitiveCompare("MERGED") == .orderedSame ? 2 : 1 }
        )
        XCTAssertEqual(result.sections.count, 0, "the later round wins the tie, whatever order it arrived in")
    }

    func testAKnownRoundBeatsAnUnknownOneOnATie() {
        let unknown = row(1, state: "MERGED", updatedAt: t0)
        let known = row(1, state: "OPEN", updatedAt: t0)
        let result = MilestoneSections.build(
            rows: [unknown, known],
            observationRound: { $0.state.caseInsensitiveCompare("OPEN") == .orderedSame ? 3 : nil }
        )
        XCTAssertEqual(result.sections.flatMap { $0.rows.map(\.number) }, [1])
    }

    // MARK: - What may be in a section

    func testOnlyOpenRowsAreMembers() {
        let result = MilestoneSections.build(rows: [
            row(1),
            row(2, state: "MERGED"),
            row(3, state: "CLOSED")
        ])
        XCTAssertEqual(result.sections.count, 1)
        XCTAssertEqual(result.sections[0].rows.map(\.number), [1])
    }

    func testARowWhoseMilestoneEvidenceNeverAnsweredIsUnplacedNotFiled() {
        // `milestoneKnown == nil` is an older cache: its title is a display label, not an answer.
        let result = MilestoneSections.build(rows: [
            row(1),
            row(2, milestone: "3.10.0", evidenceKnown: nil)
        ])
        XCTAssertEqual(result.sections.flatMap { $0.rows.map(\.number) }, [1])
        XCTAssertEqual(result.unplacedRowCount, 1, "an unreadable row is reported, not guessed at")
    }

    func testAConfirmedNoMilestoneAnswerIsNotUnplaced() {
        // `confirmedNone` is an answer: the row simply belongs to no milestone.
        let result = MilestoneSections.build(rows: [
            row(1),
            row(2, milestone: nil, evidenceKnown: true)
        ])
        XCTAssertEqual(result.sections.flatMap { $0.rows.map(\.number) }, [1])
        XCTAssertEqual(result.unplacedRowCount, 0)
    }

    func testTheSamePullRequestFromTwoSectionsAppearsOnce() {
        let authored = row(7, section: .authored)
        let reviews = row(7, section: .review)
        let result = MilestoneSections.build(rows: [authored, reviews])
        XCTAssertEqual(result.sections.count, 1)
        XCTAssertEqual(result.sections[0].rows.count, 1)
    }

    func testRepositorySpellingIsNotAnIdentity() {
        let result = MilestoneSections.build(rows: [
            row(1, repository: "SampleOrg/sampleorg"),
            row(1, repository: "SAMPLEORG/SampleOrg")
        ])
        XCTAssertEqual(result.sections.count, 1)
        XCTAssertEqual(result.sections[0].rows.count, 1)
        XCTAssertEqual(result.sections[0].repository, "SampleOrg/sampleorg", "the first spelling is the one shown")
    }

    // MARK: - Milestone identity

    func testTheSameMilestoneTitleInTwoRepositoriesStaysTwoSections() {
        let result = MilestoneSections.build(rows: [
            row(1, repository: "SampleOrg/sampleorg"),
            row(2, repository: "SampleOrg/service-operator")
        ])
        XCTAssertEqual(result.sections.count, 2)
        XCTAssertEqual(Set(result.sections.map(\.repository)),
                       ["SampleOrg/sampleorg", "SampleOrg/service-operator"])
    }

    func testATrackedMilestoneAndADiscoveredOneAreTheSameSection() {
        let result = MilestoneSections.build(
            rows: [row(1), row(2)],
            tracked: [.init(repository: "sampleorg/sampleorg", title: "3.10.0", number: 9)]
        )
        XCTAssertEqual(result.sections.count, 1)
        let section = result.sections[0]
        XCTAssertTrue(section.isTracked)
        XCTAssertEqual(section.number, 9)
        XCTAssertEqual(section.rows.map(\.number), [1, 2])
        XCTAssertEqual(section.id, "milestone:sampleorg/sampleorg#9")
    }

    func testATrackedMilestoneWithNoCollectedRowsStillHasASection() {
        let result = MilestoneSections.build(
            rows: [],
            tracked: [.init(repository: "SampleOrg/sampleorg", title: "3.10.0", number: 9)],
            progress: ["SampleOrg/sampleorg#9": progress("SampleOrg/sampleorg", "3.10.0", openCount: 12)]
        )
        XCTAssertEqual(result.sections.count, 1)
        XCTAssertEqual(result.sections[0].openCount, 0)
        XCTAssertEqual(result.sections[0].cachedOpenCount, 12, "the cache's count is shown as read")
    }

    func testARenamedTrackedMilestoneKeepsRowsCollectedUnderTheOldTitle() {
        // The binding still says the old title while a read has already answered the new one. Rows
        // collected on either side of the rename belong to one milestone, because the number does.
        let result = MilestoneSections.build(
            rows: [row(1, milestone: "3.10.0"), row(2, milestone: "3.10.0 GA")],
            tracked: [.init(repository: "SampleOrg/sampleorg", title: "3.10.0", number: 9)],
            progress: ["SampleOrg/sampleorg#9": progress("SampleOrg/sampleorg", "3.10.0 GA", dueOn: day(5))]
        )
        XCTAssertEqual(result.sections.count, 1)
        XCTAssertEqual(result.sections[0].title, "3.10.0 GA", "the read's title wins over a stale binding")
        XCTAssertEqual(result.sections[0].rows.map(\.number), [1, 2])
    }

    func testATitleOnlyBindingUsesATitleBasedStableIdentifier() {
        let result = MilestoneSections.build(
            rows: [row(1)],
            tracked: [.init(repository: "SampleOrg/sampleorg", title: "3.10.0")]
        )
        XCTAssertEqual(result.sections[0].id, "milestone:sampleorg/sampleorg#title:3.10.0")
        XCTAssertNil(result.sections[0].number)
    }

    func testANumberedAndATitleOnlyBindingForOneMilestoneBecomeOneSection() {
        let result = MilestoneSections.build(
            rows: [row(1)],
            tracked: [
                .init(repository: "SampleOrg/sampleorg", title: "3.10.0", number: 9),
                .init(repository: "SampleOrg/sampleorg", title: "3.10.0")
            ]
        )
        XCTAssertEqual(result.sections.count, 1)
        XCTAssertEqual(result.sections[0].id, "milestone:sampleorg/sampleorg#9", "the number is the identity that survives")
        XCTAssertEqual(result.sections[0].rows.map(\.number), [1])
        XCTAssertTrue(result.sections[0].isTracked)
    }

    func testTwoDistinctNumbersWithOneTitleStayTwoSections() {
        let result = MilestoneSections.build(
            rows: [row(1), row(2)],
            tracked: [
                .init(repository: "SampleOrg/sampleorg", title: "3.10.0", number: 9),
                .init(repository: "SampleOrg/sampleorg", title: "3.10.0", number: 11)
            ]
        )
        XCTAssertEqual(result.sections.count, 2, "two numbers are two milestones; merging them would invent a link")
        XCTAssertEqual(Set(result.sections.map(\.number)), [9, 11])
        XCTAssertEqual(result.sections.flatMap { $0.rows }, [],
                       "a row naming both stays out rather than being assigned to a guess")
        XCTAssertEqual(result.unplacedRowCount, 2)
    }

    func testAClosedMilestoneIsLeftOutAndReported() {
        let result = MilestoneSections.build(
            rows: [row(1, milestone: "3.9.0")],
            tracked: [.init(repository: "SampleOrg/sampleorg", title: "3.9.0", number: 4)],
            progress: ["SampleOrg/sampleorg#4": progress("SampleOrg/sampleorg", "3.9.0", state: .closed)]
        )
        XCTAssertEqual(result.sections.count, 0)
        XCTAssertEqual(result.excludedClosedMilestones, 1)
    }

    func testAnUnreadStateDoesNotCloseAMilestone() {
        let result = MilestoneSections.build(
            rows: [row(1)],
            tracked: [.init(repository: "SampleOrg/sampleorg", title: "3.10.0", number: 9)],
            progress: ["SampleOrg/sampleorg#9": progress("SampleOrg/sampleorg", "3.10.0")]
        )
        XCTAssertEqual(result.sections.count, 1, "not read is not closed")
        XCTAssertEqual(result.excludedClosedMilestones, 0)
    }

    // MARK: - Production path

    private func snapshot(authored: [LocalPRSnapshot], merged: [LocalPRSnapshot]) -> LocalSnapshot {
        LocalSnapshot(
            schemaVersion: LocalAPIProtocol.schemaVersion,
            generatedAt: t0,
            app: LocalAppSnapshot(version: "1", build: "1", bundleIdentifier: "b"),
            auth: LocalAuthSnapshot(isAuthenticated: true, username: "viewer", method: "oauth"),
            refresh: LocalRefreshSnapshot(status: "idle", isLoading: false, lastUpdated: t0, error: nil),
            rateLimit: LocalRateLimitSnapshot(limit: 5000, remaining: 4000, resetAt: t0, isLow: false),
            summary: LocalSummarySnapshot(
                authored: authored.count, reviewRequests: 0, mentioned: 0,
                directMentions: 0, mergedLast24h: merged.count, totalUnresolved: 0, authoredUnresolved: 0,
                readyToMerge: 0, changesRequested: 0, ciFailing: 0, ciRunning: 0, waitingForMyReview: 0
            ),
            pullRequests: LocalPRSectionsSnapshot(
                authored: authored, reviewRequests: [], mentioned: [],
                directMentions: [], mergedLast24h: merged
            )
        )
    }

    @MainActor
    func testTheRuntimePathKeepsBothObservationsSoTheNewestWins() {
        // The list's `allRows` keeps the first copy per spelling; the aggregate must not, or the older
        // open authored copy would hide that the pull request has since merged.
        let olderOpen = row(1, state: "OPEN", updatedAt: t0, section: .authored)
        let newerMerged = row(1, state: "MERGED", updatedAt: day(1), section: .merged)
        let snapshot = snapshot(authored: [olderOpen], merged: [newerMerged])
        XCTAssertEqual(SavedViewsRuntime.allRows(in: snapshot).count, 1, "the list dedupes")
        XCTAssertEqual(SavedViewsRuntime.rawRows(in: snapshot).count, 2, "the aggregate sees both")

        let result = MilestoneSections.build(rows: SavedViewsRuntime.rawRows(in: snapshot))
        XCTAssertEqual(result.sections.count, 0)
    }

    func testProgressKeysAreMatchedOnTheNormalisedRepository() {
        let due = day(3)
        let result = MilestoneSections.build(
            rows: [],
            tracked: [.init(repository: "sampleorg/sampleorg", title: "3.10.0", number: 9)],
            progress: ["SampleOrg/sampleorg#9": progress("SampleOrg/sampleorg", "3.10.0", dueOn: due, openCount: 4, state: .open)]
        )
        XCTAssertEqual(result.sections[0].dueOn, due, "a spelling difference must not lose the reading")
        XCTAssertEqual(result.sections[0].cachedOpenCount, 4)
        XCTAssertEqual(result.excludedClosedMilestones, 0)
    }

    func testTheNewestReadingWinsACaseCollision() {
        let stale = SavedViewMilestoneProgress(
            repository: "SampleOrg/sampleorg", title: "3.10.0", dueOn: day(9),
            state: .open, mergedCount: nil, openCount: 1, fetchedAt: t0
        )
        let fresh = SavedViewMilestoneProgress(
            repository: "sampleorg/sampleorg", title: "3.10.0", dueOn: day(2),
            state: .closed, mergedCount: nil, openCount: 2, fetchedAt: day(1)
        )
        let result = MilestoneSections.build(
            rows: [row(1)],
            tracked: [.init(repository: "sampleorg/sampleorg", title: "3.10.0", number: 9)],
            progress: ["SampleOrg/sampleorg#9": stale, "sampleorg/sampleorg#9": fresh]
        )
        XCTAssertEqual(result.sections.count, 0, "the newer reading said closed")
        XCTAssertEqual(result.excludedClosedMilestones, 1)
    }

    func testARenamedMilestoneTakesItsRowAndTheOldNumberKeepsNothing() {
        // #9 used to be called Release and is now closed; #10 is the current Release.
        let result = MilestoneSections.build(
            rows: [row(1, milestone: "Release")],
            tracked: [
                .init(repository: "SampleOrg/sampleorg", title: "Release", number: 9),
                .init(repository: "SampleOrg/sampleorg", title: "Release", number: 10)
            ],
            progress: [
                "SampleOrg/sampleorg#9": progress("SampleOrg/sampleorg", "Release (old)", state: .closed),
                "SampleOrg/sampleorg#10": progress("SampleOrg/sampleorg", "Release", openCount: 3, state: .open)
            ]
        )
        XCTAssertEqual(result.sections.count, 1)
        XCTAssertEqual(result.sections[0].number, 10, "the row belongs to the milestone that still carries the title")
        XCTAssertEqual(result.sections[0].cachedOpenCount, 3)
        XCTAssertEqual(result.excludedClosedMilestones, 1)
        XCTAssertEqual(result.unplacedRowCount, 0)
    }

    func testATrulyAmbiguousTitleLeavesTheRowUnplacedInsteadOfGuessing() {
        let result = MilestoneSections.build(
            rows: [row(1, milestone: "Release")],
            tracked: [
                .init(repository: "SampleOrg/sampleorg", title: "Release", number: 9),
                .init(repository: "SampleOrg/sampleorg", title: "Release", number: 10)
            ]
        )
        XCTAssertEqual(result.sections.count, 2, "both milestones stay separate")
        XCTAssertEqual(result.sections.flatMap { $0.rows }, [], "no row is assigned to either")
        XCTAssertEqual(result.unplacedRowCount, 1)
    }

    func testADiscoveredSectionDoesNotBorrowFromOneOfTwoSameTitledReadings() {
        let result = MilestoneSections.build(
            rows: [row(1, milestone: "Release")],
            progress: [
                "SampleOrg/sampleorg#9": progress("SampleOrg/sampleorg", "Release", dueOn: day(1), state: .closed),
                "SampleOrg/sampleorg#10": progress("SampleOrg/sampleorg", "Release", dueOn: day(5), state: .open)
            ]
        )
        XCTAssertEqual(result.sections.count, 1)
        XCTAssertNil(result.sections[0].dueOn, "two readings, one title: neither may speak for the section")
        XCTAssertEqual(result.excludedClosedMilestones, 0)
    }

    func testARowCarriesTheRoundEvaluationItWasJudgedWith() {
        let input = SavedViewEvaluationInput(
            stageRaw: PRStage.blocked.rawValue,
            actorRaw: NextActor.reviewer.rawValue,
            blockers: [
                SavedViewAPIBlocker(kind: BlockerKind.changesRequested.rawValue, isBlocking: true,
                                    severity: 80, count: 1, since: t0)
            ]
        )
        let result = MilestoneSections.build(
            rows: [row(1)],
            // Keyed with the snapshot's own spelling: identity in the aggregate is normalised.
            evaluations: ["SampleOrg/sampleorg#1": input],
            isBlocked: { _ in false }
        )
        let member = result.sections[0].rows[0]
        XCTAssertEqual(member.stageRaw, PRStage.blocked.rawValue)
        XCTAssertEqual(member.actorRaw, NextActor.reviewer.rawValue)
        XCTAssertEqual(member.blockers.count, 1)
        XCTAssertTrue(member.isBlocked, "blocking comes from the same evaluation, not from a second one")
        XCTAssertEqual(result.sections[0].blockedCount, 1)
    }

    func testARowWithoutAnEvaluationStillShowsAndIsNotCalledBlocked() {
        let result = MilestoneSections.build(rows: [row(1)])
        XCTAssertNil(result.sections[0].rows[0].stageRaw)
        XCTAssertFalse(result.sections[0].rows[0].isBlocked)
        XCTAssertEqual(result.sections[0].rows.count, 1, "a missing evaluation does not drop the card")
    }

    // MARK: - Bridge parity

    private var milestonesView: SavedViewDefinition {
        BuiltinViews.definitions.first { $0.id == BuiltinViews.milestonesID }!
    }

    @MainActor
    func testTheBridgeCountsTheSameWinnerThePanelDraws() {
        // Same pull request twice: an older open authored copy and a newer merged one. The panel drops
        // it; a bridge that filtered before choosing would have counted the stale copy.
        let olderOpen = row(1, state: "OPEN", updatedAt: t0, section: .authored)
        let newerMerged = row(1, state: "MERGED", updatedAt: day(1), section: .merged)
        let snapshot = snapshot(authored: [olderOpen], merged: [newerMerged])

        let panel = MilestoneSections.build(rows: SavedViewsRuntime.rawRows(in: snapshot))
        XCTAssertEqual(panel.sections.count, 0)

        let membership = SavedViewsBridge.membershipRows(of: milestonesView, in: snapshot)
        XCTAssertEqual(membership?.count, 0, "the bridge agrees with the panel that nothing is left")
    }

    @MainActor
    func testAnUnansweredOlderCopyDoesNotBlockAnAnsweredNewerOne() {
        let olderUnknown = row(1, evidenceKnown: nil, updatedAt: t0, section: .authored)
        let newerAnswered = row(1, evidenceKnown: true, updatedAt: day(1), section: .mentioned)
        let snapshot = LocalSnapshot(
            schemaVersion: LocalAPIProtocol.schemaVersion,
            generatedAt: t0,
            app: LocalAppSnapshot(version: "1", build: "1", bundleIdentifier: "b"),
            auth: LocalAuthSnapshot(isAuthenticated: true, username: "viewer", method: "oauth"),
            refresh: LocalRefreshSnapshot(status: "idle", isLoading: false, lastUpdated: t0, error: nil),
            rateLimit: LocalRateLimitSnapshot(limit: 5000, remaining: 4000, resetAt: t0, isLow: false),
            summary: LocalSummarySnapshot(
                authored: 1, reviewRequests: 0, mentioned: 1, directMentions: 0, mergedLast24h: 0,
                totalUnresolved: 0, authoredUnresolved: 0, readyToMerge: 0, changesRequested: 0,
                ciFailing: 0, ciRunning: 0, waitingForMyReview: 0
            ),
            pullRequests: LocalPRSectionsSnapshot(
                authored: [olderUnknown], reviewRequests: [], mentioned: [newerAnswered],
                directMentions: [], mergedLast24h: []
            )
        )
        let membership = SavedViewsBridge.membershipRows(of: milestonesView, in: snapshot)
        XCTAssertEqual(membership?.map(\.number), [1], "the answered observation is the one that counts")
    }

    /// `membershipRows` guards `nil` at its own entry, so a test through it would pass even before the
    /// fix. Drive the real production path — `evaluation.membershipKnown` — so the difference between
    /// "no snapshot" (unknown) and "an empty snapshot" (a known zero) is what is actually asserted.
    @MainActor
    func testNoSnapshotIsUnknownButAnEmptySnapshotIsAKnownZero() {
        let unknown = SavedViewsBridge.evaluation(
            views: [milestonesView], snapshot: nil, incompleteSources: []
        ).views.first { $0.id == BuiltinViews.milestonesID }
        XCTAssertEqual(unknown?.membershipKnown, false, "no read is not an empty view")

        let empty = snapshot(authored: [], merged: [])
        let known = SavedViewsBridge.evaluation(
            views: [milestonesView], snapshot: empty, incompleteSources: []
        ).views.first { $0.id == BuiltinViews.milestonesID }
        XCTAssertEqual(known?.membershipKnown, true, "a read with no rows is a real answer")
        XCTAssertEqual(known?.prs.count, 0, "and that answer is zero pull requests")
    }

    /// Folding a title-only twin into the numbered binding must not undo the rename the cache read:
    /// the numbered side carries the `effectiveTitle`, the twin still names the old spelling.
    func testAFoldedTitleOnlyTwinKeepsTheRenamedTitle() {
        let result = MilestoneSections.build(
            rows: [row(1, milestone: "3.10.0 GA"), row(2, milestone: "3.10.0")],
            tracked: [
                .init(repository: "SampleOrg/sampleorg", title: "3.10.0", number: 9),
                .init(repository: "SampleOrg/sampleorg", title: "3.10.0")
            ],
            progress: ["SampleOrg/sampleorg#9": progress("SampleOrg/sampleorg", "3.10.0 GA", dueOn: day(5))]
        )
        XCTAssertEqual(result.sections.count, 1, "the numbered and title-only bindings are one milestone")
        XCTAssertEqual(result.sections[0].title, "3.10.0 GA", "the cache's renamed title survives the fold")
        XCTAssertEqual(result.sections[0].rows.map(\.number).sorted(), [1, 2],
                       "rows collected under either spelling stay in the section")
    }

    /// One placeable row and one whose milestone evidence never answered: the aggregate is unknown
    /// because of the second, but the first is still a real section and keeps the round's judgement —
    /// the panel draws its stage/actor from here even while the total is reported as incomplete.
    func testAnUngroupableRowDoesNotRobTheKnownSectionOfItsJudgement() {
        let known = row(1, milestone: "3.10.0")
        let ungroupable = row(2, milestone: nil, evidenceKnown: nil)
        let evaluations: [String: SavedViewEvaluationInput] = [
            "SampleOrg/sampleorg#1": SavedViewEvaluationInput(stageRaw: "ready", actorRaw: "reviewer", blockers: [])
        ]
        let result = MilestoneSections.build(
            rows: [known, ungroupable],
            tracked: [.init(repository: "SampleOrg/sampleorg", title: "3.10.0", number: 9)],
            evaluations: evaluations
        )
        XCTAssertEqual(result.unplacedRowCount, 1, "the unread row is unknown, reported as unplaced")
        XCTAssertEqual(result.sections.count, 1)
        XCTAssertEqual(result.sections[0].rows.map(\.number), [1])
        XCTAssertEqual(result.sections[0].rows[0].stageRaw, "ready", "the known row keeps its round's stage")
        XCTAssertEqual(result.sections[0].rows[0].actorRaw, "reviewer")
    }

    func testAnUnreadableTrackedRepositoryIsReported() {
        let result = MilestoneSections.build(
            rows: [],
            tracked: [.init(repository: "not-a-repo", title: "3.10.0", number: 1)]
        )
        XCTAssertEqual(result.sections.count, 0)
        XCTAssertEqual(result.droppedTrackedMilestones, 1)
    }

    // MARK: - No invented values

    func testDueDateAndCountsComeOnlyFromTheCache() {
        let result = MilestoneSections.build(rows: [row(1)])
        XCTAssertNil(result.sections[0].dueOn, "an unread due date is absent, not today")
        XCTAssertNil(result.sections[0].cachedOpenCount)
    }

    func testACachedDueDateIsCarried() {
        let due = day(10)
        let result = MilestoneSections.build(
            rows: [row(1)],
            progress: ["SampleOrg/sampleorg#1": progress("SampleOrg/sampleorg", "3.10.0", dueOn: due)]
        )
        XCTAssertEqual(result.sections[0].dueOn, due)
    }

    // MARK: - Order

    func testSectionsSortByDueThenBlockedThenStableTieBreak() {
        let result = MilestoneSections.build(
            rows: [
                row(1, repository: "SampleOrg/a", milestone: "later"),
                row(2, repository: "SampleOrg/b", milestone: "undated"),
                row(3, repository: "SampleOrg/c", milestone: "soon"),
                row(4, repository: "SampleOrg/d", milestone: "soon", updatedAt: t0)
            ],
            progress: [
                "SampleOrg/a#1": progress("SampleOrg/a", "later", dueOn: day(30)),
                "SampleOrg/c#1": progress("SampleOrg/c", "soon", dueOn: day(2)),
                "SampleOrg/d#1": progress("SampleOrg/d", "soon", dueOn: day(2))
            ],
            isBlocked: { $0.repository == "SampleOrg/d" }
        )
        XCTAssertEqual(result.sections.map(\.title), ["soon", "soon", "later", "undated"])
        XCTAssertEqual(result.sections.map(\.repository), ["SampleOrg/d", "SampleOrg/c", "SampleOrg/a", "SampleOrg/b"],
                       "same due date: the blocked section first, then the spelling tie-break")
    }

    func testRowsInsideASectionAreNewestFirstWithANumberTieBreak() {
        let result = MilestoneSections.build(rows: [
            row(3, updatedAt: t0),
            row(2, updatedAt: t0),
            row(9, updatedAt: day(1))
        ])
        XCTAssertEqual(result.sections[0].rows.map(\.number), [9, 2, 3])
    }

    func testTheSameInputDrawsTheSameOrderTwice() {
        let rows = (1...8).map { row($0, milestone: "m\($0 % 3)") }
        let first = MilestoneSections.build(rows: rows).sections.map(\.id)
        let second = MilestoneSections.build(rows: rows.reversed()).sections.map(\.id)
        XCTAssertEqual(first, second)
    }

    // MARK: - Built-in registration

    func testTheMilestonesViewIsARegisteredBuiltin() {
        XCTAssertTrue(BuiltinViews.orderedIDs.contains(BuiltinViews.milestonesID))
        XCTAssertEqual(BuiltinViews.titleKey(for: BuiltinViews.milestonesID), "savedViews.builtin.milestones")
        let definition = BuiltinViews.definitions.first { $0.id == BuiltinViews.milestonesID }
        XCTAssertEqual(definition?.kind, .builtin)
        XCTAssertEqual(definition?.display.pinned, false, "a new built-in must not take a slot")
    }

    func testAnOlderProfileGainsTheViewWithoutLosingItsPins() {
        // An existing profile names eight built-ins and pins Drafts in the last slot. Adding the
        // aggregate must keep every pin where it is and not push Drafts out of the bar.
        var views = BuiltinViews.definitions.filter { $0.id != BuiltinViews.milestonesID }
        views = views.map { view in
            var copy = view
            copy.display.pinned = view.id == BuiltinViews.draftsID
            return copy
        }
        let restored = BuiltinViews.normalized(views)
        XCTAssertEqual(Set(restored.map(\.id)), Set(BuiltinViews.orderedIDs))
        XCTAssertEqual(restored.first?.id, BuiltinViews.milestonesID,
                       "the one missing built-in is added at the front, as before")
        XCTAssertEqual(restored.first { $0.id == BuiltinViews.draftsID }?.display.pinned, true)
        XCTAssertEqual(restored.first { $0.id == BuiltinViews.milestonesID }?.display.pinned, false)

        let slots = PinnedSlotsAdapter.slots(from: restored)
        XCTAssertEqual(slots.occupants[0], .fixed(PinnedSlots.allID))
        XCTAssertEqual(slots.occupants[1], .view(BuiltinViews.draftsID))
        XCTAssertEqual(slots.slot(of: BuiltinViews.milestonesID), nil)
    }
}
