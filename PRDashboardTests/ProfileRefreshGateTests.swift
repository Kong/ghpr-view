import XCTest
@testable import PRDashboard

/// §3.3's table is four rows, and every one of them is a different thing to do with a reply.
/// These tests are written as the table so a rule cannot be quietly widened later: the row that
/// says "discard" is the one that keeps an old activation's numbers off the screen.
final class ProfileRefreshGateTests: XCTestCase {

    // MARK: - §3.3 disposition table

    private struct Row {
        let name: String
        let ticket: RefreshTicket
        let expected: RefreshDisposition
    }

    func testTheFourRowsOfTheActivationTable() {
        let activation = ProfileActivation(
            activeProfileID: "b",
            profileCount: 2,
            behaviors: ["a": InactiveBehavior(polling: .continue)],
            generation: 3
        )
        let rows = [
            Row(
                name: "a generation older than the current one is discarded even for the active profile",
                ticket: RefreshTicket(profileID: "b", generation: 2),
                expected: .discard
            ),
            Row(
                name: "same generation, active profile: cache and present",
                ticket: RefreshTicket(profileID: "b", generation: 3),
                expected: .cacheAndPresent
            ),
            Row(
                name: "same generation, inactive profile that keeps polling: its own cache only",
                ticket: RefreshTicket(profileID: "a", generation: 3),
                expected: .cacheInactive(profileID: "a")
            ),
            Row(
                name: "same generation, inactive profile that suspends: discarded",
                ticket: RefreshTicket(profileID: "c", generation: 3),
                expected: .discard
            ),
        ]
        for row in rows {
            XCTAssertEqual(activation.disposition(for: row.ticket), row.expected, row.name)
        }
    }

    func testAnAnswerFromBeforeTheSwitchIsDiscardedEvenThoughTheProfileIsActiveAgain() {
        var activation = ProfileActivation(activeProfileID: "a", profileCount: 2)
        let whileOnA = activation.currentTicket()

        activation.activate("b")
        activation.activate("a")

        XCTAssertEqual(activation.activeProfileID, "a", "A → B → A ends on A")
        XCTAssertEqual(
            activation.disposition(for: whileOnA), .discard,
            "the profile id matches; the activation does not, and that is what decides"
        )
        XCTAssertEqual(activation.disposition(for: activation.currentTicket()), .cacheAndPresent)
    }

    func testEveryRealSwitchAdvancesTheGenerationAndARedundantOneDoesNot() {
        var activation = ProfileActivation(activeProfileID: "a", profileCount: 3)
        var seen: [UInt64] = [activation.generation]

        activation.activate("b")
        seen.append(activation.generation)
        activation.activate("b")
        seen.append(activation.generation)
        activation.activate("a")
        seen.append(activation.generation)

        XCTAssertEqual(seen, [0, 1, 1, 2], "a switch to the profile already active is not a switch")
        XCTAssertEqual(activation.generation, 2)
    }

    func testTicketsDefaultToTheActiveProfileButCanNameAnother() {
        let activation = ProfileActivation(activeProfileID: "b", profileCount: 2, generation: 7)
        XCTAssertEqual(activation.currentTicket(), RefreshTicket(profileID: "b", generation: 7))
        XCTAssertEqual(activation.currentTicket(for: "a"), RefreshTicket(profileID: "a", generation: 7))
    }

    // MARK: - Non-active decisions

    func testAnInactiveProfileRefreshesOnlyWhenItAskedTo() {
        let activation = ProfileActivation(
            activeProfileID: "b",
            profileCount: 2,
            behaviors: ["a": InactiveBehavior(polling: .continue)]
        )
        XCTAssertTrue(activation.mayRefresh("a"))
        XCTAssertFalse(activation.mayRefresh("c"), "unstated means the quiet default")
        XCTAssertTrue(activation.mayRefresh("b"), "the active profile is always refreshed")
    }

    func testBadgeAndNotificationsFollowTheProfilesOwnChoice() {
        let activation = ProfileActivation(
            activeProfileID: "b",
            profileCount: 2,
            behaviors: [
                "a": InactiveBehavior(badge: .include, notifications: .allow),
                "c": InactiveBehavior(),
            ]
        )
        XCTAssertTrue(activation.contributesToBadge("b"))
        XCTAssertTrue(activation.contributesToBadge("a"))
        XCTAssertFalse(activation.contributesToBadge("c"))

        XCTAssertTrue(activation.mayNotify("b"))
        XCTAssertTrue(activation.mayNotify("a"))
        XCTAssertFalse(activation.mayNotify("c"))
    }

    // MARK: - §3.4 one profile changes nothing

    func testASingleProfileNeverShowsASwitcherAndNeverContributesFromElsewhere() {
        let activation = ProfileActivation(
            activeProfileID: "only",
            profileCount: 1,
            behaviors: ["ghost": InactiveBehavior(polling: .continue, badge: .include, notifications: .allow)]
        )
        XCTAssertFalse(activation.showsProfileSwitcher, "v1.9.0 has no switcher; one profile keeps it that way")
        XCTAssertFalse(activation.contributesToBadge("ghost"), "no cross-profile badge merging")
        XCTAssertFalse(activation.mayNotify("ghost"), "and no notification from a profile that is not on screen")
        XCTAssertEqual(activation.refreshableProfiles, ["only"], "no timer is kept for a profile that is not there")
    }

    func testTwoProfilesTurnTheSwitcherOnAndListWhatMayBeRefreshed() {
        let activation = ProfileActivation(
            activeProfileID: "b",
            profileCount: 2,
            behaviors: ["a": InactiveBehavior(polling: .continue)]
        )
        XCTAssertTrue(activation.showsProfileSwitcher)
        XCTAssertEqual(activation.refreshableProfiles, ["b", "a"])
    }

    func testTheRefreshableListIsStableRegardlessOfDictionaryOrder() {
        let activation = ProfileActivation(
            activeProfileID: "m",
            profileCount: 4,
            behaviors: [
                "z": InactiveBehavior(polling: .continue),
                "a": InactiveBehavior(polling: .continue),
                "q": InactiveBehavior(polling: .suspend),
            ]
        )
        XCTAssertEqual(activation.refreshableProfiles, ["m", "a", "z"])
    }
}
