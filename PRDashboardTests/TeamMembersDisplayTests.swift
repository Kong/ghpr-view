import XCTest
@testable import PRDashboard

/// The Settings roster has four states, and two of them could be mistaken for each other: an
/// unavailable roster is not a roster of zero people (errata E9). These pin the mapping so a view
/// never has to make that judgement itself.
final class TeamMembersDisplayTests: XCTestCase {
    func testUnavailableHasNoCountAndNoRows() {
        let display = TeamMembersDisplay(ResolvedMembers.unavailable)
        XCTAssertEqual(display.state, .unavailable)
        XCTAssertTrue(display.rows.isEmpty)
        XCTAssertNil(display.memberCount, "unavailable must not be shown as 0 members")
        XCTAssertFalse(display.notes.isEmpty, "the reason is kept, not dropped")
    }

    func testMembersCarryDisplayNameAndSLAWithDashForMissing() {
        let display = TeamMembersDisplay(ResolvedMembers(members: [
            TeamMember(login: "ann", displayName: "Ann", slaHours: 24),
            TeamMember(login: "bob"),
        ]))
        XCTAssertEqual(display.state, .members(stale: false))
        XCTAssertEqual(display.memberCount, 2)
        XCTAssertEqual(display.rows.map(\.title), ["Ann", "bob"])
        XCTAssertEqual(display.rows.map(\.slaHours), [24, nil], "no SLA stays nil for a '—', not 0")
    }

    func testStaleRosterIsStillMembersAndSaysWhy() {
        let display = TeamMembersDisplay(ResolvedMembers(
            members: [TeamMember(login: "ann")],
            isStale: true,
            diagnostics: [SavedViewsDiagnostic("Team roster is from an expired sync")]
        ))
        XCTAssertEqual(display.state, .members(stale: true))
        XCTAssertEqual(display.memberCount, 1)
        XCTAssertEqual(display.notes, ["Team roster is from an expired sync"])
    }

    func testEmptyButAvailableRosterIsZeroMembers() {
        // E9: a roster that really is empty is a real (zero) count, not the unavailable state.
        let display = TeamMembersDisplay(ResolvedMembers(members: []))
        XCTAssertEqual(display.state, .members(stale: false))
        XCTAssertEqual(display.memberCount, 0)
    }
}

/// The Settings page reads the **committed** document, so its only honest question is the
/// no-fetch one: the cache's own timestamp decides freshness. These pin that the page follows the
/// active profile and that it never invents a roster the resolver would not produce.
@MainActor
final class SettingsTeamMembersModelTests: XCTestCase {
    private var directory: URL!
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    override func setUpWithError() throws {
        try super.setUpWithError()
        directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("team-members-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
        directory = nil
        try super.tearDownWithError()
    }

    private func store() -> ProfileStore { ProfileStore(directory: directory, clock: { self.now }) }

    private func teamProfile(
        id: String,
        name: String,
        source: MemberSource = .githubTeam,
        members: [String] = [],
        lastSyncedAt: Date? = nil,
        logins: [String] = [],
        lastFailure: String? = nil
    ) -> Profile {
        Profile(
            id: id,
            name: name,
            kind: .team,
            teamContext: TeamContext(
                memberSource: source,
                members: members.map(TeamMemberEntry.init(login:)),
                githubTeam: GitHubTeamCache(
                    org: "Kong",
                    slug: "gateway",
                    lastSyncedAt: lastSyncedAt,
                    logins: logins,
                    lastFailure: lastFailure.map { TeamSyncFailure(reason: $0, at: now) }
                )
            )
        )
    }

    private func seed(_ profiles: [Profile], active: String) throws {
        let store = store()
        var document = ProfilesDocument(profiles: profiles)
        document.activeProfileID = active
        _ = try store.applyProfiles(document, expectedRevision: store.snapshot().revision)
    }

    private func model() -> SettingsTeamMembersModel {
        SettingsTeamMembersModel(store: store(), now: { self.now })
    }

    func testReadsTheActiveTeamProfilesFreshCache() throws {
        try seed([
            teamProfile(id: "team", name: "Gateway", lastSyncedAt: now.addingTimeInterval(-3600), logins: ["ann", "bob"])
        ], active: "team")

        let model = model()
        XCTAssertEqual(model.profileName, "Gateway")
        XCTAssertEqual(model.display?.state, .members(stale: false))
        XCTAssertEqual(model.display?.memberCount, 2, "the cached roster is the roster")
        XCTAssertNil(model.problem)
    }

    func testPersonalProfileHasNoRosterRatherThanAnEmptyOne() throws {
        try seed([
            Profile(id: "me", name: "Me", kind: .personal)
        ], active: "me")

        let model = model()
        XCTAssertEqual(model.profileName, "Me")
        XCTAssertNil(model.display, "a personal profile must not show an empty team")
    }

    func testTeamProfileWithNoRosterIsUnavailableNotZero() throws {
        try seed([
            teamProfile(id: "team", name: "Gateway", lastSyncedAt: nil, logins: [])
        ], active: "team")

        let model = model()
        XCTAssertEqual(model.display?.state, .unavailable)
        XCTAssertNil(model.display?.memberCount, "unavailable must never read as 0 members")
    }

    func testExpiredCacheIsShownAsStaleAndWhy() throws {
        try seed([
            teamProfile(id: "team", name: "Gateway", lastSyncedAt: now.addingTimeInterval(-25 * 3600), logins: ["ann"])
        ], active: "team")

        let model = model()
        XCTAssertEqual(model.display?.state, .members(stale: true))
        XCTAssertEqual(model.display?.memberCount, 1, "an expired roster is still a roster, just marked")
        XCTAssertEqual(model.display?.notes, ["Team roster is from an expired sync"])
    }

    func testManualSourceUsesTheHandWrittenRoster() throws {
        try seed([
            teamProfile(
                id: "team",
                name: "Gateway",
                source: .manual,
                members: ["carol"],
                lastSyncedAt: now.addingTimeInterval(-3600),
                logins: ["ann"]
            )
        ], active: "team")

        let model = model()
        XCTAssertEqual(model.display?.rows.map(\.login), ["carol"], "manual never shows the remote cache")
    }

    func testReloadFollowsTheProfileSwitchedUnderneathTheWindow() throws {
        try seed([
            teamProfile(id: "team-a", name: "Team A", lastSyncedAt: now.addingTimeInterval(-3600), logins: ["ann"]),
            teamProfile(id: "team-b", name: "Team B", lastSyncedAt: now.addingTimeInterval(-3600), logins: ["bob", "cid"]),
        ], active: "team-a")

        let model = model()
        XCTAssertEqual(model.profileName, "Team A")
        XCTAssertEqual(model.display?.memberCount, 1)

        let store = store()
        _ = try store.use(profileID: "team-b", expectedRevision: store.snapshot().revision)
        model.reload()
        XCTAssertEqual(model.profileName, "Team B")
        XCTAssertEqual(model.display?.memberCount, 2)
    }

    // MARK: - A recorded failure degrades the roster (E8), without being mistaken for freshness

    func testARecordedFailureFallsBackToTheHandWrittenRosterEvenWithAFreshCache() throws {
        try seed([
            teamProfile(
                id: "team",
                name: "Gateway",
                members: ["carol"],
                lastSyncedAt: now.addingTimeInterval(-3600),
                logins: ["ann", "bob"],
                lastFailure: "the team returned no members"
            )
        ], active: "team")

        let model = model()
        XCTAssertEqual(model.display?.rows.map(\.login), ["carol"],
                       "a recorded failure means the hand-written roster wins over the cache")
        XCTAssertFalse(model.display?.notes.isEmpty ?? true, "the reason is carried, not dropped")
        XCTAssertEqual(model.display?.state, .members(stale: false), "the hand-written list is not 'stale'")
    }

    func testARecordedFailureWithNoHandWrittenRosterIsUnavailableNotZero() throws {
        try seed([
            teamProfile(
                id: "team",
                name: "Gateway",
                members: [],
                lastSyncedAt: now.addingTimeInterval(-3600),
                logins: ["ann"],
                lastFailure: "team roster fetch failed: rate limited"
            )
        ], active: "team")

        let model = model()
        XCTAssertEqual(model.display?.state, .unavailable)
        XCTAssertNil(model.display?.memberCount, "unavailable must never read as 0 members")
    }

    func testASuccessfulSyncClearsTheFailureSoTheRemoteRosterIsFreshAgain() throws {
        try seed([
            teamProfile(
                id: "team",
                name: "Gateway",
                members: ["carol"],
                lastSyncedAt: now.addingTimeInterval(-3600),
                logins: ["ann", "bob"],
                lastFailure: nil
            )
        ], active: "team")

        let model = model()
        XCTAssertEqual(Set(model.display?.rows.map(\.login) ?? []), ["ann", "bob"],
                       "no failure recorded: the remote roster is the roster again")
        XCTAssertEqual(model.display?.state, .members(stale: false))
    }
}
