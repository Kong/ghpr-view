import XCTest
@testable import PRDashboard

/// `#59`: the `builtin-milestones` aggregate is a pure function of what the app already knows.
/// Every case here is an answer that would look plausible if it were guessed instead of read.
final class MilestoneSectionsTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_700_000_000)
    private func day(_ offset: Double) -> Date { t0.addingTimeInterval(offset * 86_400) }

    private func row(
        _ number: Int,
        repository: String = "Kong/kong",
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
            row(1, repository: "Kong/kong"),
            row(1, repository: "KONG/Kong")
        ])
        XCTAssertEqual(result.sections.count, 1)
        XCTAssertEqual(result.sections[0].rows.count, 1)
        XCTAssertEqual(result.sections[0].repository, "Kong/kong", "the first spelling is the one shown")
    }

    // MARK: - Milestone identity

    func testTheSameMilestoneTitleInTwoRepositoriesStaysTwoSections() {
        let result = MilestoneSections.build(rows: [
            row(1, repository: "Kong/kong"),
            row(2, repository: "Kong/gateway-operator")
        ])
        XCTAssertEqual(result.sections.count, 2)
        XCTAssertEqual(Set(result.sections.map(\.repository)),
                       ["Kong/kong", "Kong/gateway-operator"])
    }

    func testATrackedMilestoneAndADiscoveredOneAreTheSameSection() {
        let result = MilestoneSections.build(
            rows: [row(1), row(2)],
            tracked: [.init(repository: "kong/kong", title: "3.10.0", number: 9)]
        )
        XCTAssertEqual(result.sections.count, 1)
        let section = result.sections[0]
        XCTAssertTrue(section.isTracked)
        XCTAssertEqual(section.number, 9)
        XCTAssertEqual(section.rows.map(\.number), [1, 2])
        XCTAssertEqual(section.id, "milestone:kong/kong#9")
    }

    func testATrackedMilestoneWithNoCollectedRowsStillHasASection() {
        let result = MilestoneSections.build(
            rows: [],
            tracked: [.init(repository: "Kong/kong", title: "3.10.0", number: 9)],
            progress: ["Kong/kong#9": progress("Kong/kong", "3.10.0", openCount: 12)]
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
            tracked: [.init(repository: "Kong/kong", title: "3.10.0", number: 9)],
            progress: ["Kong/kong#9": progress("Kong/kong", "3.10.0 GA", dueOn: day(5))]
        )
        XCTAssertEqual(result.sections.count, 1)
        XCTAssertEqual(result.sections[0].title, "3.10.0 GA", "the read's title wins over a stale binding")
        XCTAssertEqual(result.sections[0].rows.map(\.number), [1, 2])
    }

    func testATitleOnlyBindingUsesATitleBasedStableIdentifier() {
        let result = MilestoneSections.build(
            rows: [row(1)],
            tracked: [.init(repository: "Kong/kong", title: "3.10.0")]
        )
        XCTAssertEqual(result.sections[0].id, "milestone:kong/kong#title:3.10.0")
        XCTAssertNil(result.sections[0].number)
    }

    func testANumberedAndATitleOnlyBindingForOneMilestoneBecomeOneSection() {
        let result = MilestoneSections.build(
            rows: [row(1)],
            tracked: [
                .init(repository: "Kong/kong", title: "3.10.0", number: 9),
                .init(repository: "Kong/kong", title: "3.10.0")
            ]
        )
        XCTAssertEqual(result.sections.count, 1)
        XCTAssertEqual(result.sections[0].id, "milestone:kong/kong#9", "the number is the identity that survives")
        XCTAssertEqual(result.sections[0].rows.map(\.number), [1])
        XCTAssertTrue(result.sections[0].isTracked)
    }

    func testTwoDistinctNumbersWithOneTitleStayTwoSections() {
        let result = MilestoneSections.build(
            rows: [row(1), row(2)],
            tracked: [
                .init(repository: "Kong/kong", title: "3.10.0", number: 9),
                .init(repository: "Kong/kong", title: "3.10.0", number: 11)
            ]
        )
        XCTAssertEqual(result.sections.count, 2, "two numbers are two milestones; merging them would invent a link")
        XCTAssertEqual(Set(result.sections.map(\.number)), [9, 11])
        // The ambiguous alias resolves to the smaller number, deterministically, for both rows.
        XCTAssertEqual(Set(result.sections.flatMap { $0.rows.map(\.number) }), [1, 2])
        let ninth = result.sections.first { $0.number == 9 }
        let eleventh = result.sections.first { $0.number == 11 }
        XCTAssertEqual(ninth?.rows.count, 2)
        XCTAssertEqual(eleventh?.rows.count, 0)
    }

    func testAClosedMilestoneIsLeftOutAndReported() {
        let result = MilestoneSections.build(
            rows: [row(1, milestone: "3.9.0")],
            tracked: [.init(repository: "Kong/kong", title: "3.9.0", number: 4)],
            progress: ["Kong/kong#4": progress("Kong/kong", "3.9.0", state: .closed)]
        )
        XCTAssertEqual(result.sections.count, 0)
        XCTAssertEqual(result.excludedClosedMilestones, 1)
    }

    func testAnUnreadStateDoesNotCloseAMilestone() {
        let result = MilestoneSections.build(
            rows: [row(1)],
            tracked: [.init(repository: "Kong/kong", title: "3.10.0", number: 9)],
            progress: ["Kong/kong#9": progress("Kong/kong", "3.10.0")]
        )
        XCTAssertEqual(result.sections.count, 1, "not read is not closed")
        XCTAssertEqual(result.excludedClosedMilestones, 0)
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
            progress: ["Kong/kong#1": progress("Kong/kong", "3.10.0", dueOn: due)]
        )
        XCTAssertEqual(result.sections[0].dueOn, due)
    }

    // MARK: - Order

    func testSectionsSortByDueThenBlockedThenStableTieBreak() {
        let result = MilestoneSections.build(
            rows: [
                row(1, repository: "Kong/a", milestone: "later"),
                row(2, repository: "Kong/b", milestone: "undated"),
                row(3, repository: "Kong/c", milestone: "soon"),
                row(4, repository: "Kong/d", milestone: "soon", updatedAt: t0)
            ],
            progress: [
                "Kong/a#1": progress("Kong/a", "later", dueOn: day(30)),
                "Kong/c#1": progress("Kong/c", "soon", dueOn: day(2)),
                "Kong/d#1": progress("Kong/d", "soon", dueOn: day(2))
            ],
            isBlocked: { $0.repository == "Kong/d" }
        )
        XCTAssertEqual(result.sections.map(\.title), ["soon", "soon", "later", "undated"])
        XCTAssertEqual(result.sections.map(\.repository), ["Kong/d", "Kong/c", "Kong/a", "Kong/b"],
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
