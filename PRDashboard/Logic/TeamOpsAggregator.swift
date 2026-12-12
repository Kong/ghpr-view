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
        let incomplete = allPRs.reduce(into: Set<SourceKind>()) { $0.formUnion($1.incompleteSources) }

        let visible = allPRs.filter { input.visiblePRIDs.contains(PRKey($0)) }
        let visibleAssessments = assessments.filter { input.visiblePRIDs.contains(PRKey($0.pr)) }

        return TeamOpsSummary(
            cards: cards(visible: visible, assessments: visibleAssessments, incomplete: incomplete),
            bottlenecks: bottlenecks(allPRs: assessments, members: members, input: input),
            reviewLoad: reviewLoad(
                allPRs: allPRs,
                assessments: assessments,
                members: members,
                input: input
            ),
            ciCommonCause: ciCommonCause(allPRs: allPRs, threshold: input.teamContext.ciCommonCauseThreshold),
            standupBuckets: standupBuckets(visibleAssessments: visibleAssessments, allPRs: visible, input: input),
            degradedMembers: degradedMembers(members: members, allPRs: allPRs),
            asOf: input.now,
            incompleteSources: incomplete,
            scope: .teamOps
        )
    }

    // MARK: - Cards (§4.4)

    private static func cards(
        visible: [PRSnapshot],
        assessments: [Assessed],
        incomplete: Set<SourceKind>
    ) -> Cards {
        // "Active" is a statement about state, so the header source decides whether it can be said.
        let active: CardCount = incomplete.contains(.header)
            ? .incomplete
            : .value(visible.filter { $0.state == .open }.count)

        // Blocked and ready both rest on the merge verdict, so every source that can change it
        // gates them. A number here would be the most convincing lie on the screen: "阻塞 0" reads
        // as good news.
        let mergeDecisionIncomplete = !incomplete.isDisjoint(with: PRSnapshot.mergeDecisionSources)
        let blocked: CardCount = mergeDecisionIncomplete
            ? .incomplete
            : .value(assessments.filter { $0.assessment.stage == .blocked }.count)
        let ready: CardCount = mergeDecisionIncomplete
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

        var loads: [MemberLoad] = judged.map { member in
            var open = 0
            var overdue = 0
            for assessed in assessments {
                guard assessed.pr.state == .open else { continue }
                let pr = assessed.pr
                let login = member.login
                let isRequested = pr.requestedReviewerLogins.contains {
                    $0.caseInsensitiveCompare(login) == .orderedSame
                }
                guard isRequested else { continue }
                let hasVerdict = pr.latestReviewerStates.keys.contains {
                    $0.caseInsensitiveCompare(login) == .orderedSame
                }
                guard !hasVerdict else { continue }
                open += 1
                if let start = pr.reviewStartAt {
                    let waited = assessed.now.timeIntervalSince(start)
                    if waited > TimeInterval(input.teamContext.loadThresholds.overdueReviewHours * 3600) {
                        overdue += 1
                    }
                }
            }
            return MemberLoad(
                login: member.login,
                displayName: member.displayName,
                openReviews: open,
                overdueReviews: overdue,
                isBusy: open >= input.teamContext.loadThresholds.busyOpenReviews
            )
        }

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
        let involved = Set(
            allPRs.flatMap { Array($0.requestedReviewerLogins) + Array($0.latestReviewerStates.keys) }
                .map { $0.lowercased() }
        )
        return members.map(\.login).filter { !involved.contains($0.lowercased()) }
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
        input: TeamOpsInput
    ) -> StandupBuckets {
        var buckets = StandupBuckets()
        let mergedByKey = Dictionary(
            allPRs.map { (PRKey($0), $0.mergedAt) },
            uniquingKeysWith: { first, _ in first }
        )

        for assessed in visibleAssessments {
            let key = PRKey(assessed.pr)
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
