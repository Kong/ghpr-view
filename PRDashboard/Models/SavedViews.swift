import Foundation

// MARK: - Enumerations

enum SavedViewKind: String, Codable, CaseIterable, Sendable {
    case builtin
    case search
    case milestone
}

enum SavedViewScope: String, Codable, Sendable {
    case personal
    case teamImported = "team_imported"
}

enum ViewGroupBy: String, Codable, CaseIterable, Sendable {
    case none
    case repo
    case blocker
    case stage
    case author

    static let `default`: ViewGroupBy = .blocker
}

enum ViewSortBy: String, Codable, CaseIterable, Sendable {
    case updatedDesc = "updated_desc"
    case createdAsc = "created_asc"
    case blockerSeverity = "blocker_severity"
    case ciStatus = "ci_status"

    static let `default`: ViewSortBy = .blockerSeverity
}

enum ViewQuickFilter: String, Codable, CaseIterable, Sendable {
    case ciFailed = "ci_failed"
    case conflict
    case unresolvedThreads = "unresolved_threads"
    case noReview = "no_review"
    case ready
    case draft
}

enum ViewRefreshMode: String, Codable, CaseIterable, Sendable {
    case onDemand = "on_demand"
    case background
    case manual

    static let `default`: ViewRefreshMode = .onDemand
}

enum ViewNotificationMode: String, Codable, CaseIterable, Sendable {
    case off
    case badgeOnly = "badge_only"
    case digest

    static let `default`: ViewNotificationMode = .off
}

enum ViewNotificationTrigger: String, Codable, CaseIterable, Sendable {
    case needsMyReview = "needs_my_review"
    case ciFailed = "ci_failed"
    case mergeConflict = "merge_conflict"
    case newBlockerInMilestone = "new_blocker_in_milestone"
    case unassignedStale = "unassigned_stale"
}

enum BadgeCountMode: String, Codable, CaseIterable, Sendable {
    case allOpen = "all_open"
    case actionRequired = "action_required"
    case blockedOnly = "blocked_only"

    static let `default`: BadgeCountMode = .actionRequired
}

// MARK: - View definition

struct MilestoneBinding: Equatable, Codable, Sendable {
    var repo: String
    var title: String
    var number: Int?
    var includeMerged: Bool
    var additionalQuery: String?

    init(repo: String, title: String, number: Int? = nil, includeMerged: Bool = true, additionalQuery: String? = nil) {
        self.repo = repo
        self.title = title
        self.number = number
        self.includeMerged = includeMerged
        self.additionalQuery = additionalQuery
    }
}

struct SavedViewSource: Equatable, Codable, Sendable {
    var query: String?
    var milestone: MilestoneBinding?

    init(query: String? = nil, milestone: MilestoneBinding? = nil) {
        self.query = query
        self.milestone = milestone
    }
}

/// A team preset's explicit scope for the rule-derived Unassigned and Blocked built-ins.
///
/// Only the selected org/team identity is stored on each view. The roster remains profile data and
/// is resolved from the current profile at evaluation time, so syncing members cannot leave a stale
/// copy of logins in the view catalog.
struct SavedViewTeamScope: Equatable, Codable, Sendable {
    var org: String
    var teamSlug: String

    init(org: String, teamSlug: String) {
        self.org = org
        self.teamSlug = teamSlug
    }
}

struct ViewDisplay: Equatable, Codable, Sendable {
    /// `pinToMenuBar` in JSON (the field name the design document and #19 use).
    var pinned: Bool
    var groupBy: ViewGroupBy
    var sortBy: ViewSortBy
    var defaultQuickFilters: [ViewQuickFilter]

    init(
        pinned: Bool = false,
        groupBy: ViewGroupBy = .default,
        sortBy: ViewSortBy = .default,
        defaultQuickFilters: [ViewQuickFilter] = []
    ) {
        self.pinned = pinned
        self.groupBy = groupBy
        self.sortBy = sortBy
        self.defaultQuickFilters = defaultQuickFilters
    }

    enum CodingKeys: String, CodingKey {
        case pinned = "pinToMenuBar"
        case groupBy, sortBy, defaultQuickFilters
    }
}

struct ViewRefreshPolicy: Equatable, Codable, Sendable {
    static let minimumIntervalSeconds = 120
    static let maxItemsRange = 10...200

    var mode: ViewRefreshMode
    var intervalSeconds: Int
    var maxItems: Int

    init(mode: ViewRefreshMode = .default, intervalSeconds: Int = 300, maxItems: Int = 50) {
        self.mode = mode
        self.intervalSeconds = intervalSeconds
        self.maxItems = maxItems
    }
}

struct ViewNotificationSettings: Equatable, Codable, Sendable {
    var mode: ViewNotificationMode
    var triggers: [ViewNotificationTrigger]

    init(mode: ViewNotificationMode = .default, triggers: [ViewNotificationTrigger] = []) {
        self.mode = mode
        self.triggers = triggers
    }
}

struct SavedViewDefinition: Equatable, Codable, Sendable {
    static let idPattern = "^[a-z0-9][a-z0-9-_]{1,63}$"
    static let nameLengthRange = 1...48

    var id: String
    var name: String
    var icon: String?
    var kind: SavedViewKind
    var scope: SavedViewScope
    var source: SavedViewSource
    var blockerRules: ViewBlockerRules
    var display: ViewDisplay
    var refreshPolicy: ViewRefreshPolicy
    var notifications: ViewNotificationSettings
    var isHidden: Bool
    /// Present only when a team preset explicitly selected the current profile's team scope.
    /// Missing from older files means the built-in keeps its prior unscoped behaviour.
    var teamScope: SavedViewTeamScope?

    init(
        id: String,
        name: String,
        icon: String? = nil,
        kind: SavedViewKind,
        scope: SavedViewScope = .personal,
        source: SavedViewSource = SavedViewSource(),
        blockerRules: ViewBlockerRules = ViewBlockerRules(),
        display: ViewDisplay = ViewDisplay(),
        refreshPolicy: ViewRefreshPolicy = ViewRefreshPolicy(),
        notifications: ViewNotificationSettings = ViewNotificationSettings(),
        isHidden: Bool = false,
        teamScope: SavedViewTeamScope? = nil
    ) {
        self.id = id
        self.name = name
        self.icon = icon
        self.kind = kind
        self.scope = scope
        self.source = source
        self.blockerRules = blockerRules
        self.display = display
        self.refreshPolicy = refreshPolicy
        self.notifications = notifications
        self.isHidden = isHidden
        self.teamScope = teamScope
    }

    var isBuiltin: Bool { kind == .builtin }

    /// Set for built-in views; the UI should render this key instead of `name`.
    var titleKey: String? { BuiltinViews.titleKey(for: id) }

    /// Engine input for this view. The only place where optional overrides become a
    /// concrete `BlockerRules`, so #17's engine never learns about the config layer.
    ///
    /// Callers that know the profile pass its `defaultBlockerRules`; the no-argument form keeps the
    /// product defaults for code that has no profile in hand (and for the config layer's own tests).
    func resolvedRules(defaults: BlockerRules = BlockerRules()) -> BlockerRules {
        blockerRules.resolved(defaults: defaults)
    }

    var isValidIdentifier: Bool {
        id.range(of: Self.idPattern, options: .regularExpression) != nil
    }
}

// MARK: - Document

struct BadgePolicy: Equatable, Codable, Sendable {
    var includeViewIds: [String]
    var countMode: BadgeCountMode

    init(includeViewIds: [String] = [], countMode: BadgeCountMode = .default) {
        self.includeViewIds = includeViewIds
        self.countMode = countMode
    }
}

struct SavedViewsDocument: Equatable, Codable, Sendable {
    static let currentVersion = 1

    var version: Int
    /// `nil` keeps today's inbox badge behaviour (no view aggregation). An explicit
    /// policy with an empty `includeViewIds` turns aggregation off on purpose.
    var badgePolicy: BadgePolicy?
    var views: [SavedViewDefinition]

    init(version: Int = SavedViewsDocument.currentVersion, badgePolicy: BadgePolicy? = nil, views: [SavedViewDefinition] = []) {
        self.version = version
        self.badgePolicy = badgePolicy
        self.views = views
    }

    var isAggregatingBadge: Bool { (badgePolicy?.includeViewIds.isEmpty == false) }

    func view(id: String) -> SavedViewDefinition? { views.first { $0.id == id } }

}

// MARK: - Menu bar slots

/// The one row of the menu bar: `All` in the first slot, at most three pinned views after it.
///
/// Settings' preview and the menu bar both render this value, so neither keeps its own copy of the
/// pinned order. Every transform returns a new value and leaves its input alone: a drag can preview
/// the result live, and Cancel is simply "do not keep it".
struct PinnedSlots: Equatable {
    /// What sits in a slot. `unknown` is deliberately not `empty`: it means the configuration names a
    /// view this build cannot resolve, and drawing it as an empty slot would invite a drag to
    /// silently replace a choice the user still has.
    enum Occupant: Equatable {
        case fixed(String)
        case view(String)
        case unknown(String)
        case empty
    }

    static let slotCount = 4
    static let pinnedCapacity = 3
    /// The first slot's identity. It is a slot rather than a definition: the whole list is behind it,
    /// so there is no view to edit, hide or delete.
    static let allID = "builtin-all"

    let occupants: [Occupant]

    /// Normalises a configuration: drops repeats and the fixed view, keeps the first
    /// `pinnedCapacity` views, and pads with empty slots.
    ///
    /// A configuration that pinned more than three (an older file, an import) keeps only the first
    /// three in the bar. The rest are not deleted here — dropping a view is the list's business, not
    /// a slot's — they simply stop being pinned.
    init(pinning viewIDs: [String], fixed fixedID: String, resolving isResolvable: (String) -> Bool) {
        var seen: Set<String> = [fixedID]
        var slots: [Occupant] = [.fixed(fixedID)]
        for id in viewIDs {
            guard slots.count < Self.slotCount, seen.insert(id).inserted else { continue }
            slots.append(isResolvable(id) ? .view(id) : .unknown(id))
        }
        while slots.count < Self.slotCount { slots.append(.empty) }
        occupants = slots
    }

    /// The slot a view occupies, or nil when it is not in the bar.
    func slot(of viewID: String) -> Int? {
        occupants.firstIndex { occupant in
            switch occupant {
            case .view(let id), .unknown(let id), .fixed(let id): return id == viewID
            case .empty: return false
            }
        }
    }

    /// The pinned identities in bar order, for whoever needs the list rather than the slots.
    func pinnedViewIDs() -> [String] {
        occupants.compactMap { occupant in
            switch occupant {
            case .view(let id), .unknown(let id): return id
            case .fixed, .empty: return nil
            }
        }
    }

    /// Puts a view in a slot. The first slot belongs to the fixed view and cannot be taken, and a view
    /// that is already in the bar moves rather than appearing twice.
    func pin(_ viewID: String, at slot: Int) -> PinnedSlots {
        guard slot > 0, slot < Self.slotCount else { return self }
        var next = occupants
        // A view that is already pinned moves to the new slot instead of appearing twice.
        if let existing = self.slot(of: viewID), existing > 0 { next[existing] = .empty }
        next[slot] = .view(viewID)
        return PinnedSlots(packing: next)
    }

    /// Empties a slot. The fixed slot stays where it is.
    func unpin(at slot: Int) -> PinnedSlots {
        guard slot > 0, slot < Self.slotCount else { return self }
        var next = occupants
        next[slot] = .empty
        return PinnedSlots(packing: next)
    }

    /// Swaps two slots. The fixed slot is not movable, and swapping with an empty slot is a move.
    func move(from: Int, to: Int) -> PinnedSlots {
        guard from > 0, to > 0, from < Self.slotCount, to < Self.slotCount, from != to else { return self }
        var next = occupants
        next.swapAt(from, to)
        return PinnedSlots(packing: next)
    }

    /// What a drop on one slot would do. The rail draws the answer before the drop, so the words and
    /// the colour it shows are decided here rather than read off the pointer.
    enum DropEffect: Equatable {
        /// The view comes from the pool and the bar has room: it takes the slot, the rest shift along.
        case inserts
        /// The view comes from the pool and every configurable slot is taken: it takes this slot, and
        /// the view that was here leaves the bar.
        case replaces
        /// The view is already in the bar: it moves here and the others shift along. No view leaves,
        /// even when the bar is full.
        case moves
        /// Nothing would change: the fixed slot, the same slot, or a view already in that slot.
        case none

        var changesAnything: Bool { self != .none }
    }

    /// Which of the three drop outcomes applies, without performing the drop.
    ///
    /// - Parameters:
    ///   - viewID: the view the drag carries.
    ///   - slot: the slot it is being dropped on, 0-based, where 0 is the fixed one.
    ///   - fromPool: true when the drag started in the list below the bar rather than in the bar.
    func dropEffect(of viewID: String, on slot: Int, fromPool: Bool) -> DropEffect {
        guard slot > 0, slot < Self.slotCount else { return .none }
        // The fixed cell is a slot, not a definition: it is not a view that can be moved or dropped.
        if let fixed = occupants.first, case .fixed(let fixedID) = fixed, fixedID == viewID { return .none }
        if case .view(let occupantID) = occupants[slot], occupantID == viewID { return .none }
        // A view that is already in the bar moves, whichever list the drag started from; only
        // something arriving from outside can replace.
        if self.slot(of: viewID) != nil { return .moves }
        // A drag that claims to come from the bar but names a view that is no longer there was
        // overtaken by another edit. Inserting it now would push a view out of a full bar.
        guard fromPool else { return .none }
        return pinnedViewIDs().count >= Self.pinnedCapacity ? .replaces : .inserts
    }

    /// Takes a drop.
    ///
    /// Reordering inside the bar never removes a view: the cell the drag leaves is closed up and the
    /// others shift along, so a full bar still carries the same three views afterwards. Only a view
    /// arriving from the pool can push one out, and only when every configurable slot is taken.
    func dropping(_ viewID: String, on slot: Int, fromPool: Bool) -> PinnedSlots {
        let effect = dropEffect(of: viewID, on: slot, fromPool: fromPool)
        guard effect.changesAnything else { return self }

        // The configurable part of the bar, without holes, which the type guarantees.
        var cells = Array(occupants.dropFirst())
        let anchorIndex = slot - 1

        switch effect {
        case .replaces:
            cells[anchorIndex] = .view(viewID)
        case .inserts, .moves:
            let anchor = cells[anchorIndex]
            if effect == .moves, let from = self.slot(of: viewID), from > 0 {
                cells.remove(at: from - 1)
            }
            // Insert before the cell the drop landed on; an empty anchor means "here", which packing
            // turns into the end of the filled run.
            let target = cells.firstIndex(where: { $0 == anchor }) ?? min(anchorIndex, cells.count)
            cells.insert(.view(viewID), at: target)
        case .none:
            return self
        }

        let kept = cells.prefix(Self.pinnedCapacity)
        let padding = [Occupant](repeating: .empty, count: Self.slotCount - 1 - kept.count)
        return PinnedSlots(packing: [occupants[0]] + Array(kept) + padding)
    }

    /// Rebuilds the bar with every empty slot at the end.
    ///
    /// The bar has no holes: an empty slot in the middle would render as a gap that vanishes on save,
    /// so the preview and the stored order could disagree. Packing here is what lets a caller write
    /// the pinned identities back in slot order and know the result is what the user saw.
    private init(packing occupants: [Occupant]) {
        let fixed = occupants.first ?? .empty
        let filled = occupants.dropFirst().filter { $0 != .empty }
        let padding = [Occupant](repeating: .empty, count: Self.slotCount - 1 - filled.count)
        self.occupants = [fixed] + filled + padding
    }
}

// MARK: - Slots and the stored list

/// The one way between the stored list and the bar, in both directions.
///
/// Both the Settings preview and the menu bar need the same answer to "which views are in the bar, in
/// what order", and the two must not derive it separately. Pinning is not a second list: it is the
/// `pinned` flag on the definitions in list order, which is what these two functions read and write.
enum PinnedSlotsAdapter {
    /// The bar a stored list implies. Hidden views are not offered; a pinned view that is hidden stays
    /// out of the bar but keeps its flag, so unhiding it later restores the arrangement.
    static func slots(from views: [SavedViewDefinition]) -> PinnedSlots {
        let known = Set(views.map(\.id))
        return PinnedSlots(
            pinning: views.filter { !$0.isHidden && $0.display.pinned }.map(\.id),
            fixed: PinnedSlots.allID,
            resolving: { known.contains($0) }
        )
    }

    /// The list a bar implies: `pinned` set from the slots, and the pinned views moved to the front in
    /// slot order.
    ///
    /// Nothing else about a definition changes, and a view the bar names but the list does not contain
    /// is ignored rather than dropped from the configuration by this function — the bar reports it as
    /// `unknown`, and deleting a definition stays the list's decision.
    static func applying(_ slots: PinnedSlots, to views: [SavedViewDefinition]) -> [SavedViewDefinition] {
        let pinned = slots.pinnedViewIDs()
        let inBar = Set(pinned)
        var flagged = views
        for index in flagged.indices {
            flagged[index].display.pinned = inBar.contains(flagged[index].id)
        }
        let rest = flagged.filter { !inBar.contains($0.id) }
        let ordered = pinned.compactMap { id in flagged.first { $0.id == id } }
        return ordered + rest
    }
}

// MARK: - Slot readings

/// A pull request named by the pair that identifies it everywhere else in the app.
///
/// The repository is stored lowercased: GitHub treats `Owner/Repo` and `owner/repo` as one repository,
/// and two spellings of the same pull request must not be counted twice when slots are combined.
struct PullRequestIdentity: Hashable, Sendable {
    let repository: String
    let number: Int

    init(repository: String, number: Int) {
        self.repository = repository.lowercased()
        self.number = number
    }
}

/// What one slot's number means.
///
/// `count` is `nil` when the round could not read the data, which is not the same as a known zero: a
/// surface that draws "0" for an unanswered question states something it does not know. The identity
/// set is what a badge or a filter needs, so a number and the rows behind it cannot disagree.
struct SlotReading: Equatable {
    enum Coverage: Equatable {
        case known
        /// Some source this slot depends on did not answer this round.
        case incomplete
    }

    let count: Int?
    let coverage: Coverage
    /// The pull requests the slot's number counts. A badge that sums several slots dedupes these, so
    /// the total it shows is the size of the union rather than the sum of the numbers.
    let countedIdentities: Set<PullRequestIdentity>
    /// The pull requests clicking the number keeps. For most slots this is the counted set; the ready
    /// slot counts every ready pull request and filters only those idle past the window, so the two
    /// sets — and their sizes — are allowed to differ.
    let filterIdentities: Set<PullRequestIdentity>

    /// Whether clicking the number filters anything. Carried as a flag rather than inferred from an
    /// empty set: a filter that legitimately matches nothing and a slot with no filter at all would
    /// otherwise look identical.
    let hasSubFilter: Bool
}

extension SlotReading {
    /// Reads a slot from the rows a round produced.
    ///
    /// - Parameters:
    ///   - rows: everything the round described.
    ///   - isCounted: whether a row belongs to this slot's number. This is the slot's own rule, passed
    ///     in rather than implied here, so two slots that count overlapping sets stay separate.
    ///   - isHighlighted: rows the slot's sub-filter should keep when its number is clicked. Defaults to
    ///     the counted set, which is what `All` never needs because it has no sub-filter.
    ///   - coverage: whether the round answered at all.
    static func read(
        rows: [SavedViewEvaluationPR],
        coverage: Coverage,
        isCounted: (SavedViewEvaluationPR) -> Bool,
        isHighlighted: ((SavedViewEvaluationPR) -> Bool)? = nil,
        hasSubFilter: Bool = true
    ) -> SlotReading {
        // A round that did not answer has no number, and no set behind it either: a set would invite a
        // caller to count it.
        guard coverage == .known else {
            return SlotReading(count: nil, coverage: .incomplete, countedIdentities: [],
                               filterIdentities: [], hasSubFilter: hasSubFilter)
        }
        let counted = rows.filter(isCounted)
        let highlighted = isHighlighted.map { predicate in rows.filter(predicate) } ?? counted
        return SlotReading(
            count: Set(counted.map { PullRequestIdentity(repository: $0.repository, number: $0.number) }).count,
            coverage: .known,
            countedIdentities: Set(counted.map { PullRequestIdentity(repository: $0.repository, number: $0.number) }),
            filterIdentities: Set(highlighted.map { PullRequestIdentity(repository: $0.repository, number: $0.number) }),
            hasSubFilter: hasSubFilter
        )
    }

    /// A slot whose number is a total and whose click filters nothing.
    static func total(of rows: [SavedViewEvaluationPR]) -> SlotReading {
        read(rows: rows, coverage: .known, isCounted: { _ in true }, isHighlighted: { _ in false },
             hasSubFilter: false)
    }
}

// MARK: - Built-in compatibility

enum BuiltinViews {
    static let authoredID = "builtin-authored"
    static let reviewRequestedID = "builtin-review-requested"
    static let mentionsID = "builtin-mentions"
    static let blockedID = "builtin-blocked"
    static let readyID = "builtin-ready"
    static let ciFailingID = "builtin-ci-failing"
    static let unassignedID = "builtin-unassigned"
    static let draftsID = "builtin-drafts"
    /// The aggregate over every milestone the cache and the profile can name (#59). Not a section of
    /// the tracked pull requests like the four above: its members are the open rows whose milestone
    /// evidence answered, and its shape is a section per milestone.
    static let milestonesID = "builtin-milestones"

    static let orderedIDs = [
        authoredID, reviewRequestedID, mentionsID,
        blockedID, readyID, ciFailingID, unassignedID, draftsID, milestonesID
    ]

    static var definitions: [SavedViewDefinition] {
        [
            SavedViewDefinition(
                id: authoredID,
                name: "Authored",
                icon: "person.crop.circle",
                kind: .builtin,
                source: SavedViewSource(query: ""),
                blockerRules: ViewBlockerRules(
                    staleHours: 48,
                    unassignedReviewHours: 24,
                    treatDraftAsBlocked: false,
                    treatOptionalCIFailureAsBlocked: false
                ),
                // A canonical default, not a decision: it applies when this definition is inserted for
                // the first time. A stored definition keeps whatever pin it already has, including an
                // explicit false, because the repair pass copies only the fields the app owns.
                display: ViewDisplay(pinned: true),
                refreshPolicy: ViewRefreshPolicy(mode: .onDemand)
            ),
            SavedViewDefinition(
                id: reviewRequestedID,
                name: "Review Requested",
                icon: "eye",
                kind: .builtin,
                source: SavedViewSource(query: ""),
                blockerRules: ViewBlockerRules(
                    staleHours: 24,
                    unassignedReviewHours: 12,
                    excludeWeekendsForStaleness: true,
                    ignoreBotOnlyThreads: true
                ),
                display: ViewDisplay(pinned: true),
                refreshPolicy: ViewRefreshPolicy(mode: .onDemand)
            ),
            SavedViewDefinition(
                id: mentionsID,
                name: "Mentions",
                icon: "at",
                kind: .builtin,
                source: SavedViewSource(query: ""),
                blockerRules: ViewBlockerRules(
                    staleHours: 48,
                    excludeWeekendsForStaleness: true,
                    ignoreBotOnlyThreads: true
                ),
                refreshPolicy: ViewRefreshPolicy(mode: .onDemand)
            ),
            SavedViewDefinition(
                id: blockedID,
                name: "Blocked",
                icon: "nosign",
                kind: .builtin,
                source: SavedViewSource(query: ""),
                blockerRules: ViewBlockerRules(
                    staleHours: 24,
                    unassignedReviewHours: 12,
                    ignoreBotOnlyThreads: true,
                    treatOptionalCIFailureAsBlocked: false
                ),
                refreshPolicy: ViewRefreshPolicy(mode: .onDemand)
            ),
            SavedViewDefinition(
                id: readyID,
                name: "Ready to Merge",
                icon: "checkmark.seal",
                kind: .builtin,
                source: SavedViewSource(query: ""),
                blockerRules: ViewBlockerRules(
                    staleHours: 24,
                    excludeWeekendsForStaleness: true,
                    allowReadyWithoutReview: false
                ),
                refreshPolicy: ViewRefreshPolicy(mode: .onDemand)
            ),
            SavedViewDefinition(
                id: ciFailingID,
                name: "CI Failing",
                icon: "xmark.octagon",
                kind: .builtin,
                source: SavedViewSource(query: ""),
                blockerRules: ViewBlockerRules(
                    staleHours: 24,
                    treatDraftAsBlocked: false,
                    treatOptionalCIFailureAsBlocked: false
                ),
                refreshPolicy: ViewRefreshPolicy(mode: .onDemand)
            ),
            SavedViewDefinition(
                id: unassignedID,
                name: "Unassigned",
                icon: "person.badge.clock",
                kind: .builtin,
                source: SavedViewSource(query: ""),
                blockerRules: ViewBlockerRules(
                    staleHours: 24,
                    unassignedReviewHours: 12,
                    treatDraftAsBlocked: false,
                    excludeWeekendsForStaleness: true
                ),
                refreshPolicy: ViewRefreshPolicy(mode: .onDemand)
            ),
            SavedViewDefinition(
                id: draftsID,
                name: "Drafts",
                icon: "pencil.line",
                kind: .builtin,
                source: SavedViewSource(query: ""),
                blockerRules: ViewBlockerRules(
                    staleHours: 72,
                    treatDraftAsBlocked: false,
                    excludeWeekendsForStaleness: true
                ),
                refreshPolicy: ViewRefreshPolicy(mode: .onDemand)
            ),
            SavedViewDefinition(
                id: milestonesID,
                name: "Milestones",
                icon: "flag",
                kind: .builtin,
                source: SavedViewSource(query: ""),
                blockerRules: ViewBlockerRules(
                    staleHours: 48,
                    treatDraftAsBlocked: false,
                    excludeWeekendsForStaleness: true
                ),
                // Not pinned by default: a new built-in must not take a slot the user already chose.
                // Recommended Views (#61) is where it is offered as part of a preset.
                refreshPolicy: ViewRefreshPolicy(mode: .onDemand)
            )
        ]
    }

    static func isBuiltin(_ id: String) -> Bool { orderedIDs.contains(id) }

    /// Built-in titles are product terms: the UI renders them from this key, so the
    /// language never comes from `views.json`. The stored `name` is only the canonical
    /// English fallback used in exports and in the file itself.
    static func titleKey(for id: String) -> String? {
        switch id {
        case authoredID: return "savedViews.builtin.authored"
        case reviewRequestedID: return "savedViews.builtin.reviewRequested"
        case mentionsID: return "savedViews.builtin.mentions"
        case blockedID: return "savedViews.builtin.blocked"
        case readyID: return "savedViews.builtin.ready"
        case ciFailingID: return "savedViews.builtin.ciFailing"
        case unassignedID: return "savedViews.builtin.unassigned"
        case draftsID: return "savedViews.builtin.drafts"
        case milestonesID: return "savedViews.builtin.milestones"
        default: return nil
        }
    }

    /// Restores missing built-ins and repairs the locked fields of the ones that exist,
    /// keeping the stored order otherwise: a user who dragged a custom view above a
    /// built-in gets that order back on the next launch, and `Cmd+1..9` follows it.
    static func normalized(_ views: [SavedViewDefinition]) -> [SavedViewDefinition] {
        var result: [SavedViewDefinition] = []
        for view in views {
            guard let canonical = definitions.first(where: { $0.id == view.id }) else {
                var custom = view
                custom.teamScope = nil
                result.append(custom)
                continue
            }
            var repaired = view
            repaired.name = canonical.name
            repaired.icon = canonical.icon
            repaired.kind = .builtin
            repaired.scope = .personal
            repaired.source = canonical.source
            if view.id != unassignedID && view.id != blockedID {
                repaired.teamScope = nil
            }
            result.append(repaired)
        }

        // Missing built-ins are added in canonical order, at the front, because there is
        // no stored position to respect for them.
        let present = Set(result.map(\.id))
        let missing = definitions.filter { !present.contains($0.id) }
        return missing + result
    }
}

// MARK: - Diagnostics

enum SavedViewsProblem: Equatable, Sendable {
    case unreadable(backupURL: URL?)
    case unsupportedVersion(found: Int)
}

struct SavedViewsDiagnostic: Equatable, Sendable {
    var message: String
    var viewID: String?

    init(_ message: String, viewID: String? = nil) {
        self.message = message
        self.viewID = viewID
    }
}

struct SavedViewsLoad: Equatable, Sendable {
    var document: SavedViewsDocument
    var problem: SavedViewsProblem?
    var diagnostics: [SavedViewsDiagnostic]

    /// A file written by a newer build must never be overwritten by this one.
    var isReadOnly: Bool {
        if case .unsupportedVersion = problem { return true }
        return false
    }
}

// MARK: - Encoding

enum SavedViewsCodec {
    static func encoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }

    static func encode(_ document: SavedViewsDocument) throws -> Data {
        try encoder().encode(document)
    }
}

// MARK: - Membership

/// Why a pull request is or is not in a view, as a value rather than a predicate scattered across the
/// call sites. The distinction that matters is `.unknown`: a round that could not answer who requested a
/// review must not be read as "nobody did", because that turns a missing answer into an empty view.
enum ViewMembership: Equatable, Sendable {
    case member
    case notMember
    /// The facts this condition needs were not collected this round.
    case unknown

    /// Combines conditions that must all hold. One certain `.notMember` wins over any `.unknown`,
    /// because a view that certainly excludes a pull request stays excluding it whatever else is missing;
    /// otherwise one missing fact makes the whole answer unknown.
    static func all(_ memberships: [ViewMembership]) -> ViewMembership {
        if memberships.contains(.notMember) { return .notMember }
        if memberships.contains(.unknown) { return .unknown }
        return .member
    }
}

/// The membership facts one round collected about one pull request. Every field is optional because a
/// source that did not answer leaves its facts absent instead of empty.
struct MembershipFacts: Equatable, Sendable {
    /// The identities the round knows as the signed-in user, e.g. login and the addresses GitHub reports.
    var viewerLogins: Set<String>?
    var authorLogin: String?
    var requestedReviewers: Set<String>?
    var mentionedLogins: Set<String>?
    var labels: Set<String>?
    var milestoneTitle: String?
    var assignees: Set<String>?
    var isDraft: Bool?

    init(
        viewerLogins: Set<String>? = nil,
        authorLogin: String? = nil,
        requestedReviewers: Set<String>? = nil,
        mentionedLogins: Set<String>? = nil,
        labels: Set<String>? = nil,
        milestoneTitle: String? = nil,
        assignees: Set<String>? = nil,
        isDraft: Bool? = nil
    ) {
        self.viewerLogins = viewerLogins
        self.authorLogin = authorLogin
        self.requestedReviewers = requestedReviewers
        self.mentionedLogins = mentionedLogins
        self.labels = labels
        self.milestoneTitle = milestoneTitle
        self.assignees = assignees
        self.isDraft = isDraft
    }

    /// Logins are compared case-insensitively: GitHub treats them that way, and a view that spelled the
    /// viewer `CoreBadger` would otherwise miss `corebadger`.
    private func meets(_ logins: Set<String>?) -> ViewMembership {
        guard let logins, let viewerLogins, !viewerLogins.isEmpty else { return .unknown }
        return logins.contains { login in viewerLogins.contains { $0.caseInsensitiveCompare(login) == .orderedSame } }
            ? .member : .notMember
    }

    func authoredByViewer() -> ViewMembership {
        guard let authorLogin else { return .unknown }
        return meets([authorLogin])
    }

    func reviewRequestedFromViewer() -> ViewMembership { meets(requestedReviewers) }

    func mentionsViewer() -> ViewMembership { meets(mentionedLogins) }

    /// A label condition is a plain set test, so a round that did answer labels can answer `notMember`
    /// with certainty even when other facts are missing.
    func carries(labels required: [String]) -> ViewMembership {
        guard let labels, !required.isEmpty else { return .unknown }
        let normalised = Set(labels.map { $0.lowercased() })
        return required.allSatisfy { normalised.contains($0.lowercased()) } ? .member : .notMember
    }

    func isInMilestone(_ required: String?) -> ViewMembership {
        guard let required, !required.isEmpty else { return .unknown }
        guard let milestoneTitle else { return .unknown }
        return milestoneTitle.caseInsensitiveCompare(required) == .orderedSame ? .member : .notMember
    }

    func isAssignedToViewer() -> ViewMembership { meets(assignees) }

    func draftState(matching required: Bool?) -> ViewMembership {
        guard let required else { return .unknown }
        guard let isDraft else { return .unknown }
        return isDraft == required ? .member : .notMember
    }
}

// MARK: - Slot readings from one round

/// The numbers the menu bar, the rail and the status badge show, derived once from one round's unfiltered
/// data. A projection is deliberately not an input: it already answers someone's question — it carries the
/// search text, the facet and the category — and a number shared by several surfaces must not move because
/// a query was typed or a window was opened.
enum SlotReadings {
    /// Every reading that carries a number is clickable, so `hasSubFilter` is true throughout: the rail
    /// decides clickability from it, and a reading whose `filterIdentities` equals `countedIdentities` simply
    /// does not narrow. Keeping it false for those slots would make a number that has rows behind it inert.
    ///
    /// The blocker kind a view narrows its click to, when it names one. A view that does not is narrowed
    /// only to rows that carry a blocking item at all.
    static func narrowingKind(for viewID: String) -> BlockerKind? {
        switch viewID {
        case BuiltinViews.ciFailingID: return .ciFailed
        case BuiltinViews.unassignedID: return .unassignedReview
        case BuiltinViews.draftsID: return .stale
        default: return nil
        }
    }

    /// How long a ready pull request may sit before the ready view stops counting it as current.
    static let readyIdleWindow: TimeInterval = 24 * 60 * 60

    /// The sources a view's number is actually computed from.
    ///
    /// A gap in a source this view never reads cannot have moved its number, so treating that gap as
    /// "not collected" hides an answer the round really has: the click opens a non-empty list while the
    /// number above it is missing, and the bar looks like it has nothing to say. The opposite error is
    /// worse — showing a number a missing source could have changed — so this list is deliberately
    /// narrow, and `nil` means "dependencies not known": every gap then still hides the number.
    static func sourcesBehindNumber(for viewID: String) -> Set<SourceKind>? {
        switch viewID {
        case BuiltinViews.ciFailingID:
            // Open/draft eligibility and the check result decide CI failure.
            return [.header, .ci]
        case BuiltinViews.draftsID:
            // Overdue drafts use the last human comment or review.
            return [.header, .reviews, .conversationComments, .reviewThreads]
        default:
            // Full rule assessment includes SLA timing and can read every source.
            return nil
        }
    }

    /// Whether a reported gap could have changed this view's number.
    private static func gapMatters(_ evaluation: SavedViewEvaluation, _ viewID: String) -> Bool {
        let reported = Set(evaluation.incompleteSources)
        guard !reported.isEmpty else { return false }
        guard let relevant = sourcesBehindNumber(for: viewID) else { return true }
        return !reported.isDisjoint(with: relevant.map(\.rawValue))
    }

    /// - Parameters:
    ///   - slots: the bar, which decides which views are read at all.
    ///   - pullRequests: every open pull request this round read, unfiltered and not deduplicated.
    ///   - openSetComplete: false when the round knows it did not read the whole open set.
    ///   - evaluations: the same round's per-view answers, for any view whose number is a membership count.
    static func readings(
        slots: PinnedSlots,
        pullRequests: [PullRequest],
        openSetComplete: Bool,
        evaluations: [SavedViewEvaluation] = []
    ) -> [String: SlotReading] {
        var all: Set<PullRequestIdentity> = []
        for pr in pullRequests {
            all.insert(PullRequestIdentity(repository: pr.repoFullName, number: pr.number))
        }

        var readings: [String: SlotReading] = [:]
        for occupant in slots.occupants {
            switch occupant {
            case .empty, .unknown:
                // An unknown occupant is not an empty slot, and neither has a number to show.
                continue

            case .fixed(let id):
                readings[id] = SlotReading(
                    count: openSetComplete ? all.count : nil,
                    coverage: openSetComplete ? .known : .incomplete,
                    countedIdentities: all,
                    filterIdentities: all,
                    hasSubFilter: false
                )

            case .view(let id):
                readings[id] = reading(
                    for: id, pullRequests: pullRequests, openSetComplete: openSetComplete,
                    evaluations: evaluations
                )
            }
        }
        return readings
    }

    private static func reading(
        for id: String,
        pullRequests: [PullRequest],
        openSetComplete: Bool,
        evaluations: [SavedViewEvaluation]
    ) -> SlotReading {
        func set(_ prs: [PullRequest]) -> Set<PullRequestIdentity> {
            Set(prs.map { PullRequestIdentity(repository: $0.repoFullName, number: $0.number) })
        }
        func certain(_ prs: [PullRequest], evidenceComplete: Bool = true) -> SlotReading {
            let identities = set(prs)
            let complete = openSetComplete && evidenceComplete
            // If a review comparison failed, keep the confirmed queue usable. An empty
            // partial answer still carries no number, so it cannot show a false zero.
            let count = openSetComplete && (evidenceComplete || !identities.isEmpty) ? identities.count : nil
            return SlotReading(
                count: count,
                coverage: complete ? .known : .incomplete,
                countedIdentities: identities,
                filterIdentities: identities,
                hasSubFilter: true
            )
        }

        switch id {
        case BuiltinViews.authoredID:
            // The same judgement the panel already uses for its unread badge: my own pull request with an
            // unreplied, unresolved thread. Reused rather than re-derived, so the two cannot drift.
            return certain(pullRequests.filter { pr in
                pr.category == .authored && pr.reviewThreads.contains(where: \.isUnreadUnresolved)
            })

        case BuiltinViews.reviewRequestedID:
            let unresolved = pullRequests.contains {
                $0.belongsToReviews && $0.state == .open && !$0.isDraft && $0.reviewAttention == .unknown
            }
            return certain(pullRequests.filter(\.needsMyReviewAttention), evidenceComplete: !unresolved)

        case BuiltinViews.readyID:
            // Ready counts every ready pull request and filters only those that have sat for more than a
            // day, so its two sets differ on purpose: the number says how much is waiting, the click keeps
            // what has waited too long.
            guard let evaluation = evaluations.first(where: { $0.id == id }),
                  evaluation.membershipKnown, !Self.gapMatters(evaluation, id)
            else {
                return SlotReading(count: nil, coverage: .incomplete, countedIdentities: [],
                                   filterIdentities: [], hasSubFilter: true)
            }
            let cutoff = Date(timeIntervalSinceNow: -Self.readyIdleWindow)
            let counted = evaluation.prs.map {
                PullRequestIdentity(repository: $0.repository, number: $0.number)
            }
            let filtered = evaluation.prs
                .filter { $0.updatedAt < cutoff }
                .map { PullRequestIdentity(repository: $0.repository, number: $0.number) }
            return SlotReading(
                count: openSetComplete ? Set(counted).count : nil,
                coverage: openSetComplete ? .known : .incomplete,
                countedIdentities: Set(counted),
                filterIdentities: Set(filtered),
                hasSubFilter: true
            )

        default:
            // A view whose number is a membership count of its own rules. It is answered only from this
            // round's evaluation of that view, and only when that evaluation says its membership is known.
            guard let evaluation = evaluations.first(where: { $0.id == id }) else {
                return SlotReading(count: nil, coverage: .incomplete, countedIdentities: [],
                                   filterIdentities: [], hasSubFilter: true)
            }
            let known = evaluation.membershipKnown && !Self.gapMatters(evaluation, id)
            // The click keeps the rows this view exists to surface, not every member: a blocked view opens
            // the pull requests something is blocking, a CI view the ones whose checks fail, and so on.
            // Where the view does not name a narrower kind, any blocking row will do.
            let narrowedRows = evaluation.prs.filter { pr in
                pr.blockers.contains { blocker in
                    blocker.isBlocking && (Self.narrowingKind(for: id)?.rawValue == nil
                                           || blocker.kind == Self.narrowingKind(for: id)?.rawValue)
                }
            }.map { PullRequestIdentity(repository: $0.repository, number: $0.number) }
            // Except for Ready, a right slot's number and its click are the same matched set, so the count
            // is the size of the narrowed set rather than of every member.
            let narrowed = Set(narrowedRows)
            let answered = known && openSetComplete
            return SlotReading(
                count: answered ? narrowed.count : nil,
                coverage: answered ? .known : .incomplete,
                countedIdentities: narrowed,
                filterIdentities: narrowed,
                hasSubFilter: true
            )
        }
    }
}
