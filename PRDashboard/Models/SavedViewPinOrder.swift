import Foundation

// MARK: - Saved Views E · pinned row order
//
// The app's existing pins are a `Set<String>` in `PRManager`: they answer "is this pinned" and
// nothing else. A surface that lists pinned rows first needs an order, and an order that lives in a
// set cannot exist. That is the only reason this type exists.
//
// Two rules:
//
// * **An order never invents rows.** `ordered(_:)` places the stored refs that are present in this
//   round's rows; refs that are not present are returned separately, still in their stored order,
//   rather than being silently dropped. A pin whose PR stopped matching the view is a fact the
//   surface may want to show, and dropping it would quietly un-pin the PR the next time the order is
//   written back.
// * **No clock, no preferences.** Everything comes from the stored order and the given rows.
//
// This round deliberately does not fold the legacy app-wide `Set<String>` in: pins become ordered per
// view, and a migration would have to invent an order nobody chose. Views start with no pins and the
// old set is left untouched.

struct SavedViewPinOrder: Equatable, Sendable, Codable {
    /// Pinned refs in the user's order. Never contains a duplicate.
    private(set) var pinned: [SavedViewRowRef]

    init(pinned: [SavedViewRowRef] = []) {
        self.pinned = Self.deduplicated(pinned)
    }

    var isEmpty: Bool { pinned.isEmpty }
    var count: Int { pinned.count }

    func contains(_ ref: SavedViewRowRef) -> Bool {
        pinned.contains(ref)
    }

    func index(of ref: SavedViewRowRef) -> Int? {
        pinned.firstIndex(of: ref)
    }

    /// Adds a ref. Already-pinned is a no-op rather than a move: the user's earlier placement wins.
    mutating func pin(_ ref: SavedViewRowRef, at position: Int? = nil) {
        guard !pinned.contains(ref) else { return }
        let clamped = min(max(position ?? pinned.count, 0), pinned.count)
        pinned.insert(ref, at: clamped)
    }

    mutating func unpin(_ ref: SavedViewRowRef) {
        pinned.removeAll { $0 == ref }
    }

    /// Moves a pinned ref to `position`, clamped into range. A ref that is not pinned stays out: this
    /// is a reorder, not an insert.
    mutating func move(_ ref: SavedViewRowRef, to position: Int) {
        guard let current = pinned.firstIndex(of: ref) else { return }
        var remaining = pinned
        remaining.remove(at: current)
        let clamped = min(max(position, 0), remaining.count)
        remaining.insert(ref, at: clamped)
        pinned = remaining
    }

    /// Drops refs the caller knows are gone for good (the PR left the repository, or the user
    /// removed it). Called explicitly, never derived from one round's rows.
    mutating func prune(keeping refs: Set<SavedViewRowRef>) {
        pinned.removeAll { !refs.contains($0) }
    }

    /// Display order: pinned refs in stored order first, then the rest in the order given.
    ///
    /// `absent` lists pinned refs that were not offered this round, in stored order, so the surface
    /// can say "1 pinned PR is not in this view right now" instead of the pin appearing to vanish.
    func ordered(_ refs: [SavedViewRowRef]) -> SavedViewPinnedArrangement {
        let present = Set(refs)
        var seen = Set<SavedViewRowRef>()
        var pinnedPresent: [SavedViewRowRef] = []
        for ref in pinned where present.contains(ref) {
            guard seen.insert(ref).inserted else { continue }
            pinnedPresent.append(ref)
        }
        var pinnedAbsent: [SavedViewRowRef] = []
        for ref in pinned where !present.contains(ref) {
            guard seen.insert(ref).inserted else { continue }
            pinnedAbsent.append(ref)
        }
        var rest: [SavedViewRowRef] = []
        for ref in refs where !seen.contains(ref) {
            guard seen.insert(ref).inserted else { continue }
            rest.append(ref)
        }
        return SavedViewPinnedArrangement(pinned: pinnedPresent, unpinned: rest, absentPinned: pinnedAbsent)
    }

    private static func deduplicated(_ refs: [SavedViewRowRef]) -> [SavedViewRowRef] {
        var seen = Set<SavedViewRowRef>()
        return refs.filter { seen.insert($0).inserted }
    }
}

/// The three lists a surface needs, derived in one pass so they cannot disagree.
struct SavedViewPinnedArrangement: Equatable, Sendable {
    let pinned: [SavedViewRowRef]
    /// Everything else, in the order it was given.
    let unpinned: [SavedViewRowRef]
    /// Pinned refs this round's rows do not contain.
    let absentPinned: [SavedViewRowRef]

    var allRows: [SavedViewRowRef] { pinned + unpinned }
}
