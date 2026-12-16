import Foundation

// MARK: - All overview · the projection the two surfaces draw
//
// `All` used to be one hard-coded list. This type answers what its sections are now, from the
// profile that is active and the views that profile pinned into the bar — and answers it the same
// way the bar does, by reading `PinnedSlots` rather than re-deriving "pinned" from the definitions.
// Two surfaces (the menu bar panel and the Workspace) and two readers (the box and its total) must
// not each decide what a section is; they read one value.
//
// What this file refuses to do, each because the alternative is a lie a person cannot see:
//
// * **No clock and no I/O.** A projection is a pure function of the pass the caller already holds,
//   so `All` adds no GitHub request and two surfaces cannot disagree about the same round.
// * **Unknown is not zero.** A view this round could not evaluate keeps a nil count and its own
//   phase; the total over sections is then nil too, rather than a smaller number that looks
//   complete.
// * **A section is the view.** Rows come from the same `SavedViewRowsAdapter` output that drawing
//   the view on its own would produce, filters included, so a section cannot show something the
//   view's tab does not.
// * **A pull request is counted once.** Sections overlap freely — the same PR may be in My PRs and
//   in a milestone — and the total is a set union over the identity the rest of the app counts by.

/// Where one section of the overview comes from.
enum AllSectionSource: Equatable, Sendable {
    /// The personal profile's own authored list, drawn first even though it owns no bar slot.
    case myPRs
    /// A view pinned into slot 2, 3 or 4. `slot` is the bar position, which is what makes the
    /// section order the same order the bar shows.
    case pinned(slot: Int, viewID: String)
    /// A slot that names a view this build cannot resolve. Kept as its own section so a
    /// configuration a newer build wrote is visible rather than silently skipped.
    case unresolved(slot: Int, viewID: String)
}

struct AllSection: Equatable, Sendable, Identifiable {
    /// Stable across renders and slot moves and unique across sections: always the underlying
    /// view identity, never a fixed label. A user's own view may legitimately be called `my-prs`,
    /// so the Personal first section uses the authored view's id rather than inventing a key the
    /// shared list would collide with.
    let id: String
    /// The view this section renders. The UI's collapse key is `profileID + viewID` — deliberately
    /// not including `id`, so dragging a view to another slot keeps it folded or open as the person
    /// left it.
    let viewID: String
    let source: AllSectionSource
    /// The bar position, nil for the personal profile's `My PRs` and for an unresolved slot.
    let slot: Int?
    let title: String
    let icon: String?
    /// The same phase the view's own tab would draw: `membershipUnknown` is "we could not say",
    /// `incomplete` still has rows. Reused rather than re-modelled so the two surfaces cannot
    /// drift about what "unknown" means.
    let phase: SavedViewPhase
    /// `total` is nil whenever the phase makes the count unknowable. Never a fabricated zero.
    let count: SavedViewCount
    /// The rows the view's own tab shows, in that tab's order (its pinned rows first).
    let rows: [SavedViewRow]
    /// The already-built nested data for the Milestones parent, when this is that one aggregate.
    /// It is filtered with this view's shared filter and pin order before rows or counts are read.
    let milestones: MilestoneViewData?

    /// The milestone aggregate draws as one parent section with its own second-level headings, so
    /// the surface needs to recognise it without comparing against a list it keeps itself.
    var isMilestoneAggregate: Bool { viewID == BuiltinViews.milestonesID }

    /// True when the rows mean something: empty rows here are "nothing in this view", not "the
    /// question was not answered".
    var rowsAreMeaningful: Bool { phase.rowsAreMeaningful }

    /// This section's contribution to the total: the identity of every row it actually draws.
    var identities: Set<PullRequestIdentity> {
        guard rowsAreMeaningful || (isMilestoneAggregate && milestones != nil) else { return [] }
        return rows.reduce(into: Set<PullRequestIdentity>()) { partial, row in
            partial.insert(PullRequestIdentity(repository: row.ref.repository, number: row.ref.number))
        }
    }

    var preventsACompleteTotal: Bool {
        switch phase {
        case .ready:
            return milestones?.groupingMayBeIncomplete == true
        case .incomplete:
            return true
        case .membershipUnknown:
            return isMilestoneAggregate && milestones != nil
        case .notYetEvaluated, .loading, .failed:
            return false
        }
    }

    var makesTheTotalUnknown: Bool {
        switch phase {
        case .notYetEvaluated, .loading, .failed:
            return true
        case .membershipUnknown:
            return !(isMilestoneAggregate && milestones != nil)
        case .ready, .incomplete:
            return false
        }
    }
}

/// Only-`All` state: the profile pinned nothing beyond the fixed first slot.
enum AllSetupState: Equatable, Sendable {
    /// At least one view is pinned, so the overview has real sections to draw.
    case configured
    /// Personal profile with nothing pinned: `My PRs` still draws, with lightweight guidance.
    case singleSlotPersonal
    /// Team profile with nothing pinned: there is no fixed section to draw, only guidance.
    case singleSlotTeam
}

enum AllOverviewTotal: Equatable, Sendable {
    /// Every included section has a complete, evaluated answer.
    case complete(Int)
    /// Some sections are incomplete, but the rows they did read remain useful and are counted.
    case incomplete(partial: Int)
    /// At least one included section has no meaningful membership answer.
    case unknown
}

struct AllOverview: Equatable, Sendable {
    let profileID: String
    let profileKind: ProfileKind
    /// In the order the overview draws them.
    let sections: [AllSection]
    /// The bar's de-duplicated union count and its completeness. Partial rows remain useful, but the
    /// `.incomplete` tag prevents the bar from presenting that partial count as a final answer.
    let total: AllOverviewTotal
    let setup: AllSetupState

    var isEmpty: Bool { sections.isEmpty }
    var totalCount: Int? {
        switch total {
        case .complete(let count): return count
        case .incomplete, .unknown: return nil
        }
    }

    /// The section a collapse key names, or nil when this profile does not draw it any more.
    func section(viewID: String) -> AllSection? {
        sections.first { $0.viewID == viewID }
    }
}

/// Everything the projection is allowed to read. Assembled by the caller from the pass it already
/// holds; nothing here is fetched.
struct AllOverviewInput: Equatable, Sendable {
    let profileID: String
    let profileKind: ProfileKind
    /// The profile's catalog, as stored. Order is the list order; pinning is the `pinned` flag.
    let views: [SavedViewDefinition]
    /// One pass, one entry per view this round evaluated.
    let evaluations: [String: SavedViewEvaluation]
    /// What the surface knows about each view's request, from the same state the tabs read.
    let loads: [String: SavedViewLoadState]
    /// The view's filter, from shared state: a section must narrow exactly as its tab does.
    let filters: [String: SavedViewQuickFilter]
    /// The view's stored pin order, for the rows drawn inside a section.
    let pinOrders: [String: SavedViewPinOrder]
    /// The same-round nested data for the aggregate `builtin-milestones` view.
    let milestones: MilestoneViewData?

    init(
        profileID: String,
        profileKind: ProfileKind,
        views: [SavedViewDefinition],
        evaluations: [String: SavedViewEvaluation] = [:],
        loads: [String: SavedViewLoadState] = [:],
        filters: [String: SavedViewQuickFilter] = [:],
        pinOrders: [String: SavedViewPinOrder] = [:],
        milestones: MilestoneViewData? = nil
    ) {
        self.profileID = profileID
        self.profileKind = profileKind
        self.views = views
        self.evaluations = evaluations
        self.loads = loads
        self.filters = filters
        self.pinOrders = pinOrders
        self.milestones = milestones
    }
}

enum AllOverviewProjection {

    /// The overview for one profile, from one pass.
    static func project(_ input: AllOverviewInput) -> AllOverview {
        let byID = Dictionary(input.views.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let slots = PinnedSlotsAdapter.slots(from: input.views)
        let pinned = slots.occupants.dropFirst().enumerated().compactMap { offset, occupant -> (slot: Int, occupant: PinnedSlots.Occupant)? in
            // Slot numbers are the bar's own: the first slot is the fixed `All` and is never a section.
            (slot: offset + 2, occupant: occupant)
        }
        let pinnedViewIDs = Set(pinned.compactMap { entry -> String? in
            if case .view(let id) = entry.occupant { return id }
            return nil
        })

        var sections: [AllSection] = []
        // Personal draws its authored list first. Team does not: a team profile's overview is the
        // views the person chose, and `My PRs` appears only when it was pinned like any other view.
        // Pinning `My PRs` itself does not move it out of first place — it only removes the copy
        // the slot would otherwise add later in the bar's order.
        let drawsMyPRs = input.profileKind == .personal
        if drawsMyPRs, let authored = byID[BuiltinViews.authoredID] {
            let authoredSection = section(
                for: authored,
                id: authored.id,
                source: .myPRs,
                slot: nil,
                input: input
            )
            if !isKnownEmpty(authoredSection) {
                sections.append(authoredSection)
            }
        }

        for entry in pinned {
            switch entry.occupant {
            case .empty, .fixed:
                continue
            case .view(let id):
                if drawsMyPRs, id == BuiltinViews.authoredID { continue }
                guard let definition = byID[id] else { continue }
                let pinnedSection = section(
                    for: definition,
                    id: id,
                    source: .pinned(slot: entry.slot, viewID: id),
                    slot: entry.slot,
                    input: input
                )
                // A pinned view the round answered with zero rows is hidden like the fixed first
                // section. Milestones is the exception while its grouping is partial: "none found
                // yet" there is a statement about what was gathered, not about the person's work.
                if isKnownEmpty(pinnedSection),
                   pinnedSection.milestones?.groupingMayBeIncomplete != true {
                    continue
                }
                sections.append(pinnedSection)
            case .unknown(let id):
                // A slot naming a view this build cannot resolve. Its own section, unknown phase:
                // the person's arrangement is visible and nothing is claimed about its contents.
                sections.append(AllSection(
                    id: id,
                    viewID: id,
                    source: .unresolved(slot: entry.slot, viewID: id),
                    slot: entry.slot,
                    title: id,
                    icon: nil,
                    phase: .membershipUnknown,
                    count: SavedViewCount(total: nil, blocked: nil),
                    rows: [],
                    milestones: nil
                ))
            }
        }

        let total: AllOverviewTotal
        let identities = sections.reduce(into: Set<PullRequestIdentity>()) { partial, section in
            partial.formUnion(section.identities)
        }
        if sections.contains(where: \.makesTheTotalUnknown) {
            total = .unknown
        } else if sections.contains(where: \.preventsACompleteTotal) {
            total = .incomplete(partial: identities.count)
        } else {
            total = .complete(identities.count)
        }

        let setup: AllSetupState
        if !pinnedViewIDs.isEmpty {
            setup = .configured
        } else {
            setup = input.profileKind == .team ? .singleSlotTeam : .singleSlotPersonal
        }

        return AllOverview(
            profileID: input.profileID,
            profileKind: input.profileKind,
            sections: sections,
            total: total,
            setup: setup
        )
    }

    /// One section, rendered through the adapter the view's own tab uses.
    private static func section(
        for definition: SavedViewDefinition,
        id: String,
        source: AllSectionSource,
        slot: Int?,
        input: AllOverviewInput
    ) -> AllSection {
        let rendered = rendered(for: definition, input: input)
        let isMilestones = definition.id == BuiltinViews.milestonesID
        let milestoneData = isMilestones
            ? input.milestones?.filtered(
                by: input.filters[definition.id] ?? SavedViewQuickFilter(),
                pinOrder: input.pinOrders[definition.id] ?? SavedViewPinOrder()
            )
            : nil
        let phase: SavedViewPhase
        let rows: [SavedViewRow]
        let count: SavedViewCount
        if isMilestones, let milestoneData,
           rendered.phase.rowsAreMeaningful || rendered.phase == .membershipUnknown {
            let groupedRows = milestoneData.sections.flatMap(\.rows).map(\.savedViewRow)
            rows = groupedRows
            if rendered.phase == .membershipUnknown {
                phase = rendered.phase
                count = rendered.count
            } else {
                phase = rendered.phase
                count = SavedViewCount(
                    total: groupedRows.count,
                    blocked: groupedRows.filter(\.hasBlockingBlocker).count
                )
            }
        } else if isMilestones, rendered.phase.rowsAreMeaningful {
            if milestoneData == nil {
                phase = .membershipUnknown
                rows = []
                count = SavedViewCount(total: nil, blocked: nil)
            } else {
                phase = rendered.phase
                rows = rendered.allRows
                count = rendered.count
            }
        } else {
            phase = rendered.phase
            rows = rendered.phase.rowsAreMeaningful ? rendered.allRows : []
            count = rendered.count
        }
        return AllSection(
            id: id,
            viewID: definition.id,
            source: source,
            slot: slot,
            title: definition.name,
            icon: definition.icon,
            phase: phase,
            count: count,
            rows: rows,
            milestones: milestoneData
        )
    }

    /// The same rendered view the tab draws: one adapter, one filter, one pin order.
    private static func rendered(
        for definition: SavedViewDefinition,
        input: AllOverviewInput
    ) -> SavedViewRenderedView {
        guard let evaluation = input.evaluations[definition.id] else {
            // No evaluation for this view at all: the surface's own load state is the only honest
            // answer, and "not evaluated yet" is its own phase rather than an empty section. The
            // phase rules mirror `SavedViewRowsAdapter.phase(for:load:)`'s first half, which is the
            // only part decidable without an evaluation.
            let phase: SavedViewPhase
            switch input.loads[definition.id] ?? .notYetRequested {
            case .notYetRequested: phase = .notYetEvaluated
            case .loading: phase = .loading
            case .failed(let reason): phase = .failed(reason)
            case .received: phase = .membershipUnknown
            }
            return SavedViewRenderedView(
                viewID: definition.id,
                name: definition.name,
                kind: definition.kind.rawValue,
                scope: definition.scope.rawValue,
                isPinned: definition.display.pinned,
                lastSyncedAt: nil,
                phase: phase,
                count: SavedViewCount(total: nil, blocked: nil),
                unavailableSources: [],
                progress: nil,
                pinnedRows: [],
                rows: [],
                absentPinned: [],
                filter: input.filters[definition.id] ?? SavedViewQuickFilter()
            )
        }
        return SavedViewRowsAdapter.rendered(
            evaluation,
            load: input.loads[definition.id] ?? .received,
            filter: input.filters[definition.id] ?? SavedViewQuickFilter(),
            pinOrder: input.pinOrders[definition.id] ?? SavedViewPinOrder()
        )
    }

    /// "This profile has none" as opposed to "we could not say". Only a known, fully-read zero
    /// hides a section; an unanswered question keeps it, showing its unknown phase.
    private static func isKnownEmpty(_ section: AllSection) -> Bool {
        guard section.phase == .ready else { return false }
        return section.count.total == 0
    }
}
