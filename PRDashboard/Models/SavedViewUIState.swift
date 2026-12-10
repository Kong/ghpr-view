import Foundation

// MARK: - Saved Views E · shared UI state for Menu Bar and Workspace
//
// One document, two surfaces. The popover and the Workspace window are two entries into the same
// Saved Views, so what the user picked must not fork between them:
//
// * **Selection is per surface.** Glancing at the popover must not move the Workspace off the view
//   the user left it on.
// * **A filter belongs to the view.** The accepted requirement is that the same view carries its
//   filter through both entries, so it is keyed by view id; keying it by surface would give one
//   view two filters.
// * **A pin order belongs to the view.** Two surfaces showing the same view must list pinned rows in
//   the same order, so the order is stored once.
//
// Nothing here reads a clock or touches disk: this is the value type. Persistence lives in
// `SavedViewUIStateStore`, the observable wrapper in `SavedViewUIStateController`.

/// One entry point. A new surface is a new case, and every `switch` over it has to answer.
enum SavedViewSurface: String, Codable, Sendable, CaseIterable {
    case menuBar
    case workspace
}

/// A PR's identity, independent of any `PullRequest` value or wire id.
///
/// The same shape addresses a row, a pin and a scroll anchor, so those three cannot drift apart.
struct SavedViewRowRef: Hashable, Codable, Sendable {
    let repository: String
    let number: Int

    init(repository: String, number: Int) {
        self.repository = repository
        self.number = number
    }

    /// `owner/repo#123`. Returns nil for anything else rather than guessing a number.
    init?(identifier: String) {
        guard let hash = identifier.lastIndex(of: "#") else { return nil }
        let repository = String(identifier[identifier.startIndex..<hash])
        let digits = String(identifier[identifier.index(after: hash)...])
        guard !repository.isEmpty, let number = Int(digits), number > 0 else { return nil }
        self.init(repository: repository, number: number)
    }

    var identifier: String { "\(repository)#\(number)" }
}

extension SavedViewRowRef: Comparable {
    /// Stable ordering used for every tie-break: repository first, then the number numerically, so
    /// `#9` sorts before `#10` and a list never reshuffles between launches.
    static func < (lhs: SavedViewRowRef, rhs: SavedViewRowRef) -> Bool {
        if lhs.repository != rhs.repository { return lhs.repository < rhs.repository }
        return lhs.number < rhs.number
    }
}

/// The whole shared state. One document, so a partial write cannot leave a selection pointing at a
/// filter that was never stored.
struct SavedViewUIState: Equatable, Sendable {
    static let currentVersion = 1

    var version: Int
    /// Per surface, so a glance in the popover does not move the workspace.
    private(set) var selectedBySurface: [SavedViewSurface: String]
    /// Per view: the same view carries its filter into either surface.
    private(set) var filterByView: [String: SavedViewQuickFilter]
    /// Per view: pinned rows in the user's order. Empty means "no pins stored for this view".
    private(set) var pinOrderByView: [String: SavedViewPinOrder]
    /// Per view: the row a surface should bring back into sight.
    private(set) var scrollAnchorByView: [String: SavedViewRowRef]

    init(
        version: Int = SavedViewUIState.currentVersion,
        selectedBySurface: [SavedViewSurface: String] = [:],
        filterByView: [String: SavedViewQuickFilter] = [:],
        pinOrderByView: [String: SavedViewPinOrder] = [:],
        scrollAnchorByView: [String: SavedViewRowRef] = [:]
    ) {
        self.version = version
        self.selectedBySurface = selectedBySurface
        self.filterByView = filterByView
        self.pinOrderByView = pinOrderByView
        self.scrollAnchorByView = scrollAnchorByView
    }

    // MARK: - Selection

    func selectedViewID(on surface: SavedViewSurface) -> String? {
        selectedBySurface[surface]
    }

    /// What this surface should show given the views that exist right now.
    ///
    /// The stored id is returned alongside the resolved one: a surface that is briefly loading its
    /// catalog must not report a fallback, and it can only tell the difference by seeing both.
    func selection(on surface: SavedViewSurface, available: [SavedViewListItem]) -> SavedViewSelection {
        let visible = available.filter { !$0.isHidden }
        let stored = selectedBySurface[surface]
        guard let stored, !stored.isEmpty else {
            return SavedViewSelection(
                storedViewID: nil,
                viewID: Self.preferred(among: visible)?.id,
                fallback: .nothingSelected
            )
        }
        if visible.contains(where: { $0.id == stored }) {
            return SavedViewSelection(storedViewID: stored, viewID: stored, fallback: nil)
        }
        return SavedViewSelection(
            storedViewID: stored,
            viewID: Self.preferred(among: visible)?.id,
            fallback: .selectedViewMissing(stored)
        )
    }

    /// A pinned-to-menu-bar view first, then simply the first visible one. A view's `isPinned` is a
    /// flag, not a user order, so "first pinned" means the first such view in the catalog's order.
    private static func preferred(among visible: [SavedViewListItem]) -> SavedViewListItem? {
        visible.first { $0.isPinned } ?? visible.first
    }

    mutating func select(_ viewID: String?, on surface: SavedViewSurface) {
        if let viewID, !viewID.isEmpty {
            selectedBySurface[surface] = viewID
        } else {
            selectedBySurface.removeValue(forKey: surface)
        }
    }

    // MARK: - Filter

    /// Missing means "no filter", never "a filter that excludes everything".
    func filter(for viewID: String) -> SavedViewQuickFilter {
        filterByView[viewID] ?? SavedViewQuickFilter()
    }

    /// Storing an empty filter removes the entry, so an unused view does not accumulate keys.
    mutating func setFilter(_ filter: SavedViewQuickFilter, for viewID: String) {
        if filter.isEmpty {
            filterByView.removeValue(forKey: viewID)
        } else {
            filterByView[viewID] = filter
        }
    }

    // MARK: - Pin order

    func pinOrder(for viewID: String) -> SavedViewPinOrder {
        pinOrderByView[viewID] ?? SavedViewPinOrder()
    }

    mutating func setPinOrder(_ order: SavedViewPinOrder, for viewID: String) {
        if order.isEmpty {
            pinOrderByView.removeValue(forKey: viewID)
        } else {
            pinOrderByView[viewID] = order
        }
    }

    // MARK: - Scroll anchor

    func scrollAnchor(for viewID: String) -> SavedViewRowRef? {
        scrollAnchorByView[viewID]
    }

    mutating func setScrollAnchor(_ ref: SavedViewRowRef?, for viewID: String) {
        if let ref {
            scrollAnchorByView[viewID] = ref
        } else {
            scrollAnchorByView.removeValue(forKey: viewID)
        }
    }

    // MARK: - Catalog changes

    /// Drops state for views that a **complete, already-persisted** catalog confirms are gone.
    ///
    /// The caller owns that judgement, and the cases it must *not* prune on are the interesting ones:
    /// a hidden view still exists, a view this surface cannot show still exists, and a catalog that
    /// failed to load or has not finished loading says nothing about deletions. Absence from one
    /// refresh pass is likewise not a deletion. Pruning on any of those would silently discard a
    /// filter, a pin order or a scroll anchor the user still expects to find.
    mutating func pruneViewsDeletedFromCatalog(keeping viewIDs: Set<String>) {
        filterByView = filterByView.filter { viewIDs.contains($0.key) }
        pinOrderByView = pinOrderByView.filter { viewIDs.contains($0.key) }
        scrollAnchorByView = scrollAnchorByView.filter { viewIDs.contains($0.key) }
        // The stored selection is deliberately kept: a hidden or temporarily missing view must come
        // back when it reappears, rather than being erased by one transient catalog.
    }
}

// MARK: - Codable
//
// Dictionaries typed by an enum encode as an alternating key/value array, which makes the file hard
// to read and hard to diff. They are stored as raw-keyed objects and converted here.

extension SavedViewUIState: Codable {
    private enum CodingKeys: String, CodingKey {
        case version
        case selectedBySurface
        case filterByView
        case pinOrderByView
        case scrollAnchorByView
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        version = try container.decodeIfPresent(Int.self, forKey: .version) ?? Self.currentVersion

        let rawSelection = try container.decodeIfPresent([String: String].self, forKey: .selectedBySurface) ?? [:]
        selectedBySurface = Dictionary(
            uniqueKeysWithValues: rawSelection.compactMap { key, value in
                guard let surface = SavedViewSurface(rawValue: key) else { return nil }
                return (surface, value)
            }
        )
        filterByView = try container.decodeIfPresent([String: SavedViewQuickFilter].self, forKey: .filterByView) ?? [:]
        pinOrderByView = try container.decodeIfPresent([String: SavedViewPinOrder].self, forKey: .pinOrderByView) ?? [:]
        scrollAnchorByView = try container.decodeIfPresent([String: SavedViewRowRef].self, forKey: .scrollAnchorByView) ?? [:]
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(version, forKey: .version)
        try container.encode(
            Dictionary(uniqueKeysWithValues: selectedBySurface.map { ($0.key.rawValue, $0.value) }),
            forKey: .selectedBySurface
        )
        try container.encode(filterByView, forKey: .filterByView)
        try container.encode(pinOrderByView, forKey: .pinOrderByView)
        try container.encode(scrollAnchorByView, forKey: .scrollAnchorByView)
    }
}
