import XCTest
@testable import PRDashboard

/// The Profiles/Team Ops CLI surface (contract v2.10 §5.1–§5.5): arguments in, request or text
/// out. No socket is involved, which is the point of keeping parsing and rendering apart from the
/// executor.
final class ProfileCLITests: XCTestCase {

    private let generatedAt = ISO8601DateFormatter().date(from: "2026-12-10T09:00:00Z")!

    // MARK: - Parsing

    func testParsesTheDocumentedCommands() throws {
        XCTAssertEqual(
            try ProfileCLI.parse(family: "profile", arguments: ["list", "--json"]),
            .list(json: true)
        )
        XCTAssertEqual(
            try ProfileCLI.parse(family: "profile", arguments: ["use", "team-sampleorg"]),
            .use(profileID: "team-sampleorg", expectedRevision: nil, json: false)
        )
        XCTAssertEqual(
            try ProfileCLI.parse(
                family: "profile",
                arguments: ["use", "team-sampleorg", "--revision", "7", "--json"]
            ),
            .use(profileID: "team-sampleorg", expectedRevision: 7, json: true)
        )
        XCTAssertEqual(
            try ProfileCLI.parse(family: "team", arguments: ["load"]),
            .teamLoad(json: false)
        )
        XCTAssertEqual(
            try ProfileCLI.parse(family: "team", arguments: ["bottlenecks", "--json"]),
            .teamBottlenecks(json: true)
        )
    }

    func testRejectsMisuseWithUsageInsteadOfGuessing() {
        assertUsage(["list", "--bogus"], family: "profile")
        // A missing id must not fall back to the active profile: that would silently write what
        // the caller never asked for.
        assertUsage(["use"], family: "profile")
        assertUsage(["use", "--json"], family: "profile")
        assertUsage(["use", "x", "--revision"], family: "profile")
        assertUsage(["use", "x", "--revision", "-3"], family: "profile")
        assertUsage([], family: "profile")
        assertUsage([], family: "team")
        assertUsage(["unknown"], family: "team")
    }

    private func assertUsage(
        _ arguments: [String],
        family: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssertThrowsError(try ProfileCLI.parse(family: family, arguments: arguments), file: file, line: line) { error in
            guard case ProfileCLIError.usage = error else {
                return XCTFail("Expected a usage error, got \(error)", file: file, line: line)
            }
        }
    }

    // MARK: - Request mapping

    /// The global `--profile` is how a snapshot or PR read is scoped (§5.2). The Saved Views
    /// family goes through `SavedViewCLI` and is covered there; this is the other path.
    func testTheGlobalProfileFlagIsParsedForSnapshotAndPRReads() throws {
        let snapshot = try GHPRCLI.parse(
            arguments: ["status", "--profile", "team-sampleorg"],
            environment: [:]
        )
        XCTAssertEqual(snapshot.profileID, "team-sampleorg")
        XCTAssertEqual(snapshot.command, .status, "status and prs are read as a snapshot later")

        let pr = try GHPRCLI.parse(
            arguments: ["pr", "--repo", "SampleOrg/sampleorg", "--number", "7", "--profile=work"],
            environment: [:]
        )
        XCTAssertEqual(pr.profileID, "work")
        XCTAssertEqual(pr.command, .pr)
    }

    func testAnEmptyProfileValueIsRefusedOnBothForms() {
        for arguments in [["status", "--profile="], ["status", "--profile"]] {
            XCTAssertThrowsError(try GHPRCLI.parse(arguments: arguments, environment: [:]), "\(arguments)") { error in
                XCTAssertEqual(error as? GHPRCLIParseError, .usage("--profile requires a profile id."))
            }
        }
    }

    func testWithoutTheFlagNoProfileIsClaimed() throws {
        let options = try GHPRCLI.parse(arguments: ["status"], environment: [:])
        XCTAssertNil(options.profileID, "the active profile is the app's to decide, not the CLI's")
    }

    func testEachCommandMapsToItsDocumentedWireCommand() {
        XCTAssertEqual(
            ProfileCLI.request(for: .list(json: false)),
            LocalAPIRequest(command: .profilesList)
        )
        XCTAssertEqual(
            ProfileCLI.request(for: .use(profileID: "work", expectedRevision: 9, json: false)),
            LocalAPIRequest(command: .profileUse, profileID: "work", expectedRevision: 9)
        )
        XCTAssertEqual(
            ProfileCLI.request(for: .teamLoad(json: false)),
            LocalAPIRequest(command: .teamLoad)
        )
        XCTAssertEqual(
            ProfileCLI.request(for: .teamBottlenecks(json: true)),
            LocalAPIRequest(command: .teamBottlenecks)
        )
    }

    /// Without a pin the request carries no revision at all, so the app decides whether the write
    /// is guarded; a `0` or an absent-but-encoded key would be a different instruction.
    func testAnUnpinnedUseSendsNoRevisionKey() throws {
        let payload = try LocalAPIJSON.encode(
            ProfileCLI.request(for: .use(profileID: "work", expectedRevision: nil, json: false))
        )
        XCTAssertEqual(
            String(decoding: payload, as: UTF8.self),
            #"{"command":"profile_use","profileID":"work"}"#
        )
    }

    // MARK: - Retry (§5.4)

    func testRetryRevisionComesFromTheConflictItself() {
        let conflict = LocalAPIResponse.failure(
            code: .profileRevisionConflict,
            message: "changed",
            details: LocalAPIErrorDetails(
                viewID: nil, repository: nil, milestone: nil, cachedAt: nil, stale: nil, revision: 11
            )
        )
        XCTAssertEqual(ProfileCLI.retryRevision(for: conflict), 11)
    }

    func testOtherRefusalsAreNotRetried() {
        let notFound = LocalAPIResponse.failure(code: .profileNotFound, message: "nope")
        XCTAssertNil(ProfileCLI.retryRevision(for: notFound))
        // A conflict without a revision leaves nothing to retry with, and inventing one would
        // write against a revision the app never named.
        let bare = LocalAPIResponse.failure(code: .profileRevisionConflict, message: "changed")
        XCTAssertNil(ProfileCLI.retryRevision(for: bare))
    }

    // MARK: - Create, edit, import, export (#52)

    func testParsesCreateWithATeamRoster() throws {
        XCTAssertEqual(
            try ProfileCLI.parse(
                family: "profile",
                arguments: [
                    "create", "--id", "team-b", "--name", "Team B", "--kind", "team",
                    "--member", "octocat", "--member", "hubot",
                    "--accent", "#0f0", "--notification-mode", "focus_mute", "--revision", "4",
                ]
            ),
            .create(
                id: "team-b",
                name: "Team B",
                kind: .team,
                icon: nil,
                accent: "#0f0",
                notificationMode: .focusMute,
                members: ["octocat", "hubot"],
                expectedRevision: 4,
                json: false
            )
        )
    }

    func testCreateRequiresAnIdentifierAndAName() {
        assertUsage(["create", "--name", "X"], family: "profile")
        assertUsage(["create", "--id", "x"], family: "profile")
        assertUsage(["create", "--id", "x", "--name", "X", "--kind", "group"], family: "profile")
        assertUsage(["create", "--id", "x", "--name", "X", "--member", " "], family: "profile")
    }

    /// An edit names exactly what it changes: the flags it leaves out keep the profile's current
    /// values, which is why every field here is optional.
    func testParsesEditWithOnlyTheFieldsItChanges() throws {
        XCTAssertEqual(
            try ProfileCLI.parse(family: "profile", arguments: ["edit", "team-b"]),
            .edit(
                profileID: "team-b",
                name: nil,
                icon: nil,
                accent: nil,
                notificationMode: nil,
                expectedRevision: nil,
                json: false
            )
        )
        XCTAssertEqual(
            try ProfileCLI.parse(
                family: "profile",
                arguments: ["edit", "team-b", "--name", "Team C", "--revision", "9", "--json"]
            ),
            .edit(
                profileID: "team-b",
                name: "Team C",
                icon: nil,
                accent: nil,
                notificationMode: nil,
                expectedRevision: 9,
                json: true
            )
        )
    }

    func testParsesImportAndExport() throws {
        XCTAssertEqual(
            try ProfileCLI.parse(family: "profile", arguments: ["import", "team.json"]),
            .importPackage(path: "team.json", expectedRevision: nil, json: false)
        )
        XCTAssertEqual(
            try ProfileCLI.parse(family: "profile", arguments: ["import", "-", "--json"]),
            .importPackage(path: "-", expectedRevision: nil, json: true)
        )
        XCTAssertEqual(
            try ProfileCLI.parse(
                family: "profile",
                arguments: ["import", "team.json", "--revision", "12"]
            ),
            .importPackage(path: "team.json", expectedRevision: 12, json: false)
        )
        XCTAssertEqual(
            try ProfileCLI.parse(
                family: "profile",
                arguments: ["export", "team-b", "--output", "/tmp/team.ghpr-profile.json"]
            ),
            .export(profileID: "team-b", output: "/tmp/team.ghpr-profile.json", json: false)
        )
        assertUsage(["export"], family: "profile")
        assertUsage(["import"], family: "profile")
        assertUsage(["import", "x.json", "--revision"], family: "profile")
        assertUsage(["import", "x.json", "--revision", "nope"], family: "profile")
    }

    func testParsesApplyWithAMandatoryIdAndRevision() throws {
        XCTAssertEqual(
            try ProfileCLI.parse(
                family: "profile",
                arguments: ["apply", "team.ghpr-profile.json", "--id", "team-sampleorg", "--revision", "9"]
            ),
            .apply(
                path: "team.ghpr-profile.json",
                profileID: "team-sampleorg",
                expectedRevision: 9,
                dryRun: false,
                json: false
            )
        )
        XCTAssertEqual(
            try ProfileCLI.parse(
                family: "profile",
                arguments: ["apply", "-", "--dry-run", "--json", "--revision", "9", "--id", "team-sampleorg"]
            ),
            .apply(
                path: "-",
                profileID: "team-sampleorg",
                expectedRevision: 9,
                dryRun: true,
                json: true
            )
        )
        // No id means no target; no revision means no answer to "did anything change since the
        // preview?" — neither may be guessed from the active profile or the file.
        assertUsage(["apply", "p.json", "--id", "team-sampleorg"], family: "profile")
        assertUsage(["apply", "p.json", "--revision", "9"], family: "profile")
        assertUsage(["apply", "--id", "team-sampleorg", "--revision", "9"], family: "profile")
        assertUsage(["apply", "p.json", "--id", "", "--revision", "9"], family: "profile")
        assertUsage(["apply", "p.json", "--id", "team-sampleorg", "--revision", "-1"], family: "profile")
        assertUsage(["apply", "p.json", "--id", "team-sampleorg", "--revision", "9", "--force"], family: "profile")
    }

    /// The agent's first command is `ghpr profile --help`. It must be a normal help answer (exit
    /// 0, usage on stdout, nothing on stderr) and must not open a socket, so it works with the
    /// app closed or pointed at a socket that does not exist.
    func testProfileAndTeamHelpExitZeroWithoutTouchingTheSocket() {
        for arguments in [
            ["profile", "--help"],
            ["profile", "-h"],
            ["profile", "apply", "--help"],
            ["profile", "edit", "--help"],
            ["profile", "edit", "team-sampleorg", "--help"],
            ["profile", "list", "--help"],
            ["team", "--help"],
        ] {
            var stdout = ""
            var stderr = ""
            let code = GHPRCLI.run(
                arguments: arguments,
                environment: [
                    LocalSocketPath.environmentVariable:
                        "/tmp/ghpr-no-such-socket-\(UUID().uuidString).sock"
                ],
                stdout: { stdout += $0 },
                stderr: { stderr += $0 }
            )
            XCTAssertEqual(code, GHPRCLIExitCode.success.rawValue, "\(arguments): \(stderr)")
            XCTAssertEqual(stdout, ProfileCLI.usage, "\(arguments)")
            XCTAssertEqual(stderr, "", "\(arguments)")
        }
        XCTAssertTrue(
            ProfileCLI.usage.contains(
                "ghpr profile apply <path|-> --id <profile-id> --revision N [--dry-run] [--json]"
            ),
            "the usage an agent reads is the capability probe"
        )
        XCTAssertTrue(
            ProfileCLI.usage.contains("ghpr profile import <path|-> [--revision N] [--json]"),
            "and it names the revision pin on import"
        )
    }

    /// Help is only help when it sits where an option is parsed. `--help` / `-h` as the value of
    /// another flag is a literal string a person typed as a profile name or icon, and the write
    /// that carries it must parse exactly as it did before the help shortcut existed.
    func testHelpAsAnOptionValueStaysALiteralAndDoesNotSwallowTheWrite() throws {
        XCTAssertEqual(
            try ProfileCLI.parse(
                family: "profile",
                arguments: ["edit", "team-sampleorg", "--name", "--help", "--revision", "7"]
            ),
            .edit(
                profileID: "team-sampleorg", name: "--help", icon: nil, accent: nil,
                notificationMode: nil, expectedRevision: 7, json: false
            )
        )
        XCTAssertEqual(
            try ProfileCLI.parse(
                family: "profile",
                arguments: ["edit", "team-sampleorg", "--name", "-h"]
            ),
            .edit(
                profileID: "team-sampleorg", name: "-h", icon: nil, accent: nil,
                notificationMode: nil, expectedRevision: nil, json: false
            )
        )
        XCTAssertEqual(
            try ProfileCLI.parse(
                family: "profile",
                arguments: ["create", "--id", "x", "--name", "--help", "--icon", "-h"]
            ),
            .create(
                id: "x", name: "--help", kind: .personal, icon: "-h", accent: nil,
                notificationMode: .normal, members: [], expectedRevision: nil, json: false
            )
        )

        // In an option position the same tokens are the help request, and the parser says so
        // with the dedicated signal rather than a usage failure.
        for arguments in [
            ["--help"],
            ["-h"],
            ["edit", "--help"],
            ["edit", "team-sampleorg", "--help"],
            ["use", "--help"],
            ["list", "--help"],
            ["import", "x.json", "--help"],
            ["apply", "x.json", "--help"],
        ] {
            XCTAssertThrowsError(
                try ProfileCLI.parse(family: "profile", arguments: arguments),
                "\(arguments)"
            ) { error in
                XCTAssertEqual(error as? ProfileCLIError, .help, "\(arguments)")
            }
        }
        XCTAssertEqual(ProfileCLI.exitCode(for: ProfileCLIError.help), .success)

        // And the executor must let that write reach the socket instead of printing help: with
        // no app listening it exits "unavailable", not 0 with the usage.
        var stdout = ""
        var stderr = ""
        let code = GHPRCLI.run(
            arguments: ["profile", "edit", "team-sampleorg", "--name", "--help", "--revision", "7"],
            environment: [
                LocalSocketPath.environmentVariable:
                    "/tmp/ghpr-no-such-socket-\(UUID().uuidString).sock"
            ],
            stdout: { stdout += $0 },
            stderr: { stderr += $0 }
        )
        XCTAssertEqual(code, GHPRCLIExitCode.unavailable.rawValue, stderr)
        XCTAssertEqual(stdout, "")
        XCTAssertFalse(stderr.contains("ghpr profile list"), "help must not swallow the write: \(stderr)")
    }

    func testEachWriteCommandMapsToItsWireRequest() {
        XCTAssertEqual(
            ProfileCLI.request(
                for: .create(
                    id: "team-b", name: "Team B", kind: .team, icon: nil, accent: nil,
                    notificationMode: .normal, members: ["octocat"], expectedRevision: 3,
                    json: false
                )
            ),
            LocalAPIRequest(
                command: .profileCreate,
                profileID: "team-b",
                expectedRevision: 3,
                profileName: "Team B",
                profileKind: "team",
                profileNotificationMode: "normal",
                profileMembers: ["octocat"]
            )
        )
        XCTAssertEqual(
            ProfileCLI.request(
                for: .edit(
                    profileID: "team-b", name: "Team C", icon: nil, accent: nil,
                    notificationMode: nil, expectedRevision: 9, json: false
                )
            ),
            LocalAPIRequest(
                command: .profileUpdate,
                profileID: "team-b",
                expectedRevision: 9,
                profileName: "Team C"
            )
        )
        XCTAssertEqual(
            ProfileCLI.request(
                for: .importPackage(path: "x.json", expectedRevision: nil, json: false),
                packageText: #"{"schemaVersion":2}"#
            ),
            LocalAPIRequest(command: .profileImport, package: #"{"schemaVersion":2}"#)
        )
        XCTAssertEqual(
            ProfileCLI.request(
                for: .importPackage(path: "x.json", expectedRevision: 7, json: false),
                packageText: #"{"schemaVersion":2}"#
            ),
            LocalAPIRequest(
                command: .profileImport,
                expectedRevision: 7,
                package: #"{"schemaVersion":2}"#
            )
        )
        XCTAssertEqual(
            ProfileCLI.request(
                for: .apply(
                    path: "x.json", profileID: "team-sampleorg", expectedRevision: 9,
                    dryRun: false, json: false
                ),
                packageText: #"{"schemaVersion":2}"#
            ),
            LocalAPIRequest(
                command: .profileApply,
                profileID: "team-sampleorg",
                expectedRevision: 9,
                package: #"{"schemaVersion":2}"#
            )
        )
        XCTAssertEqual(
            ProfileCLI.request(
                for: .apply(
                    path: "x.json", profileID: "team-sampleorg", expectedRevision: 9,
                    dryRun: true, json: false
                ),
                packageText: #"{"schemaVersion":2}"#
            ),
            LocalAPIRequest(
                command: .profileApply,
                profileID: "team-sampleorg",
                expectedRevision: 9,
                package: #"{"schemaVersion":2}"#,
                dryRun: true
            )
        )
        XCTAssertEqual(
            ProfileCLI.request(for: .export(profileID: "team-b", output: nil, json: false)),
            LocalAPIRequest(command: .profileExport, profileID: "team-b")
        )
    }

    func testRendersWhatEachWriteDid() throws {
        XCTAssertEqual(
            try ProfileCLI.render(
                .success(profiles: payload(revision: 12)),
                for: .create(
                    id: "team-b", name: "Team B", kind: .team, icon: nil, accent: nil,
                    notificationMode: .normal, members: [], expectedRevision: nil, json: false
                )
            ),
            "Created team-b (revision 12)."
        )
        XCTAssertEqual(
            try ProfileCLI.render(
                .success(profiles: payload(revision: 12)),
                for: .edit(
                    profileID: "team-b", name: "Team C", icon: nil, accent: nil,
                    notificationMode: nil, expectedRevision: nil, json: false
                )
            ),
            "Updated team-b (revision 12)."
        )
        XCTAssertEqual(
            try ProfileCLI.render(
                .success(profiles: payload(revision: 12), importedProfileID: "team-b-imported"),
                for: .importPackage(path: "-", expectedRevision: nil, json: false)
            ),
            "Imported as team-b-imported (revision 12)."
        )
        let json = try ProfileCLI.render(
            .success(profiles: payload(revision: 12), importedProfileID: "team-b-imported"),
            for: .importPackage(path: "-", expectedRevision: nil, json: true)
        )
        let decoded = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any]
        )
        XCTAssertEqual(decoded["importedProfileID"] as? String, "team-b-imported")
        XCTAssertEqual((decoded["revision"] as? NSNumber)?.uint64Value, 12)
    }

    func testApplyTextTellsADryRunFromAWriteAndChangedFromUnchanged() throws {
        let dryChanged = try ProfileCLI.render(
            .success(profiles: payload(revision: 7), changed: true),
            for: .apply(
                path: "-", profileID: "team-sampleorg", expectedRevision: 7, dryRun: true, json: false
            )
        )
        XCTAssertEqual(
            dryChanged,
            "Dry run: team-sampleorg is valid, would change (revision 7, expected 7). Nothing written."
        )
        let dryUnchanged = try ProfileCLI.render(
            .success(profiles: payload(revision: 7), changed: false),
            for: .apply(
                path: "-", profileID: "team-sampleorg", expectedRevision: 7, dryRun: true, json: false
            )
        )
        XCTAssertEqual(
            dryUnchanged,
            "Dry run: team-sampleorg is valid, already matches (revision 7, expected 7). Nothing written."
        )
        let written = try ProfileCLI.render(
            .success(profiles: payload(revision: 8), changed: true),
            for: .apply(
                path: "-", profileID: "team-sampleorg", expectedRevision: 7, dryRun: false, json: false
            )
        )
        XCTAssertEqual(written, "Applied team-sampleorg (revision 8).")
        let unchanged = try ProfileCLI.render(
            .success(profiles: payload(revision: 7), changed: false),
            for: .apply(
                path: "-", profileID: "team-sampleorg", expectedRevision: 7, dryRun: false, json: false
            )
        )
        XCTAssertEqual(unchanged, "team-sampleorg already matches the package (revision 7). Nothing written.")

        let json = try ProfileCLI.render(
            .success(profiles: payload(revision: 7), changed: false),
            for: .apply(
                path: "-", profileID: "team-sampleorg", expectedRevision: 7, dryRun: true, json: true
            )
        )
        let decoded = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any]
        )
        XCTAssertEqual(decoded["changed"] as? Bool, false)
        XCTAssertEqual(decoded["dryRun"] as? Bool, true)
        XCTAssertEqual((decoded["revision"] as? NSNumber)?.uint64Value, 7)

        XCTAssertThrowsError(
            try ProfileCLI.render(
                .success(profiles: payload(revision: 7)),
                for: .apply(
                    path: "-", profileID: "team-sampleorg", expectedRevision: 7, dryRun: false, json: false
                )
            )
        ) { error in
            guard case SavedViewCLI.SavedViewCLIRenderError.missingPayload = error else {
                return XCTFail("Expected a missing-payload error, got \(error)")
            }
        }
    }

    /// Export is the package, byte for byte: the caller writes what it was handed instead of
    /// re-encoding the profile somewhere else.
    func testExportRendersThePackageItself() throws {
        let package = #"{"schemaVersion":2,"profile":{"id":"team-b"}}"#
        XCTAssertEqual(
            try ProfileCLI.render(
                .success(package: package),
                for: .export(profileID: "team-b", output: nil, json: false)
            ),
            package
        )
        let json = try ProfileCLI.render(
            .success(package: package),
            for: .export(profileID: "team-b", output: nil, json: true)
        )
        let decoded = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any]
        )
        XCTAssertEqual(decoded["package"] as? String, package)
    }

    /// A create or edit without `--revision` asks the executor to read one first; a command that
    /// carries one is left alone. The executor never sends the unguarded write first, so nothing
    /// here can be turned into a refused request by mistake.
    func testAWriteWithoutARevisionIsPinnedFromOneRead() throws {
        let unpinnedCreate = try ProfileCLI.parse(
            family: "profile",
            arguments: ["create", "--id", "x", "--name", "X"]
        )
        XCTAssertTrue(unpinnedCreate.needsRevisionRead)
        XCTAssertEqual(
            unpinnedCreate.pinning(41),
            .create(
                id: "x", name: "X", kind: .personal, icon: nil, accent: nil,
                notificationMode: .normal, members: [], expectedRevision: 41, json: false
            )
        )

        let unpinnedEdit = try ProfileCLI.parse(family: "profile", arguments: ["edit", "x"])
        XCTAssertTrue(unpinnedEdit.needsRevisionRead)
        XCTAssertEqual(
            unpinnedEdit.pinning(41),
            .edit(
                profileID: "x", name: nil, icon: nil, accent: nil, notificationMode: nil,
                expectedRevision: 41, json: false
            )
        )

        let pinned = try ProfileCLI.parse(
            family: "profile",
            arguments: ["edit", "x", "--revision", "9"]
        )
        XCTAssertFalse(pinned.needsRevisionRead)
        XCTAssertEqual(pinned.pinning(41), pinned, "an explicit pin is the caller's answer")

        XCTAssertFalse(ProfileCLICommand.list(json: false).needsRevisionRead)
        XCTAssertFalse(
            ProfileCLICommand.importPackage(path: "-", expectedRevision: nil, json: false)
                .needsRevisionRead
        )
    }

    // MARK: - Rendering

    func testListTextMarksTheActiveProfileAndPrintsADashForAMissingTimestamp() throws {
        let text = try ProfileCLI.render(.success(profiles: payload()), for: .list(json: false))
        let lines = text.split(separator: "\n").map(String.init)
        XCTAssertEqual(lines[0], "revision 7 · active personal-default · read-write")
        XCTAssertTrue(lines[1].hasPrefix("* personal-default"), lines[1])
        XCTAssertTrue(lines[1].hasSuffix("updated —"), lines[1])
        XCTAssertTrue(lines[2].hasPrefix("  team-sampleorg"), lines[2])
        XCTAssertTrue(lines[2].hasSuffix("updated 2026-12-10T09:00:00Z"), lines[2])
    }

    func testListJSONKeepsAMissingTimestampNull() throws {
        let json = try ProfileCLI.render(.success(profiles: payload()), for: .list(json: true))
        XCTAssertTrue(json.contains(#""updatedAt" : null"#), json)
        XCTAssertFalse(json.contains("1970"), json)
        XCTAssertFalse(json.contains("—"), "the dash is a text convention, not a JSON value")
        XCTAssertTrue(json.contains(#""updatedAt" : "2026-12-10T09:00:00Z""#), json)
    }

    func testReadOnlyPayloadSaysSo() throws {
        let text = try ProfileCLI.render(
            .success(profiles: payload(isReadOnly: true)),
            for: .list(json: false)
        )
        XCTAssertTrue(text.hasPrefix("revision 7 · active personal-default · read-only"), text)
    }

    /// A `use` that changed nothing and one that wrote a new active profile both exit 0, so the
    /// text is the only place the difference can be told.
    func testUseTextDistinguishesAlreadyActiveFromARealSwitch() throws {
        let unchanged = try ProfileCLI.render(
            .success(profiles: payload()),
            for: .use(profileID: "personal-default", expectedRevision: 7, json: false)
        )
        XCTAssertEqual(unchanged, "personal-default is already active (revision 7). Nothing written.")

        let switched = try ProfileCLI.render(
            .success(profiles: payload(revision: 8, active: "team-sampleorg")),
            for: .use(profileID: "team-sampleorg", expectedRevision: 7, json: false)
        )
        XCTAssertEqual(switched, "Now using team-sampleorg (revision 8).")
    }

    func testTeamPrintsTheAppsMarkdownUnchanged() throws {
        let markdown = "## Cards\nactive 4 · blocked unknown\n"
        let response = LocalAPIResponse.success(
            team: LocalAPITeamPayload(profileID: "team-sampleorg", revision: 12, markdown: markdown)
        )
        XCTAssertEqual(try ProfileCLI.render(response, for: .teamLoad(json: false)), markdown)
        let json = try ProfileCLI.render(response, for: .teamBottlenecks(json: true))
        XCTAssertTrue(json.contains(#""revision" : 12"#), json)
        XCTAssertTrue(json.contains(#""profileID" : "team-sampleorg""#), json)
    }

    /// The other half of the MCP exact-revision fix: the CLI parses `--revision` from text and sends
    /// it as a `UInt64`, and the JSON it prints must carry every digit. A revision is a 64-bit
    /// `FNV1a` hash, so `2^53 + 1` and `UInt64.max` are the values that a `Double`-backed consumer
    /// (the old MCP bug) would round; here nothing must be lost on either side of the CLI.
    func testRevisionsPastTwoToTheFiftyThirdSurviveParseRenderAndSend() throws {
        for revision: UInt64 in [9_007_199_254_740_993, UInt64.max] {
            let parsed = try ProfileCLI.parse(
                family: "profile",
                arguments: ["use", "team-sampleorg", "--revision", "\(revision)"]
            )
            XCTAssertEqual(
                ProfileCLI.request(for: parsed),
                LocalAPIRequest(command: .profileUse, profileID: "team-sampleorg", expectedRevision: revision),
                "the parsed pin keeps every digit"
            )

            let json = try ProfileCLI.render(.success(profiles: payload(revision: revision)), for: .list(json: true))
            let expected = "\"revision\" : \(revision)"
            XCTAssertTrue(
                json.contains(expected),
                "the exact revision must appear verbatim, not rounded: \(json)"
            )
        }
    }

    func testAMissingPayloadIsAProtocolErrorRatherThanEmptyOutput() {
        XCTAssertThrowsError(try ProfileCLI.render(.success(), for: .list(json: true))) { error in
            guard case SavedViewCLI.SavedViewCLIRenderError.missingPayload = error else {
                return XCTFail("Expected a missing-payload error, got \(error)")
            }
        }
    }

    // MARK: - Exit codes

    func testExitCodesSeparateWhatTheCallerCanFix() {
        XCTAssertEqual(ProfileCLI.exitCode(for: ProfileCLIError.usage("x")), .usage)
        XCTAssertEqual(
            ProfileCLI.exitCode(for: SavedViewCLI.SavedViewCLIRenderError.failed(code: "profile_not_found", message: "x")),
            .usage
        )
        XCTAssertEqual(
            ProfileCLI.exitCode(for: SavedViewCLI.SavedViewCLIRenderError.failed(code: "profile_invalid", message: "x")),
            .usage
        )
        XCTAssertEqual(
            ProfileCLI.exitCode(for: SavedViewCLI.SavedViewCLIRenderError.failed(code: "data_unavailable", message: "x")),
            .unavailable
        )
        XCTAssertEqual(
            ProfileCLI.exitCode(for: SavedViewCLI.SavedViewCLIRenderError.failed(code: "profile_read_only", message: "x")),
            .unavailable
        )
        XCTAssertEqual(
            ProfileCLI.exitCode(for: SavedViewCLI.SavedViewCLIRenderError.failed(code: "profile_revision_conflict", message: "x")),
            .protocolError
        )
    }

    // MARK: - Helpers

    private func payload(
        revision: UInt64 = 7,
        active: String = "personal-default",
        isReadOnly: Bool = false
    ) -> LocalAPIProfilesPayload {
        LocalAPIProfilesPayload(
            revision: revision,
            isReadOnly: isReadOnly,
            activeProfileID: active,
            profiles: [
                LocalAPIProfileSummary(
                    id: "personal-default",
                    name: "Personal",
                    kind: "personal",
                    pinnedViewIDs: ["builtin-all"],
                    memberCount: 0,
                    createdAt: nil,
                    updatedAt: nil
                ),
                LocalAPIProfileSummary(
                    id: "team-sampleorg",
                    name: "SampleOrg",
                    kind: "team",
                    pinnedViewIDs: [],
                    memberCount: 12,
                    createdAt: generatedAt,
                    updatedAt: generatedAt
                )
            ]
        )
    }
}
