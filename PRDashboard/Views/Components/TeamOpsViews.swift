import SwiftUI

// MARK: - Team Ops in the workspace (§4.2)
//
// The three surfaces a team actually reads in the morning: four cards, the blocker matrix / review
// load, and the standup walk. This file lays out a `TeamOpsSummary`; it computes nothing, reads no
// clock and owns no state.
//
// Every number goes through `TeamOpsCardFormat`. That is the one rule worth keeping here: a source
// that was not collected has no number, and the view must print `—` rather than `0`. There is no
// branch below that turns a missing source into a zero.

struct TeamOpsView: View {
    /// Nil means the round has no summary for the active profile yet — a state, not an empty team.
    let summary: TeamOpsSummary?

    var body: some View {
        if let summary {
            content(summary)
        } else {
            Text("Team Ops will appear once the team roster and pull requests have been read.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding()
        }
    }

    private func content(_ summary: TeamOpsSummary) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                cards(summary.cards)
                if !summary.degradedMembers.isEmpty {
                    degradedBanner(summary.degradedMembers)
                }
                bottleneckRadar(summary.bottlenecks, isFullSet: summary.scope.bottlenecksAreFullSet)
                reviewLoad(summary.reviewLoad)
                standupWalk(summary.standupBuckets)
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    // MARK: - Four cards

    private func cards(_ cards: Cards) -> some View {
        HStack(spacing: 12) {
            card("Active", TeamOpsCardFormat.text(cards.active), id: "active")
            card("Blocked", TeamOpsCardFormat.text(cards.blocked), id: "blocked")
            card("Ready to merge", TeamOpsCardFormat.text(cards.readyToMerge), id: "ready")
            card("Median review wait", TeamOpsCardFormat.text(cards.medianReviewWait), id: "review-wait")
        }
    }

    private func card(_ title: String, _ value: String, id: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.caption)
                .foregroundStyle(.secondary)
            Text(value)
                .font(.title2.monospacedDigit())
                .foregroundStyle(value == TeamOpsCardFormat.placeholder ? .secondary : .primary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 8))
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("team-ops-card-\(id)")
        .accessibilityValue(value)
    }

    private func degradedBanner(_ members: [String]) -> some View {
        Text("Some members were not evaluated individually (over \(members.count) people): \(members.joined(separator: ", "))")
            .font(.caption)
            .foregroundStyle(.secondary)
    }

    // MARK: - Bottleneck radar

    private func bottleneckRadar(_ rows: [BottleneckRow], isFullSet: Bool) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Bottleneck radar")
                .font(.headline)
            if !isFullSet {
                // Not the full set: never render rows as this round's blockers (a stale cache can
                // be non-empty). "No blockers" is only a claim we can make once we looked.
                empty("Blockers are unknown until the first full collection finishes.")
            } else if rows.isEmpty {
                empty("No blockers across the team.")
            } else {
                ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                    HStack(spacing: 8) {
                        Text(blockerLabel(row.kind))
                            .font(.callout)
                        Text(actorLabel(row.actor, login: row.login))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Text("\(row.prKeys.count)")
                            .font(.callout.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
    }

    // MARK: - Review load

    private func reviewLoad(_ rows: [MemberLoad]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Review load")
                .font(.headline)
            if rows.isEmpty {
                empty("No review load to show.")
            } else {
                ForEach(rows, id: \.login) { member in
                    HStack(spacing: 8) {
                        Text(member.displayName ?? member.login)
                            .font(.callout)
                        if member.isRecommended {
                            Text("pick")
                                .font(.caption2)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(.tint.opacity(0.15), in: Capsule())
                        }
                        Spacer()
                        // A count from an incomplete source is `—`, never `0`: "open 0" is the
                        // reading that makes a swamped reviewer look free.
                        Text(member.isUnknown ? "open —" : "open \(member.openReviews)")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(member.isBusy ? .primary : .secondary)
                        if member.isUnknown || member.isOverdueUnknown {
                            // The overdue figure alone is unknown (a counted request had no
                            // determinable start); `open` above is still a real number.
                            Text("overdue —")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        } else if member.overdueReviews > 0 {
                            Text("overdue \(member.overdueReviews)")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.orange)
                        }
                    }
                }
            }
        }
    }

    // MARK: - Standup walk

    private func standupWalk(_ buckets: StandupBuckets) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Standup walk")
                .font(.headline)
            // `isUnknown` is not "empty": the view's membership was never established, so there is
            // no bucket to be in and every count is `—` rather than a reassuring zero.
            bucketRow("Merged (24h)", buckets.mergedLast24h, isUnknown: buckets.isUnknown)
            // The three verdict rows also go blank when a visible open PR arrived without every
            // source that can decide its stage — the merge decision plus the timeline and
            // conversation reads: its stage was a fold, not a finding. Merging is decided by
            // `state`, so the first row keeps its number.
            let verdictIsUnknown = buckets.isUnknown || buckets.stageUnknownReason != nil
            bucketRow("Ready to merge", buckets.readyToMerge, isUnknown: verdictIsUnknown)
            bucketRow("Blocked", buckets.blocked, isUnknown: verdictIsUnknown)
            bucketRow("In review", buckets.inReview, isUnknown: verdictIsUnknown)
            if let reason = buckets.stageUnknownReason, !buckets.isUnknown {
                // The same sentence the text report prints, so the two surfaces cannot disagree.
                Text(reason.message)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func bucketRow(_ title: String, _ keys: [PRKey], isUnknown: Bool) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(title)
                .font(.callout)
                .frame(width: 130, alignment: .leading)
            Text(isUnknown ? TeamOpsCardFormat.placeholder : "\(keys.count)")
                .font(.callout.monospacedDigit())
                .foregroundStyle(isUnknown ? .secondary : .primary)
            if !isUnknown {
                Text(keys.map(\.display).joined(separator: ", "))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer()
        }
        .accessibilityElement(children: .combine)
        .accessibilityValue(isUnknown ? TeamOpsCardFormat.placeholder : "\(keys.count)")
    }

    // MARK: - Small helpers

    private func empty(_ message: String) -> some View {
        Text(message)
            .font(.caption)
            .foregroundStyle(.secondary)
    }

    private func blockerLabel(_ kind: BlockerKind) -> String {
        kind.rawValue.replacingOccurrences(of: "_", with: " ").capitalized
    }

    private func actorLabel(_ actor: NextActor, login: String?) -> String {
        switch actor {
        case .me: return "waiting on you"
        case .author: return login.map { "waiting on \($0)" } ?? "waiting on author"
        case .reviewer: return login.map { "waiting on \($0)" } ?? "waiting on a reviewer"
        case .infra: return "waiting on CI/infra"
        case .none: return "no one"
        }
    }
}
