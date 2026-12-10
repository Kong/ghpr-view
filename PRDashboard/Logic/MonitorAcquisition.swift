import Foundation

/// Viewer identity reported by GitHub. The node ID is the authoritative account
/// identity used by `MonitorAccountKey`; the login is display/search only.
struct MonitorViewerIdentity: Codable, Equatable {
    let nodeID: String
    let login: String
    let databaseID: Int?
}

/// Which discovery searches to run. Each search only discovers PRs; it never removes
/// a PR from monitoring (removal is decided by lifecycle observations, not by search).
struct MonitorDiscoveryScope: Equatable {
    var includeAuthored: Bool
    var includeAssigned: Bool
    var includeRequested: Bool
    var includeReviewed: Bool
    var includeCommented: Bool

    static let all = MonitorDiscoveryScope(
        includeAuthored: true,
        includeRequested: true,
        includeReviewed: true,
        includeCommented: true
    )

    init(
        includeAuthored: Bool = true,
        includeAssigned: Bool = true,
        includeRequested: Bool = true,
        includeReviewed: Bool = true,
        includeCommented: Bool = true
    ) {
        self.includeAuthored = includeAuthored
        self.includeAssigned = includeAssigned
        self.includeRequested = includeRequested
        self.includeReviewed = includeReviewed
        self.includeCommented = includeCommented
    }
}

struct MonitorDiscoveryOutcome: Equatable {
    struct DiscoveredReference: Equatable {
        var prNodeID: String
        var reference: PullRequestReference
        var title: String
        var url: URL?
        var lifecycle: PRState
        var headOID: String?
        var updatedAt: Date
        var origins: Set<MonitorOrigin>
    }

    var discovered: [DiscoveredReference]
    var coverage: MonitorDiscoveryCoverage
}

/// Result of one acquisition pass over a set of PRs. Sources that could not be read
/// completely are reported as incomplete instead of being silently truncated.
/// What Saved Views needs from the CI read, kept separate from
/// `MonitorSourceObservation` so a field-level error on `isRequired` never decides
/// whether the existing monitor's CI write happens.
struct MonitorCICapture: Codable, Equatable {
    var prNodeID: String
    /// The head the checks below belong to. A capture only describes this revision.
    var headOID: String?
    /// The rollup's own aggregate state, for the fallback when requiredness is unknown.
    var rollupState: String?
    /// Checks as the monitor sees them: standalone checks plus status contexts, with
    /// workflow-backed runs left to the REST jobs read.
    var checks: [MonitorCheckRun]
    /// Every rollup entry, workflow-backed runs included. Populated only from pages read
    /// with `isRequired`; entries from a downgraded page keep `isRequired == nil`.
    var evaluationChecks: [MonitorCheckRun]
    /// Set when this capture is incomplete for Saved Views. `nil` means every evaluation
    /// entry carries its requiredness and the read finished.
    var incompleteReason: MonitorIncompleteReason?
    /// True when at least one page had to be read without `isRequired`. Tracked apart from
    /// `incompleteReason` because a read can be hit by both a rejected field and a failure.
    var requirednessUnavailable: Bool = false

    /// The values were read; only which of them are required could not be established.
    /// A diagnostic, not a failed read: the numbers and the checks are all here.
    ///
    /// This is the single derivation of that fact. Four places consume it — the load's
    /// classification, the entry's freshness, the engine's "CI unknown" test and the display
    /// — and they pull in opposite directions, so each writing its own comparison is how one
    /// of them ends up drifting.
    var requirednessDiagnostic: MonitorIncompleteReason? {
        if let reason = incompleteReason, reason.kind == .requirednessUnavailable { return reason }
        // A read can be both: rate limited on one page and downgraded on another, and then the
        // reason carries the rate limit while the requiredness is still unknown. Deriving this
        // from the reason alone dropped the warning exactly in that overlap, so the flag counts
        // too, reusing whatever detail the reason already has.
        guard requirednessUnavailable else { return nil }
        return MonitorIncompleteReason(
            kind: .requirednessUnavailable,
            statusCode: nil,
            detail: incompleteReason?.detail
        )
    }

    /// Everything the engine must treat as "this CI state is not trustworthy". Three
    /// disjuncts on purpose: `requirednessUnavailable` is redundant today — a capture with the
    /// flag set and another reason set already fails the first disjunct, and a capture with
    /// only the flag set carries it as `incompleteReason` — but it stops the conclusion from
    /// depending on how `Monitor.swift` builds `incompleteReason`.
    var ciUntrusted: Bool {
        incompleteReason != nil || requirednessDiagnostic != nil || requirednessUnavailable
    }
}

struct MonitorSnapshotOutcome: Equatable {
    var observations: [MonitorPRObservation]
    /// Per-PR CI captures for Saved Views, independent of the observations above.
    var captures: [MonitorCICapture] = []
    /// Per-PR Ready-for-review captures for Saved Views, keyed by `owner/repo#number`.
    ///
    /// Its own capture rather than a `MonitorSourceKind`: giving it a source kind would put it into
    /// `MonitorSourceKind.allCases` — the set that drives every pass' collection loop — and the
    /// monitor's own bookkeeping would then have to answer for a field it never reads. **Every**
    /// pass that is not empty, cancelled or deferred now issues this batch, whether or not a Saved
    /// Views view consumes the answer: it is one extra request per pass, not one per view. An
    /// absent key means this pass did not attempt it, which is a third state and not the same as a
    /// failed read.
    var readyForReview: [String: MonitorReadyForReviewCapture] = [:]
    /// Set when the pass stopped early for a global reason (for example exhausted rate
    /// limit headroom): the remaining PRs were not attempted at all.
    var deferralReason: MonitorIncompleteReason?

    static let empty = MonitorSnapshotOutcome(observations: [], deferralReason: nil)
}

/// What the Ready-timeline request said about one PR's current head.
///
/// Three states, and the difference between the last two is the whole point:
///
/// - **not attempted** — no entry in the outcome's dictionary;
/// - **answered** (`isComplete == true`) — the query finished and named this PR's head, so
///   `readyForReviewAt == nil` means "there is no draft→ready event", not "we did not look";
/// - **not answered** (`isComplete == false`) — the query failed, or its response was for another
///   head. The time is unknown, and a consumer must not fall back to the PR's creation time:
///   that turns "we could not see it" into an SLA start nobody observed.
struct MonitorReadyForReviewCapture: Equatable {
    /// The latest draft→ready time on this head. Only meaningful with `isComplete`.
    var readyForReviewAt: Date?
    /// The PR's creation time, from the same head-checked response. The engine uses it only when the
    /// query succeeded and found no event; `nil` there means no honest starting point exists, and
    /// the claim is skipped rather than measured from a moment nobody read.
    var createdAt: Date? = nil
    /// The query finished and answered the head this pass asked about.
    var isComplete: Bool
    /// Why not, when `isComplete` is false. Never set together with `isComplete`.
    var reason: MonitorIncompleteReason?
}

/// Read-only acquisition surface used by `PRActivityMonitor`.
///
/// Implementations must:
/// - reuse the existing token, URLSession, proxy and endpoint resolution;
/// - never write to GitHub and never start AI work;
/// - return `isComplete = false` with a reason for anything they could not read in
///   full (dropped node, missing/repeated cursor, GraphQL errors, HTTP failure,
///   rate limit, identity mismatch, or a head change during acquisition);
/// - attribute failures per PR and per source so one broken source never invalidates
///   the others.
protocol MonitorAcquisitionProviding: AnyObject {
    /// Current rate-limit headroom, shared with UI polling.
    var rateLimitHeadroom: RateLimitInfo { get }

    /// Resolves the authenticated viewer's stable identity.
    func fetchViewerIdentity() async throws -> MonitorViewerIdentity

    /// Discovers open PRs the viewer is involved in. Search is only a discovery
    /// mechanism: it never removes a PR from monitoring. Pagination must be split by
    /// created-at windows to work around the 1,000-result search cap, and incomplete
    /// coverage must be reported instead of silently dropping results.
    func fetchMonitorDiscovery(
        scope: MonitorDiscoveryScope
    ) async throws -> MonitorDiscoveryOutcome

    /// Acquires the requested sources for each PR, in full.
    func fetchMonitorObservations(
        for prs: [MonitoredPR],
        viewer: MonitorViewerIdentity,
        sources: Set<MonitorSourceKind>
    ) async -> MonitorSnapshotOutcome
}

/// Errors surfaced by `GitHubAPIClient.monitorExecuteGraphQL` and the monitor REST calls.
enum MonitorTransportError: Error {
    /// GraphQL errors, with the response's `errors[].path` so a caller can tell which
    /// field was rejected instead of treating every error as a whole-response failure.
    case graphQLErrors([String], paths: [[String]])
    case http(Int)
    case unauthorized
    case rateLimited(reset: Date?)
    case network(Error)
    case invalidResponse
}

extension MonitorTransportError {
    /// Maps a transport failure onto the persisted "source is not complete" reason.
    var incompleteReason: MonitorIncompleteReason {
        switch self {
        case .graphQLErrors(let messages, _):
            return MonitorIncompleteReason(kind: .graphQLErrors, statusCode: nil, detail: messages.first)
        case .http(let statusCode):
            return MonitorIncompleteReason(kind: .httpError, statusCode: statusCode, detail: nil)
        case .unauthorized:
            return MonitorIncompleteReason(kind: .notAuthorized, statusCode: 401, detail: nil)
        case .rateLimited:
            return MonitorIncompleteReason(kind: .rateLimited, statusCode: 429, detail: nil)
        case .network(let error):
            return MonitorIncompleteReason(kind: .unavailable, statusCode: nil, detail: error.localizedDescription)
        case .invalidResponse:
            return MonitorIncompleteReason(kind: .unavailable, statusCode: nil, detail: nil)
        }
    }
}
