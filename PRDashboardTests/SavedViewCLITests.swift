import XCTest
@testable import PRDashboard

/// Pure CLI tests: arguments in, command or usage error out; response in, text or a mapped
/// failure out. No socket is involved, which is the point of keeping these two steps apart.
final class SavedViewCLITests: XCTestCase {

    private func parse(_ subcommand: String, _ arguments: [String]) throws -> SavedViewCLICommand {
        try SavedViewCLI.parse(subcommand: subcommand, arguments: arguments)
    }

    private let generatedAt = ISO8601DateFormatter().date(from: "2026-12-09T02:00:00Z")!

    // MARK: - Parsing

    func testViewsListDefaultsAndKindFlag() throws {
        XCTAssertEqual(try parse("views", []), .viewsList(kind: nil, json: false))
        XCTAssertEqual(
            try parse("views", ["--kind", "milestone"]),
            .viewsList(kind: "milestone", json: false)
        )
        XCTAssertEqual(try parse("views", ["--json"]), .viewsList(kind: nil, json: true))
        XCTAssertEqual(try parse("views", ["list", "--json"]), .viewsList(kind: nil, json: true))
        XCTAssertThrowsError(try parse("views", ["unknown", "--json"]))
    }

    func testViewParsesEveryFlag() throws {
        let command = try parse("view", [
            "release-3-10", "--filter", "ci_failed,merge_conflict", "--filter", "blocked",
            "--group-by", "blocker", "--format", "md", "--limit", "25", "--refresh"
        ])
        XCTAssertEqual(
            command,
            .view(
                id: "release-3-10",
                filters: ["ci_failed,merge_conflict", "blocked"],
                groupBy: "blocker",
                format: .markdown,
                limit: 25,
                refresh: true
            )
        )
    }

    func testJsonAndFormatAreMutuallyExclusive() {
        XCTAssertThrowsError(try parse("view", ["v", "--json", "--format", "md"])) { error in
            XCTAssertEqual(error as? SavedViewCLIError, .usage("--json cannot be combined with --format md"))
        }
    }

    func testDigestOnlyAcceptsMarkdown() throws {
        XCTAssertEqual(
            try parse("digest", ["release-3-10", "--template", "standup", "--include-merged"]),
            .digest(id: "release-3-10", template: .standup, includeMerged: true, limit: nil)
        )
        XCTAssertNoThrow(try parse("digest", ["v", "--format", "md"]))
        XCTAssertThrowsError(try parse("digest", ["v", "--format", "json"]))
        XCTAssertThrowsError(try parse("digest", ["v", "--template", "weekly"]))
    }

    func testMilestoneAcceptsATrackedViewOrAnAdHocTarget() throws {
        XCTAssertEqual(
            try parse("milestone", ["release-3-10", "--risks-only"]),
            .milestone(target: "release-3-10", risksOnly: true, format: .table, limit: nil, refresh: false)
        )
        XCTAssertEqual(
            try parse("milestone", ["SampleOrg/sampleorg:3.10.0", "--refresh"]),
            .milestone(target: "SampleOrg/sampleorg:3.10.0", risksOnly: false, format: .table, limit: nil, refresh: true)
        )
    }

    func testQueryCarriesScopeAndLimit() throws {
        XCTAssertEqual(
            try parse("query", ["is:open label:security", "--live", "--limit", "30", "--json"]),
            .query(text: "is:open label:security", limit: 30, live: true, json: true)
        )
    }

    func testBadInputIsAUsageError() {
        let cases: [(String, [String])] = [
            ("view", []),
            ("view", ["v", "--limit", "0"]),
            ("view", ["v", "--limit", "many"]),
            ("view", ["v", "--group-by", "colour"]),
            ("view", ["v", "--format", "yaml"]),
            ("view", ["v", "--nope"]),
            ("milestone", []),
            ("digest", []),
            ("query", []),
            ("nonsense", [])
        ]
        for (subcommand, arguments) in cases {
            XCTAssertThrowsError(
                try SavedViewCLI.parse(subcommand: subcommand, arguments: arguments),
                "\(subcommand) \(arguments) should be a usage error"
            )
        }
    }

    // MARK: - Request mapping

    func testViewBecomesAViewQueryRequest() {
        let request = SavedViewCLI.request(for: try! parse("view", ["v", "--filter", "ci_failed", "--refresh"]))
        XCTAssertEqual(request.command, "view_query")
        XCTAssertEqual(request.viewID, "v")
        XCTAssertEqual(request.filters, ["ci_failed"])
        XCTAssertEqual(request.detailLevel, "compact")
        XCTAssertEqual(request.refresh, true)
        XCTAssertNil(request.scope, "the socket default applies")
    }

    func testAnAdHocMilestoneBecomesRepositoryAndTitle() {
        let request = SavedViewCLI.request(for: try! parse("milestone", ["SampleOrg/sampleorg:3.10.0"]))
        XCTAssertEqual(request.command, "milestone_summary")
        XCTAssertEqual(request.repository, "SampleOrg/sampleorg")
        XCTAssertEqual(request.milestone, "3.10.0")
        XCTAssertNil(request.viewID)
    }

    func testATrackedMilestoneStaysAViewLookup() {
        let request = SavedViewCLI.request(for: try! parse("milestone", ["release-3-10"]))
        XCTAssertEqual(request.viewID, "release-3-10")
        XCTAssertNil(request.repository)
    }

    func testQueryDefaultsToTheCacheAndLiveIsExplicit() throws {
        XCTAssertEqual(
            SavedViewCLI.request(for: try parse("query", ["is:open"])).scope,
            "cache_only"
        )
        XCTAssertEqual(
            SavedViewCLI.request(for: try parse("query", ["is:open", "--live"])).scope,
            "live_github"
        )
    }

    // MARK: - Rendering

    func testAViewTableShowsStageAndBlockingReasonsOnly() throws {
        let response = LocalAPIResponse.success(viewQuery: queryPayload())
        let text = try SavedViewCLI.render(response, for: try parse("view", ["v"]))
        XCTAssertTrue(text.contains("SampleOrg/sampleorg#1  blocked  ci_failed  Fix proxy cache race"), text)
        XCTAssertFalse(text.contains("awaiting_review"), text)
    }

    func testJsonOutputIsThePayloadItself() throws {
        let response = LocalAPIResponse.success(viewQuery: queryPayload())
        let text = try SavedViewCLI.render(response, for: try parse("view", ["v", "--json"]))
        XCTAssertTrue(text.contains("\"matchedCount\""), text)
        XCTAssertTrue(text.contains("\"stage\" : \"blocked\""), text)
    }

    func testDigestPrintsTheAppsMarkdownVerbatim() throws {
        // The app renders from filtered, untruncated data; the CLI must not recompute or reformat,
        // or the totals and merge times would disagree with what the app showed.
        let markdown = """
        ## My plate — Standup 2026-12-09

        ### Waiting on me (2)
        - [SampleOrg/sampleorg#1](https://github.com/SampleOrg/sampleorg/pull/1) Needs my review · @alice

        _Showing 2 of 7._
        """
        let response = LocalAPIResponse.success(
            digest: SavedViewAPIDigest(
                markdown: markdown,
                generatedAt: Date(timeIntervalSince1970: 0),
                template: "standup"
            )
        )
        XCTAssertEqual(
            try SavedViewCLI.render(response, for: try parse("digest", ["v", "--template", "standup"])),
            markdown
        )
        // And the request is the digest route, not a view query plus local rendering.
        let request = SavedViewCLI.request(for: try parse("digest", ["v", "--template", "standup"]))
        XCTAssertEqual(request.command, LocalAPICommand.viewDigest.rawValue)
        XCTAssertEqual(request.template, "standup")
    }

    func testMarkdownViewIsTheItemListNotAStandup() throws {
        let markdown = try SavedViewCLI.render(
            LocalAPIResponse.success(viewQuery: queryPayload()),
            for: try parse("view", ["v", "--format", "md"])
        )
        XCTAssertTrue(markdown.hasPrefix("## Mine"), markdown)
        XCTAssertTrue(markdown.contains("- [SampleOrg/sampleorg#1]"), markdown)
        // A standup would answer a question nobody asked here.
        XCTAssertFalse(markdown.contains("Standup"), markdown)
        XCTAssertFalse(markdown.contains("Waiting on"), markdown)
    }

    func testMarkdownViewKeepsThePreLimitTotalWhenTruncated() throws {
        var payload = queryPayload()
        payload = SavedViewAPIViewQuery(
            view: payload.view, generatedAt: payload.generatedAt, items: Array(payload.items.prefix(1)),
            viewTotalCount: 37, matchedCount: 37, truncated: true, incompleteSources: []
        )
        let markdown = try SavedViewCLI.render(
            LocalAPIResponse.success(viewQuery: payload),
            for: try parse("view", ["v", "--format", "md"])
        )
        XCTAssertTrue(markdown.contains("_Showing 1 of 37._"), markdown)
    }

    func testGroupByCollectsNonAdjacentRowsIntoOneSection() throws {
        let payload = SavedViewAPIViewQuery(
            view: queryPayload().view, generatedAt: generatedAt,
            items: [item(repo: "SampleOrg/a"), item(repo: "SampleOrg/b"), item(repo: "SampleOrg/a")],
            viewTotalCount: 3, matchedCount: 3, truncated: false, incompleteSources: []
        )
        let table = try SavedViewCLI.render(
            LocalAPIResponse.success(viewQuery: payload),
            for: try parse("view", ["v", "--group-by", "repo"])
        )
        XCTAssertEqual(table.components(separatedBy: "[SampleOrg/a]").count - 1, 1, table)
        XCTAssertEqual(table.components(separatedBy: "[SampleOrg/b]").count - 1, 1, table)
        let firstA = try XCTUnwrap(table.range(of: "[SampleOrg/a]"))
        let lastA = try XCTUnwrap(table.range(of: "[SampleOrg/a]", options: .backwards))
        let b = try XCTUnwrap(table.range(of: "[SampleOrg/b]"))
        XCTAssertTrue(lastA.lowerBound < b.lowerBound && firstA.lowerBound == lastA.lowerBound, table)
    }

    func testBlockerGroupingFollowsSeverityThenKindNotServerOrder() throws {
        let blockers = [
            SavedViewAPIBlocker(kind: "stale", isBlocking: true, severity: 30, count: nil, since: nil),
            SavedViewAPIBlocker(kind: "ci_failed", isBlocking: true, severity: 90, count: 1, since: nil)
        ]
        let reversed = Array(blockers.reversed())
        let payload = SavedViewAPIViewQuery(
            view: queryPayload().view, generatedAt: generatedAt,
            items: [item(blockers: blockers), item(number: 9, blockers: reversed)],
            viewTotalCount: 2, matchedCount: 2, truncated: false, incompleteSources: []
        )
        let table = try SavedViewCLI.render(
            LocalAPIResponse.success(viewQuery: payload),
            for: try parse("view", ["v", "--group-by", "blocker"])
        )
        XCTAssertTrue(table.contains("[ci_failed]"), table)
        XCTAssertFalse(table.contains("[stale]"), table)
        XCTAssertTrue(table.contains("ci_failed,stale"), table)
    }

    func testSearchSaysCacheOnlyFromScopeNotCompleteness() throws {
        func payload(scope: String, cacheComplete: Bool) -> SavedViewAPISearch {
            SavedViewAPISearch(
                generatedAt: generatedAt, matchedCount: 1, items: [item()],
                scope: scope, cacheComplete: cacheComplete, cachedAt: nil
            )
        }
        let cache = try SavedViewCLI.render(
            LocalAPIResponse.success(search: payload(scope: "cache_only", cacheComplete: true)),
            for: try parse("query", ["is:open"])
        )
        XCTAssertTrue(cache.contains("(cache only:"), cache)
        let live = try SavedViewCLI.render(
            LocalAPIResponse.success(search: payload(scope: "live", cacheComplete: false)),
            for: try parse("query", ["is:open", "--live"])
        )
        XCTAssertFalse(live.contains("(cache only:"), live)
    }

    func testDigestRequestRejectsAnUnknownTemplateAtTheProtocolLayer() {
        let request = LocalAPIRequest(command: .viewDigest, viewID: "v", template: "weekly")
        switch SavedViewAPIRequests.digest(from: request, surface: .socket) {
        case .success: XCTFail("an unknown template must be refused")
        case .failure(let failure): XCTAssertEqual(failure, .invalidRequest("Unknown template: weekly"))
        }
    }

    func testDigestWithoutARenderedPayloadIsAnError() throws {
        let response = LocalAPIResponse.success(viewQuery: queryPayload())
        XCTAssertThrowsError(
            try SavedViewCLI.render(response, for: try parse("digest", ["v"]))
        ) { error in
            XCTAssertEqual(error as? SavedViewCLI.SavedViewCLIRenderError, .missingPayload("digest"))
        }
    }

    func testASearchRendersItsCacheScope() throws {
        let response = LocalAPIResponse.success(search: SavedViewAPISearch(
            generatedAt: generatedAt,
            matchedCount: 1,
            items: [item()],
            scope: "cache_only",
            cacheComplete: false,
            cachedAt: generatedAt
        ))
        let text = try SavedViewCLI.render(response, for: try parse("query", ["is:open"]))
        XCTAssertTrue(text.contains("cache only: 1 matched in the local cache"), text)
    }

    func testAFailedResponseBecomesAnErrorWithAMappedExitCode() {
        let response = LocalAPIResponse.failure(code: .unsupportedCommand, message: "Unsupported command")
        XCTAssertThrowsError(try SavedViewCLI.render(response, for: try parse("views", []))) { error in
            XCTAssertEqual(SavedViewCLI.exitCode(for: error), .unavailable)
        }
        let usage = LocalAPIResponse.failure(code: .invalidFilter, message: "bad filter")
        XCTAssertThrowsError(try SavedViewCLI.render(usage, for: try parse("views", []))) { error in
            XCTAssertEqual(SavedViewCLI.exitCode(for: error), .usage)
        }
    }

    func testAMissingPayloadIsAProtocolError() {
        let response = LocalAPIResponse.success()
        XCTAssertThrowsError(try SavedViewCLI.render(response, for: try parse("views", []))) { error in
            XCTAssertEqual(SavedViewCLI.exitCode(for: error), .protocolError)
        }
    }

    // MARK: - Fixtures

    private func queryPayload() -> SavedViewAPIViewQuery {
        SavedViewAPIViewQuery(
            view: SavedViewAPISummary(
                id: "v", name: "Mine", kind: "search", scope: "personal",
                isPinned: false, isHidden: false, totalCount: 1, blockedCount: 1,
                readyCount: 0, lastSyncedAt: generatedAt
            ),
            generatedAt: generatedAt,
            items: [
                item(),
                SavedViewAPIItem(
                    repository: "SampleOrg/sampleorg", number: 2, title: "Needs my review", authorLogin: "bob",
                    url: URL(string: "https://github.com/SampleOrg/sampleorg/pull/2")!,
                    stage: "in_review", primaryActor: "me",
                    blockers: [SavedViewAPIBlocker(
                        kind: "awaiting_review", isBlocking: false, severity: 10, count: nil, since: nil
                    )],
                    updatedAt: generatedAt
                )
            ],
            viewTotalCount: 2,
            matchedCount: 2,
            truncated: false,
            incompleteSources: []
        )
    }

    // MARK: - §5.2: the profile travels with the command

    /// Every scoped command carries the profile the caller named, and carries nothing when they
    /// named none — the app decides what "no profile" means, the CLI does not guess.
    func testEveryScopedCommandCarriesTheProfileItWasGiven() throws {
        let commands: [(String, [String])] = [
            ("views", ["list"]),
            ("view", ["v"]),
            ("milestone", ["v"]),
            ("milestone", ["SampleOrg/sampleorg:3.10.0"]),
            ("digest", ["v"]),
            ("query", ["is:open"])
        ]
        for (subcommand, arguments) in commands {
            let command = try parse(subcommand, arguments)
            XCTAssertEqual(
                SavedViewCLI.request(for: command, profileID: "team-sampleorg").profileID,
                "team-sampleorg",
                "\(subcommand) \(arguments) lost the profile"
            )
            XCTAssertNil(
                SavedViewCLI.request(for: command).profileID,
                "\(subcommand) \(arguments) invented a profile"
            )
        }
    }

    /// `--profile` is pulled out before the subcommand parser sees it, so each parser keeps its own
    /// flag list and `--profile` is accepted everywhere rather than only where it was remembered.
    func testTheProfileOptionIsStrippedBeforeParsingAndTravelsOnTheRequest() throws {
        let extracted = try SavedViewCLI.extractProfileOption(
            from: ["v", "--filter", "ci_failed", "--profile", "team-sampleorg", "--refresh"]
        )

        XCTAssertEqual(extracted.profileID, "team-sampleorg")
        XCTAssertEqual(extracted.arguments, ["v", "--filter", "ci_failed", "--refresh"])

        let command = try parse("view", extracted.arguments)
        XCTAssertEqual(SavedViewCLI.request(for: command, profileID: extracted.profileID).profileID, "team-sampleorg")
    }

    func testTheProfileOptionAcceptsTheEqualsForm() throws {
        let extracted = try SavedViewCLI.extractProfileOption(from: ["--profile=work", "list"])
        XCTAssertEqual(extracted.profileID, "work")
        XCTAssertEqual(extracted.arguments, ["list"])
    }

    func testAProfileOptionWithoutAValueIsRefused() {
        XCTAssertThrowsError(try SavedViewCLI.extractProfileOption(from: ["list", "--profile"])) { error in
            XCTAssertEqual(error as? SavedViewCLIError, .usage("--profile requires a profile id."))
        }
        XCTAssertThrowsError(try SavedViewCLI.extractProfileOption(from: ["list", "--profile", "--json"]))
    }

    private func item(
        repo: String = "SampleOrg/sampleorg",
        number: Int = 1,
        blockers: [SavedViewAPIBlocker]? = nil
    ) -> SavedViewAPIItem {
        SavedViewAPIItem(
            repository: repo, number: number, title: "Fix proxy cache race", authorLogin: "alice",
            url: URL(string: "https://github.com/SampleOrg/sampleorg/pull/\(number)")!,
            stage: "blocked", primaryActor: "me",
            blockers: blockers ?? [
                SavedViewAPIBlocker(kind: "ci_failed", isBlocking: true, severity: 90, count: 2, since: nil),
                SavedViewAPIBlocker(kind: "awaiting_review", isBlocking: false, severity: 10, count: nil, since: nil)
            ],
            updatedAt: generatedAt
        )
    }

}
