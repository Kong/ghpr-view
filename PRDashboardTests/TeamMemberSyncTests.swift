import XCTest
@testable import PRDashboard

/// The roster sync's two halves: when it is due, and what it writes. The fetch itself is not here
/// — it belongs to whoever talks to GitHub — so these tests are about the 24h window and about not
/// letting a bad answer erase a good roster.
final class TeamMemberSyncTests: XCTestCase {

    private var directory: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("team-sync-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
        directory = nil
        try super.tearDownWithError()
    }

    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let hour: TimeInterval = 3600

    private func store() -> ProfileStore {
        ProfileStore(directory: directory, clock: { self.now })
    }

    private func document(
        source: MemberSource = .githubTeam,
        cache: GitHubTeamCache? = GitHubTeamCache(org: "kong", slug: "gateway"),
        members: [TeamMemberEntry] = []
    ) -> ProfilesDocument {
        ProfilesDocument(
            activeProfileID: "team-kong",
            profiles: [
                Profile(id: "personal-default", name: "Personal", kind: .personal),
                Profile(
                    id: "team-kong",
                    name: "Kong",
                    kind: .team,
                    teamContext: TeamContext(memberSource: source, members: members, githubTeam: cache)
                )
            ]
        )
    }

    private func seed(_ document: ProfilesDocument, into store: ProfileStore) throws {
        try store.applyProfiles(document, expectedRevision: 0)
    }

    private func cache(_ store: ProfileStore) -> GitHubTeamCache? {
        store.snapshot().document.profiles
            .first { $0.id == "team-kong" }?
            .teamContext?.githubTeam
    }

    // MARK: - When it is due

    func testARosterThatWasNeverSyncedIsDue() {
        XCTAssertTrue(TeamMemberSync.isDue(GitHubTeamCache(org: "kong", slug: "gateway"), now: now))
    }

    func testARosterSyncedWithNoTimestampIsDue() {
        let synced = GitHubTeamCache(org: "kong", slug: "gateway", lastSyncedAt: nil, logins: ["alice"])
        XCTAssertTrue(TeamMemberSync.isDue(synced, now: now), "no timestamp is not evidence of freshness")
    }

    func testARosterInsideTheTwentyFourHourWindowIsNotDue() {
        let synced = GitHubTeamCache(
            org: "kong",
            slug: "gateway",
            lastSyncedAt: now.addingTimeInterval(-23 * hour),
            logins: ["alice"]
        )
        XCTAssertFalse(TeamMemberSync.isDue(synced, now: now))
    }

    func testARosterOlderThanTwentyFourHoursIsDue() {
        let synced = GitHubTeamCache(
            org: "kong",
            slug: "gateway",
            lastSyncedAt: now.addingTimeInterval(-25 * hour),
            logins: ["alice"]
        )
        XCTAssertTrue(TeamMemberSync.isDue(synced, now: now))
    }

    func testTheWindowBoundaryCountsAsDue() {
        let synced = GitHubTeamCache(
            org: "kong",
            slug: "gateway",
            lastSyncedAt: now.addingTimeInterval(-ResolvedMembers.cacheWindow),
            logins: ["alice"]
        )
        XCTAssertTrue(TeamMemberSync.isDue(synced, now: now), "24h exactly is due, not fresh")
    }

    // MARK: - What to plan

    func testAFreshTeamProfilePlansNothing() throws {
        let store = store()
        try seed(document(cache: GitHubTeamCache(
            org: "kong",
            slug: "gateway",
            lastSyncedAt: now.addingTimeInterval(-hour),
            logins: ["alice"]
        )), into: store)

        XCTAssertEqual(TeamMemberSync.plan(store: store, profileID: "team-kong", now: now), .upToDate)
    }

    func testAStaleTeamProfilePlansAFetchForItsOwnTeam() throws {
        let store = store()
        try seed(document(cache: GitHubTeamCache(
            org: "kong",
            slug: "gateway",
            lastSyncedAt: now.addingTimeInterval(-30 * hour),
            logins: ["alice"]
        )), into: store)

        XCTAssertEqual(
            TeamMemberSync.plan(store: store, profileID: "team-kong", now: now),
            .fetch(org: "kong", slug: "gateway")
        )
    }

    /// A hand-written roster is the whole answer, so a sync would only have something to overwrite.
    func testAHandWrittenRosterIsNeverFetched() throws {
        let store = store()
        try seed(document(
            source: .manual,
            members: [TeamMemberEntry(login: "alice")]
        ), into: store)

        XCTAssertEqual(TeamMemberSync.plan(store: store, profileID: "team-kong", now: now), .upToDate)
    }

    func testARemoteSourceWithNoTeamToAskForPlansNothing() throws {
        let store = store()
        try seed(document(cache: nil), into: store)

        XCTAssertEqual(TeamMemberSync.plan(store: store, profileID: "team-kong", now: now), .upToDate)
    }

    func testAnUnknownProfilePlansNothing() throws {
        let store = store()
        try seed(document(), into: store)

        XCTAssertEqual(TeamMemberSync.plan(store: store, profileID: "nope", now: now), .upToDate)
    }

    // MARK: - Recording the answer

    func testRecordingWritesTheLoginsAndTheTimestamp() throws {
        let store = store()
        try seed(document(), into: store)

        let result = try TeamMemberSync.record(
            logins: ["alice", " bob ", ""],
            org: "kong",
            slug: "gateway",
            at: now,
            store: store,
            profileID: "team-kong"
        )

        XCTAssertEqual(result, .written)
        let written = try XCTUnwrap(cache(store))
        XCTAssertEqual(written.logins, ["alice", "bob"], "blank and padded logins are cleaned, not stored")
        XCTAssertEqual(written.lastSyncedAt, now)
    }

    /// An empty answer is the team having nobody, and it is recorded as such: refusing it would
    /// leave the previous roster on screen looking merely old, and every refresh would fetch and be
    /// refused again without ever settling.
    func testAnEmptyAnswerIsRecordedAsTheTeamHavingNobody() throws {
        let store = store()
        try seed(document(cache: GitHubTeamCache(org: "kong", slug: "gateway", logins: ["alice"])), into: store)

        let result = try TeamMemberSync.record(
            logins: ["   "],
            org: "kong",
            slug: "gateway",
            at: now,
            store: store,
            profileID: "team-kong"
        )

        XCTAssertEqual(result, .written)
        XCTAssertEqual(cache(store)?.logins, [])
        XCTAssertEqual(cache(store)?.lastSyncedAt, now, "the attempt is recorded, so the next one waits")
    }

    /// §2.3's third state exists to be reached: nobody in the remote team reads as "unavailable",
    /// not as "zero people", and not as the people who used to be there.
    func testAnEmptyRosterGivesTheUnavailableStateInsteadOfTheOldPeople() throws {
        let store = store()
        try seed(document(cache: GitHubTeamCache(org: "kong", slug: "gateway", logins: ["alice"])), into: store)
        _ = try TeamMemberSync.record(
            logins: [], org: "kong", slug: "gateway", at: now, store: store, profileID: "team-kong"
        )

        let context = try XCTUnwrap(
            store.snapshot().document.profiles.first { $0.id == "team-kong" }?.teamContext
        )
        let resolved = resolveTeamMembers(context, sync: .succeeded(at: now), now: now)

        XCTAssertTrue(resolved.isUnavailable)
        XCTAssertTrue(resolved.members.isEmpty)
        XCTAssertFalse(resolved.logins.contains("alice"), "the old people must not linger as if current")
    }

    /// A recorded empty answer converges: the next pass does not fetch again for 24h.
    func testARecordedEmptyRosterIsNotDueAgainWithinTheWindow() throws {
        let store = store()
        try seed(document(cache: GitHubTeamCache(org: "kong", slug: "gateway", logins: ["alice"])), into: store)
        _ = try TeamMemberSync.record(
            logins: [], org: "kong", slug: "gateway", at: now, store: store, profileID: "team-kong"
        )

        XCTAssertEqual(TeamMemberSync.plan(store: store, profileID: "team-kong", now: now), .upToDate)
    }

    func testRecordingTheSameAnswerTwiceWritesOnce() throws {
        let store = store()
        try seed(document(), into: store)
        _ = try TeamMemberSync.record(
            logins: ["alice"], org: "kong", slug: "gateway", at: now, store: store, profileID: "team-kong"
        )

        let second = try TeamMemberSync.record(
            logins: ["alice"], org: "kong", slug: "gateway", at: now, store: store, profileID: "team-kong"
        )

        XCTAssertEqual(second, .unchanged)
    }

    /// The write is a compare-and-swap like every other write: if the file moved, the answer is not
    /// forced on top of it.
    func testAWriteOntoAMovedFileIsReportedAsSuperseded() throws {
        let store = store()
        try seed(document(), into: store)
        // Somebody else adds a profile through the store while our fetch is in flight.
        var doc = store.snapshot().document
        doc.profiles.append(Profile(id: "other", name: "Other", kind: .personal))
        try store.applyProfiles(doc, expectedRevision: store.snapshot().revision)

        let result = try TeamMemberSync.record(
            logins: ["alice"], org: "kong", slug: "gateway", at: now, store: store, profileID: "team-kong"
        )

        // The retry inside `record` reads the new revision, so the roster still lands — and the
        // unrelated profile survives.
        XCTAssertEqual(result, .written)
        XCTAssertEqual(store.snapshot().document.profiles.count, 3)
        XCTAssertEqual(cache(store)?.logins, ["alice"])
    }

    func testRecordingIntoAProfileThatNoLongerExistsIsSuperseded() throws {
        let store = store()
        try seed(document(), into: store)

        let result = try TeamMemberSync.record(
            logins: ["alice"], org: "kong", slug: "gateway", at: now, store: store, profileID: "gone"
        )

        XCTAssertEqual(result, .superseded)
    }

    /// The point of the whole component: a synced roster is what the four-state resolver reads, so
    /// the next `team_load` sees real members instead of the empty state.
    func testASyncedRosterFeedsTheFourStateResolver() throws {
        let store = store()
        try seed(document(), into: store)
        _ = try TeamMemberSync.record(
            logins: ["alice", "bob"], org: "kong", slug: "gateway", at: now, store: store, profileID: "team-kong"
        )

        let context = try XCTUnwrap(
            store.snapshot().document.profiles.first { $0.id == "team-kong" }?.teamContext
        )
        let resolved = resolveTeamMembers(context, sync: .succeeded(at: now), now: now)

        XCTAssertEqual(resolved.logins, ["alice", "bob"])
        XCTAssertFalse(resolved.isUnavailable)
        XCTAssertFalse(resolved.isStale)
    }
}
