import Foundation

/// Narrows the candidates of the two team-preset built-ins to the org/team the preset recorded.
///
/// The scope is only a narrowing of the tracked open PRs: first the repository owner must be the
/// recorded org, then a resolved roster member must be the author or a known reviewer (requested
/// or already reviewing). A team review request without a slug proves nothing about which team, so
/// it is never used as membership evidence.
enum SavedViewTeamScopeMatcher {
    enum Result: Equatable {
        /// The scope cannot be evaluated: the profile no longer matches or has no usable roster.
        case unknown
        /// Candidates that belong to the team, and whether every owner-matching PR could be decided.
        case scoped(allowed: Set<String>, evidenceComplete: Bool)
    }

    static let viewIDs: Set<String> = [BuiltinViews.unassignedID, BuiltinViews.blockedID]

    static func applies(to definition: SavedViewDefinition) -> Bool {
        definition.teamScope != nil && viewIDs.contains(definition.id)
    }

    static func evaluate(
        scope: SavedViewTeamScope,
        teamContext: TeamContext?,
        candidates: [LocalPRSnapshot],
        snapshots: [String: PRSnapshot],
        now: Date
    ) -> Result {
        guard let teamContext, let github = teamContext.githubTeam,
              github.org.caseInsensitiveCompare(scope.org) == .orderedSame,
              github.slug.caseInsensitiveCompare(scope.teamSlug) == .orderedSame else {
            return .unknown
        }
        let resolved = resolveTeamMembers(
            teamContext,
            sync: TeamSyncOutcome.derive(
                lastFailure: github.lastFailure,
                lastSyncedAt: github.lastSyncedAt
            ),
            now: now
        )
        guard !resolved.isUnavailable else { return .unknown }
        let roster = Set(resolved.members.map { $0.login.lowercased() }.filter { !$0.isEmpty })
        guard !roster.isEmpty else { return .unknown }

        let org = scope.org.lowercased()
        var allowed: Set<String> = []
        var evidenceComplete = true
        for candidate in candidates {
            let identifier = "\(candidate.repository)#\(candidate.number)"
            let owner = candidate.repository.split(separator: "/").first.map(String.init)?.lowercased()
            guard owner == org else { continue }
            let author = candidate.author.lowercased()
            if !author.isEmpty, roster.contains(author) {
                allowed.insert(identifier)
                continue
            }
            guard let snapshot = snapshots[identifier] else {
                evidenceComplete = false
                continue
            }
            let knownReviewers = snapshot.requestedReviewerLogins.map { $0.lowercased() }
                + snapshot.latestReviewerStates.keys.map { $0.lowercased() }
            if knownReviewers.contains(where: roster.contains) {
                allowed.insert(identifier)
                continue
            }
            if snapshot.incompleteSources.contains(.reviewRequests)
                || snapshot.incompleteSources.contains(.reviews)
                || snapshot.hasTeamReviewRequest {
                // A team request without a slug is not membership evidence: the roster could
                // still contain a reviewer we cannot name, so this round stays unknown rather
                // than reporting a confident zero for the org.
                evidenceComplete = false
            }
        }
        return .scoped(allowed: allowed, evidenceComplete: evidenceComplete)
    }
}
