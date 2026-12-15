import Foundation

// MARK: - Saved Views F · summary input
//
// Contract: `#ghpr:604cdbe5` (`F-protocol-contract-v1.md`). These types are what a view
// snapshot looks like once one view's rules have been applied. The renderer performs no I/O and
// reads no clock: `generatedAt` is the only time source, so the same input always renders the
// same Markdown.
//
// `blockers` MUST already be evaluated with that view's rules: `isBlocking` and `actor` differ
// per view (`treatOptionalCIFailureAsBlocked`, `treatDraftAsBlocked`), and a single snapshot
// reused across views would silently drop those differences.

/// GitHub's own milestone counters, as #18 collects them.
///
/// Progress is `merged / (merged + open)`. Closed-without-merging is deliberately outside the
/// denominator: a milestone is not closer to done because someone gave up on a PR, and a view
/// that filters or truncates its list must not move the number either.
struct SavedViewMilestoneProgress: Equatable, Sendable {
    let repository: String
    let title: String
    let dueOn: Date?
    /// The milestone's own state as the read answered it. Optional and additive: an older reading
    /// simply did not carry it, and "not read" must not become "still open" — the aggregate only
    /// excludes a milestone whose state was *read* as closed.
    let state: MilestoneSummary.State?
    // #18 can read these independently, so each may be unknown on its own. Unknown stays nil
    // rather than becoming a zero that would quietly move the percentage.
    let mergedCount: Int?
    let openCount: Int?
    let closedUnmergedCount: Int?
    /// When these counts were read. Additive and optional: the counters used to be copied without
    /// it, which made an old reading indistinguishable from a fresh one — and the PR snapshot's
    /// `lastSyncedAt` is a different read, so it cannot stand in.
    let fetchedAt: Date?

    init(
        repository: String,
        title: String,
        dueOn: Date? = nil,
        state: MilestoneSummary.State? = nil,
        mergedCount: Int?,
        openCount: Int?,
        closedUnmergedCount: Int? = nil,
        fetchedAt: Date? = nil
    ) {
        self.repository = repository
        self.title = title
        self.dueOn = dueOn
        self.state = state
        self.mergedCount = mergedCount
        self.openCount = openCount
        self.closedUnmergedCount = closedUnmergedCount
        self.fetchedAt = fetchedAt
    }

    /// Both halves must be known, and the denominator positive: an unknown count is not a zero,
    /// and a zero denominator has no share to report.
    var completion: Double? {
        guard let mergedCount, let openCount else { return nil }
        let denominator = mergedCount + openCount
        guard denominator > 0 else { return nil }
        return Double(mergedCount) / Double(denominator)
    }

    var denominator: Int? {
        guard let mergedCount, let openCount else { return nil }
        return mergedCount + openCount
    }
}

/// One blocker as the wire described it: the kind stays a string, so a reason this build does
/// not know about is still shown rather than silently dropped.
struct SavedViewSummaryBlocker: Equatable, Sendable {
    let kind: String
    let isBlocking: Bool
    let severity: Int
    let count: Int?
    let since: Date?

    init(kind: String, isBlocking: Bool, severity: Int, count: Int? = nil, since: Date? = nil) {
        self.kind = kind
        self.isBlocking = isBlocking
        self.severity = severity
        self.count = count
        self.since = since
    }

    init(_ blocker: BlockerItem) {
        self.init(
            kind: blocker.kind.rawValue,
            isBlocking: blocker.isBlocking,
            severity: blocker.severity,
            count: blocker.count,
            since: blocker.since
        )
    }
}

/// One PR as one view sees it.
struct SavedViewSummaryPR: Equatable, Sendable {
    let repository: String
    let number: Int
    let title: String
    let authorLogin: String?
    let url: URL
    /// Raw stage from the evaluation, kept as a string so a stage added by a newer build is not
    /// mistaken for a known one.
    let stageRaw: String
    /// Raw actor, same reasoning.
    let actorRaw: String
    let blockers: [SavedViewSummaryBlocker]
    let updatedAt: Date
    /// Real merge time from GitHub. `.merged` alone is not proof of recency: a PR merged last
    /// week can be in the same snapshot.
    let mergedAt: Date?

    init(
        repository: String,
        number: Int,
        title: String,
        authorLogin: String? = nil,
        url: URL,
        stageRaw: String,
        actorRaw: String,
        blockers: [SavedViewSummaryBlocker] = [],
        updatedAt: Date,
        mergedAt: Date? = nil
    ) {
        self.repository = repository
        self.number = number
        self.title = title
        self.authorLogin = authorLogin
        self.url = url
        self.stageRaw = stageRaw
        self.actorRaw = actorRaw
        self.blockers = blockers
        self.updatedAt = updatedAt
        self.mergedAt = mergedAt
    }

    /// Convenience for callers that already hold typed values.
    init(
        repository: String,
        number: Int,
        title: String,
        authorLogin: String? = nil,
        url: URL,
        stage: PRStage,
        primaryActor: NextActor = .none,
        blockers: [BlockerItem] = [],
        updatedAt: Date,
        mergedAt: Date? = nil
    ) {
        self.init(
            repository: repository,
            number: number,
            title: title,
            authorLogin: authorLogin,
            url: url,
            stageRaw: stage.rawValue,
            actorRaw: primaryActor.rawValue,
            blockers: blockers.map(SavedViewSummaryBlocker.init),
            updatedAt: updatedAt,
            mergedAt: mergedAt
        )
    }

    var stage: PRStage? { PRStage(rawValue: stageRaw) }
    var primaryActor: NextActor? { NextActor(rawValue: actorRaw) }
}

struct SavedViewSummaryInput: Equatable, Sendable {
    let viewID: String
    let viewName: String
    let kind: SavedViewKind
    let generatedAt: Date
    /// Milestone views only.
    let progress: SavedViewMilestoneProgress?
    let prs: [SavedViewSummaryPR]
    /// Empty means this round's collection was complete, so the summary may claim absence.
    let incompleteSources: Set<SourceKind>

    init(
        viewID: String,
        viewName: String,
        kind: SavedViewKind,
        generatedAt: Date,
        progress: SavedViewMilestoneProgress? = nil,
        prs: [SavedViewSummaryPR],
        incompleteSources: Set<SourceKind> = []
    ) {
        self.viewID = viewID
        self.viewName = viewName
        self.kind = kind
        self.generatedAt = generatedAt
        self.progress = progress
        self.prs = prs
        self.incompleteSources = incompleteSources
    }
}

struct SavedViewSummaryOptions: Equatable, Sendable {
    var template: SavedViewSummaryTemplate
    var includeMerged: Bool
    var limit: Int?
    /// Matches the view's own rule: a view that counts weekends gets calendar hours.
    var excludeWeekends: Bool
    /// Also carries the time zone used for every rendered date. Explicit, because a summary
    /// pasted into Slack must not say "yesterday" depending on which machine rendered it.
    var calendar: Calendar

    init(
        template: SavedViewSummaryTemplate = .release,
        includeMerged: Bool = false,
        limit: Int? = nil,
        excludeWeekends: Bool = true,
        calendar: Calendar = .current
    ) {
        self.template = template
        self.includeMerged = includeMerged
        self.limit = limit
        self.excludeWeekends = excludeWeekends
        self.calendar = calendar
    }
}
