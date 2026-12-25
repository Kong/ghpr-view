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
    private func tractEmitActivation(_ scope: TractEvidenceScope, _ activation: ProfileActivation) {
        scope.emit("activation.state", [
            "active_profile_id": activation.activeProfileID,
            "generation": NSNumber(value: activation.generation),
        ])
    }

    private func tractEmitBehavior(_ scope: TractEvidenceScope, profileID: String, behavior: InactiveBehavior) {
        scope.emit("profile.behavior", [
            "profile_id": profileID,
            "polling": behavior.polling.rawValue,
            "badge": behavior.badge.rawValue,
            "notifications": behavior.notifications.rawValue,
        ])
    }

    private func tractEmitDisposition(_ scope: TractEvidenceScope, _ disposition: RefreshDisposition) {
        switch disposition {
        case .discard:
            scope.emit("reply.discarded")
        case .cacheInactive(let profileID):
            scope.emit("reply.cached", ["profile_id": profileID])
        case .cacheAndPresent:
            scope.emit("reply.presented")
        }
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
            let actual = activation.disposition(for: row.ticket)
            TractEvidence.record("ghpr.profile_refresh_gate") { scope in
                tractEmitActivation(scope, activation)
                scope.emit("reply.ticket", [
                    "profile_id": row.ticket.profileID,
                    "generation": NSNumber(value: row.ticket.generation),
                ])
                tractEmitBehavior(scope, profileID: row.ticket.profileID,
                                  behavior: activation.behavior(for: row.ticket.profileID))
                tractEmitDisposition(scope, actual)
            }
            XCTAssertEqual(actual, row.expected, row.name)
        }
    }

    func testAnAnswerFromBeforeTheSwitchIsDiscardedEvenThoughTheProfileIsActiveAgain() {
        var activation = ProfileActivation(activeProfileID: "a", profileCount: 2)
        let whileOnA = activation.currentTicket()

        activation.activate("b")
        activation.activate("a")
        TractEvidence.record("ghpr.profile_refresh_gate") { scope in
            tractEmitActivation(scope, activation)
            scope.emit("reply.ticket", [
                "profile_id": whileOnA.profileID,
                "generation": NSNumber(value: whileOnA.generation),
            ])
            tractEmitBehavior(scope, profileID: whileOnA.profileID,
                              behavior: activation.behavior(for: whileOnA.profileID))
            tractEmitDisposition(scope, activation.disposition(for: whileOnA))
        }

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

        TractEvidence.record("ghpr.profile_refresh_gate") { scope in
            scope.emit("activation.before", [
                "active_profile_id": activation.activeProfileID,
                "generation": NSNumber(value: activation.generation),
            ])
            activation.activate("b")
            scope.emit("activation.real")
            scope.emit("activation.after", [
                "active_profile_id": activation.activeProfileID,
                "generation": NSNumber(value: activation.generation),
            ])
            tractEmitActivation(scope, activation)
        }
        seen.append(activation.generation)
        TractEvidence.record("ghpr.profile_refresh_gate") { scope in
            scope.emit("activation.before", [
                "active_profile_id": activation.activeProfileID,
                "generation": NSNumber(value: activation.generation),
            ])
            activation.activate("b")
            scope.emit("activation.noop")
            scope.emit("activation.after", [
                "active_profile_id": activation.activeProfileID,
                "generation": NSNumber(value: activation.generation),
            ])
            tractEmitActivation(scope, activation)
        }
        seen.append(activation.generation)
        TractEvidence.record("ghpr.profile_refresh_gate") { scope in
            scope.emit("activation.before", [
                "active_profile_id": activation.activeProfileID,
                "generation": NSNumber(value: activation.generation),
            ])
            activation.activate("a")
            scope.emit("activation.real")
            scope.emit("activation.after", [
                "active_profile_id": activation.activeProfileID,
                "generation": NSNumber(value: activation.generation),
            ])
            tractEmitActivation(scope, activation)
        }
        seen.append(activation.generation)

        XCTAssertEqual(seen, [0, 1, 1, 2], "a switch to the profile already active is not a switch")
        XCTAssertEqual(activation.generation, 2)
    }

    func testTicketsDefaultToTheActiveProfileButCanNameAnother() {
        let activation = ProfileActivation(activeProfileID: "b", profileCount: 2, generation: 7)
        XCTAssertEqual(activation.currentTicket(), RefreshTicket(profileID: "b", generation: 7))
        XCTAssertEqual(activation.currentTicket(for: "a"), RefreshTicket(profileID: "a", generation: 7))
    }

    // MARK: - The ordering the app will run

    /// A → B → A with the first A's answer arriving last.
    ///
    /// This is written as the two consumers would read the decision: the list only changes on
    /// `.cacheAndPresent`, and a notification is only considered for a reply that was accepted.
    /// A reply from the first activation shares its profile id with the current one, so anything
    /// that compares ids alone accepts it -- that is the defect this pins.
    func testALateAnswerFromThePreviousActivationOfTheSameProfileReachesNeitherListNorNotification() {
        var activation = ProfileActivation(
            activeProfileID: "a",
            profileCount: 2,
            behaviors: ["b": InactiveBehavior()]
        )
        var list: [String] = ["a:initial"]
        var notifications: [String] = []

        func receive(_ ticket: RefreshTicket, payload: String) {
            switch activation.disposition(for: ticket) {
            case .discard:
                return
            case .cacheAndPresent:
                list = [payload]
                if activation.mayNotify(ticket.profileID) { notifications.append(payload) }
            case .cacheInactive(let profileID):
                if activation.mayNotify(profileID) { notifications.append(payload) }
            }
        }

        let firstActivationOfA = activation.currentTicket()
        activation.activate("b")
        activation.activate("a")

        receive(firstActivationOfA, payload: "a:stale")
        XCTAssertEqual(list, ["a:initial"], "the window still shows the current activation's numbers")
        XCTAssertEqual(notifications, [], "and nobody is told about a superseded answer")

        receive(activation.currentTicket(), payload: "a:fresh")
        XCTAssertEqual(list, ["a:fresh"])
        XCTAssertEqual(notifications, ["a:fresh"])
    }

    /// The same reply, one activation later: it is stale for the window but must not be confused
    /// with one that was never acceptable, so the inactive path is checked on its own.
    func testAnInactiveProfileThatKeepsPollingCachesWithoutTellingAnyone() {
        var activation = ProfileActivation(
            activeProfileID: "b",
            profileCount: 2,
            behaviors: ["a": InactiveBehavior(polling: .continue)]
        )
        var list: [String] = ["b:current"]
        var cached: [String: String] = [:]
        var notifications: [String] = []

        let ticket = activation.currentTicket(for: "a")
        switch activation.disposition(for: ticket) {
        case .cacheInactive(let profileID):
            cached[profileID] = "a:refreshed"
            if activation.mayNotify(profileID) { notifications.append("a:refreshed") }
        case .cacheAndPresent:
            XCTFail("a reply for an inactive profile must not be presented")
        case .discard:
            XCTFail("this profile asked to keep polling, so its cache may be kept fresh")
        }

        XCTAssertEqual(cached, ["a": "a:refreshed"])
        XCTAssertEqual(list, ["b:current"])
        XCTAssertEqual(notifications, [], "a profile nobody is looking at does not ring by default")

        activation.activate("a")
        XCTAssertEqual(
            activation.disposition(for: ticket), .discard,
            "after the switch the generation moved, so that reply is stale again"
        )
    }

    // MARK: - The stamp that carries a round to its publish

    func testTheStampMovesWithTheRoundItWasStartedWith() {
        var stamp = RefreshRoundStamp()
        stamp.begin(RefreshTicket(profileID: "a", generation: 1))
        XCTAssertNil(stamp.published, "a round in flight is not published yet")

        stamp.publish()
        XCTAssertEqual(stamp.published, RefreshTicket(profileID: "a", generation: 1))
        XCTAssertNil(stamp.inFlight, "publishing consumes the stamp")
    }

    func testASecondRoundNeverInheritsTheFirstOneSTicket() {
        var stamp = RefreshRoundStamp()
        stamp.begin(RefreshTicket(profileID: "a", generation: 1))
        stamp.publish()

        // From here on nobody stamps a round: an untracked round must publish `nil` rather than
        // leave the previous round's activation in place.
        stamp.publish()
        XCTAssertNil(stamp.published)

        stamp.begin(RefreshTicket(profileID: "b", generation: 2))
        stamp.publish()
        XCTAssertEqual(stamp.published, RefreshTicket(profileID: "b", generation: 2))
    }

    func testARoundStillFetchingDoesNotDisturbWhatWasAlreadyPublished() {
        var stamp = RefreshRoundStamp()
        stamp.begin(RefreshTicket(profileID: "a", generation: 1))
        stamp.publish()

        stamp.begin(RefreshTicket(profileID: "b", generation: 2))
        XCTAssertEqual(
            stamp.published, RefreshTicket(profileID: "a", generation: 1),
            "a surface drawing the published round must not see the next round's activation"
        )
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
        for profileID in ["a", "c"] {
            TractEvidence.record("ghpr.profile_refresh_gate") { scope in
                tractEmitBehavior(scope, profileID: profileID, behavior: activation.behavior(for: profileID))
                scope.emit("permission.badge", [
                    "profile_id": profileID,
                    "allowed": activation.contributesToBadge(profileID),
                ])
                scope.emit("permission.notifications", [
                    "profile_id": profileID,
                    "allowed": activation.mayNotify(profileID),
                ])
            }
        }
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
