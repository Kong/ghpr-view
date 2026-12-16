import Foundation

/// One cell of the menu bar's single row, in the form the renderer needs.
///
/// The rail draws what this says and decides nothing. Slot membership comes from
/// `PinnedSlots`, numbers and sub-filters from `SlotReading`, names from the caller — so the
/// menu bar and Settings' preview can show the same row from the same value instead of each
/// keeping its own copy of the order.
struct SavedViewsRailItem: Identifiable, Equatable {
    enum Kind: Equatable {
        /// The fixed first cell: the whole list behind it, and no sub-filter to click.
        case all
        /// A pinned view.
        case view
        /// A pinned view this build cannot resolve. It keeps its place — drawing it as an empty
        /// slot would invite a drag that silently replaces a choice the user still has.
        case unresolvable
        /// Preview only: a slot waiting for a view to be dragged in.
        case empty
    }

    let id: String
    let kind: Kind
    let title: String
    /// `nil` means "no number to show": the round did not answer, or the slot has no reading.
    /// Zero is a real answer and is shown as `0`.
    let count: Int?
    /// The digit as it is drawn, through the one shared 99+ formatter; `nil` exactly when
    /// `count` is `nil`, so a renderer cannot draw a number without a count.
    let countText: String?
    /// The glyph drawn inside the number's pill, in front of the digits.
    ///
    /// `nil` means no glyph. The fixed whole-list cell counts everything behind it, so a symbol
    /// there would claim a meaning it does not have — and the owner asked for exactly that.
    let badgeSymbol: String?
    /// Whether clicking the number does anything. A cell with no filter, or with no number,
    /// must not offer a hit area that quietly does nothing.
    let hasSubFilter: Bool
    let isSubFilterOn: Bool

    var isSelectable: Bool { kind != .empty }
    var canReceiveDrop: Bool { kind == .empty || kind == .view }
}

enum SavedViewsRail {
    /// Which glyph a number carries. One table, asked by every renderer, so the menu bar and
    /// Settings' preview cannot disagree about what a number means.
    ///
    /// Built-ins are named by id: it is the only stable handle here. A title can be localised and a
    /// custom view may be called anything, so neither can select a symbol. Anything not built in is
    /// a view the user made, and those share one glyph rather than inventing one per kind — a
    /// symbol that guessed would be a claim about a view the app did not design.
    static func badgeSymbol(for viewID: String) -> String? {
        switch viewID {
        case PinnedSlots.allID: return nil
        // The native pair from the panel's category badges: unread is a speech bubble, attention
        // is a checklist (`PRPanelView.swift:496`).
        case BuiltinViews.authoredID: return "bubble.left.fill"
        // The review tab's own glyph, from the panel's category badges (PR #28,
        // `PRPanelView.swift:496`): the badge says "checklist" for attention, not the tab's `eye`.
        case BuiltinViews.reviewRequestedID: return "checklist"
        case BuiltinViews.mentionsID: return "at"
        case BuiltinViews.blockedID: return "exclamationmark.octagon.fill"
        case BuiltinViews.readyID: return "checkmark.circle.fill"
        case BuiltinViews.ciFailingID: return "xmark.circle.fill"
        case BuiltinViews.unassignedID: return "person.badge.clock"
        case BuiltinViews.draftsID: return "clock.fill"
        // A milestone's own glyph: the flag marks a dated target, which is what the section header
        // counts down to, and it is not the `All` list's or any rule-derived view's symbol.
        case BuiltinViews.milestonesID: return "flag.fill"
        default: return "exclamationmark.triangle.fill"
        }
    }

    /// The cells to draw, in slot order.
    ///
    /// - Parameters:
    ///   - slots: the one row's state; both the menu bar and Settings' preview read it.
    ///   - isPreview: Settings' preview keeps the empty slots and shows them as drop targets. The
    ///     real bar omits them, because a cell that cannot be clicked or dropped on is just a hole.
    ///   - title: the display name for a view id. The caller resolves built-ins and user views;
    ///     an unresolvable id falls back to the id itself rather than to an empty cell.
    ///   - reading: this round's reading for a view id, `nil` when the round has none.
    ///   - isSubFilterOn: whether this cell's number filter is active.
    static func items(
        slots: PinnedSlots,
        isPreview: Bool,
        title: (String) -> String,
        reading: (String) -> SlotReading?,
        isSubFilterOn: (String) -> Bool
    ) -> [SavedViewsRailItem] {
        var items: [SavedViewsRailItem] = []
        for (index, occupant) in slots.occupants.enumerated() {
            switch occupant {
            case .fixed(let viewID):
                // The fixed cell is a slot, not a definition: no reading is asked for and no
                // sub-filter is offered, whatever a reading for that id would have said.
                let fixedReading = reading(viewID)
                items.append(SavedViewsRailItem(
                    id: viewID,
                    kind: .all,
                    title: title(viewID),
                    count: fixedReading?.count,
                    countText: fixedReading?.count.map {
                        // A partial union must not wear the same digits as a complete one; the
                        // trailing plus is the bar's word for "at least this many". Past the
                        // shared 99+ cap there is no room for a second plus, and the summary line
                        // below the bar still says the number is partial.
                        let text = badgeCountText($0)
                        return fixedReading?.coverage == .incomplete && !text.hasSuffix("+")
                            ? "\(text)+"
                            : text
                    },
                    badgeSymbol: Self.badgeSymbol(for: viewID),
                    hasSubFilter: false,
                    isSubFilterOn: false
                ))

            case .view(let viewID):
                let cellReading = reading(viewID)
                items.append(SavedViewsRailItem(
                    id: viewID,
                    kind: .view,
                    title: title(viewID),
                    count: cellReading?.count,
                    countText: cellReading?.count.map(badgeCountText),
                    badgeSymbol: Self.badgeSymbol(for: viewID),
                    // A reading that did not answer carries no number, so there is nothing for a
                    // click to filter: `hasSubFilter` follows the number rather than the rule.
                    hasSubFilter: cellReading?.hasSubFilter == true && cellReading?.count != nil,
                    isSubFilterOn: cellReading?.hasSubFilter == true
                        && cellReading?.count != nil
                        && isSubFilterOn(viewID)
                ))

            case .unknown(let viewID):
                items.append(SavedViewsRailItem(
                    id: viewID,
                    kind: .unresolvable,
                    title: title(viewID),
                    count: nil,
                    countText: nil,
                    badgeSymbol: nil,
                    hasSubFilter: false,
                    isSubFilterOn: false
                ))

            case .empty:
                guard isPreview else { continue }
                items.append(SavedViewsRailItem(
                    id: "empty:\(index)",
                    kind: .empty,
                    title: "",
                    count: nil,
                    countText: nil,
                    badgeSymbol: nil,
                    hasSubFilter: false,
                    isSubFilterOn: false
                ))
            }
        }
        return items
    }

    /// Where a drag started. The payload carries it, so a drop never has to remember state from an
    /// earlier gesture: a boolean that outlives its drag turns a reorder into an insert, and an
    /// insert into a lost view.
    enum DragOrigin: String {
        case bar
        case pool
        /// A template from the palette. It is not a view yet, so it takes no slot until it is saved.
        case template
    }

    /// Reads and writes the text a drag carries: `<origin>:<id>`. A bare id is still accepted, so a
    /// payload from a source that predates the prefix reads as "origin unknown" rather than being
    /// thrown away — and "unknown" must not be treated as "new".
    enum DragPayload {
        static func encode(_ id: String, from origin: DragOrigin) -> String {
            origin.rawValue + ":" + id
        }

        static func split(_ payload: String) -> (origin: DragOrigin?, id: String) {
            for origin in [DragOrigin.bar, .pool, .template] where payload.hasPrefix(origin.rawValue + ":") {
                return (origin, String(payload.dropFirst(origin.rawValue.count + 1)))
            }
            return (nil, payload)
        }
    }
}
