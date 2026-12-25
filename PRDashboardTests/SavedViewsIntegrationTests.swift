import XCTest
@testable import PRDashboard

/// Integration wiring: one service behind the real socket, and the CLI talking to it.
/// The data is injected, so these tests exercise routing and rules rather than the GitHub client.
final class SavedViewsIntegrationTests: XCTestCase {

    private let now = ISO8601DateFormatter().date(from: "2026-12-09T02:00:00Z")!

    // MARK: - Fixtures

    private func pr(
        _ number: Int,
        repository: String = "SampleOrg/sampleorg",
        stage: String = "blocked",
        actor: String = "me",
        blockers: [SavedViewAPIBlocker] = [SavedViewAPIBlocker(
            kind: "ci_failed", isBlocking: true, severity: 90, count: 2, since: nil
        )],
        mergedAt: Date? = nil
    ) -> SavedViewEvaluationPR {
        SavedViewEvaluationPR(
            repository: repository,
            number: number,
            title: "Fix \(number)",
            authorLogin: "alice",
            url: URL(string: "https://github.com/\(repository)/pull/\(number)")!,
            stageRaw: stage,
            actorRaw: actor,
            blockers: blockers,
            updatedAt: now,
            mergedAt: mergedAt
        )
    }

    private func view(
        _ id: String = "v",
        name: String = "Mine",
        kind: String = "search",
        prs: [SavedViewEvaluationPR],
        progress: SavedViewMilestoneProgress? = nil,
        incomplete: [String] = [],
        membershipKnown: Bool = true
    ) -> SavedViewEvaluation {
        SavedViewEvaluation(
            id: id, name: name, kind: kind, scope: "personal",
            isPinned: false, isHidden: false, lastSyncedAt: now,
            prs: prs, membershipKnown: membershipKnown, progress: progress,
            incompleteSources: incomplete
        )
    }

    private func service(
        _ views: [SavedViewEvaluation],
        evaluations: Counter = Counter(),
        detailReads: Counter = Counter(),
        search: @escaping (SavedViewSearchInput) -> Result<SavedViewAPISearch, SavedViewAPIRequestFailure> = { _ in
            .failure(.dataUnavailable(details: LocalAPIErrorDetails(
                viewID: nil, repository: nil, milestone: nil, cachedAt: nil, stale: nil
            )))
        },
        detail: ((SavedViewPRTarget) -> SavedViewAPIPRDetail?)? = nil,
        refresh: (() -> Result<Void, SavedViewAPIRequestFailure>)? = nil
    ) -> SavedViewsService {
        SavedViewsService(
            evaluate: {
                evaluations.increment()
                return SavedViewsEvaluation(generatedAt: self.now, views: views)
            },
            search: search,
            detail: { target in
                detailReads.increment()
                // Default: an unread source, which is what the app can honestly say today.
                return detail?(target) ?? SavedViewAPIDetailBuilder.detail(
                    checks: [], threads: [], checksReadable: false, threadsReadable: false
                )
            },
            refresh: refresh
        )
    }

    final class Counter {
        private(set) var count = 0
        func increment() { count += 1 }
    }

    final class ReadLog {
        private(set) var values: [SavedViewPRTarget] = []
        func append(_ target: SavedViewPRTarget) { values.append(target) }
    }

    // MARK: - One evaluation per request

    func testAListAndADigestEachEvaluateExactlyOnce() {
        let counter = Counter()
        let subject = service([view(prs: [pr(1), pr(2)])], evaluations: counter)

        XCTAssertTrue(subject.respond(to: LocalAPIRequest(command: .viewQuery, viewID: "v"), command: .viewQuery).ok)
        XCTAssertEqual(counter.count, 1)

        let digest = subject.respond(
            to: LocalAPIRequest(command: .viewDigest, viewID: "v", template: "release"),
            command: .viewDigest
        )
        XCTAssertTrue(digest.ok)
        // Not once per view and not once per PR: the digest is one evaluation.
        XCTAssertEqual(counter.count, 2)
    }

    func testAListAndADigestTakenTogetherDescribeTheSamePRs() throws {
        let subject = service([view(prs: [pr(1), pr(2)])])
        let list = subject.respond(to: LocalAPIRequest(command: .viewQuery, viewID: "v"), command: .viewQuery)
        let digest = subject.respond(
            to: LocalAPIRequest(command: .viewDigest, viewID: "v", template: "release"),
            command: .viewDigest
        )
        XCTAssertEqual(list.viewQuery?.matchedCount, 2)
        let markdown = try XCTUnwrap(digest.digest?.markdown)
        XCTAssertTrue(markdown.contains("SampleOrg/sampleorg#1"), markdown)
        XCTAssertTrue(markdown.contains("SampleOrg/sampleorg#2"), markdown)
    }

    // MARK: - Counters and limits

    func testTheListKeepsTheViewTotalAndTheFilteredMatchedApart() {
        let subject = service([view(prs: [pr(1), pr(2), pr(3, stage: "ready", blockers: [])])])
        let response = subject.respond(
            to: LocalAPIRequest(command: .viewQuery, viewID: "v", filters: ["ci_failed"], limit: 1),
            command: .viewQuery
        )
        XCTAssertEqual(response.viewQuery?.viewTotalCount, 3)
        XCTAssertEqual(response.viewQuery?.matchedCount, 2)
        XCTAssertEqual(response.viewQuery?.items.count, 1)
        XCTAssertEqual(response.viewQuery?.truncated, true)
    }

    // MARK: - Detail reads only the named PR

    func testDetailComesFromTheNamedPRAndNoOther() throws {
        let reads = Counter()
        let asked = ReadLog()
        let subject = service(
            [view(prs: [pr(1), pr(7), pr(9)])],
            detailReads: reads,
            detail: { target in
                asked.append(target)
                return SavedViewAPIDetailBuilder.detail(
                    checks: [SavedViewAPICheck(name: "check-of-\(target.number)", status: "failure", url: nil)],
                    threads: target.number == 7
                        ? [SavedViewAPIThread(path: "a.swift", summary: "rename this", url: nil)]
                        : []
                )
            }
        )

        let response = subject.respond(
            to: LocalAPIRequest(
                command: .viewQuery, repository: "SampleOrg/sampleorg", number: 7,
                viewID: "v", detailLevel: "full", limit: 1
            ),
            command: .viewQuery
        )
        let items = try XCTUnwrap(response.viewQuery?.items)
        XCTAssertEqual(items.map(\.number), [7])
        let detail = try XCTUnwrap(items.first?.detail)
        XCTAssertEqual(detail.checks.items.map(\.name), ["check-of-7"])
        XCTAssertEqual(detail.threads.items.map(\.path), ["a.swift"])
        // The other two PRs were never read for detail.
        XCTAssertEqual(reads.count, 1)
        XCTAssertEqual(asked.values.map(\.number), [7])
    }

    func testAFilterThatExcludesTheTargetReadsNoDetailAtAll() {
        let reads = Counter()
        let subject = service(
            [view(prs: [pr(1), pr(3, stage: "ready", blockers: [])])],
            detailReads: reads,
            detail: { _ in
                SavedViewAPIDetailBuilder.detail(
                    checks: [SavedViewAPICheck(name: "should-not-be-read", status: "failure", url: nil)],
                    threads: []
                )
            }
        )
        // #3 exists in the view but the filter keeps only blocked PRs, so it is not in this answer.
        let response = subject.respond(
            to: LocalAPIRequest(
                command: .viewQuery, repository: "SampleOrg/sampleorg", number: 3,
                viewID: "v", filters: ["ci_failed"], detailLevel: "full", limit: 1
            ),
            command: .viewQuery
        )
        XCTAssertEqual(response.error?.code, "not_found")
        XCTAssertEqual(reads.count, 0, "detail was read for a PR the filters excluded")
    }

    func testAnUnreadableSourceReportsUnknownTotalsRatherThanZero() throws {
        let subject = service([view(prs: [pr(7)])])
        let response = subject.respond(
            to: LocalAPIRequest(
                command: .viewQuery, repository: "SampleOrg/sampleorg", number: 7,
                viewID: "v", detailLevel: "full", limit: 1
            ),
            command: .viewQuery
        )
        let detail = try XCTUnwrap(response.viewQuery?.items.first?.detail)
        // "no checks" and "we could not look" must not read the same.
        XCTAssertNil(detail.checks.total)
        XCTAssertNil(detail.checks.truncated)
        XCTAssertNil(detail.threads.total)
        XCTAssertEqual(detail.incompleteSources.sorted(), ["ci", "reviewThreads"])
    }

    func testAPRThatIsNotInTheViewIsNotFoundAndNeverTheFirstRow() {
        let subject = service([view(prs: [pr(1), pr(9)])])
        let response = subject.respond(
            to: LocalAPIRequest(
                command: .viewQuery, repository: "SampleOrg/sampleorg", number: 7,
                viewID: "v", detailLevel: "full", limit: 1
            ),
            command: .viewQuery
        )
        XCTAssertFalse(response.ok)
        XCTAssertEqual(response.error?.code, "not_found")
        XCTAssertEqual(response.error?.details?.number, 7)
        XCTAssertNil(response.viewQuery)
    }

    func testAnIncompleteCollectionReportsUnavailableRatherThanNotFound() {
        let subject = service([view(prs: [pr(1)], incomplete: ["ci", "reviewThreads"])])
        let response = subject.respond(
            to: LocalAPIRequest(
                command: .viewQuery, repository: "SampleOrg/sampleorg", number: 7,
                viewID: "v", detailLevel: "full", limit: 1
            ),
            command: .viewQuery
        )
        XCTAssertEqual(response.error?.code, "data_unavailable")
    }

    // MARK: - Unknown stays unknown

    func testUnknownStageAndTurnReachTheReaderUnchanged() throws {
        let subject = service([view(prs: [pr(1, stage: "unknown", actor: "unknown", blockers: [], mergedAt: nil)])])
        let list = subject.respond(to: LocalAPIRequest(command: .viewQuery, viewID: "v"), command: .viewQuery)
        XCTAssertEqual(list.viewQuery?.items.first?.stage, "unknown")
        XCTAssertEqual(list.viewQuery?.items.first?.primaryActor, "unknown")

        let digest = subject.respond(
            to: LocalAPIRequest(command: .viewDigest, viewID: "v", includeMerged: true, template: "standup"),
            command: .viewDigest
        )
        let markdown = try XCTUnwrap(digest.digest?.markdown)
        XCTAssertTrue(markdown.contains("stage unknown"), markdown)
        // No merge time means no "merged in the last 24h" claim.
        XCTAssertFalse(markdown.contains("Merged in the last 24h"), markdown)
        XCTAssertFalse(markdown.contains("Ready to merge"), markdown)
    }

    // MARK: - Milestone

    func testMilestoneCountersThatWereNotReadStayUnknown() throws {
        let progress = SavedViewMilestoneProgress(
            repository: "SampleOrg/sampleorg", title: "3.10.0", dueOn: nil,
            mergedCount: 17, openCount: nil, closedUnmergedCount: nil
        )
        let subject = service([view("m", name: "Release", kind: "milestone", prs: [pr(1)], progress: progress)])
        let response = subject.respond(
            to: LocalAPIRequest(command: .milestoneSummary, viewID: "m"),
            command: .milestoneSummary
        )
        let payload = try XCTUnwrap(response.milestone)
        XCTAssertEqual(payload.mergedCount, 17)
        XCTAssertNil(payload.openCount)
        XCTAssertEqual(payload.stageCounts["blocked"], 1)
    }

    func testTheMilestoneListHonoursTheLimitWithoutMovingTheNumbers() throws {
        let progress = SavedViewMilestoneProgress(
            repository: "SampleOrg/sampleorg", title: "3.10.0", dueOn: nil,
            mergedCount: 17, openCount: 3, closedUnmergedCount: nil
        )
        let subject = service([view(
            "m", name: "Release", kind: "milestone",
            prs: [pr(1), pr(2), pr(3)], progress: progress
        )])
        let response = subject.respond(
            to: LocalAPIRequest(command: .milestoneSummary, viewID: "m", limit: 1),
            command: .milestoneSummary
        )
        let payload = try XCTUnwrap(response.milestone)
        // The list is cut, the counts and risks above it are not.
        XCTAssertEqual(payload.blockingPrs.map(\.number), [1])
        XCTAssertEqual(payload.stageCounts["blocked"], 3)
        XCTAssertEqual(payload.risks.first?.count, 3)
        XCTAssertEqual(payload.mergedCount, 17)
    }

    func testAMilestoneViewWithoutCountersIsUnavailableNotZero() {
        let subject = service([view("m", name: "Release", kind: "milestone", prs: [pr(1)], progress: nil)])
        let response = subject.respond(
            to: LocalAPIRequest(command: .milestoneSummary, viewID: "m"),
            command: .milestoneSummary
        )
        XCTAssertEqual(response.error?.code, "data_unavailable")
        XCTAssertNil(response.milestone)
    }

    // MARK: - Membership this round cannot confirm

    func testAViewWhoseMembershipIsUnknownIsUnavailableButStillListed() {
        let subject = service([view("mine", name: "Mine", prs: [], membershipKnown: false)])

        let query = subject.respond(to: LocalAPIRequest(command: .viewQuery, viewID: "mine"), command: .viewQuery)
        XCTAssertEqual(query.error?.code, "data_unavailable")
        XCTAssertNil(query.viewQuery)

        // Listing the configuration is still possible; stating its statistics is not.
        let list = subject.respond(to: LocalAPIRequest(command: .viewsList), command: .viewsList)
        let summary = list.views?.views.first
        XCTAssertEqual(summary?.id, "mine")
        XCTAssertNil(summary?.totalCount)
        XCTAssertNil(summary?.blockedCount)
    }

    func testARefreshThisBuildCannotPerformIsUnavailable() {
        let subject = service([view(prs: [pr(1)])])
        let response = subject.respond(
            to: LocalAPIRequest(command: .viewQuery, viewID: "v", refresh: true),
            command: .viewQuery
        )
        XCTAssertEqual(response.error?.code, "data_unavailable")
        XCTAssertNil(response.viewQuery)
    }

    func testARefreshThatRunsIsNotReportedWhenItFails() {
        let subject = service(
            [view(prs: [pr(1)])],
            refresh: { .failure(.dataUnavailable(details: LocalAPIErrorDetails(
                viewID: nil, repository: nil, milestone: nil, cachedAt: nil, stale: nil
            ))) }
        )
        let response = subject.respond(
            to: LocalAPIRequest(command: .viewQuery, viewID: "v", refresh: true),
            command: .viewQuery
        )
        XCTAssertEqual(response.error?.code, "data_unavailable")
    }

    // MARK: - Search

    func testALiveSearchFailureIsReportedNotSilentlyServedFromCache() {
        let subject = service([view(prs: [])])
        let response = subject.respond(
            to: LocalAPIRequest(command: .prsSearch, query: "is:open", scope: "live_github"),
            command: .prsSearch
        )
        XCTAssertEqual(response.error?.code, "data_unavailable")
        XCTAssertNil(response.search)
    }

    // MARK: - Real socket

    private func makeServer(
        _ subject: SavedViewsService,
        at path: String
    ) -> LocalSocketServer {
        let server = LocalSocketServer(
            socketPath: path,
            snapshotProvider: { fatalError("snapshot is not used by these tests") },
            reviewImporter: { _, _, _ in throw CocoaError(.featureUnsupported) },
            savedViewsProvider: { request, command in subject.respond(to: request, command: command) }
        )
        return server
    }

    private func temporarySocketPath() -> String {
        URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("ghpr-integ-\(UUID().uuidString.prefix(8)).sock")
            .path
    }

    private func waitForSocket(at path: String) {
        for _ in 0..<200 {
            if FileManager.default.fileExists(atPath: path) { return }
            usleep(10_000)
        }
        XCTFail("The socket server never started at \(path)")
    }

    func testTheCommandsAnswerOverARealSocket() throws {
        let path = temporarySocketPath()
        let subject = service([view(name: "Mine", prs: [pr(1)])])
        let server = makeServer(subject, at: path)
        server.start()
        waitForSocket(at: path)
        defer { server.stop() }

        let response = try send(LocalAPIRequest(command: .viewQuery, viewID: "v"), to: path)
        XCTAssertTrue(response.ok, response.error?.message ?? "")
        XCTAssertEqual(response.viewQuery?.items.first?.number, 1)
    }

    func testACommandThisBuildDoesNotKnowIsUnsupportedOverTheSocket() throws {
        let path = temporarySocketPath()
        let server = makeServer(service([view(prs: [])]), at: path)
        server.start()
        waitForSocket(at: path)
        defer { server.stop() }

        let response = try send(LocalAPIRequest(command: "views_v9"), to: path)
        XCTAssertFalse(response.ok)
        XCTAssertEqual(response.error?.code, "unsupported_command")
    }

    // MARK: - CLI against a live socket

    /// The socket server answers on the main actor, so a test must not block it while waiting:
    /// the blocking part runs off-main and the main thread waits by pumping the run loop.
    private func send(_ request: LocalAPIRequest, to path: String) throws -> LocalAPIResponse {
        var result: Result<LocalAPIResponse, Error>?
        let done = expectation(description: "socket round trip")
        DispatchQueue.global().async {
            result = Result { try LocalSocketClient(socketPath: path).send(request) }
            done.fulfill()
        }
        wait(for: [done], timeout: 15)
        return try XCTUnwrap(result).get()
    }

    private func runCLI(_ arguments: [String], socket: String) -> (Int32, String, String) {
        var code: Int32 = -1
        var out = ""
        var err = ""
        let done = expectation(description: "cli run")
        DispatchQueue.global().async {
            code = GHPRCLI.run(
                arguments: arguments,
                // The app reads its own variable name; using another one silently pointed the CLI
                // at the developer's running app instead of the test socket.
                environment: [LocalSocketPath.environmentVariable: socket],
                stdout: { out += $0 + "\n" },
                stderr: { err += $0 + "\n" }
            )
            done.fulfill()
        }
        wait(for: [done], timeout: 20)
        return (code, out, err)
    }

    func testTheCLIListsViewsThroughTheSocket() {
        let path = temporarySocketPath()
        let server = makeServer(service([view(name: "Mine", prs: [pr(1)])]), at: path)
        server.start()
        waitForSocket(at: path)
        defer { server.stop() }

        let (code, out, err) = runCLI(["views"], socket: path)
        XCTAssertEqual(code, 0, err)
        XCTAssertTrue(out.contains("Mine"), out)
    }

    func testTheCLIParsesListAndUsesTheExplicitSocketOverride() {
        let path = temporarySocketPath()
        let server = makeServer(service([view(name: "Mine", prs: [pr(1)])]), at: path)
        server.start()
        waitForSocket(at: path)
        defer { server.stop() }
        let wrongPath = temporarySocketPath()
        for arguments in [["views", "list", "--json", "--socket", path],
                          ["--socket=\(path)", "views", "list", "--json"]] {
            let (code, out, err) = runCLI(arguments, socket: wrongPath)
            XCTAssertEqual(code, 0, err)
            XCTAssertTrue(out.contains("Mine"), out)
        }
        let (code, _, error) = runCLI(["views", "list", "--socket", "--json"], socket: wrongPath)
        XCTAssertEqual(code, GHPRCLIExitCode.usage.rawValue)
        XCTAssertTrue(error.contains("--socket requires a path."), error)
    }

    func testTheCLISaysCountsAreUnknownRatherThanPrintingZero() {
        let path = temporarySocketPath()
        let server = makeServer(
            service([view("mine", name: "Mine", prs: [], membershipKnown: false)]), at: path
        )
        server.start()
        waitForSocket(at: path)
        defer { server.stop() }

        let (code, out, err) = runCLI(["views"], socket: path)
        XCTAssertEqual(code, 0, err)
        XCTAssertTrue(out.contains("counts unknown"), out)
        XCTAssertFalse(out.contains("0 PRs"), out)
    }

    func testTheCLIReportsAnUnsupportedCommandWithExitCodeTwo() {
        let path = temporarySocketPath()
        // An app that predates these commands answers `unsupported_command`; the CLI must say so
        // and leave with the "unavailable" code rather than pretend the answer was empty.
        let server = LocalSocketServer(
            socketPath: path,
            snapshotProvider: { fatalError("not used") },
            reviewImporter: { _, _, _ in throw CocoaError(.featureUnsupported) },
            savedViewsProvider: { _, _ in
                .failure(code: .unsupportedCommand, message: "Unsupported command: views_list")
            }
        )
        server.start()
        waitForSocket(at: path)
        defer { server.stop() }

        let (code, out, err) = runCLI(["views"], socket: path)
        XCTAssertEqual(code, 2, out + err)
        XCTAssertTrue(err.contains("Unsupported command"), err)
    }

    func testTheCLIExitsOneForAMissingView() {
        let path = temporarySocketPath()
        let server = makeServer(service([view(prs: [])]), at: path)
        server.start()
        waitForSocket(at: path)
        defer { server.stop() }

        let (code, _, err) = runCLI(["digest", "nope"], socket: path)
        XCTAssertEqual(code, 1, err)
        XCTAssertTrue(err.contains("No view with id nope"), err)
    }

    func testTheCLIExitsTwoWhenNoAppIsListening() {
        let path = temporarySocketPath()
        let (code, _, err) = runCLI(["views"], socket: path)
        XCTAssertEqual(code, 2, err)
        XCTAssertFalse(err.isEmpty)
    }

    func testATooLargeLimitIsCutRatherThanRefused() throws {
        let request = try SavedViewMCPDispatch.request(
            tool: "query_view",
            arguments: ["view_id": .string("v"), "limit": .integer(100)]
        )
        XCTAssertEqual(request.limit, 50, "both MCP surfaces clamp at 50; neither rejects")

        let milestone = try SavedViewMCPDispatch.request(
            tool: "get_milestone_status",
            arguments: ["view_id": .string("m"), "limit": .integer(100)]
        )
        XCTAssertEqual(milestone.limit, 50)
    }

    func testAMilestoneMustBeNamedByViewOrByRepoAndTitle() {
        // The sentence is shared with the TypeScript side verbatim; changing it changes both.
        XCTAssertEqual(
            SavedViewMCPError.missingMilestoneTarget("get_milestone_status").errorDescription,
            "get_milestone_status requires 'view_id', or 'repo' with 'milestone_title'."
        )
        XCTAssertThrowsError(try SavedViewMCPDispatch.request(
            tool: "get_milestone_status", arguments: ["repo": .string("SampleOrg/sampleorg")]
        )) { error in
            XCTAssertEqual(error as? SavedViewMCPError, .missingMilestoneTarget("get_milestone_status"))
        }
    }

    func testTheMilestoneSchemaDeclaresTheLimitItsDispatchAccepts() throws {
        let definition = try XCTUnwrap(SavedViewMCPTools.definition(named: "get_milestone_status"))
        XCTAssertNotNil(definition.inputSchema.properties["limit"])
        XCTAssertNotNil(definition.inputSchema.properties["repo"])
        XCTAssertNotNil(definition.inputSchema.properties["milestone_title"])
        XCTAssertNotNil(definition.inputSchema.properties["include_merged"])
    }

    func testTheSocketOverrideAcceptsBothSpellings() throws {
        XCTAssertEqual(LocalSocketPath.environmentVariable, "GHPR_SOCKET_PATH")
        let omitted = try SavedViewCLI.extractSocketOption(from: ["--json"])
        XCTAssertNil(omitted.path)
        XCTAssertEqual(omitted.arguments, ["--json"])
        let explicit = try SavedViewCLI.extractSocketOption(from: ["--socket", "/tmp/x.sock", "--socket=/tmp/y.sock"])
        XCTAssertEqual(explicit.path, "/tmp/y.sock", "the last socket option wins")
        XCTAssertTrue(explicit.arguments.isEmpty)
    }
}
