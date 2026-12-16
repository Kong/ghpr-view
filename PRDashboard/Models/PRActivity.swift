import CryptoKit
import Foundation

// MARK: - Account identity

/// Identity of a monitored GitHub account.
///
/// The GraphQL endpoint plus viewer node ID is the authoritative identity. The login
/// is display/search metadata only: a login can be renamed or reused, so it must never
/// be used as a storage key or to decide which account an observation belongs to.
struct MonitorAccountKey: Hashable, Codable {
    /// Normalized GraphQL endpoint. Empty string means the default GitHub endpoint.
    let endpoint: String
    /// Stable viewer node ID reported by GitHub (e.g. "MDQ6VXNlcjE=").
    let viewerNodeID: String
    /// Login observed when the account was first bound. Display and search only.
    var login: String

    init(endpoint: String, viewerNodeID: String, login: String) {
        self.endpoint = MonitorAccountKey.normalize(endpoint)
        self.viewerNodeID = viewerNodeID
        self.login = login
    }

    static func normalize(_ endpoint: String) -> String {
        let trimmed = endpoint.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        if trimmed.hasSuffix("/") { return String(trimmed.dropLast()) }
        return trimmed
    }

    var displayName: String { login.isEmpty ? viewerNodeID : login }

    /// Two keys name the same account when their stable identity matches — normalized endpoint plus
    /// viewer node ID. `login` is display-only and can be renamed or reused, so it is deliberately
    /// excluded: comparing with `==` would treat a renamed login as a different account.
    func isSameAccount(as other: MonitorAccountKey) -> Bool {
        endpoint == other.endpoint && viewerNodeID == other.viewerNodeID
    }

    /// Fixed-length, case-canonical digest of the stable identity. Every account-scoped store — the
    /// activity history files, the notification ledger, the mute records — keys off this one value, so
    /// they can never disagree about which account a piece of state belongs to.
    ///
    /// It is a SHA-256 over an unambiguous encoding (endpoint, NUL, node ID), rendered as lowercase hex.
    /// A reversible encoding such as Base64 is not safe: distinct paths can encode to strings that
    /// differ only by letter case (`.../x/aaa` → `YWFh`, `.../x/aaG` → `YWFH`), which collide on a
    /// case-insensitive filesystem and after any lowercase normalization downstream. Hashing also keeps
    /// the name a fixed length so a long endpoint can never exceed the filename limit.
    var identityDigest: String {
        Self.sha256Hex("\(endpoint)\u{0}\(viewerNodeID)")
    }

    /// Filesystem-safe slug for the versioned store directory. It covers the full normalized endpoint,
    /// not just the host: two GraphQL paths on the same host can report the same viewer node ID and must
    /// not share one history file.
    var storageSlug: String {
        "account-\(identityDigest)"
    }

    /// The slug v1 used — host plus node ID only. Kept so an existing history can be adopted when its
    /// decoded account identity matches; never written to going forward.
    var legacyStorageSlug: String {
        let host = URL(string: endpoint)?.host ?? "github.com"
        let safeHost = host.lowercased().map { character -> Character in
            character.isLetter || character.isNumber ? character : "_"
        }
        let safeID = viewerNodeID.map { character -> Character in
            character.isLetter || character.isNumber ? character : "_"
        }
        return "\(String(safeHost))-\(String(safeID))"
    }

    /// Lowercase hex of the SHA-256 digest. Fixed length, case-canonical, and collision-safe for any
    /// pair of distinct inputs.
    static func sha256Hex(_ value: String) -> String {
        SHA256.hash(data: Data(value.utf8))
            .map { String(format: "%02x", $0) }
            .joined()
    }
}

// MARK: - Monitored PR

/// Why the monitor keeps observing a PR. Multiple origins are kept per PR instead of
/// collapsing into a single `PRCategory`, because the user can be the author of a PR
/// that also has a direct review request.
enum MonitorOrigin: String, Codable, CaseIterable {
    case authored
    case requested
    case assigned
    case reviewed
    case commented
    /// Explicitly tracked by the user from the activity UI.
    case explicit
}

/// Data sources observed per monitored PR. Each source is acquired, versioned and
/// checkpointed independently so one failing source never invalidates the others.
enum MonitorSourceKind: String, Codable, CaseIterable {
    case header
    case reviews
    case conversationComments
    case reviewThreads
    case reviewRequests
    case ci
}

struct MonitorIncompleteReason: Codable, Equatable {
    enum Kind: String, Codable {
        case missingNode
        case missingCursor
        case repeatedCursor
        case nonTerminatingEmptyPage
        case graphQLErrors
        case httpError
        case rateLimited
        case notAuthorized
        case identityMismatch
        case headChanged
        case sourceChanged
        case cancelled
        case superseded
        case unavailable
        /// The rollup answered without `isRequired`: the fields were rejected and the
        /// downgraded re-query could not tell optional checks from required ones. The
        /// checks themselves are readable, their requiredness is not.
        case requirednessUnavailable
    }

    let kind: Kind
    var statusCode: Int?
    var detail: String?
}

/// GitHub rejected a call because the token lacks a scope. `requiredAnyOf` means any
/// one listed scope would satisfy the query.
struct GitHubScopeDenial: Equatable {
    var requiredAnyOf: [String]
    var granted: [String]

    /// Collapsed warning text. Names the missing permission instead of `graphQLErrors`.
    var warningQualifier: String {
        String(localized: "missing scope: \(requiredAnyOf.joined(separator: " or "))")
    }

    var explanation: String {
        let grantedText = granted.joined(separator: ", ")
        if requiredAnyOf.count == 1, let only = requiredAnyOf.first {
            if grantedText.isEmpty {
                return String(localized: "Missing permission: \(only).")
            }
            return String(localized: "Missing permission: \(only). Current token: \(grantedText).")
        }
        let needed = requiredAnyOf.joined(separator: ", ")
        if grantedText.isEmpty {
            return String(localized: "Missing permission: one of \(needed).")
        }
        return String(localized: "Missing permission: one of \(needed). Current token: \(grantedText).")
    }

    static func parse(_ text: String) -> GitHubScopeDenial? {
        guard let required = scopeList(in: text, after: "requires one of the following scopes:") else {
            return nil
        }
        let granted = scopeList(in: text, after: "has only been granted the:") ?? []
        return GitHubScopeDenial(requiredAnyOf: required, granted: granted)
    }

    private static func scopeList(in text: String, after marker: String) -> [String]? {
        guard let markerRange = text.range(of: marker, options: .caseInsensitive) else { return nil }
        let tail = text[markerRange.upperBound...]
        guard let open = tail.firstIndex(of: "["),
              let close = tail[open...].firstIndex(of: "]") else {
            return nil
        }
        let scopes = tail[tail.index(after: open)..<close]
            .split(separator: ",")
            .compactMap { token -> String? in
                let unquoted = token
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                    .trimmingCharacters(in: CharacterSet(charactersIn: "'\""))
                return unquoted.isEmpty ? nil : unquoted
            }
        return scopes.isEmpty ? nil : scopes
    }
}

extension MonitorIncompleteReason {
    var scopeDenial: GitHubScopeDenial? {
        guard let detail else { return nil }
        return GitHubScopeDenial.parse(detail)
    }

    /// Qualifier shown in the collapsed observation warning.
    var warningQualifier: String {
        scopeDenial?.warningQualifier ?? kind.rawValue
    }

    /// Detail shown when the warning is expanded. Scope denials name the missing
    /// permission instead of repeating GitHub's raw paragraph.
    var warningDetail: String? {
        if let denial = scopeDenial {
            return denial.explanation
        }
        return detail
    }
}

/// A persisted, complete view of one source for one PR.
struct MonitorSourcePayload: Codable, Equatable {
    var header: MonitorHeaderSnapshot?
    var reviews: [MonitorReview]?
    /// GitHub's own answer to "which verdicts still stand", one per reviewer. `nil` when this
    /// build did not capture it; an empty array is a real answer ("nobody holds one").
    var latestOpinionatedReviews: [MonitorReview]?
    var conversationComments: [MonitorConversationComment]?
    var reviewThreads: [MonitorReviewThread]?
    var reviewRequests: MonitorReviewRequestSnapshot?
    var ci: MonitorCISnapshot?
    var followedRow: PullRequest?
}

struct MonitorHeaderSnapshot: Codable, Equatable {
    var state: PRState
    var isDraft: Bool
    var title: String
    var url: URL?
    var headOID: String?
    var baseRefName: String?
    var headRefName: String?
    var updatedAt: Date
    var isArchived: Bool?
    /// Raw `MergeableState` (`MERGEABLE`/`CONFLICTING`/`UNKNOWN`). `nil` on a snapshot
    /// captured before these fields existed; `UNKNOWN` means GitHub is still computing it.
    var mergeable: String?
    /// Raw `mergeStateStatus` (`CLEAN`/`BLOCKED`/`BEHIND`/`DIRTY`/`DRAFT`/`HAS_HOOKS`/
    /// `UNSTABLE`/`UNKNOWN`). Only used as a fallback when requiredness is unavailable.
    var mergeStateStatus: String?
    /// Raw `reviewDecision` (`APPROVED`/`CHANGES_REQUESTED`/`REVIEW_REQUIRED`), or `nil`
    /// when GitHub reports no decision at all.
    var reviewDecision: String?
    /// The PR's own `headRefOid`, so the captured head can be compared with the branch's
    /// without relying on any derived timeline.
    var headRefOID: String?
}

struct MonitorReview: Codable, Equatable, Identifiable {
    let id: String
    var author: String?
    var authorNodeID: String?
    /// Raw GitHub review state (APPROVED, CHANGES_REQUESTED, COMMENTED, DISMISSED).
    /// PENDING reviews are never stored here: they are not submitted reviews.
    var state: String
    var body: String
    var url: URL?
    var submittedAt: Date?
    var commitOID: String?

    var isDismissed: Bool { state == ReviewState.dismissed.rawValue }
}

struct MonitorConversationComment: Codable, Equatable, Identifiable {
    let id: String
    var author: String?
    var authorNodeID: String?
    var body: String
    var url: URL?
    var createdAt: Date
    var lastEditedAt: Date?
}

struct MonitorThreadComment: Codable, Equatable, Identifiable {
    let id: String
    /// Review that published this comment, when GitHub reports one.
    var reviewID: String?
    var author: String?
    var authorNodeID: String?
    var body: String
    var url: URL?
    var createdAt: Date
    var lastEditedAt: Date?
    /// Parent comment inside the same thread. nil for the thread root comment.
    var replyToID: String?
    var path: String?
    var line: Int?
}

struct MonitorReviewThread: Codable, Equatable, Identifiable {
    let id: String
    var isResolved: Bool
    /// Outdated is not resolved: an outdated thread can still be unresolved.
    var isOutdated: Bool
    var path: String?
    var line: Int?
    var comments: [MonitorThreadComment]

    var rootCommentID: String? { comments.first?.id }
}

struct MonitorReviewRequest: Codable, Equatable, Identifiable {
    enum TargetType: String, Codable {
        case user
        case team
    }

    let id: String
    var targetType: TargetType
    var login: String
    var nodeID: String?
    /// True when this request targets the monitored viewer directly.
    var isViewer: Bool
    var requestedAt: Date?
}

/// A `ReviewRequestedEvent` with a stable ID, used to detect a *new* re-request
/// instead of inferring one from an incomplete list diff.
struct MonitorReviewRequestEvent: Codable, Equatable, Identifiable {
    let id: String
    var targetType: MonitorReviewRequest.TargetType
    var login: String
    var nodeID: String?
    var isViewer: Bool
    var createdAt: Date
}

struct MonitorReviewRequestSnapshot: Codable, Equatable {
    var requests: [MonitorReviewRequest]
    var events: [MonitorReviewRequestEvent]
}

struct MonitorCheckRun: Codable, Equatable, Identifiable {
    enum Origin: String, Codable {
        case actionsJob
        case checkRun
        case statusContext
    }

    let id: String
    var origin: Origin
    var name: String
    var workflowName: String?
    var runID: String?
    var runAttempt: Int?
    var headOID: String?
    var status: String
    var conclusion: String?
    var url: URL?
    var startedAt: Date?
    var completedAt: Date?
    /// `nil` means "unknown", never "optional". For a check captured from the rollup
    /// with `isRequired` in the selection, it is always populated.
    var isRequired: Bool?
    /// The check run's REST identity, so REST Actions job detail can join this entry.
    /// Distinct from `id`, which stays the GraphQL node ID.
    var databaseID: Int?

    /// The check-run id an Actions job URL points at — `…/check-runs/123456`.
    ///
    /// The path component is read from the last path segment after dropping any query and trailing
    /// slash, and anything that is not a number is `nil`. Returning 0 on a parse failure would make
    /// "this job names no check run" and "this job matched check run 0" the same state, and the
    /// second does not exist.
    nonisolated static func checkRunDatabaseID(from url: URL?) -> Int? {
        guard let url else { return nil }
        // `URL.path` never carries the query string, so a `?…` suffix cannot reach the id here.
        var path = url.path
        while path.hasSuffix("/") { path.removeLast() }
        guard let last = path.split(separator: "/").last else { return nil }
        return Int(last)
    }

    var isFailure: Bool {
        guard let conclusion else { return false }
        return MonitorCheckRun.failureConclusions.contains(conclusion.uppercased())
    }

    var isSuccessful: Bool { conclusion?.uppercased() == "SUCCESS" }

    static let failureConclusions: Set<String> = [
        "FAILURE", "TIMED_OUT", "CANCELLED", "ACTION_REQUIRED", "STARTUP_FAILURE", "STALE",
    ]
}

struct MonitorCISnapshot: Codable, Equatable {
    var headOID: String?
    var checks: [MonitorCheckRun]
    /// The rollup's aggregate state, as GitHub reports it. Saved Views only uses it to
    /// fall back when requiredness is unknown; events and checkpoints ignore it.
    var rollupState: String?
}

// MARK: - CI requiredness for notification delivery

/// What the rollup said about one failed check. Two values and no more, because "unknown" is the
/// absence of a value: guessing either way is how a required failure gets silenced, or an optional one
/// starts nagging. A rollup that omits `isRequired` is unknown even when it is `UNSTABLE` — that state
/// describes the merge, not this check's requiredness.
enum CIFailureRequiredness: Equatable, Sendable {
    /// GitHub said the check is required. It stays deliverable.
    case required
    /// The rollup answered `isRequired: false` for this check.
    case optional
}

enum CIFailureClassification {
    /// Classifies one recorded CI failure against the capture the same pass already made for Saved
    /// Views. This never issues a request: a missing or ambiguous capture is `nil` — unknown — and the
    /// caller keeps the failure deliverable.
    ///
    /// The event names the check the monitor saw. A GraphQL check run or status context keeps its node
    /// id (`check-…`, `status-…`), which is the rollup entry's own id.
    ///
    /// An Actions job carries `job-<REST job id>`, and that number is **not** a check-run id. The job
    /// itself is read separately from the rollup and lives only in this pass's full `.ci` observation
    /// (`observationChecks`); the Saved Views capture's `checks` hold just the standalone GraphQL checks
    /// and statuses. So a job resolves in two hops — job id → that job's check-run id (parsed from its
    /// `check_run_url`, the entry's `databaseID`) in the observation → the rollup entry with the same
    /// check-run id for the same head in the capture — and any hop with zero or several candidates is
    /// unknown, not a guess. `observationChecks` must be the same-round, same-head, complete `.ci`
    /// observation for this pull request; a nil or mismatched head still leaves the answer unknown.
    static func requiredness(
        checkID: String?,
        headOID: String?,
        capture: MonitorCICapture?,
        observationChecks: [MonitorCheckRun]?
    ) -> CIFailureRequiredness? {
        guard let capture,
              let headOID, !headOID.isEmpty,
              let captureHead = capture.headOID, !captureHead.isEmpty,
              captureHead == headOID else { return nil }
        let entries = capture.evaluationChecks.filter { entry in
            guard let entryHead = entry.headOID else { return true }
            return entryHead == headOID
        }
        let sameHeadChecks = (observationChecks ?? []).filter { check in
            guard let checkHead = check.headOID else { return true }
            return checkHead == headOID
        }
        guard let entry = matchedEntry(checkID: checkID, in: entries, observationChecks: sameHeadChecks) else { return nil }
        switch entry.isRequired {
        case .some(true):
            return .required
        case .some(false):
            return .optional
        case .none:
            return nil
        }
    }

    private static func matchedEntry(
        checkID: String?,
        in entries: [MonitorCheckRun],
        observationChecks: [MonitorCheckRun]
    ) -> MonitorCheckRun? {
        guard let checkID, !checkID.isEmpty else { return nil }
        if checkID.hasPrefix("job-") {
            // First hop: `job-<REST job id>` names the job entry in the observation. Its `databaseID`
            // is the check-run id parsed from that job's `check_run_url`.
            let jobsByID = observationChecks.filter { $0.origin == .actionsJob && $0.id == checkID }
            guard jobsByID.count == 1, let checkRunID = jobsByID[0].databaseID else { return nil }
            // A re-run leaves several jobs pointing at one check run; then no job may borrow the entry
            // because it could describe another attempt.
            let claimants = observationChecks.filter { $0.origin == .actionsJob && $0.databaseID == checkRunID }
            guard claimants.count == 1 else { return nil }
            // Second hop: the rollup entry whose check-run id matches, for the same head. Only a check
            // run: a status context that happened to carry the same number is a different kind of check
            // and must not answer for the job.
            let matches = entries.filter { $0.origin == .checkRun && $0.databaseID == checkRunID }
            return matches.count == 1 ? matches[0] : nil
        }
        let matches = entries.filter { $0.id == checkID }
        return matches.count == 1 ? matches[0] : nil
    }
}

/// Result of acquiring one source: either a complete snapshot or an explicit reason
/// why the source is not complete. Incomplete sources never advance a checkpoint.
struct MonitorSourceObservation: Codable, Equatable {
    let source: MonitorSourceKind
    var isComplete: Bool
    var incompleteReason: MonitorIncompleteReason?
    /// Present only when `isComplete`.
    var payload: MonitorSourcePayload?
    var observedAt: Date
}

struct MonitorPRObservation: Codable, Equatable {
    let prNodeID: String
    var reference: PullRequestReference
    var observations: [MonitorSourceObservation]
    /// Head OID captured while acquiring, used to reject results that arrive after
    /// the PR moved on.
    var capturedHeadOID: String?
    var capturedAt: Date

    func observation(for source: MonitorSourceKind) -> MonitorSourceObservation? {
        observations.first { $0.source == source }
    }
}

/// Discovery coverage per origin search. Search only discovers; it never deletes.
struct MonitorDiscoveryCoverage: Codable, Equatable {
    struct QueryResult: Codable, Equatable {
        var origin: MonitorOrigin
        var isComplete: Bool
        var incompleteReason: MonitorIncompleteReason?
        var referenceCount: Int
    }

    var queries: [QueryResult]
    var attemptedAt: Date

    var isComplete: Bool { queries.allSatisfy(\.isComplete) }
    var incompleteOrigins: [MonitorOrigin] { queries.filter { !$0.isComplete }.map(\.origin) }
}

// MARK: - Committed checkpoints

/// Compact, body-free record of the last complete observation of one source. Only
/// what event derivation needs is stored: bodies would make the store grow without
/// bound on busy PRs, and mention detection is evaluated on the fresh payload.
struct CheckpointReview: Codable, Equatable {
    let id: String
    var author: String?
    var authorNodeID: String?
    var state: String
    var submittedAt: Date?
    var commitOID: String?
}

struct CheckpointComment: Codable, Equatable {
    let id: String
    var author: String?
    var authorNodeID: String?
    var isBot: Bool
    var createdAt: Date
    var lastEditedAt: Date?
    /// Whether this comment directly mentions the monitored viewer.
    var mentionsViewer: Bool
}

struct CheckpointThread: Codable, Equatable {
    let id: String
    var isResolved: Bool
    var isOutdated: Bool
    var path: String?
    var line: Int?
    /// Comment IDs in thread order.
    var commentIDs: [String]
    var rootAuthorNodeID: String?
    /// Every distinct comment author in the thread, used for "my thread" relevance.
    var participantNodeIDs: [String]
}

struct CheckpointReviewRequests: Codable, Equatable {
    var requestIDs: [String]
    var eventIDs: [String]
}

struct CheckpointCheck: Codable, Equatable {
    let id: String
    var origin: MonitorCheckRun.Origin
    var name: String
    var runID: String?
    var runAttempt: Int?
    var headOID: String?
    var status: String
    var conclusion: String?
    var url: URL?

    var isFailed: Bool {
        guard let conclusion else { return false }
        return MonitorCheckRun.failureConclusions.contains(conclusion.uppercased())
    }

    var isSuccessful: Bool { conclusion?.uppercased() == "SUCCESS" }
}

struct CheckpointCI: Codable, Equatable {
    var headOID: String?
    var checks: [CheckpointCheck]
}

struct MonitorSourceCheckpoint: Codable, Equatable {
    var header: MonitorHeaderSnapshot?
    var reviews: [CheckpointReview]?
    var conversationComments: [CheckpointComment]?
    var threads: [CheckpointThread]?
    var reviewRequests: CheckpointReviewRequests?
    var ci: CheckpointCI?
}

struct MonitoredPR: Codable, Equatable {
    let prNodeID: String
    var reference: PullRequestReference
    var origins: Set<MonitorOrigin>
    var isExplicitlyTracked: Bool
    /// Event kinds to watch when explicitly tracked. nil means "use defaults".
    var trackedEventKinds: Set<PRActivityEventKind>?
    /// Last lifecycle state confirmed by a complete header snapshot.
    var lifecycle: PRState
    var title: String
    var url: URL?
    var followedRow: PullRequest?
    var headOID: String?
    var discoveredAt: Date
    var lastObservedAt: Date
    var lastCompleteObservationAt: Date?
    /// Per-source change sequence, keyed by `MonitorSourceKind.rawValue`. Incremented
    /// inside the same transaction that commits new events for that source.
    var sourceSequences: [String: Int]
    /// Sources whose last acquisition did not complete, with the reason to display.
    var unhealthySources: [String: MonitorIncompleteReason]
    /// Last committed complete observation per source, keyed by `MonitorSourceKind.rawValue`.
    var checkpoints: [String: MonitorSourceCheckpoint]

    init(
        prNodeID: String,
        reference: PullRequestReference,
        origins: Set<MonitorOrigin>,
        isExplicitlyTracked: Bool = false,
        trackedEventKinds: Set<PRActivityEventKind>? = nil,
        lifecycle: PRState = .open,
        title: String = "",
        url: URL? = nil,
        headOID: String? = nil,
        followedRow: PullRequest? = nil,
        discoveredAt: Date,
        lastObservedAt: Date,
        lastCompleteObservationAt: Date? = nil,
        sourceSequences: [String: Int] = [:],
        unhealthySources: [String: MonitorIncompleteReason] = [:],
        checkpoints: [String: MonitorSourceCheckpoint] = [:]
    ) {
        self.prNodeID = prNodeID
        self.reference = reference
        self.origins = origins
        self.isExplicitlyTracked = isExplicitlyTracked
        self.trackedEventKinds = trackedEventKinds
        self.lifecycle = lifecycle
        self.title = title
        self.url = url
        self.headOID = headOID
        self.followedRow = followedRow
        self.discoveredAt = discoveredAt
        self.lastObservedAt = lastObservedAt
        self.lastCompleteObservationAt = lastCompleteObservationAt
        self.sourceSequences = sourceSequences
        self.unhealthySources = unhealthySources
        self.checkpoints = checkpoints
    }

    func checkpoint(for source: MonitorSourceKind) -> MonitorSourceCheckpoint? {
        checkpoints[source.rawValue]
    }

    mutating func setCheckpoint(_ checkpoint: MonitorSourceCheckpoint, for source: MonitorSourceKind) {
        checkpoints[source.rawValue] = checkpoint
    }

    func sequence(for source: MonitorSourceKind) -> Int {
        sourceSequences[source.rawValue] ?? 0
    }

    mutating func setSequence(_ value: Int, for source: MonitorSourceKind) {
        sourceSequences[source.rawValue] = value
    }

    func unhealthyReason(for source: MonitorSourceKind) -> MonitorIncompleteReason? {
        unhealthySources[source.rawValue]
    }

    mutating func setUnhealthy(_ reason: MonitorIncompleteReason?, for source: MonitorSourceKind) {
        if let reason {
            unhealthySources[source.rawValue] = reason
        } else {
            unhealthySources.removeValue(forKey: source.rawValue)
        }
    }
}

// MARK: - Events

enum PRActivityEventKind: String, Codable, CaseIterable {
    case reviewSubmitted
    case reviewDismissed
    case reviewCommentAdded
    case threadReplyAdded
    case threadResolved
    case threadReopened
    case conversationCommentAdded
    case conversationCommentEdited
    case reviewRequested
    case pushedNewCommit
    case prClosed
    case prMerged
    case prReopened
    case directMention
    case ciCheckFailed
    case ciCheckRecovered
    case ciCheckRerunStarted

    /// Kinds that can never on their own qualify as an actionable item.
    var isStatusOnly: Bool {
        switch self {
        case .ciCheckRecovered, .ciCheckRerunStarted:
            return true
        default:
            return false
        }
    }
}

/// The PR revision an event belongs to. Used to expire action items whose revision
/// was replaced, and to decide whether a later observation still applies.
struct PRActivityRevision: Codable, Equatable {
    var headOID: String?
    var reviewID: String?
    var threadID: String?
    var commentID: String?
    var runID: String?
    var runAttempt: Int?
    var checkID: String?

    static let empty = PRActivityRevision()

    init(
        headOID: String? = nil,
        reviewID: String? = nil,
        threadID: String? = nil,
        commentID: String? = nil,
        runID: String? = nil,
        runAttempt: Int? = nil,
        checkID: String? = nil
    ) {
        self.headOID = headOID
        self.reviewID = reviewID
        self.threadID = threadID
        self.commentID = commentID
        self.runID = runID
        self.runAttempt = runAttempt
        self.checkID = checkID
    }
}

struct PRActivityEvent: Codable, Equatable, Identifiable {
    /// Stable identity: source identity + the source change sequence that produced it.
    /// A repeated complete snapshot produces no new sequence, therefore no new event.
    let id: String
    /// Identity of the underlying source object, e.g. "reviews:<reviewID>:DISMISSED".
    let identityKey: String
    let kind: PRActivityEventKind
    let prNodeID: String
    let reference: PullRequestReference
    let actor: String?
    let actorNodeID: String?
    /// True when the monitored viewer performed the action; such events never notify.
    let isFromViewer: Bool
    /// True when the affected source object belongs to the viewer (for example the
    /// viewer's own review was dismissed, or the viewer's thread got a reply). This is
    /// what makes an event relevant even though somebody else performed it.
    let subjectIsViewer: Bool
    let isBotActor: Bool
    let containsDirectMention: Bool
    let occurredAt: Date
    let url: URL?
    let revision: PRActivityRevision
    /// Source change sequence this event was derived from, persisted with the event.
    let sourceChangeSequence: Int

    static func identity(
        prNodeID: String,
        identityKey: String,
        sequence: Int
    ) -> String {
        "\(prNodeID)|\(identityKey)|\(sequence)"
    }
}

// MARK: - Action items

/// Why an event concerns the user. Recorded without any AI judgement.
enum PRActionReason: String, Codable, CaseIterable {
    case authoredPRReviewFeedback
    case authoredPRCIFailure
    case authoredPRDirectMention
    case myApprovalDismissed
    case myThreadReply
    case myThreadResolved
    case myReviewNeedsRereview
    case reviewRequestedDirectly
    case explicitlyTracked
    case pullRequestMerged
}

/// Suggested manual action. Never executed automatically.
enum PRActionKind: String, Codable {
    case reviewFeedback
    case fixCI
    case respondToMention
    case reReview
    case resolveThread
    case confirmCI
    case acknowledgeMerge
    case review
}

enum PRActionState: String, Codable {
    case open
    case handled
    case snoozed
    case superseded
    case recovered
    case rerunInProgress
}

struct PRActionItem: Codable, Equatable, Identifiable {
    let id: String
    let prNodeID: String
    var reference: PullRequestReference
    /// Reasons merged into this item (a single PR can be action-worthy for several reasons).
    var reasons: [PRActionReason]
    var actionKinds: [PRActionKind]
    var eventIDs: [String]
    var revision: PRActivityRevision
    var state: PRActionState
    var createdAt: Date
    var stateUpdatedAt: Date
    var snoozedUntil: Date?
    /// Event IDs that were visible when the user marked this handled/snoozed.
    /// Later events always produce a new item, so handling never hides new work.
    var coveredEventIDs: [String]
    /// Evidence links derived from the covered events.
    var evidenceURLs: [URL]

    /// Events that arrived after the user has already handled or snoozed this item.
    var pendingEventIDs: [String] {
        let covered = Set(coveredEventIDs)
        return eventIDs.filter { !covered.contains($0) }
    }

    /// True while this item still needs the user's attention. A snoozed item comes
    /// back only after its snooze expires, and only when new events are not pending
    /// (a new event reopens the item immediately: snoozing covers the shown version).
    func isActionable(now: Date) -> Bool {
        switch state {
        case .open:
            return true
        case .snoozed:
            guard let snoozedUntil else { return true }
            return snoozedUntil <= now
        case .handled, .superseded, .recovered, .rerunInProgress:
            return false
        }
    }
}

// MARK: - Digest

enum DigestChannel: String, Codable, CaseIterable {
    case macOS
    case slack
}

enum DigestDeliveryStatus: String, Codable {
    case pending
    case sending
    case delivered
    case failed
    /// Request may or may not have been received (timeout / crash during send).
    case unknown
    /// The events no longer need attention, so this delivery must not be sent or retried.
    case superseded
}

struct DigestReceipt: Codable, Equatable {
    var channelID: String?
    var workspace: String?
    var messageTimestamp: String?
    var recipientUserID: String?
}

struct DigestDelivery: Codable, Equatable {
    var channel: DigestChannel
    var status: DigestDeliveryStatus
    var attemptedAt: Date?
    var completedAt: Date?
    var receipt: DigestReceipt?
    var failureMessage: String?
    /// Binding of the target this batch was created for. A batch is never delivered to
    /// a different workspace/recipient after a configuration or account switch.
    var targetWorkspace: String?
    var targetUserID: String?
}

struct DigestEntry: Codable, Equatable, Identifiable {
    var id: String { prNodeID }
    let prNodeID: String
    let reference: PullRequestReference
    let title: String
    var reasons: [PRActionReason]
    var actionKinds: [PRActionKind]
    var changeKinds: [PRActivityEventKind]
    var eventCount: Int
    var actionItemIDs: [String]
    var evidenceURLs: [URL]
}

struct DigestBatch: Codable, Equatable, Identifiable {
    let id: String
    let createdAt: Date
    var entries: [DigestEntry]
    var coveredEventIDs: [String]
    var coveredActionItemIDs: [String]
    var omittedEntryCount: Int
    var deliveries: [DigestDelivery]

    func delivery(for channel: DigestChannel) -> DigestDelivery? {
        deliveries.first { $0.channel == channel }
    }
}

/// Persisted scheduler state for the global digest window.
struct DigestSchedulerState: Codable, Equatable {
    var lastAutoDigestAt: Date?
    var lastAutoDigestBatchID: String?
    /// Event IDs already included in an automated digest, so the same work is not
    /// re-announced while it stays open.
    var announcedEventIDs: [String]
    /// Batches whose delivery outcome is not fully known and that the user can inspect.
    var batches: [DigestBatch]

    static let empty = DigestSchedulerState(
        lastAutoDigestAt: nil,
        lastAutoDigestBatchID: nil,
        announcedEventIDs: [],
        batches: []
    )
}

// MARK: - Aggregate state

/// Everything the monitor persists for one account.
struct PRActivityAccountState: Codable, Equatable {
    var schemaVersion: Int
    var account: MonitorAccountKey
    var monitoredPRs: [MonitoredPR]
    /// Activity history. Never pruned by marking something handled.
    var events: [PRActivityEvent]
    var actionItems: [PRActionItem]
    var digest: DigestSchedulerState
    /// Coverage of the most recent discovery pass, keyed per origin search.
    var discoveryCoverage: MonitorDiscoveryCoverage?
    /// Source events this account's own CI captures proved are non-required failures. Persisted so a
    /// later batch, an automatic or manual retry, and a recovered pending batch all read the same
    /// decision after the capture that proved it is gone. An event that was never proved simply stays
    /// out of this set, which keeps it deliverable.
    ///
    /// Optional rather than an empty set so a history written before this field existed still decodes:
    /// synthesized `Codable` decodes a missing key as nil for an `Optional`, and would throw — turning
    /// every existing checkpoint into a "corrupt file" — for anything else.
    var provenNonRequiredCIEventIDs: Set<String>?

    /// The decisions, empty when the field predates this build.
    var provenNonRequiredCI: Set<String> { provenNonRequiredCIEventIDs ?? [] }

    /// Stores the decisions, writing "nothing proven" as nil so the file does not grow by an empty key.
    mutating func storeProvenNonRequiredCI(_ ids: Set<String>) {
        provenNonRequiredCIEventIDs = ids.isEmpty ? nil : ids
    }
    /// Set once the first complete observation per PR has silently established a baseline.
    var hasEstablishedBaseline: Bool
    var updatedAt: Date

    static let currentSchemaVersion = 1

    init(account: MonitorAccountKey, updatedAt: Date) {
        self.schemaVersion = PRActivityAccountState.currentSchemaVersion
        self.account = account
        self.monitoredPRs = []
        self.events = []
        self.actionItems = []
        self.digest = .empty
        self.discoveryCoverage = nil
        self.provenNonRequiredCIEventIDs = nil
        self.hasEstablishedBaseline = false
        self.updatedAt = updatedAt
    }

    func pr(_ prNodeID: String) -> MonitoredPR? {
        monitoredPRs.first { $0.prNodeID == prNodeID }
    }

    /// Items that still need attention at `now` (open, or snoozed past its expiry).
    func actionableItems(now: Date) -> [PRActionItem] {
        actionItems.filter { $0.isActionable(now: now) }
    }
}
