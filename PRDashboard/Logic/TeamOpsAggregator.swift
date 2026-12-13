import Foundation

/// The planner window's arithmetic: four cards, three tables and four standup buckets from one
/// snapshot of the team's pull requests.
///
/// Pure on purpose — clock, calendar and rules are inputs, nothing is read from the environment or
/// the disk (the same convention `BlockerEngine` follows). Two runs on the same input produce the
/// same value, down to the order of every array.
///
/// The rule that is easiest to get wrong is **which numbers follow the filter**. The four cards and
/// the standup buckets describe what the person is looking at, so they follow `visiblePRIDs`. Review
/// load, the bottleneck matrix and the CI common-cause banner are team-level facts: filtering them
/// would recommend the least busy engineer after hiding everyone who is actually busy.
enum TeamOpsAggregator {

    /// Members above this are degraded: only those with an actual review involvement are evaluated
    /// per PR, and the rest are reported so the window can say so instead of quietly showing less.
    static let memberCap = TeamLimits.maxMembers

    static func summary(_ input: TeamOpsInput) -> TeamOpsSummary {
        let allPRs = deduped(input.allPRs)
        let assessments = assessed(allPRs, input: input)
        let members = resolveTeamMembers(
            input.teamContext,
            sync: input.syncOutcome,
            now: input.now
        ).members
        // Two different questions, deliberately two sets: the cards and the median describe the
        // visible set the person is looking at, while the summary's own `incompleteSources` is the
        // whole team's truth for reporting. Feeding the full-set gaps to the cards meant one
        // filtered-away PR with a missing source blanked a number every visible PR could support.
        let incomplete = allPRs.reduce(into: Set<SourceKind>()) { $0.formUnion($1.incompleteSources) }

        let visible = allPRs.filter { input.visiblePRIDs.contains(PRKey($0)) }
        let visibleAssessments = assessments.filter { input.visiblePRIDs.contains(PRKey($0.pr)) }
        let visibleIncomplete = visible.reduce(into: Set<SourceKind>()) { $0.formUnion($1.incompleteSources) }
        // The radar reports blockers only on open PRs, so its evidence is judged on the team-wide
        // **open** set — not the filtered `visible` set, and not merged/closed PRs (which
        // short-circuit in the engine and are not re-observed each pass, so they legitimately have
        // no timeline). The per-PR verdict is `stageIsDecidable`; this set only decides which PRs
        // it is asked about. The radar needs every open PR read in this pass; a pass observes at
        // most `maxPRsPerPass` (stalest first), so a team with more open PRs than that keeps the
        // radar unknown — by design: "not observed" is not "no blockers".
        let openPRs = allPRs.filter { $0.state == .open }

        return TeamOpsSummary(
            cards: cards(
                visible: visible,
                assessments: visibleAssessments,
                incomplete: visibleIncomplete,
                membershipKnown: input.visibleMembershipKnown
            ),
            bottlenecks: bottlenecks(allPRs: assessments, members: members, input: input),
            reviewLoad: reviewLoad(
                allPRs: allPRs,
                assessments: assessments,
                members: members,
                input: input
            ),
            ciCommonCause: ciCommonCause(allPRs: allPRs, threshold: input.teamContext.ciCommonCauseThreshold),
            standupBuckets: standupBuckets(
                visibleAssessments: visibleAssessments,
                allPRs: visible,
                membershipKnown: input.visibleMembershipKnown,
                input: input
            ),
            degradedMembers: degradedMembers(members: members, allPRs: allPRs),
            asOf: input.now,
            incompleteSources: incomplete,
            // The team-wide tables are the full set only once the collection has completed **and**
            // the sources that can produce or hide a blocker were actually read. A completed PR set
            // with an unread `.reviewThreads` (or any merge-decision source) is not "no blockers" —
            // it is "we cannot say", exactly as the cards already report. `ciCommonCause` has the
            // same failure through an unread `.ci`, so it gates on `.ci` alone. `reviewLoad` carries
            // its own fact per member (`isUnknown`).
            scope: Scope(
                cardsFollowFilter: true,
                standupFollowsFilter: true,
                reviewLoadIsFullSet: true,
                bottlenecksAreFullSet: input.openSetComplete
                    && openPRs.allSatisfy(\.stageIsDecidable),
                ciCommonCauseIsFullSet: input.openSetComplete && !incomplete.contains(.ci)
            )
        )
    }

    // MARK: - Cards (§4.4)

    private static func cards(
        visible: [PRSnapshot],
        assessments: [Assessed],
        incomplete: Set<SourceKind>,
        membershipKnown: Bool
    ) -> Cards {
        // The cards describe what the person is looking at, so they cannot be stated until that set
        // is known. An unread view hands over an empty hit set; drawing `0` from it would report
        // "nothing is blocked" about a filter nobody evaluated. All four are `—`: the median rests
        // on the same rows.
        guard membershipKnown else {
            return Cards(
                active: .incomplete,
                blocked: .incomplete,
                readyToMerge: .incomplete,
                medianReviewWait: .incomplete
            )
        }
        // A view whose *rows* arrived with missing sources is still drawn from those rows: what is
        // on screen is the part that could be judged, and the card's own source gates below say so.
        // That lower bound is deliberate (Jonathan, 2026-12-13) — unlike an unknown filter set,
        // which supports no number at all.
        // "Active" is a statement about state, so the header source decides whether it can be said.
        let active: CardCount = incomplete.contains(.header)
            ? .incomplete
            : .value(visible.filter { $0.state == .open }.count)

        // Blocked reports blockers on open PRs only, so its evidence is judged per PR on the
        // visible **open** set with the same verdict the radar and the standup use. A gap in any
        // source that can hide a blocker (not just the merge sources) — or a timeline this pass
        // never asked for — leaves that PR's stage a guess, and "阻塞 0" would read as good news.
        // Merged/closed PRs short-circuit in the engine and are not re-observed each pass, so they
        // legitimately have no timeline: `state == .open` keeps them from pinning the card to `—`.
        // Blocked now shares the standup's per-PR verdict; Ready still gates on the merge-source
        // set until the cards/median follow-up lands (KongPilot's review log). That asymmetry is
        // deliberate — do not "fix" one side into the other without that follow-up.
        let blockedIsUnknown = visible.contains { $0.state == .open && !$0.stageIsDecidable }
        let blocked: CardCount = blockedIsUnknown
            ? .incomplete
            : .value(assessments.filter { $0.assessment.stage == .blocked }.count)
        // Ready keeps the merge-source gate (deliberately not in this change's scope). A number
        // here would be the most convincing lie on the screen: "ready 0" reads as good news.
        let readyMergeSourcesIncomplete = !incomplete.isDisjoint(with: PRSnapshot.mergeDecisionSources)
        let ready: CardCount = readyMergeSourcesIncomplete
            ? .incomplete
            : .value(assessments.filter { $0.assessment.stage == .ready }.count)

        return Cards(
            active: active,
            blocked: blocked,
            readyToMerge: ready,
            medianReviewWait: medianReviewWait(assessments: assessments, incomplete: incomplete)
        )
    }

    private static func medianReviewWait(assessments: [Assessed], incomplete: Set<SourceKind>) -> MedianHours {
        guard !incomplete.contains(.timeline) else { return .incomplete }
        // The sample set is "PRs genuinely waiting for review", but `BlockerEngine` folds a PR whose
        // merge-decision sources are incomplete down to `.inReview` (it cannot claim `.ready`). Such a
        // PR may already be approved and queued — its `.inReview` is a completeness fallback, not a
        // wait — so including it would let a failed CI read move the median. Judge this **per PR**:
        // a gap in the merge-decision sources makes that one PR's stage unknowable, so the median is
        // `.incomplete` rather than a confident number over a sample set a collection failure chose.
        // A gap only in a non-merge source (`.conversationComments` and the like) leaves the stage
        // certain, so the sample is kept.
        let unjudgeableSample = assessments.contains { assessed in
            assessed.assessment.stage == .inReview && assessed.pr.dataIncomplete
        }
        guard !unjudgeableSample else { return .incomplete }
        let waits = assessments.compactMap { assessed -> TimeInterval? in
            guard assessed.assessment.stage == .inReview, let start = assessed.pr.reviewStartAt else { return nil }
            return max(0, assessed.now.timeIntervalSince(start))
        }
        guard !waits.isEmpty else { return .noSamples }
        let sorted = waits.sorted()
        let median: TimeInterval
        if sorted.count.isMultiple(of: 2) {
            median = (sorted[sorted.count / 2 - 1] + sorted[sorted.count / 2]) / 2
        } else {
            median = sorted[sorted.count / 2]
        }
        return .hours(Int((median / 3600).rounded()))
    }

    // MARK: - Review load (§4.3: always the full set)

    private static func reviewLoad(
        allPRs: [PRSnapshot],
        assessments: [Assessed],
        members: [TeamMember],
        input: TeamOpsInput
    ) -> [MemberLoad] {
        let degraded = Set(degradedMembers(members: members, allPRs: allPRs))
        let judged = members.filter { !degraded.contains($0.login) }

        // The open count reads exactly one collection: `requestedReviewerLogins`, filled only when
        // `.reviewRequests` was collected. If that read failed, the set is empty and every member
        // looks free, so the whole table's `open` is unknown and nobody is picked. This cannot be
        // narrowed per member — a member at `open 0` is only a fact when the read that would have
        // put them at >0 actually ran.
        //
        // `.reviews` is deliberately *not* here. The count no longer consults verdicts (a re-request
        // is outstanding again, finding ②), so a missing review history cannot change `open`; it
        // only affects which members count as involved, handled in `degradedMembers`.
        //
        // Only open PRs are counted below, so only their gaps can change a count. There are two
        // independent reasons `open` is unknown rather than zero, kept as two conditions on
        // purpose — a future fix to one must not silently change the other:
        //   1. the whole open set was never collected: an empty `allPRs` before the first pass is
        //      "not collected", not "nobody is busy";
        //   2. the set was collected but its `.reviewRequests` source did not read.
        let openSetUnread = !input.openSetComplete
        let openRequestsUnread = allPRs.contains {
            $0.state == .open && $0.incompleteSources.contains(.reviewRequests)
        }

        var loads: [MemberLoad] = judged.map { member in
            if openSetUnread {
                return MemberLoad(login: member.login, displayName: member.displayName, isUnknown: true)
            }
            if openRequestsUnread {
                return MemberLoad(login: member.login, displayName: member.displayName, isUnknown: true)
            }
            // A member's own SLA wins over the team threshold; the team default is the fallback.
            // The override is the number Settings shows for this person, so counting overdue against
            // a different number here would report "no overdue reviews" for a request the person is
            // already past their own deadline on.
            let overdueThresholdHours = member.slaHours ?? input.teamContext.loadThresholds.overdueReviewHours
            let overdueThreshold = TimeInterval(overdueThresholdHours * 3600)
            var open = 0
            var overdue = 0
            var overdueUnknown = false
            for assessed in assessments {
                guard assessed.pr.state == .open else { continue }
                let pr = assessed.pr
                let login = member.login
                let isRequested = pr.requestedReviewerLogins.contains {
                    $0.caseInsensitiveCompare(login) == .orderedSame
                }
                guard isRequested else { continue }
                // **No "has a verdict, so it is done" shortcut.** GitHub drops a reviewer's pending
                // request when they submit, so a login in both `requestedReviewerLogins` and
                // `latestReviewerStates` means "reviewed, then asked again" — an outstanding
                // request, not a finished one. `BlockerEngine.changesRequestedActor` reads the same
                // shape the same way; the two must not disagree about what a re-request means.
                // A request cleared by the submission is simply absent from `requestedReviewerLogins`.
                open += 1
                if let start = pr.reviewStartAt {
                    let waited = assessed.now.timeIntervalSince(start)
                    if waited > overdueThreshold {
                        overdue += 1
                    }
                } else {
                    // Counted but not dated: the SLA start is unknown, so "not overdue" would be a
                    // guess. `open` stays a fact; only `overdue` becomes `—`.
                    overdueUnknown = true
                }
            }
            return MemberLoad(
                login: member.login,
                displayName: member.displayName,
                openReviews: open,
                overdueReviews: overdue,
                isBusy: open >= input.teamContext.loadThresholds.busyOpenReviews,
                isOverdueUnknown: overdueUnknown
            )
        }

        // A table of unknowns has nothing to rank: marking the first three "recommended" would be
        // the exact false claim the unknown state exists to prevent. Either reason withholds the pick.
        guard !openSetUnread else { return loads }
        guard !openRequestsUnread else { return loads }

        // Deterministic order: busiest last so "who has room" reads top-down, ties by login.
        loads.sort { lhs, rhs in
            if lhs.openReviews != rhs.openReviews { return lhs.openReviews < rhs.openReviews }
            return lhs.login.lowercased() < rhs.login.lowercased()
        }
        for index in loads.indices where index < 3 && !loads[index].isBusy {
            loads[index].isRecommended = true
        }
        return loads
    }

    private static func degradedMembers(members: [TeamMember], allPRs: [PRSnapshot]) -> [String] {
        guard members.count > memberCap else { return [] }
        // A member with no review involvement says nothing about any PR, so only the involved ones
        // are worth evaluating. The rest are named so the window can state the reduction.
        //
        // The involved set is built from the very collections that can be incomplete. If the
        // review-request read failed, everyone looks uninvolved and the reduction would drop the
        // people it was meant to keep; so a gap here makes every member "unknown", and nobody is
        // degraded — showing too many rows beats hiding the busy ones.
        let involvementKnown = allPRs.allSatisfy {
            $0.incompleteSources.isDisjoint(with: ReviewInvolvement.sources)
        }
        guard involvementKnown else { return [] }
        let involved = Set(
            allPRs.flatMap { Array($0.requestedReviewerLogins) + Array($0.latestReviewerStates.keys) }
                .map { $0.lowercased() }
        )
        return members.map(\.login).filter { !involved.contains($0.lowercased()) }
    }

    /// The reads that decide whether someone counted as involved in a review at all — the same two
    /// `degradedMembers` builds its set from.
    private enum ReviewInvolvement {
        static let sources: Set<SourceKind> = [.reviewRequests, .reviews]
    }

    // MARK: - Bottlenecks (§4.2: full set)

    private static func bottlenecks(allPRs: [Assessed], members: [TeamMember], input: TeamOpsInput) -> [BottleneckRow] {
        var grouped: [String: (kind: BlockerKind, actor: NextActor, login: String?, keys: [PRKey], score: Int)] = [:]
        for assessed in allPRs {
            for blocker in assessed.assessment.blockers where blocker.isBlocking {
                let login = blocker.actor == .author ? assessed.pr.authorLogin : nil
                let key = "\(blocker.kind.rawValue)|\(blocker.actor.rawValue)|\(login ?? "")"
                var entry = grouped[key] ?? (
                    kind: blocker.kind, actor: blocker.actor, login: login, keys: [], score: 0
                )
                entry.keys.append(PRKey(assessed.pr))
                entry.score = max(entry.score, blocker.severity)
                grouped[key] = entry
            }
        }
        return grouped.values
            .map { entry in
                BottleneckRow(
                    kind: entry.kind,
                    actor: entry.actor,
                    login: entry.login,
                    prKeys: entry.keys.sorted(),
                    severityScore: entry.score
                )
            }
            .sorted { lhs, rhs in
                if lhs.severityScore != rhs.severityScore { return lhs.severityScore > rhs.severityScore }
                if lhs.kind.rawValue != rhs.kind.rawValue { return lhs.kind.rawValue < rhs.kind.rawValue }
                return (lhs.login ?? "").lowercased() < (rhs.login ?? "").lowercased()
            }
    }

    // MARK: - CI common cause (§4.5: full set)

    private static func ciCommonCause(allPRs: [PRSnapshot], threshold: Int) -> [CICommonCauseRow] {
        var byName: [String: Set<PRKey>] = [:]
        for pr in allPRs {
            for check in pr.checks {
                let failing = check.state == .failure || check.state == .error || check.state == .timedOut
                guard failing else { continue }
                // An unknown requirement is not a required failure: collection decides, the engine
                // does not guess (`Models/PRSnapshot.swift:31-34`).
                if check.isRequired == false { continue }
                if check.isRequired == nil { continue }
                byName[check.name, default: []].insert(PRKey(pr))
            }
        }
        return byName
            .filter { $0.value.count >= threshold }
            .map { CICommonCauseRow(checkName: $0.key, prKeys: $0.value.sorted()) }
            .sorted { lhs, rhs in
                if lhs.prCount != rhs.prCount { return lhs.prCount > rhs.prCount }
                return lhs.checkName < rhs.checkName
            }
    }

    // MARK: - Standup (§4.6: follows the filter, one PR in one bucket)

    private static func standupBuckets(
        visibleAssessments: [Assessed],
        allPRs: [PRSnapshot],
        membershipKnown: Bool,
        input: TeamOpsInput
    ) -> StandupBuckets {
        // Empty lists here would read as "nothing merged / nothing blocked today". When the view's
        // membership is unknown there is no bucket to be in, which is a different statement and is
        // carried as such rather than drawn as four zeroes.
        guard membershipKnown else { return StandupBuckets(isUnknown: true) }
        var buckets = StandupBuckets()
        // Visible open PRs whose stage this pass cannot decide. They are left out of the three
        // verdict buckets — the engine folded their guess into one of them — and the count is what
        // the explanation reports. Merged and closed PRs are judged by `state`, not by these
        // sources, so they never appear here.
        let unjudgeable = visibleAssessments.filter { $0.pr.state == .open && !$0.pr.stageIsDecidable }
        if !unjudgeable.isEmpty {
            buckets.stageUnknownReason = .verdictSourcesUnread(affectedCount: unjudgeable.count)
        }
        let mergedByKey = Dictionary(
            allPRs.map { (PRKey($0), $0.mergedAt) },
            uniquingKeysWith: { first, _ in first }
        )

        for assessed in visibleAssessments {
            let key = PRKey(assessed.pr)
            // Bucketing one of these would turn a fold into a count: the engine keeps a stale
            // blocker list or reports `.inReview` when a source that can change the verdict was
            // not read. The row is blank instead, and `stageUnknownReason` says why.
            if assessed.pr.state == .open && !assessed.pr.stageIsDecidable { continue }
            switch assessed.assessment.stage {
            case .merged:
                // `mergedAt == nil` on a merged PR means the time is unknown: skipping the bucket is
                // honest, guessing `updatedAt` is not.
                if let mergedAt = mergedByKey[key] ?? nil,
                   assessed.now.timeIntervalSince(mergedAt) <= 24 * 3600 {
                    buckets.mergedLast24h.append(key)
                }
            case .ready:
                buckets.readyToMerge.append(key)
            case .blocked:
                buckets.blocked.append(key)
            case .inReview:
                buckets.inReview.append(key)
            case .closed, .draft:
                break
            }
        }

        buckets.mergedLast24h.sort()
        buckets.readyToMerge.sort()
        buckets.blocked.sort()
        buckets.inReview.sort()
        return buckets
    }

    // MARK: - Shared

    private struct Assessed {
        var pr: PRSnapshot
        var assessment: BlockerAssessment
        var now: Date
    }

    private static func deduped(_ prs: [PRSnapshot]) -> [PRSnapshot] {
        var seen = Set<PRKey>()
        return prs.filter { seen.insert(PRKey($0)).inserted }
    }

    private static func assessed(_ prs: [PRSnapshot], input: TeamOpsInput) -> [Assessed] {
        prs.map { pr in
            Assessed(
                pr: pr,
                // A viewer-free evaluation: the cards describe the team, not one person's angle, so
                // they must not move when the signed-in user changes.
                assessment: BlockerEngine.evaluate(
                    pr: pr,
                    rules: input.rules,
                    viewer: ViewerContext(login: ""),
                    now: input.now,
                    calendar: input.calendar
                ),
                now: input.now
            )
        }
    }
}
