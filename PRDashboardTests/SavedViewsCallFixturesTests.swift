import XCTest
@testable import PRDashboard

/// The shared call fixtures for the TypeScript `mcp-ghpr` side.
///
/// Both halves of a tool call are pinned here: the snake_case arguments a client sends, the
/// camelCase wire request that `SavedViewMCPDispatch` turns them into, and the wire response this
/// app produces for a fixed evaluation. `mcp-ghpr` replays the same file, so a change on one side
/// that the other cannot follow fails a test instead of surfacing in production.
///
/// Regenerate deliberately with `GHPR_WRITE_FIXTURES=1`.
final class SavedViewsCallFixturesTests: XCTestCase {

    private let now = ISO8601DateFormatter().date(from: "2026-12-09T02:00:00Z")!

    /// `1` regenerates instead of comparing. `xcodebuild` runs app-hosted tests through a runner,
    /// which only forwards variables with the `TEST_RUNNER_` prefix, so both spellings of the same
    /// switch are accepted.
    private var writeMode: Bool {
        let environment = ProcessInfo.processInfo.environment
        return ["GHPR_WRITE_FIXTURES", "TEST_RUNNER_GHPR_WRITE_FIXTURES"].contains { name in
            environment[name]?.trimmingCharacters(in: .whitespaces) == "1"
        }
    }

    func testTheSharedCallFixturesMatchTheService() throws {
        let generated = try fixturesJSON()
        let url = fixturesURL()
        if writeMode {
            try generated.write(to: url, atomically: true, encoding: .utf8)
            // Never a silent pass: a regeneration run says what it rewrote and stays visible.
            throw XCTSkip("Wrote the shared fixtures to \(url.path); re-run without GHPR_WRITE_FIXTURES to compare.")
        }
        let committed = try String(contentsOf: url, encoding: .utf8)
        XCTAssertEqual(
            generated,
            committed,
            "The shared fixtures drifted. Regenerate with GHPR_WRITE_FIXTURES=1 (or TEST_RUNNER_GHPR_WRITE_FIXTURES=1) and review the diff."
        )
    }

    // MARK: - Fixtures

    private func fixturesURL() -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()   // PRDashboardTests
            .deletingLastPathComponent()   // repo root
            .appendingPathComponent("mcp-ghpr/fixtures/saved-views-calls.json")
    }

    private func evaluation() -> SavedViewsEvaluation {
        func pr(
            _ number: Int, stage: String, actor: String, kind: String?, severity: Int
        ) -> SavedViewEvaluationPR {
            SavedViewEvaluationPR(
                repository: "SampleOrg/sampleorg",
                number: number,
                title: "Fix \(number)",
                authorLogin: "alice",
                url: URL(string: "https://github.com/SampleOrg/sampleorg/pull/\(number)")!,
                stageRaw: stage,
                actorRaw: actor,
                blockers: kind.map { [SavedViewAPIBlocker(kind: $0, isBlocking: true, severity: severity, count: 1, since: nil)] } ?? [],
                updatedAt: now,
                mergedAt: nil
            )
        }
        return SavedViewsEvaluation(
            generatedAt: now,
            views: [
                SavedViewEvaluation(
                    id: "release-3-10", name: "Release 3.10", kind: "milestone", scope: "personal",
                    isPinned: true, isHidden: false, lastSyncedAt: now,
                    prs: [
                        pr(1, stage: "blocked", actor: "me", kind: "ci_failed", severity: 90),
                        pr(7, stage: "blocked", actor: "author", kind: "changes_requested", severity: 80),
                        pr(9, stage: "ready", actor: "reviewer", kind: nil, severity: 0)
                    ],
                    membershipKnown: true,
                    progress: SavedViewMilestoneProgress(
                        repository: "SampleOrg/sampleorg", title: "3.10.0", dueOn: nil,
                        mergedCount: 17, openCount: nil, closedUnmergedCount: nil
                    ),
                    incompleteSources: []
                ),
                // The shape a milestone view actually produces today: `rows(of:)` has no branch for
                // a milestone, so its membership is nil, not "checked and empty". Both shapes live in
                // the file because the one above can only ever be reached by hand-built input, and a
                // replayer that only sees it will never exercise the unknown answer.
                SavedViewEvaluation(
                    id: "release-3-11", name: "Release 3.11", kind: "milestone", scope: "personal",
                    isPinned: false, isHidden: false, lastSyncedAt: now,
                    prs: [],
                    membershipKnown: false,
                    progress: SavedViewMilestoneProgress(
                        repository: "SampleOrg/sampleorg", title: "3.11.0", dueOn: nil,
                        mergedCount: 4, openCount: 2, closedUnmergedCount: nil
                    ),
                    // The real value, not an empty list: with no snapshot every source is a gap, and
                    // the production-path test in SavedViewMilestonesTests asserts this same set.
                    incompleteSources: SourceKind.allCases.map(\.rawValue)
                )
            ]
        )
    }

    private func fixturesJSON() throws -> String {
        let subject = SavedViewsService(
            evaluate: { self.evaluation() },
            search: { input in
                guard !input.live else {
                    return .failure(.dataUnavailable(details: LocalAPIErrorDetails(
                        viewID: nil, repository: nil, milestone: nil, cachedAt: nil, stale: nil
                    )))
                }
                return .success(SavedViewAPISearch(
                    generatedAt: self.now,
                    matchedCount: 1,
                    items: [SavedViewAPIItem(
                        repository: "SampleOrg/sampleorg", number: 9, title: "Fix 9", authorLogin: "alice",
                        url: URL(string: "https://github.com/SampleOrg/sampleorg/pull/9")!,
                        stage: "ready", primaryActor: "reviewer", blockers: [],
                        updatedAt: self.now
                    )],
                    scope: "cache_only",
                    cacheComplete: true,
                    cachedAt: self.now
                ))
            },
            detail: { target in
                SavedViewAPIDetailBuilder.detail(
                    checks: [SavedViewAPICheck(name: "unit", status: "failure", url: nil)],
                    threads: target.number == 7
                        ? [SavedViewAPIThread(path: "a.swift", summary: "rename this", url: nil)]
                        : []
                )
            }
        )

        // Shortest calls first, then one non-default call per tool: a dispatcher that ignores an
        // argument can only be caught by a call that sets it.
        let calls: [(name: String, tool: String, arguments: [String: MCPArgument])] = [
            ("list-views", "list_views", [:]),
            ("list-views-milestones", "list_views", ["kind": .string("milestone")]),
            ("query-view", "query_view", ["view_id": .string("release-3-10"), "limit": .integer(20)]),
            ("query-view-filtered", "query_view", [
                "view_id": .string("release-3-10"), "filters": .strings(["ci_failed"]), "limit": .integer(5)
            ]),
            ("query-view-over-cap", "query_view", ["view_id": .string("release-3-10"), "limit": .integer(100)]),
            ("milestone-by-view", "get_milestone_status", ["view_id": .string("release-3-10")]),
            ("milestone-non-default", "get_milestone_status", [
                "view_id": .string("release-3-10"), "include_merged": .boolean(true), "limit": .integer(5)
            ]),
            // The unknown-membership shape: counts present, every member list empty, and none of
            // those empty lists meaning "none".
            ("milestone-membership-unknown", "get_milestone_status", ["view_id": .string("release-3-11")]),
            ("milestone-ad-hoc", "get_milestone_status", [
                "repo": .string("SampleOrg/sampleorg"), "milestone_title": .string("3.11.0")
            ]),
            ("search-prs", "search_prs", ["query": .string("is:open"), "scope": .string("cache_only")]),
            ("search-prs-live", "search_prs", [
                "query": .string("is:open"), "scope": .string("live_github"), "limit": .integer(3)
            ]),
            ("get-pr-blockers", "get_pr_blockers", [
                "view_id": .string("release-3-10"), "repository": .string("SampleOrg/sampleorg"), "number": .integer(7)
            ]),
            ("get-pr-blockers-other", "get_pr_blockers", [
                "view_id": .string("release-3-10"), "repository": .string("SampleOrg/sampleorg"), "number": .integer(1)
            ]),
            ("get-digest", "get_digest", ["view_id": .string("release-3-10"), "template": .string("release")]),
            ("get-digest-standup", "get_digest", [
                "view_id": .string("release-3-10"), "template": .string("standup"),
                "include_merged": .boolean(true), "limit": .integer(3)
            ])
        ]

        var entries: [[String: Any]] = []
        for call in calls {
            let request = try SavedViewMCPDispatch.request(tool: call.tool, arguments: call.arguments)
            let command = try XCTUnwrap(LocalAPICommand(rawValue: request.command), call.tool)
            let response = subject.respond(to: request, command: command)
            entries.append([
                "name": call.name,
                "tool": call.tool,
                "arguments": try JSONSerialization.jsonObject(with: JSONEncoder().encode(ArgumentsBox(call.arguments))),
                "request": String(decoding: try LocalAPIJSON.encode(request, prettyPrinted: false), as: UTF8.self),
                "response": String(decoding: try LocalAPIJSON.encode(response, prettyPrinted: false), as: UTF8.self)
            ])
        }

        let document: [String: Any] = [
            "contract": "#ghpr:604cdbe5",
            "contractVersion": 9,
            "generatedFrom": "SavedViewsService + SavedViewMCPDispatch",
            "note": "One entry per MCP tool: the snake_case arguments a client sends, the camelCase wire request the tool becomes, and the wire response the app returns for this evaluation. Replay both halves in mcp-ghpr; the Swift test fails when this file and the service disagree. Set GHPR_WRITE_FIXTURES=1 to regenerate.",
            "fixtureSamples": [
                "release-3-10: contract sample only — a known membership for a milestone view is not "
                    + "reachable in production today, because SavedViewsBridge.rows(of:) returns nil for "
                    + "any id but the three builtin ones. It is here so query_view and get_pr_blockers "
                    + "have members to return. If the bridge ever learns to decide a milestone\'s members, "
                    + "this sample becomes reachable and both the sample and this note must change.",
                "release-3-11: the production-reachable shape — unknown membership with known counts."
            ],
            "fixtureEvaluation": [
                "generatedAt": "2026-12-09T02:00:00Z",
                "view": [
                    "id": "release-3-10",
                    "name": "Release 3.10",
                    "kind": "milestone",
                    "mergedCount": 17,
                    "openCount": NSNull(),
                    "prs": [
                        ["number": 1, "stage": "blocked", "actor": "me", "kind": "ci_failed", "severity": 90],
                        ["number": 7, "stage": "blocked", "actor": "author", "kind": "changes_requested", "severity": 80],
                        ["number": 9, "stage": "ready", "actor": "reviewer", "kind": NSNull(), "severity": 0]
                    ]
                ]
            ],
            "calls": entries
        ]
        let data = try JSONSerialization.data(
            withJSONObject: document,
            options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        )
        return String(decoding: data, as: UTF8.self) + "\n"
    }

    /// Encodes `MCPArgument` as the JSON a tool call would carry.
    private struct ArgumentsBox: Encodable {
        let values: [String: MCPArgument]
        init(_ values: [String: MCPArgument]) { self.values = values }

        func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: DynamicKey.self)
            for (name, value) in values {
                let key = DynamicKey(name)
                switch value {
                case .string(let text): try container.encode(text, forKey: key)
                case .integer(let number): try container.encode(number, forKey: key)
                case .boolean(let flag): try container.encode(flag, forKey: key)
                case .strings(let list): try container.encode(list, forKey: key)
                }
            }
        }

        struct DynamicKey: CodingKey {
            let stringValue: String
            var intValue: Int? { nil }
            init(_ name: String) { self.stringValue = name }
            init?(stringValue: String) { self.stringValue = stringValue }
            init?(intValue: Int) { nil }
        }
    }
}
