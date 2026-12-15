import XCTest
@testable import PRDashboard

final class MilestoneSectionsViewTests: XCTestCase {
    private let now = ISO8601DateFormatter().date(from: "2026-12-15T12:00:00Z")!
    private var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        return calendar
    }

    private func row(
        _ repo: String,
        _ number: Int,
        updatedAt: Date? = nil,
        isBlocked: Bool = false
    ) -> MilestoneRowViewData {
        MilestoneRowViewData(
            identity: "\(repo)#\(number)".lowercased(),
            repository: repo,
            number: number,
            snapshot: LocalPRSnapshot(
                id: number, section: .authored, repository: repo, number: number, title: "PR \(number)",
                author: "ann", url: "https://example.com", state: "open", isDraft: false,
                isPinned: false, hasBaseConflicts: false, unresolvedCount: 0, ciStatus: nil,
                checkSuccessCount: 0, checkFailureCount: 0, checkPendingCount: 0, ciIsRunning: false,
                approvalCount: 0, changesRequestedCount: nil, myReviewStatus: nil, jiraTicket: nil,
                ciWorkflows: nil, updatedAt: updatedAt ?? now, mergedAt: nil
            ),
            isBlocked: isBlocked
        )
    }

    func testCollapseStateIsIsolatedByProfileAndSectionID() {
        var state = MilestoneSectionCollapseState()
        state.toggle(profileID: "alpha", sectionID: "milestone:kong/kong#9")

        XCTAssertTrue(state.isCollapsed(profileID: "alpha", sectionID: "milestone:kong/kong#9"))
        XCTAssertFalse(state.isCollapsed(profileID: "beta", sectionID: "milestone:kong/kong#9"),
                       "another profile starts with its own fold state")
        XCTAssertFalse(state.isCollapsed(profileID: "alpha", sectionID: "milestone:kong/kong#10"))

        state.toggle(profileID: "alpha", sectionID: "milestone:kong/kong#9")
        XCTAssertFalse(state.isCollapsed(profileID: "alpha", sectionID: "milestone:kong/kong#9"))

        state.setCollapsed(true, profileID: "beta", sectionID: "milestone:kong/gateway#title:3.10.0")
        XCTAssertEqual(state.collapsedSectionIDs(profileID: "beta"),
                       ["milestone:kong/gateway#title:3.10.0"])
        XCTAssertTrue(state.collapsedSectionIDs(profileID: "alpha").isEmpty)
    }

    func testCollapseStateKeepsASectionFoldedWhenRoundsReorderSections() {
        var state = MilestoneSectionCollapseState()
        let firstOrder = ["milestone:kong/kong#9", "milestone:kong/kong#10"]
        state.toggle(profileID: "alpha", sectionID: firstOrder[1])

        let reordered = [firstOrder[1], firstOrder[0]]
        XCTAssertTrue(state.isCollapsed(profileID: "alpha", sectionID: reordered[0]))
        XCTAssertFalse(state.isCollapsed(profileID: "alpha", sectionID: reordered[1]))
    }

    func testDueLabelUsesTheInjectedNowAndCalendar() {
        let utc = calendar
        let today = ISO8601DateFormatter().date(from: "2026-12-15T09:00:00Z")!
        XCTAssertEqual(MilestoneDueLabel.text(dueOn: today, now: now, calendar: utc), "Due today")

        let tomorrow = ISO8601DateFormatter().date(from: "2026-12-16T23:00:00Z")!
        XCTAssertEqual(MilestoneDueLabel.text(dueOn: tomorrow, now: now, calendar: utc), "Due tomorrow")

        let inFive = ISO8601DateFormatter().date(from: "2026-12-20T01:00:00Z")!
        XCTAssertEqual(MilestoneDueLabel.text(dueOn: inFive, now: now, calendar: utc), "Due in 5d")

        let yesterday = ISO8601DateFormatter().date(from: "2026-12-14T23:00:00Z")!
        XCTAssertEqual(MilestoneDueLabel.text(dueOn: yesterday, now: now, calendar: utc), "Due 1d ago")

        XCTAssertNil(MilestoneDueLabel.text(dueOn: nil, now: now, calendar: utc))
    }

    func testViewDataCountsLocalRowsAndCachedTotalSeparately() {
        let section = MilestoneSectionViewData(
            id: "milestone:kong/kong#9",
            repository: "Kong/kong",
            title: "3.10.0",
            dueOn: now,
            openCount: 2,
            cachedOpenCount: 7,
            rows: [
                row("Kong/kong", 42, isBlocked: true),
                row("Kong/kong", 43)
            ],
            isTracked: true
        )
        XCTAssertEqual(section.openCount, 2, "header count is the local collected rows, not the cache")
        XCTAssertEqual(section.cachedOpenCount, 7, "the cached total stays separately available")
        XCTAssertEqual(section.blockedCount, 1)
        XCTAssertEqual(section.rows.map(\.identity), ["kong/kong#42", "kong/kong#43"])
    }

    func testGroupingIncompleteFlagCoversUnplacedRowsAndDroppedBindingsOnly() {
        let complete = MilestoneViewData(
            sections: [],
            unplacedRowCount: 0,
            droppedTrackedMilestones: 0,
            excludedClosedMilestones: 2
        )
        XCTAssertFalse(complete.groupingMayBeIncomplete,
                       "closed milestones omitted by evidence are not an incomplete grouping")

        let unplaced = MilestoneViewData(
            sections: [],
            unplacedRowCount: 3,
            droppedTrackedMilestones: 0,
            excludedClosedMilestones: 0
        )
        XCTAssertTrue(unplaced.groupingMayBeIncomplete)

        let dropped = MilestoneViewData(
            sections: [],
            unplacedRowCount: 0,
            droppedTrackedMilestones: 1,
            excludedClosedMilestones: 0
        )
        XCTAssertTrue(dropped.groupingMayBeIncomplete)
    }
}
