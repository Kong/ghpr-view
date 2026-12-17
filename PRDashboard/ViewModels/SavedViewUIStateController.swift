import Combine
import Foundation

// MARK: - Saved Views E · the one object both surfaces observe
//
// The popover and the Workspace window hold the same controller. That is what makes "the same view
// carries its filter through both entries" true by construction instead of by two views agreeing to
// update each other.
//
// Three rules:
//
// * **Mutations go through methods.** `state` is read-only from outside, so a surface cannot patch
//   half a document and leave selection pointing at a filter that was never stored.
// * **A write happens when something is committed.** Selection, filters, pin changes and a catalog
//   change persist immediately; the scroll anchor is memory-only until `commitScrollAnchors()`,
//   because it changes on every scroll and the file must not be rewritten per frame.
// * **A failed write is reported, not swallowed.** Losing a pin because a disk was full is a fact
//   the surface can show; silently keeping the in-memory value is how state appears to save and
//   does not.

@MainActor
final class SavedViewUIStateController: ObservableObject {

    @Published private(set) var state: SavedViewUIState
    /// Bumped whenever the catalog changes, so a surface can refresh in `onChange` without this
    /// layer knowing what SwiftUI is.
    @Published private(set) var viewCatalogRevision: Int = 0
    /// The last persistence failure, for the surface to show. Nil means the last write succeeded.
    @Published private(set) var persistError: String?
    /// The catalog as last given by the app, in `views.json` order.
    @Published private(set) var catalog: [SavedViewListItem] = []

    private let store: SavedViewUIStateStore
    private let clock: () -> Date
    /// The profile whose selection, filters, pins and anchors this controller reads and writes.
    ///
    /// Held rather than asked per access: the accessors run on every render, and a disk read for the
    /// active id would put a file read behind a keystroke. The one activation entry
    /// (`SavedViewsAppContext.activateProfile`) moves it, so the scope and the refresh generation
    /// change together.
    private(set) var profileID: String

    init(
        store: SavedViewUIStateStore,
        profileID: String = SavedViewUIState.defaultProfileID,
        clock: @escaping () -> Date = Date.init
    ) {
        self.store = store
        self.profileID = profileID
        self.clock = clock
        self.state = SavedViewUIState()
    }

    /// Moves the scope without writing: switching profiles changes which state is read, not the
    /// state itself. A no-op switch must not rewrite the file or re-render the surfaces.
    func setProfileScope(_ profileID: String) {
        guard profileID != self.profileID else { return }
        self.profileID = profileID
        objectWillChange.send()
    }

    // MARK: - Loading

    /// Reads the document once. A file this build cannot read leaves defaults in place and is
    /// reported; it is never overwritten.
    func load() {
        switch store.load() {
        case .missing:
            persistError = nil
        case .loaded(let loaded):
            state = loaded
            persistError = nil
        case .unreadable(let reason):
            persistError = "saved view state unreadable: \(reason)"
        case .newerVersion(let version):
            persistError = "saved view state written by a newer build (version \(version))"
        }
    }

    // MARK: - Catalog

    /// Update the catalog used for selection and shortcuts, even when it is only a fallback.
    ///
    /// Pruning happens here and only here, and only for ids the caller's catalog no longer contains:
    /// a hidden view, a view this surface cannot show, and a catalog that failed to load all keep
    /// their filter, pin order and anchor.
    func viewsDidChange(_ items: [SavedViewListItem], catalogIsAuthoritative: Bool = true) {
        catalog = items
        viewCatalogRevision += 1
        guard catalogIsAuthoritative else { return }
        state.pruneViewsDeletedFromCatalog(keeping: Set(items.map(\.id)), in: profileID)
        persist()
    }

    // MARK: - Selection

    func selection(on surface: SavedViewSurface) -> SavedViewSelection {
        state.selection(for: profileID, on: surface, available: catalog)
    }

    /// A fallback in the menu bar means the fixed All list, not the workspace's first view.
    var menuBarListViewID: String? {
        let selection = selection(on: .menuBar)
        return selection.fallback == nil ? selection.viewID : nil
    }

    func select(_ viewID: String?, on surface: SavedViewSurface) {
        state.select(viewID, on: surface, for: profileID)
        persist()
    }

    /// The `Cmd+1…9` mapping. Derived from the catalog on every call — never stored.
    var shortcuts: [SavedViewShortcut] {
        SavedViewShortcuts.targets(for: catalog)
    }

    func viewID(forShortcut index: Int) -> String? {
        SavedViewShortcuts.viewID(for: index, in: catalog)
    }

    // MARK: - Filter

    func filter(for viewID: String) -> SavedViewQuickFilter {
        state.filter(for: viewID, in: profileID)
    }

    func setFilter(_ filter: SavedViewQuickFilter, for viewID: String) {
        state.setFilter(filter, for: viewID, in: profileID)
        persist()
    }

    func clearFilter(for viewID: String) {
        setFilter(SavedViewQuickFilter(), for: viewID)
    }

    // MARK: - Pins

    func pinOrder(for viewID: String) -> SavedViewPinOrder {
        state.pinOrder(for: viewID, in: profileID)
    }

    func togglePin(_ ref: SavedViewRowRef, in viewID: String) {
        var order = state.pinOrder(for: viewID, in: profileID)
        if order.contains(ref) {
            order.unpin(ref)
        } else {
            order.pin(ref)
        }
        state.setPinOrder(order, for: viewID, in: profileID)
        persist()
    }

    func movePin(_ ref: SavedViewRowRef, to position: Int, in viewID: String) {
        var order = state.pinOrder(for: viewID, in: profileID)
        order.move(ref, to: position)
        state.setPinOrder(order, for: viewID, in: profileID)
        persist()
    }

    // MARK: - Scroll anchor

    /// Memory only. Called while scrolling; `commitScrollAnchors()` writes it when the surface is
    /// left or closed, so a scroll gesture cannot turn into a stream of disk writes.
    func setScrollAnchor(_ ref: SavedViewRowRef?, for viewID: String) {
        state.setScrollAnchor(ref, for: viewID, in: profileID)
    }

    func scrollAnchor(for viewID: String) -> SavedViewRowRef? {
        state.scrollAnchor(for: viewID, in: profileID)
    }

    func commitScrollAnchors() {
        persist()
    }

    // MARK: - All overview folds

    /// Fold state of one `All` section, keyed by the view so a slot move keeps it. Persisted at once,
    /// like a pin: a fold is a discrete user action, not a per-frame reading.
    func isAllSectionCollapsed(_ viewID: String) -> Bool {
        state.isAllSectionCollapsed(viewID: viewID, in: profileID)
    }

    func setAllSectionCollapsed(_ collapsed: Bool, for viewID: String) {
        state.setAllSectionCollapsed(collapsed, viewID: viewID, in: profileID)
        persist()
    }

    func toggleAllSection(_ viewID: String) {
        setAllSectionCollapsed(!isAllSectionCollapsed(viewID), for: viewID)
    }

    // MARK: - Rendering

    /// One call a surface makes: the evaluated view plus shared state into what it draws.
    func rendered(
        _ evaluation: SavedViewEvaluation,
        load: SavedViewLoadState
    ) -> SavedViewRenderedView {
        SavedViewRowsAdapter.rendered(
            evaluation,
            load: load,
            filter: state.filter(for: evaluation.id, in: profileID),
            pinOrder: state.pinOrder(for: evaluation.id, in: profileID)
        )
    }

    // MARK: - Persistence

    private func persist() {
        do {
            try store.save(state)
            persistError = nil
        } catch {
            persistError = "saved view state not written: \(error)"
        }
    }
}
