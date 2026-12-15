import Foundation

// MARK: - Saved Views F · CLI surface (pure)
//
// Contract: `#ghpr:604cdbe5`. Parsing and rendering only: no socket, no environment, no clock.
// The executor (integration work) takes `SavedViewCLICommand`, sends `request(for:)` over the
// socket, and passes the response back to `render(_:for:)`.

enum SavedViewCLIFormat: String, Equatable, Sendable, CaseIterable {
    case table
    case json
    case markdown = "md"
}

enum SavedViewCLICommand: Equatable, Sendable {
    case viewsList(kind: String?, json: Bool)
    case view(
        id: String,
        filters: [String],
        groupBy: String?,
        format: SavedViewCLIFormat,
        limit: Int?,
        refresh: Bool
    )
    case milestone(
        target: String,
        risksOnly: Bool,
        format: SavedViewCLIFormat,
        limit: Int?,
        refresh: Bool
    )
    case digest(id: String, template: SavedViewSummaryTemplate, includeMerged: Bool, limit: Int?)
    case query(text: String, limit: Int?, live: Bool, json: Bool)
}

enum SavedViewCLIError: Error, Equatable {
    case usage(String)

    var message: String {
        switch self {
        case .usage(let message): return message
        }
    }
}

enum SavedViewCLIExitCode: Int32 {
    case success = 0
    case usage = 1
    case unavailable = 2
    case protocolError = 3
}

enum SavedViewCLI {

    static let usage = """
    ghpr views list [--kind all|builtin|search|milestone] [--json] [--profile <id>]
    ghpr view <view-id> [--filter k1,k2] [--group-by blocker|repo|author|stage] [--format table|json|md] [--limit N] [--refresh] [--profile <id>]
    ghpr milestone <view-id | owner/repo:title> [--risks-only] [--format table|json|md] [--limit N] [--refresh] [--profile <id>]
    ghpr digest <view-id> [--template release|standup] [--include-merged] [--limit N] [--profile <id>]
    ghpr query "<github search query>" [--limit N] [--json] [--live] [--profile <id>]
    """

    private static let groupBys = ["blocker", "repo", "author", "stage"]

    /// `arguments` excludes the program name and the subcommand word (`views`, `view`, …).
    static func parse(subcommand: String, arguments: [String]) throws -> SavedViewCLICommand {
        switch subcommand {
        case "views":
            return try parseViewsList(arguments)
        case "view":
            return try parseView(arguments)
        case "milestone":
            return try parseMilestone(arguments)
        case "digest":
            return try parseDigest(arguments)
        case "query":
            return try parseQuery(arguments)
        default:
            throw SavedViewCLIError.usage("Unknown command: \(subcommand)")
        }
    }

    // MARK: - Parsing

    private static func parseViewsList(_ arguments: [String]) throws -> SavedViewCLICommand {
        var kind: String?
        var json = false
        // `views` is an existing shorthand for the documented `views list`.
        var rest = arguments.first == "list" ? Array(arguments.dropFirst()) : arguments
        while let flag = rest.first {
            rest.removeFirst()
            switch flag {
            case "--json":
                json = true
            case "--kind":
                kind = try value(for: flag, in: &rest)
            default:
                throw SavedViewCLIError.usage("Unknown option for views list: \(flag)")
            }
        }
        return .viewsList(kind: kind, json: json)
    }

    private static func parseView(_ arguments: [String]) throws -> SavedViewCLICommand {
        var rest = arguments
        guard let id = rest.first, !id.hasPrefix("--") else {
            throw SavedViewCLIError.usage("view requires a view id")
        }
        rest.removeFirst()
        var filters: [String] = []
        var groupBy: String?
        var format: SavedViewCLIFormat = .table
        var json = false
        var limit: Int?
        var refresh = false
        while let flag = rest.first {
            rest.removeFirst()
            switch flag {
            case "--filter":
                filters.append(try value(for: flag, in: &rest))
            case "--group-by":
                let raw = try value(for: flag, in: &rest)
                guard groupBys.contains(raw) else {
                    throw SavedViewCLIError.usage("Unknown group: \(raw)")
                }
                groupBy = raw
            case "--format":
                format = try parseFormat(try value(for: flag, in: &rest))
            case "--json":
                json = true
            case "--limit":
                limit = try positiveInt(try value(for: flag, in: &rest), flag: flag)
            case "--refresh":
                refresh = true
            default:
                throw SavedViewCLIError.usage("Unknown option for view: \(flag)")
            }
        }
        if json && format != .table {
            throw SavedViewCLIError.usage("--json cannot be combined with --format \(format.rawValue)")
        }
        return .view(id: id, filters: filters, groupBy: groupBy, format: json ? .json : format, limit: limit, refresh: refresh)
    }

    private static func parseMilestone(_ arguments: [String]) throws -> SavedViewCLICommand {
        var rest = arguments
        guard let target = rest.first, !target.hasPrefix("--") else {
            throw SavedViewCLIError.usage("milestone requires a view id or owner/repo:title")
        }
        rest.removeFirst()
        var risksOnly = false
        var format: SavedViewCLIFormat = .table
        var json = false
        var limit: Int?
        var refresh = false
        while let flag = rest.first {
            rest.removeFirst()
            switch flag {
            case "--risks-only":
                risksOnly = true
            case "--format":
                format = try parseFormat(try value(for: flag, in: &rest))
            case "--json":
                json = true
            case "--limit":
                limit = try positiveInt(try value(for: flag, in: &rest), flag: flag)
            case "--refresh":
                refresh = true
            default:
                throw SavedViewCLIError.usage("Unknown option for milestone: \(flag)")
            }
        }
        if json && format != .table {
            throw SavedViewCLIError.usage("--json cannot be combined with --format \(format.rawValue)")
        }
        return .milestone(target: target, risksOnly: risksOnly, format: json ? .json : format, limit: limit, refresh: refresh)
    }

    private static func parseDigest(_ arguments: [String]) throws -> SavedViewCLICommand {
        var rest = arguments
        guard let id = rest.first, !id.hasPrefix("--") else {
            throw SavedViewCLIError.usage("digest requires a view id")
        }
        rest.removeFirst()
        var template: SavedViewSummaryTemplate = .release
        var includeMerged = false
        var limit: Int?
        while let flag = rest.first {
            rest.removeFirst()
            switch flag {
            case "--template":
                let raw = try value(for: flag, in: &rest)
                guard let parsed = SavedViewSummaryTemplate(rawValue: raw) else {
                    throw SavedViewCLIError.usage("Unknown template: \(raw)")
                }
                template = parsed
            case "--include-merged":
                includeMerged = true
            case "--limit":
                limit = try positiveInt(try value(for: flag, in: &rest), flag: flag)
            case "--format":
                let raw = try value(for: flag, in: &rest)
                // A digest is Markdown by definition; anything else is a mistake worth naming.
                guard raw == SavedViewCLIFormat.markdown.rawValue else {
                    throw SavedViewCLIError.usage("digest only supports --format md")
                }
            default:
                throw SavedViewCLIError.usage("Unknown option for digest: \(flag)")
            }
        }
        return .digest(id: id, template: template, includeMerged: includeMerged, limit: limit)
    }

    private static func parseQuery(_ arguments: [String]) throws -> SavedViewCLICommand {
        var rest = arguments
        guard let text = rest.first, !text.hasPrefix("--") else {
            throw SavedViewCLIError.usage("query requires a search string")
        }
        rest.removeFirst()
        var limit: Int?
        var live = false
        var json = false
        while let flag = rest.first {
            rest.removeFirst()
            switch flag {
            case "--limit":
                limit = try positiveInt(try value(for: flag, in: &rest), flag: flag)
            case "--live":
                live = true
            case "--json":
                json = true
            default:
                throw SavedViewCLIError.usage("Unknown option for query: \(flag)")
            }
        }
        return .query(text: text, limit: limit, live: live, json: json)
    }

    private static func value(for flag: String, in rest: inout [String]) throws -> String {
        guard let value = rest.first else {
            throw SavedViewCLIError.usage("\(flag) requires a value")
        }
        rest.removeFirst()
        return value
    }

    private static func parseFormat(_ raw: String) throws -> SavedViewCLIFormat {
        guard let format = SavedViewCLIFormat(rawValue: raw) else {
            throw SavedViewCLIError.usage("Unknown format: \(raw)")
        }
        return format
    }

    private static func positiveInt(_ raw: String, flag: String) throws -> Int {
        guard let value = Int(raw), value > 0 else {
            throw SavedViewCLIError.usage("\(flag) requires a positive number")
        }
        return value
    }

    // MARK: - Request mapping

    /// `profileID` is the profile this command is about, when the caller named one (§5.2). It is
    /// carried on every scoped command rather than resolved here: which profile is active belongs
    /// to the app and the store, not to the parser.
    static func request(for command: SavedViewCLICommand, profileID: String? = nil) -> LocalAPIRequest {
        switch command {
        case .viewsList(let kind, _):
            return LocalAPIRequest(command: .viewsList, viewKind: kind, profileID: profileID)
        case .view(let id, let filters, _, _, let limit, let refresh):
            // A listing never asks for heavy detail: it has no single PR to attach it to.
            return LocalAPIRequest(
                command: .viewQuery,
                viewID: id,
                filters: filters.isEmpty ? nil : filters,
                detailLevel: "compact",
                limit: limit,
                refresh: refresh,
                profileID: profileID
            )
        case .milestone(let target, _, _, let limit, let refresh):
            if target.contains(":") {
                let parts = target.split(separator: ":", maxSplits: 1).map(String.init)
                return LocalAPIRequest(
                    command: .milestoneSummary,
                    repository: parts.first,
                    milestone: parts.count > 1 ? parts[1] : nil,
                    limit: limit,
                    refresh: refresh,
                    profileID: profileID
                )
            }
            return LocalAPIRequest(
                command: .milestoneSummary,
                viewID: target,
                limit: limit,
                refresh: refresh,
                profileID: profileID
            )
        case .digest(let id, let template, let includeMerged, let limit):
            return LocalAPIRequest(
                command: .viewDigest,
                viewID: id,
                limit: limit,
                includeMerged: includeMerged,
                template: template.rawValue,
                profileID: profileID
            )
        case .query(let text, let limit, let live, _):
            return LocalAPIRequest(
                command: .prsSearch,
                query: text,
                scope: live ? "live_github" : "cache_only",
                limit: limit,
                profileID: profileID
            )
        }
    }

    // MARK: - Rendering

    static func render(_ response: LocalAPIResponse, for command: SavedViewCLICommand) throws -> String {
        if !response.ok {
            let code = response.error?.code ?? "internal_error"
            let message = response.error?.message ?? "request failed"
            throw SavedViewCLIRenderError.failed(code: code, message: message)
        }
        switch command {
        case .viewsList(_, let json):
            guard let payload = response.views else { throw SavedViewCLIRenderError.missingPayload("views") }
            if json { return try encode(payload) }
            return renderViewsTable(payload.views)

        case .view(_, _, let groupBy, let format, _, _):
            guard let payload = response.viewQuery else { throw SavedViewCLIRenderError.missingPayload("viewQuery") }
            switch format {
            case .json: return try encode(payload)
            case .table: return renderItemsTable(payload.items, groupBy: groupBy)
            case .markdown:
                return renderItemsMarkdown(payload, groupBy: groupBy)
            }

        case .milestone(_, let risksOnly, let format, _, _):
            guard let payload = response.milestone else { throw SavedViewCLIRenderError.missingPayload("milestone") }
            switch format {
            case .json: return try encode(payload)
            case .table, .markdown: return renderMilestone(payload, risksOnly: risksOnly)
            }

        case .digest:
            // The app rendered this from untruncated data; printing it verbatim is the only way
            // to keep the totals and merge times honest.
            guard let payload = response.digest else { throw SavedViewCLIRenderError.missingPayload("digest") }
            return payload.markdown

        case .query(_, _, _, let json):
            guard let payload = response.search else { throw SavedViewCLIRenderError.missingPayload("search") }
            if json { return try encode(payload) }
            var lines = [renderItemsTable(payload.items, groupBy: nil)]
            if payload.scope == SavedViewAPISearchScope.cacheOnly.rawValue {
                lines.append("")
                lines.append("(cache only: \(payload.matchedCount) matched in the local cache)")
            }
            return lines.joined(separator: "\n")
        }
    }

    enum SavedViewCLIRenderError: Error, Equatable {
        case failed(code: String, message: String)
        case missingPayload(String)

        var message: String {
            switch self {
            case .failed(_, let message): return message
            case .missingPayload(let name): return "Local API response did not include \(name)."
            }
        }

        /// What a person can do about it. Both this and a refused connection exit 2, so the text
        /// is the only place the two causes can be told apart.
        var hint: String? {
            switch self {
            case .failed(let code, _) where code == LocalAPIErrorCode.unsupportedCommand.rawValue:
                return "The running PRDashboard does not know this command. Update the app, or run the matching subcommand instead."
            case .failed(let code, _) where code == LocalAPIErrorCode.dataUnavailable.rawValue:
                return "PRDashboard has not collected this data yet. Open the app and let it refresh, or ask again without --refresh."
            // Profiles (contract v2.10 §5.3). Each of these is a different next step for the
            // person, which is why they cannot share one message.
            case .failed(let code, _) where code == LocalAPIErrorCode.profileNotFound.rawValue:
                return "Run `ghpr profile list` to see the ids this app knows."
            case .failed(let code, _) where code == LocalAPIErrorCode.profileReadOnly.rawValue:
                return "Profiles were written by a newer PRDashboard, so this build only reads them. Update the app to change profiles."
            case .failed(let code, _) where code == LocalAPIErrorCode.profileInvalid.rawValue:
                return "The profiles file failed validation. Open Settings in PRDashboard to see what needs fixing."
            case .failed(let code, _) where code == LocalAPIErrorCode.profileRevisionConflict.rawValue:
                return "Profiles changed while this command ran. Re-run it; without --revision it retries once on its own."
            default:
                return nil
            }
        }
    }

    /// The other half of exit code 2: nothing answered on this path.
    static func connectionHint(socketPath: String) -> String {
        "No PRDashboard answered on \(socketPath). Start the app, or pass --socket PATH (or set \(LocalSocketPath.environmentVariable))."
    }

    /// Subcommand names, so the executor can route without a second list to keep in sync.
    static let subcommands: Set<String> = [
        "views", "view", "milestone", "digest", "query"
    ]

    /// Strip the transport option before command parsing, retaining the same override precedence
    /// as the other ghpr commands. An omitted override leaves the environment in effect.
    /// `--profile <id>` names the profile a command is about. Stripped before parsing so each
    /// subcommand parser keeps its own flag list, and carried on the request (§5.2).
    static func extractProfileOption(from arguments: [String]) throws -> (arguments: [String], profileID: String?) {
        var remaining: [String] = []
        var profileID: String?
        var pending = false
        for argument in arguments {
            if pending {
                guard !argument.isEmpty, !argument.hasPrefix("--") else {
                    throw SavedViewCLIError.usage("--profile requires a profile id.")
                }
                profileID = argument
                pending = false
            } else if argument == "--profile" {
                pending = true
            } else if argument.hasPrefix("--profile=") {
                let value = String(argument.dropFirst("--profile=".count))
                guard !value.isEmpty else {
                    throw SavedViewCLIError.usage("--profile requires a profile id.")
                }
                profileID = value
            } else {
                remaining.append(argument)
            }
        }
        if pending { throw SavedViewCLIError.usage("--profile requires a profile id.") }
        return (remaining, profileID)
    }

    static func extractSocketOption(from arguments: [String]) throws -> (arguments: [String], path: String?) {
        var remaining: [String] = []
        var path: String?
        var pendingPath = false
        for argument in arguments {
            if pendingPath {
                guard !argument.isEmpty, !argument.hasPrefix("--") else {
                    throw SavedViewCLIError.usage("--socket requires a path.")
                }
                path = argument
                pendingPath = false
            } else if argument == "--socket" {
                pendingPath = true
            } else if argument.hasPrefix("--socket=") {
                let value = String(argument.dropFirst("--socket=".count))
                guard !value.isEmpty else { throw SavedViewCLIError.usage("--socket requires a path.") }
                path = value
            } else {
                remaining.append(argument)
            }
        }
        guard !pendingPath else { throw SavedViewCLIError.usage("--socket requires a path.") }
        return (remaining, path)
    }

    static func exitCode(for error: Error) -> SavedViewCLIExitCode {
        switch error {
        case SavedViewCLIError.usage:
            return .usage
        case let renderError as SavedViewCLIRenderError:
            switch renderError {
            case .failed(let code, _):
                switch code {
                case "unsupported_command", "data_unavailable":
                    return .unavailable
                // A named view or PR that does not exist is a usage problem: the caller typed
                // something this app cannot resolve, and retrying will not help.
                case "invalid_request", "invalid_filter", "not_found":
                    return .usage
                default:
                    return .protocolError
                }
            case .missingPayload:
                return .protocolError
            }
        default:
            return .protocolError
        }
    }

    // MARK: - Table rendering

    private static func renderViewsTable(_ views: [SavedViewAPISummary]) -> String {
        guard !views.isEmpty else { return "No Saved Views." }
        return views.map { view in
            // The id is what commands need; the name is what people recognise. Show both when
            // they differ, and keep the row narrow when a view is named after its id.
            let label = view.name == view.id ? view.id : "\(view.id)  \(view.name)"
            // A view whose membership this round could not confirm has no counts; printing 0
            // would state a fact the app does not have.
            let counts = view.totalCount.map { total in
                let blocked = view.blockedCount.map { "\($0) blocked" } ?? "blocked unknown"
                return "\(total) PRs  \(blocked)"
            } ?? "counts unknown"
            var parts = [label, "\(view.kind)", counts]
            if view.isPinned { parts.append("pinned") }
            return parts.joined(separator: "  ")
        }.joined(separator: "\n")
    }

    /// Groups collect every matching item, in first-appearance order; a caller asking for
    /// `--group-by` expects one section per value, not alternating repeats.
    private static func grouped(_ items: [SavedViewAPIItem], by groupBy: String?) -> [(String?, [SavedViewAPIItem])] {
        guard let groupBy else { return [(nil, items)] }
        var order: [String] = []
        var buckets: [String: [SavedViewAPIItem]] = [:]
        for item in items {
            let key = groupKey(item, by: groupBy)
            if buckets[key] == nil {
                order.append(key)
                buckets[key] = []
            }
            buckets[key]?.append(item)
        }
        return order.map { ($0, buckets[$0] ?? []) }
    }

    private static func renderItemsTable(_ items: [SavedViewAPIItem], groupBy: String?) -> String {
        guard !items.isEmpty else { return "No pull requests." }
        var lines: [String] = []
        for (title, group) in grouped(items, by: groupBy) {
            if let title {
                lines.append("")
                lines.append("[\(title)]")
            }
            for item in group {
                var parts = ["\(item.repository)#\(item.number)", item.stage]
                if !reasons(item).isEmpty { parts.append(reasons(item)) }
                parts.append(item.title)
                lines.append(parts.joined(separator: "  "))
            }
        }
        return lines.joined(separator: "\n")
    }

    private static func renderItemsMarkdown(_ payload: SavedViewAPIViewQuery, groupBy: String?) -> String {
        var lines: [String] = ["## \(payload.view?.name ?? "Saved View")"]
        if payload.incompleteSources.isEmpty == false {
            lines.append("")
            lines.append("_Data incomplete: \(payload.incompleteSources.joined(separator: ", "))_")
        }
        for (title, group) in grouped(payload.items, by: groupBy) {
            lines.append("")
            if let title {
                lines.append("### \(title) (\(group.count))")
            }
            for item in group {
                var parts = ["- [\(item.repository)#\(item.number)](\(item.url.absoluteString)) \(item.title)", item.stage]
                let reasons = reasons(item)
                if !reasons.isEmpty { parts.append(reasons) }
                lines.append(parts.joined(separator: " · "))
            }
        }
        if payload.truncated {
            lines.append("")
            lines.append("_Showing \(payload.items.count) of \(payload.matchedCount)._")
        }
        return lines.joined(separator: "\n")
    }

    /// Highest-severity blocking reason decides the group, with the kind name breaking ties, so
    /// the grouping does not depend on the order the server happened to list blockers in.
    private static func groupKey(_ item: SavedViewAPIItem, by groupBy: String) -> String {
        switch groupBy {
        case "repo": return item.repository
        case "author": return item.authorLogin ?? "unknown"
        case "stage": return item.stage
        case "blocker": return leadingBlockerKind(item) ?? "none"
        default: return ""
        }
    }

    private static func leadingBlockerKind(_ item: SavedViewAPIItem) -> String? {
        item.blockers
            .filter(\.isBlocking)
            .sorted { lhs, rhs in
                if lhs.severity != rhs.severity { return lhs.severity > rhs.severity }
                return lhs.kind < rhs.kind
            }
            .first?
            .kind
    }

    private static func reasons(_ item: SavedViewAPIItem) -> String {
        item.blockers
            .filter(\.isBlocking)
            .sorted { lhs, rhs in
                if lhs.severity != rhs.severity { return lhs.severity > rhs.severity }
                return lhs.kind < rhs.kind
            }
            .map(\.kind)
            .joined(separator: ",")
    }

    private static func renderMilestone(_ payload: SavedViewAPIMilestone, risksOnly: Bool) -> String {
        var lines: [String] = []
        var header = [payload.repository, payload.title].compactMap { $0 }.joined(separator: " ")
        if header.isEmpty { header = "milestone unknown" }
        if let merged = payload.mergedCount, let open = payload.openCount, merged + open > 0 {
            let denominator = merged + open
            let percent = Int((Double(merged) / Double(denominator) * 100).rounded())
            header += "  \(merged)/\(denominator) merged (\(percent)%)"
        } else if let merged = payload.mergedCount {
            header += "  \(merged) merged"
        } else if let open = payload.openCount {
            header += "  \(open) open"
        }
        // The counters' own reading time. Without it an old reading is indistinguishable from a
        // fresh one, and the PR list's sync time is a different read and cannot stand in.
        if payload.stale == true, let fetchedAt = payload.fetchedAt {
            header += "  (counts read \(Self.milestoneReadingTime(fetchedAt)))"
        }
        lines.append(header)
        // These gaps are gaps in the PR detail sources, not in the counts. With the membership
        // unknown there is no member list at all, so listing seven detail gaps under the unknown line
        // would only repeat it in a more confusing way; once the members are known they mean
        // something specific and are worth naming.
        if payload.membershipKnown == true, !payload.incompleteSources.isEmpty {
            lines.append("PR details incomplete: \(payload.incompleteSources.joined(separator: ", "))")
        }
        // Empty lists mean "not looked at" here, so say that instead of letting an empty section
        // read as "no risks in this milestone".
        // `!= true`, not `== false`: a response from an older app carries no flag, and no flag is
        // unknown — the state that most needs saying out loud, because it looks like a complete
        // answer with empty lists.
        if payload.membershipKnown != true {
            lines.append("")
            // Says only what the flag proves: that no complete member list is being claimed. It
            // does not say the lists are empty — today they happen to be, but that is the upstream's
            // behaviour, not this field's meaning, and wording must not be stronger than evidence.
            lines.append("Membership unknown: this answer does not claim a complete member list.")
        } else if payload.risks.isEmpty {
            // Only a reader that actually looked may say there are none. Unknown and absent say
            // nothing here at all, rather than borrowing this line.
            lines.append("")
            lines.append("Risks: none")
        }
        if !payload.risks.isEmpty {
            lines.append("")
            lines.append("Risks:")
            for risk in payload.risks {
                let count = risk.count.map { ":\($0)" } ?? ""
                lines.append("- \(risk.kind)\(count)")
            }
        }
        // The detail table is a statement about the members, so it may only appear when this answer
        // actually knows them. Written as `== true`, not `!= false`: a response from an older app
        // carries no flag at all, and "no flag" is unknown, not "looked and found none" — otherwise
        // the older response prints "No pull requests." underneath the unknown line.
        if !risksOnly, payload.membershipKnown == true {
            lines.append("")
            lines.append(renderItemsTable(payload.blockingPrs, groupBy: nil))
        }
        return lines.joined(separator: "\n")
    }

    /// ISO-8601 in UTC: a localised string would make two terminals disagree about the same read.
    private static func milestoneReadingTime(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        return formatter.string(from: date)
    }

    private static func encode<T: Encodable>(_ value: T) throws -> String {
        String(decoding: try LocalAPIJSON.encode(value, prettyPrinted: true), as: UTF8.self)
    }
}
