import Foundation

// MARK: - Saved Views E · the view catalog, as the surfaces need it
//
// The surfaces need three things from `views.json` beyond the evaluation itself: what the switcher
// lists, which view a surface is on, and which view a `Cmd+1…9` press means. All three are derived
// from the catalog every time they are asked for — none of them is stored.
//
// In particular the shortcut mapping is **not** persisted: the catalog order and `pinToMenuBar` are
// the only inputs, so editing a view in Settings changes the shortcuts without a second copy of the
// answer existing somewhere that could go stale.

/// One row of the view switcher. A small value type on purpose: the surfaces and the state layer
/// must not depend on `SavedViewDefinition` (which carries rules, sources and display settings they
/// never read) and tests should not have to build a whole definition.
struct SavedViewListItem: Equatable, Sendable {
    let id: String
    /// `views.json` order. The catalog is the only place that order lives.
    let order: Int
    /// `display.pinToMenuBar`.
    let isPinned: Bool
    /// `isHidden`.
    let isHidden: Bool

    init(id: String, order: Int, isPinned: Bool, isHidden: Bool) {
        self.id = id
        self.order = order
        self.isPinned = isPinned
        self.isHidden = isHidden
    }

    static func catalog(_ definitions: [SavedViewDefinition]) -> [SavedViewListItem] {
        definitions.enumerated().map { index, definition in
            SavedViewListItem(
                id: definition.id,
                order: index,
                isPinned: definition.display.pinned,
                isHidden: definition.isHidden
            )
        }
    }
}

/// Why a surface is not showing the view it had selected. Reported rather than papered over: a
/// silent switch looks like the app chose for the user, and a silent blank looks like an empty view.
enum SavedViewSelectionFallback: Equatable, Sendable {
    /// The stored id is not among the visible views right now (deleted, or hidden in Settings).
    case selectedViewMissing(String)
    /// Nothing was ever selected on this surface.
    case nothingSelected
}

struct SavedViewSelection: Equatable, Sendable {
    /// What the state file says. Carried alongside the resolved id so a surface that is still
    /// loading its catalog can tell "no selection yet" from "selection no longer valid" instead of
    /// flashing a fallback it will immediately undo.
    let storedViewID: String?
    /// The view this surface should show now, or nil when there is nothing visible to show.
    let viewID: String?
    /// Non-nil when `viewID` is not the stored id.
    let fallback: SavedViewSelectionFallback?

    var didFallBack: Bool { fallback != nil }
}

/// One `Cmd+1…9` target. `index` is 1-based so it reads like the key it answers to.
struct SavedViewShortcut: Equatable, Sendable {
    let index: Int
    let viewID: String
}

enum SavedViewShortcuts {
    /// At most nine, matching the keys that exist.
    static let limit = 9

    /// The mapping, derived from the catalog on every call.
    ///
    /// * **Only views the menu bar carries.** A `Cmd+1…9` press is a menu bar action, so only views
    ///   that are `pinToMenuBar` and not hidden are bound; an unpinned view is reachable from the
    ///   switcher, but it takes no key.
    /// * Catalog order among the bound views: the shortcut is the view's position, and a menu that
    ///   reorders itself when a pin is toggled would break muscle memory.
    /// * Hidden views are not bound either, so a hidden view takes no slot and the ones after it
    ///   move up rather than leaving a gap.
    /// * Fewer than nine bound views simply produce fewer shortcuts — the remaining keys are not
    ///   bound to anything.
    ///
    /// The surface is not an input: the mapping is global, and a shortcut selects its view on
    /// whichever surface is currently active.
    static func targets(for available: [SavedViewListItem]) -> [SavedViewShortcut] {
        available
            .filter { $0.isPinned && !$0.isHidden }
            .sorted { $0.order < $1.order }
            .prefix(limit)
            .enumerated()
            .map { SavedViewShortcut(index: $0.offset + 1, viewID: $0.element.id) }
    }

    /// The view a key press selects, or nil when that key is not bound.
    static func viewID(for index: Int, in available: [SavedViewListItem]) -> String? {
        guard index >= 1, index <= limit else { return nil }
        return targets(for: available).first { $0.index == index }?.viewID
    }
}
