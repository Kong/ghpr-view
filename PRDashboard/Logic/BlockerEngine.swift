import Foundation

/// Pure blocker attribution engine.
///
/// Same input -> same output, on any machine. Everything that could vary
/// (clock, calendar/time zone, rules, viewer) is an explicit parameter; the
/// engine reads no environment and performs no I/O.
enum BlockerEngine {

    static func evaluate(
        pr: PRSnapshot,
        rules: BlockerRules,
        viewer: ViewerContext,
        now: Date,
        calendar: Calendar
    ) -> BlockerAssessment {
        // 1. Terminal states short-circuit before anything else.
        if pr.state == .merged {
            return BlockerAssessment(
                stage: .merged, blockers: [], primaryActor: .none,
                severityScore: Self.severityScore(topSeverity: 0, blockingCount: 0, needsMe: false),
                isQueuedOrAutoMerge: false
            )
        }
        if pr.state == .closed {
            return BlockerAssessment(
                stage: .closed, blockers: [], primaryActor: .none,
                severityScore: Self.severityScore(topSeverity: 0, blockingCount: 0, needsMe: false),
                isQueuedOrAutoMerge: false
            )
        }

        let isViewerAuthor = pr.isAuthor(viewer.login)
        let authorActor: NextActor = isViewerAuthor ? .me : .author
        let isViewerRequested = isViewerRequestedReviewer(pr: pr, viewer: viewer)

        // 2. Draft handling depends on the view's policy.
        if pr.isDraft {
            if rules.treatDraftAsBlocked {
                let item = BlockerItem(
                    kind: .draftInMilestone,
                    isBlocking: true,
                    severity: 55,
                    actor: authorActor,
                    summary: "仍处于 Draft 状态",
                    count: nil,
                    since: pr.createdAt,
                    actionURL: nil
                )
                return BlockerAssessment(
                    stage: .blocked, blockers: [item], primaryActor: authorActor,
                    severityScore: Self.severityScore(topSeverity: 55, blockingCount: 1, needsMe: authorActor == .me),
                    isQueuedOrAutoMerge: false
                )
            }
            return BlockerAssessment(
                stage: .draft, blockers: [], primaryActor: authorActor,
                severityScore: Self.severityScore(topSeverity: 5, blockingCount: 0, needsMe: authorActor == .me),
                isQueuedOrAutoMerge: false
            )
        }

        var items: [BlockerItem] = []

        // 3. Mergeability and base branch state.
        items.append(contentsOf: evaluateMergeability(pr: pr, authorActor: authorActor))

        // 4. CI.
        let ci = evaluateCI(pr: pr, rules: rules, authorActor: authorActor)
        items.append(contentsOf: ci.items)

        // 5. Reviews and unresolved threads.
        let review = evaluateReviewsAndThreads(
            pr: pr, rules: rules, viewer: viewer, authorActor: authorActor, isViewerRequested: isViewerRequested
        )
        items.append(contentsOf: review.items)

        // 6. Repository policy fallback (CODEOWNERS, signatures, external checks):
        //    GitHub says BLOCKED but nothing above explains why.
        if pr.mergeStateStatus == .blocked,
           !items.contains(where: { $0.isBlocking }),
           !ci.hasPending,
           !review.needsReview {
            items.append(BlockerItem(
                kind: .policyBlocked,
                isBlocking: true,
                severity: 65,
                actor: authorActor,
                summary: "受分支保护规则限制（如必需审批/签名未满足）",
                count: nil,
                since: nil,
                actionURL: nil
            ))
        }

        let hasHardBlocker = items.contains(where: { $0.isBlocking })

        // 7. Ready means "could merge right now". Unknown mergeability, pending CI
        //    and an unmet review keep it false — except inside the merge queue,
        //    where GitHub has already accepted the PR.
        let canMergeNow = !hasHardBlocker
            && !ci.hasPending
            && !ci.hasUnjudgedFailures
            && !review.needsReview
            && pr.mergeable == .mergeable
            && [.clean, .hasHooks, .unstable].contains(pr.mergeStateStatus)

        // 8. SLA blockers only for PRs that are neither ready nor queued.
        if !canMergeNow && !pr.inMergeQueue {
            items.append(contentsOf: evaluateStaleness(
                pr: pr,
                rules: rules,
                now: now,
                calendar: calendar,
                review: review,
                isViewerRequested: isViewerRequested,
                authorActor: authorActor,
                hasHardBlocker: hasHardBlocker
            ))
        }

        // 9. Deterministic ordering: severity first, then a stable tiebreak so two
        //    equal-severity blockers never swap between runs.
        items.sort { lhs, rhs in
            if lhs.severity != rhs.severity { return lhs.severity > rhs.severity }
            if lhs.kind.rawValue != rhs.kind.rawValue { return lhs.kind.rawValue < rhs.kind.rawValue }
            if lhs.summary != rhs.summary { return lhs.summary < rhs.summary }
            return (lhs.count ?? 0) < (rhs.count ?? 0)
        }

        let hasBlockingItem = items.contains(where: { $0.isBlocking })

        // 10. Stage. Incomplete data can never produce `ready` because "not read
        //     yet" is not "nothing to read" — unless GitHub already queued the PR,
        //     in which case the merge decision is no longer ours to make.
        let queued = pr.inMergeQueue
        let finalStage: PRStage
        if hasBlockingItem {
            finalStage = .blocked
        } else if !pr.dataIncomplete && (queued || canMergeNow) {
            // Incomplete sources forbid `ready` even inside the merge queue: the queue
            // flag and the SLA shortcut are kept, the verdict is not claimed.
            finalStage = .ready
        } else {
            finalStage = .inReview
        }

        let primaryActor: NextActor
        if finalStage == .ready {
            primaryActor = queued ? .infra : (isViewerAuthor ? .me : .none)
        } else {
            primaryActor = items.first?.actor ?? (isViewerRequested ? .me : .reviewer)
        }

        // Highest severity wins; more blockers add a small weight, and needing the
        // viewer personally adds a little more. Never enough to outrank a worse
        // single blocker.
        // Layered on purpose: the blocker count and "needs me" only break ties inside
        // one severity step, so 90 + 12 + 5 can never outrank a single 100.
        let topSeverity = items.first?.severity ?? (finalStage == .ready ? 15 : 20)
        let blockingBonus = min(items.filter(\.isBlocking).count, 9) * 5
        let meBonus = primaryActor == .me ? 50 : 0

        return BlockerAssessment(
            stage: finalStage,
            blockers: items,
            primaryActor: primaryActor,
            severityScore: Self.severityScore(
                topSeverity: topSeverity,
                blockingCount: items.filter(\.isBlocking).count,
                needsMe: primaryActor == .me
            ),
            isQueuedOrAutoMerge: queued || pr.autoMergeEnabled
        )
    }

    // MARK: - Mergeability

    private static func evaluateMergeability(pr: PRSnapshot, authorActor: NextActor) -> [BlockerItem] {
        if pr.mergeable == .conflicting || pr.mergeStateStatus == .dirty {
            return [BlockerItem(
                kind: .mergeConflict,
                isBlocking: true,
                severity: 100,
                actor: authorActor,
                summary: "存在合并冲突",
                count: nil,
                since: nil,
                actionURL: nil
            )]
        }
        if pr.mergeStateStatus == .behind {
            return [BlockerItem(
                kind: .baseBehind,
                isBlocking: true,
                severity: 70,
                actor: authorActor,
                summary: "落后于目标分支，需要更新",
                count: nil,
                since: nil,
                actionURL: nil
            )]
        }
        if pr.mergeable == .unknown || pr.mergeStateStatus == .unknown {
            return [BlockerItem(
                kind: .mergeabilityPending,
                isBlocking: false,
                severity: 10,
                actor: .infra,
                summary: "GitHub 正在计算合并状态",
                count: nil,
                since: nil,
                actionURL: nil
            )]
        }
        return []
    }

    // MARK: - CI

    /// Comparable across PRs: `topSeverity * 100 + (needsMe ? 50 : 0) + blockers * 5`.
    /// Both bonuses stay below 100 so they can only break ties inside one severity
    /// step. "Needs me" outranks "more blockers" on purpose: one item I must fix is
    /// more actionable than two that someone else owns.
    static func severityScore(topSeverity: Int, blockingCount: Int, needsMe: Bool) -> Int {
        topSeverity * 100 + (needsMe ? 50 : 0) + min(blockingCount, 9) * 5
    }

    private struct CIEvaluation {
        let items: [BlockerItem]
        let hasPending: Bool
        /// Failed checks whose requiredness could not be decided. They never block by
        /// themselves, but a PR with an unexplained failed check cannot be ready.
        let hasUnjudgedFailures: Bool
    }

    private static func evaluateCI(pr: PRSnapshot, rules: BlockerRules, authorActor: NextActor) -> CIEvaluation {
        var items: [BlockerItem] = []

        let ciComplete = !pr.incompleteSources.contains(.ci)
        let failed = pr.checks.filter { [.failure, .error, .timedOut].contains($0.state) }
        let pending = pr.checks.filter { [.pending, .expected].contains($0.state) }
        let rollupIsRed = pr.rollupState == .failure || pr.rollupState == .error

        // Required metadata is tri-state, and a nil value means two different things,
        // separated by the CI source alone (no extra field, no array-level predicate):
        // * `.ci` complete -> this snapshot predates per-check metadata (old cache), so
        //   the whole snapshot falls back to `mergeStateStatus`;
        // * `.ci` incomplete -> the requiredness query itself failed, so a failed check
        //   is a detail. It never becomes "optional" (that would hide a required
        //   failure) and never becomes "required" (that would invent a blocker).
        let useSnapshotFallback = ciComplete

        var requiredFailures: [CheckSnapshot] = []
        var optionalFailures: [CheckSnapshot] = []
        var unjudgedFailures: [CheckSnapshot] = []
        for check in failed {
            switch check.isRequired {
            case .some(true):
                requiredFailures.append(check)
            case .some(false):
                optionalFailures.append(check)
            case .none:
                if useSnapshotFallback {
                    if pr.mergeStateStatus == .unstable {
                        optionalFailures.append(check)
                    } else {
                        requiredFailures.append(check)
                    }
                } else {
                    unjudgedFailures.append(check)
                }
            }
        }

        if !requiredFailures.isEmpty || (pr.checks.isEmpty && rollupIsRed) {
            // An explicit aggregate failure is a real signal even without details:
            // when the CI source is incomplete we cannot name the required checks,
            // so say exactly that instead of staying silent.
            let count = max(requiredFailures.count, 1)
            let summary = pr.checks.isEmpty && !ciComplete
                ? "CI 汇总失败，必需检查明细未知"
                : "\(count) 个检查失败"
            let allInfraTimeout = !requiredFailures.isEmpty && requiredFailures.allSatisfy { $0.state == .timedOut }
            items.append(BlockerItem(
                kind: .ciFailed,
                isBlocking: true,
                severity: 90,
                actor: allInfraTimeout ? .infra : authorActor,
                summary: summary,
                count: pr.checks.isEmpty && !ciComplete ? nil : count,
                since: requiredFailures.compactMap(\.completedAt).min(),
                actionURL: requiredFailures.first?.detailsURL
            ))
        } else if !unjudgedFailures.isEmpty && rollupIsRed {
            // Details came back but requiredness is unknown, and the rollup is
            // explicitly red: report the aggregate failure instead of silently
            // showing nothing next to a visible red X.
            items.append(BlockerItem(
                kind: .ciFailed,
                isBlocking: true,
                severity: 90,
                actor: authorActor,
                summary: "CI 汇总失败，必需检查明细未知",
                count: unjudgedFailures.count,
                since: unjudgedFailures.compactMap(\.completedAt).min(),
                actionURL: unjudgedFailures.first?.detailsURL
            ))
        }

        // Independent of the required branch: a mixed repository can have both.
        if !optionalFailures.isEmpty {
            items.append(BlockerItem(
                kind: .ciOptionalFailed,
                isBlocking: rules.treatOptionalCIFailureAsBlocked,
                severity: rules.treatOptionalCIFailureAsBlocked ? 68 : 25,
                actor: authorActor,
                summary: "\(optionalFailures.count) 个非必需检查失败",
                count: optionalFailures.count,
                since: optionalFailures.compactMap(\.completedAt).min(),
                actionURL: optionalFailures.first?.detailsURL
            ))
        }

        let hasPending = !pending.isEmpty
            || (pr.checks.isEmpty && (pr.rollupState == .pending || pr.rollupState == .expected))
        if hasPending {
            items.append(BlockerItem(
                kind: .ciPending,
                isBlocking: false,
                severity: 20,
                actor: .infra,
                summary: pending.isEmpty ? "CI 运行中" : "\(pending.count) 个检查运行中",
                count: pending.isEmpty ? nil : pending.count,
                since: nil,
                actionURL: pending.first?.detailsURL
            ))
        }

        return CIEvaluation(
            items: items,
            hasPending: hasPending,
            hasUnjudgedFailures: !unjudgedFailures.isEmpty
        )
    }

    // MARK: - Reviews and threads

    private struct ReviewEvaluation {
        let items: [BlockerItem]
        let needsReview: Bool
        let hasAnyHumanReview: Bool
        /// Whether the review source was read in full. Without it, "no reviewer is recorded" is
        /// not "nobody reviewed": the absence is the read's, not the PR's.
        let reviewsComplete: Bool
    }

    private static func evaluateReviewsAndThreads(
        pr: PRSnapshot,
        rules: BlockerRules,
        viewer: ViewerContext,
        authorActor: NextActor,
        isViewerRequested: Bool
    ) -> ReviewEvaluation {
        var items: [BlockerItem] = []

        let reviewsComplete = !pr.incompleteSources.contains(.reviews)

        // GitHub's own verdict wins when present; per-reviewer state is the fallback, and the
        // fallback may only be believed when the review read was complete. Gating the approval
        // side alone (as this did) let one incomplete read prove nothing about "approved" while
        // still raising a hard block out of the same data — a half-read list could block a PR on
        // an objection nobody holds. Evidence that cannot prove one direction cannot prove the
        // other; an explicit `reviewDecision` from GitHub is a different statement and is kept.
        let hasChangesRequested: Bool
        if let decision = pr.reviewDecision {
            hasChangesRequested = decision == .changesRequested
        } else {
            hasChangesRequested = reviewsComplete
                && pr.latestReviewerStates.values.contains { $0.state == .changesRequested }
        }

        if hasChangesRequested {
            // Attribution comes from the per-reviewer fold, so it is only available when that fold
            // is trustworthy. GitHub's own `reviewDecision` says an objection stands without saying
            // who raised it or when — claiming a name and a count from an incomplete read would
            // dress a guess up as provenance.
            let blockingReviewers = reviewsComplete
                ? pr.latestReviewerStates.filter { $0.value.state == .changesRequested }.map(\.key)
                : []
            items.append(BlockerItem(
                kind: .changesRequested,
                isBlocking: true,
                severity: 85,
                actor: changesRequestedActor(
                    reviewers: blockingReviewers, pr: pr, viewer: viewer, authorActor: authorActor
                ),
                summary: "Reviewer 请求修改",
                count: blockingReviewers.isEmpty ? nil : blockingReviewers.count,
                since: nil,
                actionURL: nil
            ))
        }

        let activeThreads = pr.reviewThreads.filter { thread in
            !thread.isResolved && !thread.isOutdated && (!rules.ignoreBotOnlyThreads || !thread.isBotOnly)
        }

        if !activeThreads.isEmpty {
            // If any thread's last word came from someone other than the author,
            // the ball is with the author.
            let waitingOnAuthor = activeThreads.contains { thread in
                guard let lastAuthor = thread.lastCommentAuthor, let author = pr.authorLogin else {
                    // Unknown speaker or unknown author: assume the author still owes a reply.
                    return true
                }
                return lastAuthor.caseInsensitiveCompare(author) != .orderedSame
            }
            items.append(BlockerItem(
                kind: .unresolvedThreads,
                isBlocking: true,
                severity: 75,
                actor: waitingOnAuthor ? authorActor : (isViewerRequested ? .me : .reviewer),
                summary: "\(activeThreads.count) 条未解决评论",
                count: activeThreads.count,
                since: activeThreads.compactMap(\.lastCommentAt).min(),
                actionURL: activeThreads.first?.url
            ))
        }

        let isApproved: Bool
        if let decision = pr.reviewDecision {
            isApproved = decision == .approved
        } else {
            // Only a complete review source may prove "approved without protection".
            isApproved = reviewsComplete
                && pr.latestReviewerStates.values.contains { $0.state == .approved }
                && !hasChangesRequested
        }

        // A view may accept "no review required" when GitHub does not demand one —
        // but an explicit `reviewRequired` from GitHub always wins.
        let needsReview = !isApproved && !hasChangesRequested && (
            pr.reviewDecision == .reviewRequired
            || !pr.requestedReviewerLogins.isEmpty
            || pr.hasTeamReviewRequest
            || !reviewsComplete
            || (pr.latestReviewerStates.isEmpty && !rules.allowReadyWithoutReview)
        )

        if needsReview {
            items.append(BlockerItem(
                kind: .awaitingReview,
                isBlocking: false,
                severity: isViewerRequested ? 45 : 30,
                actor: isViewerRequested ? .me : .reviewer,
                summary: isViewerRequested ? "等待你 Review" : "等待 Review",
                count: nil,
                since: pr.reviewStartAt,
                actionURL: nil
            ))
        }

        return ReviewEvaluation(
            items: items,
            needsReview: needsReview,
            hasAnyHumanReview: !pr.latestReviewerStates.isEmpty,
            reviewsComplete: reviewsComplete
        )
    }

    /// Responsibility for a CHANGES_REQUESTED blocker.
    ///
    /// Blocking is decided by `reviewDecision`; who owes the next move is decided
    /// only by evidence: a fresh individual re-request plus a push newer than that
    /// reviewer's latest rejection. Missing timing evidence keeps it with the author.
    private static func changesRequestedActor(
        reviewers: [String],
        pr: PRSnapshot,
        viewer: ViewerContext,
        authorActor: NextActor
    ) -> NextActor {
        guard !reviewers.isEmpty else { return authorActor }

        var viewerFlipped = false
        for login in reviewers {
            let requestedAgain = pr.requestedReviewerLogins.contains {
                $0.caseInsensitiveCompare(login) == .orderedSame
            }
            let pushedAfterRejection: Bool
            if let rejection = pr.latestChangesRequestedAt[login], let push = pr.lastCommitPushedAt {
                pushedAfterRejection = push > rejection
            } else {
                pushedAfterRejection = false
            }

            if !(requestedAgain && pushedAfterRejection) {
                // One reviewer still waiting on the author keeps it with the author.
                return authorActor
            }
            if login.caseInsensitiveCompare(viewer.login) == .orderedSame {
                viewerFlipped = true
            }
        }
        return viewerFlipped ? .me : .reviewer
    }

    // MARK: - SLA

    private static func evaluateStaleness(
        pr: PRSnapshot,
        rules: BlockerRules,
        now: Date,
        calendar: Calendar,
        review: ReviewEvaluation,
        isViewerRequested: Bool,
        authorActor: NextActor,
        hasHardBlocker: Bool
    ) -> [BlockerItem] {
        var items: [BlockerItem] = []

        // A. Nobody picked the review up.
        //
        // Only a draft->ready transition emits `ReadyForReviewEvent`, so a missing
        // timestamp means two different things: never a draft (start at creation)
        // or a draft whose transition was not collected (start unknown -> skip).
        // Same rule as the soft "waiting for review" item, from the same property: a hard claim and
        // a soft one must not be able to disagree about when the wait began.
        let reviewStart = pr.reviewStartAt
        // "Nobody picked this up" needs evidence that there is nobody: with the review source
        // unread, an empty reviewer list is the read's gap, not the PR's neglect. Claiming it would
        // turn every unread source into a hard blocker against the author.
        if review.reviewsComplete,
           review.needsReview,
           !review.hasAnyHumanReview,
           let start = reviewStart,
           let elapsed = effectiveHours(
                from: start,
                to: now,
                excludeWeekends: rules.excludeWeekendsForStaleness,
                calendar: calendar
           ),
           elapsed >= Double(rules.unassignedReviewHours) {
            let hours = Int(elapsed)
            items.append(BlockerItem(
                kind: .unassignedReview,
                isBlocking: true,
                severity: 60,
                actor: isViewerRequested ? .me : .reviewer,
                summary: "超过 \(hours)h 无人 Review",
                count: hours,
                since: start,
                actionURL: nil
            ))
        }

        // B. Whole PR stalled. Unknown activity time means "cannot judge", not "stalled".
        if let lastActivity = pr.lastHumanActivityAt,
           let elapsed = effectiveHours(
                from: lastActivity,
                to: now,
                excludeWeekends: rules.excludeWeekendsForStaleness,
                calendar: calendar
           ),
           elapsed >= Double(rules.staleHours) {
            let hours = Int(elapsed)
            items.append(BlockerItem(
                kind: .stale,
                isBlocking: true,
                severity: 50,
                actor: hasHardBlocker ? authorActor : (isViewerRequested ? .me : .reviewer),
                summary: "已停滞 \(hours)h 无进展",
                count: hours,
                since: lastActivity,
                actionURL: nil
            ))
        }

        return items
    }

    // MARK: - Helpers

    /// Individual review request for the viewer. v1 does not collect team slugs, so a
    /// team-only request never routes to `me` by itself (defaults to `reviewer`).
    static func isViewerRequestedReviewer(pr: PRSnapshot, viewer: ViewerContext) -> Bool {
        pr.requestedReviewerLogins.contains { $0.caseInsensitiveCompare(viewer.login) == .orderedSame }
    }

    /// Effective working hours between two instants, dropping whole weekend days
    /// according to `calendar` (which carries the time zone).
    ///
    /// Day boundaries come from the calendar, so a DST switch inside the range is
    /// accounted for: a 23-hour Saturday contributes 0 and a 23-hour Sunday
    /// contributes 0, while the Monday segment is measured in real seconds.
    /// Public holidays are *not* excluded — only weekends.
    ///
    /// Returns `nil` when the start is unknown: that is "not judgeable", and the
    /// caller must not turn it into either a stall or a zero.
    static func effectiveHours(
        from start: Date?,
        to end: Date,
        excludeWeekends: Bool,
        calendar: Calendar
    ) -> Double? {
        guard let start else { return nil }
        guard end > start else { return 0 }
        if !excludeWeekends {
            return end.timeIntervalSince(start) / 3600.0
        }

        var totalSeconds: TimeInterval = 0
        var cursor = start
        while cursor < end {
            let dayStart = calendar.startOfDay(for: cursor)
            let nextDay = calendar.date(byAdding: .day, value: 1, to: dayStart) ?? end
            let segmentEnd = min(nextDay, end)
            if !calendar.isDateInWeekend(cursor) {
                totalSeconds += segmentEnd.timeIntervalSince(cursor)
            }
            guard segmentEnd > cursor else { break }
            cursor = segmentEnd
        }
        return totalSeconds / 3600.0
    }
}
