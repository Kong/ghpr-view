import XCTest
@testable import PRDashboard

/// The roster sync's three parts: when it is due, what a success writes, and what a failure must
/// leave alone. The fetch itself is not here — it belongs to whoever talks to GitHub — so these
/// tests are about the window, the compare-and-swap, and the rule that a bad answer never erases a
/// good roster.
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
        cache: GitHubTeamCache? = GitHubTeamCache(org: "sampleorg", slug: "gateway"),
        members: [TeamMemberEntry] = []
    ) -> ProfilesDocument {
        ProfilesDocument(
            activeProfileID: "team-sampleorg",
            profiles: [
                Profile(id: "personal-default", name: "Personal", kind: .personal),
                Profile(
                    id: "team-sampleorg",
                    name: "SampleOrg",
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
            .first { $0.id == "team-sampleorg" }?
            .teamContext?.githubTeam
    }

    private func context(_ store: ProfileStore) throws -> TeamContext {
        try XCTUnwrap(
            store.snapshot().document.profiles.first { $0.id == "team-sampleorg" }?.teamContext
        )
    }

    // MARK: - When it is due

    func testARosterThatWasNeverSyncedIsDue() {
        XCTAssertTrue(TeamMemberSync.isDue(GitHubTeamCache(org: "sampleorg", slug: "gateway"), now: now))
    }

    func testARosterSyncedWithNoTimestampIsDue() {
        let synced = GitHubTeamCache(org: "sampleorg", slug: "gateway", lastSyncedAt: nil, logins: ["alice"])
        XCTAssertTrue(TeamMemberSync.isDue(synced, now: now), "no timestamp is not evidence of freshness")
    }

    func testARosterInsideTheTwentyFourHourWindowIsNotDue() {
        let synced = GitHubTeamCache(
            org: "sampleorg",
            slug: "gateway",
            lastSyncedAt: now.addingTimeInterval(-23 * hour),
            logins: ["alice"]
        )
        XCTAssertFalse(TeamMemberSync.isDue(synced, now: now))
    }

    func testARosterOlderThanTwentyFourHoursIsDue() {
        let synced = GitHubTeamCache(
            org: "sampleorg",
            slug: "gateway",
            lastSyncedAt: now.addingTimeInterval(-25 * hour),
            logins: ["alice"]
        )
        XCTAssertTrue(TeamMemberSync.isDue(synced, now: now))
    }

    func testTheWindowBoundaryCountsAsDue() {
        let synced = GitHubTeamCache(
            org: "sampleorg",
            slug: "gateway",
            lastSyncedAt: now.addingTimeInterval(-ResolvedMembers.cacheWindow),
            logins: ["alice"]
        )
        XCTAssertTrue(TeamMemberSync.isDue(synced, now: now), "24h exactly is due, not fresh")
    }

    /// A failure inside the window is not retried on every refresh: otherwise a team whose fetch
    /// keeps failing is asked again every pass and nothing ever settles.
    func testARecentFailureIsNotRetriedImmediately() {
        let failed = GitHubTeamCache(
            org: "sampleorg",
            slug: "gateway",
            lastSyncedAt: now.addingTimeInterval(-48 * hour),
            logins: ["alice"],
            lastFailure: TeamSyncFailure(reason: "boom", at: now.addingTimeInterval(-hour))
        )
        XCTAssertFalse(TeamMemberSync.isDue(failed, now: now))
    }

    func testAnOldFailureIsRetried() {
        let failed = GitHubTeamCache(
            org: "sampleorg",
            slug: "gateway",
            lastSyncedAt: now.addingTimeInterval(-48 * hour),
            logins: ["alice"],
            lastFailure: TeamSyncFailure(
                reason: "boom",
                at: now.addingTimeInterval(-25 * hour)
            )
        )
        XCTAssertTrue(TeamMemberSync.isDue(failed, now: now))
    }

    // MARK: - What to plan

    func testAFreshTeamProfilePlansNothing() throws {
        let store = store()
        try seed(document(cache: GitHubTeamCache(
            org: "sampleorg",
            slug: "gateway",
            lastSyncedAt: now.addingTimeInterval(-hour),
            logins: ["alice"]
        )), into: store)

        XCTAssertEqual(TeamMemberSync.plan(store: store, profileID: "team-sampleorg", now: now), .upToDate)
    }

    func testAStaleTeamProfilePlansAFetchForItsOwnTeam() throws {
        let store = store()
        try seed(document(cache: GitHubTeamCache(
            org: "sampleorg",
            slug: "gateway",
            lastSyncedAt: now.addingTimeInterval(-30 * hour),
            logins: ["alice"]
        )), into: store)

        XCTAssertEqual(
            TeamMemberSync.plan(store: store, profileID: "team-sampleorg", now: now),
            .fetch(org: "sampleorg", slug: "gateway")
        )
    }

    /// A hand-written roster is the whole answer, so a sync would only have something to overwrite.
    func testAHandWrittenRosterIsNeverFetched() throws {
        let store = store()
        try seed(document(
            source: .manual,
            members: [TeamMemberEntry(login: "alice")]
        ), into: store)

        XCTAssertEqual(TeamMemberSync.plan(store: store, profileID: "team-sampleorg", now: now), .upToDate)
    }

    func testARemoteSourceWithNoTeamToAskForPlansNothing() throws {
        let store = store()
        try seed(document(cache: nil), into: store)

        XCTAssertEqual(TeamMemberSync.plan(store: store, profileID: "team-sampleorg", now: now), .upToDate)
    }

    func testAnUnknownProfilePlansNothing() throws {
        let store = store()
        try seed(document(), into: store)

        XCTAssertEqual(TeamMemberSync.plan(store: store, profileID: "nope", now: now), .upToDate)
    }

    // MARK: - Recording a success

    func testRecordingWritesTheLoginsAndTheTimestamp() throws {
        let store = store()
        try seed(document(), into: store)

        let result = try TeamMemberSync.record(
            logins: ["alice", " bob ", ""],
            org: "sampleorg",
            slug: "gateway",
            at: now,
            store: store,
            profileID: "team-sampleorg"
        )

        XCTAssertNotNil(result.writtenRevision, "the answer was written")
        let written = try XCTUnwrap(cache(store))
        XCTAssertEqual(written.logins, ["alice", "bob"], "blank and padded logins are cleaned, not stored")
        XCTAssertEqual(written.lastSyncedAt, now)
        XCTAssertNil(written.lastFailure)
    }

    /// Both halves of the success promise, asserted together: the failure must be cleared **and**
    /// the roster and its timestamp must move to the new values. Asserting only one half lets a
    /// write that clears the failure but keeps the old roster pass.
    func testASuccessClearsTheFailureAndReplacesTheRosterAndTimestampTogether() throws {
        let store = store()
        let syncedAt = now.addingTimeInterval(-30 * hour)
        try seed(document(cache: GitHubTeamCache(
            org: "sampleorg", slug: "gateway", lastSyncedAt: syncedAt, logins: ["alice"]
        )), into: store)
        _ = try TeamMemberSync.recordFailure(
            reason: "boom", org: "sampleorg", slug: "gateway", at: now, store: store, profileID: "team-sampleorg"
        )

        let later = now.addingTimeInterval(hour)
        _ = try TeamMemberSync.record(
            logins: ["bob", "dave"], org: "sampleorg", slug: "gateway", at: later, store: store, profileID: "team-sampleorg"
        )

        let written = try XCTUnwrap(cache(store))
        XCTAssertNil(written.lastFailure, "a success must clear the failure")
        XCTAssertEqual(written.logins, ["bob", "dave"], "and replace the roster")
        XCTAssertEqual(written.lastSyncedAt, later, "and advance the timestamp")
    }

    // MARK: - The read-side derivation

    /// A socket read never fetches; it reports what the last write left behind. Only a failure is
    /// forwarded: a recorded success must read as `.notAttempted` so `lastSyncedAt` — not
    /// "a sync happened once" — decides whether the roster is fresh or expired.
    func testTheDerivationReadsTheCommittedPair() {
        XCTAssertEqual(TeamSyncOutcome.derive(lastFailure: nil, lastSyncedAt: nil), .notAttempted)
        XCTAssertEqual(
            TeamSyncOutcome.derive(lastFailure: nil, lastSyncedAt: now),
            .notAttempted,
            "a recorded success is not a fresh sync: freshness belongs to the timestamp"
        )
        XCTAssertEqual(
            TeamSyncOutcome.derive(lastFailure: TeamSyncFailure(reason: "boom", at: now), lastSyncedAt: now),
            .failed(reason: "boom"),
            "both non-nil is the ordinary post-failure state, and it degrades"
        )
        XCTAssertEqual(
            TeamSyncOutcome.derive(lastFailure: TeamSyncFailure(reason: "boom", at: now), lastSyncedAt: nil),
            .failed(reason: "boom"),
            "a failure with no success behind it is still a failure"
        )
    }

    func testRecordingTheSameAnswerTwiceWritesOnce() throws {
        let store = store()
        try seed(document(), into: store)
        _ = try TeamMemberSync.record(
            logins: ["alice"], org: "sampleorg", slug: "gateway", at: now, store: store, profileID: "team-sampleorg"
        )

        let second = try TeamMemberSync.record(
            logins: ["alice"], org: "sampleorg", slug: "gateway", at: now, store: store, profileID: "team-sampleorg"
        )

        XCTAssertEqual(second, .unchanged)
    }

    /// The write is a compare-and-swap like every other write: someone else's edit survives.
    func testAWriteOntoAMovedFileKeepsTheOtherEdit() throws {
        let store = store()
        try seed(document(), into: store)
        var doc = store.snapshot().document
        doc.profiles.append(Profile(id: "other", name: "Other", kind: .personal))
        try store.applyProfiles(doc, expectedRevision: store.snapshot().revision)

        let result = try TeamMemberSync.record(
            logins: ["alice"], org: "sampleorg", slug: "gateway", at: now, store: store, profileID: "team-sampleorg"
        )

        XCTAssertNotNil(result.writtenRevision, "the answer was written")
        XCTAssertEqual(store.snapshot().document.profiles.count, 3)
        XCTAssertEqual(cache(store)?.logins, ["alice"])
    }

    func testRecordingIntoAProfileThatNoLongerExistsIsSuperseded() throws {
        let store = store()
        try seed(document(), into: store)

        let result = try TeamMemberSync.record(
            logins: ["alice"], org: "sampleorg", slug: "gateway", at: now, store: store, profileID: "gone"
        )

        XCTAssertEqual(result, .superseded)
    }

    // MARK: - A page's request is pinned to the file it read

    /// A manual sync answers a page, not a background loop: with the revision it read pinned, the
    /// one CAS retry that helps a background refresh would be the bug — it would land the answer on
    /// a file the person has since edited.
    func testAPinnedAnswerRefusesAFileThatMovedInsteadOfRetrying() throws {
        let store = store()
        try seed(document(), into: store)
        let read = store.snapshot().revision

        var doc = store.snapshot().document
        doc.profiles.append(Profile(id: "other", name: "Other", kind: .personal))
        try store.applyProfiles(doc, expectedRevision: store.snapshot().revision)

        let result = try TeamMemberSync.record(
            logins: ["alice"], org: "sampleorg", slug: "gateway", at: now, store: store, profileID: "team-sampleorg",
            expectedRevision: read
        )

        XCTAssertEqual(result, .superseded, "a moved file refuses the answer")
        XCTAssertEqual(cache(store)?.logins, [], "nothing was written")
    }

    func testAPinnedAnswerOnTheSameRevisionStillWrites() throws {
        let store = store()
        try seed(document(), into: store)

        let result = try TeamMemberSync.record(
            logins: ["alice"], org: "sampleorg", slug: "gateway", at: now, store: store, profileID: "team-sampleorg",
            expectedRevision: store.snapshot().revision,
            expectedActiveProfileID: "team-sampleorg"
        )

        XCTAssertNotNil(result.writtenRevision, "the answer was written")
        XCTAssertEqual(cache(store)?.logins, ["alice"])
    }

    func testAPinnedAnswerIsRefusedOnceTheProfileIsNoLongerActive() throws {
        let store = store()
        try seed(document(), into: store)
        let read = store.snapshot().revision

        _ = try store.use(profileID: "personal-default", expectedRevision: store.snapshot().revision)

        let result = try TeamMemberSync.record(
            logins: ["alice"], org: "sampleorg", slug: "gateway", at: now, store: store, profileID: "team-sampleorg",
            expectedRevision: read,
            expectedActiveProfileID: "team-sampleorg"
        )

        XCTAssertEqual(result, .superseded, "the page that asked is not the page in front of the person")
        XCTAssertEqual(cache(store)?.logins, [])
    }

    func testAPinnedFailureIsRefusedOnceTheTeamChanged() throws {
        let store = store()
        try seed(document(), into: store)
        let read = store.snapshot().revision

        var doc = store.snapshot().document
        doc.profiles[1].teamContext?.githubTeam?.slug = "other"
        try store.applyProfiles(doc, expectedRevision: store.snapshot().revision)

        let result = try TeamMemberSync.recordFailure(
            reason: "rate limited", org: "sampleorg", slug: "gateway", at: now, store: store, profileID: "team-sampleorg",
            expectedRevision: read
        )

        XCTAssertEqual(result, .superseded)
        XCTAssertNil(cache(store)?.lastFailure, "a failure about the old team does not land on the new one")
    }

    // MARK: - Recording a failure

    /// A fetch that fails keeps the roster and its timestamp: what the cache knows is still the best
    /// answer available, and only the failure marker is new.
    func testAFailedFetchKeepsTheRosterAndItsTimestamp() throws {
        let store = store()
        let syncedAt = now.addingTimeInterval(-30 * hour)
        try seed(document(cache: GitHubTeamCache(
            org: "sampleorg", slug: "gateway", lastSyncedAt: syncedAt, logins: ["alice", "bob"]
        )), into: store)

        let result = try TeamMemberSync.recordFailure(
            reason: "403 Forbidden",
            org: "sampleorg",
            slug: "gateway",
            at: now,
            store: store,
            profileID: "team-sampleorg"
        )

        XCTAssertNotNil(result.writtenRevision, "the answer was written")
        let written = try XCTUnwrap(cache(store))
        XCTAssertEqual(written.logins, ["alice", "bob"], "a failure must not empty the roster")
        XCTAssertEqual(written.lastSyncedAt, syncedAt, "nor pretend it was refreshed")
        XCTAssertEqual(written.lastFailure, TeamSyncFailure(reason: "403 Forbidden", at: now))
        // A failure living beside the last success is the expected outcome, not an inconsistency:
        // the roster and its time are what the cache still knows, the failure says not to trust
        // them as current.
        XCTAssertNotNil(written.lastFailure, "failure and last success coexist by design")
    }

    /// A failure before the first success keeps `nil` as `nil` on both fields: it wins nothing from
    /// an empty roster, and must not invent an empty timestamp or a roster.
    func testAFailureBeforeAnySuccessKeepsTheAbsentRosterAbsent() throws {
        let store = store()
        try seed(document(cache: GitHubTeamCache(org: "sampleorg", slug: "gateway")), into: store)

        _ = try TeamMemberSync.recordFailure(
            reason: "boom", org: "sampleorg", slug: "gateway", at: now, store: store, profileID: "team-sampleorg"
        )

        let written = try XCTUnwrap(cache(store))
        XCTAssertNil(written.lastSyncedAt, "nil must stay nil, never a fabricated time")
        XCTAssertEqual(written.logins, [], "and no roster is invented")
        XCTAssertEqual(written.lastFailure, TeamSyncFailure(reason: "boom", at: now))
    }

    /// An empty answer is a failure to get a roster, not evidence that the team has nobody.
    func testAnEmptyAnswerIsRefusedAndBelongsTotheFailurePath() throws {
        let store = store()
        try seed(document(cache: GitHubTeamCache(org: "sampleorg", slug: "gateway", logins: ["alice"])), into: store)

        XCTAssertThrowsError(try TeamMemberSync.record(
            logins: ["   "],
            org: "sampleorg",
            slug: "gateway",
            at: now,
            store: store,
            profileID: "team-sampleorg"
        )) { error in
            XCTAssertEqual(error as? TeamMemberSync.RecordError, .emptyRoster)
        }
        XCTAssertEqual(cache(store)?.logins, ["alice"])
        XCTAssertNil(cache(store)?.lastFailure)
    }

    /// The failure is what the resolver reads, so it must degrade the answer rather than leave the
    /// stale people looking current.
    func testAFailureMakesTheParseFallBackToTheHandWrittenRoster() throws {
        let store = store()
        try seed(document(
            source: .hybrid,
            cache: GitHubTeamCache(
                org: "sampleorg", slug: "gateway", lastSyncedAt: now.addingTimeInterval(-30 * hour), logins: ["alice"]
            ),
            members: [TeamMemberEntry(login: "carol")]
        ), into: store)
        _ = try TeamMemberSync.recordFailure(
            reason: "403 Forbidden", org: "sampleorg", slug: "gateway", at: now, store: store, profileID: "team-sampleorg"
        )

        let resolved = resolveTeamMembers(
            try context(store),
            sync: .failed(reason: "403 Forbidden"),
            now: now
        )

        XCTAssertEqual(resolved.logins, ["carol"], "the hand-written roster is the answer after a failure")
        XCTAssertTrue(resolved.isStale || resolved.diagnostics.isEmpty || !resolved.isUnavailable)
    }

    /// And a `github_team` profile with nothing hand-written falls to "unavailable", not to a stale
    /// list of people presented as current.
    func testAFailureWithNoHandWrittenRosterIsUnavailable() throws {
        let store = store()
        try seed(document(cache: GitHubTeamCache(
            org: "sampleorg", slug: "gateway", lastSyncedAt: now.addingTimeInterval(-30 * hour), logins: ["alice"]
        )), into: store)
        _ = try TeamMemberSync.recordFailure(
            reason: "403 Forbidden", org: "sampleorg", slug: "gateway", at: now, store: store, profileID: "team-sampleorg"
        )

        let resolved = resolveTeamMembers(
            try context(store),
            sync: .failed(reason: "403 Forbidden"),
            now: now
        )

        XCTAssertTrue(resolved.isUnavailable)
    }

    // MARK: - Failure, then recovery

    /// The whole cycle in one test: fail (keep the roster, record the failure, stop retrying),
    /// then succeed (replace the roster, clear the failure, resume the normal window).
    func testAFailureIsClearedByTheNextSuccess() throws {
        let store = store()
        let syncedAt = now.addingTimeInterval(-30 * hour)
        try seed(document(cache: GitHubTeamCache(
            org: "sampleorg", slug: "gateway", lastSyncedAt: syncedAt, logins: ["alice"]
        )), into: store)

        _ = try TeamMemberSync.recordFailure(
            reason: "network unreachable", org: "sampleorg", slug: "gateway", at: now, store: store, profileID: "team-sampleorg"
        )
        XCTAssertEqual(TeamMemberSync.plan(store: store, profileID: "team-sampleorg", now: now), .upToDate)
        XCTAssertEqual(cache(store)?.logins, ["alice"])

        let later = now.addingTimeInterval(25 * hour)
        XCTAssertEqual(
            TeamMemberSync.plan(store: store, profileID: "team-sampleorg", now: later),
            .fetch(org: "sampleorg", slug: "gateway")
        )

        let result = try TeamMemberSync.record(
            logins: ["alice", "dave"], org: "sampleorg", slug: "gateway", at: later, store: store, profileID: "team-sampleorg"
        )

        XCTAssertNotNil(result.writtenRevision, "the answer was written")
        let recovered = try XCTUnwrap(cache(store))
        XCTAssertEqual(recovered.logins, ["alice", "dave"])
        XCTAssertNil(recovered.lastFailure, "a success clears the failure")
        XCTAssertEqual(recovered.lastSyncedAt, later)
        XCTAssertFalse(TeamMemberSync.isDue(recovered, now: later))
    }

    // MARK: - Configuration changing mid-flight

    /// A fetch for team A must not be written into a profile that now points at team B.
    func testASuccessForATeamTheProfileNoLongerUsesIsSuperseded() throws {
        let store = store()
        try seed(document(cache: GitHubTeamCache(org: "sampleorg", slug: "gateway", logins: ["alice"])), into: store)
        // The person edits the profile while our request is in flight.
        var doc = store.snapshot().document
        var context = try XCTUnwrap(doc.profiles.first { $0.id == "team-sampleorg" }?.teamContext)
        context.githubTeam?.slug = "platform"
        doc.profiles[1].teamContext = context
        try store.applyProfiles(doc, expectedRevision: store.snapshot().revision)

        let result = try TeamMemberSync.record(
            logins: ["zed"], org: "sampleorg", slug: "gateway", at: now, store: store, profileID: "team-sampleorg"
        )

        XCTAssertEqual(result, .superseded)
        XCTAssertEqual(cache(store)?.logins, ["alice"], "the old team's answer must not land on the new team")
        XCTAssertEqual(cache(store)?.slug, "platform")
    }

    func testAFailureForATeamTheProfileNoLongerUsesIsSuperseded() throws {
        let store = store()
        try seed(document(cache: GitHubTeamCache(org: "sampleorg", slug: "gateway", logins: ["alice"])), into: store)
        var doc = store.snapshot().document
        var context = try XCTUnwrap(doc.profiles.first { $0.id == "team-sampleorg" }?.teamContext)
        context.githubTeam?.org = "other-org"
        doc.profiles[1].teamContext = context
        try store.applyProfiles(doc, expectedRevision: store.snapshot().revision)

        let result = try TeamMemberSync.recordFailure(
            reason: "500", org: "sampleorg", slug: "gateway", at: now, store: store, profileID: "team-sampleorg"
        )

        XCTAssertEqual(result, .superseded)
        XCTAssertNil(cache(store)?.lastFailure, "a failure for the old team is not news about the new one")
    }

    /// The bug this pins: mapping a recorded success to `.succeeded` makes the resolver skip its
    /// freshness check, so an *expired* cache would present as freshly synced. Derived straight
    /// from the committed pair, an old success must still be reported as expired.
    func testTheDerivationDoesNotLaunderAnExpiredSuccessIntoAFreshRoster() throws {
        let store = store()
        try seed(document(), into: store)
        _ = try TeamMemberSync.record(
            logins: ["alice", "bob"], org: "sampleorg", slug: "gateway", at: now, store: store, profileID: "team-sampleorg"
        )

        let expiredNow = now.addingTimeInterval(ResolvedMembers.cacheWindow + 3600)
        let committed = try context(store)
        XCTAssertNil(committed.githubTeam?.lastFailure, "a success leaves no failure behind")

        let resolved = resolveTeamMembers(
            committed,
            sync: TeamSyncOutcome.derive(
                lastFailure: committed.githubTeam?.lastFailure,
                lastSyncedAt: committed.githubTeam?.lastSyncedAt
            ),
            now: expiredNow
        )

        XCTAssertTrue(resolved.isStale, "an old success is an expired cache, not a fresh sync")
        XCTAssertEqual(resolved.logins, ["alice", "bob"], "an expired cache still answers, and says so")
    }

    /// The roster a synced profile reports is what the four-state resolver reads.
    func testASyncedRosterFeedsTheFourStateResolver() throws {
        let store = store()
        try seed(document(), into: store)
        _ = try TeamMemberSync.record(
            logins: ["alice", "bob"], org: "sampleorg", slug: "gateway", at: now, store: store, profileID: "team-sampleorg"
        )

        let resolved = resolveTeamMembers(try context(store), sync: .succeeded(at: now), now: now)

        XCTAssertEqual(resolved.logins, ["alice", "bob"])
        XCTAssertFalse(resolved.isUnavailable)
        XCTAssertFalse(resolved.isStale)
    }
}
