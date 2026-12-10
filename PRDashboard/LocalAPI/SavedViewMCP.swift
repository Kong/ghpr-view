import Foundation

// MARK: - Saved Views F · MCP surface (pure)
//
// Contract: `#ghpr:604cdbe5`. Tool definitions and result projection only: no transport, no
// process. Two things matter here and both are testable without a server:
//
// * every list result is capped (20 by default, 50 at most) and says how many matched, so a
//   model can narrow instead of drowning;
// * the one detail tool has its own caps, because a PR with sixty checks would otherwise spend
//   a whole context budget in a single call.

struct MCPInputSchema: Encodable, Equatable {
    let type: String
    let properties: [String: MCPProperty]
    let required: [String]

    init(properties: [String: MCPProperty], required: [String] = []) {
        self.type = "object"
        self.properties = properties
        self.required = required
    }
}

struct MCPProperty: Encodable, Equatable {
    let type: String
    let description: String
    let enumValues: [String]?
    let defaultValue: Int?

    init(type: String, description: String, enumValues: [String]? = nil, defaultValue: Int? = nil) {
        self.type = type
        self.description = description
        self.enumValues = enumValues
        self.defaultValue = defaultValue
    }

    private enum CodingKeys: String, CodingKey {
        case type, description
        case enumValues = "enum"
        case defaultValue = "default"
    }
}

struct MCPToolDefinition: Encodable, Equatable {
    let name: String
    let description: String
    let inputSchema: MCPInputSchema
}

// MARK: - Detail caps

struct SavedViewMCPCheck: Codable, Equatable, Sendable {
    let name: String
    let status: String
    let url: URL?
}

struct SavedViewMCPCheckList: Codable, Equatable, Sendable {
    let checks: [SavedViewMCPCheck]
    /// nil when the app could not read this source: not the same as "no checks".
    let total: Int?
    let truncated: Bool?
}

struct SavedViewMCPThread: Codable, Equatable, Sendable {
    let path: String
    let summary: String
    let url: URL?
}

struct SavedViewMCPThreadList: Codable, Equatable, Sendable {
    let threads: [SavedViewMCPThread]
    /// nil when the app could not read this source: not the same as "no threads".
    let total: Int?
    let truncated: Bool?
}

enum SavedViewMCPProjection {
    /// The one list default on this surface. A tool that leaves the limit to the socket would be
    /// quietly getting the socket's larger default, so every list path passes this explicitly.
    static let defaultLimit = SavedViewAPISurface.mcp.defaultLimit
    static let maximumLimit = SavedViewAPISurface.mcp.maximumLimit
    /// Asking one PR is one PR.
    static let detailLimit = 1

    static let checkLimit = SavedViewAPIDetailBudget.checkLimit
    static let threadLimit = SavedViewAPIDetailBudget.threadLimit
    static let threadSummaryLimit = SavedViewAPIDetailBudget.threadSummaryLimit

    static func checks(_ all: [SavedViewMCPCheck], limit: Int = checkLimit) -> SavedViewMCPCheckList {
        let cap = max(0, limit)
        return SavedViewMCPCheckList(
            checks: Array(all.prefix(cap)),
            total: all.count,
            truncated: all.count > cap
        )
    }

    static func threads(_ all: [SavedViewMCPThread], limit: Int = threadLimit) -> SavedViewMCPThreadList {
        let cap = max(0, limit)
        let trimmed = all.prefix(cap).map { thread in
            SavedViewMCPThread(
                path: thread.path,
                summary: truncate(thread.summary, to: threadSummaryLimit),
                url: thread.url
            )
        }
        return SavedViewMCPThreadList(
            threads: trimmed,
            total: all.count,
            truncated: all.count > cap
        )
    }

    /// The caps are hard: even if the app sent more, the tool answer is trimmed here, and the
    /// count it reports is the real one so a model can ask a narrower question.
    static func checks(from page: SavedViewAPICheckPage) -> SavedViewMCPCheckList {
        let all = page.items.map { SavedViewMCPCheck(name: $0.name, status: $0.status, url: $0.url) }
        let capped = checks(all)
        // An unread source keeps its totals unknown: the cap still applies to whatever arrived,
        // but nothing here may state how many checks the PR has.
        guard let reported = page.total else {
            return SavedViewMCPCheckList(checks: capped.checks, total: nil, truncated: nil)
        }
        let total = Swift.max(reported, all.count)
        return SavedViewMCPCheckList(checks: capped.checks, total: total, truncated: total > capped.checks.count)
    }

    static func threads(from page: SavedViewAPIThreadPage) -> SavedViewMCPThreadList {
        let all = page.items.map { SavedViewMCPThread(path: $0.path, summary: $0.summary, url: $0.url) }
        let capped = threads(all)
        guard let reported = page.total else {
            return SavedViewMCPThreadList(threads: capped.threads, total: nil, truncated: nil)
        }
        let total = Swift.max(reported, all.count)
        return SavedViewMCPThreadList(threads: capped.threads, total: total, truncated: total > capped.threads.count)
    }

    /// Delegates to the one budget implementation: two copies of trimming logic drift, and the
    /// drift is invisible until someone counts characters.
    static func truncate(_ text: String, to limit: Int = SavedViewAPIDetailBudget.threadSummaryLimit) -> String {
        SavedViewAPIDetailBudget.trim(text, to: limit)
    }

    /// Listing answers carry no heavy fields, whoever produced them.
    static func listItems(_ items: [SavedViewAPIItem]) -> [SavedViewAPIItem] {
        items.map { item in
            guard item.detail != nil else { return item }
            return SavedViewAPIItem(
                repository: item.repository, number: item.number, title: item.title,
                authorLogin: item.authorLogin, url: item.url, stage: item.stage,
                primaryActor: item.primaryActor, blockers: item.blockers,
                updatedAt: item.updatedAt, detail: nil
            )
        }
    }
}

// MARK: - Tools

enum SavedViewMCPTools {

    static let detailLevels = ["compact", "full"]
    static let templates = SavedViewSummaryTemplate.allCases.map(\.rawValue)

    /// MCP parameters are snake_case; that is the ecosystem's convention and must not leak into
    /// the socket wire, which stays camelCase.
    static let definitions: [MCPToolDefinition] = [
        MCPToolDefinition(
            name: "list_views",
            description: "List the Saved Views the user configured, with PR counts and when each was last synced.",
            inputSchema: MCPInputSchema(properties: [
                "kind": MCPProperty(
                    type: "string",
                    description: "Filter by view kind. Omit for all views.",
                    enumValues: ["all"] + SavedViewKind.allCases.map(\.rawValue)
                )
            ])
        ),
        MCPToolDefinition(
            name: "query_view",
            description: "List PRs from one Saved View: stage, turn and blocking reasons for every PR. Never includes check lists or thread bodies; call get_pr_blockers for those.",
            inputSchema: MCPInputSchema(
                properties: [
                    "view_id": MCPProperty(type: "string", description: "Saved View ID from list_views."),
                    "filters": MCPProperty(
                        type: "array",
                        description: "Blocker kinds or stages to keep, e.g. [\"ci_failed\",\"blocked\"]."
                    ),
                    "limit": MCPProperty(
                        type: "integer",
                        description: "Maximum PRs to return. Defaults to 20, maximum 50.",
                        defaultValue: SavedViewAPISurface.mcp.defaultLimit
                    )
                ],
                required: ["view_id"]
            )
        ),
        MCPToolDefinition(
            name: "get_milestone_status",
            description: "Progress, due date and blocked PRs for a tracked milestone. Progress counts merged against merged plus open.",
            inputSchema: MCPInputSchema(
                properties: [
                    "view_id": MCPProperty(type: "string", description: "Saved milestone view ID."),
                    "repo": MCPProperty(type: "string", description: "Optional owner/repo for an untracked milestone."),
                    "milestone_title": MCPProperty(type: "string", description: "Milestone title, used with repo."),
                    "include_merged": MCPProperty(type: "boolean", description: "Include merged PRs in the blocking list."),
                    // The dispatch already accepted a limit here; the schema has to say so, or a
                    // client cannot know the list is cut at 20 by default.
                    "limit": MCPProperty(
                        type: "integer",
                        description: "Maximum blocking PRs to list. Defaults to 20, maximum 50.",
                        defaultValue: SavedViewMCPProjection.defaultLimit
                    )
                ]
            )
        ),
        MCPToolDefinition(
            name: "search_prs",
            description: "Search PRs by GitHub search syntax. Cache-only by default; live search is explicit and reports its own failures.",
            inputSchema: MCPInputSchema(
                properties: [
                    "query": MCPProperty(type: "string", description: "GitHub search query, e.g. \"is:open label:security\"."),
                    "scope": MCPProperty(
                        type: "string",
                        description: "Omit for cache_only. live_github asks GitHub and reports its own failures.",
                        enumValues: SavedViewAPISearchScope.allCases.map(\.rawValue)
                    ),
                    "limit": MCPProperty(
                        type: "integer",
                        description: "Maximum PRs. Defaults to 20, maximum 50.",
                        defaultValue: SavedViewAPISurface.mcp.defaultLimit
                    )
                ],
                required: ["query"]
            )
        ),
        MCPToolDefinition(
            name: "get_pr_blockers",
            description: "Why one PR cannot merge: up to 20 checks and 10 unresolved threads (summaries cut at 200 characters), merge state and review decisions. Each list carries its total and whether it was truncated. Evaluated with the given view's rules, because rules differ per view.",
            inputSchema: MCPInputSchema(
                properties: [
                    "view_id": MCPProperty(type: "string", description: "View whose blocker rules apply."),
                    "repository": MCPProperty(type: "string", description: "owner/repo."),
                    "number": MCPProperty(type: "integer", description: "PR number.")
                ],
                required: ["view_id", "repository", "number"]
            )
        ),
        MCPToolDefinition(
            name: "get_digest",
            description: "Pre-formatted Markdown summary of a view: release blockers, or a standup list grouped by whose turn it is.",
            inputSchema: MCPInputSchema(
                properties: [
                    "view_id": MCPProperty(type: "string", description: "Saved View ID."),
                    "template": MCPProperty(
                        type: "string",
                        description: "release for a blocker list, standup for a sync summary.",
                        enumValues: templates
                    ),
                    "include_merged": MCPProperty(type: "boolean", description: "Include the merged section."),
                    "limit": MCPProperty(
                        type: "integer",
                        description: "Maximum PRs across the whole summary. Defaults to 20, maximum 50.",
                        defaultValue: SavedViewAPISurface.mcp.defaultLimit
                    )
                ],
                required: ["view_id", "template"]
            )
        )
    ]

    /// The exact request each tool becomes. Naming differs by design: MCP speaks snake_case, the
    /// socket speaks camelCase, and this is the one place that translation happens.
    static let routes: [String: SaveViewMCPRoute] = [
        "list_views": .viewsList,
        "query_view": .viewQuery,
        "get_milestone_status": .milestone,
        "search_prs": .search,
        "get_pr_blockers": .blockers,
        "get_digest": .digest
    ]

    static func definition(named name: String) -> MCPToolDefinition? {
        definitions.first { $0.name == name }
    }

    /// Resources stay, but nothing depends on a client reading them: the digest is also a tool.
    static let resourceTemplates = [
        "ghpr://views",
        "ghpr://views/{id}",
        "ghpr://milestones/{id}/digest"
    ]
}

// MARK: - Executable contract

enum SaveViewMCPRoute: String, Equatable {
    /// `views_list`
    case viewsList
    /// `view_query`
    case viewQuery
    /// `milestone_summary`
    case milestone
    /// `prs_search`
    case search
    /// `view_query` scoped to one PR with `detail_level=full`: the detail tool is a projection of
    /// the same command, not a command of its own, so the rules and the freshness are the view's.
    case blockers
    /// `view_digest`
    case digest
}

enum SavedViewMCPError: Error, Equatable {
    case unknownTool(String)
    case missingArgument(tool: String, argument: String)
    case invalidArgument(tool: String, argument: String, value: String)
    /// A tool that accepts a target two ways says so once, in one sentence both language sides
    /// can carry verbatim.
    case missingMilestoneTarget(String)
}

extension SavedViewMCPError: LocalizedError {
    /// The stable code a client can branch on, whatever the human sentence says.
    var code: String {
        switch self {
        case .unknownTool: return "invalid_request"
        case .missingArgument, .missingMilestoneTarget: return "invalid_request"
        case .invalidArgument: return "invalid_request"
        }
    }

    var errorDescription: String? {
        switch self {
        case .unknownTool(let tool):
            return "Unknown tool: \(tool)"
        case .missingArgument(let tool, let argument):
            return "\(tool) requires '\(argument)'."
        case .invalidArgument(let tool, let argument, let value):
            return "\(tool) does not accept \(argument) = \(value)."
        case .missingMilestoneTarget(let tool):
            return "\(tool) requires 'view_id', or 'repo' with 'milestone_title'."
        }
    }
}

/// Turns one tool call into the protocol request it stands for. Without this the tool list is a
/// document; with it, a test can execute a call and read the answer.
enum SavedViewMCPDispatch {

    static func request(tool: String, arguments: [String: MCPArgument]) throws -> LocalAPIRequest {
        guard let route = SavedViewMCPTools.routes[tool] else {
            throw SavedViewMCPError.unknownTool(tool)
        }
        switch route {
        case .viewsList:
            let kind = arguments.string("kind")
            return LocalAPIRequest(command: .viewsList, viewKind: kind == "all" ? nil : kind)

        case .viewQuery:
            let viewID = try arguments.require("view_id", tool: tool)
            // A list never asks for heavy detail: it has no single PR to attach it to.
            return LocalAPIRequest(
                command: .viewQuery,
                viewID: viewID,
                filters: arguments.stringList("filters"),
                detailLevel: SavedViewAPIDetailLevel.compact.rawValue,
                limit: try arguments.positiveLimit("limit", tool: tool, fallback: SavedViewMCPProjection.defaultLimit)
            )

        case .milestone:
            let viewID = arguments.string("view_id")
            let repository = arguments.string("repo")
            let milestone = arguments.string("milestone_title")
            guard viewID != nil || (repository != nil && milestone != nil) else {
                throw SavedViewMCPError.missingMilestoneTarget(tool)
            }
            return LocalAPIRequest(
                command: .milestoneSummary,
                repository: repository,
                viewID: viewID,
                milestone: milestone,
                limit: try arguments.positiveLimit("limit", tool: tool, fallback: SavedViewMCPProjection.defaultLimit),
                includeMerged: arguments.bool("include_merged") ?? false
            )

        case .search:
            let query = try arguments.require("query", tool: tool)
            let scope = arguments.string("scope") ?? SavedViewAPISearchScope.cacheOnly.rawValue
            guard SavedViewAPISearchScope.allCases.map(\.rawValue).contains(scope) else {
                throw SavedViewMCPError.invalidArgument(tool: tool, argument: "scope", value: scope)
            }
            return LocalAPIRequest(
                command: .prsSearch,
                query: query,
                scope: scope,
                limit: try arguments.positiveLimit("limit", tool: tool, fallback: SavedViewMCPProjection.defaultLimit)
            )

        case .blockers:
            let viewID = try arguments.require("view_id", tool: tool)
            let repository = try arguments.require("repository", tool: tool)
            let number = try arguments.requireInt("number", tool: tool)
            return LocalAPIRequest(
                command: .viewQuery,
                repository: repository,
                number: number,
                viewID: viewID,
                detailLevel: SavedViewAPIDetailLevel.full.rawValue,
                limit: SavedViewMCPProjection.detailLimit
            )

        case .digest:
            let viewID = try arguments.require("view_id", tool: tool)
            let template = try arguments.require("template", tool: tool)
            guard SavedViewMCPTools.templates.contains(template) else {
                throw SavedViewMCPError.invalidArgument(tool: tool, argument: "template", value: template)
            }
            return LocalAPIRequest(
                command: .viewDigest,
                viewID: viewID,
                limit: try arguments.positiveLimit("limit", tool: tool, fallback: SavedViewMCPProjection.defaultLimit),
                includeMerged: arguments.bool("include_merged") ?? false,
                template: template
            )
        }
    }
}

/// JSON values as a tool call delivers them.
enum MCPArgument: Equatable, Sendable {
    case string(String)
    case integer(Int)
    case boolean(Bool)
    case strings([String])

    var stringValue: String? {
        if case .string(let value) = self { return value }
        return nil
    }

    var intValue: Int? {
        switch self {
        case .integer(let value): return value
        case .string(let value): return Int(value)
        default: return nil
        }
    }

    var boolValue: Bool? {
        switch self {
        case .boolean(let value): return value
        case .string(let value): return ["true", "1"].contains(value.lowercased())
        default: return nil
        }
    }

    var stringListValue: [String]? {
        switch self {
        case .strings(let values): return values
        case .string(let value): return value.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
        default: return nil
        }
    }
}

private extension Dictionary where Key == String, Value == MCPArgument {
    func string(_ key: String) -> String? {
        guard let value = self[key]?.stringValue, !value.isEmpty else { return nil }
        return value
    }

    func int(_ key: String) -> Int? { self[key]?.intValue }

    func bool(_ key: String) -> Bool? { self[key]?.boolValue }

    func stringList(_ key: String) -> [String]? {
        guard let values = self[key]?.stringListValue, !values.isEmpty else { return nil }
        return values
    }

    func require(_ key: String, tool: String) throws -> String {
        guard let value = string(key) else {
            throw SavedViewMCPError.missingArgument(tool: tool, argument: key)
        }
        return value
    }

    func requireInt(_ key: String, tool: String) throws -> Int {
        guard let value = int(key) else {
            throw SavedViewMCPError.missingArgument(tool: tool, argument: key)
        }
        return value
    }

    func positiveLimit(_ key: String, tool: String, fallback: Int) throws -> Int {
        guard let value = int(key) else { return fallback }
        guard value > 0 else {
            throw SavedViewMCPError.invalidArgument(tool: tool, argument: key, value: String(value))
        }
        return Swift.min(value, SavedViewAPISurface.mcp.maximumLimit)
    }
}
