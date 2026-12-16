import Combine
import Foundation

// MARK: - Saved Views E · the one entry the two surfaces read from
//
// The menu bar popover and the workspace window show the same views and must show the same thing,
// so both ask this type and neither evaluates or filters anything itself. Every judgement about
// what to draw already lives in `SavedViewRowsAdapter`; this type only decides **which** evaluation
// answers a request, and which views a switcher offers.

/// One row of a surface's view switcher.
///
/// No `isSelected` here on purpose: the controller already holds the selection, and a copy inside
/// this value would be a second source of truth that can disagree with it.
struct SavedViewSwitcherItem: Equatable, Sendable {
    let viewID: String
    let name: String
    /// `1...9` when a `Cmd`-number reaches this view, nil when it does not.
    let shortcutIndex: Int?
    /// True when the user has narrowed this view's list, so the switcher can say so.
    let hasFilter: Bool
}

/// Turns the runtime's per-view evaluations into what a surface draws.
///
/// It holds no clock and evaluates nothing: a surface asking twice with the same inputs gets the
/// same answer, and the two surfaces cannot disagree about a view they both show.
@MainActor
final class SavedViewsUICoordinator {
    private let controller: SavedViewUIStateController

    /// The views this round knows about, in `views.json` order.
    private var items: [SavedViewListItem] = []
    private var names: [String: String] = [:]
    /// This round's answer per view. A view missing here was **not evaluated**, which is a
    /// different fact from "evaluated and empty" and is why `rendered` returns nil for it.
    private var evaluations: [String: SavedViewEvaluation] = [:]
    private(set) var load: SavedViewLoadState = .notYetRequested

    init(controller: SavedViewUIStateController) {
        self.controller = controller
    }

    /// Filtering and pinning in either surface changes the workspace projection without a refresh.
    var rowStateChanges: AnyPublisher<Void, Never> {
        controller.$state
            .removeDuplicates { old, new in
                // Every profile's row state, not just the active one: the scope can move without
                // the maps changing, and a comparison that dropped the profile key would treat
                // "A's filter changed" as "nothing changed".
                old.filterByProfile == new.filterByProfile && old.pinOrderByProfile == new.pinOrderByProfile
            }
            .dropFirst()
            .map { _ in () }
            .eraseToAnyPublisher()
    }

    /// Hand over one round: the views as they now stand, and the evaluation that answers them.
    ///
    /// `evaluation` is nil until a round has run. Passing the views on every call keeps the
    /// switcher derived from the catalog rather than from a copy that could drift from it.
    func update(
        views: [SavedViewDefinition],
        evaluation: SavedViewsEvaluation?,
        load: SavedViewLoadState,
        catalogIsAuthoritative: Bool = true
    ) {
        let catalog = SavedViewListItem.catalog(views)
        items = catalog
        // Unique keys are not assumed: a malformed document must not crash the app, and the first
        // answer for an id is the one the catalog named.
        names = Dictionary(views.map { view in
            // Only presentation changes. Stored names stay stable for exports and local API readers.
            let title = view.titleKey.map { NSLocalizedString($0, value: view.name, comment: "Saved view title") }
                ?? view.name
            return (view.id, title)
        }, uniquingKeysWith: { first, _ in first })
        evaluations = evaluation.map { answer in
            Dictionary(answer.views.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        } ?? [:]
        self.load = load
        controller.viewsDidChange(catalog, catalogIsAuthoritative: catalogIsAuthoritative)
    }

    // MARK: - The workspace's selection

    /// Which view the workspace shows for the active profile, resolved against the catalog in hand.
    ///
    /// It lives here rather than in the window's `@State` so that switching profiles — which moves
    /// the controller's scope — also moves what the workspace is showing. A window-local copy kept
    /// asking for the previous profile's view id and sat on "not read yet" forever when the new
    /// profile did not have it.
    var workspaceSelection: SavedViewSelection {
        controller.selection(on: .workspace)
    }

    /// Select a view in the workspace for the active profile. Persists like the panel's selection,
    /// so switching away and back restores what this profile was looking at.
    func selectWorkspace(_ viewID: String?) {
        controller.select(viewID, on: .workspace)
    }

    /// Anything the workspace has to redraw for: a selection, a scope move, a new catalog, a filter
    /// or pin change. `objectWillChange` covers all of them because the controller owns them.
    var workspaceChanges: AnyPublisher<Void, Never> {
        controller.objectWillChange.map { _ in () }.eraseToAnyPublisher()
    }

    /// What this surface draws for one view, or nil when this round has no evaluation for it.
    ///
    /// A failed or in-flight read still returns a value: its `phase` says so. Returning nil for
    /// those would make "we could not read it" look like "there is no such view".
    func rendered(viewID: String, on surface: SavedViewSurface) -> SavedViewRenderedView? {
        guard let evaluation = evaluations[viewID] else { return nil }
        return controller.rendered(evaluation, load: load)
    }

    /// The active profile's quick filter for one view, used by group-rendered views (Milestones)
    /// that apply the same stored filter to their own rows instead of the flat row adapter's.
    func filter(for viewID: String) -> SavedViewQuickFilter {
        controller.filter(for: viewID)
    }

    func pinOrder(for viewID: String) -> SavedViewPinOrder {
        controller.pinOrder(for: viewID)
    }

    func isAllSectionCollapsed(_ viewID: String) -> Bool {
        controller.isAllSectionCollapsed(viewID)
    }

    func toggleAllSection(_ viewID: String) {
        controller.toggleAllSection(viewID)
    }

    /// The views a switcher offers, in catalog order, without building any rows.
    ///
    /// `hasFilter` is answered here so the two surfaces do not each decide what "filtered" means.
    func switcherItems(on surface: SavedViewSurface) -> [SavedViewSwitcherItem] {
        let shortcutIndex = Dictionary(
            controller.shortcuts.map { ($0.viewID, $0.index) },
            uniquingKeysWith: { first, _ in first }
        )
        return items
            .filter { !$0.isHidden }
            .sorted { $0.order < $1.order }
            .map { item in
                SavedViewSwitcherItem(
                    viewID: item.id,
                    name: names[item.id] ?? item.id,
                    shortcutIndex: shortcutIndex[item.id],
                    hasFilter: controller.filter(for: item.id).isActive
                )
            }
    }
}
