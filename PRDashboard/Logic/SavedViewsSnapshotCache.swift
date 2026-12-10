import Foundation

/// What a writer may do with one load, given the head the caller asked for.
///
/// The three branches are the whole rule, in one place: a capture that names no revision is
/// not evidence for the asked-for head; another revision's values may not replace it; and a
/// failed read has no capture at all, so it keeps its reason rather than being rejected here.
enum SavedViewsWriteDecision: Equatable {
    case write
    case headless
    case otherHead(readHead: String?)
}

func savedViewsWriteDecision(_ load: SavedViewsMonitorLoad, expectedHead: String?) -> SavedViewsWriteDecision {
    guard let values = load.values else { return .write }
    guard let readHead = values.headOID else { return .headless }
    guard let expectedHead else { return .write }
    return readHead == expectedHead ? .write : .otherHead(readHead: readHead)
}

/// One PR's acquisition result as Saved Views consumes it.
///
/// Entries are keyed by the PR's stable identifier (`owner/repo#number`), so two views that
/// reference the same PR share one snapshot instead of reading GitHub twice. Views store the
/// identifier only: which PRs a view contains is independent of how fresh their snapshots
/// are, and a view whose PRs were all read recently still shows a stale badge on the one PR
/// that failed.
struct SavedViewsSnapshotEntry: Codable, Equatable {
    var identifier: String
    var prNodeID: String
    /// The revision this snapshot describes. A different head makes the old numbers
    /// meaningless, so callers compare it before trusting the values.
    var headOID: String?
    var capture: MonitorCICapture
    var capturedAt: Date
    /// The stored values came from a partial read. They may be shown as confirmed blockers,
    /// but the entry must never be presented as a complete snapshot.
    var isIncomplete: Bool
    /// Set when the most recent refresh failed. The entry keeps its previous values so a
    /// worker is never shown "no CI" for a PR it used to see, and the UI can mark it stale.
    var lastFailure: MonitorIncompleteReason?
    var lastFailureAt: Date?

    /// Freshness is per entry: a CI refresh does not make the review data fresh, and a
    /// partial read is stale from the moment it is stored.
    func isStale(asOf now: Date, maxAge: TimeInterval) -> Bool {
        if lastFailure != nil || isIncomplete { return true }
        return now.timeIntervalSince(capturedAt) > maxAge
    }
}

/// What one read produced, before the cache decides what to keep.
enum SavedViewsMonitorLoad: Equatable {
    case complete(MonitorCICapture)
    /// Confirmed values plus why the read stopped short. The values serve the evaluation
    /// that just ran; whether they may replace the shared snapshot is decided by the cache.
    case partial(MonitorCICapture, MonitorIncompleteReason)
    case failed(MonitorIncompleteReason)

    /// A caller that has no capture must say why. The default reason was a way to lose a
    /// concrete failure quietly; passing `.unavailable` explicitly keeps that visible at the
    /// one call site that genuinely does not know.
    init(capture: MonitorCICapture?, failure: MonitorIncompleteReason) {
        guard let capture else {
            self = .failed(failure)
            return
        }
        // Only a real shortfall makes this a partial. A read whose values are all here and
        // only their requiredness is untrusted is complete for every consumer that asks
        // "do I have the numbers": the diagnostic travels on the capture, and the engine asks
        // `ciUntrusted`, not this case. Judging by the reason alone would mark such an entry
        // stale forever for a fact that changes nothing about its values.
        if let reason = capture.incompleteReason, reason.kind != .requirednessUnavailable {
            self = .partial(capture, reason)
        } else {
            self = .complete(capture)
        }
    }
}

/// Whether a read answered the revision the caller asked for.
///
/// A view shows a different message for a stale revision than for an unavailable read, so
/// "read another commit" and "read nothing" must not collapse into one `false`.
enum SavedViewsHeadMatch: Equatable {
    case matched
    /// The read succeeded but describes another commit; its values must not be used.
    case mismatch(readHead: String?)
    /// No values were read at all, so there is no head to compare.
    case unknown
}

/// Result of refreshing one identifier.
struct SavedViewsRefreshOutcome: Equatable {
    /// The entry as the cache now holds it — possibly the previous complete values when this
    /// read only produced a partial one.
    var entry: SavedViewsSnapshotEntry?
    /// The values this load produced and may be evaluated now. `nil` when the read failed or
    /// described another revision.
    var evaluated: MonitorCICapture?
    var headMatch: SavedViewsHeadMatch = .matched
    /// `true` when the result was discarded because a newer write for the same identifier
    /// landed while this load was in flight; `entry` is whatever the cache holds now.
    var superseded: Bool = false
    /// Why this read confirmed nothing, carried even when `entry` is `nil`. A PR read for the
    /// first time leaves no entry behind, and a caller still has to be able to tell "rate
    /// limited" from "no permission" instead of showing one generic unavailable.
    ///
    /// When `superseded` is true this describes a read that was thrown away; it is
    /// diagnostics, never the current state.
    var failure: MonitorIncompleteReason?
    /// Whether the entry handed back — not the read — belongs to the head that was requested.
    /// `nil` when there is no entry.
    ///
    /// It is computed from the entry's own head and never derived from `headMatch`: a partial
    /// read of head B keeps an existing complete entry for head A, so the read can match while
    /// the entry does not. A caller that renders `entry` as "what I asked for" without checking
    /// this would put one revision's numbers on another.
    var entryHeadMatch: SavedViewsHeadMatch?
}

/// Shared, per-identifier snapshot store for Saved Views.
///
/// Responsibilities kept here on purpose:
/// - one entry per PR, whatever number of views reference it;
/// - one write rule, used by every caller (`apply`): a completed read replaces, a partial
///   read never replaces a complete snapshot, a failed read never deletes values;
/// - concurrent refreshes of the same identifier and head collapse into one load;
/// - a load that finishes after its identifier was pruned, cleared or rewritten is dropped.
actor SavedViewsSnapshotCache {
    /// Identifier in, what the read produced out. Returning the load — not a bare capture —
    /// lets a caller pass the real failure reason instead of a placeholder.
    typealias Loader = (String) async -> SavedViewsMonitorLoad

    private var entries: [String: SavedViewsSnapshotEntry] = [:]
    private var inFlight: [String: InFlight] = [:]

    private struct InFlight {
        let headOID: String?
        /// Identifies this specific load. Cleanup compares it, so a task created for the same
        /// head after a clear is not mistaken for this one.
        let token: UUID
        let task: Task<SavedViewsRefreshOutcome, Never>
    }
    /// Monotonic per identifier. A load may only write if the identifier is still on the
    /// generation it started on, which covers prune, clear, and a newer result landing first.
    private var generations: [String: Int] = [:]
    /// Callers currently waiting on a load that was already in flight. Exposed so a test can
    /// wait for a join to happen instead of guessing with a sleep.
    private var waitingCallersCount = 0

    func entry(for identifier: String) -> SavedViewsSnapshotEntry? {
        entries[identifier]
    }

    func allEntries() -> [SavedViewsSnapshotEntry] {
        entries.values.sorted { $0.identifier < $1.identifier }
    }

    var identifiers: [String] {
        entries.keys.sorted()
    }

    var waitingCallers: Int {
        waitingCallersCount
    }

    // MARK: - The single write rule

    /// Decides what a load does to the entry. This is the only place the rule lives: every
    /// caller — the view coordinator, a direct refresh, a test — goes through it.
    ///
    /// | new read        | complete entry stored | partial entry or none        |
    /// |-----------------|-----------------------|------------------------------|
    /// | complete        | replace, mark fresh   | replace, mark fresh          |
    /// | partial + values| keep values, mark stale, evaluate with the new values      |
    /// | failed          | keep values, mark stale | mark if an entry exists; never invent one |
    @discardableResult
    func apply(
        _ load: SavedViewsMonitorLoad,
        identifier: String,
        headOID: String?,
        at observedAt: Date
    ) -> SavedViewsSnapshotEntry? {
        // The one rule, here, so every writer passes it. `headOID` is the caller's
        // expectation, never the capture's own head: a writer that passes the latter compares
        // a value with itself, and this guard would look present while never firing.
        guard case .write = savedViewsWriteDecision(load, expectedHead: headOID) else {
            return entries[identifier]
        }
        generations[identifier, default: 0] += 1

        switch load {
        case .complete(let capture):
            let entry = SavedViewsSnapshotEntry(
                identifier: identifier,
                prNodeID: capture.prNodeID,
                // The revision the data actually describes. When the read did not say, the
                // entry records nothing: adopting the head the caller expected would turn
                // "unknown" into "confirmed" for values that may belong to another commit.
                headOID: capture.headOID,
                capture: capture,
                capturedAt: observedAt,
                isIncomplete: false,
                lastFailure: nil,
                lastFailureAt: nil
            )
            entries[identifier] = entry
            return entry

        case .partial(let capture, let reason):
            guard load.evidence != nil else {
                // A partial read that confirmed nothing says as much as a failed one: record
                // the reason, never create an entry that would look like "no checks here".
                return markFailure(reason, identifier: identifier, at: observedAt)
            }
            if var existing = entries[identifier], !existing.isIncomplete {
                // A complete snapshot already exists: half a read must not replace it. The
                // values and the failure mark are written in this one step so no reader can
                // observe fresh values without the mark.
                existing.lastFailure = reason
                existing.lastFailureAt = observedAt
                entries[identifier] = existing
                return existing
            }
            let entry = SavedViewsSnapshotEntry(
                identifier: identifier,
                prNodeID: capture.prNodeID,
                headOID: capture.headOID,
                capture: capture,
                capturedAt: observedAt,
                isIncomplete: true,
                lastFailure: reason,
                lastFailureAt: observedAt
            )
            entries[identifier] = entry
            return entry

        case .failed(let reason):
            return markFailure(reason, identifier: identifier, at: observedAt)
        }
    }

    /// Marks an existing entry without touching its values; a PR that was never read keeps no
    /// entry at all.
    private func markFailure(
        _ reason: MonitorIncompleteReason,
        identifier: String,
        at observedAt: Date
    ) -> SavedViewsSnapshotEntry? {
        guard var existing = entries[identifier] else { return nil }
        existing.lastFailure = reason
        existing.lastFailureAt = observedAt
        entries[identifier] = existing
        return existing
    }

    // MARK: - Refresh

    /// Loads one identifier once per head, even when several callers ask at the same moment.
    ///
    /// A caller whose requested head differs from the load already in flight does not take
    /// that load's answer: it waits and then re-checks, so it joins a load for *its* head if
    /// another caller started one meanwhile, and only starts its own when nobody did.
    @discardableResult
    func refresh(
        identifier: String,
        headOID: String?,
        at observedAt: Date,
        using loader: @escaping Loader
    ) async -> SavedViewsRefreshOutcome {
        while true {
            if let pending = inFlight[identifier] {
                waitingCallersCount += 1
                let joined = await pending.task.value
                waitingCallersCount -= 1
                if pending.headOID == headOID {
                    // Same revision: the in-flight read answers this caller too.
                    return joined
                }
                // Different revision: look again before paying for a request of our own.
                continue
            }

            // Starting a load takes a fresh generation, so an older load still in flight for
            // the same identifier is superseded by this one when it finally lands.
            generations[identifier, default: 0] += 1
            let generation = generations[identifier, default: 0]
            let token = UUID()

            let task = Task<SavedViewsRefreshOutcome, Never> { [weak self] in
                let load = await loader(identifier)
                guard let self else {
                    return SavedViewsRefreshOutcome(entry: nil, evaluated: nil, headMatch: .unknown)
                }
                return await self.finish(
                    load,
                    identifier: identifier,
                    headOID: headOID,
                    generation: generation,
                    token: token,
                    at: observedAt
                )
            }
            inFlight[identifier] = InFlight(headOID: headOID, token: token, task: task)
            return await task.value
        }
    }

    /// Whether the entry being returned belongs to the requested head. Computed from the entry,
    /// never from `headMatch`.
    private func entryMatch(_ entry: SavedViewsSnapshotEntry?, headOID: String?) -> SavedViewsHeadMatch? {
        guard let entry else { return nil }
        guard let headOID else { return .matched }
        guard let entryHead = entry.headOID else { return .unknown }
        return entryHead == headOID ? .matched : .mismatch(readHead: entryHead)
    }

    /// Records a finished load and drops this call's in-flight entry in the same actor turn,
    /// before the task's value resolves. A waiter therefore never finds a task that has
    /// already finished: by the time it looks, the entry standing for that task is gone, so
    /// it starts a read for its own head instead of waiting on a promise nobody will clear.
    private func finish(
        _ load: SavedViewsMonitorLoad,
        identifier: String,
        headOID: String?,
        generation: Int,
        token: UUID,
        at observedAt: Date
    ) -> SavedViewsRefreshOutcome {
        let outcome = record(
            load,
            identifier: identifier,
            headOID: headOID,
            generation: generation,
            at: observedAt
        )
        // Only drop the entry this call created: a later caller for the same head has its own
        // token and must not be removed from under itself.
        if inFlight[identifier]?.token == token {
            inFlight[identifier] = nil
        }
        return outcome
    }

    /// Applies a load that already happened, refusing writes the identifier has moved past
    /// and reads that answer another revision.
    private func record(
        _ load: SavedViewsMonitorLoad,
        identifier: String,
        headOID: String?,
        generation: Int,
        at observedAt: Date
    ) -> SavedViewsRefreshOutcome {
        let headMatch = load.headMatch(against: headOID)

        guard generations[identifier, default: 0] == generation else {
            // Pruned, cleared, or a newer result for this identifier landed first.
            return SavedViewsRefreshOutcome(
                entry: entries[identifier],
                evaluated: nil,
                headMatch: headMatch,
                superseded: true,
                failure: load.readFailure,
                entryHeadMatch: entryMatch(entries[identifier], headOID: headOID)
            )
        }

        // The same rule the batch path uses, so the two entry points cannot drift apart. It runs
        // after the superseded check: "another writer already answered" and "this read could
        // not name its revision" are different reasons, and collapsing them would hide why a
        // result was not used.
        switch savedViewsWriteDecision(load, expectedHead: headOID) {
        case .headless:
            return SavedViewsRefreshOutcome(
                entry: entries[identifier],
                evaluated: nil,
                headMatch: headMatch,
                failure: load.readFailure,
                // The entry handed back may be an older one whose revision is known; that fact
                // is what the caller needs, so it is computed, not assumed.
                entryHeadMatch: entryMatch(entries[identifier], headOID: headOID)
            )
        case .otherHead:
            break   // the mismatch branch below keeps its richer answer
        case .write:
            break
        }

        // The case alone decides: comparing the associated value would keep this true only
        // while `headMatch(against:)` happens to build the very same expression, so a change
        // to what the payload carries would quietly let another revision's values through.
        if case .mismatch = headMatch {
            // Values from another commit never enter the cache and are never evaluated.
            // Another revision's values: the three-state says so on its own. That read's own
            // reason describes data for a head the caller did not ask about, so adopting it as
            // this refresh's reason would report the wrong cause.
            return SavedViewsRefreshOutcome(
                entry: entries[identifier],
                evaluated: nil,
                headMatch: headMatch,
                entryHeadMatch: entryMatch(entries[identifier], headOID: headOID)
            )
        }
        let entry = apply(load, identifier: identifier, headOID: headOID, at: observedAt)
        return SavedViewsRefreshOutcome(
            entry: entry,
            evaluated: load.evaluatable,
            headMatch: headMatch,
            failure: load.readFailure,
            entryHeadMatch: entryMatch(entry, headOID: headOID)
        )
    }

    /// Refreshes a whole scope — one view, or the union of several views — with the same
    /// per-identifier coalescing, so a PR shared by two views is read once.
    func refresh(
        identifiers: [String],
        heads: [String: String?],
        at observedAt: Date,
        using loader: @escaping Loader
    ) async -> [String: SavedViewsRefreshOutcome] {
        var results: [String: SavedViewsRefreshOutcome] = [:]
        await withTaskGroup(of: (String, SavedViewsRefreshOutcome).self) { group in
            for identifier in identifiers {
                group.addTask {
                    let outcome = await self.refresh(
                        identifier: identifier,
                        headOID: heads[identifier] ?? nil,
                        at: observedAt,
                        using: loader
                    )
                    return (identifier, outcome)
                }
            }
            for await (identifier, outcome) in group {
                results[identifier] = outcome
            }
        }
        return results
    }

    // MARK: - Removal

    /// Drops entries no view references any more. The union of every view's identifiers is
    /// the argument, so removing a PR from one view does not delete a snapshot another view
    /// still shows.
    func prune(keeping identifiers: Set<String>) {
        // Entries *and* loads still in flight: a read that lands after its identifier was
        // pruned must not bring the entry back.
        for identifier in Set(entries.keys).union(inFlight.keys) where !identifiers.contains(identifier) {
            entries[identifier] = nil
            generations[identifier, default: 0] += 1
        }
    }

    func removeAll() {
        for identifier in Set(entries.keys).union(inFlight.keys) {
            generations[identifier, default: 0] += 1
        }
        entries.removeAll()
        inFlight.removeAll()
    }
}

private extension SavedViewsMonitorLoad {
    var values: MonitorCICapture? {
        switch self {
        case .complete(let capture), .partial(let capture, _): return capture
        case .failed: return nil
        }
    }

    /// The capture to hand an evaluation, or `nil` when this read concluded nothing.
    ///
    /// A complete read is a conclusion even when it found no checks: "this PR has no CI" and
    /// "I could not find out" are different answers, and a view shows them differently. A
    /// partial read is only worth something if it confirmed at least one value — an empty
    /// partial confirmed nothing, and passing its empty capture on would let "nothing" pass
    /// as "checked".
    var evaluatable: MonitorCICapture? {
        switch self {
        case .complete(let capture):
            return capture
        case .partial:
            return evidence
        case .failed:
            return nil
        }
    }

    /// The values a partial read actually confirmed. Only the write rule uses this: it decides
    /// whether a partial may replace the shared snapshot, where a partial that confirmed
    /// nothing must not count as progress.
    var evidence: MonitorCICapture? {
        guard let values else { return nil }
        guard !values.checks.isEmpty
            || !values.evaluationChecks.isEmpty
            || values.rollupState != nil else { return nil }
        return values
    }

    /// Why this load confirmed nothing, or only part of what it asked for.
    ///
    /// Named for the one thing it now means: a complete read reports nothing here. A
    /// requiredness diagnostic is not a shortfall and is read by name from
    /// `requirednessDiagnostic`, so the old name would invite a display path to fetch the
    /// wrong field and silently drop the warning.
    var readFailure: MonitorIncompleteReason? {
        switch self {
        case .complete: return nil
        case .partial(_, let reason): return reason
        case .failed(let reason): return reason
        }
    }

    /// Whether what this read established is trustworthy for the engine's CI decisions.
    var requirednessDiagnostic: MonitorIncompleteReason? {
        switch self {
        case .complete(let capture), .partial(let capture, _): return capture.requirednessDiagnostic
        case .failed: return nil
        }
    }

    /// What this load says about the revision the caller asked for. `.mismatch` carries the
    /// head the read actually answered, for diagnostics only: the cache's gate branches on
    /// the case, never on that value.
    func headMatch(against expected: String?) -> SavedViewsHeadMatch {
        guard let readHead = values?.headOID else { return .unknown }
        guard let expected else { return .matched }
        return readHead == expected ? .matched : .mismatch(readHead: readHead)
    }
}

/// Result of applying one acquisition pass to the cache.
struct SavedViewsRefreshSummary: Equatable {
    var refreshed: [String] = []
    /// Entries kept their previous values and were marked stale.
    var degraded: [String] = []
    /// Entries with nothing to show yet.
    var failed: [String: MonitorIncompleteReason] = [:]
    /// Values this pass confirmed, per identifier, for the evaluation that runs now. They
    /// are handed over even when the cache kept older values.
    var evaluated: [String: MonitorCICapture] = [:]
    /// Identifiers whose capture answered a revision the caller did not ask for, or whose
    /// revision it could not name. Neither stored nor evaluated; kept so the drop is visible.
    var headRejected: [String: SavedViewsHeadMatch] = [:]
    /// Every identifier this pass looked at. `noConclusion` is derived from it, so a bucket
    /// added later cannot be forgotten the way a union of buckets would let it be.
    var considered: Set<String> = []

    /// The identifiers whose CI this pass must not be trusted for, decided per PR from the
    /// capture that was actually evaluated — never from the buckets above. A bucket is a
    /// scheduling word about the cache ("kept old values", "nothing stored"); one PR without
    /// evidence must not make another PR in the same view untrustworthy.
    var ciUntrusted: Set<String> {
        Set(evaluated.filter { $0.value.ciUntrusted }.keys)
    }

    /// The identifiers this pass reached no conclusion for, and which therefore have no CI
    /// answer to show. Per identifier for the same reason: a conclusion is reached per PR.
    /// Defined by the result — "no values were evaluated" — rather than by listing the reasons,
    /// which cannot miss a reason the way a union of buckets would.
    var noConclusion: Set<String> {
        considered.subtracting(evaluated.keys)
    }
}

/// Applies acquisition results to the shared cache and answers per-view queries.
///
/// The split it enforces: a view's membership is decided by the view, freshness by this
/// cache. A view never stores values, and a PR shared by two views is one entry, so both
/// always show the same numbers. The write rule itself is not repeated here — `apply` in the
/// cache owns it, and this type only classifies what a capture is.
@MainActor
final class SavedViewsSnapshotCoordinator {
    private let cache: SavedViewsSnapshotCache
    /// How old a snapshot may be before a view should treat it as stale.
    let maxAge: TimeInterval

    init(cache: SavedViewsSnapshotCache = SavedViewsSnapshotCache(), maxAge: TimeInterval = 300) {
        self.cache = cache
        self.maxAge = maxAge
    }

    /// Stores a pass's captures. A capture that came back incomplete still hands its values
    /// to the caller for this evaluation, but the shared entry only takes them when it has
    /// no complete snapshot yet.
    ///
    /// `expectedHeads` is what the caller asked for, per identifier, and **any new caller has
    /// to supply it from its own request**. It cannot be derived from the captures: passing
    /// each capture's own head makes the head check compare a value with itself, and a guard
    /// that can never fire is worse than none, because it reads as protection.
    @discardableResult
    func apply(
        captures: [MonitorCICapture],
        references: [String: PullRequestReference],
        expectedHeads: [String: String?],
        at observedAt: Date
    ) async -> SavedViewsRefreshSummary {
        var summary = SavedViewsRefreshSummary()
        for capture in captures {
            // Without a reference the capture cannot be addressed by a view.
            guard let reference = references[capture.prNodeID] else { continue }
            let identifier = reference.identifier
            // The capture either carries its own reason or is complete; if it carries neither
            // there is nothing to say beyond "unavailable", and saying it here keeps the
            // explicit-construction rule honest.
            let load = SavedViewsMonitorLoad(
                capture: capture,
                failure: MonitorIncompleteReason(kind: .unavailable, statusCode: nil, detail: nil)
            )

            summary.considered.insert(identifier)
            let expectedHead = expectedHeads[identifier] ?? nil
            let headMatch = load.headMatch(against: expectedHead)
            if load.values != nil, load.values?.headOID == nil {
                // The values did not say which revision they describe. They are not evidence
                // for an evaluation whichever way the caller asked, and when the caller did
                // ask for a revision they cannot be written as that revision's snapshot: the
                // entry keeps `headOID == nil` and reads answer `.unknown`, which is a third
                // answer, not "no checks".
                summary.headRejected[identifier] = .unknown
                if expectedHead == nil {
                    _ = await cache.apply(load, identifier: identifier, headOID: nil, at: observedAt)
                }
                continue
            }
            guard case .matched = headMatch else {
                // Another revision's values, or values whose revision is unknown: neither may
                // be stored or evaluated. Recorded, never dropped silently — a later reader
                // has to be able to tell this apart from "nothing came back".
                summary.headRejected[identifier] = headMatch
                continue
            }
            let entry = await cache.apply(
                load,
                identifier: identifier,
                headOID: expectedHead,
                at: observedAt
            )
            // The evaluation is handed whatever this read concluded — which is nothing for an
            // empty partial, and the empty capture itself for a complete read that found no
            // checks, because "there are none" is an answer.
            if let evaluatable = load.evaluatable {
                summary.evaluated[identifier] = evaluatable
            }
            switch load {
            case .complete:
                summary.refreshed.append(identifier)
            case .partial(_, let reason):
                if let entry, !entry.isIncomplete {
                    // A complete snapshot was kept from an earlier pass, so this one degrades
                    // it rather than failing it.
                    summary.degraded.append(identifier)
                } else {
                    // Either nothing was stored at all, or what was stored is already
                    // incomplete: a caller still has to know why.
                    summary.failed[identifier] = reason
                }
            case .failed(let reason):
                summary.failed[identifier] = reason
            }
        }
        return summary
    }

    /// The entries a view shows, in the view's own order. Identifiers the cache does not hold
    /// are omitted rather than invented: an unread PR is not a PR without checks.
    func entries(for identifiers: [String]) async -> [SavedViewsSnapshotEntry] {
        var result: [SavedViewsSnapshotEntry] = []
        for identifier in identifiers {
            if let entry = await cache.entry(for: identifier) {
                result.append(entry)
            }
        }
        return result
    }

    func isStale(_ identifier: String, asOf now: Date) async -> Bool {
        guard let entry = await cache.entry(for: identifier) else { return true }
        return entry.isStale(asOf: now, maxAge: maxAge)
    }

    /// Called with the union of every view's identifiers after a view changes.
    func prune(keeping identifiers: Set<String>) async {
        await cache.prune(keeping: identifiers)
    }
}

// MARK: - What a pass can say about one PR's CI

extension SavedViewsRefreshSummary {
    /// The snapshot a view evaluates, with `.ci` marked on the PRs this pass cannot vouch for.
    ///
    /// Two cases are incomplete, and they are the same case stated twice: this pass evaluated
    /// nothing for the identifier. Either it never reached the PR, or it reached it and the
    /// capture was not trustworthy. A PR that was evaluated from a trusted capture is *not*
    /// marked, even when it has no checks at all — "no CI" is a conclusion, and marking it
    /// incomplete would turn that conclusion into "unknown".
    ///
    /// The mark is per PR because trust is: one untrusted capture in a view must not decide what
    /// the view says about the others.
    func snapshotWithCITruth(_ snapshot: PRSnapshot, identifier: String) -> PRSnapshot {
        guard !ciTrusted(identifier) else { return snapshot }
        var result = snapshot
        result.incompleteSources.insert(.ci)
        return result
    }

    /// True only when this pass has a capture for the identifier and that capture is trusted.
    /// Read from the capture rather than from `ciUntrusted`: that set is derived from `evaluated`,
    /// so asking it twice would hide the case this rule is about — no capture at all.
    ///
    /// Single derivation on purpose: the mapping layer and the snapshot mark ask this one
    /// question, and two copies of it would eventually answer differently.
    func ciTrusted(_ identifier: String) -> Bool {
        evaluated[identifier]?.ciUntrusted == false
    }
}
