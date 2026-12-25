import Foundation

/// One PR as the menu bar badge sees it. The badge never needs the whole snapshot, only the
/// three fields that decide whether this PR should be counted.
struct BadgePR: Equatable, Sendable {
    /// Stable identity, e.g. `SampleOrg/sampleorg#42`. Used to count a PR once even when several
    /// views list it.
    let id: String
    let stage: PRStage
    let primaryActor: NextActor
}

/// One view as the badge sees it: which PRs it currently lists, and whether the user hid it.
struct BadgeViewInput: Equatable, Sendable {
    let id: String
    let isHidden: Bool
    let prs: [BadgePR]
}

/// Counts the menu bar badge from the configured views.
///
/// Pure and deterministic: the caller resolves the views and the policy, this only applies
/// the rules. A `nil` policy means "not configured" and returns `nil`, so the caller keeps
/// whatever badge behaviour it had; an explicit empty `includeViewIds` means "aggregate
/// nothing" and returns `0`. Those two must stay distinguishable.
enum BadgeCounter {

    static func count(policy: BadgePolicy?, views: [BadgeViewInput]) -> Int? {
        guard let policy else { return nil }
        guard !policy.includeViewIds.isEmpty else { return 0 }

        let included = Set(policy.includeViewIds)
        var counted = Set<String>()

        for view in views where included.contains(view.id) && !view.isHidden {
            for pr in view.prs where shouldCount(pr, mode: policy.countMode) {
                counted.insert(pr.id)
            }
        }
        return counted.count
    }

    /// The status item uses the explicit policy when present. Otherwise it counts the union
    /// behind the configurable rail slots, not the fixed All slot or the clicked subset.
    static func statusItemCount(
        policy: BadgePolicy?,
        views: [SavedViewEvaluation],
        pinnedReadings: [SlotReading?]
    ) -> Int? {
        guard let policy else {
            var counted = Set<PullRequestIdentity>()
            for reading in pinnedReadings {
                guard let reading, reading.coverage == .known else { return nil }
                counted.formUnion(reading.countedIdentities)
            }
            return counted.count
        }

        let included = Set(policy.includeViewIds)
        var inputs: [BadgeViewInput] = []
        for view in views where included.contains(view.id) && !view.isHidden {
            guard view.membershipKnown else { return nil }
            var prs: [BadgePR] = []
            for row in view.prs {
                guard let stage = PRStage(rawValue: row.stageRaw) else { return nil }
                // Only this policy needs the actor and only open rows can contribute to it.
                let actor = NextActor(rawValue: row.actorRaw)
                if policy.countMode == .actionRequired, isOpen(stage), actor == nil { return nil }
                let identity = PullRequestIdentity(repository: row.repository, number: row.number)
                prs.append(BadgePR(id: "\(identity.repository)#\(identity.number)",
                                   stage: stage, primaryActor: actor ?? .none))
            }
            inputs.append(BadgeViewInput(id: view.id, isHidden: false, prs: prs))
        }
        return count(policy: policy, views: inputs)
    }

    /// `action_required` is deliberately narrow: an open PR whose next step is mine. Being
    /// ready to merge does not bring the badge back by itself, but a ready PR whose next
    /// step is mine does count through `primaryActor`.
    static func shouldCount(_ pr: BadgePR, mode: BadgeCountMode) -> Bool {
        switch mode {
        case .allOpen:
            return isOpen(pr.stage)
        case .actionRequired:
            return isOpen(pr.stage) && pr.primaryActor == .me
        case .blockedOnly:
            return pr.stage == .blocked
        }
    }

    private static func isOpen(_ stage: PRStage) -> Bool {
        switch stage {
        case .merged, .closed:
            return false
        case .draft, .blocked, .inReview, .ready:
            return true
        }
    }
}
