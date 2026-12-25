import XCTest
@testable import PRDashboard

/// The socket half of Phase 2: a request goes in, the store is called, a documented payload or a
/// documented refusal comes out. The store's own rules are `ProfileStoreTests`' business; what is
/// pinned here is the translation, because that is where a correct store can still answer wrongly.
final class ProfilesServiceTests: XCTestCase {

    private var directory: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("profiles-service-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
        directory = nil
        try super.tearDownWithError()
    }

    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func store() -> ProfileStore {
        ProfileStore(directory: directory, clock: { self.now })
    }

    /// The socket's team facts with an explicit completeness answer. Tests name it instead of
    /// relying on a default: "empty" and "not collected" are the two states this fix separates.
    private func collection(
        _ pullRequests: [PRSnapshot] = [],
        openSetComplete: Bool
    ) -> ProfilesService.TeamOpsCollection {
        ProfilesService.TeamOpsCollection(
            pullRequests: pullRequests,
            openSetComplete: openSetComplete
        )
    }

    private func respond(_ request: LocalAPIRequest, store: ProfileStore) -> LocalAPIResponse {
        ProfilesService.respond(
            to: request,
            command: LocalAPICommand(rawValue: request.command) ?? .ping,
            store: store,
            prs: { self.collection(openSetComplete: true) },
            now: now
        )
    }

    private func seed(_ document: ProfilesDocument, store: ProfileStore) throws -> UInt64 {
        try store.applyProfiles(document, expectedRevision: 0).revision
    }

    private func document(active: String = "personal-default") -> ProfilesDocument {
        ProfilesDocument(
            activeProfileID: active,
            profiles: [
                Profile(id: "personal-default", name: "Personal", kind: .personal),
                Profile(id: "team-sampleorg", name: "SampleOrg", kind: .team, teamContext: TeamContext(
                    memberSource: .manual,
                    members: [TeamMemberEntry(login: "alice"), TeamMemberEntry(login: "bob")]
                ))
            ]
        )
    }

    // MARK: - profiles_list

    func testListReportsTheRevisionTheSameReadSawAndTheStoresOwnTimestamps() throws {
        let store = store()
        let revision = try seed(document(), store: store)

        let response = respond(LocalAPIRequest(command: .profilesList), store: store)
        XCTAssertTrue(response.ok, response.error?.message ?? "")
        let payload = try XCTUnwrap(response.profiles)
        XCTAssertEqual(payload.revision, revision)
        XCTAssertEqual(payload.activeProfileID, "personal-default")
        XCTAssertFalse(payload.isReadOnly)
        XCTAssertEqual(payload.profiles.map(\.id), ["personal-default", "team-sampleorg"])

        // Both spellings of "no moment known" pass through unchanged: a document seeded without a
        // creation time keeps `nil` (it must not be replaced by the epoch just because the store
        // had to stamp `updatedAt`), and the stamp the store did write arrives as recorded.
        XCTAssertNil(payload.profiles[0].createdAt, "an unknown creation time must stay nil")
        XCTAssertEqual(payload.profiles[0].updatedAt, now)
        // A personal profile has no roster at all; that is not "0 people".
        XCTAssertNil(payload.profiles[0].memberCount)
        XCTAssertEqual(payload.profiles[1].memberCount, 2)
    }

    func testListIsReadOnlyWhenANewerBuildWroteTheFile() throws {
        let store = store()
        let newer = """
        {"schemaVersion": 99, "activeProfileID": "personal-default", "profiles": []}
        """
        try Data(newer.utf8).write(to: directory.appendingPathComponent(ProfilesDocument.fileName))

        let response = respond(LocalAPIRequest(command: .profilesList), store: store)
        let payload = try XCTUnwrap(response.profiles)
        XCTAssertTrue(payload.isReadOnly)
    }

    // MARK: - profile_use (§5.4)

    func testASwitchWritesAndASecondReadSeesItOnTheSameStore() throws {
        let store = store()
        let revision = try seed(document(), store: store)

        let used = respond(
            LocalAPIRequest(command: .profileUse, profileID: "team-sampleorg", expectedRevision: revision),
            store: store
        )
        XCTAssertTrue(used.ok, used.error?.message ?? "")
        let switched = try XCTUnwrap(used.profiles)
        XCTAssertEqual(switched.activeProfileID, "team-sampleorg")
        XCTAssertNotEqual(switched.revision, revision, "a real switch changes the bytes, so the revision moves")

        // The visibility rule the CLI and MCP depend on: the next read, with no profile named,
        // follows the new active profile rather than the one cached before the switch.
        let reread = respond(LocalAPIRequest(command: .profilesList), store: store)
        XCTAssertEqual(try XCTUnwrap(reread.profiles).activeProfileID, "team-sampleorg")
        XCTAssertEqual(try XCTUnwrap(reread.profiles).revision, switched.revision)
    }

    func testSwitchingToTheAlreadyActiveProfileWritesNothing() throws {
        let store = store()
        var document = document()
        document.activeProfileID = "personal-default"
        let revision = try seed(document, store: store)
        let before = try Data(contentsOf: directory.appendingPathComponent(ProfilesDocument.fileName))

        let response = respond(
            LocalAPIRequest(command: .profileUse, profileID: "personal-default", expectedRevision: revision),
            store: store
        )
        XCTAssertTrue(response.ok, response.error?.message ?? "")
        XCTAssertEqual(try XCTUnwrap(response.profiles).revision, revision)

        let after = try Data(contentsOf: directory.appendingPathComponent(ProfilesDocument.fileName))
        XCTAssertEqual(before, after, "a no-op switch must not rewrite the file")
    }

    func testAStaleRevisionConflictsEvenWhenTheTargetIsAlreadyActive() throws {
        let store = store()
        var document = document()
        document.activeProfileID = "personal-default"
        let revision = try seed(document, store: store)

        let response = respond(
            LocalAPIRequest(
                command: .profileUse,
                profileID: "personal-default",
                expectedRevision: revision &+ 1
            ),
            store: store
        )
        XCTAssertFalse(response.ok)
        XCTAssertEqual(response.error?.code, LocalAPIErrorCode.profileRevisionConflict.rawValue)
        // The actual revision, not the one the caller sent: that is what makes the CLI's single
        // retry land instead of failing again.
        XCTAssertEqual(response.error?.details?.revision, revision)
        XCTAssertEqual(ProfileCLI.retryRevision(for: response), revision)
    }

    /// The server must not fill in the revision for a caller that did not read one: doing so looks
    /// like a compare-and-swap while removing the question of whether anything changed since the
    /// caller looked (§5.4). The CLI reads `profiles_list` first instead.
    // MARK: - The switch observer

    private func respondReportingSwitches(
        _ request: LocalAPIRequest,
        store: ProfileStore,
        into reported: @escaping (String) -> Void
    ) -> LocalAPIResponse {
        ProfilesService.respond(
            to: request,
            command: LocalAPICommand(rawValue: request.command) ?? .ping,
            store: store,
            prs: { self.collection(openSetComplete: true) },
            now: now,
            onProfileSwitched: reported
        )
    }

    /// A switch made over the socket has to reach the refresh gate, or the gate keeps handing the
    /// old profile's rounds to a window that already shows the new one.
    func testASwitchOverTheSocketReportsTheProfileItSwitchedTo() throws {
        let store = store()
        let revision = try seed(document(), store: store)
        var reported: [String] = []

        let response = respondReportingSwitches(
            LocalAPIRequest(command: .profileUse, profileID: "team-sampleorg", expectedRevision: revision),
            store: store,
            into: { reported.append($0) }
        )

        XCTAssertTrue(response.ok)
        XCTAssertEqual(reported, ["team-sampleorg"])
    }

    /// Jonathan's rule: a same-ID no-op keeps the generation, so it must not look like a switch.
    func testSwitchingToTheProfileThatIsAlreadyActiveReportsNothing() throws {
        let store = store()
        let revision = try seed(document(), store: store)
        var reported: [String] = []

        let response = respondReportingSwitches(
            LocalAPIRequest(
                command: .profileUse,
                profileID: "personal-default",
                expectedRevision: revision
            ),
            store: store,
            into: { reported.append($0) }
        )

        XCTAssertTrue(response.ok)
        XCTAssertEqual(reported, [], "a no-op must not re-arm the gate")
    }

    /// A refused switch changed nothing, so there is nothing to re-arm.
    func testARefusedSwitchReportsNothing() throws {
        let store = store()
        let revision = try seed(document(), store: store)
        var reported: [String] = []

        let response = respondReportingSwitches(
            LocalAPIRequest(
                command: .profileUse,
                profileID: "team-sampleorg",
                expectedRevision: revision &+ 1
            ),
            store: store,
            into: { reported.append($0) }
        )

        XCTAssertFalse(response.ok)
        XCTAssertEqual(response.error?.code, LocalAPIErrorCode.profileRevisionConflict.rawValue)
        XCTAssertEqual(reported, [])
    }

    func testAnUnpinnedSwitchIsRefusedSoTheCallerReadsFirst() throws {
        let store = store()
        let revision = try seed(document(), store: store)

        let response = respond(
            LocalAPIRequest(command: .profileUse, profileID: "team-sampleorg"),
            store: store
        )
        XCTAssertFalse(response.ok)
        XCTAssertEqual(response.error?.code, LocalAPIErrorCode.invalidRequest.rawValue)
        XCTAssertEqual(try store.snapshot().document.activeProfileID, "personal-default")
        XCTAssertEqual(try store.snapshot().revision, revision, "a refused write must not touch the file")
    }

    func testASwitchWithoutAProfileIDIsRefused() throws {
        let store = store()
        let revision = try seed(document(), store: store)

        let response = respond(
            LocalAPIRequest(command: .profileUse, expectedRevision: revision),
            store: store
        )
        XCTAssertFalse(response.ok)
        XCTAssertEqual(response.error?.code, LocalAPIErrorCode.invalidRequest.rawValue)
    }

    // MARK: - Profile scope for reads (§5.2, §5.4)

    func testScopedViewsFollowTheActiveProfileUntilOneIsNamed() throws {
        let store = store()
        var document = document()
        document.profiles[0].views = [SavedViewDefinition(id: "personal-view", name: "Personal", kind: .search)]
        document.profiles[1].views = [SavedViewDefinition(id: "team-view", name: "Team", kind: .search)]
        _ = try seed(document, store: store)

        // No profile named: the active one answers.
        guard case .views(let active, _, _) = ProfilesService.scopedViews(
            LocalAPIRequest(command: .viewsList), store: store
        ) else {
            return XCTFail("the active profile should answer an unnamed read")
        }
        XCTAssertEqual(active.map(\.id), ["personal-view"])

        // Named: that profile answers, and the active profile does not move.
        guard case .views(let named, _, _) = ProfilesService.scopedViews(
            LocalAPIRequest(command: .viewsList, profileID: "team-sampleorg"), store: store
        ) else {
            return XCTFail("a named profile should answer")
        }
        XCTAssertEqual(named.map(\.id), ["team-view"])
        XCTAssertEqual(store.snapshot().document.activeProfileID, "personal-default")
    }

    func testANamedReadOfAMissingProfileIsRefusedRatherThanFallingBack() {
        guard case .refused(let refusal) = ProfilesService.scopedViews(
            LocalAPIRequest(command: .viewsList, profileID: "nope"), store: store()
        ) else {
            return XCTFail("a missing profile must not borrow the active one's views")
        }
        XCTAssertEqual(refusal.error?.code, LocalAPIErrorCode.profileNotFound.rawValue)
    }

    /// The rules travel with the views they belong to. Active=A, a request names B with opposite
    /// rules: B's views must be judged by B's `defaultBlockerRules`, not the active profile's — the
    /// socket is where "A active, request B" can actually be expressed, and answering with A's rules
    /// would give B the wrong verdict on the same PR.
    func testANamedReadCarriesThatProfilesDefaultsNotTheActiveOnes() throws {
        let store = store()
        var document = document(active: "personal-default")
        document.profiles[0].defaultBlockerRules = BlockerRules(allowReadyWithoutReview: false)
        document.profiles[1].defaultBlockerRules = BlockerRules(allowReadyWithoutReview: true)
        _ = try seed(document, store: store)

        // Unnamed: the active profile's rules.
        guard case .views(_, let activeRules, _) = ProfilesService.scopedViews(
            LocalAPIRequest(command: .viewsList), store: store
        ) else {
            return XCTFail("the active profile should answer an unnamed read")
        }
        XCTAssertFalse(activeRules.allowReadyWithoutReview, "the active profile is the strict one")

        // Named B: B's rules, even though A is active and the two disagree.
        guard case .views(_, let namedRules, _) = ProfilesService.scopedViews(
            LocalAPIRequest(command: .viewsList, profileID: "team-sampleorg"), store: store
        ) else {
            return XCTFail("a named profile should answer")
        }
        XCTAssertTrue(namedRules.allowReadyWithoutReview,
                      "a named read must use the named profile's defaults, not the active profile's")

        // Naming B is a read: the active profile's rules have not moved.
        guard case .views(_, let stillActiveRules, _) = ProfilesService.scopedViews(
            LocalAPIRequest(command: .viewsList), store: store
        ) else {
            return XCTFail("the active profile should still answer an unnamed read")
        }
        XCTAssertFalse(stillActiveRules.allowReadyWithoutReview, "a read must not switch profiles")
        XCTAssertEqual(store.snapshot().document.activeProfileID, "personal-default")
    }

    // MARK: - Team Ops payload

    func testTeamOpsReportsAProfileWithoutARosterInsteadOfAnEmptyTeam() throws {
        let store = store()
        _ = try seed(document(), store: store)

        let response = ProfilesService.respond(
            to: LocalAPIRequest(command: .teamLoad, profileID: "personal-default"),
            command: .teamLoad,
            store: store,
            prs: { self.collection(openSetComplete: true) },
            now: now
        )
        XCTAssertFalse(response.ok)
        XCTAssertEqual(response.error?.code, LocalAPIErrorCode.dataUnavailable.rawValue)
        XCTAssertNil(response.team)
    }

    func testTeamOpsAnswersForATeamProfileFromTheAggregator() throws {
        let store = store()
        let revision = try seed(document(), store: store)
        let response = ProfilesService.respond(
            to: LocalAPIRequest(command: .teamBottlenecks, profileID: "team-sampleorg"),
            command: .teamBottlenecks,
            store: store,
            prs: { self.collection(openSetComplete: true) },
            now: now
        )
        XCTAssertTrue(response.ok, response.error?.message ?? "")
        let team = try XCTUnwrap(response.team)
        XCTAssertEqual(team.profileID, "team-sampleorg")
        XCTAssertEqual(team.revision, revision)
        // No PRs in this pass: the cards say zero, and the median review wait says it has no
        // samples rather than inventing 0h.
        XCTAssertTrue(team.markdown.contains("## Cards"), team.markdown)
        XCTAssertTrue(team.markdown.contains("- active: 0"), team.markdown)
        XCTAssertTrue(team.markdown.contains("median review wait: —"), team.markdown)
    }

    /// Before the first complete PR collection, an empty array means "not read", not "no PRs".
    /// Reporting zeros there would say the team has nothing blocked, which is the most
    /// convincing possible lie on this screen.
    func testTeamOpsRefusesBeforeACompleteCollectionInsteadOfReportingZeroes() throws {
        let store = store()
        _ = try seed(document(), store: store)

        let response = ProfilesService.respond(
            to: LocalAPIRequest(command: .teamLoad, profileID: "team-sampleorg"),
            command: .teamLoad,
            store: store,
            prs: { self.collection(openSetComplete: false) },
            now: now
        )

        XCTAssertFalse(response.ok)
        XCTAssertEqual(response.error?.code, LocalAPIErrorCode.dataUnavailable.rawValue)
        XCTAssertNil(response.team, "an uncollected pass must not produce a team payload")
    }

    /// Completeness is a property of the pass, not of how many PRs happened to arrive: a partial
    /// pass with some rows is still not a complete open set.
    func testTeamOpsRefusesAPartialCollectionEvenWhenItCarriesPRs() throws {
        let store = store()
        _ = try seed(document(), store: store)

        let response = ProfilesService.respond(
            to: LocalAPIRequest(command: .teamLoad, profileID: "team-sampleorg"),
            command: .teamLoad,
            store: store,
            prs: { self.collection([PRSnapshot(repo: "sampleorg/sampleorg", number: 1)], openSetComplete: false) },
            now: now
        )

        XCTAssertFalse(response.ok)
        XCTAssertEqual(response.error?.code, LocalAPIErrorCode.dataUnavailable.rawValue)
        XCTAssertNil(response.team)
    }

    // MARK: - Team Ops reflects the committed sync state

    /// A team profile whose roster comes from the remote cache, with one hand-written member so a
    /// failure has something to fall back to.
    private func syncedTeamDocument(cache: GitHubTeamCache) -> ProfilesDocument {
        ProfilesDocument(
            activeProfileID: "team-sampleorg",
            profiles: [
                Profile(id: "personal-default", name: "Personal", kind: .personal),
                Profile(
                    id: "team-sampleorg",
                    name: "SampleOrg",
                    kind: .team,
                    teamContext: TeamContext(
                        memberSource: .githubTeam,
                        members: [TeamMemberEntry(login: "carol")],
                        githubTeam: cache
                    )
                )
            ]
        )
    }

    private func teamMarkdown(_ store: ProfileStore) throws -> String {
        let response = ProfilesService.respond(
            to: LocalAPIRequest(command: .teamLoad, profileID: "team-sampleorg"),
            command: .teamLoad,
            store: store,
            prs: { self.collection(openSetComplete: true) },
            now: now
        )
        XCTAssertTrue(response.ok, response.error?.message ?? "")
        return try XCTUnwrap(response.team).markdown
    }

    /// The socket read never fetches: it reports what the last write left behind. A committed
    /// failure must degrade the roster here exactly as it does on the panel, and a later success
    /// must restore it — the three states end to end.
    func testTeamOpsShowsSuccessThenAFailureFallsBackThenASuccessRestores() throws {
        let store = store()
        _ = try seed(syncedTeamDocument(cache: GitHubTeamCache(
            org: "sampleorg", slug: "gateway", lastSyncedAt: now, logins: ["alice", "bob"]
        )), store: store)

        let synced = try teamMarkdown(store)
        XCTAssertTrue(synced.contains("@alice") && synced.contains("@bob"), synced)
        XCTAssertFalse(synced.contains("@carol"), "a successful cache wins over the hand-written list")

        _ = try TeamMemberSync.recordFailure(
            reason: "403 Forbidden", org: "sampleorg", slug: "gateway", at: now,
            store: store, profileID: "team-sampleorg"
        )
        let failed = try teamMarkdown(store)
        XCTAssertTrue(failed.contains("@carol"), "an explicit failure falls back to the hand-written roster")
        XCTAssertFalse(failed.contains("@alice"), "and never presents the stale cache as current")

        _ = try TeamMemberSync.record(
            logins: ["dave"], org: "sampleorg", slug: "gateway", at: now.addingTimeInterval(60),
            store: store, profileID: "team-sampleorg"
        )
        let recovered = try teamMarkdown(store)
        XCTAssertTrue(recovered.contains("@dave"), "a success restores the remote roster")
        XCTAssertFalse(recovered.contains("@carol"), "and stops using the fallback")
    }

    /// `profiles_list`'s member count is the same derivation, so it cannot report a roster that
    /// `team_load` would refuse to show.
    func testMemberCountAlsoFollowsTheCommittedFailure() throws {
        let store = store()
        _ = try seed(syncedTeamDocument(cache: GitHubTeamCache(
            org: "sampleorg", slug: "gateway", lastSyncedAt: now, logins: ["alice", "bob"]
        )), store: store)
        XCTAssertEqual(try XCTUnwrap(respond(LocalAPIRequest(command: .profilesList), store: store).profiles)
            .profiles.first { $0.id == "team-sampleorg" }?.memberCount, 2)

        _ = try TeamMemberSync.recordFailure(
            reason: "403 Forbidden", org: "sampleorg", slug: "gateway", at: now,
            store: store, profileID: "team-sampleorg"
        )
        XCTAssertEqual(try XCTUnwrap(respond(LocalAPIRequest(command: .profilesList), store: store).profiles)
            .profiles.first { $0.id == "team-sampleorg" }?.memberCount, 1, "the hand-written fallback")
    }

    func testAnUnknownProfileIsReportedAsNotFound() throws {
        let store = store()
        let revision = try seed(document(), store: store)

        let response = respond(
            LocalAPIRequest(command: .profileUse, profileID: "nope", expectedRevision: revision),
            store: store
        )
        XCTAssertFalse(response.ok)
        XCTAssertEqual(response.error?.code, LocalAPIErrorCode.profileNotFound.rawValue)
    }

    func testAWriteAgainstANewerBuildsFileIsRefusedNotRepaired() throws {
        let store = store()
        let newer = """
        {"schemaVersion": 99, "activeProfileID": "personal-default", "profiles": []}
        """
        let url = directory.appendingPathComponent(ProfilesDocument.fileName)
        try Data(newer.utf8).write(to: url)

        let response = respond(
            LocalAPIRequest(command: .profileUse, profileID: "team-sampleorg", expectedRevision: 0),
            store: store
        )
        XCTAssertFalse(response.ok)
        XCTAssertEqual(response.error?.code, LocalAPIErrorCode.profileReadOnly.rawValue)
        // The file is untouched: a downgrade must never migrate what it cannot read.
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), newer)
    }

    // MARK: - Team Ops

    /// The aggregator is not in this build yet. An empty answer would claim nothing is blocked,
    /// which is exactly the claim the contract forbids, so the refusal is the honest answer.
    func testTeamOpsSaysWhatIsMissingInsteadOfAnsweringZero() {
        let store = store()
        for command in [LocalAPICommand.teamLoad, .teamBottlenecks] {
            let response = ProfilesService.respond(
                to: LocalAPIRequest(command: command),
                command: command,
                store: store,
                prs: { self.collection(openSetComplete: true) },
                now: now
            )
            XCTAssertFalse(response.ok)
            XCTAssertEqual(response.error?.code, LocalAPIErrorCode.dataUnavailable.rawValue)
            XCTAssertNil(response.team)
        }
    }

    func testACommandThisServiceDoesNotOwnIsUnsupported() {
        let response = ProfilesService.respond(
            to: LocalAPIRequest(command: .snapshot),
            command: .snapshot,
            store: store(),
            prs: { self.collection(openSetComplete: true) },
            now: now
        )
        XCTAssertFalse(response.ok)
        XCTAssertEqual(response.error?.code, LocalAPIErrorCode.unsupportedCommand.rawValue)
    }

    // MARK: - profile_create / profile_update / profile_import / profile_export (#52)

    func testCreateAnswersWithTheWholeFile() throws {
        let store = store()
        let revision = try seed(document(), store: store)

        let response = respond(
            LocalAPIRequest(
                command: .profileCreate,
                profileID: "side-project",
                expectedRevision: revision,
                profileName: "Side project",
                profileKind: "personal"
            ),
            store: store
        )

        XCTAssertTrue(response.ok, response.error?.message ?? "")
        let payload = try XCTUnwrap(response.profiles)
        XCTAssertNotEqual(payload.revision, revision, "a write moves the revision")
        XCTAssertEqual(payload.activeProfileID, "personal-default")
        XCTAssertEqual(
            payload.profiles.map(\.id),
            ["personal-default", "team-sampleorg", "side-project"]
        )
    }

    /// An edit that omits a field keeps it: sending only an accent must not clear the name, and an
    /// unknown notification mode is refused rather than guessed.
    func testEditKeepsFieldsTheRequestLeavesOut() throws {
        let store = store()
        var seeded = document()
        seeded.profiles[1].accent = "#111"
        let revision = try seed(seeded, store: store)

        let response = respond(
            LocalAPIRequest(
                command: .profileUpdate,
                profileID: "team-sampleorg",
                expectedRevision: revision,
                profileAccent: "#0f0"
            ),
            store: store
        )

        XCTAssertTrue(response.ok, response.error?.message ?? "")
        let edited = try XCTUnwrap(store.snapshot().document.profile(id: "team-sampleorg"))
        XCTAssertEqual(edited.name, "SampleOrg")
        XCTAssertEqual(edited.accent, "#0f0")
        XCTAssertEqual(edited.kind, .team, "an edit cannot change the kind")
        XCTAssertEqual(edited.teamContext, seeded.profiles[1].teamContext, "nor the roster")

        let refused = respond(
            LocalAPIRequest(
                command: .profileUpdate,
                profileID: "team-sampleorg",
                expectedRevision: store.revision(),
                profileNotificationMode: "loud"
            ),
            store: store
        )
        XCTAssertFalse(refused.ok)
        XCTAssertEqual(refused.error?.code, LocalAPIErrorCode.invalidRequest.rawValue)
    }

    func testCreateWithoutARevisionIsRefusedRatherThanGuessed() throws {
        let store = store()
        _ = try seed(document(), store: store)

        let response = respond(
            LocalAPIRequest(command: .profileCreate, profileID: "x", profileName: "X"),
            store: store
        )

        XCTAssertFalse(response.ok)
        XCTAssertEqual(response.error?.code, LocalAPIErrorCode.invalidRequest.rawValue)
    }

    /// A create, edit or import changes the list without switching, so the app is handed the
    /// committed snapshot to adopt. `use` keeps using the switch callback instead.
    func testAWriteHandsTheCommittedSnapshotToTheApp() throws {
        let store = store()
        let revision = try seed(document(), store: store)
        var adopted: [UInt64] = []

        let response = ProfilesService.respond(
            to: LocalAPIRequest(
                command: .profileCreate,
                profileID: "side-project",
                expectedRevision: revision,
                profileName: "Side project"
            ),
            command: .profileCreate,
            store: store,
            prs: { self.collection(openSetComplete: true) },
            now: now,
            onProfilesWritten: { adopted.append($0.revision) }
        )

        XCTAssertTrue(response.ok, response.error?.message ?? "")
        XCTAssertEqual(adopted, [try XCTUnwrap(response.profiles).revision])
        XCTAssertEqual(adopted.first, store.revision(), "the adopted revision is the one on disk")
    }

    /// The package goes out as text and comes back in as text: the CLI writes the bytes it was
    /// handed, so the file it produces is the file the store would have produced.
    func testExportAndImportRoundTripThroughTheSocket() throws {
        let store = store()
        let seeded = document()
        let team = seeded.profiles[1]
        _ = try seed(seeded, store: store)

        let exported = respond(
            LocalAPIRequest(command: .profileExport, profileID: "team-sampleorg"),
            store: store
        )
        XCTAssertTrue(exported.ok, exported.error?.message ?? "")
        let package = try XCTUnwrap(exported.package)

        let imported = respond(
            LocalAPIRequest(command: .profileImport, package: package),
            store: store
        )
        XCTAssertTrue(imported.ok, imported.error?.message ?? "")
        XCTAssertEqual(imported.importedProfileID, "team-sampleorg-imported")
        let landed = try XCTUnwrap(store.snapshot().document.profile(id: "team-sampleorg-imported"))
        XCTAssertEqual(landed.notificationMode, .focusMute, "an imported profile starts muted")
        XCTAssertEqual(landed.badgePolicy?.includeViewIds, [], "and contributes no badge")
        XCTAssertEqual(landed.teamContext, team.teamContext)
    }

    // MARK: - profile_apply / import --revision (#83)

    private func packageText(for profile: Profile) throws -> String {
        let data = try ProfilesCodec.encode(
            ProfileStore.Package(
                schemaVersion: 2,
                exportedAt: now,
                sourceProfileID: profile.id,
                profile: ProfileStore.Package.Payload(profile)
            )
        )
        return String(decoding: data, as: UTF8.self)
    }

    /// The revision on `profile_import` is optional; when the CLI sends one it reaches the same
    /// lock and CAS as every other write. A stale pin is a conflict before anything is added, the
    /// bytes stay identical and the app is not told a write happened.
    func testImportWithAStaleRevisionAddsNothingKeepsTheBytesAndDoesNotRefresh() throws {
        let store = store()
        _ = try seed(document(), store: store)
        let exported = respond(
            LocalAPIRequest(command: .profileExport, profileID: "team-sampleorg"),
            store: store
        )
        let package = try XCTUnwrap(exported.package)
        let before = store.snapshot()
        let bytesBefore = try Data(contentsOf: directory.appendingPathComponent(ProfilesDocument.fileName))
        var adopted: [UInt64] = []

        let stale = ProfilesService.respond(
            to: LocalAPIRequest(
                command: .profileImport,
                expectedRevision: before.revision &+ 1,
                package: package
            ),
            command: .profileImport,
            store: store,
            prs: { self.collection(openSetComplete: true) },
            now: now,
            onProfilesWritten: { adopted.append($0.revision) }
        )

        XCTAssertFalse(stale.ok)
        XCTAssertEqual(stale.error?.code, LocalAPIErrorCode.profileRevisionConflict.rawValue)
        XCTAssertEqual(stale.error?.details?.revision, before.revision)
        XCTAssertEqual(store.snapshot().document.profiles.map(\.id), ["personal-default", "team-sampleorg"])
        XCTAssertEqual(
            try Data(contentsOf: directory.appendingPathComponent(ProfilesDocument.fileName)),
            bytesBefore
        )
        XCTAssertTrue(adopted.isEmpty, "a refused import must not make Settings refresh")

        let accepted = ProfilesService.respond(
            to: LocalAPIRequest(
                command: .profileImport,
                expectedRevision: before.revision,
                package: package
            ),
            command: .profileImport,
            store: store,
            prs: { self.collection(openSetComplete: true) },
            now: now,
            onProfilesWritten: { adopted.append($0.revision) }
        )
        XCTAssertTrue(accepted.ok, accepted.error?.message ?? "")
        XCTAssertEqual(accepted.importedProfileID, "team-sampleorg-imported")
        XCTAssertEqual(adopted, [try XCTUnwrap(accepted.profiles).revision])
        XCTAssertEqual(adopted.first, store.revision())
    }

    func testApplyRequiresAPinnedRevisionATargetAndAPackage() throws {
        let store = store()
        let revision = try seed(document(), store: store)
        let text = try packageText(for: try XCTUnwrap(store.snapshot().document.profile(id: "team-sampleorg")))

        let noRevision = respond(
            LocalAPIRequest(command: .profileApply, profileID: "team-sampleorg", package: text),
            store: store
        )
        XCTAssertFalse(noRevision.ok)
        XCTAssertEqual(noRevision.error?.code, LocalAPIErrorCode.invalidRequest.rawValue)

        let noID = respond(
            LocalAPIRequest(command: .profileApply, expectedRevision: revision, package: text),
            store: store
        )
        XCTAssertFalse(noID.ok)
        XCTAssertEqual(noID.error?.code, LocalAPIErrorCode.invalidRequest.rawValue)

        let noPackage = respond(
            LocalAPIRequest(
                command: .profileApply,
                profileID: "team-sampleorg",
                expectedRevision: revision
            ),
            store: store
        )
        XCTAssertFalse(noPackage.ok)
        XCTAssertEqual(noPackage.error?.code, LocalAPIErrorCode.invalidRequest.rawValue)
    }

    /// A dry run answers with the same `changed` a real write would report, does not move the file
    /// and does not call `onProfilesWritten`; the real write then lands, moves the revision and
    /// refreshes Settings exactly once.
    func testApplyDryRunIsSideEffectFreeAndAChangedWriteRefreshesSettingsOnce() throws {
        let store = store()
        _ = try seed(document(), store: store)
        let before = store.snapshot()
        var edited = try XCTUnwrap(before.document.profile(id: "team-sampleorg"))
        edited.name = "SampleOrg Platform"
        edited.views = [SavedViewDefinition(id: "review-queue", name: "Review queue", kind: .search)]
        edited.defaultBlockerRules.staleHours = 6
        let text = try packageText(for: edited)
        var adopted: [UInt64] = []

        let dry = ProfilesService.respond(
            to: LocalAPIRequest(
                command: .profileApply,
                profileID: "team-sampleorg",
                expectedRevision: before.revision,
                package: text,
                dryRun: true
            ),
            command: .profileApply,
            store: store,
            prs: { self.collection(openSetComplete: true) },
            now: now,
            onProfilesWritten: { adopted.append($0.revision) }
        )
        XCTAssertTrue(dry.ok, dry.error?.message ?? "")
        XCTAssertEqual(dry.changed, true)
        XCTAssertEqual(dry.profiles?.revision, before.revision)
        XCTAssertTrue(adopted.isEmpty, "a dry run must not refresh anything")
        XCTAssertEqual(store.snapshot().document.profile(id: "team-sampleorg")?.name, "SampleOrg")

        let write = ProfilesService.respond(
            to: LocalAPIRequest(
                command: .profileApply,
                profileID: "team-sampleorg",
                expectedRevision: before.revision,
                package: text
            ),
            command: .profileApply,
            store: store,
            prs: { self.collection(openSetComplete: true) },
            now: now,
            onProfilesWritten: { adopted.append($0.revision) }
        )
        XCTAssertTrue(write.ok, write.error?.message ?? "")
        XCTAssertEqual(write.changed, true)
        let written = try XCTUnwrap(write.profiles)
        XCTAssertNotEqual(written.revision, before.revision)
        XCTAssertEqual(written.activeProfileID, "personal-default", "apply does not switch")
        XCTAssertEqual(adopted, [written.revision])
        let landed = try XCTUnwrap(store.snapshot().document.profile(id: "team-sampleorg"))
        XCTAssertEqual(landed.name, "SampleOrg Platform")
        XCTAssertEqual(landed.views, edited.views)
        XCTAssertEqual(landed.defaultBlockerRules.staleHours, 6)
        XCTAssertEqual(landed.teamContext, edited.teamContext)

        // Applying the same package again against the new revision is a no-op: nothing written,
        // no revision move and no Settings refresh.
        let again = ProfilesService.respond(
            to: LocalAPIRequest(
                command: .profileApply,
                profileID: "team-sampleorg",
                expectedRevision: written.revision,
                package: text
            ),
            command: .profileApply,
            store: store,
            prs: { self.collection(openSetComplete: true) },
            now: now,
            onProfilesWritten: { adopted.append($0.revision) }
        )
        XCTAssertTrue(again.ok, again.error?.message ?? "")
        XCTAssertEqual(again.changed, false)
        XCTAssertEqual(again.profiles?.revision, written.revision)
        XCTAssertEqual(adopted, [written.revision], "an unchanged apply does not refresh again")
    }

    func testApplyWithAStaleRevisionIsAConflictAndNeverCallsBack() throws {
        let store = store()
        let revision = try seed(document(), store: store)
        let text = try packageText(for: try XCTUnwrap(store.snapshot().document.profile(id: "team-sampleorg")))
        let bytesBefore = try Data(contentsOf: directory.appendingPathComponent(ProfilesDocument.fileName))
        var adopted: [UInt64] = []

        let stale = ProfilesService.respond(
            to: LocalAPIRequest(
                command: .profileApply,
                profileID: "team-sampleorg",
                expectedRevision: revision &+ 1,
                package: text
            ),
            command: .profileApply,
            store: store,
            prs: { self.collection(openSetComplete: true) },
            now: now,
            onProfilesWritten: { adopted.append($0.revision) }
        )
        XCTAssertFalse(stale.ok)
        XCTAssertEqual(stale.error?.code, LocalAPIErrorCode.profileRevisionConflict.rawValue)
        XCTAssertEqual(stale.error?.details?.revision, revision)
        XCTAssertTrue(adopted.isEmpty)
        XCTAssertEqual(
            try Data(contentsOf: directory.appendingPathComponent(ProfilesDocument.fileName)),
            bytesBefore
        )
    }

    func testApplyToAnUnknownProfileIsProfileNotFound() throws {
        let store = store()
        let revision = try seed(document(), store: store)
        var ghost = Profile(id: "ghost", name: "Ghost", kind: .personal)
        ghost.name = "Ghost"
        let text = try packageText(for: ghost)

        let response = respond(
            LocalAPIRequest(
                command: .profileApply,
                profileID: "ghost",
                expectedRevision: revision,
                package: text
            ),
            store: store
        )
        XCTAssertFalse(response.ok)
        XCTAssertEqual(response.error?.code, LocalAPIErrorCode.profileNotFound.rawValue)
    }
}
