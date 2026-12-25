import XCTest
@testable import PRDashboard

/// Phase 2 transport contract (v2.10 §5.1–§5.3, §6.1 #20–#23, #28, #29, #42).
///
/// These tests are about the *wire*, not the store: they must pass before any `ProfileStore`
/// exists, which is what lets the protocol layer land without inventing a second source of
/// truth for profiles. The one that matters most is
/// `testOmittedProfileIDEncodesExactlyAsBefore` — it is the only machine check on §0's
/// "additive fields never bump the socket schema version".
final class ProfileProtocolTests: XCTestCase {

    // MARK: - Naming (§5.1)

    /// Flat snake_case, like `views_list`. A dotted name (`profiles.list`) would be a second
    /// convention on the same wire, and every already-installed client parses only one.
    func testCommandRawValuesMatchTheWireContract() {
        XCTAssertEqual(LocalAPICommand.profilesList.rawValue, "profiles_list")
        XCTAssertEqual(LocalAPICommand.profileUse.rawValue, "profile_use")
        XCTAssertEqual(LocalAPICommand.teamLoad.rawValue, "team_load")
        XCTAssertEqual(LocalAPICommand.teamBottlenecks.rawValue, "team_bottlenecks")
    }

    /// One predicate per command family, so "which surface owns this command" cannot drift into a
    /// second list — the failure `#40` recorded. The profile family gained its four writes after
    /// this test was written, which is exactly the drift it exists to catch: `profiles_list` and
    /// `profile_use` alone would leave `profile_create`, `profile_update`, `profile_import` and
    /// `profile_export` owned by nobody.
    func testAccessorsPartitionTheCommandSet() {
        let profile = LocalAPICommand.allCases.filter(\.isProfileCommand)
        let team = LocalAPICommand.allCases.filter(\.isTeamOpsCommand)
        let savedViews = LocalAPICommand.allCases.filter(\.isSavedViewsCommand)

        XCTAssertEqual(
            Set(profile),
            [
                .profilesList, .profileUse,
                .profileCreate, .profileUpdate, .profileImport, .profileExport, .profileApply,
            ]
        )
        XCTAssertEqual(Set(team), [.teamLoad, .teamBottlenecks])
        XCTAssertTrue(Set(profile).isDisjoint(with: Set(team)))
        XCTAssertTrue(Set(profile).isDisjoint(with: Set(savedViews)))
        XCTAssertTrue(Set(team).isDisjoint(with: Set(savedViews)))
    }

    /// §5.2 names exactly seven commands that read a profile-scoped snapshot. `ping` has no
    /// profile semantics and `import_review` writes the existing import path.
    func testProfileScopedCommandsAreExactlyTheDocumentedSeven() {
        let scoped = LocalAPICommand.allCases.filter(\.readsProfileScope)
        XCTAssertEqual(
            Set(scoped),
            [.snapshot, .pr, .viewsList, .viewQuery, .milestoneSummary, .prsSearch, .viewDigest]
        )
    }

    // MARK: - Byte identity (§6.1 #20)

    /// The guard for §0's rule: adding an optional field must not change one byte of what an
    /// older caller sends. Fixed expected bytes on purpose — a round-trip comparison would pass
    /// even if both sides changed together.
    func testOmittedProfileIDEncodesExactlyAsBefore() throws {
        let payload = try LocalAPIJSON.encode(LocalAPIRequest(command: .viewsList))
        XCTAssertEqual(String(decoding: payload, as: UTF8.self), #"{"command":"views_list"}"#)

        let richer = try LocalAPIJSON.encode(
            LocalAPIRequest(command: .pr, repository: "SampleOrg/sample-dashboard", number: 12)
        )
        XCTAssertEqual(
            String(decoding: richer, as: UTF8.self),
            #"{"command":"pr","number":12,"repository":"SampleOrg\/sample-dashboard"}"#
        )
    }

    /// And the other direction: when a caller does name a profile, it is on the wire under the
    /// documented key, not a synonym.
    func testExplicitProfileIDAppearsOnTheWire() throws {
        let payload = try LocalAPIJSON.encode(
            LocalAPIRequest(command: .snapshot, profileID: "personal-default")
        )
        XCTAssertEqual(
            String(decoding: payload, as: UTF8.self),
            #"{"command":"snapshot","profileID":"personal-default"}"#
        )
    }

    /// The other half of #21: a request carrying `profileID` must still decode on a build that
    /// never heard of profiles. Decoding through the same type proves the field is optional and
    /// additive rather than required.
    func testRequestWithProfileIDDecodesBack() throws {
        let data = Data(#"{"command":"snapshot","profileID":"team-sampleorg"}"#.utf8)
        let request = try LocalAPIJSON.decode(LocalAPIRequest.self, from: data)
        XCTAssertEqual(request.command, "snapshot")
        XCTAssertEqual(request.profileID, "team-sampleorg")
    }

    // MARK: - Errors (§5.3)

    func testProfileErrorCodesAreTheDocumentedStrings() {
        XCTAssertEqual(LocalAPIErrorCode.profileNotFound.rawValue, "profile_not_found")
        XCTAssertEqual(LocalAPIErrorCode.profileReadOnly.rawValue, "profile_read_only")
        XCTAssertEqual(LocalAPIErrorCode.profileInvalid.rawValue, "profile_invalid")
        XCTAssertEqual(
            LocalAPIErrorCode.profileRevisionConflict.rawValue,
            "profile_revision_conflict"
        )
    }

    /// The retry path depends on this number arriving in `details`, so it is pinned here: a
    /// caller that had to re-read the file to learn the current revision would reopen the very
    /// window the locked CAS closes.
    func testRevisionConflictCarriesTheCurrentRevision() throws {
        let response = LocalAPIResponse.failure(
            code: .profileRevisionConflict,
            message: "The profiles file changed since this request was prepared.",
            details: LocalAPIErrorDetails(
                viewID: nil,
                repository: nil,
                milestone: nil,
                cachedAt: nil,
                stale: nil,
                revision: 42
            )
        )
        XCTAssertFalse(response.ok)
        XCTAssertEqual(response.error?.code, "profile_revision_conflict")
        XCTAssertEqual(response.error?.details?.revision, 42)

        // And it survives the wire, which is where the CLI reads it.
        let encoded = try LocalAPIJSON.encode(response)
        let decoded = try LocalAPIJSON.decode(LocalAPIResponse.self, from: encoded)
        XCTAssertEqual(decoded.error?.details?.revision, 42)
    }

    // MARK: - Dispatch

    /// A build without the profile surface must answer structurally, not with a shape that
    /// looks successful and empty.
    func testProfileCommandsReportDataUnavailableWithoutAProvider() {
        let snapshot = makeSnapshot()
        for command in Self.profileAndTeamCommands {
            let response = LocalAPIHandler.response(
                for: LocalAPIRequest(command: command, profileID: "personal-default"),
                snapshotProvider: { snapshot }
            )
            XCTAssertFalse(response.ok, "\(command.rawValue) answered without a provider")
            XCTAssertEqual(response.error?.code, LocalAPIErrorCode.dataUnavailable.rawValue)
        }
    }

    /// The provider sees the command it was asked for, so one closure can serve the whole family
    /// without guessing from the request body.
    func testProviderReceivesTheCommandItMustAnswer() {
        let snapshot = makeSnapshot()
        var seen: [LocalAPICommand] = []
        let provider: ProfilesProvider = { _, command in
            seen.append(command)
            return .success()
        }
        for command in Self.profileAndTeamCommands {
            _ = LocalAPIHandler.response(
                for: LocalAPIRequest(command: command),
                snapshotProvider: { snapshot },
                profilesProvider: provider
            )
        }
        XCTAssertEqual(seen, Self.profileAndTeamCommands)
    }

    func testUnknownCommandIsStillUnsupported() {
        let snapshot = makeSnapshot()
        let response = LocalAPIHandler.response(
            for: LocalAPIRequest(command: "profiles.delete"),
            snapshotProvider: { snapshot }
        )
        XCTAssertFalse(response.ok)
        XCTAssertEqual(response.error?.code, LocalAPIErrorCode.unsupportedCommand.rawValue)
    }

    // MARK: - Null timestamps (§5.5, §6.1 #33)

    /// `nil` must stay `nil`. An epoch sentinel would be indistinguishable from a profile that
    /// really was created then, and the output layer is the last place able to invent one back.
    func testNullTimestampsStayNullOnTheWire() throws {
        let payload = LocalAPIProfilesPayload(
            revision: 7,
            isReadOnly: false,
            activeProfileID: "personal-default",
            profiles: [
                LocalAPIProfileSummary(
                    id: "personal-default",
                    name: "Personal",
                    kind: "personal",
                    pinnedViewIDs: ["builtin-all"],
                    memberCount: 0,
                    createdAt: nil,
                    updatedAt: nil
                )
            ]
        )
        let encoded = try LocalAPIJSON.encode(payload)
        let text = String(decoding: encoded, as: UTF8.self)
        // Two layers, two spellings, on purpose. The socket omits a `nil` optional, like every
        // other field on this wire (§0's "additive fields never bump the version" depends on
        // it); the CLI and MCP write an explicit `null` in *their* JSON, which is where a human
        // or a script actually reads the value. Inventing a date here would defeat both.
        XCTAssertFalse(text.contains("createdAt"), text)
        XCTAssertFalse(text.contains("1970"), text)

        let decoded = try LocalAPIJSON.decode(LocalAPIProfilesPayload.self, from: encoded)
        XCTAssertNil(decoded.profiles.first?.createdAt)
        XCTAssertNil(decoded.profiles.first?.updatedAt)
        XCTAssertEqual(decoded.revision, 7)
    }
    /// Every command `LocalAPIHandler` hands to `profilesProvider`, listed once so the dispatch
    /// tests cannot drift apart: a command added to the family has to reach all of them, not just
    /// the partition check.
    private static let profileAndTeamCommands: [LocalAPICommand] = [
        .profilesList, .profileUse,
        .profileCreate, .profileUpdate, .profileImport, .profileExport, .profileApply,
        .teamLoad, .teamBottlenecks,
    ]

    /// The profile commands answer before the snapshot is ever built, so this only has to be a
    /// well-formed value; a provider closure that fails the test would also work, but returning
    /// a real snapshot keeps the assertion about *dispatch* rather than about the fixture.
    private func makeSnapshot() -> LocalSnapshot {
        LocalSnapshotFactory.makeSnapshot(
            input: LocalSnapshotInput(
                appVersion: "1.9.0",
                buildVersion: "41",
                bundleIdentifier: "com.xiaocang.PRDashboard",
                authState: .empty,
                prList: .empty,
                rateLimitInfo: .empty,
                pinnedPRIdentifiers: [],
                minimumApprovalsForReadyToMerge: 1,
                refreshStatus: "idle",
                refreshError: nil
            )
        )
    }
}
