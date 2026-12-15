import Foundation

// MARK: - Saved Views F · local API surface
//
// Contract: `#ghpr:604cdbe5` (`F-protocol-contract-v3.md`). Two rules hold everywhere here:
//
// * Wire enums are `String`, never Swift enums. `JSONDecoder` throws `dataCorrupted` on an
//   unknown enum raw value, which would turn "the app learned a new stage" into "the installed
//   CLI cannot decode any response". Swift enums stay inside the request-parsing boundary.
// * Socket wire names are camelCase (matching `schemaVersion` / `pullRequest`); MCP tool
//   parameters are snake_case. Do not leak one convention into the other.
//
// Everything in this file is pure: it builds, parses and validates values, and performs no I/O.

/// Which limit rules apply. The MCP surface is deliberately smaller: one tool result is one
/// context budget.
enum SavedViewAPISurface: String, Equatable, Sendable {
    case socket
    case mcp

    var defaultLimit: Int {
        switch self {
        case .socket: return 50
        case .mcp: return 20
        }
    }

    var maximumLimit: Int {
        switch self {
        case .socket: return 200
        case .mcp: return 50
        }
    }

    /// Clamped, never rejected: an out-of-range limit is a caller's approximation, and failing
    /// the whole request over it helps nobody. The response's `truncated` still tells the truth.
    func clamp(limit: Int?) -> Int {
        let requested = limit ?? defaultLimit
        return min(max(requested, 1), maximumLimit)
    }
}

/// What a query command is allowed to name as its subject. `prs_search` must carry a query and
/// nothing else; `view_query` must carry exactly one of a view or an inline query.
enum SavedViewQueryMode: Equatable, Sendable {
    case queryView
    case search
}

enum SavedViewAPIDetailLevel: String, Equatable, Sendable, CaseIterable {
    case compact
    case full
}

enum SavedViewAPISearchScope: String, Equatable, Sendable, CaseIterable {
    case cacheOnly = "cache_only"
    case liveGitHub = "live_github"
}

/// The wire names of the sources a view is collected from. Spelled here, not taken from the app's
/// `SourceKind`, because this file is compiled into the CLI too; a test pins the two lists equal.
enum SavedViewAPISources {
    static let header = "header"
    static let reviews = "reviews"
    static let conversationComments = "conversationComments"
    static let reviewThreads = "reviewThreads"
    static let reviewRequests = "reviewRequests"
    static let ci = "ci"
    static let timeline = "timeline"
    static let all = [header, reviews, conversationComments, reviewThreads, reviewRequests, ci, timeline]
}

/// Which digest to render. A wire value: the app maps it to its own template internally.
enum SavedViewSummaryTemplate: String, Equatable, Sendable, CaseIterable {
    case release
    case standup
}


/// The validated form of a `view_query` / `prs_search` / `milestone_summary` request.
/// One PR named by the caller. A half-given target is a mistake, not a default: guessing which PR
/// the caller meant is how the wrong PR gets explained.
struct SavedViewPRTarget: Equatable, Sendable {
    let repository: String
    let number: Int
}

/// Picks the one PR a detail request named, and decides what to say when it is not there. This is
/// the rule, not plumbing: every surface that answers `get_pr_blockers` calls it, so "the target is
/// not in this view" can never quietly become an empty list.
enum SavedViewPRSelector {

    /// - Parameters:
    ///   - items: the view's matched items, before any limit.
    ///   - collectionComplete: whether the view's data is complete enough to say "not here" at all.
    ///   - viewTotalCount: the whole view's count, which a detail answer still reports.
    static func select(
        target: SavedViewPRTarget,
        from items: [SavedViewAPIItem],
        collectionComplete: Bool,
        viewTotalCount: Int,
        generatedAt: Date,
        view: SavedViewAPISummary? = nil,
        // Lazy on purpose: only the PR this selector actually matched is read for detail, and
        // "is the target in this answer" has exactly one implementation — the filter below.
        detail: () -> SavedViewAPIPRDetail? = { nil },
        incompleteSources: [String] = []
    ) -> Result<SavedViewAPIViewQuery, SavedViewAPIRequestFailure> {
        let matches = items.filter {
            $0.number == target.number && $0.repository.caseInsensitiveCompare(target.repository) == .orderedSame
        }
        guard let match = matches.first else {
            let details = LocalAPIErrorDetails(
                viewID: view?.id,
                repository: target.repository,
                number: target.number,
                milestone: nil,
                cachedAt: nil,
                stale: nil
            )
            // Not here versus cannot tell: an incomplete collection may simply not have fetched it.
            return .failure(
                collectionComplete
                    ? .notFound(details: details)
                    : .dataUnavailable(details: details)
            )
        }

        let selected = SavedViewAPIItem(
            repository: match.repository,
            number: match.number,
            title: match.title,
            authorLogin: match.authorLogin,
            url: match.url,
            stage: match.stage,
            primaryActor: match.primaryActor,
            blockers: match.blockers,
            updatedAt: match.updatedAt,
            detail: detail()
        )
        return .success(SavedViewAPIViewQuery(
            view: view,
            generatedAt: generatedAt,
            items: [selected],
            // The whole view is still the whole view; this request matched exactly one PR.
            viewTotalCount: viewTotalCount,
            matchedCount: 1,
            truncated: false,
            incompleteSources: incompleteSources
        ))
    }
}

struct SavedViewQuery: Equatable, Sendable {
    var viewID: String?
    var query: String?
    /// Raw filter tokens. Parsing lives in the app: the wire layer must not need the app's
    /// enums, because the CLI compiles these types without them.
    var filters: [String]
    var detailLevel: SavedViewAPIDetailLevel
    var limit: Int
    var refresh: Bool
    var includeMerged: Bool
    var includeLocalNote: Bool
    var scope: SavedViewAPISearchScope
    /// Present only when the caller asked for one PR by name.
    var target: SavedViewPRTarget?
}

// MARK: - Detail budget

/// The size limits for one PR's heavy fields. Shared by every surface that can deliver them, so
/// the socket and MCP cannot disagree about what "capped" means.
enum SavedViewAPIDetailBudget {
    static let checkLimit = 20
    static let threadLimit = 10
    /// The ellipsis counts: a summary never exceeds this.
    static let threadSummaryLimit = 200

    /// One implementation, used by every surface. The ellipsis is part of the budget: asking for
    /// 200 characters means 200 including it, not 201 because the marker was added afterwards.
    static func trim(_ text: String, to limit: Int = threadSummaryLimit) -> String {
        let flattened = text
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
        guard flattened.count > limit else { return flattened }
        let budget = Swift.max(0, limit - 1)
        var body = String(flattened.prefix(budget))
        if let lastSpace = body.lastIndex(of: " "), !body[..<lastSpace].isEmpty {
            body = String(body[..<lastSpace])
        }
        return body + "…"
    }

    static func checks(_ all: [SavedViewAPICheck]) -> SavedViewAPICheckPage {
        SavedViewAPICheckPage(
            items: Array(all.prefix(checkLimit)),
            total: all.count,
            truncated: all.count > checkLimit
        )
    }

    /// A partial read: the items it confirmed are worth showing, but how many exist is unknown, so
    /// the total stays empty. Reporting the number shown would turn "we stopped early" into "there
    /// were this many".
    static func partialChecks(_ all: [SavedViewAPICheck]) -> SavedViewAPICheckPage {
        SavedViewAPICheckPage(items: Array(all.prefix(checkLimit)), total: nil, truncated: nil)
    }

    /// The source could not be read: no items, and no claim about how many there are.
    static func unreadChecks() -> SavedViewAPICheckPage {
        SavedViewAPICheckPage(items: [], total: nil, truncated: nil)
    }

    static func unreadThreads() -> SavedViewAPIThreadPage {
        SavedViewAPIThreadPage(items: [], total: nil, truncated: nil)
    }

    static func threads(_ all: [SavedViewAPIThread]) -> SavedViewAPIThreadPage {
        let trimmed = all.prefix(threadLimit).map {
            SavedViewAPIThread(path: $0.path, summary: trim($0.summary), url: $0.url)
        }
        return SavedViewAPIThreadPage(
            items: Array(trimmed),
            total: all.count,
            truncated: all.count > threadLimit
        )
    }
}

/// Where a single PR's heavy fields come from. The App holds them, so this is the one place that
/// attaches them, already capped: a list request can never carry them, and a detail answer never
/// carries more than the budget.
enum SavedViewAPIDetailBuilder {
    /// Each half is either a real (capped) page or an explicit "could not read". An empty page
    /// with `total: 0` would claim the PR has no checks, which is a different fact.
    /// `checks` is the whole answer, not a pre-trimmed one: this is the only place a budget is
    /// applied, so `total` and `truncated` describe what was actually available. Trimming before
    /// handing over here makes `total` equal the cap and `truncated` always false — a page that says
    /// "there were twenty" about a PR with fifty.
    ///
    /// `checksConfirmedOnly` says the capture was complete: what is here is all of it. A partial read
    /// that stopped after some checks still has those checks, and they are worth showing — but its
    /// total is unknown, so the page reports items with no total rather than a smaller one.
    static func detail(
        checks: [SavedViewAPICheck]?,
        threads: [SavedViewAPIThread]?,
        checksReadable: Bool = true,
        checksConfirmedOnly: Bool = true,
        threadsReadable: Bool = true
    ) -> SavedViewAPIPRDetail {
        var incomplete: [String] = []
        if !checksReadable { incomplete.append(SavedViewAPISources.ci) }
        if checksReadable, !checksConfirmedOnly { incomplete.append(SavedViewAPISources.ci) }
        if !threadsReadable { incomplete.append(SavedViewAPISources.reviewThreads) }

        let checkPage: SavedViewAPICheckPage
        if checksReadable {
            checkPage = checksConfirmedOnly
                ? SavedViewAPIDetailBudget.checks(checks ?? [])
                : SavedViewAPIDetailBudget.partialChecks(checks ?? [])
        } else {
            checkPage = SavedViewAPIDetailBudget.unreadChecks()
        }

        return SavedViewAPIPRDetail(
            checks: checkPage,
            threads: threadsReadable ? SavedViewAPIDetailBudget.threads(threads ?? []) : SavedViewAPIDetailBudget.unreadThreads(),
            incompleteSources: incomplete
        )
    }
}

// MARK: - Wire payloads

struct SavedViewAPISummary: Codable, Equatable, Sendable {
    let id: String
    let name: String
    /// `builtin` / `search` / `milestone`.
    let kind: String
    /// `personal` / `team_imported`.
    let scope: String
    let isPinned: Bool
    let isHidden: Bool
    /// nil means this view's membership could not be confirmed this round. A zero would claim
    /// "this view holds no PRs", which is a different fact.
    let totalCount: Int?
    let blockedCount: Int?
    let readyCount: Int?
    let lastSyncedAt: Date?
}

struct SavedViewAPIBlocker: Codable, Equatable, Sendable {
    let kind: String
    let isBlocking: Bool
    /// Kept on the wire so risk ranking and any client-side sort agree with the app's own.
    let severity: Int
    let count: Int?
    let since: Date?
}

/// A page of a list that the surface caps. `total` is what exists, `truncated` says the cap bit:
/// a reader can tell "this PR has 60 checks" from "this PR has 20".
struct SavedViewAPICheckPage: Codable, Equatable, Sendable {
    let items: [SavedViewAPICheck]
    /// nil when the source could not be read at all: that is not "there are none".
    let total: Int?
    let truncated: Bool?
}

struct SavedViewAPICheck: Codable, Equatable, Sendable {
    let name: String
    let status: String
    let url: URL?
}

struct SavedViewAPIThreadPage: Codable, Equatable, Sendable {
    let items: [SavedViewAPIThread]
    let total: Int?
    let truncated: Bool?
}

struct SavedViewAPIThread: Codable, Equatable, Sendable {
    let path: String
    let summary: String
    let url: URL?
}

/// The heavy half of one PR, present only when the caller asked for that one PR by name. The
/// listing surfaces never carry it.
struct SavedViewAPIPRDetail: Codable, Equatable, Sendable {
    let checks: SavedViewAPICheckPage
    let threads: SavedViewAPIThreadPage
    /// Sources that were unreadable when this detail was built. Non-empty means "no checks here"
    /// may mean "we could not look", not "there are none".
    let incompleteSources: [String]
}

struct SavedViewAPIItem: Codable, Equatable, Sendable {
    let repository: String
    let number: Int
    let title: String
    let authorLogin: String?
    let url: URL
    let stage: String
    let primaryActor: String
    let blockers: [SavedViewAPIBlocker]
    let updatedAt: Date
    /// Only for a single-PR detail answer.
    let detail: SavedViewAPIPRDetail?

    init(
        repository: String,
        number: Int,
        title: String,
        authorLogin: String?,
        url: URL,
        stage: String,
        primaryActor: String,
        blockers: [SavedViewAPIBlocker],
        updatedAt: Date,
        detail: SavedViewAPIPRDetail? = nil
    ) {
        self.repository = repository
        self.number = number
        self.title = title
        self.authorLogin = authorLogin
        self.url = url
        self.stage = stage
        self.primaryActor = primaryActor
        self.blockers = blockers
        self.updatedAt = updatedAt
        self.detail = detail
    }
}

struct SavedViewAPIViewQuery: Codable, Equatable, Sendable {
    let view: SavedViewAPISummary?
    /// When the app built this answer. The CLI cannot invent it: a digest rendered later must
    /// still say what day its data is from.
    let generatedAt: Date
    let items: [SavedViewAPIItem]
    /// The whole view, before filters and before the limit.
    let viewTotalCount: Int
    /// What the filters matched. `truncated` compares against this, never against the view.
    let matchedCount: Int
    let truncated: Bool
    /// Fixed order at the boundary: `SourceKind.allCases`, as strings.
    let incompleteSources: [String]
}

struct SavedViewAPIRisk: Codable, Equatable, Sendable {
    let kind: String
    let severity: Int
    let count: Int?
}

struct SavedViewAPIMilestone: Codable, Equatable, Sendable {
    let generatedAt: Date
    let repository: String?
    let title: String?
    let dueOn: Date?
    // One set of counters on both sides of the socket. `closedUnmergedCount` stays out of the
    // denominator, and no field here can be combined into the percentage Jonathan retired.
    // Each may be unknown on its own; nil means "not read this round", never zero.
    let mergedCount: Int?
    let openCount: Int?
    let closedUnmergedCount: Int?
    /// When this binding's counters were read, so an old reading says so. Additive: a reader that
    /// does not know the field ignores it, and a missing value means unknown. Never the PR
    /// snapshot's `lastSyncedAt` — that is a different read of different data.
    var fetchedAt: Date? = nil
    /// True when these counters are older than the app's freshness window. Display only: the
    /// numbers are still the last thing GitHub said, not a reason to hide them.
    var stale: Bool? = nil
    /// Whether this answer knows which PRs belong to the milestone at all.
    ///
    /// Optional, and **absent means unknown**: a reader that does not find it must not assume the
    /// lists below are complete. A milestone view's membership is normally unknowable here — it is
    /// a GitHub-side search, not one of the app's own sections — so `false` is the honest common
    /// answer, and it is why the counters can be returned without claiming anything about the PRs.
    var membershipKnown: Bool? = nil
    /// Keyed by stage name; a Swift enum key would encode as a pair array. Empty when
    /// `membershipKnown == false`, where empty means "not looked at", not "none".
    let stageCounts: [String: Int]
    /// At most three: severity descending, then count, then kind.
    let risks: [SavedViewAPIRisk]
    let blockingPrs: [SavedViewAPIItem]
    let incompleteSources: [String]
}

/// Markdown rendered by the app itself, from filtered but untruncated data. Everything a
/// summary needs — real merge times, milestone progress, the pre-limit total — is only available
/// where the data is, so the text is produced there and passed along verbatim.
struct SavedViewAPIDigest: Codable, Equatable, Sendable {
    let markdown: String
    let generatedAt: Date
    let template: String
}

struct SavedViewAPISearch: Codable, Equatable, Sendable {
    let generatedAt: Date
    /// Meaningful on its own only when `cacheComplete`. A cache-scoped count is not "how many
    /// PRs match on GitHub".
    let matchedCount: Int
    let items: [SavedViewAPIItem]
    let scope: String
    let cacheComplete: Bool
    let cachedAt: Date?
}

// MARK: - Errors

struct LocalAPIErrorDetails: Codable, Equatable, Sendable {
    let viewID: String?
    let repository: String?
    /// Names the PR a detail request was about, so the caller can say which one was missing.
    let number: Int?
    let milestone: String?
    let cachedAt: Date?
    let stale: Bool?
    /// Phase 2 (contract v2.10 §5.3). The file's revision at the moment a write was refused, so
    /// a caller can retry once with it instead of re-reading and guessing. Optional and
    /// additive: an older decoder simply never sees it.
    let revision: UInt64?

    init(
        viewID: String?,
        repository: String?,
        number: Int? = nil,
        milestone: String?,
        cachedAt: Date?,
        stale: Bool?,
        revision: UInt64? = nil
    ) {
        self.viewID = viewID
        self.repository = repository
        self.number = number
        self.milestone = milestone
        self.cachedAt = cachedAt
        self.stale = stale
        self.revision = revision
    }
}

// MARK: - Validation

enum SavedViewAPIRequestFailure: Error, Equatable {
    case invalidRequest(String)
    case invalidFilter(String)
    /// The view (or the milestone) is not known here.
    case notFound(details: LocalAPIErrorDetails)
    /// The data exists only in the cache, or not at all; `details` says which.
    case dataUnavailable(details: LocalAPIErrorDetails)
}

enum SavedViewAPIRequests {

    /// Parses a `views_list` request.
    static func listRequest(from request: LocalAPIRequest) -> Result<String?, SavedViewAPIRequestFailure> {
        let kind = request.viewKind?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let kind, !kind.isEmpty else { return .success(nil) }
        // The wire's own vocabulary, spelled here so this file needs no app model.
        let allowed = ["all", "builtin", "search", "milestone"]
        guard allowed.contains(kind) else {
            return .failure(.invalidRequest("Unknown view kind: \(kind)"))
        }
        return .success(kind == "all" ? nil : kind)
    }

    /// Parses a `view_query` or `prs_search` request.
    static func query(
        from request: LocalAPIRequest,
        surface: SavedViewAPISurface,
        mode: SavedViewQueryMode = .queryView,
        defaultScope: SavedViewAPISearchScope = .cacheOnly
    ) -> Result<SavedViewQuery, SavedViewAPIRequestFailure> {
        let rawViewID = request.viewID?.trimmingCharacters(in: .whitespacesAndNewlines)
        let viewID = (rawViewID?.isEmpty ?? true) ? nil : rawViewID
        let rawQuery = request.query?.trimmingCharacters(in: .whitespacesAndNewlines)
        let query = (rawQuery?.isEmpty ?? true) ? nil : rawQuery

        switch mode {
        case .queryView:
            // Exactly one subject: neither means "return everything", both means the caller has
            // not decided what it is asking for. Both are mistakes, not defaults.
            guard (viewID != nil) != (query != nil) else {
                return .failure(.invalidRequest("view_query requires exactly one of 'viewID' or 'query'."))
            }
        case .search:
            guard query != nil, viewID == nil else {
                return .failure(.invalidRequest("prs_search requires 'query' and no 'viewID'."))
            }
        }

        // Filters travel as the tokens the caller typed; the app parses and validates them,
        // and an unknown token is still `invalid_filter` on the wire.
        let filters = request.filters ?? []

        // A named PR is all-or-nothing, and its number must be a real one. Half a target would
        // otherwise silently fall back to "whatever the view returns first".
        let rawRepository = request.repository?.trimmingCharacters(in: .whitespacesAndNewlines)
        let repository = (rawRepository?.isEmpty ?? true) ? nil : rawRepository
        let target: SavedViewPRTarget?
        switch (repository, request.number) {
        case (nil, nil):
            target = nil
        case (let repository?, let number?):
            guard number > 0 else {
                return .failure(.invalidRequest("A PR target needs a positive 'number'."))
            }
            target = SavedViewPRTarget(repository: repository, number: number)
        default:
            return .failure(.invalidRequest("A PR target needs both 'repository' and 'number'."))
        }

        let detailLevel: SavedViewAPIDetailLevel
        if let raw = request.detailLevel {
            guard let parsed = SavedViewAPIDetailLevel(rawValue: raw) else {
                return .failure(.invalidRequest("Unknown detailLevel: \(raw)"))
            }
            detailLevel = parsed
        } else {
            detailLevel = .compact
        }

        if detailLevel == .full && target == nil {
            // Heavy fields belong to one PR, never to a list: that is what keeps a listing
            // answer inside a context budget.
            return .failure(.invalidRequest("detailLevel 'full' requires a single PR target."))
        }

        let scope: SavedViewAPISearchScope
        if let raw = request.scope {
            guard let parsed = SavedViewAPISearchScope(rawValue: raw) else {
                return .failure(.invalidRequest("Unknown scope: \(raw)"))
            }
            scope = parsed
        } else {
            scope = defaultScope
        }

        return .success(SavedViewQuery(
            viewID: (viewID?.isEmpty ?? true) ? nil : viewID,
            query: (query?.isEmpty ?? true) ? nil : query,
            filters: filters,
            detailLevel: detailLevel,
            limit: surface.clamp(limit: request.limit),
            refresh: request.refresh ?? false,
            includeMerged: request.includeMerged ?? false,
            includeLocalNote: request.includeLocalNote ?? false,
            scope: scope,
            target: target
        ))
    }

    /// Parses `milestone_summary`: a tracked view, or an ad-hoc `owner/repo:title` lookup.
    static func milestone(
        from request: LocalAPIRequest,
        surface: SavedViewAPISurface
    ) -> Result<SavedViewQuery, SavedViewAPIRequestFailure> {
        let viewID = request.viewID?.trimmingCharacters(in: .whitespacesAndNewlines)
        let milestone = request.milestone?.trimmingCharacters(in: .whitespacesAndNewlines)
        let repository = request.repository?.trimmingCharacters(in: .whitespacesAndNewlines)

        if let viewID, !viewID.isEmpty {
            return .success(SavedViewQuery(
                viewID: viewID,
                query: nil,
                filters: .init(),
                detailLevel: .compact,
                limit: surface.clamp(limit: request.limit),
                refresh: request.refresh ?? false,
                includeMerged: request.includeMerged ?? false,
                includeLocalNote: request.includeLocalNote ?? false,
                scope: .cacheOnly
            ))
        }

        guard let repository, !repository.isEmpty, repository.contains("/"),
              let milestone, !milestone.isEmpty else {
            return .failure(.invalidRequest("milestone_summary requires 'viewID', or 'repository' and 'milestone'."))
        }

        return .success(SavedViewQuery(
            viewID: nil,
            query: "\(repository):\(milestone)",
            filters: .init(),
            detailLevel: .compact,
            limit: surface.clamp(limit: request.limit),
            refresh: request.refresh ?? false,
            includeMerged: request.includeMerged ?? false,
            includeLocalNote: request.includeLocalNote ?? false,
            scope: .cacheOnly
        ))
    }

    /// Parses `view_digest`: a saved view plus a template, nothing else. Ad-hoc queries have no
    /// entry point in this version, so there is no title to invent.
    static func digest(
        from request: LocalAPIRequest,
        surface: SavedViewAPISurface
    ) -> Result<(
        viewID: String, template: SavedViewSummaryTemplate, includeMerged: Bool, limit: Int, refresh: Bool
    ), SavedViewAPIRequestFailure> {
        guard let viewID = request.viewID?.trimmingCharacters(in: .whitespacesAndNewlines),
              !viewID.isEmpty else {
            return .failure(.invalidRequest("view_digest requires 'viewID'."))
        }
        let rawTemplate = request.template ?? SavedViewSummaryTemplate.release.rawValue
        guard let template = SavedViewSummaryTemplate(rawValue: rawTemplate) else {
            return .failure(.invalidRequest("Unknown template: \(rawTemplate)"))
        }
        return .success((
            viewID: viewID,
            template: template,
            includeMerged: request.includeMerged ?? false,
            limit: surface.clamp(limit: request.limit),
            refresh: request.refresh ?? false
        ))
    }

    /// Stage counts and risks are derived from one item list so the numbers in a summary can
    /// never disagree with the list it was rendered from.
    static func stageCounts(for items: [SavedViewAPIItem]) -> [String: Int] {
        var counts: [String: Int] = [:]
        for item in items {
            counts[item.stage, default: 0] += 1
        }
        return counts
    }

    /// The three worst reasons, ordered by severity, then how many PRs carry them, then the kind
    /// name — the same tiebreak chain everywhere, so two runs never disagree.
    static func risks(from items: [SavedViewAPIItem], limit: Int = 3) -> [SavedViewAPIRisk] {
        var severityByKind: [String: Int] = [:]
        var countByKind: [String: Int] = [:]
        for item in items {
            for blocker in item.blockers where blocker.isBlocking {
                severityByKind[blocker.kind] = max(severityByKind[blocker.kind] ?? 0, blocker.severity)
                countByKind[blocker.kind] = (countByKind[blocker.kind] ?? 0) + 1
            }
        }
        return countByKind
            .map { SavedViewAPIRisk(kind: $0.key, severity: severityByKind[$0.key] ?? 0, count: $0.value) }
            .sorted { lhs, rhs in
                if lhs.severity != rhs.severity { return lhs.severity > rhs.severity }
                if (lhs.count ?? 0) != (rhs.count ?? 0) { return (lhs.count ?? 0) > (rhs.count ?? 0) }
                return lhs.kind < rhs.kind
            }
            .prefix(limit)
            .map { $0 }
    }

}
