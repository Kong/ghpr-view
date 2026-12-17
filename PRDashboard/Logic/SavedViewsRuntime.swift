import Foundation

// MARK: - Saved Views · the production path from a refresh pass to an evaluation
//
// Everything before this file produced a `PRSnapshot` in tests. This is the piece that takes the
// pass the monitor actually ran and answers Saved Views from it, so the engine's judgement reaches
// the user instead of only reaching an assertion.
//
// Three rules, each because the alternative would answer with something plausible:
//
// * **The last pass is kept, not the last request.** Membership varies by view, but the evidence
//   does not: one pass read these PRs, and every view's answer must describe that same pass.
//   Re-reading per request would let two views in one response disagree about the same PR.
// * **No pass yet is not an empty answer.** Without a pass there are no observations, so every
//   source is a gap and every PR is `dataIncomplete` — the engine says "unknown", which is true,
//   rather than "ready", which would be a lie about a PR nobody looked at.
// * **No viewer, no evaluation.** Turn ("whose move") depends on who is asking. With no known
//   viewer the honest answer is that the view has not been evaluated, not somebody else's turn.

@MainActor
final class SavedViewsRuntime {
    private let coordinator: SavedViewsSnapshotCoordinator
    private var outcome: MonitorSnapshotOutcome?
    private var summary: SavedViewsRefreshSummary?

    /// Nil builds the app's own coordinator; the default has to be made here rather than in the
    /// parameter list, because its initialiser is main-actor isolated.
    init(coordinator: SavedViewsSnapshotCoordinator? = nil) {
        self.coordinator = coordinator ?? SavedViewsSnapshotCoordinator()
    }

    /// Timestamp of the pass the current answers describe, or nil before the first pass.
    private(set) var passAt: Date?

    /// Milestone counters, collected on their own schedule. Evaluation only reads them.
    let milestoneCache = SavedViewMilestoneCache()

    /// The heavy half of one PR, from the pass already recorded.
    ///
    /// The detail page is the only place a caller asks for one PR by name, and it must answer from
    /// the same pass the list came from: a second read here would let a row and its own detail
    /// disagree. Nothing is fetched, so a PR the pass did not cover answers `nil` — "this answer
    /// never looked at that PR", which is different from "that PR has no checks".
    ///
    /// `repository` is the wire's `owner/repo`, the same string the rows carry; matching on the
    /// owner alone would answer for a same-numbered PR in another repository of the same owner.
    func detail(repository: String, number: Int) -> SavedViewAPIPRDetail? {
        guard let outcome else { return nil }
        guard let observation = outcome.observations.first(where: { observation in
            observation.reference.repoFullName.lowercased() == repository.lowercased()
                && observation.reference.number == number
        }) else { return nil }

        // The pass's own decision about which captures may be evaluated at all. Reading
        // `outcome.captures` directly would present a capture this pass rejected for its head, and
        // "the checks were read" is not the same claim as "this capture answers the head asked for".
        let capture = summary?.evaluated[observation.reference.identifier]

        // REST jobs are what the `.ci` source read; `capture.checks` is the rollup's own second
        // read and carries no `check_run_url` identity to join on.
        let ciObservation = observation.observation(for: .ci)
        let jobs = (ciObservation?.payload?.ci?.checks ?? []).filter { $0.origin == .actionsJob }
        let rollup = capture?.evaluationChecks

        let threadObservation = observation.observation(for: .reviewThreads)
        // A payload is only an answer when the read completed; an incomplete thread read can carry
        // the threads it saw, but not the claim that they are all of them.
        let threadsComplete = threadObservation?.isComplete == true
        let threads = threadObservation?.payload?.reviewThreads

        return SavedViewAPIDetailBuilder.detail(
            checks: rollup.map { SavedViewDetailJoin.checks(rollup: $0, jobs: jobs) },
            threads: threads.map(SavedViewDetailJoin.threads),
            checksReadable: rollup != nil,
            checksConfirmedOnly: capture.map { !$0.ciUntrusted } ?? false,
            threadsReadable: threadsComplete
        )
    }

    /// Records one observation pass. `expectedHeads` comes from the PRs being monitored — the head
    /// the caller asked about — never from the captures themselves.
    func record(outcome: MonitorSnapshotOutcome, prs: [MonitoredPR], at date: Date) async {
        var references: [String: PullRequestReference] = [:]
        var expectedHeads: [String: String?] = [:]
        for pr in prs {
            references[pr.prNodeID] = pr.reference
            // Keyed by identifier, not node id: the coordinator looks this up by the identifier the
            // capture is addressed with, and a miss here would silently compare against nil.
            expectedHeads[pr.reference.identifier] = pr.headOID
        }
        summary = await coordinator.apply(
            captures: outcome.captures,
            references: references,
            expectedHeads: expectedHeads,
            at: date
        )
        self.outcome = outcome
        passAt = date
    }

    /// What the last pass says about the given rows, per identifier.
    ///
    /// Returns nothing but the evaluation input: this type does not know about views, membership or
    /// the wire. Those belong to the caller that has them.
    func evaluations(
        headers: [LocalPRSnapshot],
        rules: BlockerRules = BlockerRules(),
        viewer: ViewerContext?,
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> [String: SavedViewEvaluationInput] {
        guard let viewer else { return [:] }
        let mapping = snapshots(headers: headers)
        var result: [String: SavedViewEvaluationInput] = [:]
        for (identifier, snapshot) in mapping.snapshots {
            let assessment = BlockerEngine.evaluate(
                pr: snapshot, rules: rules, viewer: viewer, now: now, calendar: calendar
            )
            result[identifier] = SavedViewEvaluationInput(
                stageRaw: assessment.stage.rawValue,
                actorRaw: assessment.primaryActor.rawValue,
                blockers: assessment.blockers.map { item in
                    SavedViewAPIBlocker(
                        kind: item.kind.rawValue,
                        isBlocking: item.isBlocking,
                        severity: item.severity,
                        count: item.count,
                        since: item.since
                    )
                }
            )
        }
        return result
    }

    /// The whole answer, one view at a time.
    ///
    /// The snapshots are built once — one read, one set of facts — and then each view is evaluated
    /// with **its own members and its own rules**. A gap is reported per view from that view's own
    /// members: a PR whose evidence is missing in view A must not appear as unread in view B, which
    /// may not even contain it, and the same PR may legitimately hold two different stages in two
    /// views whose rules differ. That is not an inconsistency; it is what per-view rules mean.
    func evaluation(
        views: [SavedViewDefinition],
        snapshot: LocalSnapshot?,
        viewer: ViewerContext?,
        // The profile's own defaults, so a view that leaves a field unset resolves to the profile's
        // rule rather than the product's — the same rules Team Ops evaluates the same PR under.
        profileRules: BlockerRules = BlockerRules(),
        // The profile whose team scope a preset-bound built-in evaluates against. Nil for a
        // personal profile or an old catalog: a scoped view then reports unknown rather than
        // falling back to every tracked open PR.
        teamContext: TeamContext? = nil,
        now: Date = Date(),
        calendar: Calendar = .current,
        // Whether this round actually read the whole open set. Defaults to false so a caller that has not
        // said cannot be mistaken for one that did: an empty candidate pool on its own is not evidence of a
        // complete read, and must not turn an unread round into a confident zero.
        openSetComplete: Bool = false,
        lastCollectionAt: Date? = nil
    ) -> SavedViewsEvaluation {
        let mapping = snapshots(headers: Self.allRows(in: snapshot))

        var results: [SavedViewEvaluation] = []
        // One reading of the milestone cache for this round, shared by the aggregate view's membership
        // and by any single milestone view: two reads could describe different moments.
        let milestoneReadings = milestoneCache.progressByMilestoneKey()
        let trackedMilestones = views.compactMap { view -> MilestoneSections.TrackedMilestone? in
            guard view.kind == .milestone, let binding = view.source.milestone else { return nil }
            return MilestoneSections.TrackedMilestone(
                repository: binding.repo, title: binding.title, number: binding.number
            )
        }
        for definition in views {
            let rows = SavedViewsBridge.membershipRows(
                of: definition, in: snapshot,
                milestoneProgress: milestoneReadings,
                trackedMilestones: trackedMilestones
            )

            // A rule-derived view has no section of its own: its members are whichever candidates its own
            // rules select. The pool is evaluated once, and the same output both decides membership and
            // renders the view, so a badge and the rows behind it always describe one pass.
            var poolEvaluations: [String: SavedViewEvaluationInput] = [:]
            var poolIdentifiers: [String] = []
            var derivedViewAnswered = false
            var scopeEvidenceComplete = true
            var candidatePool = rows == nil ? SavedViewsBridge.candidates(of: definition, in: snapshot) : nil
            if let scope = definition.teamScope, SavedViewTeamScopeMatcher.applies(to: definition),
               let pool = candidatePool {
                switch SavedViewTeamScopeMatcher.evaluate(
                    scope: scope,
                    teamContext: teamContext,
                    candidates: pool,
                    snapshots: mapping.snapshots,
                    now: now
                ) {
                case .unknown:
                    candidatePool = nil
                case .scoped(let allowed, let complete):
                    candidatePool = pool.filter { allowed.contains("\($0.repository)#\($0.number)") }
                    scopeEvidenceComplete = complete
                }
            }
            if rows == nil, let viewer, let pool = candidatePool {
                let poolIDs = pool.map { "\($0.repository)#\($0.number)" }
                poolIdentifiers = poolIDs
                poolEvaluations = perViewEvaluations(
                    for: poolIDs, mapping: mapping,
                    rules: definition.blockerRules.resolved(defaults: profileRules), viewer: viewer,
                    now: now, calendar: calendar, includeDraftStaleness: definition.id == BuiltinViews.draftsID
                )
                // A complete list is not a complete judgement if any candidate could not be mapped.
                derivedViewAnswered = scopeEvidenceComplete && poolIDs.allSatisfy { poolEvaluations[$0] != nil }
            }
            let identifiers: [String]
            if let rows {
                identifiers = rows.map { "\($0.repository)#\($0.number)" }
            } else {
                identifiers = poolEvaluations
                    .filter { _, input in
                        RuleDerivedView.isMember(viewID: definition.id, stageRaw: input.stageRaw,
                                                 blockers: input.blockers)
                    }
                    .keys
                    .sorted()
            }
            // No viewer means "whose move" is unanswerable, so nothing is evaluated and every
            // source is unknown — an empty result must never read as "everything was read".
            let evaluations: [String: SavedViewEvaluationInput]
            let gaps: Set<SourceKind>
            if let viewer, rows != nil {
                // The milestone aggregate's rows are the winning observation of each pull request,
                // which need not be the copy `allRows` kept. Judging it from the list's copy would
                // give the card a stage from one observation and a row from another.
                let viewMapping = definition.id == BuiltinViews.milestonesID
                    ? snapshots(headers: rows ?? [])
                    : mapping
                evaluations = perViewEvaluations(
                    for: identifiers, mapping: viewMapping,
                    rules: definition.blockerRules.resolved(defaults: profileRules), viewer: viewer,
                    now: now, calendar: calendar
                )
                gaps = identifiers.reduce(into: Set<SourceKind>()) { partial, identifier in
                    partial.formUnion(viewMapping.snapshots[identifier]?.incompleteSources ?? Set(SourceKind.allCases))
                }
            } else if derivedViewAnswered {
                // The pool was evaluated with this view's rules; the members are the same output filtered,
                // never a second evaluation. An empty candidate set here is a real answer — nothing in this
                // view — so the sources are read from the candidates that were considered.
                evaluations = poolEvaluations.filter { identifiers.contains($0.key) }
                // Coverage is read from every candidate that was considered, not from the members: an empty
                // view is only a real zero when the pool itself was read in full, and an unread pool is
                // unknown however few members it happened to yield.
                gaps = openSetComplete
                    ? poolIdentifiers.reduce(into: Set<SourceKind>()) { partial, identifier in
                        let pr = mapping.snapshots[identifier]
                        partial.formUnion(pr?.incompleteSources ?? Set(SourceKind.allCases))
                        if definition.id == BuiltinViews.draftsID,
                           pr?.isDraft == true, pr?.lastHumanActivityAt == nil {
                            partial.insert(.conversationComments)
                        }
                    }
                    : Set(SourceKind.allCases)
            } else {
                evaluations = [:]
                gaps = Set(SourceKind.allCases)
            }
            results.append(contentsOf: SavedViewsBridge.evaluation(
                views: [definition],
                snapshot: snapshot,
                // Counters this app has actually read; absent means "not collected", which the
                // service reports as unavailable rather than as zero.
                progress: milestoneCache.progress(for: [definition], now: now),
                milestoneProgress: milestoneReadings,
                trackedMilestones: trackedMilestones,
                incompleteSources: gaps,
                evaluations: evaluations,
                derivedMembershipKnown: derivedViewAnswered && openSetComplete,
                lastCollectionAt: lastCollectionAt,
                now: now
            ).views)
        }
        return SavedViewsEvaluation(
            // When this answer was built — not when the data arrived. `lastSyncedAt` is the field
            // that says the latter, and it stays nil until a sync actually happens.
            generatedAt: snapshot?.generatedAt ?? now,
            views: results
        )
    }

    /// One view's PRs, judged by that view's rules.
    func perViewEvaluations(
        for identifiers: [String],
        mapping: SavedViewSnapshotMapping.Result,
        rules: BlockerRules,
        viewer: ViewerContext,
        now: Date,
        calendar: Calendar,
        includeDraftStaleness: Bool = false
    ) -> [String: SavedViewEvaluationInput] {
        var result: [String: SavedViewEvaluationInput] = [:]
        for identifier in identifiers {
            guard let pr = mapping.snapshots[identifier] else { continue }
            let assessment = BlockerEngine.evaluate(
                pr: pr, rules: rules, viewer: viewer, now: now, calendar: calendar
            )
            var blockers = assessment.blockers.map { item in
                SavedViewAPIBlocker(kind: item.kind.rawValue, isBlocking: item.isBlocking,
                                   severity: item.severity, count: item.count, since: item.since)
            }
            // Draft membership and this priority metric are independent; the engine preserves the draft stage.
            if includeDraftStaleness, assessment.stage == .draft, let last = pr.lastHumanActivityAt,
               let hours = BlockerEngine.effectiveHours(from: last, to: now,
                    excludeWeekends: rules.excludeWeekendsForStaleness, calendar: calendar),
               hours >= Double(rules.staleHours) {
                blockers.append(SavedViewAPIBlocker(kind: BlockerKind.stale.rawValue,
                    isBlocking: true, severity: 50, count: Int(hours), since: last))
            }
            result[identifier] = SavedViewEvaluationInput(stageRaw: assessment.stage.rawValue,
                actorRaw: assessment.primaryActor.rawValue, blockers: blockers)
        }
        return result
    }

    /// Every row the app is showing, across sections, one per PR.
    static func allRows(in snapshot: LocalSnapshot?) -> [LocalPRSnapshot] {
        guard let snapshot else { return [] }
        let sections = snapshot.pullRequests
        var seen = Set<String>()
        return (sections.authored + sections.reviewRequests + sections.mentioned
            + sections.directMentions + sections.mergedLast24h)
            .filter { seen.insert("\($0.repository)#\($0.number)").inserted }
    }

    /// Every observation the cache holds, in section order and **without** dropping repeats.
    ///
    /// The same pull request can appear in two sections with different facts — an older `OPEN` copy
    /// under `authored`, a newer merged one under `mergedLast24h`. `allRows` keeps the first occurrence
    /// per exact spelling, which is the right answer for a list and the wrong one for a consumer that
    /// must choose the newest observation. The milestone aggregate chooses, so it takes the raw
    /// observations and lets `MilestoneSections` pick.
    static func rawRows(in snapshot: LocalSnapshot?) -> [LocalPRSnapshot] {
        guard let snapshot else { return [] }
        let sections = snapshot.pullRequests
        return sections.authored + sections.reviewRequests + sections.mentioned
            + sections.directMentions + sections.mergedLast24h
    }

    /// The mapping itself, exposed so a caller can report what the join could not place.
    func snapshots(headers: [LocalPRSnapshot]) -> SavedViewSnapshotMapping.Result {
        let members = Set(headers.map { "\($0.repository)#\($0.number)" })
        return SavedViewSnapshotMapping.snapshots(
            pass: summary ?? SavedViewsRefreshSummary(),
            headers: headers,
            observations: outcome?.observations ?? [],
            readyForReview: outcome?.readyForReview ?? [:],
            members: members
        )
    }
}
