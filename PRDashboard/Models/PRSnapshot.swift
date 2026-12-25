import Foundation

// MARK: - Normalized snapshot (shared contract with Saved Views C collection)
//
// Contract: `#ghpr:eaa42484` (`prsnapshot-contract-v1.md` + Jonathan's four
// rulings at 13:34). These types are the input of `BlockerEngine`; the engine
// performs no I/O and reads no environment.
//
// Missing-value semantics:
// * `authorLogin == nil`               -> account unknown: never the viewer, and a
//                                         thread whose last speaker is unknown counts
//                                         as "waiting on the author".
// * `lastCommitPushedAt == nil`        -> the real push time is unavailable (today's
//                                         collection path always is), so a re-request
//                                         never flips responsibility. It does NOT hold
//                                         back an otherwise ready PR.
//                                         `headCommittedAt` is display only, never a
//                                         flip source: committer dates can be rewritten.
// * `latestChangesRequestedAt[r]`      -> only defined while reviewer `r`'s latest
//                                         verdict is still `.changesRequested`.
// * `timelineInspected`                -> whether the Ready-for-review timeline query
//                                         succeeded. false => the unassigned clock is
//                                         skipped (unknown, not zero).
// * `readyForReviewAt == nil` + inspected -> the PR never had a draft->ready event,
//                                         so the clock starts at `createdAt`.
// * `reviewDecision == nil`            -> fall back to `latestReviewerStates`.
// * `isRequired == nil`                -> only while `ci` is complete: fall back to
//                                         `mergeStateStatus`. An incomplete `ci` source
//                                         never invents a required check.
// * `checks == []`                     -> confirmed "no checks" only when `ci` is
//                                         complete; otherwise it is "not collected".
// * `incompleteSources`                -> per-source truth. `dataIncomplete` is derived
//                                         from the sources that affect the merge
//                                         decision; a thread gap never changes the CI
//                                         verdict, and neither can a PR be ready.

/// Which source a field came from. Completeness is tracked per source, never globally.
enum SourceKind: String, Codable, Sendable, CaseIterable {
    case header
    case reviews
    case conversationComments
    case reviewThreads
    case reviewRequests
    case ci
    case timeline
}

/// One reviewer's latest effective verdict (`latestOpinionatedReviews`).
struct ReviewerVerdict: Equatable, Codable, Sendable {
    var state: PRReviewDecision
    var submittedAt: Date?
    /// Commit the verdict was left on. Display/audit only: an OID difference alone
    /// does not prove the head changed after the rejection.
    var commitOID: String?

    init(state: PRReviewDecision, submittedAt: Date? = nil, commitOID: String? = nil) {
        self.state = state
        self.submittedAt = submittedAt
        self.commitOID = commitOID
    }
}

enum HumanActivitySource: String, Codable, Sendable {
    case commitPush = "commit_push"
    case comment
    case review
    case unknown
}

enum MergeableState: String, Codable, Sendable {
    case mergeable, conflicting, unknown
}

enum MergeStateStatus: String, Codable, Sendable {
    case clean, dirty, behind, blocked, unstable, draft, hasHooks, unknown
}

enum PRReviewDecision: String, Codable, Sendable {
    case approved, changesRequested, reviewRequired
}

enum CheckState: String, Codable, Sendable {
    case success, failure, error, pending, expected, neutral, skipped, cancelled, timedOut
}

struct CheckSnapshot: Equatable, Codable, Sendable {
    /// Dedupe key. The same name can appear on ten different checks.
    var id: String = ""
    var name: String
    var state: CheckState
    /// `nil` means the repository did not expose required-check metadata.
    var isRequired: Bool?
    var detailsURL: URL?
    var completedAt: Date?

    init(
        id: String = "",
        name: String,
        state: CheckState,
        isRequired: Bool? = nil,
        detailsURL: URL? = nil,
        completedAt: Date? = nil
    ) {
        self.id = id
        self.name = name
        self.state = state
        self.isRequired = isRequired
        self.detailsURL = detailsURL
        self.completedAt = completedAt
    }
}

struct ReviewThreadSnapshot: Equatable, Codable, Sendable {
    var id: String
    var isResolved: Bool = false
    var isOutdated: Bool = false
    /// Every comment in the thread comes from a bot. Collection decides this; the
    /// engine only honours the flag.
    var isBotOnly: Bool = false
    var lastCommentAuthor: String?
    var lastCommentAt: Date?
    var url: URL?

    init(
        id: String,
        isResolved: Bool = false,
        isOutdated: Bool = false,
        isBotOnly: Bool = false,
        lastCommentAuthor: String? = nil,
        lastCommentAt: Date? = nil,
        url: URL? = nil
    ) {
        self.id = id
        self.isResolved = isResolved
        self.isOutdated = isOutdated
        self.isBotOnly = isBotOnly
        self.lastCommentAuthor = lastCommentAuthor
        self.lastCommentAt = lastCommentAt
        self.url = url
    }
}

struct PRSnapshot: Equatable, Codable, Sendable {
    var repo: String = "SampleOrg/sampleorg"
    var number: Int = 1
    var state: PRState = .open
    var isDraft: Bool = false
    /// `nil` when the GraphQL author is null: account unknown, never guessed.
    var authorLogin: String?
    /// `nil` when no read supplied it. Epoch is not a stand-in: an unknown creation time would put
    /// every staleness calculation a half-century in the past and report it as fact.
    var createdAt: Date?
    /// Display only: nothing in `BlockerEngine` reads it, so the epoch default cannot become a
    /// conclusion. Do not start computing staleness from it — a bot bumping the PR is exactly the
    /// activity the field cannot distinguish from a person's, which is why `lastHumanActivityAt`
    /// exists. If a reader is ever added, make this optional first.
    var updatedAt: Date = Date(timeIntervalSince1970: 0)

    /// The PR's own head, so a batch result is provably bound to one commit.
    var headOID: String = ""
    /// Committer date of the head commit. Display only — never used for attribution.
    var headCommittedAt: Date?
    /// Real push time. The current collection path cannot provide it, so it stays
    /// `nil`; the flip branch exists for a future trustworthy source and for tests.
    var lastCommitPushedAt: Date?

    /// Last human activity: newest commit push and newest non-bot comment/review.
    /// Never the top-level `updatedAt` (bots keep bumping it). `nil` means the
    /// collector could not establish it, so staleness is simply not judged.
    var lastHumanActivityAt: Date?
    var lastHumanActivitySource: HumanActivitySource = .unknown

    /// Latest draft->ready transition, when the timeline query succeeded.
    var readyForReviewAt: Date?
    /// `false` => the Ready-for-review timeline query failed or was never sent.
    var timelineInspected: Bool = false

    /// When the PR was merged, or `nil`.
    ///
    /// Only meaningful for `state == .merged`: an open or closed PR has no merge time, and it must
    /// stay `nil` rather than borrow `closedAt`. The standup bucket "merged in the last 24h" skips
    /// a PR whose `mergedAt` is unknown — guessing a time there would put a PR in a bucket nobody
    /// can verify.
    var mergedAt: Date?

    /// When the wait for a review starts, or `nil` when there is no honest starting point.
    ///
    /// One rule, in one place. Two call sites need it — the hard "nobody picked this up" claim and
    /// the soft "waiting for review" item — and they pull in opposite directions if each writes its
    /// own `readyForReviewAt ?? createdAt`: the soft one has no blocking flag, so a fallback there
    /// reports a wait measured from creation without anything going red.
    ///
    /// The fallback is only valid when the timeline query **succeeded**: with no event, the PR
    /// never left draft and creation is the honest start. When the query failed, `createdAt` may
    /// still be known — it is a fact about the PR — but it says nothing about when the review was
    /// wanted, so the answer is `nil` rather than a larger number.
    var reviewStartAt: Date? {
        // A recorded event is an observation and stands on its own, so it comes first: a snapshot
        // that says "the query never ran" while carrying a ready time is describing two different
        // passes, and the concrete date is the better half to believe. `BlockerEngineTests` has
        // pinned that reading since before this rule existed.
        //
        // The guard therefore protects only the **fallback**. `createdAt` is true whether or not the
        // query ran, but it says when the PR was created, not when a review was wanted — so it may
        // start the clock only when the query succeeded and found no event. Without the guard the
        // answer for a failed read would be a wait measured from the wrong moment.
        if let readyForReviewAt { return readyForReviewAt }
        guard timelineInspected else { return nil }
        return createdAt
    }

    var mergeable: MergeableState = .mergeable
    var mergeStateStatus: MergeStateStatus = .clean
    var inMergeQueue: Bool = false
    var autoMergeEnabled: Bool = false

    var reviewDecision: PRReviewDecision?
    var requestedReviewerLogins: Set<String> = []
    /// A team review request exists. v1 does not collect team slugs, so this never
    /// routes work to `me` by itself.
    var hasTeamReviewRequest: Bool = false
    /// Latest effective verdict per reviewer, not a historical set.
    var latestReviewerStates: [String: ReviewerVerdict] = [:]
    /// Timestamp of each reviewer's most recent CHANGES_REQUESTED. Only defined
    /// while that reviewer's latest verdict is still `.changesRequested`.
    var latestChangesRequestedAt: [String: Date] = [:]
    var reviewThreads: [ReviewThreadSnapshot] = []

    var rollupState: CheckState?
    var checks: [CheckSnapshot] = []

    /// Per-source completeness. The single source of truth; `dataIncomplete` derives.
    var incompleteSources: Set<SourceKind> = []

    /// Sources whose completeness can change the merge verdict. A gap here forbids
    /// `ready`; a conversation or timeline gap does not.
    static let mergeDecisionSources: Set<SourceKind> = [
        .header, .ci, .reviewThreads, .reviews, .reviewRequests
    ]

    var dataIncomplete: Bool {
        !incompleteSources.isDisjoint(with: Self.mergeDecisionSources)
    }

    /// Sources that can produce or hide a blocker verdict, not just the merge verdict. Two sit
    /// outside the merge decision: an unread `.timeline` leaves `reviewStartAt` nil, so
    /// `unassignedReview` is skipped; an unread `.conversationComments` leaves
    /// `lastHumanActivityAt` nil, so `stale` is skipped. Both are "we under-reported", not "no
    /// blocker", so a verdict that rests on them cannot be stated.
    static let stageDecisionSources: Set<SourceKind> = mergeDecisionSources
        .union([.timeline, .conversationComments])

    /// Whether this PR's blocker verdict can be concluded at all. `timelineInspected == false` is
    /// "this pass did not ask", which writes no `.timeline` gap but leaves the same blind spot, so
    /// it is folded in here once instead of being re-remembered by every caller.
    var stageIsDecidable: Bool {
        timelineInspected && incompleteSources.isDisjoint(with: Self.stageDecisionSources)
    }

    func isAuthor(_ login: String) -> Bool {
        guard let authorLogin else { return false }
        return authorLogin.caseInsensitiveCompare(login) == .orderedSame
    }
}

struct BlockerRules: Equatable, Codable, Sendable {
    var staleHours: Int = 48
    var unassignedReviewHours: Int = 24
    var treatDraftAsBlocked: Bool = false
    var excludeWeekendsForStaleness: Bool = true
    var ignoreBotOnlyThreads: Bool = true
    var treatOptionalCIFailureAsBlocked: Bool = false
    /// A view may accept a PR without any review when GitHub does not demand one.
    var allowReadyWithoutReview: Bool = false

    init(
        staleHours: Int = 48,
        unassignedReviewHours: Int = 24,
        treatDraftAsBlocked: Bool = false,
        excludeWeekendsForStaleness: Bool = true,
        ignoreBotOnlyThreads: Bool = true,
        treatOptionalCIFailureAsBlocked: Bool = false,
        allowReadyWithoutReview: Bool = false
    ) {
        self.staleHours = staleHours
        self.unassignedReviewHours = unassignedReviewHours
        self.treatDraftAsBlocked = treatDraftAsBlocked
        self.excludeWeekendsForStaleness = excludeWeekendsForStaleness
        self.ignoreBotOnlyThreads = ignoreBotOnlyThreads
        self.treatOptionalCIFailureAsBlocked = treatOptionalCIFailureAsBlocked
        self.allowReadyWithoutReview = allowReadyWithoutReview
    }
}

struct ViewerContext: Equatable, Sendable {
    let login: String

    init(login: String) {
        self.login = login
    }
}

// MARK: - Output models

// `CaseIterable` so a test can prove every stage is reachable as a filter value; adding a case
// without being able to filter by it is a silent regression otherwise.
enum PRStage: String, Codable, Sendable, CaseIterable {
    case merged, closed, draft, blocked
    case inReview = "in_review"
    case ready
}

enum BlockerKind: String, Codable, Sendable, CaseIterable {
    // Hard blockers
    case mergeConflict = "merge_conflict"
    case ciFailed = "ci_failed"
    case changesRequested = "changes_requested"
    case unresolvedThreads = "unresolved_threads"
    case baseBehind = "base_behind"
    case policyBlocked = "policy_blocked"
    // SLA blockers
    case draftInMilestone = "draft_in_milestone"
    case unassignedReview = "unassigned_review"
    case stale
    // Non-blocking status signals
    case ciPending = "ci_pending"
    case ciOptionalFailed = "ci_optional_failed"
    case awaitingReview = "awaiting_review"
    case mergeabilityPending = "mergeability_pending"
}

enum NextActor: String, Codable, Sendable {
    case me, author, reviewer, infra, none
}

struct BlockerItem: Equatable, Codable, Sendable {
    let kind: BlockerKind
    let isBlocking: Bool
    let severity: Int
    let actor: NextActor
    let summary: String
    let count: Int?
    let since: Date?
    let actionURL: URL?
}

struct BlockerAssessment: Equatable, Codable, Sendable {
    let stage: PRStage
    /// Sorted by severity descending, with a deterministic tiebreak.
    let blockers: [BlockerItem]
    let primaryActor: NextActor
    let severityScore: Int
    let isQueuedOrAutoMerge: Bool
}
