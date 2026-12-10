import Foundation

// MARK: - Saved Views E · one pure adapter from an evaluation to what a surface draws
//
// The Menu Bar popover and the Workspace window read the same evaluated view and must show the same
// thing, so the translation lives here once instead of in two views.
//
// What this type refuses to do, each for a reason this lane has already paid for:
//
// * **No clock.** Nothing here reads `Date()`, so a rendered view is a pure function of its inputs
//   and two surfaces cannot disagree about how old something is. Ages are the view's business.
// * **No invented values.** `stageRaw` and `actorRaw` reach the row unchanged; a stage this build
//   does not know stays a string with `stage == nil`, never `ready`.
// * **Unknown is not empty.** `membershipKnown == false` never renders as "no PRs"; it is its own
//   phase, and the counts are nil rather than zero.
// * **A filter narrows rows, never evidence.** The milestone progress is passed through untouched:
//   filtering a list must not move a percentage, and pinning must not change the denominator.

/// What the surface knows about the request itself, before any evaluation exists.
///
/// Passed in by the caller because this layer cannot know it: a view that has just been added, a
/// refresh in flight and a failed read all look like "no rows" from here.
enum SavedViewLoadState: Equatable, Sendable {
    /// No request has been made yet (first frame, or the runtime has no pass).
    case notYetRequested
    /// A read is in flight. Whatever the previous answer was, this one is not final.
    case loading
    /// The read failed. The reason is shown, never guessed around.
    case failed(String)
    /// This surface holds the evaluation for this view. Stated explicitly so "known and genuinely
    /// empty" can reach `.ready` and be drawn as `No PRs`, instead of being indistinguishable from
    /// "no answer yet".
    case received
}

/// What a surface may draw. Every case is reachable from real inputs.
enum SavedViewPhase: Equatable, Sendable {
    case notYetEvaluated
    case loading
    case failed(String)
    /// The round could not establish which PRs belong to this view. Never "no PRs".
    case membershipUnknown
    /// Members are known and every source was read.
    case ready
    /// Members are known but some sources were not read: rows may be missing.
    case incomplete([String])

    /// True when the row list means something. A surface asking this instead of `rows.isEmpty`
    /// cannot turn "we do not know" into "there is nothing".
    var rowsAreMeaningful: Bool {
        switch self {
        case .ready, .incomplete: return true
        case .notYetEvaluated, .loading, .failed, .membershipUnknown: return false
        }
    }
}

/// Lightweight counters for the switcher, computed without building rows.
struct SavedViewCount: Equatable, Sendable {
    /// nil when the membership is unknown: an unknown count is not zero.
    let total: Int?
    /// Rows that carry at least one blocking blocker. Also nil when membership is unknown.
    let blocked: Int?

    var isKnown: Bool { total != nil }
}

struct SavedViewRow: Equatable, Sendable {
    let ref: SavedViewRowRef
    let title: String
    let authorLogin: String?
    let url: URL
    /// Carried verbatim. A newer build's stage still reaches the reader.
    let stageRaw: String
    let actorRaw: String
    /// Typed halves, nil when this build does not know the raw value.
    let stage: PRStage?
    let actor: NextActor?
    let blockers: [SavedViewAPIBlocker]
    let updatedAt: Date
    let mergedAt: Date?
    let isPinned: Bool

    var isMerged: Bool { mergedAt != nil }

    var hasBlockingBlocker: Bool { blockers.contains { $0.isBlocking } }
}

/// The milestone bar, derived — never recomputed.
struct SavedViewProgressDisplay: Equatable, Sendable {
    let repository: String
    let title: String
    let dueOn: Date?
    let mergedCount: Int?
    let openCount: Int?
    let closedUnmergedCount: Int?
    /// From `SavedViewMilestoneProgress.completion`, so the app has one definition of progress.
    let completion: Double?
    let denominator: Int?
    /// When these counters were read. Carried separately from the view's `lastSyncedAt` because
    /// they are different reads: the PR snapshot's sync time cannot stand in for a milestone
    /// count's reading time, and substituting one would make an old count look fresh.
    let fetchedAt: Date?

    init(_ progress: SavedViewMilestoneProgress) {
        repository = progress.repository
        title = progress.title
        dueOn = progress.dueOn
        mergedCount = progress.mergedCount
        openCount = progress.openCount
        closedUnmergedCount = progress.closedUnmergedCount
        completion = progress.completion
        denominator = progress.denominator
        fetchedAt = progress.fetchedAt
    }

    /// False when a counter is unknown: the bar shows counts without a percentage rather than 0%.
    var hasPercentage: Bool { completion != nil }

    /// Whether these counters are old enough to say so, at the instant the answer was built.
    ///
    /// Delegated, not re-derived: the app already has one rule for this
    /// (`SavedViewMilestoneCache.staleness`), and a second threshold here would let the terminal
    /// output and the two surfaces disagree about the same numbers. `nil` means the reading time
    /// is unknown, which is not the same answer as "not old" and is kept as its own result.
    func isStale(answeredAt: Date) -> Bool? {
        SavedViewMilestoneCache.staleness(fetchedAt: fetchedAt, answeredAt: answeredAt)
    }
}

struct SavedViewRenderedView: Equatable, Sendable {
    let viewID: String
    let name: String
    /// `builtin` | `search` | `milestone`, as the wire spells it.
    let kind: String
    let scope: String
    let isPinned: Bool
    let lastSyncedAt: Date?
    let phase: SavedViewPhase
    let count: SavedViewCount
    /// Sorted, so two surfaces list the same sources in the same order.
    let unavailableSources: [String]
    let progress: SavedViewProgressDisplay?
    /// Pinned rows first, in the user's stored order.
    let pinnedRows: [SavedViewRow]
    /// The rest, newest `updatedAt` first, ties broken by repository then number.
    let rows: [SavedViewRow]
    /// Pinned refs this round's view does not contain.
    let absentPinned: [SavedViewRowRef]
    let filter: SavedViewQuickFilter

    var allRows: [SavedViewRow] { pinnedRows + rows }

    /// The row a surface should scroll back to, if it still exists.
    func row(for anchor: SavedViewRowRef?) -> SavedViewRow? {
        guard let anchor else { return nil }
        return allRows.first { $0.ref == anchor }
    }
}

enum SavedViewRowsAdapter {

    /// Renders one evaluated view.
    ///
    /// - Parameters:
    ///   - evaluation: this view's answer from the pass.
    ///   - load: what the surface knows about the request.
    ///   - filter: the view's filter, from shared state.
    ///   - pinOrder: the view's stored pin order, from shared state.
    static func rendered(
        _ evaluation: SavedViewEvaluation,
        load: SavedViewLoadState,
        filter: SavedViewQuickFilter,
        pinOrder: SavedViewPinOrder
    ) -> SavedViewRenderedView {
        let phase = phase(for: evaluation, load: load)
        let unavailable = evaluation.incompleteSources.sorted()
        let count = self.count(evaluation, filter: filter)

        guard phase.rowsAreMeaningful else {
            // No row list may be drawn, so none is built: the surface branches on `phase`, and a
            // half-built list would invite someone to show it anyway.
            return SavedViewRenderedView(
                viewID: evaluation.id,
                name: evaluation.name,
                kind: evaluation.kind,
                scope: evaluation.scope,
                isPinned: evaluation.isPinned,
                lastSyncedAt: evaluation.lastSyncedAt,
                phase: phase,
                count: count,
                unavailableSources: unavailable,
                progress: evaluation.progress.map(SavedViewProgressDisplay.init),
                pinnedRows: [],
                rows: [],
                absentPinned: [],
                filter: filter
            )
        }

        let visible = evaluation.prs.filter { pr in
            filter.matches(
                repository: pr.repository,
                number: pr.number,
                title: pr.title,
                authorLogin: pr.authorLogin,
                stageRaw: pr.stageRaw,
                actorRaw: pr.actorRaw,
                hasBlockingBlocker: pr.blockers.contains { $0.isBlocking },
                mergedAt: pr.mergedAt
            )
        }

        let sorted = visible.sorted { lhs, rhs in
            if lhs.updatedAt != rhs.updatedAt { return lhs.updatedAt > rhs.updatedAt }
            let left = SavedViewRowRef(repository: lhs.repository, number: lhs.number)
            let right = SavedViewRowRef(repository: rhs.repository, number: rhs.number)
            return left < right
        }

        let refs = sorted.map { SavedViewRowRef(repository: $0.repository, number: $0.number) }
        let arrangement = pinOrder.ordered(refs)
        let byRef = Dictionary(uniqueKeysWithValues: zip(refs, sorted))
        let pinnedSet = Set(arrangement.pinned)

        let pinnedRows = arrangement.pinned.compactMap { ref in
            byRef[ref].map { row(from: $0, isPinned: true) }
        }
        let rest = arrangement.unpinned.compactMap { ref in
            byRef[ref].map { row(from: $0, isPinned: pinnedSet.contains(ref)) }
        }

        return SavedViewRenderedView(
            viewID: evaluation.id,
            name: evaluation.name,
            kind: evaluation.kind,
            scope: evaluation.scope,
            isPinned: evaluation.isPinned,
            lastSyncedAt: evaluation.lastSyncedAt,
            phase: phase,
            count: count,
            unavailableSources: unavailable,
            progress: evaluation.progress.map(SavedViewProgressDisplay.init),
            pinnedRows: pinnedRows,
            rows: rest,
            absentPinned: arrangement.absentPinned,
            filter: filter
        )
    }

    /// Counters for the switcher, without materialising rows.
    ///
    /// `total` is the view's own size (filter included, because the switcher labels what the surface
    /// would show), and `blocked` counts the same set. Neither is summed across views: the menu bar
    /// badge has its own de-duplicating rule and must not be built out of these.
    static func count(_ evaluation: SavedViewEvaluation, filter: SavedViewQuickFilter) -> SavedViewCount {
        guard evaluation.membershipKnown else { return SavedViewCount(total: nil, blocked: nil) }
        // Every row goes through the filter even when the filter is "empty": an empty filter still
        // hides merged rows, so a shortcut here would report rows the surface does not draw.
        var total = 0
        var blocked = 0
        for pr in evaluation.prs {
            let passes = filter.matches(
                repository: pr.repository,
                number: pr.number,
                title: pr.title,
                authorLogin: pr.authorLogin,
                stageRaw: pr.stageRaw,
                actorRaw: pr.actorRaw,
                hasBlockingBlocker: pr.blockers.contains { $0.isBlocking },
                mergedAt: pr.mergedAt
            )
            guard passes else { continue }
            total += 1
            if pr.blockers.contains(where: { $0.isBlocking }) { blocked += 1 }
        }
        return SavedViewCount(total: total, blocked: blocked)
    }

    /// The phase, in precedence order: what the surface knows about the request first, then what the
    /// evaluation can say about membership, then how complete the evidence is.
    static func phase(for evaluation: SavedViewEvaluation, load: SavedViewLoadState) -> SavedViewPhase {
        switch load {
        case .notYetRequested: return .notYetEvaluated
        case .loading: return .loading
        case .failed(let reason): return .failed(reason)
        case .received: break
        }
        guard evaluation.membershipKnown else { return .membershipUnknown }
        let unavailable = evaluation.incompleteSources.sorted()
        return unavailable.isEmpty ? .ready : .incomplete(unavailable)
    }

    private static func row(from pr: SavedViewEvaluationPR, isPinned: Bool) -> SavedViewRow {
        SavedViewRow(
            ref: SavedViewRowRef(repository: pr.repository, number: pr.number),
            title: pr.title,
            authorLogin: pr.authorLogin,
            url: pr.url,
            stageRaw: pr.stageRaw,
            actorRaw: pr.actorRaw,
            stage: PRStage(rawValue: pr.stageRaw),
            actor: NextActor(rawValue: pr.actorRaw),
            blockers: pr.blockers,
            updatedAt: pr.updatedAt,
            mergedAt: pr.mergedAt,
            isPinned: isPinned
        )
    }
}
