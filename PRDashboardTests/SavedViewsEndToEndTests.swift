import XCTest
@testable import PRDashboard

/// End to end with the shipped binaries: one app socket, the compiled `ghpr` CLI and the compiled
/// `mcp-ghpr` process, all describing the same view.
///
/// These tests are skipped when a binary has not been built, so a unit-test run without them stays
/// green. Build them first:
///
///     make build-cli && make build-mcp
///
/// The data is injected: this proves the wiring and the agreement between surfaces, not GitHub.
final class SavedViewsEndToEndTests: XCTestCase {

    private let now = ISO8601DateFormatter().date(from: "2026-12-09T02:00:00Z")!

    // MARK: - Fixture data

    private func pr(_ number: Int, stage: String, blockers: [SavedViewAPIBlocker]) -> SavedViewEvaluationPR {
        SavedViewEvaluationPR(
            repository: "SampleOrg/sampleorg",
            number: number,
            title: "Fix \(number)",
            authorLogin: "alice",
            url: URL(string: "https://github.com/SampleOrg/sampleorg/pull/\(number)")!,
            stageRaw: stage,
            actorRaw: "me",
            blockers: blockers,
            updatedAt: now,
            mergedAt: nil
        )
    }

    private func evaluation() -> SavedViewsEvaluation {
        SavedViewsEvaluation(
            generatedAt: now,
            views: [
                SavedViewEvaluation(
                    id: "release-3-10", name: "Release 3.10", kind: "milestone", scope: "personal",
                    isPinned: false, isHidden: false, lastSyncedAt: now,
                    prs: [
                        pr(1, stage: "blocked", blockers: [SavedViewAPIBlocker(
                            kind: "ci_failed", isBlocking: true, severity: 90, count: 1, since: nil
                        )]),
                        pr(7, stage: "blocked", blockers: [SavedViewAPIBlocker(
                            kind: "changes_requested", isBlocking: true, severity: 80, count: 1, since: nil
                        )]),
                        pr(9, stage: "ready", blockers: [])
                    ],
                    membershipKnown: true,
                    progress: SavedViewMilestoneProgress(
                        repository: "SampleOrg/sampleorg", title: "3.10.0", dueOn: nil,
                        mergedCount: 17, openCount: 3, closedUnmergedCount: nil
                    ),
                    incompleteSources: ["ci", "reviewThreads"]
                )
            ]
        )
    }

    // MARK: - Binaries

    private var repositoryRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    private var cliBinary: URL {
        repositoryRoot.appendingPathComponent("build/DerivedData/Build/Products/Debug/ghpr")
    }

    private var mcpEntry: URL {
        repositoryRoot.appendingPathComponent("mcp-ghpr/dist/index.js")
    }

    /// End to end is opt-in: a plain unit run (`xcodebuild test`) must not need Node or a CLI
    /// build. The acceptance command (`scripts/e2e-saved-views.sh`) sets `GHPR_E2E=1` after
    /// building both, and then a missing binary fails instead of skipping — no silent no-evidence.
    private func requireBinaries() throws {
        // `xcodebuild` only forwards `TEST_RUNNER_`-prefixed variables into an app-hosted test.
        let environment = ProcessInfo.processInfo.environment
        guard environment["GHPR_E2E"] == "1" || environment["TEST_RUNNER_GHPR_E2E"] == "1" else {
            throw XCTSkip("end to end is opt-in: run scripts/e2e-saved-views.sh")
        }
        let missing = [
            FileManager.default.isExecutableFile(atPath: cliBinary.path) ? nil : "ghpr (make build-cli)",
            FileManager.default.fileExists(atPath: mcpEntry.path) ? nil : "mcp-ghpr (make build-mcp)"
        ].compactMap { $0 }
        if !missing.isEmpty {
            XCTFail(
                "the binaries this test compares are not built: \(missing.joined(separator: ", ")). " +
                "Run `make build-cli && make build-mcp`."
            )
        }
    }

    // MARK: - Running the binaries

    struct ProcessResult {
        let status: Int32
        let stdout: String
        let stderr: String
        /// The child outlived its budget and was killed: the outputs above are not an answer.
        let timedOut: Bool
    }

    private func runProcess(
        _ executable: URL,
        _ arguments: [String],
        environment: [String: String],
        standardInput: String? = nil
    ) -> ProcessResult {
        // The app answers on the main actor, so waiting for a child must not block it: the wait
        // runs on a background queue while the main thread pumps the run loop.
        var result = ProcessResult(
            status: -1, stdout: "", stderr: "process did not run", timedOut: true
        )
        let done = expectation(description: "child process")
        DispatchQueue.global().async {
            result = self.runProcessBlocking(
                executable, arguments, environment: environment, standardInput: standardInput
            )
            done.fulfill()
        }
        wait(for: [done], timeout: 60)
        // A timeout leaves the "did not run" result behind; every caller must see it as a failure.
        XCTAssertFalse(result.timedOut, "child process did not finish within 60s and was terminated")
        return result
    }

    private func runProcessBlocking(
        _ executable: URL,
        _ arguments: [String],
        environment: [String: String],
        standardInput: String? = nil
    ) -> ProcessResult {
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        process.environment = environment
        let out = Pipe()
        let err = Pipe()
        let input = Pipe()
        process.standardOutput = out
        process.standardError = err
        process.standardInput = input

        do {
            try process.run()
        } catch {
            XCTFail("could not start \(executable.lastPathComponent): \(error)")
            return ProcessResult(status: -1, stdout: "", stderr: "\(error)", timedOut: false)
        }
        if let standardInput {
            input.fileHandleForWriting.write(Data(standardInput.utf8))
        }
        input.fileHandleForWriting.closeFile()

        // Both pipes are drained at the same time: reading one to EOF before starting the other
        // deadlocks as soon as the child fills the pipe nobody is reading.
        let group = DispatchGroup()
        var stdout = Data()
        var stderr = Data()
        group.enter()
        DispatchQueue.global().async {
            stdout = out.fileHandleForReading.readDataToEndOfFile()
            group.leave()
        }
        group.enter()
        DispatchQueue.global().async {
            stderr = err.fileHandleForReading.readDataToEndOfFile()
            group.leave()
        }
        let finished = group.wait(timeout: .now() + 60) == .success
        if !finished {
            process.terminate()
        }
        process.waitUntilExit()
        if !finished {
            group.wait()
        }
        return ProcessResult(
            status: process.terminationStatus,
            stdout: String(decoding: stdout, as: UTF8.self),
            stderr: String(decoding: stderr, as: UTF8.self),
            timedOut: !finished
        )
    }

    private func runCLI(_ arguments: [String], socket: String) -> ProcessResult {
        runProcess(
            cliBinary,
            arguments,
            // The one variable both sides read; a second name would silently point elsewhere.
            environment: ["GHPR_SOCKET_PATH": socket, "HOME": NSHomeDirectory()]
        )
    }

    /// The app is launched by Finder, so its PATH rarely holds `node`. Look where a person's
    /// shell would, and skip the test rather than guessing an interpreter.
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

    /// A minimal MCP client over stdio: initialize, then one tool call, then exit.
    private func callMCPTool(_ tool: String, arguments: String, socket: String) throws -> String {
        let initialize = """
        {"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2024-11-05","capabilities":{},"clientInfo":{"name":"e2e","version":"0"}}}
        """
        let initialized = """
        {"jsonrpc":"2.0","method":"notifications/initialized"}
        """
        let call = """
        {"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"\(tool)","arguments":\(arguments)}}
        """
        let node = try XCTUnwrap(nodeExecutable, "node is not installed where a shell would find it")
        let process = runProcess(
            node,
            [mcpEntry.path],
            environment: [
                "GHPR_SOCKET_PATH": socket,
                "HOME": NSHomeDirectory(),
                // `node` is rarely in the app's PATH; borrow the one this test process was run with.
                "PATH": ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin:/usr/local/bin"
            ],
            standardInput: [initialize, initialized, call].joined(separator: "\n") + "\n"
        )
        XCTAssertEqual(process.status, 0, process.stderr)
        let stdout = process.stdout
        let stderr = process.stderr
        let messages = stdout
            .split(separator: "\n")
            .compactMap { line -> [String: Any]? in
                guard let data = line.data(using: .utf8) else { return nil }
                return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            }
        let answer = try XCTUnwrap(
            messages.first { ($0["id"] as? Int) == 2 },
            "no answer to the tool call; got \(stdout) \(stderr)"
        )
        let result = try XCTUnwrap(answer["result"] as? [String: Any], "\(answer)")
        XCTAssertNil(result["isError"], "\(answer)")
        let content = try XCTUnwrap(result["content"] as? [[String: Any]])
        return try XCTUnwrap(content.first?["text"] as? String)
    }

    // MARK: - One socket for every surface

    private func withServer(_ body: (String) throws -> Void) throws {
        let path = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("ghpr-e2e-\(UUID().uuidString.prefix(8)).sock")
            .path
        let evaluation = self.evaluation()
        let server = LocalSocketServer(
            socketPath: path,
            snapshotProvider: { fatalError("not used") },
            reviewImporter: { _, _, _ in throw CocoaError(.featureUnsupported) },
            savedViewsProvider: { request, command in
                SavedViewsService(
                    evaluate: { evaluation },
                    search: { _ in .failure(.dataUnavailable(details: LocalAPIErrorDetails(
                        viewID: nil, repository: nil, milestone: nil, cachedAt: nil, stale: nil
                    ))) },
                    detail: { _ in
                        SavedViewAPIDetailBuilder.detail(
                            checks: [SavedViewAPICheck(name: "unit", status: "failure", url: nil)],
                            threads: []
                        )
                    }
                ).respond(to: request, command: command)
            }
        )
        server.start()
        for _ in 0..<200 where !FileManager.default.fileExists(atPath: path) {
            usleep(10_000)
        }
        defer { server.stop() }
        XCTAssertTrue(FileManager.default.fileExists(atPath: path), "the socket never appeared at \(path)")
        try body(path)
    }

    /// A server that answers every Saved Views command the way a build older than this one would.
    private func withOldAppServer(_ body: (String) throws -> Void) throws {
        let path = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("ghpr-e2e-old-\(UUID().uuidString.prefix(8)).sock")
            .path
        let server = LocalSocketServer(
            socketPath: path,
            snapshotProvider: { fatalError("not used") },
            reviewImporter: { _, _, _ in throw CocoaError(.featureUnsupported) },
            savedViewsProvider: { _, _ in
                .failure(code: .unsupportedCommand, message: "Unsupported command: views_list")
            }
        )
        server.start()
        for _ in 0..<200 where !FileManager.default.fileExists(atPath: path) {
            usleep(10_000)
        }
        defer { server.stop() }
        XCTAssertTrue(FileManager.default.fileExists(atPath: path), "the socket never appeared at \(path)")
        try body(path)
    }

    // MARK: - The comparison

    func testTheCompiledCLIandMCPProcessDescribeTheSameView() throws {
        try requireBinaries()

        try withServer { socket in
            let list = runCLI(["views"], socket: socket)
            XCTAssertEqual(list.status, 0, list.stderr)
            XCTAssertTrue(list.stdout.contains("release-3-10"), list.stdout)

            let query = runCLI(["view", "release-3-10"], socket: socket)
            XCTAssertEqual(query.status, 0, query.stderr)
            XCTAssertTrue(query.stdout.contains("SampleOrg/sampleorg#1"), query.stdout)

            let digest = runCLI(["digest", "release-3-10"], socket: socket)
            XCTAssertEqual(digest.status, 0, digest.stderr)

            // The MCP process reads the same socket, and the app renders once: `ghpr` adds exactly
            // one trailing newline to the markdown, and nothing else may differ — trimming would
            // hide a change to the digest's own leading or trailing whitespace.
            let mcpDigest = try callMCPTool(
                "get_digest",
                arguments: #"{"view_id":"release-3-10","template":"release","include_merged":false}"#,
                socket: socket
            )
            XCTAssertEqual(
                digest.stdout,
                mcpDigest + "\n",
                "the CLI and the MCP process disagree about the same view"
            )

            let mcpQuery = try callMCPTool(
                "query_view",
                arguments: #"{"view_id":"release-3-10","limit":20}"#,
                socket: socket
            )
            XCTAssertTrue(mcpQuery.contains("SampleOrg/sampleorg#1"), mcpQuery)
            XCTAssertTrue(mcpQuery.contains("SampleOrg/sampleorg#7"), mcpQuery)
        }
    }

    func testATooOldAppAndAMissingAppGiveDifferentHints() throws {
        try requireBinaries()

        // Nothing listening: exit 2, and the hint says to start the app.
        let nobody = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("ghpr-e2e-nobody-\(UUID().uuidString.prefix(8)).sock")
            .path
        let missingApp = runCLI(["views"], socket: nobody)
        XCTAssertEqual(missingApp.status, 2, missingApp.stderr)
        XCTAssertTrue(missingApp.stderr.contains(nobody), missingApp.stderr)
        XCTAssertTrue(missingApp.stderr.localizedCaseInsensitiveContains("start the app"), missingApp.stderr)
        XCTAssertFalse(
            missingApp.stderr.localizedCaseInsensitiveContains("update the app"),
            "a missing app must not be reported as an outdated one: \(missingApp.stderr)"
        )

        // An app that predates these commands: also exit 2, but the hint says to update it.
        try withOldAppServer { socket in
            let oldApp = runCLI(["views"], socket: socket)
            XCTAssertEqual(oldApp.status, 2, oldApp.stderr)
            XCTAssertTrue(oldApp.stderr.localizedCaseInsensitiveContains("update the app"), oldApp.stderr)
            XCTAssertFalse(
                oldApp.stderr.localizedCaseInsensitiveContains("start the app"),
                "an outdated app must not be reported as a missing one: \(oldApp.stderr)"
            )
        }

        // And a current app that simply does not know the view: a usage problem, exit 1.
        try withServer { socket in
            let unknownView = runCLI(["digest", "no-such-view"], socket: socket)
            XCTAssertEqual(unknownView.status, 1, unknownView.stderr)
        }
    }
}
