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
                    org: "SampleOrg",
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
            githubTeam: GitHubTeamCache(org: "SampleOrg", slug: "gateway", lastSyncedAt: now, logins: ["ann"])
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
        model.setOrg("SampleOrg")
        model.setSlug("gateway")
        XCTAssertTrue(model.issues.isEmpty)
        XCTAssertTrue(model.save())

        let context = store().snapshot().document.profiles.first { $0.id == "team" }?.teamContext
        XCTAssertEqual(context?.githubTeam?.org, "SampleOrg")
        XCTAssertEqual(context?.githubTeam?.slug, "gateway")
    }

    func testSwitchingToAManualRosterKeepsTheRemoteTeamAsReadOnlyHistory() throws {
        try seed([profile(id: "team", name: "Gateway", context: TeamContext(
            memberSource: .githubTeam,
            members: [TeamMemberEntry(login: "ann")],
            githubTeam: GitHubTeamCache(org: "SampleOrg", slug: "gateway", lastSyncedAt: now, logins: ["ann", "bob"])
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
                org: "SampleOrg", slug: "gateway",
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
            githubTeam: GitHubTeamCache(org: "SampleOrg", slug: "gateway")
        ))], active: "team")
        let model = model()
        var seen: TeamRosterRequest?
        model.refresher = { request in
            seen = request
            return .success(TeamRosterRefreshOutcome(memberCount: 2, revision: nil))
        }

        await model.refresh()

        XCTAssertEqual(seen?.org, "SampleOrg", "the fetch is for the team on screen, not a guess")
        XCTAssertEqual(seen?.slug, "gateway")
        XCTAssertEqual(model.message, "Synced 2 members.")
        XCTAssertFalse(model.isRefreshing)
    }

    func testASyncThatWroteTheRosterRecomputesTeamOps() async throws {
        try seed([profile(id: "team", name: "Gateway", context: TeamContext(
            memberSource: .githubTeam,
            githubTeam: GitHubTeamCache(org: "SampleOrg", slug: "gateway")
        ))], active: "team")
        let model = model()
        var pushes = 0
        model.onRosterCommitted = { pushes += 1 }
        model.refresher = { _ in .success(TeamRosterRefreshOutcome(memberCount: 2, revision: 7)) }

        await model.refresh()

        XCTAssertEqual(pushes, 1, "a sync that wrote the roster recomputes the round")
    }

    func testASyncThatWroteNothingDoesNotRecomputeTeamOps() async throws {
        try seed([profile(id: "team", name: "Gateway", context: TeamContext(
            memberSource: .githubTeam,
            githubTeam: GitHubTeamCache(org: "SampleOrg", slug: "gateway")
        ))], active: "team")
        let model = model()
        var pushes = 0
        model.onRosterCommitted = { pushes += 1 }
        model.refresher = { _ in .success(TeamRosterRefreshOutcome(memberCount: 2, revision: nil)) }

        await model.refresh()

        XCTAssertEqual(pushes, 0, "an unchanged roster moves nothing")
        XCTAssertEqual(model.message, "Synced 2 members.")
    }

    func testASyncFailureThatRecordedItselfRecomputesTeamOps() async throws {
        try seed([profile(id: "team", name: "Gateway", context: TeamContext(
            memberSource: .githubTeam,
            githubTeam: GitHubTeamCache(org: "SampleOrg", slug: "gateway")
        ))], active: "team")
        let model = model()
        var pushes = 0
        model.onRosterCommitted = { pushes += 1 }
        model.refresher = { _ in
            .failure(TeamRosterRefreshFailure("Could not read the team: offline", revision: 9))
        }

        await model.refresh()

        XCTAssertEqual(pushes, 1, "a recorded failure is a write and shows up in the Workspace")
        XCTAssertEqual(model.message, "Could not read the team: offline")
    }

    func testARefusedSyncFailureWritesNothingAndDoesNotRecompute() async throws {
        try seed([profile(id: "team", name: "Gateway", context: TeamContext(
            memberSource: .githubTeam,
            githubTeam: GitHubTeamCache(org: "SampleOrg", slug: "gateway")
        ))], active: "team")
        let model = model()
        var pushes = 0
        model.onRosterCommitted = { pushes += 1 }
        model.refresher = { _ in
            .failure(TeamRosterRefreshFailure("The team configuration changed while the read was out; nothing was written."))
        }

        await model.refresh()

        XCTAssertEqual(pushes, 0, "a refusal that wrote nothing changes nothing to recompute")
    }

    func testARefreshAnswerThatLandedAfterAProfileSwitchIsNotShown() async throws {
        try seed([
            profile(id: "team-a", name: "Team A", context: TeamContext(
                memberSource: .githubTeam,
                githubTeam: GitHubTeamCache(org: "SampleOrg", slug: "gateway")
            )),
            profile(id: "team-b", name: "Team B", context: TeamContext(
                memberSource: .githubTeam,
                githubTeam: GitHubTeamCache(org: "SampleOrg", slug: "other")
            )),
        ], active: "team-a")
        let model = model()
        model.refresher = { _ in
            // The human switches profile while the fetch is out.
            let store = self.store()
            _ = try? store.use(profileID: "team-b", expectedRevision: store.snapshot().revision)
            return .success(TeamRosterRefreshOutcome(memberCount: 5, revision: nil))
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
            return .success(TeamRosterRefreshOutcome(memberCount: 1, revision: nil))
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
            return .success(TeamRosterRefreshOutcome(memberCount: 1, revision: nil))
        }

        await model.refresh()

        XCTAssertFalse(called, "no org or slug: there is no team to ask for")
        XCTAssertEqual(model.message, "Enter the GitHub organization for the team.")
    }

    func testTheRefreshRequestIsFrozenAtClickTimeWithTheProfilesRevision() async throws {
        try seed([profile(id: "team", name: "Gateway", context: TeamContext(
            memberSource: .githubTeam,
            githubTeam: GitHubTeamCache(org: "SampleOrg", slug: "gateway")
        ))], active: "team")
        let model = model()
        var seen: TeamRosterRequest?
        model.refresher = { request in
            seen = request
            return .success(TeamRosterRefreshOutcome(memberCount: 1, revision: nil))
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
            githubTeam: GitHubTeamCache(org: "SampleOrg", slug: "gateway")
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
            githubTeam: GitHubTeamCache(org: "SampleOrg", slug: "gateway")
        ))], active: "team")
        let store = self.store()
        let recorded = try TeamMemberSync.recordFailure(
            reason: "could not read the team: rate limited",
            org: "SampleOrg",
            slug: "gateway",
            at: now,
            store: store,
            profileID: "team"
        )
        XCTAssertNotNil(recorded.writtenRevision, "the failure was recorded")

        let reopened = self.model()
        XCTAssertTrue(reopened.syncSummary.hasPrefix("Last attempt failed"),
                      "the status line says the last attempt failed, not 'never synced'")
        XCTAssertTrue(reopened.syncSummary.contains("rate limited"), "and why")
        XCTAssertEqual(reopened.display?.rows.map(\.login), ["carol"],
                       "the roster falls back to the hand-written list, as a recorded failure means")
        XCTAssertFalse(reopened.display?.notes.isEmpty ?? true, "the reason travels with the roster too")
    }

    // MARK: - The draft is written onto the file it was read from, and only onto that

    private func members(of profileID: String) -> [String]? {
        store().snapshot().document.profiles.first { $0.id == profileID }?.teamContext?.members.map(\.login)
    }

    /// The save is pinned to the revision the page loaded. Without that it takes a fresh snapshot,
    /// writes the older draft onto it, and quietly puts back a roster somebody else had already
    /// changed — the compare-and-swap does not notice, because it compares against the newer file.
    func testADraftOlderThanTheFileIsRefusedAndDiscardLoadsWhatIsThere() throws {
        try seed([profile(id: "team", name: "Gateway", context: TeamContext(
            memberSource: .manual,
            members: [TeamMemberEntry(login: "ann")]
        ))], active: "team")
        let model = model()
        XCTAssertTrue(model.addMember("carol"))

        // Another writer — a second window, the socket — changes the roster after the page opened.
        let store = self.store()
        var document = store.snapshot().document
        document.profiles[0].teamContext?.members = [
            TeamMemberEntry(login: "ann"), TeamMemberEntry(login: "bob")
        ]
        _ = try store.applyProfiles(document, expectedRevision: store.snapshot().revision)

        XCTAssertFalse(model.save(), "the draft describes an older file")
        XCTAssertEqual(model.message?.contains("updated elsewhere"), true, "the page says what happened")
        XCTAssertEqual(model.message?.contains("Reopen"), false, "and does not send the person away from their edits")
        XCTAssertEqual(model.draft?.members, ["ann", "carol"], "the draft survives the refusal")
        XCTAssertTrue(model.hasChanges, "and is still unsaved")
        XCTAssertEqual(members(of: "team"), ["ann", "bob"], "the file keeps what the other writer wrote")

        // Discard is the way out: it drops the draft and reads the file, so the page works again.
        model.discard()
        XCTAssertEqual(model.draft?.members, ["ann", "bob"], "discard loads what the file now holds")
        XCTAssertFalse(model.hasChanges)
        XCTAssertNil(model.message, "and takes the stale warning with it")

        XCTAssertTrue(model.addMember("eve"))
        XCTAssertTrue(model.save(), "a fresh edit saves against the version the page now shows")
        XCTAssertEqual(members(of: "team"), ["ann", "bob", "eve"])
    }

    /// Discard reloads the currently active profile; the title, draft and later save must all name
    /// the same profile, rather than showing one while writing the other.
    func testDiscardAfterAnActiveProfileSwitchLoadsAndSavesThatProfile() throws {
        try seed([
            profile(id: "team-a", name: "Gateway", context: TeamContext(
                memberSource: .manual,
                members: [TeamMemberEntry(login: "ann")]
            )),
            profile(id: "team-b", name: "Payments", context: TeamContext(
                memberSource: .manual,
                members: [TeamMemberEntry(login: "bob")]
            ))
        ], active: "team-a")
        let model = model()
        XCTAssertTrue(model.addMember("carol"))

        let store = self.store()
        _ = try store.use(profileID: "team-b", expectedRevision: store.snapshot().revision)
        model.discard()

        XCTAssertEqual(model.profileName, "Payments")
        XCTAssertEqual(model.draft?.members, ["bob"])
        XCTAssertFalse(model.hasChanges)
        XCTAssertTrue(model.addMember("dave"))
        XCTAssertTrue(model.save())
        XCTAssertEqual(members(of: "team-a"), ["ann"], "the page did not keep writing the old profile")
        XCTAssertEqual(members(of: "team-b"), ["bob", "dave"], "it saved the profile shown by the page")
    }

    /// "Sync now" writes the team cache and nothing else, so it must leave the editor alone — and
    /// the page's own write must not make the next save look stale.
    func testASyncKeepsUnsavedEditsAndTheDraftCanStillBeSaved() async throws {
        try seed([profile(id: "team", name: "Gateway", context: TeamContext(
            memberSource: .githubTeam,
            githubTeam: GitHubTeamCache(org: "SampleOrg", slug: "gateway")
        ))], active: "team")
        let model = model()
        XCTAssertTrue(model.addMember("carol"))
        model.setSLA(12, for: "carol")

        model.refresher = { request in
            let recorded = try? TeamMemberSync.record(
                logins: ["ann", "bob"],
                org: request.org,
                slug: request.slug,
                at: self.now,
                store: self.store(),
                profileID: request.profileID,
                expectedRevision: request.revision,
                expectedActiveProfileID: request.profileID
            )
            return .success(TeamRosterRefreshOutcome(
                memberCount: 2,
                revision: recorded?.writtenRevision
            ))
        }

        await model.refresh()

        XCTAssertEqual(model.message, "Synced 2 members.")
        XCTAssertEqual(model.draft?.members, ["carol"], "the edit made before the sync is still there")
        XCTAssertEqual(model.draft?.slaHours["carol"], 12)
        XCTAssertTrue(model.hasChanges, "and is still unsaved")
        XCTAssertEqual(model.display?.rows.map(\.login), ["ann", "bob"], "the roster on screen is the synced one")

        XCTAssertTrue(model.save(), "the page's own sync moved the base, so this draft is not stale")
        let context = store().snapshot().document.profiles.first { $0.id == "team" }?.teamContext
        XCTAssertEqual(context?.members.map(\.login), ["carol"])
        XCTAssertEqual(context?.memberOverrides["carol"]?.slaHours, 12)
        XCTAssertEqual(context?.githubTeam?.logins, ["ann", "bob"], "saving keeps the roster the sync brought")
    }

    /// The base moves onto the revision the write transaction produced, never onto a revision read
    /// afterwards: a write that lands in between has to stay a conflict, or it would be accepted.
    func testAWriteThatLandsAfterTheSyncsOwnWriteStillRefusesTheDraft() async throws {
        try seed([profile(id: "team", name: "Gateway", context: TeamContext(
            memberSource: .githubTeam,
            githubTeam: GitHubTeamCache(org: "SampleOrg", slug: "gateway")
        ))], active: "team")
        let model = model()
        XCTAssertTrue(model.addMember("carol"))

        model.refresher = { request in
            let store = self.store()
            let recorded = try? TeamMemberSync.record(
                logins: ["ann"],
                org: request.org,
                slug: request.slug,
                at: self.now,
                store: store,
                profileID: request.profileID,
                expectedRevision: request.revision,
                expectedActiveProfileID: request.profileID
            )
            // Someone writes before the page even sees the answer.
            var document = store.snapshot().document
            document.profiles[0].teamContext?.members = [TeamMemberEntry(login: "dave")]
            _ = try? store.applyProfiles(document, expectedRevision: store.snapshot().revision)
            return .success(TeamRosterRefreshOutcome(
                memberCount: 1,
                revision: recorded?.writtenRevision
            ))
        }

        await model.refresh()

        XCTAssertFalse(model.save(), "the file has moved past the revision the sync wrote")
        XCTAssertEqual(model.message?.contains("updated elsewhere"), true)
        XCTAssertEqual(model.draft?.members, ["carol"], "the draft survives")
        XCTAssertTrue(model.hasChanges)
        XCTAssertEqual(members(of: "team"), ["dave"], "and the other writer's roster is untouched")
    }

    /// Coming back to the Team page is not a reason to lose work in progress: the page keeps the
    /// draft and the base, and only redraws what the file holds. The trade-off is the same one a
    /// sync answer makes — if the file moved while the edits were being typed, the next save is
    /// refused as stale and Discard is the way out.
    func testRevisitingTheTeamPageKeepsUnsavedEdits() throws {
        try seed([profile(id: "team", name: "Gateway", context: TeamContext(
            memberSource: .manual,
            members: [TeamMemberEntry(login: "ann")]
        ))], active: "team")
        let model = model()
        XCTAssertTrue(model.addMember("carol"))

        model.revisit()

        XCTAssertEqual(model.draft?.members, ["ann", "carol"], "a tab switch keeps what was typed")
        XCTAssertTrue(model.hasChanges)

        // Another writer moves the file while the page is open; the draft still wins, as its own.
        let store = self.store()
        var document = store.snapshot().document
        document.profiles[0].teamContext?.members = [TeamMemberEntry(login: "dave")]
        _ = try store.applyProfiles(document, expectedRevision: store.snapshot().revision)

        model.revisit()

        XCTAssertEqual(model.draft?.members, ["ann", "carol"], "still the edits, not the file")
        XCTAssertEqual(model.display?.rows.map(\.login), ["dave"], "but the roster on screen is the file's")
        XCTAssertFalse(model.save(), "the base did not follow the file, so the save is stale")
        XCTAssertEqual(model.message, SettingsTeamMembersModel.staleDraftMessage)
        XCTAssertEqual(members(of: "team"), ["dave"], "and the other writer's roster is untouched")
    }

    /// A clean page has nothing to protect, so coming back to it reads the file again — the way
    /// opening the page does.
    func testRevisitingACleanTeamPageReadsTheFileAgain() throws {
        try seed([profile(id: "team", name: "Gateway", context: TeamContext(
            memberSource: .manual,
            members: [TeamMemberEntry(login: "ann")]
        ))], active: "team")
        let model = model()
        XCTAssertFalse(model.hasChanges)

        let store = self.store()
        var document = store.snapshot().document
        document.profiles[0].teamContext?.members = [TeamMemberEntry(login: "ann"), TeamMemberEntry(login: "bob")]
        _ = try store.applyProfiles(document, expectedRevision: store.snapshot().revision)

        model.revisit()

        XCTAssertEqual(model.draft?.members, ["ann", "bob"], "a clean page shows the file as it is now")
        XCTAssertEqual(model.display?.rows.map(\.login), ["ann", "bob"])
        XCTAssertFalse(model.hasChanges)
        XCTAssertTrue(model.addMember("eve"))
        XCTAssertTrue(model.save(), "and the base came with the read, so the next save is not stale")
        XCTAssertEqual(members(of: "team"), ["ann", "bob", "eve"])
    }

    /// A clean page gets the same rule as a dirty one: a sync answer refreshes what the file holds,
    /// but the draft it was read from and the revision it is saved against stay where they were. A
    /// write that lands after the sync's own write is still a conflict — only a Discard loads it.
    func testACleanPageKeepsItsBaseWhenAWriteFollowsTheSyncsOwnWrite() async throws {
        try seed([profile(id: "team", name: "Gateway", context: TeamContext(
            memberSource: .githubTeam,
            githubTeam: GitHubTeamCache(org: "SampleOrg", slug: "gateway")
        ))], active: "team")
        let model = model()
        XCTAssertFalse(model.hasChanges, "the page is clean: nothing typed, nothing to lose")

        model.refresher = { request in
            let store = self.store()
            let recorded = try? TeamMemberSync.record(
                logins: ["ann"],
                org: request.org,
                slug: request.slug,
                at: self.now,
                store: store,
                profileID: request.profileID,
                expectedRevision: request.revision,
                expectedActiveProfileID: request.profileID
            )
            // Someone writes after the sync landed but before the page hears about it.
            var document = store.snapshot().document
            document.profiles[0].teamContext?.members = [TeamMemberEntry(login: "dave")]
            _ = try? store.applyProfiles(document, expectedRevision: store.snapshot().revision)
            return .success(TeamRosterRefreshOutcome(
                memberCount: 1,
                revision: recorded?.writtenRevision
            ))
        }

        await model.refresh()

        XCTAssertEqual(model.message, "Synced 1 member.")
        XCTAssertFalse(model.hasChanges, "the re-read does not replace the draft, clean or not")
        XCTAssertTrue(model.addMember("carol"))
        XCTAssertFalse(model.save(), "the file moved past the revision the sync wrote, so the draft is stale")
        XCTAssertEqual(model.message, SettingsTeamMembersModel.staleDraftMessage,
                       "the page says the file moved and that the edits are still here")
        XCTAssertTrue(model.hasChanges)
        XCTAssertEqual(members(of: "team"), ["dave"], "and the other writer's roster is untouched")

        // Only an explicit Discard takes the file's version, draft and base together.
        model.discard()
        XCTAssertEqual(model.draft?.members, ["dave"])
        XCTAssertFalse(model.hasChanges)
        XCTAssertTrue(model.addMember("eve"))
        XCTAssertTrue(model.save(), "after the discard the page saves onto what it now shows")
        XCTAssertEqual(members(of: "team"), ["dave", "eve"])
    }

    /// The other half of the same rule: an answer that wrote nothing carries no revision, so it
    /// cannot move the base onto a file somebody else has updated in the meantime.
    func testACleanPageDoesNotAdoptARevisionItDidNotWrite() async throws {
        try seed([profile(id: "team", name: "Gateway", context: TeamContext(
            memberSource: .githubTeam,
            githubTeam: GitHubTeamCache(org: "SampleOrg", slug: "gateway")
        ))], active: "team")
        let model = model()
        let store = self.store()
        model.refresher = { _ in
            // The file already held this answer, so nothing was written: no revision comes back.
            var document = store.snapshot().document
            document.profiles[0].teamContext?.members = [TeamMemberEntry(login: "dave")]
            _ = try? store.applyProfiles(document, expectedRevision: store.snapshot().revision)
            return .success(TeamRosterRefreshOutcome(memberCount: 2, revision: nil))
        }

        await model.refresh()

        XCTAssertFalse(model.hasChanges, "the re-read does not touch the draft")
        XCTAssertTrue(model.addMember("carol"))
        XCTAssertFalse(model.save(), "an answer that wrote nothing cannot move the base onto a newer file")
        XCTAssertEqual(model.message, SettingsTeamMembersModel.staleDraftMessage)
        XCTAssertTrue(model.hasChanges)
        XCTAssertEqual(members(of: "team"), ["dave"], "the other writer's roster is untouched")
    }

    /// A save shows what the file now holds, built from the transaction that wrote it: the typed
    /// text is normalised on the way in, and a save that just landed is not an unsaved edit.
    func testASaveShowsTheStoredConfigurationAndLeavesNothingUnsaved() throws {
        try seed([profile(id: "team", name: "Gateway", context: TeamContext(
            memberSource: .githubTeam,
            githubTeam: GitHubTeamCache(org: "SampleOrg", slug: "gateway")
        ))], active: "team")
        let model = model()
        model.setOrg("  SampleOrg  ")
        XCTAssertTrue(model.hasChanges)

        XCTAssertTrue(model.save())

        XCTAssertEqual(model.message, "Saved.")
        XCTAssertEqual(model.draft?.org, "SampleOrg", "the page shows what the file holds, not what was typed")
        XCTAssertEqual(model.draft?.slug, "gateway")
        XCTAssertFalse(model.hasChanges, "a save that just landed is not an unsaved edit")
    }

    /// Saving does not read the file again: a write that lands after the transaction stays somebody
    /// else's, so the page keeps showing what it saved and the next save has to conflict.
    func testAWriteThatLandsAfterASaveIsNotTakenAsPartOfIt() throws {
        try seed([profile(id: "team", name: "Gateway", context: TeamContext(
            memberSource: .manual,
            members: [TeamMemberEntry(login: "ann")]
        ))], active: "team")
        let model = model()
        XCTAssertTrue(model.addMember("carol"))
        XCTAssertTrue(model.save())
        let shown = model.display?.rows.map(\.login)
        XCTAssertEqual(shown, ["ann", "carol"], "the page shows what the save wrote")

        // Someone writes after our save landed, before the person looks at the page again.
        let store = self.store()
        var document = store.snapshot().document
        document.profiles[0].teamContext?.members = [TeamMemberEntry(login: "dave")]
        _ = try store.applyProfiles(document, expectedRevision: store.snapshot().revision)

        XCTAssertEqual(model.display?.rows.map(\.login), shown, "saving does not read the file again")
        XCTAssertFalse(model.hasChanges)
        XCTAssertTrue(model.addMember("erin"))
        XCTAssertFalse(model.save(), "the base is the revision this page's own save wrote")
        XCTAssertEqual(model.message, SettingsTeamMembersModel.staleDraftMessage)
        XCTAssertEqual(model.draft?.members, ["ann", "carol", "erin"], "the draft survives the refusal")
        XCTAssertEqual(members(of: "team"), ["dave"], "and the other writer's roster is untouched")
    }

    /// A failure that still recorded itself (`lastFailure`) wrote the file. The page has to move
    /// with it, or the person is told their next save is stale and sent off to lose their edits.
    func testAFailureThatRecordedItselfStillLetsTheDraftBeSaved() async throws {
        try seed([profile(id: "team", name: "Gateway", context: TeamContext(
            memberSource: .githubTeam,
            githubTeam: GitHubTeamCache(org: "SampleOrg", slug: "gateway")
        ))], active: "team")
        let model = model()
        XCTAssertTrue(model.addMember("carol"))

        model.refresher = { request in
            let recorded = try? TeamMemberSync.recordFailure(
                reason: "could not read the team: rate limited",
                org: request.org,
                slug: request.slug,
                at: self.now,
                store: self.store(),
                profileID: request.profileID,
                expectedRevision: request.revision,
                expectedActiveProfileID: request.profileID
            )
            return .failure(TeamRosterRefreshFailure(
                "Could not read the team: rate limited",
                revision: recorded?.writtenRevision
            ))
        }

        await model.refresh()

        XCTAssertEqual(model.message, "Could not read the team: rate limited", "the answer is still a failure")
        XCTAssertTrue(model.save(), "but the recorded failure moved the file, and the page moved with it")
        XCTAssertEqual(members(of: "team"), ["carol"])
    }

    /// The other half: a failure the store refused to record — the profile does not name that team —
    /// wrote nothing, so the base stays put and the save still works.
    func testAFailureTheTeamGuardRefusedLeavesTheSaveBaseAlone() async throws {
        try seed([profile(id: "team", name: "Gateway", context: TeamContext(
            memberSource: .githubTeam,
            githubTeam: GitHubTeamCache(org: "SampleOrg", slug: "gateway")
        ))], active: "team")
        let model = model()
        XCTAssertTrue(model.addMember("carol"))

        model.refresher = { request in
            let recorded = try? TeamMemberSync.recordFailure(
                reason: "could not read the team",
                org: "Other",
                slug: "team",
                at: self.now,
                store: self.store(),
                profileID: request.profileID,
                expectedRevision: request.revision,
                expectedActiveProfileID: request.profileID
            )
            XCTAssertEqual(recorded, .superseded, "the guard refuses a team the profile does not name")
            return .failure(TeamRosterRefreshFailure(
                "Could not read the team",
                revision: recorded?.writtenRevision
            ))
        }

        await model.refresh()

        XCTAssertTrue(model.save(), "nothing was written, so the page's base is still the file's")
        XCTAssertEqual(members(of: "team"), ["carol"])
    }

    /// Edits typed while the read is out are the ones this whole path exists to keep.
    func testEditsMadeWhileTheReadIsOutSurviveTheAnswer() async throws {
        try seed([profile(id: "team", name: "Gateway", context: TeamContext(
            memberSource: .githubTeam,
            members: [TeamMemberEntry(login: "ann")],
            githubTeam: GitHubTeamCache(org: "SampleOrg", slug: "gateway")
        ))], active: "team")
        let model = model()
        let started = expectation(description: "the read is out")
        let gate = ResumeGate()
        model.refresher = { _ in
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                gate.resume = { continuation.resume() }
                started.fulfill()
            }
            return .success(TeamRosterRefreshOutcome(memberCount: 1, revision: nil))
        }

        let running = Task { await model.refresh() }
        await fulfillment(of: [started], timeout: 5)
        await MainActor.run { model.setSLA(7, for: "ann") }
        gate.resume?()
        await running.value

        XCTAssertEqual(model.draft?.slaHours["ann"], 7, "an edit made while the read was out is not lost")
        XCTAssertTrue(model.hasChanges)
    }

    /// A discard while an answer is on its way reads the file, which can be newer than the revision
    /// the answer was produced against. That answer must not put the base back where it was.
    func testAnAnswerThatArrivesAfterADiscardDoesNotPutTheBaseBack() async throws {
        try seed([profile(id: "team", name: "Gateway", context: TeamContext(
            memberSource: .githubTeam,
            githubTeam: GitHubTeamCache(org: "SampleOrg", slug: "gateway")
        ))], active: "team")
        let model = model()
        XCTAssertTrue(model.addMember("carol"))

        let started = expectation(description: "the sync was written, the answer is held")
        let gate = ResumeGate()
        model.refresher = { request in
            let store = self.store()
            let recorded = try? TeamMemberSync.record(
                logins: ["ann"],
                org: request.org,
                slug: request.slug,
                at: self.now,
                store: store,
                profileID: request.profileID,
                expectedRevision: request.revision,
                expectedActiveProfileID: request.profileID
            )
            // Someone else writes after the sync landed but before the page hears about it.
            var document = store.snapshot().document
            document.profiles[0].teamContext?.members = [TeamMemberEntry(login: "dave")]
            _ = try? store.applyProfiles(document, expectedRevision: store.snapshot().revision)
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                gate.resume = { continuation.resume() }
                started.fulfill()
            }
            return .success(TeamRosterRefreshOutcome(
                memberCount: 1,
                revision: recorded?.writtenRevision
            ))
        }

        let running = Task { await model.refresh() }
        await fulfillment(of: [started], timeout: 5)
        // The person gives up on the edits and loads the file as it stands.
        await MainActor.run { model.discard() }
        gate.resume?()
        await running.value

        XCTAssertEqual(model.draft?.members, ["dave"], "the page shows what the file holds")
        XCTAssertFalse(model.hasChanges)
        XCTAssertTrue(model.addMember("eve"))
        XCTAssertTrue(model.save(), "the base was not rolled back to the sync's revision")
        XCTAssertEqual(members(of: "team"), ["dave", "eve"])
    }

    /// The answer is drawn from the same read that decides whether the page still owns it. A profile
    /// switched underneath the window leaves the whole page as it was — title, roster and draft —
    /// rather than naming one profile while the editor holds another.
    func testAnAnswerForAProfileTheWindowHasLeftDoesNotRepaintThePage() async throws {
        try seed([
            profile(id: "team-a", name: "Gateway", context: TeamContext(
                memberSource: .githubTeam,
                githubTeam: GitHubTeamCache(
                    org: "SampleOrg",
                    slug: "gateway",
                    lastSyncedAt: now,
                    logins: ["ann"]
                )
            )),
            profile(id: "team-b", name: "Payments", context: TeamContext(
                memberSource: .manual,
                members: [TeamMemberEntry(login: "bob")]
            ))
        ], active: "team-a")
        let model = model()
        XCTAssertTrue(model.addMember("carol"))
        model.refresher = { _ in
            // Another window switches the active profile while the read is out.
            let store = self.store()
            _ = try? store.use(profileID: "team-b", expectedRevision: store.snapshot().revision)
            return .success(TeamRosterRefreshOutcome(memberCount: 1, revision: nil))
        }

        await model.refresh()

        XCTAssertEqual(model.profileName, "Gateway", "the page still names the profile it edits")
        XCTAssertEqual(model.display?.rows.map(\.login), ["ann"], "and draws that profile's roster, not another's")
        XCTAssertEqual(model.draft?.members, ["carol"], "the draft is untouched")
        XCTAssertNil(model.message, "an answer for a page that is gone says nothing")
    }
}

/// Holds an async answer open until the test lets it go.
private final class ResumeGate {
    var resume: (() -> Void)?
}
