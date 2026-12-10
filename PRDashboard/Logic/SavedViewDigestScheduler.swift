import Foundation

/// Whether a view is currently subscribed to digests. Three states, because "the user turned
/// this view off" and "this view did not come back this round" must not look the same: only an
/// explicit configuration change may throw away what was already announced.
enum SavedViewDigestSubscription: Equatable, Sendable {
    /// Subscribed and collected this round.
    case enabled
    /// The user turned this view's reminders off. Its origins and pending work are revoked.
    case disabledByConfig
    /// The view did not report this round, or its collection failed. State is kept as unknown.
    case absentThisRound
}

/// A PR as a digest view currently sees it, with the blockers the attribution engine reports.
/// The full `BlockerItem` is kept because picking a trigger needs more than the kind: whether
/// the blocker actually blocks, and whose turn it is.
struct SavedViewDigestPR: Equatable, Sendable {
    let id: String
    let title: String
    let blockers: [BlockerItem]
}

/// One view's contribution to the digest.
struct SavedViewDigestViewInput: Equatable, Sendable {
    let id: String
    let name: String
    /// Milestone views and search views answer different triggers, so the kind is part of the
    /// input rather than something the caller pre-filters.
    let kind: SavedViewKind
    let subscription: SavedViewDigestSubscription
    let triggers: [ViewNotificationTrigger]
    let prs: [SavedViewDigestPR]
    /// False when this view's collection is partial. Absence is then unprovable, so nothing
    /// that was already announced may be forgotten.
    let collectionIsComplete: Bool
}

/// One reason inside one entry, together with the views that actually reported *that* reason.
/// Keeping origins per reason is what stops an unrelated view from keeping a resolved reason
/// alive, or from resurrecting it.
struct SavedViewDigestReason: Equatable, Sendable {
    let kind: BlockerKind
    /// Identity of the waiting record this line was built from. A confirmation only counts for
    /// the record it was built from, never for whatever happens to carry the same PR and reason
    /// later.
    let pendingID: Int
    /// Views that reported this reason this round, for display only.
    let reportedBy: [String]
}

/// One line of the digest: a PR plus the reasons that made it worth sending.
struct SavedViewDigestEntry: Equatable, Sendable {
    let prID: String
    let title: String
    let reasons: [SavedViewDigestReason]
    /// Union of every reason's reporters, for display only. Never used to decide freshness.
    let reportedBy: [String]
}

/// What the caller should do this time.
enum SavedViewDigestPlan: Equatable, Sendable {
    case send(SavedViewDigestBatch)
    case hold(SavedViewDigestHold)

    var batch: SavedViewDigestBatch? {
        if case .send(let batch) = self { return batch }
        return nil
    }
}

enum SavedViewDigestHold: Equatable, Sendable {
    /// Nothing is subscribed: no view opted in, or none of the subscribed views has a trigger.
    case noEnabledViews
    /// Nothing new since the last delivered digest.
    case nothingNew
    /// New material, but its coalescing window has not elapsed yet.
    case coalescing(remaining: TimeInterval)
    /// Work is waiting, but no view that reports it has been heard from this round. Sending
    /// would be guesswork, so the record and its original timing are kept.
    case waitingForConfirmation
}

struct SavedViewDigestBatch: Equatable, Sendable {
    let entries: [SavedViewDigestEntry]
    /// When this batch was computed, used to stamp the delivery.
    let computedAt: Date
}

/// The plan plus the state to persist. `evaluate` never mutates in place, so a caller can
/// persist the returned state before acting, and after a send failure simply try again.
struct SavedViewDigestOutcome: Equatable, Sendable {
    let plan: SavedViewDigestPlan
    let state: SavedViewDigestState
}

/// Everything the scheduler remembers between runs. Kept out of `views.json` on purpose: it is
/// delivery bookkeeping, not user configuration. Codable so a restart does not re-announce work
/// that was already sent, and does not restart the coalescing window of work that is waiting.
struct SavedViewDigestState: Codable, Equatable, Sendable {
    /// One announced reason for one PR, with the views that produced it.
    struct Delivered: Codable, Equatable, Sendable {
        let prID: String
        let reason: BlockerKind
        var origins: [String]
    }

    /// One reason waiting to be announced. `firstSeenAt` is the window anchor and survives
    /// partial collections and absent views; only an announcement, a proven absence, or an
    /// explicit unsubscribe removes the record.
    struct Pending: Codable, Equatable, Sendable {
        /// Stable identity for exactly this waiting record. Confirmations name it, so a late
        /// confirmation cannot resolve a record that was created after it.
        let id: Int
        let prID: String
        /// The latest title a view reported. Refreshed on every hit; only `firstSeenAt` is
        /// pinned to the first appearance.
        var title: String
        let reason: BlockerKind
        let firstSeenAt: Date
        var origins: [String]
    }

    /// Monotonic, so an id is never handed out twice even after its record is gone.
    private(set) var nextPendingID: Int = 1
    private(set) var delivered: [Delivered] = []
    private(set) var pending: [Pending] = []
    private(set) var lastDeliveryAt: Date?
    /// Snooze is local and per PR; while it holds, the PR is excluded from digests.
    private(set) var snoozedUntil: [String: Date] = [:]

    init() {}

    private enum CodingKeys: String, CodingKey {
        case nextPendingID, delivered, pending, lastDeliveryAt, snoozedUntil
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        delivered = try container.decode([Delivered].self, forKey: .delivered)
        pending = try container.decode([Pending].self, forKey: .pending)
        lastDeliveryAt = try container.decodeIfPresent(Date.self, forKey: .lastDeliveryAt)
        snoozedUntil = try container.decodeIfPresent([String: Date].self, forKey: .snoozedUntil) ?? [:]
        // A state written before the identity existed has no counter; continue past its ids.
        let decoded = try container.decodeIfPresent(Int.self, forKey: .nextPendingID) ?? 1
        nextPendingID = max(decoded, (pending.map(\.id).max() ?? 0) + 1)
    }

    /// Records a delivery that actually happened.
    ///
    /// Each line is matched back to the waiting record it was built from, not to whatever now
    /// carries the same PR and reason. So a repeated confirmation of the same batch, or a
    /// confirmation that arrives after that record was replaced or revoked, changes nothing:
    /// no duplicate announcement, no cleared waiting work, no moved clock. Origins are taken
    /// from the record as it stands now, so a view revoked while the digest was in flight is
    /// not written back. Returns whether anything was committed; `lastDeliveryAt` only moves
    /// when at least one line matched.
    @discardableResult
    mutating func commit(_ batch: SavedViewDigestBatch, at sentAt: Date) -> Bool {
        guard !batch.entries.isEmpty else { return false }
        var committed = false
        for entry in batch.entries {
            for reason in entry.reasons {
                guard let record = pending.first(where: { $0.id == reason.pendingID }) else { continue }
                delivered.removeAll { $0.prID == record.prID && $0.reason == record.reason }
                delivered.append(Delivered(prID: record.prID, reason: record.reason, origins: record.origins))
                pending.removeAll { $0.id == record.id }
                committed = true
            }
        }
        // Monotonic: a confirmation carrying an older timestamp (an out-of-order batch, or a
        // clock that moved backwards) must not reopen the window and allow an early digest.
        if committed { lastDeliveryAt = max(lastDeliveryAt ?? .distantPast, sentAt) }
        return committed
    }

    mutating func addPending(prID: String, title: String, reason: BlockerKind, firstSeenAt: Date, viewIDs: Set<String>) {
        if let index = pending.firstIndex(where: { $0.prID == prID && $0.reason == reason }) {
            pending[index].origins = Set(pending[index].origins).union(viewIDs).sorted()
            pending[index].title = title
        } else {
            pending.append(
                Pending(
                    id: nextPendingID,
                    prID: prID,
                    title: title,
                    reason: reason,
                    firstSeenAt: firstSeenAt,
                    origins: viewIDs.sorted()
                )
            )
            nextPendingID += 1
        }
    }

    mutating func forgetDelivered(_ shouldForget: (Delivered) -> Bool) {
        delivered.removeAll(where: shouldForget)
    }

    mutating func forgetPending(_ shouldForget: (Pending) -> Bool) {
        pending.removeAll(where: shouldForget)
    }

    /// Rewrites the origins of every delivered record; an empty result removes the record.
    mutating func updateDelivered(_ origins: (Delivered) -> [String]) {
        delivered = delivered.compactMap { record in
            let updated = Array(Set(origins(record))).sorted()
            guard !updated.isEmpty else { return nil }
            var record = record
            record.origins = updated
            return record
        }
    }

    /// Rewrites the origins of every waiting record; an empty result removes the record.
    mutating func updatePending(_ origins: (Pending) -> [String]) {
        pending = pending.compactMap { record in
            let updated = Array(Set(origins(record))).sorted()
            guard !updated.isEmpty else { return nil }
            var record = record
            record.origins = updated
            return record
        }
    }

    func origins(prID: String, reason: BlockerKind) -> [String]? {
        delivered.first { $0.prID == prID && $0.reason == reason }?.origins
    }

    mutating func addSnooze(_ prID: String, until date: Date) {
        snoozedUntil[prID] = date
    }

    mutating func removeSnooze(_ prID: String) {
        snoozedUntil[prID] = nil
    }

    mutating func expireSnoozes(now: Date) {
        for (prID, deadline) in snoozedUntil where deadline <= now {
            snoozedUntil[prID] = nil
        }
    }

    func isSnoozed(_ prID: String, at now: Date) -> Bool {
        (snoozedUntil[prID] ?? .distantPast) > now
    }

    func hasDelivered(_ prID: String, _ reason: BlockerKind) -> Bool {
        delivered.contains { $0.prID == prID && $0.reason == reason }
    }
}

/// Decides when a Saved View digest should be sent.
///
/// Pure: the caller supplies the current time, the views, and the persisted state, and gets a
/// decision plus the state to keep. The rules the team settled on:
///
/// - A 30 minute coalescing window measured on the real interval, anchored at the later of the
///   last successful delivery and the earliest waiting reason, so the first digest waits too.
/// - Only reasons that were never announced.
/// - One line per PR however many views matched, with origins tracked per reason.
/// - Snoozed PRs excluded; after the snooze a still-present reason starts a new window.
/// - Partial collections, failed collections and absent views never look like "it went away".
/// - Only an explicit unsubscribe or a complete collection that no longer reports a reason
///   forgets it, so re-enabling a view can start a new round.
///
/// Caller contract, and the reason `subscription` is three states rather than a `Bool`: a view
/// the user switched off must be passed in marked `.disabledByConfig`. Leaving it out of `views`
/// means "did not report this round" (`.absentThisRound`), which keeps state instead of
/// revoking it, and the app must never derive a revocation from a view's absence.
enum SavedViewDigestScheduler {

    static let coalescingWindow: TimeInterval = 30 * 60

    static func evaluate(
        now: Date,
        views: [SavedViewDigestViewInput],
        state: SavedViewDigestState,
        window: TimeInterval = coalescingWindow
    ) -> SavedViewDigestOutcome {
        var state = state
        state.expireSnoozes(now: now)
        let observed = observe(views: views)
        state = apply(observed, to: state)

        let subscribed = views.filter { $0.subscription == .enabled && !$0.triggers.isEmpty }
        guard !subscribed.isEmpty else {
            // Nothing can produce material right now. Waiting state stays as it is: an absent
            // view or a temporary unsubscribe is not proof that the reason was resolved.
            return SavedViewDigestOutcome(plan: .hold(.noEnabledViews), state: state)
        }

        for view in subscribed {
            for pr in view.prs where !state.isSnoozed(pr.id, at: now) {
                for blocker in pr.blockers where matches(blocker, view: view) {
                    guard !state.hasDelivered(pr.id, blocker.kind) else { continue }
                    state.addPending(
                        prID: pr.id,
                        title: pr.title,
                        reason: blocker.kind,
                        firstSeenAt: now,
                        viewIDs: [view.id]
                    )
                }
            }
        }

        guard !state.pending.isEmpty else {
            return SavedViewDigestOutcome(plan: .hold(.nothingNew), state: state)
        }

        // Work is only sendable when a view that reports it was heard from this round. A view
        // that is absent keeps its work waiting with the original timing instead of having an
        // unrelated view send it.
        let sendable = state.pending.filter { record in
            !state.isSnoozed(record.prID, at: now)
                && observed.reporters[Presence(prID: record.prID, reason: record.reason)] != nil
        }
        guard !sendable.isEmpty else {
            return SavedViewDigestOutcome(plan: .hold(.waitingForConfirmation), state: state)
        }

        // Both constraints have to hold: at least one window since the last successful send,
        // and at least one window since the earliest waiting reason.
        let earliestPending = sendable.map(\.firstSeenAt).min() ?? now
        let anchor = max(state.lastDeliveryAt ?? .distantPast, earliestPending)
        let elapsed = now.timeIntervalSince(anchor)
        if elapsed < window {
            return SavedViewDigestOutcome(
                plan: .hold(.coalescing(remaining: window - elapsed)),
                state: state
            )
        }

        return SavedViewDigestOutcome(
            plan: .send(batch(from: sendable, observed: observed, computedAt: now)),
            state: state
        )
    }

    /// Records absences and unsubscribes, then returns the state to work with. `evaluate` calls
    /// this first so a caller cannot forget it, which would re-announce resolved work.
    static func recordAbsences(views: [SavedViewDigestViewInput], state: inout SavedViewDigestState) {
        state = apply(observe(views: views), to: state)
    }

    /// Excludes snoozed PRs from future digests and forgets what was announced for them, so a
    /// still-present reason starts a fresh window when the snooze ends rather than firing.
    static func applySnooze(_ prID: String, until date: Date, state: inout SavedViewDigestState) {
        state.addSnooze(prID, until: date)
        state.forgetDelivered { $0.prID == prID }
        state.forgetPending { $0.prID == prID }
    }

    // MARK: - Trigger matching

    /// Whether one blocker answers one view's trigger. This is why the input carries
    /// `isBlocking`, the acting side and the view kind: a milestone-only trigger, a review that
    /// is somebody else's turn, an optional CI failure a view chose not to block on, and a
    /// draft the view does not treat as blocked must all stay quiet.
    static func matches(_ blocker: BlockerItem, view: SavedViewDigestViewInput) -> Bool {
        view.triggers.contains { trigger in
            switch trigger {
            case .needsMyReview:
                // The blocker's own side, not the PR's next actor: an author waiting for my
                // review has `primaryActor == .author`, which must not hide the request.
                return blocker.kind == .awaitingReview && blocker.actor == .me
            case .ciFailed:
                return (blocker.kind == .ciFailed || blocker.kind == .ciOptionalFailed) && blocker.isBlocking
            case .mergeConflict:
                return blocker.kind == .mergeConflict && blocker.isBlocking
            case .newBlockerInMilestone:
                // Whatever the rules call blocking in a milestone, including a draft the view
                // chose to treat as blocked.
                return view.kind == .milestone && blocker.isBlocking
            case .unassignedStale:
                return (blocker.kind == .unassignedReview || blocker.kind == .stale) && blocker.isBlocking
            }
        }
    }

    // MARK: - Internals

    /// What this round's views prove: which reasons they actually report, which of them the
    /// user switched off, and which of them collected completely.
    private struct Observations {
        var reporters: [Presence: Set<String>] = [:]
        var revoked: Set<String> = []
        var complete: Set<String> = []
    }

    private static func observe(views: [SavedViewDigestViewInput]) -> Observations {
        var observed = Observations()
        for view in views {
            switch view.subscription {
            case .enabled:
                if view.collectionIsComplete { observed.complete.insert(view.id) }
                guard !view.triggers.isEmpty else { continue }
                // Presence is provable even from a partial collection: the view listed the PR.
                for pr in view.prs {
                    for blocker in pr.blockers where matches(blocker, view: view) {
                        observed.reporters[Presence(prID: pr.id, reason: blocker.kind), default: []]
                            .insert(view.id)
                    }
                }
            case .disabledByConfig:
                observed.revoked.insert(view.id)
            case .absentThisRound:
                break
            }
        }
        return observed
    }

    /// Applies one round of observations to the records.
    ///
    /// A record keeps its own origins, minus the views the user switched off and the views that
    /// collected completely without reporting it. Views that report the same reason this round
    /// join the origins, so switching off the original view does not re-announce a reason that
    /// another view is still showing. A record with no origins left is forgotten.
    private static func apply(_ observed: Observations, to state: SavedViewDigestState) -> SavedViewDigestState {
        var state = state

        func rewritten(origins: [String], prID: String, reason: BlockerKind) -> [String] {
            let reporters = observed.reporters[Presence(prID: prID, reason: reason)] ?? []
            // One expression, no branch on "did anyone report it": origins minus revoked minus
            // the views that collected completely and stayed silent, then union this round's
            // reporters. Invariant, worth asserting in tests: after every round an origin is
            // either a reporter or a view whose evidence is unknown, so a proven-gone origin can
            // never be carried forward.
            let surviving = Set(origins)
                .subtracting(observed.revoked)
                .filter { !observed.complete.contains($0) || reporters.contains($0) }
            return surviving.union(reporters).sorted()
        }

        state.updateDelivered { rewritten(origins: $0.origins, prID: $0.prID, reason: $0.reason) }
        state.updatePending { rewritten(origins: $0.origins, prID: $0.prID, reason: $0.reason) }
        return state
    }

    private static func batch(
        from pending: [SavedViewDigestState.Pending],
        observed: Observations,
        computedAt: Date
    ) -> SavedViewDigestBatch {
        let grouped = Dictionary(grouping: pending, by: \.prID)
        let entries = grouped.map { prID, records -> SavedViewDigestEntry in
            // The summary names the views that reported this round; the record keeps every
            // origin, including the ones that are merely unconfirmed.
            let reasons = records
                .map { record in
                    SavedViewDigestReason(
                        kind: record.reason,
                        pendingID: record.id,
                        reportedBy: (observed.reporters[Presence(prID: prID, reason: record.reason)] ?? [])
                            .sorted()
                    )
                }
                .sorted { $0.kind.rawValue < $1.kind.rawValue }
            let titles = records.map(\.title).sorted()
            return SavedViewDigestEntry(
                prID: prID,
                title: titles.first ?? prID,
                reasons: reasons,
                reportedBy: Set(reasons.flatMap(\.reportedBy)).sorted()
            )
        }
        return SavedViewDigestBatch(entries: entries.sorted { prOrder($0.prID, $1.prID) }, computedAt: computedAt)
    }

    /// Repository name, then PR number as a number, so `#99` comes before `#100`.
    static func prOrder(_ lhs: String, _ rhs: String) -> Bool {
        let (lhsRepo, lhsNumber) = split(lhs)
        let (rhsRepo, rhsNumber) = split(rhs)
        if lhsRepo != rhsRepo { return lhsRepo < rhsRepo }
        if let lhsNumber, let rhsNumber, lhsNumber != rhsNumber { return lhsNumber < rhsNumber }
        return lhs < rhs
    }

    private static func split(_ id: String) -> (repo: String, number: Int?) {
        guard let hash = id.lastIndex(of: "#") else { return (id, nil) }
        return (String(id[..<hash]), Int(id[id.index(after: hash)...]))
    }

    private struct Presence: Hashable {
        let prID: String
        let reason: BlockerKind
    }
}
