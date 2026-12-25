import Foundation

// MARK: - Saved Views F · app data bridge
//
// Where the app's own state becomes the evaluation `SavedViewsService` answers from.
//
// Two rules decide what this file may say:
//
// * **A view's membership comes from that view's rules.** The snapshot arrives in sections
//   (authored, review requests, mentions, merged today); a builtin view maps to the sections that
//   define it. A milestone view names every fact its membership needs — a repository and a
//   milestone title — so it filters the tracked rows itself. A search view's rules are not applied
//   here: handing it another view's PRs would be a plausible-looking lie, and the service refuses
//   to answer such a view rather than inventing its contents.
// * **Nothing is inferred.** Turn, stage, blockers and milestone counters belong to #18's mapping.
//   Until that lands they are unknown here, and the missing sources are named as incomplete by the
//   caller who actually collected them.

enum SavedViewsBridge {

    /// A placeholder stage for a PR whose evaluation has not been wired yet. It is deliberately a
    /// string this build does not recognise, so every surface shows `stage unknown` instead of
    /// filing the PR under a stage nobody computed.
    static let unknownStage = "unknown"

    /// - Parameter incompleteSources: what this round actually failed to read, as observed by the
    ///   caller. It is a parameter rather than a constant so it can shrink when #18 starts
    ///   collecting those sources — a hardcoded "everything is incomplete" would never clear.
    static func evaluation(
        views: [SavedViewDefinition],
        snapshot: LocalSnapshot?,
        progress: [String: SavedViewMilestoneProgress] = [:],
        /// Readings keyed by the milestone itself (`owner/repo#number`), for the aggregate view. The
        /// per-view `progress` above is keyed by view id and cannot place a reading on a milestone.
        milestoneProgress: [String: SavedViewMilestoneProgress] = [:],
        /// The profile's milestone bindings, so the aggregate's membership uses the same placement
        /// rules (rename aliases included) as the sections the panel draws.
        trackedMilestones: [MilestoneSections.TrackedMilestone] = [],
        incompleteSources: Set<SourceKind>,
        evaluations: [String: SavedViewEvaluationInput] = [:],
        derivedMembershipKnown: Bool = false,
        lastCollectionAt: Date? = nil,
        now: Date = Date()
    ) -> SavedViewsEvaluation {
        // `generatedAt` answers "when was this answer built", not "when did the data arrive".
        // With no snapshot the answer is still built now; 1970 would say the data is ancient and
        // contradict `lastSyncedAt`, which stays nil precisely because nothing was synced.
        let generatedAt = snapshot?.generatedAt ?? now
        let sections = snapshot.map {
            Sections(
                snapshot: $0,
                evaluations: evaluations,
                milestoneProgress: milestoneProgress,
                trackedMilestones: trackedMilestones
            )
        } ?? Sections()
        let incomplete = SourceKind.allCases
            .filter { incompleteSources.contains($0) }
            .map(\.rawValue)
            .sorted()

        return SavedViewsEvaluation(
            generatedAt: generatedAt,
            views: views.map { definition in
                let membership = sections.membership(of: definition, derivedMembershipKnown: derivedMembershipKnown)
                return SavedViewEvaluation(
                    id: definition.id,
                    name: definition.name,
                    kind: definition.kind.rawValue,
                    scope: definition.scope.rawValue,
                    isPinned: definition.display.pinned,
                    isHidden: definition.isHidden,
                    lastSyncedAt: membership == nil ? nil : lastCollectionAt,
                    prs: membership ?? [],
                    // A view this build can locate in a snapshot section lists those PRs; anything
                    // else reports its membership as unknown.
                    membershipKnown: membership != nil,
                    // Milestone counters are #18 data; a view without them reports unknown counts.
                    progress: definition.kind == .milestone ? progress[definition.id] : nil,
                    incompleteSources: incomplete
                )
            }
        )
    }

    /// The rows a view contains, or nil when this build cannot locate its membership. The runtime
    /// uses this to evaluate each view against its own members instead of every row on screen.
    static func membershipRows(
        of definition: SavedViewDefinition,
        in snapshot: LocalSnapshot?,
        milestoneProgress: [String: SavedViewMilestoneProgress] = [:],
        trackedMilestones: [MilestoneSections.TrackedMilestone] = []
    ) -> [LocalPRSnapshot]? {
        guard let snapshot else { return nil }
        return Sections(
            snapshot: snapshot,
            evaluations: [:],
            milestoneProgress: milestoneProgress,
            trackedMilestones: trackedMilestones
        ).rows(of: definition)
    }

    /// The candidates a rule-derived view selects from. Never a membership answer: the view's own rules
    /// decide which of them are members, and this bridge does not apply rules.
    static func candidates(
        of definition: SavedViewDefinition,
        in snapshot: LocalSnapshot?
    ) -> [LocalPRSnapshot]? {
        guard let snapshot else { return nil }
        return Sections(snapshot: snapshot, evaluations: [:]).candidates(of: definition)
    }

    // MARK: - Sections

    private struct Sections {
        var authored: [SavedViewEvaluationPR]?
        var reviewRequests: [SavedViewEvaluationPR]?
        var mentions: [SavedViewEvaluationPR]?
        var mergedLast24h: [SavedViewEvaluationPR]?
        // The rows themselves, so a caller can evaluate a view against its own membership.
        var authoredRows: [LocalPRSnapshot]?
        var reviewRequestRows: [LocalPRSnapshot]?
        var mentionedRows: [LocalPRSnapshot]?
        /// Whether a snapshot was read at all. "No snapshot" and "a snapshot with no rows" are
        /// different answers: the first cannot know the aggregate's membership, the second can.
        var hasSnapshot = false
        /// The rows the rule-derived views read: everything this build tracks, deduped.
        var openRows: [LocalPRSnapshot]?
        /// Every observation the cache holds, repeats kept and merged rows included: the aggregate has
        /// to choose the newest itself, and a pre-filter here would decide the question before it was
        /// asked — an old `OPEN` authored copy would outlive the newer merged one.
        var allObservations: [LocalPRSnapshot] = []

        /// The profile's milestone bindings, so the aggregate places a tracked milestone's rows —
        /// including a renamed one — exactly as the panel does.
        var trackedMilestones: [MilestoneSections.TrackedMilestone] = []

        /// Milestone readings keyed `owner/repo#number`, for the aggregate's closed-state exclusion.
        var milestoneProgress: [String: SavedViewMilestoneProgress] = [:]

        /// One PR's evaluated answer, keyed by `owner/repo#number`.
        var evaluations: [String: SavedViewEvaluationInput] = [:]

        init() {}

        init(
            snapshot: LocalSnapshot,
            evaluations: [String: SavedViewEvaluationInput],
            milestoneProgress: [String: SavedViewMilestoneProgress] = [:],
            trackedMilestones: [MilestoneSections.TrackedMilestone] = []
        ) {
            self.evaluations = evaluations
            self.milestoneProgress = milestoneProgress
            self.trackedMilestones = trackedMilestones
            hasSnapshot = true
            let sections = snapshot.pullRequests
            authoredRows = sections.authored
            reviewRequestRows = sections.reviewRequests
            mentionedRows = Self.dedupe(sections.mentioned + sections.directMentions)
            // The rule-derived views — blocked, ready, CI failing, unassigned, drafts — are not
            // sections of their own: they read the same pull requests the tracked sections hold and
            // let their rules decide. Their membership is therefore the union of what this build
            // tracks, not every open pull request in the watched repositories, and a view built on
            // this must not be described as exhaustive.
            openRows = Self.dedupe(sections.authored + sections.reviewRequests
                + sections.mentioned + sections.directMentions)
                .filter { $0.state.caseInsensitiveCompare(PRState.open.rawValue) == .orderedSame }
            allObservations = sections.authored + sections.reviewRequests
                + sections.mentioned + sections.directMentions + sections.mergedLast24h
            authored = map(sections.authored)
            reviewRequests = map(sections.reviewRequests)
            mentions = map(Self.dedupe(sections.mentioned + sections.directMentions))
            mergedLast24h = map(sections.mergedLast24h)
        }

        /// One row per PR: a PR named both directly and in a mention is one PR.
        static func dedupe(_ prs: [LocalPRSnapshot]) -> [LocalPRSnapshot] {
            var seen = Set<String>()
            return prs.filter { seen.insert("\($0.repository)#\($0.number)").inserted }
        }

        /// nil means "this view's membership cannot be determined from the snapshot".
        ///
        /// The rows are handed out as well as the mapped entries: the caller evaluates each view
        /// with that view's rules, so it needs the same membership the view will display.
        func rows(of definition: SavedViewDefinition) -> [LocalPRSnapshot]? {
            switch definition.id {
            case BuiltinViews.authoredID: return authoredRows
            case BuiltinViews.reviewRequestedID: return reviewRequestRows
            case BuiltinViews.mentionsID: return mentionedRows
            case BuiltinViews.blockedID, BuiltinViews.readyID, BuiltinViews.ciFailingID,
                 BuiltinViews.unassignedID, BuiltinViews.draftsID:
                // These five are rules, not sections: their members are whatever their own rules
                // select out of the candidates, and this bridge does not apply rules. Returning the
                // candidate pool here would present every tracked pull request as blocked, ready,
                // failing and a draft all at once. Unknown until the runtime has evaluated them.
                return nil
            case BuiltinViews.milestonesID:
                // No snapshot at all is "this build cannot say", not "there is nothing": the
                // difference is what a badge shows as unknown instead of zero.
                guard hasSnapshot else { return nil }
                // The aggregate is a section of its own, and its members are exactly the rows its own
                // builder places: read from the same function the view draws, so the number a badge
                // shows and the sections the panel opens cannot disagree — including a milestone the
                // cache read as closed, which is in neither.
                //
                // Unknown rather than a shorter list when any row the builder saw could not be placed
                // (its evidence never answered, or its title names two milestones): a number computed
                // from the rows that happened to be placeable would understate the view. A row the
                // newest observation settles — an old unanswered copy of a now-answered pull request —
                // never reaches that count, because the builder chose the answer first.
                let built = MilestoneSections.build(
                    rows: allObservations,
                    tracked: trackedMilestones,
                    progress: milestoneProgress
                )
                guard built.unplacedRowCount == 0 else { return nil }
                // The winning snapshot per row, not the first copy in the snapshot arrays: the badge
                // must count the pull request the panel draws.
                var seen = Set<String>()
                return built.sections.flatMap { section in
                    section.rows.compactMap { row in
                        seen.insert(row.identity).inserted ? row.snapshot : nil
                    }
                }
            default:
                // A milestone view names the pull requests it contains — a repository and a
                // milestone title — so its membership can be read off the tracked rows. A custom
                // search has rules only its own evaluation can apply, and an unknown builtin is
                // still a builtin.
                if definition.kind == .milestone { return milestoneRows(of: definition) }
                return nil
            }
        }

        /// The tracked pull requests in the repository a milestone view names whose milestone
        /// title is the one it names.
        ///
        /// Unknown rather than empty when the evidence cannot answer: with no tracked row from
        /// that repository, nothing says whether the repository is watched at all; and a tracked
        /// row whose own milestone was never recorded cannot be excluded, because dropping it
        /// would turn "not collected" into "not a member". `milestoneKnown` is what makes that
        /// difference readable — a row from a current snapshot always answered the question, so a
        /// pull request that has left a milestone stops matching instead of lingering.
        private func milestoneRows(of definition: SavedViewDefinition) -> [LocalPRSnapshot]? {
            guard let binding = definition.source.milestone else { return nil }
            let repo = binding.repo.trimmingCharacters(in: .whitespacesAndNewlines)
            let title = binding.title.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !repo.isEmpty, !title.isEmpty, let pool = openRows else { return nil }
            let inRepo = pool.filter { $0.repository.caseInsensitiveCompare(repo) == .orderedSame }
            guard !inRepo.isEmpty, inRepo.allSatisfy({ $0.milestoneKnown == true }) else { return nil }
            return inRepo.filter { row in
                guard let milestone = row.milestoneTitle else { return false }
                return milestone.caseInsensitiveCompare(title) == .orderedSame
            }
        }

        /// The pull requests a rule-derived view may select from. This is a candidate pool and never a
        /// membership answer: the view's own rules decide which of them are members.
        func candidates(of definition: SavedViewDefinition) -> [LocalPRSnapshot]? {
            switch definition.id {
            case BuiltinViews.blockedID, BuiltinViews.readyID, BuiltinViews.ciFailingID,
                 BuiltinViews.unassignedID, BuiltinViews.draftsID:
                return openRows
            default:
                return nil
            }
        }

        /// nil means "this view's membership cannot be determined from the snapshot".
        func membership(of definition: SavedViewDefinition, derivedMembershipKnown: Bool) -> [SavedViewEvaluationPR]? {
            if let rows = rows(of: definition) { return map(rows) }
            guard derivedMembershipKnown, let candidates = candidates(of: definition) else { return nil }
            return map(candidates.filter { evaluations["\($0.repository)#\($0.number)"] != nil })
        }

        /// nil when any PR in the section cannot be represented: dropping it silently would
        /// understate the view, and inventing a link would misdirect the reader.
        private func map(_ prs: [LocalPRSnapshot]) -> [SavedViewEvaluationPR]? {
            var result: [SavedViewEvaluationPR] = []
            for pr in prs {
                guard let url = Self.link(for: pr) else { return nil }
                // Stage and turn come from the engine's own judgement of this pass's evidence. A PR
                // no pass evaluated stays `unknown`: it is not "open", and it is not somebody's turn.
                let evaluation = evaluations["\(pr.repository)#\(pr.number)"]
                result.append(SavedViewEvaluationPR(
                    repository: pr.repository,
                    number: pr.number,
                    title: pr.title,
                    authorLogin: pr.author,
                    url: url,
                    stageRaw: evaluation?.stageRaw ?? unknownStage,
                    actorRaw: evaluation?.actorRaw ?? unknownStage,
                    blockers: evaluation?.blockers ?? [],
                    updatedAt: pr.updatedAt,
                    // The snapshot does carry a real merge time; a state string cannot prove recency.
                    mergedAt: pr.mergedAt,
                    ciStatus: pr.ciStatus
                ))
            }
            return result
        }

        private func merge(
            _ lhs: [SavedViewEvaluationPR]?, _ rhs: [SavedViewEvaluationPR]?
        ) -> [SavedViewEvaluationPR]? {
            guard let lhs, let rhs else { return nil }
            var seen = Set<String>()
            return (lhs + rhs).filter { seen.insert("\($0.repository)#\($0.number)").inserted }
        }

        /// The collected link, or the canonical one for a PR whose repository and number are known.
        /// `https://github.com/o/r/pull/n` is the address of that PR, not a guess about it.
        private static func link(for pr: LocalPRSnapshot) -> URL? {
            if let url = URL(string: pr.url) { return url }
            let repository = pr.repository.trimmingCharacters(in: .whitespacesAndNewlines)
            guard repository.contains("/"), pr.number > 0 else { return nil }
            return URL(string: "https://github.com/\(repository)/pull/\(pr.number)")
        }
    }
}

// MARK: - One round of readings for the bar

extension SavedViewsBridge {
    /// Superseded by `SlotReadings.readings(slots:pullRequests:openSetComplete:evaluations:)`, which also
    /// reads All from the full open set and reuses the panel's own unread and attention judgements. This one
    /// only has evaluations to work from, so it cannot do either; it is kept until the integration tree has
    /// moved over, and both now agree that a number is clickable.
    ///
    /// The readings the menu bar, the status bar badge and the rail all show for one round, keyed by the
    /// identity of the thing occupying the slot: a view's id, or `PinnedSlots.allID` for the fixed slot.
    ///
    /// Everything here comes from the evaluations of the same round, so two surfaces cannot show numbers
    /// from two different passes. A slot whose view this round could not answer — no evaluation, unknown
    /// membership, or a source that did not reply — carries no number at all: a badge that says zero
    /// because a source was missing is a lie the reader cannot detect.
    static func slotReadings(
        slots: PinnedSlots,
        evaluations: [SavedViewEvaluation]
    ) -> [String: SlotReading] {
        let byID = Dictionary(evaluations.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })

        // The fixed slot is every pull request this round answered for, pooled across views they belong
        // to. Identities dedupe, so a pull request in two views counts once.
        var pooled: Set<PullRequestIdentity> = []
        var pooledIncomplete = false
        for evaluation in evaluations {
            guard evaluation.membershipKnown, evaluation.incompleteSources.isEmpty else {
                pooledIncomplete = true
                continue
            }
            for pr in evaluation.prs {
                pooled.insert(PullRequestIdentity(repository: pr.repository, number: pr.number))
            }
        }

        var readings: [String: SlotReading] = [:]
        for occupant in slots.occupants {
            switch occupant {
            case .empty, .unknown:
                // A pinned view this build cannot resolve is not an answer, and neither is an empty slot.
                continue

            case .fixed(let id):
                readings[id] = pooledIncomplete
                    ? SlotReading(count: nil, coverage: .incomplete, countedIdentities: pooled,
                                  filterIdentities: pooled, hasSubFilter: true)
                    : SlotReading(count: pooled.count, coverage: .known, countedIdentities: pooled,
                                  filterIdentities: pooled, hasSubFilter: true)

            case .view(let id):
                guard let evaluation = byID[id],
                      evaluation.membershipKnown,
                      evaluation.incompleteSources.isEmpty
                else {
                    readings[id] = SlotReading(count: nil, coverage: .incomplete,
                                               countedIdentities: [], filterIdentities: [],
                                               hasSubFilter: true)
                    continue
                }
                let identities = Set(evaluation.prs.map {
                    PullRequestIdentity(repository: $0.repository, number: $0.number)
                })
                // Counted and filtered are the same set here: the sub-filter some views apply (the ready
                // slot's idle window, for one) is decided by the rules that produced the rows, so this
                // round has already applied it. A view that keeps a PR visible but out of its number
                // must say so when it is evaluated; this function does not invent the difference.
                readings[id] = SlotReading(count: identities.count, coverage: .known,
                                           countedIdentities: identities, filterIdentities: identities,
                                           hasSubFilter: true)
            }
        }
        return readings
    }
}

// MARK: - Which candidates belong to a rule-derived view

/// The five views that are rules over the tracked pull requests rather than sections of them. Their members
/// are decided from the same evaluation that renders them, never from a second pass, so the number a badge
/// shows and the rows a click opens cannot disagree.
enum RuleDerivedView {
    static let ids: Set<String> = [
        BuiltinViews.blockedID, BuiltinViews.readyID, BuiltinViews.ciFailingID,
        BuiltinViews.unassignedID, BuiltinViews.draftsID
    ]

    static func isMember(viewID: String, stageRaw: String, blockers: [SavedViewAPIBlocker]) -> Bool {
        switch viewID {
        case BuiltinViews.blockedID:
            return stageRaw == PRStage.blocked.rawValue
        case BuiltinViews.readyID:
            return stageRaw == PRStage.ready.rawValue
        case BuiltinViews.draftsID:
            return stageRaw == PRStage.draft.rawValue
        case BuiltinViews.ciFailingID:
            return blockers.contains { $0.kind == BlockerKind.ciFailed.rawValue }
        case BuiltinViews.unassignedID:
            return blockers.contains { $0.kind == BlockerKind.unassignedReview.rawValue }
        default:
            return false
        }
    }
}
