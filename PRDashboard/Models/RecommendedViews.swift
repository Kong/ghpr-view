import Foundation

/// The "Apply Recommended Views" presets, as a pure transformation of a draft catalog.
///
/// Nothing here writes: the result is an ordinary `[SavedViewDefinition]` the page puts into its
/// own draft, so the 400pt preview, Cancel and the window's Save all keep reading the one draft
/// they already read. Applying a preset only changes which views are pinned and in what order;
/// every view the person made — its id, name, query, rules and notifications — is carried through
/// untouched.
enum RecommendedViews {

    /// The id the Milestones built-in is registered under. The Milestones data line owns its
    /// definition; a preset only refers to it by id and leaves it out while the catalog does not
    /// contain it.
    static let milestonesID = "builtin-milestones"

    enum Preset: Equatable, Sendable {
        case personal
        case team
    }

    /// What the preset needs to know about the profile whose draft it is transforming.
    struct Context: Equatable, Sendable {
        var kind: ProfileKind
        var defaultBlockerRules: BlockerRules
        var team: TeamContext?

        init(kind: ProfileKind, defaultBlockerRules: BlockerRules = BlockerRules(), team: TeamContext? = nil) {
            self.kind = kind
            self.defaultBlockerRules = defaultBlockerRules
            self.team = team
        }

        var preset: Preset { kind == .team ? .team : .personal }

        /// Whether the team names a GitHub org and team slug. A hand-written roster alone still
        /// gets the team preset; the remote team is what makes its SLA available.
        var hasOrgTeam: Bool {
            guard let github = team?.githubTeam else { return false }
            return !github.org.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                && !github.slug.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }

        var teamScope: SavedViewTeamScope? {
            guard hasOrgTeam, let github = team?.githubTeam else { return nil }
            return SavedViewTeamScope(
                org: github.org.trimmingCharacters(in: .whitespacesAndNewlines),
                teamSlug: github.slug.trimmingCharacters(in: .whitespacesAndNewlines)
            )
        }
    }

    /// Personal: My PRs → Reviews → Milestones. All stays in the fixed first slot, which is a slot
    /// rather than a definition and is therefore not named here.
    static func personalOrder(in catalog: [SavedViewDefinition]) -> [String] {
        let known = Set(catalog.map(\.id))
        return [BuiltinViews.authoredID, BuiltinViews.reviewRequestedID, milestonesID]
            .filter(known.contains)
    }

    /// Team: Milestones → Unassigned → Blocked.
    static func teamOrder(in catalog: [SavedViewDefinition]) -> [String] {
        let known = Set(catalog.map(\.id))
        return [milestonesID, BuiltinViews.unassignedID, BuiltinViews.blockedID]
            .filter(known.contains)
    }

    static func order(for preset: Preset, in catalog: [SavedViewDefinition]) -> [String] {
        switch preset {
        case .personal: return personalOrder(in: catalog)
        case .team: return teamOrder(in: catalog)
        }
    }

    /// Undoes what a team preset wrote onto the two rule-derived built-ins, so a new-profile form
    /// that switches Team → Personal does not carry the team SLA or scope into a personal profile.
    /// Only those two built-ins are touched; every other view and its content stay as they are.
    static func neutralizingTeamPreset(
        in views: [SavedViewDefinition],
        catalog: [SavedViewDefinition] = BuiltinViews.definitions
    ) -> [SavedViewDefinition] {
        let canonical = Dictionary(uniqueKeysWithValues: catalog.map { ($0.id, $0) })
        return views.map { view in
            guard view.id == BuiltinViews.unassignedID || view.id == BuiltinViews.blockedID,
                  let original = canonical[view.id] else { return view }
            var reset = view
            reset.blockerRules = original.blockerRules
            reset.teamScope = nil
            return reset
        }
    }

    /// The draft with the preset's views pinned in order. Every other definition is kept, and
    /// pinning is the only field that changes on any definition other than the team SLA on the
    /// rule-derived team views.
    static func applying(
        to views: [SavedViewDefinition],
        preset: Preset,
        catalog: [SavedViewDefinition] = BuiltinViews.definitions,
        defaults: BlockerRules = BlockerRules(),
        teamScope: SavedViewTeamScope? = nil
    ) -> [SavedViewDefinition] {
        var working = BuiltinViews.normalized(views)
        // A catalog definition this build ships but the stored list predates is restored exactly
        // as `BuiltinViews.normalized` would restore a built-in.
        let present = Set(working.map(\.id))
        for definition in catalog where !present.contains(definition.id) {
            working.append(definition)
        }

        let ids = order(for: preset, in: catalog)
        // A recommended built-in the person had hidden comes back for this preset only; the
        // visibility of every other view is the person's and is carried through untouched.
        for id in ids {
            if let index = working.firstIndex(where: { $0.id == id }) {
                working[index].isHidden = false
            }
        }
        if preset == .team {
            applyTeamPreset(defaults, scope: teamScope, to: &working)
        }

        let slots = PinnedSlots(
            pinning: ids,
            fixed: PinnedSlots.allID,
            resolving: { id in working.contains(where: { $0.id == id }) }
        )
        return PinnedSlotsAdapter.applying(slots, to: working)
    }

    /// The team's default SLA, written onto the rule-derived views the team preset pins. The other
    /// rule fields stay as they were so the team only changes the timing it actually chose.
    private static func applyTeamPreset(
        _ defaults: BlockerRules,
        scope: SavedViewTeamScope?,
        to views: inout [SavedViewDefinition]
    ) {
        for index in views.indices where views[index].id == BuiltinViews.unassignedID || views[index].id == BuiltinViews.blockedID {
            views[index].blockerRules.staleHours = defaults.staleHours
            views[index].blockerRules.unassignedReviewHours = defaults.unassignedReviewHours
            views[index].teamScope = scope
        }
    }
}
