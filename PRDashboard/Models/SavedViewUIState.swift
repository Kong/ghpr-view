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
///
/// Version 2 adds the profile dimension the contract requires (§2.6 / §3.1): every one of the four
/// keys is nested under the profile it belongs to, because a filter, a pin order or a scroll anchor
/// describes a view **of one profile** and carrying one profile's state into another would point at
/// rows that are not in its catalog. A profile that never had state reads as empty; nothing is
/// copied from the global v1 keys except during the migration below.
struct SavedViewUIState: Equatable, Sendable {
    static let currentVersion = 2
    /// The profile the pre-v2 global keys were folded into at migration time (§2.6).
    static let defaultProfileID = ProfilesDocument.defaultProfileID

    var version: Int
    /// Per profile, per surface, so a glance in the popover does not move the workspace — in any
    /// profile.
    private(set) var selectionByProfile: [String: [SavedViewSurface: String]]
    /// Per profile, per view: the same view carries its filter into either surface.
    private(set) var filterByProfile: [String: [String: SavedViewQuickFilter]]
    /// Per profile, per view: pinned rows in the user's order. Empty means "no pins stored here".
    private(set) var pinOrderByProfile: [String: [String: SavedViewPinOrder]]
    /// Per profile, per view: the row a surface should bring back into sight.
    private(set) var scrollAnchorByProfile: [String: [String: SavedViewRowRef]]
    /// Per profile: the `All` overview's folded sections, keyed by the view id.
    ///
    /// The id and not the slot: a section *is* its view, so dragging a view to another slot must
    /// leave it folded or open as the person left it. And not the surface either — folding a section
    /// in the popover and finding it expanded in the Workspace would be two answers to one question
    /// about the same list.
    private(set) var collapsedAllSectionsByProfile: [String: Set<String>]

    init(
        version: Int = SavedViewUIState.currentVersion,
        selectionByProfile: [String: [SavedViewSurface: String]] = [:],
        filterByProfile: [String: [String: SavedViewQuickFilter]] = [:],
        pinOrderByProfile: [String: [String: SavedViewPinOrder]] = [:],
        scrollAnchorByProfile: [String: [String: SavedViewRowRef]] = [:],
        collapsedAllSectionsByProfile: [String: Set<String>] = [:]
    ) {
        self.version = version
        self.selectionByProfile = selectionByProfile
        self.filterByProfile = filterByProfile
        self.pinOrderByProfile = pinOrderByProfile
        self.scrollAnchorByProfile = scrollAnchorByProfile
        self.collapsedAllSectionsByProfile = collapsedAllSectionsByProfile
    }

    // MARK: - Selection

    func selectedViewID(for profileID: String, on surface: SavedViewSurface) -> String? {
        selectionByProfile[profileID]?[surface]
    }

    /// What this surface should show given the views that exist right now.
    ///
    /// The stored id is returned alongside the resolved one: a surface that is briefly loading its
    /// catalog must not report a fallback, and it can only tell the difference by seeing both.
    func selection(
        for profileID: String,
        on surface: SavedViewSurface,
        available: [SavedViewListItem]
    ) -> SavedViewSelection {
        let visible = available.filter { !$0.isHidden }
        let stored = selectionByProfile[profileID]?[surface]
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

    mutating func select(_ viewID: String?, on surface: SavedViewSurface, for profileID: String) {
        if let viewID, !viewID.isEmpty {
            selectionByProfile[profileID, default: [:]][surface] = viewID
        } else {
            selectionByProfile[profileID]?.removeValue(forKey: surface)
            if selectionByProfile[profileID]?.isEmpty == true {
                selectionByProfile.removeValue(forKey: profileID)
            }
        }
    }

    // MARK: - Filter

    /// Missing means "no filter", never "a filter that excludes everything".
    func filter(for viewID: String, in profileID: String) -> SavedViewQuickFilter {
        filterByProfile[profileID]?[viewID] ?? SavedViewQuickFilter()
    }

    /// Storing an empty filter removes the entry, so an unused view does not accumulate keys.
    mutating func setFilter(_ filter: SavedViewQuickFilter, for viewID: String, in profileID: String) {
        if filter.isEmpty {
            filterByProfile[profileID]?.removeValue(forKey: viewID)
            if filterByProfile[profileID]?.isEmpty == true {
                filterByProfile.removeValue(forKey: profileID)
            }
        } else {
            filterByProfile[profileID, default: [:]][viewID] = filter
        }
    }

    // MARK: - Pin order

    func pinOrder(for viewID: String, in profileID: String) -> SavedViewPinOrder {
        pinOrderByProfile[profileID]?[viewID] ?? SavedViewPinOrder()
    }

    mutating func setPinOrder(_ order: SavedViewPinOrder, for viewID: String, in profileID: String) {
        if order.isEmpty {
            pinOrderByProfile[profileID]?.removeValue(forKey: viewID)
            if pinOrderByProfile[profileID]?.isEmpty == true {
                pinOrderByProfile.removeValue(forKey: profileID)
            }
        } else {
            pinOrderByProfile[profileID, default: [:]][viewID] = order
        }
    }

    // MARK: - Scroll anchor

    func scrollAnchor(for viewID: String, in profileID: String) -> SavedViewRowRef? {
        scrollAnchorByProfile[profileID]?[viewID]
    }

    mutating func setScrollAnchor(_ ref: SavedViewRowRef?, for viewID: String, in profileID: String) {
        if let ref {
            scrollAnchorByProfile[profileID, default: [:]][viewID] = ref
        } else {
            scrollAnchorByProfile[profileID]?.removeValue(forKey: viewID)
            if scrollAnchorByProfile[profileID]?.isEmpty == true {
                scrollAnchorByProfile.removeValue(forKey: profileID)
            }
        }
    }

    // MARK: - All overview folds

    /// Whether the `All` overview draws this view's section folded. Missing means open — a section
    /// nobody has folded yet is the state the overview starts in.
    func isAllSectionCollapsed(viewID: String, in profileID: String) -> Bool {
        collapsedAllSectionsByProfile[profileID]?.contains(viewID) ?? false
    }

    /// Folding the open state is stored as absence, so a profile that folded nothing keeps no entry
    /// and the document cannot accumulate a key per view the person ever looked at.
    mutating func setAllSectionCollapsed(_ collapsed: Bool, viewID: String, in profileID: String) {
        if collapsed {
            collapsedAllSectionsByProfile[profileID, default: []].insert(viewID)
        } else {
            collapsedAllSectionsByProfile[profileID]?.remove(viewID)
            if collapsedAllSectionsByProfile[profileID]?.isEmpty == true {
                collapsedAllSectionsByProfile.removeValue(forKey: profileID)
            }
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
    mutating func pruneViewsDeletedFromCatalog(keeping viewIDs: Set<String>, in profileID: String) {
        if let kept = filterByProfile[profileID]?.filter({ viewIDs.contains($0.key) }) {
            if kept.isEmpty { filterByProfile.removeValue(forKey: profileID) } else { filterByProfile[profileID] = kept }
        }
        if let kept = pinOrderByProfile[profileID]?.filter({ viewIDs.contains($0.key) }) {
            if kept.isEmpty { pinOrderByProfile.removeValue(forKey: profileID) } else { pinOrderByProfile[profileID] = kept }
        }
        if let kept = scrollAnchorByProfile[profileID]?.filter({ viewIDs.contains($0.key) }) {
            if kept.isEmpty { scrollAnchorByProfile.removeValue(forKey: profileID) } else { scrollAnchorByProfile[profileID] = kept }
        }
        if let kept = collapsedAllSectionsByProfile[profileID]?.filter({ viewIDs.contains($0) }) {
            if kept.isEmpty { collapsedAllSectionsByProfile.removeValue(forKey: profileID) } else { collapsedAllSectionsByProfile[profileID] = kept }
        }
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
        case selectionByProfile
        case filterByProfile
        case pinOrderByProfile
        case scrollAnchorByProfile
        case collapsedAllSectionsByProfile
        // Version 1 keys. Decoded for the migration and never written again.
        case selectedBySurface
        case filterByView
        case pinOrderByView
        case scrollAnchorByView
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let decodedVersion = try container.decodeIfPresent(Int.self, forKey: .version) ?? 1

        guard decodedVersion < Self.currentVersion else {
            version = decodedVersion
            let rawSelection = try container
                .decodeIfPresent([String: [String: String]].self, forKey: .selectionByProfile) ?? [:]
            selectionByProfile = rawSelection.mapValues { raw in
                Dictionary(uniqueKeysWithValues: raw.compactMap { key, value in
                    guard let surface = SavedViewSurface(rawValue: key) else { return nil }
                    return (surface, value)
                })
            }
            filterByProfile = try container
                .decodeIfPresent([String: [String: SavedViewQuickFilter]].self, forKey: .filterByProfile) ?? [:]
            pinOrderByProfile = try container
                .decodeIfPresent([String: [String: SavedViewPinOrder]].self, forKey: .pinOrderByProfile) ?? [:]
            scrollAnchorByProfile = try container
                .decodeIfPresent([String: [String: SavedViewRowRef]].self, forKey: .scrollAnchorByProfile) ?? [:]
            // Added after version 2 shipped: a document written before it has no such key and
            // starts with nothing folded, which is the state the overview starts in anyway.
            collapsedAllSectionsByProfile = try container
                .decodeIfPresent([String: Set<String>].self, forKey: .collapsedAllSectionsByProfile) ?? [:]
            return
        }

        // Version 1: four global keys, written when there was one profile. §2.6 folds them into
        // `personal-default`; every other profile starts empty rather than inheriting them.
        version = Self.currentVersion
        let rawSelection = try container.decodeIfPresent([String: String].self, forKey: .selectedBySurface) ?? [:]
        let surfaces: [SavedViewSurface: String] = Dictionary(
            uniqueKeysWithValues: rawSelection.compactMap { key, value in
                guard let surface = SavedViewSurface(rawValue: key) else { return nil }
                return (surface, value)
            }
        )
        let legacyFilters = try container.decodeIfPresent([String: SavedViewQuickFilter].self, forKey: .filterByView) ?? [:]
        let legacyPins = try container.decodeIfPresent([String: SavedViewPinOrder].self, forKey: .pinOrderByView) ?? [:]
        let legacyAnchors = try container.decodeIfPresent([String: SavedViewRowRef].self, forKey: .scrollAnchorByView) ?? [:]
        selectionByProfile = surfaces.isEmpty ? [:] : [Self.defaultProfileID: surfaces]
        filterByProfile = legacyFilters.isEmpty ? [:] : [Self.defaultProfileID: legacyFilters]
        pinOrderByProfile = legacyPins.isEmpty ? [:] : [Self.defaultProfileID: legacyPins]
        scrollAnchorByProfile = legacyAnchors.isEmpty ? [:] : [Self.defaultProfileID: legacyAnchors]
        collapsedAllSectionsByProfile = [:]
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(version, forKey: .version)
        try container.encode(
            selectionByProfile.mapValues { bySurface in
                Dictionary(uniqueKeysWithValues: bySurface.map { ($0.key.rawValue, $0.value) })
            },
            forKey: .selectionByProfile
        )
        try container.encode(filterByProfile, forKey: .filterByProfile)
        try container.encode(pinOrderByProfile, forKey: .pinOrderByProfile)
        try container.encode(scrollAnchorByProfile, forKey: .scrollAnchorByProfile)
        try container.encode(collapsedAllSectionsByProfile, forKey: .collapsedAllSectionsByProfile)
    }
}
