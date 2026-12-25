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
    /// Every profile-family command the server answered, in order. A write that reads first and
    /// then writes once is a sequence here, not an inference.
    private var profileCommands: [String] = []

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
        profileCommands = []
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
                    id: "team-sampleorg",
                    name: "SampleOrg",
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
                case .views(let views, _, _):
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
                self.profileCommands.append(request.command)
                return ProfilesService.respond(
                    to: request, command: command, store: store,
                    prs: { ProfilesService.TeamOpsCollection(pullRequests: [], openSetComplete: true) },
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

    // MARK: - Round fixtures for the activation test

    @MainActor
    private func shownRows(_ context: SavedViewsAppContext) -> [Int]? {
        context.workspace.columns(for: "alpha")?.rows.map(\.ref.number)
    }

    private func evaluation(_ id: String, prs: [Int]) -> SavedViewEvaluation {
        SavedViewEvaluation(
            id: id,
            name: id.uppercased(),
            kind: "builtin",
            scope: "personal",
            isPinned: false,
            isHidden: false,
            lastSyncedAt: Date(timeIntervalSince1970: 1_700_000_500),
            prs: prs.map { number in
                SavedViewEvaluationPR(
                    repository: "sampleorg/sampleorg",
                    number: number,
                    title: "PR \(number)",
                    authorLogin: "alice",
                    url: URL(string: "https://github.com/sampleorg/sampleorg/pull/\(number)")!,
                    stageRaw: PRStage.inReview.rawValue,
                    actorRaw: NextActor.reviewer.rawValue,
                    blockers: [],
                    updatedAt: Date(timeIntervalSince1970: 1_700_000_000 + Double(number)),
                    mergedAt: nil
                )
            },
            membershipKnown: true,
            progress: nil,
            incompleteSources: []
        )
    }

    private func round(_ evaluations: [SavedViewEvaluation]) -> SavedViewsEvaluation {
        SavedViewsEvaluation(generatedAt: Date(timeIntervalSince1970: 1_700_001_000), views: evaluations)
    }

    func testASwitchIsVisibleToTheNextReadWithoutNamingAProfile() throws {
        // Before: the active profile answers an unnamed read.
        XCTAssertEqual(try viewIDs(send(LocalAPIRequest(command: .viewsList))), ["personal-view"])

        // Switch A -> B with the revision the file actually holds, as the CLI does.
        let switched = try send(
            LocalAPIRequest(command: .profileUse, profileID: "team-sampleorg", expectedRevision: try revision())
        )
        XCTAssertTrue(switched.ok, switched.error?.message ?? "")
        XCTAssertEqual(try XCTUnwrap(switched.profiles).activeProfileID, "team-sampleorg")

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
        let response = try send(LocalAPIRequest(command: .viewsList, profileID: "team-sampleorg"))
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

        let snapshot = try send(LocalAPIRequest(command: .snapshot, profileID: "team-sampleorg"))
        XCTAssertTrue(snapshot.ok, snapshot.error?.message ?? "")
        let pr = try send(LocalAPIRequest(command: .pr, repository: "owner/repo", number: 1,
                                          profileID: "team-sampleorg"))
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
            LocalAPIRequest(command: .profileUse, profileID: "team-sampleorg", expectedRevision: stale)
        )
        XCTAssertFalse(refused.ok)
        XCTAssertEqual(refused.error?.code, LocalAPIErrorCode.profileRevisionConflict.rawValue)

        let retry = try XCTUnwrap(ProfileCLI.retryRevision(for: refused))
        XCTAssertEqual(retry, current)
        let second = try send(
            LocalAPIRequest(command: .profileUse, profileID: "team-sampleorg", expectedRevision: retry)
        )
        XCTAssertTrue(second.ok, second.error?.message ?? "")
        XCTAssertEqual(try XCTUnwrap(second.profiles).activeProfileID, "team-sampleorg")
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
        let run = try runCLI(["profile", "use", "team-sampleorg", "--revision", "\(current &+ 1)"])

        XCTAssertNotEqual(run.code, GHPRCLIExitCode.success.rawValue, run.stdout)
        XCTAssertEqual(try activeProfile(), "personal-default", "a pinned mismatch must not switch")
        XCTAssertEqual(try revision(), current, "and must not write either")
        XCTAssertTrue(
            run.stderr.contains("revision"),
            "the refusal has to name the revision it compared against: \(run.stderr)"
        )
    }

    /// The default form of a write: no `--revision`. The executor reads once and then sends one
    /// guarded request — an unguarded create or edit first would be a request the service can only
    /// refuse, and the CLI would pay for two writes on every plain command.
    func testACLIWriteWithoutARevisionReadsOnceThenWritesOnce() throws {
        let created = try runCLI(["profile", "create", "--id", "side", "--name", "Side"])

        XCTAssertEqual(created.code, GHPRCLIExitCode.success.rawValue, created.stderr)
        XCTAssertEqual(profileCommands, ["profiles_list", "profile_create"])
        XCTAssertEqual(try activeProfile(), "personal-default", "creating never switches")
        XCTAssertNotNil(store.snapshot().document.profile(id: "side"))

        profileCommands = []
        let edited = try runCLI(["profile", "edit", "side", "--accent", "#0f0"])

        XCTAssertEqual(edited.code, GHPRCLIExitCode.success.rawValue, edited.stderr)
        XCTAssertEqual(profileCommands, ["profiles_list", "profile_update"])
        XCTAssertEqual(store.snapshot().document.profile(id: "side")?.accent, "#0f0")
        XCTAssertEqual(try activeProfile(), "personal-default", "editing never switches")
    }

    /// Without a pin the executor reads first, then writes — and succeeds without the caller
    /// knowing any revision number.
    func testAnUnpinnedSwitchReadsThenWrites() throws {
        let run = try runCLI(["profile", "use", "team-sampleorg"])

        XCTAssertEqual(run.code, GHPRCLIExitCode.success.rawValue, run.stderr)
        XCTAssertEqual(try activeProfile(), "team-sampleorg")
        XCTAssertEqual(try viewIDs(send(LocalAPIRequest(command: .viewsList))), ["team-view"])
        XCTAssertTrue(run.stdout.contains("Now using team-sampleorg"), run.stdout)
    }

    // MARK: - MCP → CLI: one exact revision across the language boundary

    /// `2^53 + 1` is the first integer a JSON number cannot hold, and every FNV1a revision above
    /// `2^53` is just as unreachable. The seed is nudged until the file's own hash clears it, so the
    /// test exercises a real revision of this store rather than a hand-written constant.
    private static let firstUnrepresentable: UInt64 = (1 << 53) + 1

    private func seedRevisionPastJSONNumbers() throws -> UInt64 {
        var attempt = 0
        while true {
            let current = try revision()
            if current >= Self.firstUnrepresentable { return current }
            var document = store.snapshot().document
            // Any change to the stored bytes moves the hash; the name is the cheapest one that
            // keeps every other field (and every other test's fixture) intact.
            document.profiles[0].name = "Personal \(attempt)"
            _ = try store.applyProfiles(document, expectedRevision: current)
            attempt += 1
            XCTAssertLessThan(attempt, 64, "the file hash never cleared 2^53 in 64 tries")
            if attempt >= 64 { return current }
        }
    }

    private var repositoryRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    /// The shipped MCP server. `mcp-ghpr/dist` is a build product: `make build-mcp`.
    private var mcpEntry: URL {
        repositoryRoot.appendingPathComponent("mcp-ghpr/dist/index.js")
    }

    /// The app is launched by Finder, so its PATH rarely holds `node`; look where a shell would.
    private var nodeExecutable: URL? {
        var candidates: [URL] = []
        let path = ProcessInfo.processInfo.environment["PATH"] ?? ""
        candidates += path.split(separator: ":").map {
            URL(fileURLWithPath: String($0)).appendingPathComponent("node")
        }
        candidates += [
            URL(fileURLWithPath: "/opt/homebrew/bin/node"),
            URL(fileURLWithPath: "/usr/local/bin/node"),
            URL(fileURLWithPath: NSHomeDirectory() + "/.volta/bin/node")
        ]
        let nvm = URL(fileURLWithPath: NSHomeDirectory() + "/.nvm/versions/node")
        if let versions = try? FileManager.default.contentsOfDirectory(at: nvm, includingPropertiesForKeys: nil) {
            candidates += versions.sorted { $0.path > $1.path }
                .map { $0.appendingPathComponent("bin/node") }
        }
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0.path) }
    }

    /// Runs one `list_profiles` call through the real MCP process and hands back its printed text.
    ///
    /// This is the language boundary the rounding bug lived on: the app writes a bare 64-bit JSON
    /// number, Node's `JSON.parse` rounds it, and whatever the tool prints is what a model would use
    /// for the next write. Nothing here stubs the parser or the socket.
    private func mcpListProfilesText(node: URL) throws -> String {
        let initialize = """
        {"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2024-11-05","capabilities":{},"clientInfo":{"name":"e2e","version":"0"}}}
        """
        let initialized = #"{"jsonrpc":"2.0","method":"notifications/initialized"}"#
        let call = #"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"list_profiles","arguments":{}}}"#
        let result = try runProcess(
            node,
            [mcpEntry.path],
            environment: [
                "GHPR_SOCKET_PATH": socketURL.path,
                "HOME": NSHomeDirectory(),
                "PATH": ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin"
            ],
            standardInput: [initialize, initialized, call].joined(separator: "\n") + "\n"
        )
        XCTAssertEqual(result.status, 0, result.stderr)
        let messages = result.stdout
            .split(separator: "\n")
            .compactMap { line -> [String: Any]? in
                guard let data = line.data(using: .utf8) else { return nil }
                return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            }
        let answer = try XCTUnwrap(
            messages.first { ($0["id"] as? Int) == 2 },
            "no answer to list_profiles; got \(result.stdout) \(result.stderr)"
        )
        let payload = try XCTUnwrap(answer["result"] as? [String: Any], "\(answer)")
        XCTAssertNil(payload["isError"], "\(answer)")
        let content = try XCTUnwrap(payload["content"] as? [[String: Any]])
        return try XCTUnwrap(content.first?["text"] as? String)
    }

    /// The child runs on a background queue while this thread keeps the run loop turning, because the
    /// socket server answers on the main actor (same reason `send` does).
    private func runProcess(
        _ executable: URL,
        _ arguments: [String],
        environment: [String: String],
        standardInput: String
    ) throws -> (status: Int32, stdout: String, stderr: String) {
        var result: (Int32, String, String)?
        DispatchQueue.global().async {
            let process = Process()
            process.executableURL = executable
            process.arguments = arguments
            process.environment = environment
            let out = Pipe(), err = Pipe(), input = Pipe()
            process.standardOutput = out
            process.standardError = err
            process.standardInput = input
            do {
                try process.run()
            } catch {
                result = (-1, "", "\(error)")
                return
            }
            input.fileHandleForWriting.write(Data(standardInput.utf8))
            input.fileHandleForWriting.closeFile()
            // Both pipes drain at once: reading one to EOF first deadlocks once the child fills the
            // other.
            let group = DispatchGroup()
            var stdout = Data(), stderr = Data()
            group.enter()
            DispatchQueue.global().async { stdout = out.fileHandleForReading.readDataToEndOfFile(); group.leave() }
            group.enter()
            DispatchQueue.global().async { stderr = err.fileHandleForReading.readDataToEndOfFile(); group.leave() }
            if group.wait(timeout: .now() + 60) != .success { process.terminate() }
            process.waitUntilExit()
            group.wait()
            result = (
                process.terminationStatus,
                String(decoding: stdout, as: UTF8.self),
                String(decoding: stderr, as: UTF8.self)
            )
        }
        let deadline = Date().addingTimeInterval(70)
        while result == nil && Date() < deadline {
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.02))
        }
        let finished = try XCTUnwrap(result, "the MCP process did not finish within 70s")
        return (finished.0, finished.1, finished.2)
    }

    /// The whole chain Jonathan asked for, with nothing stubbed on either side of the boundary: the
    /// revision the store really holds (> 2^53) → the real MCP process's `list_profiles` text → that
    /// exact string, verbatim, as `profile use --revision` → the write lands and moves the file.
    ///
    /// The CLI half runs `GHPRCLI.run` in-process rather than the `ghpr` binary: the `ghpr` scheme
    /// does not compile on this tree (its source phase omits `ProfileStore.swift`, `PRSnapshot.swift`
    /// and `TeamOpsAggregator.swift` while including `ProfilesService.swift`) — a pre-existing target
    /// membership defect, unrelated to this change. `GHPRCLI.run` is the same argument parser, the
    /// same request builder and the same socket client the binary calls.
    func testTheMCPPrintsARevisionTheCLIAcceptsByCAS() throws {
        let node = try XCTUnwrap(nodeExecutable, "node is not installed where a shell would find it")
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: mcpEntry.path),
            "the MCP server is not built at \(mcpEntry.path); run `make build-mcp`"
        )

        let exact = try seedRevisionPastJSONNumbers()
        XCTAssertGreaterThanOrEqual(exact, Self.firstUnrepresentable)
        // What `JSON.parse` alone would have produced: a proof that this test is not asserting a
        // value a plain number could already hold.
        let rounded = UInt64(Double(exact))
        XCTAssertNotEqual(rounded, exact, "the seeded revision must be one a JSON number cannot hold")

        let printed = try mcpListProfilesText(node: node)
        XCTAssertTrue(
            printed.contains("revision \(exact)"),
            "the MCP must print every digit, not \(rounded): \(printed)"
        )

        // The printed header is the only thing a model has to work with; take the digits back out of
        // it and hand them over exactly as printed.
        let digits = try XCTUnwrap(
            printed.split(separator: "\n").first
                .map { line -> String in
                    let parts = line.components(separatedBy: " · ")
                    return parts[0].replacingOccurrences(of: "revision ", with: "")
                },
            printed
        )
        XCTAssertEqual(digits, "\(exact)", "the header carries the exact revision: \(printed)")

        let run = try runCLI(["profile", "use", "team-sampleorg", "--revision", digits])
        XCTAssertEqual(run.code, GHPRCLIExitCode.success.rawValue, run.stderr)
        XCTAssertEqual(try activeProfile(), "team-sampleorg", "the CAS-switch landed")
        XCTAssertNotEqual(try revision(), exact, "and it really wrote: the file revision moved")
    }

    // MARK: - §3.3 over a real socket: A → B → A

    /// The process-internal path the other suites can only approximate: a real socket `profile_use`
    /// reaches the app's one activation entry, which moves the generation, so a round started
    /// under the first A and arriving after the return to A is dropped — and the B round that was
    /// already on screen is not.
    ///
    /// The order is deterministic on purpose. The late A round is not "probably later" because of a
    /// sleep: it is handed over after B's round has landed, carrying the ticket it was stamped with
    /// while the first A was active. Testing "the panel shows B" alone would pass on an
    /// implementation where A's round was never created, so A's round is first observed on screen
    /// and only then replayed late.
    @MainActor
    func testARealSocketSwitchToBAndBackDiscardsTheFirstAsLateRound() throws {
        // `AppDelegate` owns the production activation entry; its store is the process-wide
        // XCTest directory when running under tests, so seeding it here is what the app would read.
        let appDirectory = SavedViewsStore.defaultDirectory()
        let appStore = ProfileStore(directory: appDirectory)
        let previousFile = try? Data(contentsOf: appStore.fileURL)
        defer {
            if let previousFile {
                try? previousFile.write(to: appStore.fileURL)
            } else {
                try? FileManager.default.removeItem(at: appStore.fileURL)
            }
        }
        let document = ProfilesDocument(
            activeProfileID: "profile-a",
            profiles: [
                Profile(id: "profile-a", name: "A", kind: .personal,
                        views: [SavedViewDefinition(id: "alpha", name: "Alpha", kind: .search)]),
                Profile(id: "profile-b", name: "B", kind: .personal,
                        views: [SavedViewDefinition(id: "alpha", name: "Alpha", kind: .search)])
            ]
        )
        try appStore.applyProfiles(document, expectedRevision: appStore.snapshot().revision)

        let app = AppDelegate()
        // The production closure `AppDelegate` installs on the server, over the real activation
        // entry (not a stand-in for it).
        let server = LocalSocketServer(
            socketPath: socketURL.path,
            snapshotProvider: { LocalSnapshotFactory.makeSnapshot(input: Self.emptyInput, now: self.now) },
            reviewImporter: { _, _, _ in throw CocoaError(.featureUnsupported) },
            savedViewsProvider: { [weak app] request, command in
                guard let app else {
                    return .failure(code: .dataUnavailable, message: "No app in this test.")
                }
                return ProfilesService.respond(
                    to: request, command: command, store: app.profileStore, prs: { ProfilesService.TeamOpsCollection(pullRequests: [], openSetComplete: true) }, now: self.now,
                    onProfileSwitched: { _ in app.activateSavedViewsProfile() }
                )
            },
            profilesProvider: { [weak app] request, command in
                guard let app else { return .failure(code: .dataUnavailable, message: "No app.") }
                return ProfilesService.respond(
                    to: request, command: command, store: app.profileStore, prs: { ProfilesService.TeamOpsCollection(pullRequests: [], openSetComplete: true) }, now: self.now,
                    onProfileSwitched: { _ in app.activateSavedViewsProfile() }
                )
            },
            profileExists: { profileID in
                appStore.snapshot().document.profile(id: profileID) != nil
            }
        )
        self.server.stop()
        server.start()
        XCTAssertTrue(server.isListeningForTesting(), "the server must be listening")
        defer { server.stop() }

        let context = app.savedViewsContext
        // The context's store is the app's real `ProfileViewsStore`, so this reads `alpha` back from
        // `profiles.json` exactly as the panel does — no test-only assignment to the catalog.
        context.reloadViews()
        XCTAssertEqual(context.views.map(\.id), ["alpha"], "the catalog is read from the profile")
        XCTAssertTrue(app.activateSavedViewsProfile(refresh: false), "the first A is a real switch")
        XCTAssertEqual(app.profilePill.activeProfileID, "profile-a")
        let whileOnFirstA = context.currentRefreshTicket()

        // A's round exists and is on screen: the late replay below has something to be late.
        context.refresh(evaluation: round([evaluation("alpha", prs: [1])]))
        XCTAssertEqual(shownRows(context), [1])

        // A → B over the real socket.
        let toB = try send(LocalAPIRequest(
            command: .profileUse, profileID: "profile-b", expectedRevision: try revision()
        ))
        XCTAssertTrue(toB.ok, toB.error?.message ?? "")
        XCTAssertEqual(app.profilePill.activeProfileID, "profile-b", "the pill follows the socket switch")
        let whileOnB = context.currentRefreshTicket()
        context.refresh(evaluation: round([evaluation("alpha", prs: [2])]), ticket: whileOnB)
        XCTAssertEqual(shownRows(context), [2])

        // B → A: the generation moves again.
        let backToA = try send(LocalAPIRequest(
            command: .profileUse, profileID: "profile-a", expectedRevision: try revision()
        ))
        XCTAssertTrue(backToA.ok, backToA.error?.message ?? "")
        XCTAssertEqual(app.profilePill.activeProfileID, "profile-a", "and back")
        XCTAssertNotEqual(context.profileActivation.generation, whileOnFirstA.generation)
        XCTAssertNil(shownRows(context), "Returning to A clears B's rows before A refreshes")

        // The first A's round arrives now. Same profile id, older activation.
        context.refresh(evaluation: round([evaluation("alpha", prs: [9])]), ticket: whileOnFirstA)
        XCTAssertEqual(context.discardedRounds, 1, "exactly one, not at least one")
        XCTAssertNil(shownRows(context), "The discarded A round cannot repopulate the cleared rows")

        // And the gate is not "always discard": a round of the activation running now is accepted.
        context.refresh(evaluation: round([evaluation("alpha", prs: [3])]))
        XCTAssertEqual(shownRows(context), [3])
        XCTAssertEqual(context.discardedRounds, 1)
        XCTAssertEqual(context.profileActivation.activeProfileID, "profile-a")
    }

    /// And the refusal the CLI must not retry: a write with no revision at all.
    func testAWriteWithoutARevisionIsRefusedOverTheSocket() throws {
        let response = try send(
            LocalAPIRequest(command: .profileUse, profileID: "team-sampleorg")
        )
        XCTAssertFalse(response.ok)
        XCTAssertEqual(response.error?.code, LocalAPIErrorCode.invalidRequest.rawValue)
        XCTAssertNil(ProfileCLI.retryRevision(for: response))
    }

    // MARK: - §3.3 over a real socket, extended to Team Ops

    /// The same A → B → A rule as the rows test, driven through the same real socket, but for the
    /// Team Ops numbers Jonathan flagged: they used to be pushed *after* `refresh` returned, so a
    /// discarded round still moved them. Now they travel with the round. A real switch clears the
    /// previous profile's numbers at once; a late round from an over activation cannot bring them
    /// back; and a round of the activation running now still shows its own.
    @MainActor
    func testARealSocketSwitchToBAndBackDoesNotPublishAStaleTeamOpsRound() throws {
        let appDirectory = SavedViewsStore.defaultDirectory()
        let appStore = ProfileStore(directory: appDirectory)
        let previousFile = try? Data(contentsOf: appStore.fileURL)
        defer {
            if let previousFile {
                try? previousFile.write(to: appStore.fileURL)
            } else {
                try? FileManager.default.removeItem(at: appStore.fileURL)
            }
        }
        let document = ProfilesDocument(
            activeProfileID: "team-a",
            profiles: [
                Profile(id: "team-a", name: "A", kind: .team,
                        views: [SavedViewDefinition(id: "alpha", name: "Alpha", kind: .search)],
                        teamContext: TeamContext(memberSource: .manual,
                                                 members: [TeamMemberEntry(login: "alice")])),
                Profile(id: "team-b", name: "B", kind: .team,
                        views: [SavedViewDefinition(id: "alpha", name: "Alpha", kind: .search)],
                        teamContext: TeamContext(memberSource: .manual,
                                                 members: [TeamMemberEntry(login: "bob")]))
            ]
        )
        try appStore.applyProfiles(document, expectedRevision: appStore.snapshot().revision)

        let app = AppDelegate()
        let server = LocalSocketServer(
            socketPath: socketURL.path,
            snapshotProvider: { LocalSnapshotFactory.makeSnapshot(input: Self.emptyInput, now: self.now) },
            reviewImporter: { _, _, _ in throw CocoaError(.featureUnsupported) },
            savedViewsProvider: { [weak app] request, command in
                guard let app else {
                    return .failure(code: .dataUnavailable, message: "No app in this test.")
                }
                return ProfilesService.respond(
                    to: request, command: command, store: app.profileStore, prs: { ProfilesService.TeamOpsCollection(pullRequests: [], openSetComplete: true) }, now: self.now,
                    onProfileSwitched: { _ in app.activateSavedViewsProfile() }
                )
            },
            profilesProvider: { [weak app] request, command in
                guard let app else { return .failure(code: .dataUnavailable, message: "No app.") }
                return ProfilesService.respond(
                    to: request, command: command, store: app.profileStore, prs: { ProfilesService.TeamOpsCollection(pullRequests: [], openSetComplete: true) }, now: self.now,
                    onProfileSwitched: { _ in app.activateSavedViewsProfile() }
                )
            },
            profileExists: { profileID in
                appStore.snapshot().document.profile(id: profileID) != nil
            }
        )
        self.server.stop()
        server.start()
        XCTAssertTrue(server.isListeningForTesting(), "the server must be listening")
        defer { server.stop() }

        let context = app.savedViewsContext
        context.reloadViews()
        XCTAssertEqual(context.views.map(\.id), ["alpha"], "the catalog is read from the profile")
        XCTAssertTrue(app.activateSavedViewsProfile(refresh: false), "the first A is a real switch")
        XCTAssertEqual(app.profilePill.activeProfileID, "team-a")
        let whileOnFirstA = context.currentRefreshTicket()

        // A's round is on screen with Team Ops, stamped with that round's clock.
        let firstA = Date(timeIntervalSince1970: 1_700_000_001)
        context.refresh(evaluation: round([evaluation("alpha", prs: [1])]),
                        teamOps: teamOpsRound("team-a", asOf: firstA))
        XCTAssertTrue(context.workspace.hasTeamOps)
        XCTAssertEqual(context.workspace.teamOps(for: "alpha")?.asOf, firstA)

        // A → B over the real socket: the switch clears A's Team Ops at once.
        let toB = try send(LocalAPIRequest(
            command: .profileUse, profileID: "team-b", expectedRevision: try revision()
        ))
        XCTAssertTrue(toB.ok, toB.error?.message ?? "")
        XCTAssertEqual(app.profilePill.activeProfileID, "team-b", "the pill follows the socket switch")
        XCTAssertFalse(context.workspace.hasTeamOps,
                       "a real switch clears the previous profile's Team Ops until its own round lands")

        // B's round brings B's numbers.
        let whileOnB = context.currentRefreshTicket()
        let onB = Date(timeIntervalSince1970: 1_700_000_002)
        context.refresh(evaluation: round([evaluation("alpha", prs: [2])]),
                        ticket: whileOnB, teamOps: teamOpsRound("team-b", asOf: onB))
        XCTAssertEqual(context.workspace.teamOps(for: "alpha")?.asOf, onB)

        // B → A: the generation moves again, so A's numbers are cleared afresh.
        let backToA = try send(LocalAPIRequest(
            command: .profileUse, profileID: "team-a", expectedRevision: try revision()
        ))
        XCTAssertTrue(backToA.ok, backToA.error?.message ?? "")
        XCTAssertEqual(app.profilePill.activeProfileID, "team-a", "and back")
        XCTAssertNotEqual(context.profileActivation.generation, whileOnFirstA.generation)
        XCTAssertFalse(context.workspace.hasTeamOps, "the return to A starts with no Team Ops of its own")
        XCTAssertNil(shownRows(context), "Returning to A clears B's rows before A refreshes")

        // The first A's round arrives now, carrying Team Ops. Same profile id, older activation, so
        // both the rows and the Team Ops are dropped whole -- it cannot resurrect its numbers.
        let lateA = Date(timeIntervalSince1970: 1_700_000_009)
        context.refresh(evaluation: round([evaluation("alpha", prs: [9])]),
                        ticket: whileOnFirstA, teamOps: teamOpsRound("team-a", asOf: lateA))
        XCTAssertEqual(context.discardedRounds, 1, "exactly one, not at least one")
        XCTAssertNil(shownRows(context), "The discarded A round cannot repopulate the cleared rows")
        XCTAssertFalse(context.workspace.hasTeamOps,
                       "the discarded A round did not publish its Team Ops")
        XCTAssertNil(context.workspace.teamOps(for: "alpha"),
                     "and none of its numbers reached the window")

        // And the gate is not "always discard": a round of the activation running now is accepted
        // and brings its own Team Ops.
        let freshA = Date(timeIntervalSince1970: 1_700_000_003)
        context.refresh(evaluation: round([evaluation("alpha", prs: [3])]),
                        teamOps: teamOpsRound("team-a", asOf: freshA))
        XCTAssertEqual(shownRows(context), [3])
        XCTAssertTrue(context.workspace.hasTeamOps)
        XCTAssertEqual(context.workspace.teamOps(for: "alpha")?.asOf, freshA)
        XCTAssertEqual(context.discardedRounds, 1)
    }

    // MARK: - #83: profile apply and import --revision through the CLI and the real socket

    private func exportedPackageFile(from profileID: String) throws -> URL {
        let export = try runCLI(["profile", "export", profileID])
        XCTAssertEqual(export.code, GHPRCLIExitCode.success.rawValue, export.stderr)
        let path = directory.appendingPathComponent("\(profileID)-\(UUID().uuidString.prefix(6)).json")
        try Data(export.stdout.utf8).write(to: path)
        return path
    }

    /// The whole chain an agent runs: export → edit the package → dry run → write against the
    /// pinned revision → a stale pin is refused. The dry run writes nothing, the write lands all
    /// fields without switching, and the stale pin leaves the file and the revision alone.
    func testCLIApplyDryRunThenWriteThenAStalePinThroughTheRealSocket() throws {
        let current = try revision()
        let path = try exportedPackageFile(from: "team-sampleorg")
        var package = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(contentsOf: path)) as? [String: Any]
        )
        var profile = try XCTUnwrap(package["profile"] as? [String: Any])
        profile["name"] = "SampleOrg Platform"
        package["profile"] = profile
        try JSONSerialization.data(withJSONObject: package, options: [.sortedKeys]).write(to: path)

        let dry = try runCLI([
            "profile", "apply", path.path, "--id", "team-sampleorg",
            "--revision", "\(current)", "--dry-run"
        ])
        XCTAssertEqual(dry.code, GHPRCLIExitCode.success.rawValue, dry.stderr)
        XCTAssertTrue(dry.stdout.contains("Dry run: team-sampleorg is valid, would change"), dry.stdout)
        XCTAssertEqual(try revision(), current, "a dry run does not write")
        XCTAssertEqual(store.snapshot().document.profile(id: "team-sampleorg")?.name, "SampleOrg")

        let write = try runCLI([
            "profile", "apply", path.path, "--id", "team-sampleorg", "--revision", "\(current)"
        ])
        XCTAssertEqual(write.code, GHPRCLIExitCode.success.rawValue, write.stderr)
        XCTAssertTrue(write.stdout.contains("Applied team-sampleorg (revision "), write.stdout)
        let afterWrite = try revision()
        XCTAssertNotEqual(afterWrite, current)
        XCTAssertEqual(store.snapshot().document.profile(id: "team-sampleorg")?.name, "SampleOrg Platform")
        XCTAssertEqual(try activeProfile(), "personal-default", "apply never switches profiles")

        let unchanged = try runCLI([
            "profile", "apply", path.path, "--id", "team-sampleorg",
            "--revision", "\(afterWrite)", "--dry-run"
        ])
        XCTAssertEqual(unchanged.code, GHPRCLIExitCode.success.rawValue, unchanged.stderr)
        XCTAssertTrue(unchanged.stdout.contains("already matches"), unchanged.stdout)

        let stale = try runCLI([
            "profile", "apply", path.path, "--id", "team-sampleorg", "--revision", "\(current)"
        ])
        XCTAssertNotEqual(stale.code, GHPRCLIExitCode.success.rawValue)
        XCTAssertTrue(stale.stderr.contains("revision"), stale.stderr)
        XCTAssertEqual(try revision(), afterWrite, "a conflict writes nothing")
        XCTAssertEqual(store.snapshot().document.profile(id: "team-sampleorg")?.name, "SampleOrg Platform")
    }

    /// `profile import --revision N` is the existing append-only import pinned to the document the
    /// caller read. A stale pin is a conflict with no new profile, the file bytes are unchanged
    /// and no refresh callback fires; the same command with the current revision lands; omitting
    /// `--revision` keeps the old behaviour.
    func testCLIImportWithAStaleRevisionWritesNothingAndWithoutItKeepsTheOldBehaviour() throws {
        let current = try revision()
        let path = try exportedPackageFile(from: "team-sampleorg")
        let bytesBefore = try Data(contentsOf: store.fileURL)

        let stale = try runCLI(["profile", "import", path.path, "--revision", "\(current &+ 1)"])
        XCTAssertNotEqual(stale.code, GHPRCLIExitCode.success.rawValue)
        XCTAssertTrue(stale.stderr.contains("revision"), stale.stderr)
        XCTAssertEqual(try Data(contentsOf: store.fileURL), bytesBefore)
        XCTAssertEqual(store.snapshot().document.profiles.map(\.id), ["personal-default", "team-sampleorg"])

        let accepted = try runCLI(["profile", "import", path.path, "--revision", "\(current)"])
        XCTAssertEqual(accepted.code, GHPRCLIExitCode.success.rawValue, accepted.stderr)
        XCTAssertTrue(accepted.stdout.contains("Imported as team-sampleorg-imported"), accepted.stdout)
        XCTAssertEqual(
            store.snapshot().document.profiles.map(\.id),
            ["personal-default", "team-sampleorg", "team-sampleorg-imported"]
        )

        let unpinned = try runCLI(["profile", "import", path.path])
        XCTAssertEqual(unpinned.code, GHPRCLIExitCode.success.rawValue, unpinned.stderr)
        XCTAssertTrue(unpinned.stdout.contains("Imported as team-sampleorg-imported-3"), unpinned.stdout)
    }

    func testCLIProfileHelpAnswersWithoutTalkingToTheServer() throws {
        profileCommands = []
        let run = try runCLI(["profile", "--help"])
        XCTAssertEqual(run.code, GHPRCLIExitCode.success.rawValue, run.stderr)
        XCTAssertTrue(run.stdout.contains("ghpr profile apply <path|->"), run.stdout)
        XCTAssertEqual(run.stderr, "")
        XCTAssertEqual(profileCommands, [], "help never opens the socket")
    }

    private func teamOpsRound(
        _ profileID: String, asOf: Date, prs: [Int] = []
    ) -> SavedViewWorkspaceModel.TeamOpsRound {
        SavedViewWorkspaceModel.TeamOpsRound(
            profileID: profileID,
            teamContext: TeamContext(memberSource: .manual, members: [TeamMemberEntry(login: "alice")]),
            allPRs: prs.map { PRSnapshot(repo: "sampleorg/sampleorg", number: $0) },
            openSetComplete: true,
            rules: BlockerRules(),
            syncOutcome: .notAttempted,
            now: asOf,
            calendar: Calendar(identifier: .gregorian)
        )
    }
}
