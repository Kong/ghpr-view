import Foundation

// MARK: - All overview · what a one-section All offers
//
// `All` draws one section per pinned view. When the active profile pinned nothing beyond the fixed
// first slot there is nothing to draw, and the overview has to say what to do about it instead of
// leaving a blank pane that reads as "there is nothing to review". The wording is decided here, from
// the profile kind, so the menu bar panel and the Workspace cannot say two different things.

/// One button the only-`All` guide offers.
///
/// Both actions are the routing contract (#68 msg=462bf151): they end in Settings → Views for the
/// **current** profile, and the recommended preset only fills that profile's draft — nothing is
/// written until Save there. This type names the action; the surface supplies the host, so nothing
/// here knows about windows, navigation or Settings.
enum AllGuideAction: String, Equatable, Sendable {
    /// `AppPresentation.profileSettings(.editViews)`
    case editViews
    /// `AppPresentation.profileSettings(.applyRecommendedViews)`
    case applyRecommendedViews

    var title: String {
        switch self {
        case .editViews: return "Choose Views…"
        case .applyRecommendedViews: return "Use Recommended Views"
        }
    }

    var accessibilityIdentifier: String {
        switch self {
        case .editViews: return "all-guide-edit-views"
        case .applyRecommendedViews: return "all-guide-recommended-views"
        }
    }

    /// The recommended preset fills a draft, so the help text says so rather than implying the click
    /// already changed what `All` shows.
    var help: String {
        switch self {
        case .editViews: return "Open Views settings for this profile"
        case .applyRecommendedViews:
            return "Fill this profile's draft with the recommended views, then Save"
        }
    }

    /// The shared routing contract's intent for this action.
    var settingsIntent: ProfileSettingsIntent {
        switch self {
        case .editViews: return .editViews
        case .applyRecommendedViews: return .applyRecommendedViews
        }
    }
}

/// The only-`All` guide: a headline, one sentence of what to do, and the same two actions in both
/// profile kinds.
struct AllGuidePresentation: Equatable, Sendable {
    let title: String
    let detail: String
    let actions: [AllGuideAction]

    static func singleSlot(for kind: ProfileKind) -> AllGuidePresentation {
        switch kind {
        case .personal:
            return AllGuidePresentation(
                title: "All is showing My PRs only",
                detail: "Pin a view in Views settings and its section joins this list. A pull request that sits in two views is counted once.",
                actions: [.editViews, .applyRecommendedViews]
            )
        case .team:
            // A team profile has no fixed authored section, so nothing at all is drawn here: saying
            // "showing X only" would name a section this profile does not have.
            return AllGuidePresentation(
                title: "All has no sections yet",
                detail: "A team profile's All lists the views you pinned, so nothing is drawn until one is. Pin a view to show it here.",
                actions: [.editViews, .applyRecommendedViews]
            )
        }
    }
}

// MARK: - The bar's fixed `All` slot

/// What the menu bar draws on its fixed `All` slot.
///
/// The slot used to read "every open pull request this round", which is not what `All` now shows: its
/// sections are views, a view's rows are filtered, and one pull request can sit in two sections. The
/// number here is the projection's de-duplicated union, tagged with the projection's own completeness,
/// so the bar and the sections under it cannot disagree. Other slots, the status item and the
/// CLI/MCP readings keep their own values.
enum AllSlotReading {
    static func reading(for overview: AllOverview) -> SlotReading {
        let identities = overview.sections.reduce(into: Set<PullRequestIdentity>()) { union, section in
            union.formUnion(section.identities)
        }
        switch overview.total {
        case .complete(let count):
            return SlotReading(
                count: count,
                coverage: .known,
                countedIdentities: identities,
                filterIdentities: [],
                hasSubFilter: false
            )
        case .incomplete(let partial):
            // The rows that were read stay useful, but the number must not read as final.
            return SlotReading(
                count: partial,
                coverage: .incomplete,
                countedIdentities: identities,
                filterIdentities: [],
                hasSubFilter: false
            )
        case .unknown:
            // No number rather than a smaller one that looks complete.
            return SlotReading(
                count: nil,
                coverage: .incomplete,
                countedIdentities: [],
                filterIdentities: [],
                hasSubFilter: false
            )
        }
    }
}

// MARK: - All's local search

/// The panel's search field still narrows `All`, as it narrowed the ordinary list before the
/// sections replaced it.
///
/// The rule is the list's own, not a second one invented here: a row whose pull request this round
/// read is matched with `FacetPredicate.matches` (title, repository, author, number, Jira fields and
/// the `jira:`/`ci:`/`pr:`/`approval:` scopes), and a row the round could not associate falls back
/// to its own identity. Nothing is stored and nothing is fetched: the unfiltered overview remains
/// the round's answer, so clearing the field restores it unchanged.
enum AllOverviewSearch {
    static func isActive(
        _ query: String,
        selections: [FacetFieldID: Set<String>] = [:]
    ) -> Bool {
        activeSelections(selections) != nil
            || !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    static func filtered(
        _ overview: AllOverview,
        query: String,
        selections: [FacetFieldID: Set<String>] = [:],
        pullRequest: @escaping (SavedViewRow) -> PullRequest?
    ) -> AllOverview {
        guard isActive(query, selections: selections) else { return overview }
        let parsed = PRSearchScope.parse(query)
        let narrowedSelections = activeSelections(selections)
        let lookup = pullRequest
        let matches: (SavedViewRow) -> Bool = { row in
            if let pr = lookup(row) {
                return FacetPredicate.matches(pr, parsedSearch: parsed, selections: narrowedSelections ?? [:])
            }
            return matchesRowWithoutPullRequest(
                row,
                parsedSearch: parsed,
                hasSelections: narrowedSelections != nil
            )
        }
        let sections = overview.sections.compactMap { filtered($0, matches: matches) }
        return AllOverview(
            profileID: overview.profileID,
            profileKind: overview.profileKind,
            sections: sections,
            total: total(of: sections),
            setup: overview.setup
        )
    }

    /// One section with only the rows the query keeps.
    ///
    /// - A section the round answered drops out when none of its rows match: the search result is
    ///   what is on screen, and an empty heading would count as a section that matched.
    /// - A section whose phase does not claim rows (`notYetEvaluated`, `loading`, `failed`,
    ///   `membershipUnknown`) keeps its own answer: it has nothing to match, so hiding it would
    ///   turn "not read" into "no match", and the total must keep saying it is unknown.
    /// - A section that keeps a complete total honest (partial Milestones grouping, an incomplete
    ///   source) also stays, even at zero rows, so the search cannot present a complete count while
    ///   part of the answer was never gathered.
    private static func filtered(_ section: AllSection, matches: (SavedViewRow) -> Bool) -> AllSection? {
        if let milestones = section.milestones {
            let narrowed = milestones.filteringRows { matches($0.savedViewRow) }
            let rows = narrowed.sections.flatMap(\.rows).map(\.savedViewRow)
            let keepsTheTotalHonest = section.preventsACompleteTotal || !section.phase.rowsAreMeaningful
            if rows.isEmpty, !keepsTheTotalHonest { return nil }
            return AllSection(
                id: section.id,
                viewID: section.viewID,
                source: section.source,
                slot: section.slot,
                title: section.title,
                icon: section.icon,
                phase: section.phase,
                count: count(for: section, rows: rows),
                rows: rows,
                milestones: narrowed
            )
        }
        let rows = section.rows.filter(matches)
        // `.incomplete` claims rows and may be missing some: zero matches there is "none in what
        // was read", not a complete zero, so the section stays and the total stays partial.
        let keepsTheTotalHonest = section.preventsACompleteTotal || !section.phase.rowsAreMeaningful
        if rows.isEmpty, !keepsTheTotalHonest { return nil }
        return AllSection(
            id: section.id,
            viewID: section.viewID,
            source: section.source,
            slot: section.slot,
            title: section.title,
            icon: section.icon,
            phase: section.phase,
            count: count(for: section, rows: rows),
            rows: rows,
            milestones: nil
        )
    }

    /// The header's number is the number of rows under it while a query is active. A phase that
    /// never claimed rows keeps its own (possibly unknown) count rather than reporting a zero it
    /// cannot know.
    private static func count(for section: AllSection, rows: [SavedViewRow]) -> SavedViewCount {
        guard section.phase.rowsAreMeaningful else { return section.count }
        return SavedViewCount(
            total: rows.count,
            blocked: rows.filter(\.hasBlockingBlocker).count
        )
    }

    private static func total(of sections: [AllSection]) -> AllOverviewTotal {
        let identities = sections.reduce(into: Set<PullRequestIdentity>()) { partial, section in
            partial.formUnion(section.identities)
        }
        if sections.contains(where: \.makesTheTotalUnknown) { return .unknown }
        if sections.contains(where: \.preventsACompleteTotal) {
            return .incomplete(partial: identities.count)
        }
        return .complete(identities.count)
    }

    private static func matchesRowWithoutPullRequest(
        _ row: SavedViewRow,
        parsedSearch: PRSearchScope.Parsed,
        hasSelections: Bool
    ) -> Bool {
        // A facet selection is answered from a pull request's own fields; a row this round could
        // not associate cannot be shown to satisfy it.
        guard !hasSelections else { return false }
        switch parsedSearch.kind {
        case .all:
            guard !parsedSearch.term.isEmpty else { return true }
            return [
                row.title,
                row.ref.repository,
                row.authorLogin ?? "",
                String(row.ref.number)
            ].contains { PRSearchScope.contains(parsedSearch.term, in: $0) }
        case .jira, .ci, .pr, .approval:
            // These scopes are answered from a pull request's own fields. A row the round did not
            // associate cannot be shown to satisfy them, so it is not presented as a match.
            return false
        }
    }

    private static func activeSelections(
        _ selections: [FacetFieldID: Set<String>]
    ) -> [FacetFieldID: Set<String>]? {
        let active = selections.filter { !$0.value.isEmpty }
        return active.isEmpty ? nil : active
    }
}
