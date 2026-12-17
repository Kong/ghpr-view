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

/// Whether a Team profile has its two setup steps and usable data behind them.
///
/// The two steps are deliberately read from the saved profile, not from whether the numbers
/// happen to exist: a team can be configured and still have no pull requests, or a sync can fail
/// after the roster was chosen. Those are different states from "not set up yet".
struct TeamOpsSetup: Equatable, Sendable {
    let isTeamProfile: Bool
    /// Step 1: a GitHub Team was chosen or at least one member was added.
    let hasConfiguredRoster: Bool
    /// How many members the saved roster resolves to right now.
    let memberCount: Int
    /// Step 2: at least one of the Team preset's team-only views is pinned and visible.
    let hasTeamViews: Bool
    let syncOutcome: TeamSyncOutcome
    let openSetComplete: Bool
    let hasPullRequests: Bool

    var needsOnboarding: Bool {
        isTeamProfile && (!hasConfiguredRoster || !hasTeamViews)
    }

    var hasMembersAvailable: Bool { memberCount > 0 }

    var syncFailureReason: String? {
        if case .failed(let reason) = syncOutcome { return reason }
        return nil
    }

    /// Step 1 always opens Settings → Team.
    var teamStepAction: TeamOpsOnboardingAction { .openTeamSettings }

    /// Step 2 applies the preset only while it is pending. A completed step only opens
    /// Settings → Views: re-applying there would reorder a draft the person already arranged.
    var viewsStepAction: TeamOpsOnboardingAction {
        hasTeamViews ? .openViewsSettings : .applyTeamViews
    }

    static func resolve(
        profileKind: ProfileKind,
        teamContext: TeamContext,
        views: [SavedViewDefinition],
        syncOutcome: TeamSyncOutcome,
        openSetComplete: Bool,
        allPRs: [PRSnapshot],
        now: Date
    ) -> TeamOpsSetup {
        let resolved = resolveTeamMembers(teamContext, sync: syncOutcome, now: now)
        let githubTeam = teamContext.githubTeam.map {
            !$0.org.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                && !$0.slug.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        } ?? false
        let handWritten = teamContext.members.contains {
            !$0.login.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        let hasTeamViews = views.contains { view in
            view.display.pinned && !view.isHidden && RecommendedViews.teamOnlyPresetIDs.contains(view.id)
        }
        return TeamOpsSetup(
            isTeamProfile: profileKind == .team,
            hasConfiguredRoster: githubTeam || handWritten,
            memberCount: resolved.members.count,
            hasTeamViews: hasTeamViews,
            syncOutcome: syncOutcome,
            openSetComplete: openSetComplete,
            hasPullRequests: !allPRs.isEmpty
        )
    }
}

/// What an onboarding step's button does. Kept as a value so the choice is testable without
/// rendering SwiftUI: a completed step only navigates, a pending step performs its action.
enum TeamOpsOnboardingAction: Equatable, Sendable {
    case openTeamSettings
    case applyTeamViews
    case openViewsSettings
}

struct TeamOpsView: View {
    /// Nil means the round has no summary for the active profile yet — a state, not an empty team.
    let summary: TeamOpsSummary?
    var setup: TeamOpsSetup? = nil
    var onOpenTeamSettings: () -> Void = {}
    var onApplyTeamViews: () -> Void = {}
    var onOpenViewsSettings: () -> Void = {}

    var body: some View {
        Group {
            if let setup {
                if setup.needsOnboarding {
                    ScrollView {
                        onboarding(setup).padding(16)
                    }
                } else if setup.memberCount == 0 {
                    ScrollView { rosterState(setup).padding(16) }
                } else if !setup.openSetComplete {
                    ScrollView { collectingState(setup).padding(16) }
                } else if !setup.hasPullRequests {
                    ScrollView { noPullRequestsState(setup).padding(16) }
                } else if let summary {
                    content(summary, setup: setup)
                } else {
                    placeholder
                }
            } else if let summary {
                content(summary, setup: nil)
            } else {
                placeholder
            }
        }
    }

    private var placeholder: some View {
        Text("Team Ops will appear once the team roster and pull requests have been read.")
            .font(.callout)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding()
    }

    // MARK: - Two-step onboarding

    private func onboarding(_ setup: TeamOpsSetup) -> some View {
        VStack(alignment: .leading, spacing: 18) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Set up Team Ops")
                    .font(.title3.weight(.semibold))
                Text("Two quick steps turn on the team view. Nothing is saved until you press Save in Settings.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            onboardingStep(
                number: 1,
                title: "Choose a GitHub Team or add members",
                detail: "In Settings → Team, pick your Org and Team, or add members by login.",
                isComplete: setup.hasConfiguredRoster,
                buttonTitle: setup.hasConfiguredRoster ? "Open Settings → Team" : "Choose Team or add members",
                action: action(for: setup.teamStepAction),
                identifier: "team-ops-onboarding-step-team"
            )
            onboardingStep(
                number: 2,
                title: "Apply Team recommended views",
                detail: "Applies the Team preset to the Views draft (Milestones, Unassigned, Blocked). Press Save there to keep it.",
                isComplete: setup.hasTeamViews,
                buttonTitle: setup.hasTeamViews ? "Open Settings → Views" : "Apply Team Recommended Views",
                action: action(for: setup.viewsStepAction),
                identifier: "team-ops-onboarding-step-views"
            )
            if setup.hasConfiguredRoster, setup.memberCount == 0, let reason = setup.syncFailureReason {
                Text("Team sync failed: \(reason). The saved team settings are still kept.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("team-ops-onboarding")
    }

    private func action(for step: TeamOpsOnboardingAction) -> () -> Void {
        switch step {
        case .openTeamSettings: return onOpenTeamSettings
        case .applyTeamViews: return onApplyTeamViews
        case .openViewsSettings: return onOpenViewsSettings
        }
    }

    private func onboardingStep(
        number: Int,
        title: String,
        detail: String,
        isComplete: Bool,
        buttonTitle: String,
        action: @escaping () -> Void,
        identifier: String
    ) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: isComplete ? "checkmark.circle.fill" : "\(number).circle")
                    .foregroundStyle(isComplete ? Color.green : Color.secondary)
                Text("\(number). \(title)")
                    .font(.headline)
                Spacer()
                Text(isComplete ? "Completed" : "Not set up yet")
                    .font(.caption)
                    .foregroundStyle(isComplete ? Color.secondary : Color.primary)
            }
            Text(detail)
                .font(.callout)
                .foregroundStyle(.secondary)
            Button(buttonTitle, action: action)
                .accessibilityIdentifier("\(identifier)-button")
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 8))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(identifier)
        .accessibilityValue(isComplete ? "complete" : "pending")
    }

    // MARK: - States after setup

    private func rosterState(_ setup: TeamOpsSetup) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Team roster is not ready")
                .font(.headline)
            if let reason = setup.syncFailureReason {
                Text("Team sync failed: \(reason). Your saved team settings are intact.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            } else {
                Text("A GitHub Team is selected, but no members have been synced yet. Add members or sync the team in Settings → Team.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            Button("Open Settings → Team", action: onOpenTeamSettings)
                .accessibilityIdentifier("team-ops-open-team-settings")
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityIdentifier("team-ops-roster-state")
    }

    private func collectingState(_ setup: TeamOpsSetup) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Collecting pull requests…")
                .font(.headline)
            Text("Team-wide numbers appear once the first full pass finishes.")
                .font(.callout)
                .foregroundStyle(.secondary)
            if let reason = setup.syncFailureReason {
                Text("Team sync failed: \(reason).")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityIdentifier("team-ops-collecting-state")
    }

    private func noPullRequestsState(_ setup: TeamOpsSetup) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("No pull requests collected for this team yet")
                .font(.headline)
            Text("Team Ops lists pull requests from the repositories this profile watches. Check that the team's repositories are visible to the signed-in account.")
                .font(.callout)
                .foregroundStyle(.secondary)
            if let reason = setup.syncFailureReason {
                Text("Team sync failed: \(reason).")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityIdentifier("team-ops-no-prs-state")
    }

    private func content(_ summary: TeamOpsSummary, setup: TeamOpsSetup?) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                if let reason = setup?.syncFailureReason {
                    Text("Team sync failed: \(reason). Showing the saved roster.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("team-ops-sync-failure")
                }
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
            Text("Where the team's pull requests are stuck.")
                .font(.caption)
                .foregroundStyle(.secondary)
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
            Text("Who has the most pending reviews, and who to assign next.")
                .font(.caption)
                .foregroundStyle(.secondary)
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
            Text("Copy a 24-hour standup brief.")
                .font(.caption)
                .foregroundStyle(.secondary)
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
