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

/// Editing the team configuration writes through `ProfileStore`, so the page can be wrong in two
/// ways that matter: it can refuse a configuration the file would have refused anyway, or it can
/// write an answer that belongs to a configuration the human has already left. These pin the write
/// path, not the view.
@MainActor
final class SettingsTeamMembersEditingTests: XCTestCase {
    private var directory: URL!
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    override func setUpWithError() throws {
        try super.setUpWithError()
        directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("team-edit-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
        directory = nil
        try super.tearDownWithError()
    }

    private func store() -> ProfileStore { ProfileStore(directory: directory, clock: { self.now }) }

    private func seed(_ profiles: [Profile], active: String) throws {
        let store = store()
        var document = ProfilesDocument(profiles: profiles)
        document.activeProfileID = active
        _ = try store.applyProfiles(document, expectedRevision: store.snapshot().revision)
    }

    private func model() -> SettingsTeamMembersModel {
        SettingsTeamMembersModel(store: store(), now: { self.now })
    }

    private func profile(id: String, name: String, context: TeamContext?) -> Profile {
        Profile(id: id, name: name, kind: .team, teamContext: context)
    }

    func testAddMemberIsCaseInsensitivelyUnique() throws {
        try seed([profile(id: "team", name: "Gateway", context: TeamContext(memberSource: .manual, members: [TeamMemberEntry(login: "Ann")]))], active: "team")
        let model = model()

        XCTAssertFalse(model.addMember("ann"), "a login that differs only in case is the same person")
        XCTAssertTrue(model.addMember("  bob  "), "whitespace is trimmed, not part of the login")
        XCTAssertEqual(model.draft?.members, ["Ann", "bob"])
        XCTAssertFalse(model.addMember("   "), "an empty field is not a member")
    }

    func testSavePersistsMembersAndTheirSLAAndSurvivesReopen() throws {
        try seed([profile(id: "team", name: "Gateway", context: TeamContext(memberSource: .manual, members: [TeamMemberEntry(login: "ann")]))], active: "team")
        let model = model()

        XCTAssertTrue(model.addMember("bob"))
        model.setSLA(24, for: "bob")
        XCTAssertTrue(model.hasChanges, "the draft differs from what was loaded")
        XCTAssertTrue(model.save(), "a valid draft is written")
        XCTAssertFalse(model.hasChanges, "after a write the draft is the saved state")

        let reopened = self.model()
        XCTAssertEqual(reopened.draft?.members, ["ann", "bob"], "members come back after a reopen")
        XCTAssertEqual(reopened.draft?.slaHours["bob"], 24, "so does the SLA")
        XCTAssertNil(reopened.draft?.slaHours["ann"], "a member without an SLA stays without one")
    }

    func testAnEmptyHandWrittenRosterIsRefusedBeforeAnythingIsWritten() throws {
        // Seeded remote, then switched to hand-written: the store refuses a manual roster with
        // nobody in it, so the page must refuse it before the click, not after.
        try seed([profile(id: "team", name: "Gateway", context: TeamContext(
            memberSource: .githubTeam,
            githubTeam: GitHubTeamCache(org: "Kong", slug: "gateway", lastSyncedAt: now, logins: ["ann"])
        ))], active: "team")
        let model = model()

        model.setMemberSource(.manual)
        XCTAssertFalse(model.addMember(""))
        XCTAssertFalse(model.issues.isEmpty, "the page explains why before the click")
        XCTAssertFalse(model.save(), "the store would refuse this, so the page must too")
        XCTAssertNotNil(model.message)

        let context = store().snapshot().document.profiles.first { $0.id == "team" }?.teamContext
        XCTAssertEqual(context?.memberSource, .githubTeam, "nothing was written")
        XCTAssertEqual(context?.members, [], "nothing was written")
    }

    func testSaveSeedsTheTeamCacheSoAFreshConfigurationCanActuallySync() throws {
        // A team profile pointed at the remote roster but with no team named yet: the sync path
        // only follows a cache that already names the team it should ask for, so a configuration
        // the page accepts without seeding one would look set up and stay `.upToDate` forever.
        try seed([profile(id: "team", name: "Gateway", context: TeamContext(memberSource: .githubTeam))], active: "team")
        let model = model()

        XCTAssertEqual(model.draft?.org, "", "a configuration gap starts with no org to show")
        model.setOrg("Kong")
        model.setSlug("gateway")
        XCTAssertTrue(model.issues.isEmpty)
        XCTAssertTrue(model.save())

        let context = store().snapshot().document.profiles.first { $0.id == "team" }?.teamContext
        XCTAssertEqual(context?.githubTeam?.org, "Kong")
        XCTAssertEqual(context?.githubTeam?.slug, "gateway")
    }

    func testSwitchingToAManualRosterKeepsTheRemoteTeamAsReadOnlyHistory() throws {
        try seed([profile(id: "team", name: "Gateway", context: TeamContext(
            memberSource: .githubTeam,
            members: [TeamMemberEntry(login: "ann")],
            githubTeam: GitHubTeamCache(org: "Kong", slug: "gateway", lastSyncedAt: now, logins: ["ann", "bob"])
        ))], active: "team")
        let model = model()

        model.setMemberSource(.manual)
        XCTAssertTrue(model.issues.isEmpty, "the hand-written list is already non-empty")
        XCTAssertTrue(model.save())

        let context = store().snapshot().document.profiles.first { $0.id == "team" }?.teamContext
        XCTAssertEqual(context?.memberSource, .manual)
        XCTAssertEqual(context?.githubTeam?.slug, "gateway", "switching to manual does not erase the recorded team")
    }

    func testChangingTheTeamRebuildsTheCacheInsteadOfKeepingTheOldRoster() throws {
        try seed([profile(id: "team", name: "Gateway", context: TeamContext(
            memberSource: .githubTeam,
            githubTeam: GitHubTeamCache(
                org: "Kong", slug: "gateway",
                lastSyncedAt: now.addingTimeInterval(-1800),
                logins: ["ann", "bob"],
                lastFailure: TeamSyncFailure(reason: "rate limited", at: now.addingTimeInterval(-60))
            )
        ))], active: "team")
        let model = model()
        XCTAssertTrue(model.syncSummary.hasPrefix("Last attempt failed"),
                      "the recorded failure is what the page starts on")

        model.setSlug("payments")
        XCTAssertTrue(model.issues.isEmpty)
        XCTAssertTrue(model.save())

        let cache = store().snapshot().document.profiles.first { $0.id == "team" }?.teamContext?.githubTeam
        XCTAssertEqual(cache?.slug, "payments")
        XCTAssertEqual(cache?.logins, [], "another team's members are not this team's")
        XCTAssertNil(cache?.lastSyncedAt, "and its sync time says nothing about this one")
        XCTAssertNil(cache?.lastFailure, "nor does its failure")
        XCTAssertEqual(model.display?.state, .unavailable, "the page says it has not read this team yet")
    }

    func testSavingAnSLAReusesTheFilesKeyForThatPersonInsteadOfAddingACaseVariant() throws {
        var context = TeamContext(memberSource: .manual, members: [TeamMemberEntry(login: "Ann")])
        context.memberOverrides["Ann"] = MemberOverride(slaHours: 8)
        try seed([profile(id: "team", name: "Gateway", context: context)], active: "team")
        let model = model()

        // The screen hands back whatever case the row displayed in, which need not match the key
        // the file already holds: the write has to find that key, not add a second one beside it.
        model.setSLA(12, for: "ann")
        XCTAssertTrue(model.save())

        let overrides = store().snapshot().document.profiles.first { $0.id == "team" }?.teamContext?.memberOverrides
        XCTAssertEqual(overrides?.count, 1, "one person, one override")
        XCTAssertEqual(overrides.map { Array($0.keys) }, ["Ann"], "the file's own key survives, not the typed case")
        XCTAssertNil(overrides?["ann"], "no second, differently-cased key")
        XCTAssertEqual(overrides?["Ann"]?.slaHours, 12)
    }

    // MARK: - A sync answer belongs to the configuration that asked for it

    func testRefreshAsksForTheDraftsTeamAndReportsTheCount() async throws {
        try seed([profile(id: "team", name: "Gateway", context: TeamContext(
            memberSource: .githubTeam,
            githubTeam: GitHubTeamCache(org: "Kong", slug: "gateway")
        ))], active: "team")
        let model = model()
        var seen: TeamRosterRequest?
        model.refresher = { request in
            seen = request
            return .success(2)
        }

        await model.refresh()

        XCTAssertEqual(seen?.org, "Kong", "the fetch is for the team on screen, not a guess")
        XCTAssertEqual(seen?.slug, "gateway")
        XCTAssertEqual(model.message, "Synced 2 members.")
        XCTAssertFalse(model.isRefreshing)
    }

    func testARefreshAnswerThatLandedAfterAProfileSwitchIsNotShown() async throws {
        try seed([
            profile(id: "team-a", name: "Team A", context: TeamContext(
                memberSource: .githubTeam,
                githubTeam: GitHubTeamCache(org: "Kong", slug: "gateway")
            )),
            profile(id: "team-b", name: "Team B", context: TeamContext(
                memberSource: .githubTeam,
                githubTeam: GitHubTeamCache(org: "Kong", slug: "other")
            )),
        ], active: "team-a")
        let model = model()
        model.refresher = { _ in
            // The human switches profile while the fetch is out.
            let store = self.store()
            _ = try? store.use(profileID: "team-b", expectedRevision: store.snapshot().revision)
            return .success(5)
        }

        await model.refresh()

        XCTAssertNil(model.message, "an answer for page A is not reported on page B")
        XCTAssertEqual(model.profileName, "Team A", "the page was not reloaded onto the new profile behind the human's back")
    }

    func testAHandWrittenRosterNeverAsksGitHub() async throws {
        try seed([profile(id: "team", name: "Gateway", context: TeamContext(memberSource: .manual, members: [TeamMemberEntry(login: "ann")]))], active: "team")
        let model = model()
        var called = false
        model.refresher = { _ in
            called = true
            return .success(1)
        }

        await model.refresh()

        XCTAssertFalse(called, "manual means these people, full stop")
    }

    func testTheRefreshBacksOffWhenTheTeamIsNotFilledIn() async throws {
        try seed([profile(id: "team", name: "Gateway", context: TeamContext(memberSource: .githubTeam))], active: "team")
        let model = model()
        var called = false
        model.refresher = { _ in
            called = true
            return .success(1)
        }

        await model.refresh()

        XCTAssertFalse(called, "no org or slug: there is no team to ask for")
        XCTAssertEqual(model.message, "Enter the GitHub organization for the team.")
    }

    func testTheRefreshRequestIsFrozenAtClickTimeWithTheProfilesRevision() async throws {
        try seed([profile(id: "team", name: "Gateway", context: TeamContext(
            memberSource: .githubTeam,
            githubTeam: GitHubTeamCache(org: "Kong", slug: "gateway")
        ))], active: "team")
        let model = model()
        var seen: TeamRosterRequest?
        model.refresher = { request in
            seen = request
            return .success(1)
        }

        await model.refresh()

        XCTAssertEqual(seen?.profileID, "team", "the answer says which profile asked for it")
        XCTAssertEqual(seen?.revision, store().snapshot().revision,
                       "and which file the page was showing, so a later file refuses it")
    }

    /// The page's guard can only stop a late answer from being *shown*. The write itself has to
    /// refuse it, or a roster fetched for one moment lands on a file the person has since changed.
    func testARefreshAnswerLandingOnAMovedFileWritesNothing() async throws {
        try seed([profile(id: "team", name: "Gateway", context: TeamContext(
            memberSource: .githubTeam,
            githubTeam: GitHubTeamCache(org: "Kong", slug: "gateway")
        ))], active: "team")
        let model = model()
        var recorded: TeamMemberSync.RecordResult?
        model.refresher = { request in
            // Something else writes the same file while the read is out: a second tab, another
            // page, a reminder. The answer is still about the file this request read.
            let store = self.store()
            var document = store.snapshot().document
            document.profiles[0].name = "Renamed meanwhile"
            _ = try? store.applyProfiles(document, expectedRevision: store.snapshot().revision)
            recorded = try? TeamMemberSync.record(
                logins: ["ann", "bob"],
                org: request.org,
                slug: request.slug,
                at: Date(),
                store: store,
                profileID: request.profileID,
                expectedRevision: request.revision,
                expectedActiveProfileID: request.profileID
            )
            return .failure(TeamRosterRefreshFailure("The team configuration changed while the read was out; nothing was written."))
        }

        await model.refresh()

        XCTAssertEqual(recorded, .superseded, "the write refuses a file that moved under the request")
        XCTAssertEqual(store().snapshot().document.profiles.first { $0.id == "team" }?.teamContext?.githubTeam?.logins, [],
                       "nothing was written")
        XCTAssertEqual(model.message, "The team configuration changed while the read was out; nothing was written.")
    }

    /// A failed sync is a fact about the team, and it has to survive the page that saw it: a
    /// reopened page must not read like a team that simply has no members.
    func testARecordedFailureIsStillVisibleWhenThePageIsReopened() throws {
        try seed([profile(id: "team", name: "Gateway", context: TeamContext(
            memberSource: .githubTeam,
            members: [TeamMemberEntry(login: "carol")],
            githubTeam: GitHubTeamCache(org: "Kong", slug: "gateway")
        ))], active: "team")
        let store = self.store()
        let recorded = try TeamMemberSync.recordFailure(
            reason: "could not read the team: rate limited",
            org: "Kong",
            slug: "gateway",
            at: now,
            store: store,
            profileID: "team"
        )
        XCTAssertEqual(recorded, .written)

        let reopened = self.model()
        XCTAssertTrue(reopened.syncSummary.hasPrefix("Last attempt failed"),
                      "the status line says the last attempt failed, not 'never synced'")
        XCTAssertTrue(reopened.syncSummary.contains("rate limited"), "and why")
        XCTAssertEqual(reopened.display?.rows.map(\.login), ["carol"],
                       "the roster falls back to the hand-written list, as a recorded failure means")
        XCTAssertFalse(reopened.display?.notes.isEmpty ?? true, "the reason travels with the roster too")
    }
}
