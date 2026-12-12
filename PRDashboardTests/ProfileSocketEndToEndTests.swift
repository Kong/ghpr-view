import XCTest
@testable import PRDashboard

/// §5.4's visibility rule, over a real socket: a switch is visible to the very next read.
///
/// The transport is one request per connection by design — `LocalSocketClient.send` shuts the
/// write side down and reads one answer — so "the same connection" cannot be tested literally.
/// What is tested is the property that matters and that a cache would break: **the next request,
/// with no refresh and no `profile_id`, describes the profile that was just switched to**.
final class ProfileSocketEndToEndTests: XCTestCase {

    private var directory: URL!
    private var socketDirectory: URL!
    private var socketURL: URL!
    private var store: ProfileStore!
    private var server: LocalSocketServer!

    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    override func setUpWithError() throws {
        try super.setUpWithError()
        directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("profiles-socket-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        // A unix socket path is capped at ~104 bytes and `NSTemporaryDirectory()` alone is longer
        // than that here, so the socket gets its own short directory under /tmp.
        socketDirectory = URL(fileURLWithPath: "/tmp")
            .appendingPathComponent("ghprsock-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: socketDirectory, withIntermediateDirectories: true)
        socketURL = socketDirectory.appendingPathComponent("cli.sock")

        store = ProfileStore(directory: directory, clock: { self.now })
        try seed()
        server = makeServer()
        server.start()
        XCTAssertTrue(server.isListeningForTesting(), "the server must be listening before a client asks")
    }

    override func tearDownWithError() throws {
        server?.stop()
        server = nil
        try? FileManager.default.removeItem(at: directory)
        try? FileManager.default.removeItem(at: socketDirectory)
        directory = nil
        socketDirectory = nil
        try super.tearDownWithError()
    }

    private func seed() throws {
        var document = ProfilesDocument(
            activeProfileID: "personal-default",
            profiles: [
                Profile(
                    id: "personal-default",
                    name: "Personal",
                    kind: .personal,
                    views: [SavedViewDefinition(id: "personal-view", name: "Personal", kind: .search)]
                ),
                Profile(
                    id: "team-kong",
                    name: "Kong",
                    kind: .team,
                    views: [SavedViewDefinition(id: "team-view", name: "Team", kind: .search)],
                    teamContext: TeamContext(
                        memberSource: .manual,
                        members: [TeamMemberEntry(login: "alice")]
                    )
                )
            ]
        )
        document.activeProfileID = "personal-default"
        let base = store.snapshot()
        _ = try store.applyProfiles(document, expectedRevision: base.revision)
    }

    /// The two providers the app installs, wired the same way: the profile that answers a read is
    /// resolved first, then the Saved Views service answers from that profile's own view list.
    private func makeServer() -> LocalSocketServer {
        let store = store!
        return LocalSocketServer(
            socketPath: socketURL.path,
            snapshotProvider: { LocalSnapshotFactory.makeSnapshot(input: Self.emptyInput, now: self.now) },
            reviewImporter: { _, _, _ in throw CocoaError(.featureUnsupported) },
            savedViewsProvider: { request, command in
                switch ProfilesService.scopedViews(request, store: store) {
                case .refused(let refusal):
                    return refusal
                case .views(let views):
                    let service = SavedViewsService(
                        evaluate: {
                            SavedViewsBridge.evaluation(
                                views: views,
                                snapshot: nil,
                                incompleteSources: Set(SourceKind.allCases)
                            )
                        },
                        search: { _ in
                            .failure(.dataUnavailable(details: LocalAPIErrorDetails(
                                viewID: nil, repository: nil, milestone: nil, cachedAt: nil, stale: nil
                            )))
                        },
                        detail: { _ in nil }
                    )
                    return service.respond(to: request, command: command)
                }
            },
            profilesProvider: { request, command in
                ProfilesService.respond(
                    to: request, command: command, store: store,
                    prs: { [] },
                    now: self.now
                )
            },
            profileExists: { profileID in
                store.snapshot().document.profile(id: profileID) != nil
            }
        )
    }

    /// The snapshot side's input with no PRs: enough for the payload-shape assertions below.
    private static let emptyInput = LocalSnapshotInput(
        appVersion: "1.0",
        buildVersion: "1",
        bundleIdentifier: "com.example.prdashboard",
        authState: .empty,
        prList: .empty,
        rateLimitInfo: .empty,
        pinnedPRIdentifiers: [],
        minimumApprovalsForReadyToMerge: 1,
        refreshStatus: "idle",
        refreshError: nil
    )

    private func client() -> LocalSocketClient {
        LocalSocketClient(socketPath: socketURL.path)
    }

    /// `LocalSocketServer` answers on the main actor through a semaphore, so a request made *from*
    /// the main thread would wait for a turn that the wait itself prevents. The client therefore
    /// runs on another queue while this thread keeps the run loop turning — the same shape the app
    /// uses, where the main run loop is already alive.
    private func send(_ request: LocalAPIRequest) throws -> LocalAPIResponse {
        var outcome: Result<LocalAPIResponse, Error>?
        DispatchQueue.global().async {
            outcome = Result { try self.client().send(request) }
        }
        let deadline = Date().addingTimeInterval(10)
        while outcome == nil && Date() < deadline {
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.02))
        }
        guard let outcome else {
            throw LocalSocketClientError.unavailable("the server did not answer within 10s")
        }
        return try outcome.get()
    }

    private func viewIDs(_ response: LocalAPIResponse) throws -> [String] {
        let views = try XCTUnwrap(response.views, response.error?.message ?? "no views payload")
        return views.views.map(\.id)
    }

    private func revision() throws -> UInt64 {
        try XCTUnwrap(send(LocalAPIRequest(command: .profilesList)).profiles?.revision)
    }

    func testASwitchIsVisibleToTheNextReadWithoutNamingAProfile() throws {
        // Before: the active profile answers an unnamed read.
        XCTAssertEqual(try viewIDs(send(LocalAPIRequest(command: .viewsList))), ["personal-view"])

        // Switch A -> B with the revision the file actually holds, as the CLI does.
        let switched = try send(
            LocalAPIRequest(command: .profileUse, profileID: "team-kong", expectedRevision: try revision())
        )
        XCTAssertTrue(switched.ok, switched.error?.message ?? "")
        XCTAssertEqual(try XCTUnwrap(switched.profiles).activeProfileID, "team-kong")

        // Immediately after, with no profile_id and no refresh: B answers.
        XCTAssertEqual(try viewIDs(send(LocalAPIRequest(command: .viewsList))), ["team-view"])

        // And back again, so the rule is not "whichever profile was written last wins forever".
        let back = try send(
            LocalAPIRequest(command: .profileUse, profileID: "personal-default", expectedRevision: try revision())
        )
        XCTAssertTrue(back.ok, back.error?.message ?? "")
        XCTAssertEqual(try viewIDs(send(LocalAPIRequest(command: .viewsList))), ["personal-view"])
    }

    func testANamedReadAnswersFromThatProfileWithoutSwitching() throws {
        let response = try send(LocalAPIRequest(command: .viewsList, profileID: "team-kong"))
        XCTAssertEqual(try viewIDs(response), ["team-view"])

        // The active profile did not move: naming a profile is a read, not a switch.
        let listed = try send(LocalAPIRequest(command: .profilesList))
        XCTAssertEqual(try XCTUnwrap(listed.profiles).activeProfileID, "personal-default")
        XCTAssertEqual(try viewIDs(send(LocalAPIRequest(command: .viewsList))), ["personal-view"])
    }

    func testANamedReadOfAMissingProfileIsRefusedOverTheSocket() throws {
        let response = try send(LocalAPIRequest(command: .viewsList, profileID: "nope"))
        XCTAssertFalse(response.ok)
        XCTAssertEqual(response.error?.code, LocalAPIErrorCode.profileNotFound.rawValue)
    }

    /// The same rule for the two reads §5.2 names but the Saved Views path does not cover, over the
    /// real socket: an unknown id is refused, and a known id answers without moving the active
    /// profile or the file's revision.
    func testSnapshotAndPRCheckTheNamedProfileWithoutSwitchingOrWriting() throws {
        let before = try revision()

        for request in [
            LocalAPIRequest(command: .snapshot, profileID: "nope"),
            LocalAPIRequest(command: .pr, repository: "owner/repo", number: 1, profileID: "nope")
        ] {
            let refused = try send(request)
            XCTAssertFalse(refused.ok, "\(request.command)")
            XCTAssertEqual(refused.error?.code, LocalAPIErrorCode.profileNotFound.rawValue,
                           "\(request.command)")
        }

        let snapshot = try send(LocalAPIRequest(command: .snapshot, profileID: "team-kong"))
        XCTAssertTrue(snapshot.ok, snapshot.error?.message ?? "")
        let pr = try send(LocalAPIRequest(command: .pr, repository: "owner/repo", number: 1,
                                          profileID: "team-kong"))
        // No such PR in the empty pass: notFound is the answer, and it came from the payload, not
        // from the profile check.
        XCTAssertEqual(pr.error?.code, LocalAPIErrorCode.notFound.rawValue)

        // Reading under a name is a read: nothing moved, nothing was written.
        XCTAssertEqual(try revision(), before)
        XCTAssertEqual(try activeProfile(), "personal-default")
    }

    /// The CLI's own loop against the real server: a stale pin is refused once, retried once with
    /// the revision the refusal reported, and then succeeds.
    func testTheCLIRetryPathLandsOnTheSecondAttempt() throws {
        let current = try revision()
        let stale = current &+ 1
        let refused = try send(
            LocalAPIRequest(command: .profileUse, profileID: "team-kong", expectedRevision: stale)
        )
        XCTAssertFalse(refused.ok)
        XCTAssertEqual(refused.error?.code, LocalAPIErrorCode.profileRevisionConflict.rawValue)

        let retry = try XCTUnwrap(ProfileCLI.retryRevision(for: refused))
        XCTAssertEqual(retry, current)
        let second = try send(
            LocalAPIRequest(command: .profileUse, profileID: "team-kong", expectedRevision: retry)
        )
        XCTAssertTrue(second.ok, second.error?.message ?? "")
        XCTAssertEqual(try XCTUnwrap(second.profiles).activeProfileID, "team-kong")
    }

    // MARK: - The executor, not just the helper

    /// `GHPRCLI.run` also answers through the server's main actor, so it takes the same
    /// background-queue + run-loop treatment as `send`.
    private func runCLI(_ arguments: [String]) throws -> (code: Int32, stdout: String, stderr: String) {
        var outcome: (Int32, String, String)?
        DispatchQueue.global().async {
            var out = ""
            var err = ""
            let code = GHPRCLI.run(
                arguments: arguments + ["--socket", self.socketURL.path],
                environment: [:],
                stdout: { out += $0 + "\n" },
                stderr: { err += $0 + "\n" }
            )
            outcome = (code, out, err)
        }
        let deadline = Date().addingTimeInterval(10)
        while outcome == nil && Date() < deadline {
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.02))
        }
        let result = try XCTUnwrap(outcome, "the CLI did not finish within 10s")
        return (result.0, result.1, result.2)
    }

    private func activeProfile() throws -> String {
        try XCTUnwrap(send(LocalAPIRequest(command: .profilesList)).profiles?.activeProfileID)
    }

    /// The pinned form means "switch only if it is still revision N". A conflict is that answer,
    /// so the executor must report it — retrying with the revision the conflict reported would
    /// make the pin decorative. This is the path a helper-only test cannot see.
    func testAPinnedSwitchThatConflictsIsReportedAndNotRetried() throws {
        let current = try revision()
        let run = try runCLI(["profile", "use", "team-kong", "--revision", "\(current &+ 1)"])

        XCTAssertNotEqual(run.code, GHPRCLIExitCode.success.rawValue, run.stdout)
        XCTAssertEqual(try activeProfile(), "personal-default", "a pinned mismatch must not switch")
        XCTAssertEqual(try revision(), current, "and must not write either")
        XCTAssertTrue(
            run.stderr.contains("revision"),
            "the refusal has to name the revision it compared against: \(run.stderr)"
        )
    }

    /// Without a pin the executor reads first, then writes — and succeeds without the caller
    /// knowing any revision number.
    func testAnUnpinnedSwitchReadsThenWrites() throws {
        let run = try runCLI(["profile", "use", "team-kong"])

        XCTAssertEqual(run.code, GHPRCLIExitCode.success.rawValue, run.stderr)
        XCTAssertEqual(try activeProfile(), "team-kong")
        XCTAssertEqual(try viewIDs(send(LocalAPIRequest(command: .viewsList))), ["team-view"])
        XCTAssertTrue(run.stdout.contains("Now using team-kong"), run.stdout)
    }

    /// And the refusal the CLI must not retry: a write with no revision at all.
    func testAWriteWithoutARevisionIsRefusedOverTheSocket() throws {
        let response = try send(
            LocalAPIRequest(command: .profileUse, profileID: "team-kong")
        )
        XCTAssertFalse(response.ok)
        XCTAssertEqual(response.error?.code, LocalAPIErrorCode.invalidRequest.rawValue)
        XCTAssertNil(ProfileCLI.retryRevision(for: response))
    }
}
