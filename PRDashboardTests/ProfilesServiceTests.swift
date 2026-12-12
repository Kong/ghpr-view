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

    private func respond(_ request: LocalAPIRequest, store: ProfileStore) -> LocalAPIResponse {
        ProfilesService.respond(
            to: request,
            command: LocalAPICommand(rawValue: request.command) ?? .ping,
            store: store,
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
                Profile(id: "team-kong", name: "Kong", kind: .team, teamContext: TeamContext(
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
        XCTAssertEqual(payload.profiles.map(\.id), ["personal-default", "team-kong"])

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
            LocalAPIRequest(command: .profileUse, profileID: "team-kong", expectedRevision: revision),
            store: store
        )
        XCTAssertTrue(used.ok, used.error?.message ?? "")
        let switched = try XCTUnwrap(used.profiles)
        XCTAssertEqual(switched.activeProfileID, "team-kong")
        XCTAssertNotEqual(switched.revision, revision, "a real switch changes the bytes, so the revision moves")

        // The visibility rule the CLI and MCP depend on: the next read, with no profile named,
        // follows the new active profile rather than the one cached before the switch.
        let reread = respond(LocalAPIRequest(command: .profilesList), store: store)
        XCTAssertEqual(try XCTUnwrap(reread.profiles).activeProfileID, "team-kong")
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

    func testAnUnpinnedSwitchUsesTheRevisionTheFileHoldsNow() throws {
        let store = store()
        _ = try seed(document(), store: store)

        let response = respond(
            LocalAPIRequest(command: .profileUse, profileID: "team-kong"),
            store: store
        )
        XCTAssertTrue(response.ok, response.error?.message ?? "")
        XCTAssertEqual(try XCTUnwrap(response.profiles).activeProfileID, "team-kong")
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
            LocalAPIRequest(command: .profileUse, profileID: "team-kong", expectedRevision: 0),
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
            now: now
        )
        XCTAssertFalse(response.ok)
        XCTAssertEqual(response.error?.code, LocalAPIErrorCode.unsupportedCommand.rawValue)
    }
}
