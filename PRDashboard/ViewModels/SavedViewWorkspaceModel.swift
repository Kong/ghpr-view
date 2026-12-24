import Combine
import Foundation

// MARK: - Saved Views E · what the workspace's three columns contain
//
// The workspace is the only surface with a third column, so the one piece of state that exists
// nowhere else is *which row that column has open*. View selection, the quick filter and the pin
// order stay in `SavedViewUIStateController`; the row list and the counters stay in the adapter.
// Nothing here judges anything — it gathers the three lists a window draws.

/// The three columns, as values. A window renders these and decides nothing itself.
struct SavedViewWorkspaceColumns: Equatable, Sendable {
    /// Left column: the views, in `views.json` order.
    let views: [SavedViewSwitcherItem]
    /// Middle column: pinned rows first, then the rest, exactly as the adapter ordered them.
    let rows: [SavedViewRow]
    let phase: SavedViewPhase
    let hasActiveFilter: Bool
    /// Right column: the row the user opened, or nil when nothing is open.
    let detail: SavedViewRow?
}

/// Owns the workspace's open row and nothing else.
///
/// The open row is stored as a *reference*, never as a copied `SavedViewRow`: the row must come from
/// this round's answer every time, so a row that disappears under a filter or a refresh closes the
/// detail instead of lingering as a stale copy of something the list no longer shows.
@MainActor
final class SavedViewWorkspaceModel: ObservableObject {
    private let coordinator: SavedViewsUICoordinator
    private var rowStateSubscription: AnyCancellable?
    private var selectionSubscription: AnyCancellable?
    /// Per view, because switching views in the left column must not carry one view's open row
    /// into another view's list.
    private var openRow: [String: SavedViewRowRef] = [:]
    /// Bumped whenever what `columns` answers may have changed, so a window redraws. A counter
    /// rather than a copied value: the columns must be derived from the coordinator, never cached.
    @Published private(set) var revision = 0

    /// Everything Team Ops needs from one round, captured once. The view set differs per tab, so the
    /// summary is derived from this plus a view's own rows rather than stored per view.
    struct TeamOpsRound {
        var profileID: String
        var teamContext: TeamContext
        var allPRs: [PRSnapshot]
        /// Whether `allPRs` is the complete open set for this round, or the empty array before the
        /// first collection finished. Carried through so the team-wide load can withhold its counts
        /// until the set is known (an empty pre-collection set is not "nobody is busy").
        var openSetComplete: Bool
        var rules: BlockerRules
        /// What the round says about the roster. Passed in, never read from the environment here.
        var syncOutcome: TeamSyncOutcome
        var now: Date
        var calendar: Calendar
        /// The active profile's kind and views let Team Ops tell a team setup that is unfinished
        /// from one that is complete but has no pull requests yet. Defaulted so fixtures that only
        /// exercise the summary keep their shape.
        var profileKind: ProfileKind = .team
        var views: [SavedViewDefinition] = []
    }

    private var teamOpsRound: TeamOpsRound?
    private var milestoneData: MilestoneViewData = .empty
    private var milestoneProfileID: String = ""
    /// A milestone section the Command Palette jumped to: the Milestones view shows just this
    /// section until it is cleared or another view is selected.
    private(set) var milestoneSectionFocus: MilestoneSectionFocus?

    struct MilestoneSectionFocus: Equatable, Sendable {
        let sectionID: String
        let title: String
    }
    /// Built by the app context from the same evaluation/milestone round as the panel. A provider
    /// keeps the overview current when the shared filter, pin order, or profile changes.
    var allOverviewProvider: (() -> AllOverview?)?

    /// Nil means the active profile is not a team profile (or no round has been handed over): the
    /// workspace then offers no Team Ops tab at all, rather than an empty team.
    var hasTeamOps: Bool { teamOpsRound != nil }

    /// The two setup steps and data state for the active team profile, or nil when there is no
    /// team round (which is also how a personal profile never sees a Team guide).
    var teamOpsSetup: TeamOpsSetup? {
        guard let round = teamOpsRound else { return nil }
        return TeamOpsSetup.resolve(
            profileKind: round.profileKind,
            teamContext: round.teamContext,
            views: round.views,
            syncOutcome: round.syncOutcome,
            openSetComplete: round.openSetComplete,
            allPRs: round.allPRs,
            now: round.now
        )
    }

    func setTeamOpsRound(_ round: TeamOpsRound?) {
        teamOpsRound = round
        revision &+= 1
    }

    /// This round's Milestones sections, already scoped to the profile they were built for.
    ///
    /// A profile switch clears them before the new round arrives (`SavedViewsAppContext`), so the
    /// window never shows the previous profile's milestones while the next round is in flight.
    func setMilestones(_ data: MilestoneViewData, profileID: String) {
        if profileID != milestoneProfileID {
            // A focus names a section in one profile's round; it must not narrow another profile's
            // aggregate or show the old profile's section title there.
            milestoneSectionFocus = nil
        }
        milestoneData = data
        milestoneProfileID = profileID
        revision &+= 1
    }

    var activeMilestoneProfileID: String { milestoneProfileID }

    /// The Milestones view's sections with this surface's stored quick filter applied.
    ///
    /// The filter is read at call time and never written back into the round: clearing it restores
    /// every section's rows. Other views have no sections here and answer `nil`.
    func milestones(for viewID: String) -> MilestoneViewData? {
        guard viewID == BuiltinViews.milestonesID else { return nil }
        let filtered = milestoneData.filtered(
            by: coordinator.filter(for: viewID),
            pinOrder: coordinator.pinOrder(for: viewID)
        )
        guard let focus = milestoneSectionFocus else { return filtered }
        return filtered.filteringSections([focus.sectionID])
    }

    /// Narrows the Milestones view to the section a Command Palette `ms` result named. The
    /// stored quick filter still applies on top; clearing the focus brings every section back.
    func focusMilestoneSection(sectionID: String, title: String) {
        milestoneSectionFocus = MilestoneSectionFocus(sectionID: sectionID, title: title)
        revision &+= 1
    }

    func clearMilestoneSectionFocus() {
        guard milestoneSectionFocus != nil else { return }
        milestoneSectionFocus = nil
        revision &+= 1
    }

    /// True when the Milestones view is narrowed by anything, so its empty state says so.
    func hasMilestoneFilter(for viewID: String) -> Bool {
        !coordinator.filter(for: viewID).isEmpty || milestoneSectionFocus != nil
    }

    func milestoneFilter(for viewID: String) -> SavedViewQuickFilter {
        coordinator.filter(for: viewID)
    }

    /// The opened row in the Milestones view, resolved from the same filtered sections the column
    /// draws. A row filtered out or no longer in the round closes the detail just like a flat view.
    func milestoneDetail(for viewID: String) -> SavedViewRow? {
        guard let ref = openRow[viewID],
              let data = milestones(for: viewID) else { return nil }
        for section in data.sections {
            if let row = section.rows.first(where: { $0.savedViewRow.ref == ref }) {
                return row.savedViewRow
            }
        }
        return nil
    }

    /// The row open in the All overview, found in this round's section rows. If a filter, a refresh,
    /// or a profile switch removes it from All, the detail column closes instead of holding stale
    /// row data.
    var allDetail: SavedViewRow? {
        guard let ref = openRow[PinnedSlots.allID],
              let overview = allOverview else { return nil }
        return overview.sections.lazy
            .flatMap(\.rows)
            .first { $0.ref == ref }
    }

    /// One view's Team Ops: the cards and standup buckets follow that view's rows — its filter hit
    /// set — while the tables stay team-wide, which is what `visiblePRIDs` means in the input.
    func teamOps(for viewID: String) -> TeamOpsSummary? {
        guard let round = teamOpsRound, let columns = columns(for: viewID) else { return nil }
        let visible = Set(columns.rows.map { PRKey(repo: $0.ref.repository, number: $0.ref.number) })
        return TeamOpsAggregator.summary(TeamOpsInput(
            profileID: round.profileID,
            teamContext: round.teamContext,
            allPRs: round.allPRs,
            openSetComplete: round.openSetComplete,
            visiblePRIDs: visible,
            // An empty hit set is only a fact about the view when the view has rows to show. An
            // unread view (not yet evaluated, loading, failed, membership unknown) hands over the
            // same empty set, and the aggregator must not turn that into `0 blocked`. The phase is
            // the only thing that distinguishes the two, so it is answered here and nowhere else.
            visibleMembershipKnown: columns.phase.rowsAreMeaningful,
            rules: round.rules,
            syncOutcome: round.syncOutcome,
            now: round.now,
            calendar: round.calendar
        ))
    }

    init(coordinator: SavedViewsUICoordinator) {
        self.coordinator = coordinator
        rowStateSubscription = coordinator.rowStateChanges.sink { [weak self] in
            self?.roundDidChange()
        }
        // The selection and the profile scope belong to the controller, so a switch moves what this
        // window shows without the window keeping a second copy of the id. Redraw on any of it.
        selectionSubscription = coordinator.workspaceChanges.sink { [weak self] in
            self?.roundDidChange()
        }
    }

    /// The view the workspace is showing for the active profile, resolved against this catalog.
    ///
    /// Reading the controller rather than holding a copy is what makes a profile switch land on the
    /// new profile's view (or a visible fallback) instead of asking for a view that profile lacks.
    var workspaceSelection: SavedViewSelection { coordinator.workspaceSelection }

    var allOverview: AllOverview? { allOverviewProvider?() }

    func isAllSectionCollapsed(_ viewID: String) -> Bool {
        coordinator.isAllSectionCollapsed(viewID)
    }

    func toggleAllSection(_ viewID: String) {
        coordinator.toggleAllSection(viewID)
    }

    /// Select a view for the workspace in the active profile.
    func selectWorkspace(_ viewID: String?) {
        coordinator.selectWorkspace(viewID)
        // A view selection is a fresh landing: a previous palette focus is not part of it.
        if milestoneSectionFocus != nil {
            milestoneSectionFocus = nil
            revision &+= 1
        }
    }

    /// Open a row in the third column.
    func open(_ ref: SavedViewRowRef, in viewID: String) {
        openRow[viewID] = ref
        revision &+= 1
    }

    /// Close the third column for one view.
    func closeDetail(in viewID: String) {
        openRow.removeValue(forKey: viewID)
        revision &+= 1
    }

    /// Called after the coordinator was handed a new round.
    /// This round's pull requests, built once by the push. Nil until a round has been handed over, and
    /// the same instance the panel queries, so the two surfaces cannot disagree about a row.
    private var rowIndex: SavedViewRowSnapshotLookup.Index?

    func setRowIndex(_ index: SavedViewRowSnapshotLookup.Index?) {
        rowIndex = index
        revision &+= 1
    }

    /// The pull request behind a row, or nil when this round did not describe it. Nil is reported to
    /// the card as not-collected rather than as a verdict.
    func matchedPR(for row: SavedViewRow) -> PullRequest? {
        rowIndex?.pullRequest(repository: row.ref.repository, number: row.ref.number)
    }

    /// The pull request behind a Milestones row's winning observation, or nil when this round did
    /// not carry that exact observation. The shared lookup keeps the last copy per key, which can be
    /// older than the observation the sections chose.
    func matchedMilestonePR(for snapshot: LocalPRSnapshot) -> PullRequest? {
        rowIndex?.pullRequest(matching: snapshot)
    }

    func roundDidChange() {
        revision &+= 1
    }

    /// The left column on its own, for a window that has not chosen a view yet.
    func switcherItems() -> [SavedViewSwitcherItem] {
        coordinator.switcherItems(on: .workspace)
    }

    var unevaluatedPhase: SavedViewPhase {
        switch coordinator.load {
        case .notYetRequested, .received: return .notYetEvaluated
        case .loading: return .loading
        case .failed(let reason): return .failed(reason)
        }
    }

    /// The three columns for one view.
    ///
    /// Nil has exactly one meaning — this round has no evaluation for the view — the same meaning it
    /// has in `SavedViewsUICoordinator.rendered`. An empty list is never reported as nil.
    func columns(for viewID: String) -> SavedViewWorkspaceColumns? {
        guard let rendered = coordinator.rendered(viewID: viewID, on: .workspace) else { return nil }
        return SavedViewWorkspaceColumns(
            views: coordinator.switcherItems(on: .workspace),
            rows: rendered.allRows,
            phase: rendered.phase,
            hasActiveFilter: rendered.filter.isActive,
            detail: rendered.row(for: openRow[viewID])
        )
    }
}
