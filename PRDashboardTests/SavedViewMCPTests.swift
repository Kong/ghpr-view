import XCTest
@testable import PRDashboard

/// The MCP surface is a contract too: tool names, snake_case parameters, caps that keep one call
/// from eating a context window. Nothing here starts a server.
final class SavedViewMCPTests: XCTestCase {

    private func encode<T: Encodable>(_ value: T) throws -> String {
        String(decoding: try LocalAPIJSON.encode(value, prettyPrinted: true), as: UTF8.self)
    }

    func testEveryToolHasASchemaWithSnakeCaseParameters() throws {
        let expected: [String: [String]] = [
            "list_views": ["kind"],
            "query_view": ["view_id", "filters", "limit"],
            "get_milestone_status": ["view_id", "repo", "milestone_title", "include_merged", "limit"],
            "search_prs": ["query", "scope", "limit"],
            "get_pr_blockers": ["view_id", "repository", "number"],
            "get_digest": ["view_id", "template", "include_merged", "limit"]
        ]
        XCTAssertEqual(SavedViewMCPTools.definitions.count, expected.count)
        for definition in SavedViewMCPTools.definitions {
            let names = Set(definition.inputSchema.properties.keys)
            XCTAssertEqual(names, Set(expected[definition.name] ?? []), definition.name)
            // camelCase on the MCP surface would be a protocol mistake: parameters are snake_case.
            for name in names {
                XCTAssertFalse(name.contains(where: { $0.isUppercase }), "\(definition.name).\(name)")
            }
        }
    }

    func testSchemasEncodeAsJSONSchemaObjectsWithEnumsAndDefaults() throws {
        let query = try encode(try XCTUnwrap(SavedViewMCPTools.definition(named: "query_view")))
        XCTAssertTrue(query.contains(#""filters" : {"#), query)
        XCTAssertFalse(query.contains("detail_level"), "a list tool must not advertise heavy detail")
        // Enums still encode as `enum` arrays — checked on the tool that has one.
        XCTAssertTrue(try encode(try XCTUnwrap(SavedViewMCPTools.definition(named: "get_digest"))).contains(#""enum" : ["#))
        XCTAssertTrue(query.contains(#""default" : 20"#), query)
        XCTAssertEqual(try XCTUnwrap(SavedViewMCPTools.definition(named: "query_view")).inputSchema.required, ["view_id"])
        // Properties must be an object keyed by name, never an array of pair objects.
        XCTAssertFalse(query.contains(#""properties" : ["#), query)
    }

    func testTheDigestIsAToolNotOnlyAResource() throws {
        let digest = try XCTUnwrap(SavedViewMCPTools.definition(named: "get_digest"))
        XCTAssertEqual(digest.inputSchema.required, ["view_id", "template"])
        XCTAssertEqual(
            digest.inputSchema.properties["template"]?.enumValues,
            SavedViewSummaryTemplate.allCases.map(\.rawValue)
        )
        XCTAssertTrue(SavedViewMCPTools.resourceTemplates.contains("ghpr://milestones/{id}/digest"))
    }

    func testTheDetailToolIsTheOnlyOneWithHeavyFields() throws {
        // Compact items carry reasons, not check names or thread bodies.
        let item = SavedViewAPIItem(
            repository: "SampleOrg/sampleorg", number: 1, title: "Fix", authorLogin: "alice",
            url: URL(string: "https://github.com/SampleOrg/sampleorg/pull/1")!,
            stage: "blocked", primaryActor: "me",
            blockers: [SavedViewAPIBlocker(kind: "ci_failed", isBlocking: true, severity: 90, count: 2, since: nil)],
            updatedAt: Date(timeIntervalSince1970: 0)
        )
        let json = try encode(item)
        XCTAssertFalse(json.contains("checks"), json)
        XCTAssertFalse(json.contains("threads"), json)
        XCTAssertFalse(json.contains("localNote"), json)
    }

    func testChecksAreCappedAndTheTotalSurvives() {
        let checks = (1...60).map { SavedViewMCPCheck(name: "check-\($0)", status: "failure", url: nil) }
        let capped = SavedViewMCPProjection.checks(checks)
        XCTAssertEqual(capped.checks.count, 20)
        XCTAssertEqual(capped.total, 60)
        XCTAssertEqual(capped.truncated, true)
        XCTAssertFalse(capped.checks.contains { $0.name == "check-21" })
    }

    func testThreadsAreCappedAndSummariesTrimmed() {
        let long = String(repeating: "word ", count: 100)
        let threads = (1...15).map { SavedViewMCPThread(path: "f\($0).swift", summary: long, url: nil) }
        let capped = SavedViewMCPProjection.threads(threads)
        XCTAssertEqual(capped.threads.count, 10)
        XCTAssertEqual(capped.total, 15)
        XCTAssertEqual(capped.truncated, true)
        XCTAssertTrue(capped.threads.allSatisfy { $0.summary.count <= 200 })
        XCTAssertTrue(capped.threads.allSatisfy { $0.summary.hasSuffix("…") })
    }

    func testAThreadSummaryThatFitsIsLeftAlone() {
        let short = SavedViewMCPThread(path: "a.swift", summary: "please rename this", url: nil)
        XCTAssertEqual(SavedViewMCPProjection.threads([short]).threads.first?.summary, "please rename this")
        XCTAssertEqual(SavedViewMCPProjection.threads([short]).truncated, false)
    }

    func testLimitsAlreadyMatchTheSurfaceRules() throws {
        XCTAssertEqual(SavedViewAPISurface.mcp.defaultLimit, 20)
        XCTAssertEqual(SavedViewAPISurface.mcp.maximumLimit, 50)
        let query = try XCTUnwrap(SavedViewMCPTools.definition(named: "query_view"))
        XCTAssertEqual(query.inputSchema.properties["limit"]?.defaultValue, 20)
    }

    // MARK: - Executable contract

    private func call(_ tool: String, _ arguments: [String: MCPArgument]) throws -> LocalAPIRequest {
        try SavedViewMCPDispatch.request(tool: tool, arguments: arguments)
    }

    func testEveryToolDispatchesToItsDocumentedRoute() throws {
        XCTAssertEqual(try call("list_views", [:]).command, "views_list")
        XCTAssertEqual(try call("query_view", ["view_id": .string("v")]).command, "view_query")
        XCTAssertEqual(
            try call("get_milestone_status", ["view_id": .string("v")]).command,
            "milestone_summary"
        )
        XCTAssertEqual(try call("search_prs", ["query": .string("is:open")]).command, "prs_search")
        // The detail tool is the same command, scoped to one PR, so its rules are the view's.
        let blockers = try call("get_pr_blockers", [
            "view_id": .string("v"), "repository": .string("SampleOrg/sampleorg"), "number": .integer(7)
        ])
        XCTAssertEqual(blockers.command, "view_query")
        XCTAssertEqual(blockers.detailLevel, "full")
        XCTAssertEqual(blockers.limit, 1)
        XCTAssertEqual(blockers.number, 7)
        XCTAssertEqual(try call("get_digest", ["view_id": .string("v"), "template": .string("standup")]).command, "view_digest")
    }

    func testEveryToolInTheSchemaCanBeDispatched() throws {
        // Drift guard: a tool that exists in the schema but not in the routes is a document that
        // cannot be executed, which is exactly what a contract cannot afford.
        for definition in SavedViewMCPTools.definitions {
            XCTAssertNotNil(SavedViewMCPTools.routes[definition.name], definition.name)
        }
        XCTAssertEqual(SavedViewMCPTools.routes.count, SavedViewMCPTools.definitions.count)
    }

    func testSearchScopeIsOptionalAndDefaultsToCache() throws {
        let request = try call("search_prs", ["query": .string("is:open")])
        XCTAssertEqual(request.scope, "cache_only")
        XCTAssertEqual(request.limit, SavedViewAPISurface.mcp.defaultLimit)
        XCTAssertFalse(
            SavedViewMCPTools.definition(named: "search_prs")!.inputSchema.required.contains("scope"),
            "a documented default must not also be required"
        )
    }

    func testMissingAndUnknownArgumentsAreRefusedByName() {
        XCTAssertThrowsError(try call("query_view", [:])) { error in
            XCTAssertEqual(error as? SavedViewMCPError, .missingArgument(tool: "query_view", argument: "view_id"))
        }
        XCTAssertThrowsError(try call("nope", [:])) { error in
            XCTAssertEqual(error as? SavedViewMCPError, .unknownTool("nope"))
        }
        XCTAssertThrowsError(try call("get_digest", ["view_id": .string("v"), "template": .string("weekly")]))
        XCTAssertThrowsError(try call("search_prs", ["query": .string("x"), "scope": .string("cloud")]))
        XCTAssertThrowsError(try call("query_view", ["view_id": .string("v"), "limit": .integer(0)]))
    }

    func testLimitsAreClampedToTheSurfaceMaximum() throws {
        let request = try call("query_view", ["view_id": .string("v"), "limit": .integer(500)])
        XCTAssertEqual(request.limit, SavedViewAPISurface.mcp.maximumLimit)
    }

    func testASingleCallGoesThroughTheHandlerAndComesBackCapped() {
        let checks = (1...60).map {
            SavedViewAPICheck(name: "check-\($0)", status: "failure", url: nil)
        }
        let threads = (1...15).map {
            SavedViewAPIThread(path: "f\($0).swift", summary: String(repeating: "why ", count: 120), url: nil)
        }
        let request = try! call("get_pr_blockers", [
            "view_id": .string("v"), "repository": .string("SampleOrg/sampleorg"), "number": .integer(7)
        ])
        let response = LocalAPIHandler.response(
            for: request,
            snapshotProvider: { fatalError("not used") },
            savedViewsProvider: { _, command in
                XCTAssertEqual(command, .viewQuery)
                return .success(viewQuery: SavedViewAPIViewQuery(
                    view: nil,
                    generatedAt: Date(timeIntervalSince1970: 0),
                    items: [SavedViewAPIItem(
                        repository: "SampleOrg/sampleorg", number: 7, title: "Fix", authorLogin: "alice",
                        url: URL(string: "https://github.com/SampleOrg/sampleorg/pull/7")!,
                        stage: "blocked", primaryActor: "me", blockers: [], updatedAt: Date(timeIntervalSince1970: 0),
                        detail: SavedViewAPIPRDetail(
                            checks: SavedViewAPICheckPage(items: checks, total: 60, truncated: true),
                            threads: SavedViewAPIThreadPage(items: threads, total: 15, truncated: true),
                            incompleteSources: []
                        )
                    )],
                    viewTotalCount: 1, matchedCount: 1, truncated: false, incompleteSources: []
                ))
            }
        )
        let detail = try! XCTUnwrap(response.viewQuery?.items.first?.detail)
        let cappedChecks = SavedViewMCPProjection.checks(from: detail.checks)
        let cappedThreads = SavedViewMCPProjection.threads(from: detail.threads)
        XCTAssertEqual(cappedChecks.checks.count, 20)
        XCTAssertEqual(cappedChecks.total, 60)
        XCTAssertEqual(cappedChecks.truncated, true)
        XCTAssertEqual(cappedThreads.threads.count, 10)
        XCTAssertEqual(cappedThreads.total, 15)
        XCTAssertEqual(cappedThreads.truncated, true)
        // 200 counts the ellipsis, so a trimmed summary never exceeds the budget it advertises.
        for thread in cappedThreads.threads {
            XCTAssertLessThanOrEqual(thread.summary.count, 200)
            XCTAssertTrue(thread.summary.hasSuffix("…"))
        }
    }

    // MARK: - Limits on every list path

    private func minimalArguments(for tool: String) -> [String: MCPArgument] {
        switch tool {
        case "list_views": return [:]
        case "query_view": return ["view_id": .string("v")]
        case "get_milestone_status": return ["view_id": .string("v")]
        case "search_prs": return ["query": .string("is:open")]
        case "get_pr_blockers": return [
            "view_id": .string("v"), "repository": .string("SampleOrg/sampleorg"), "number": .integer(7)
        ]
        case "get_digest": return ["view_id": .string("v"), "template": .string("release")]
        default: return [:]
        }
    }

    func testEveryListPathSendsAnExplicitLimit() throws {
        // Leaving the limit to the socket would silently apply the socket's larger default.
        for definition in SavedViewMCPTools.definitions where definition.name != "list_views" {
            let request = try call(definition.name, minimalArguments(for: definition.name))
            if definition.name == "get_pr_blockers" {
                XCTAssertEqual(request.limit, 1, definition.name)
            } else {
                XCTAssertEqual(request.limit, 20, "\(definition.name) must send its own default")
            }
        }
    }

    func testTheLimitCapHoldsOnEveryListPath() throws {
        for tool in ["query_view", "get_milestone_status", "search_prs", "get_digest"] {
            var arguments = minimalArguments(for: tool)
            arguments["limit"] = .integer(500)
            XCTAssertEqual(try call(tool, arguments).limit, 50, tool)
            arguments["limit"] = .integer(0)
            XCTAssertThrowsError(try call(tool, arguments), tool)
        }
    }

    func testADetailCallGoesAllTheWayThroughAndPicksTheNamedPR() throws {
        // Three PRs, the wanted one deliberately not first: this is the case where a handler that
        // ignored the target would happily return PR number 1.
        let items = [1, 7, 9].map { number in
            SavedViewAPIItem(
                repository: "SampleOrg/sampleorg", number: number, title: "Fix \(number)", authorLogin: "alice",
                url: URL(string: "https://github.com/SampleOrg/sampleorg/pull/\(number)")!,
                stage: "blocked", primaryActor: "me",
                blockers: [SavedViewAPIBlocker(kind: "ci_failed", isBlocking: true, severity: 90, count: 1, since: nil)],
                updatedAt: Date(timeIntervalSince1970: 0)
            )
        }
        let checks = (1...30).map { SavedViewAPICheck(name: "check-\($0)", status: "failure", url: nil) }
        let threads = (1...12).map {
            SavedViewAPIThread(path: "f\($0).swift", summary: String(repeating: "why ", count: 90), url: nil)
        }

        let request = try call("get_pr_blockers", [
            "view_id": .string("v"), "repository": .string("SampleOrg/sampleorg"), "number": .integer(7)
        ])
        let response = LocalAPIHandler.response(
            for: request,
            snapshotProvider: { fatalError("not used") },
            savedViewsProvider: { request, command in
                guard command == .viewQuery,
                      case .success(let parsed) = SavedViewAPIRequests.query(from: request, surface: .mcp),
                      let target = parsed.target, parsed.detailLevel == .full else {
                    return .failure(code: .invalidRequest, message: "target missing")
                }
                // The production selector does the picking; the test supplies data, not the rule.
                switch SavedViewPRSelector.select(
                    target: target, from: items, collectionComplete: true,
                    viewTotalCount: items.count, generatedAt: Date(timeIntervalSince1970: 0),
                    detail: { SavedViewAPIDetailBuilder.detail(checks: checks, threads: threads) }
                ) {
                case .success(let query):
                    return .success(viewQuery: query)
                case .failure(let failure):
                    return .failure(code: .dataUnavailable, message: "\(failure)")
                }
            }
        )
        let returned = try XCTUnwrap(response.viewQuery?.items)
        XCTAssertEqual(returned.map(\.number), [7])
        XCTAssertEqual(response.viewQuery?.matchedCount, 1)
        XCTAssertEqual(response.viewQuery?.truncated, false)
        let detail = try XCTUnwrap(returned.first?.detail)
        XCTAssertEqual(detail.checks.items.count, 20)
        XCTAssertEqual(detail.checks.total, 30)
        XCTAssertEqual(detail.checks.truncated, true)
        XCTAssertEqual(detail.threads.items.count, 10)
        XCTAssertEqual(detail.threads.total, 12)
        XCTAssertTrue(detail.threads.items.allSatisfy { $0.summary.count <= 200 })
    }

    func testAListProjectionDropsHeavyFields() {
        let withDetail = SavedViewAPIItem(
            repository: "SampleOrg/sampleorg", number: 1, title: "Fix", authorLogin: "alice",
            url: URL(string: "https://github.com/SampleOrg/sampleorg/pull/1")!,
            stage: "blocked", primaryActor: "me", blockers: [], updatedAt: Date(timeIntervalSince1970: 0),
            detail: SavedViewAPIDetailBuilder.detail(
                checks: [SavedViewAPICheck(name: "c", status: "failure", url: nil)], threads: []
            )
        )
        let listed = SavedViewMCPProjection.listItems([withDetail])
        XCTAssertNil(listed.first?.detail, "a listing must not carry checks or threads")
        XCTAssertEqual(listed.first?.number, 1)
    }

    func testADetailCallForAPRTheViewDoesNotHoldIsNotFound() throws {
        // The case a test-side filter could never prove: asking for a PR the view does not hold
        // must be an error naming the PR, not an empty list.
        let items = [1, 9].map { number in
            SavedViewAPIItem(
                repository: "SampleOrg/sampleorg", number: number, title: "Fix", authorLogin: "alice",
                url: URL(string: "https://github.com/SampleOrg/sampleorg/pull/\(number)")!,
                stage: "blocked", primaryActor: "me", blockers: [],
                updatedAt: Date(timeIntervalSince1970: 0)
            )
        }
        let request = try call("get_pr_blockers", [
            "view_id": .string("v"), "repository": .string("SampleOrg/sampleorg"), "number": .integer(7)
        ])
        let provider: SavedViewsProvider = { request, _ in
            guard case .success(let parsed) = SavedViewAPIRequests.query(from: request, surface: .mcp),
                  let target = parsed.target else {
                return .failure(code: .invalidRequest, message: "target missing")
            }
            switch SavedViewPRSelector.select(
                target: target, from: items, collectionComplete: true,
                viewTotalCount: items.count, generatedAt: Date(timeIntervalSince1970: 0)
            ) {
            case .success(let query):
                return .success(viewQuery: query)
            case .failure(.notFound(let details)):
                return LocalAPIResponse.failure(code: .notFound, message: "No such PR in this view", details: details)
            case .failure(let other):
                return .failure(code: .dataUnavailable, message: "\(other)")
            }
        }
        let response = LocalAPIHandler.response(
            for: request, snapshotProvider: { fatalError("not used") }, savedViewsProvider: provider
        )
        XCTAssertFalse(response.ok)
        XCTAssertEqual(response.error?.code, "not_found")
        XCTAssertEqual(response.error?.details?.repository, "SampleOrg/sampleorg")
        XCTAssertEqual(response.error?.details?.number, 7)
    }
}
