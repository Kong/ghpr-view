import Foundation

// MARK: - Saved Views E · the one place the app hands the feature to its surfaces
//
// Two consumers — the menu bar panel and the workspace window — must read the same `views.json`
// and the same round of evaluation. This type owns that wiring so neither surface loads the file or
// evaluates anything itself.
//
// What it deliberately does not do:
//
// * **No network.** Reading `views.json` and handing over an already-built evaluation touches
//   nothing outside the process, so opening a panel never causes a fetch.
// * **No second evaluator.** The evaluation is produced by `SavedViewsRuntime` and passed in; this
//   type only forwards it.
// * **No legacy Saved Views.** The UUID/facet views in `PRPanelSnapshot.savedViews` are a different
//   feature with a different store; they are neither read nor written here.

/// What a test seeds, instead of writing a file and evaluating.
///
/// Only `views` and `evaluations` are needed in practice: "in flight" and "failed" are facts about a
/// whole round, and a single unreadable view already has its own representation inside
/// `SavedViewEvaluation` (`membershipKnown == false`, non-empty `incompleteSources`). A per-view load
/// map would let a fixture build a state the app can never reach.
struct SavedViewsFixtureSeed {
    var views: [SavedViewDefinition]
    /// This round's answer per view id. A view missing here was not evaluated.
    var evaluations: [String: SavedViewEvaluation]
    var load: SavedViewLoadState
}

@MainActor
final class SavedViewsAppContext {
    /// Handed to the menu bar panel.
    let coordinator: SavedViewsUICoordinator
    /// Handed to the workspace window.
    let workspace: SavedViewWorkspaceModel

    private let store: (any ViewsCatalogStore)?
    private let controller: SavedViewUIStateController
    private(set) var views: [SavedViewDefinition] = []
    private(set) var lastLoad: SavedViewsLoad?
    private var catalogIsAuthoritative = false
    /// The running panel reads committed definitions; Settings runs the same adapter on its draft.
    var menuBarSlots: PinnedSlots { PinnedSlotsAdapter.slots(from: views) }
    /// This round's pull requests, built once. `nil` until a round has been handed over.
    private var lastRowIndex: SavedViewRowSnapshotLookup.Index?
    private var lastEvaluation: SavedViewsEvaluation?
    private var lastSlotReadings: [String: SlotReading] = [:]
    private var lastMilestones: MilestoneViewData = .empty
    private var activeProfileKind: ProfileKind = .personal

    func menuBarReading(for viewID: String) -> SlotReading? { lastSlotReadings[viewID] }

    /// The pure All projection for the current round. Both surfaces read this value so section rows,
    /// nested Milestones groups and the unique total share one derivation.
    var allOverview: AllOverview {
        let evaluations = Dictionary(
            (lastEvaluation?.views ?? []).map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        let loads = Dictionary(views.map { ($0.id, loadState) }, uniquingKeysWith: { first, _ in first })
        let filters = Dictionary(
            views.map { ($0.id, controller.filter(for: $0.id)) },
            uniquingKeysWith: { first, _ in first }
        )
        let pinOrders = Dictionary(
            views.map { ($0.id, controller.pinOrder(for: $0.id)) },
            uniquingKeysWith: { first, _ in first }
        )
        return AllOverviewProjection.project(AllOverviewInput(
            profileID: profileActivation.activeProfileID,
            profileKind: activeProfileKind,
            views: views,
            evaluations: evaluations,
            loads: loads,
            filters: filters,
            pinOrders: pinOrders,
            milestones: lastMilestones
        ))
    }

    var statusItemBadgeCount: Int? {
        guard case .received = loadState, let evaluation = lastEvaluation else { return nil }
        return BadgeCounter.statusItemCount(
            policy: lastLoad?.document.badgePolicy,
            views: evaluation.views,
            pinnedReadings: menuBarSlots.pinnedViewIDs().map { lastSlotReadings[$0] }
        )
    }

    /// What the Command Palette reads: this profile's views and the round already on screen.
    /// Nothing here fetches, and an unread round contributes no rows rather than zero rows.
    func paletteInput(
        milestoneProgress: [String: SavedViewMilestoneProgress] = [:]
    ) -> SavedViewPaletteInput {
        let evaluations = Dictionary(
            (lastEvaluation?.views ?? []).map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        // Each view's stored quick filter travels with the input: the palette offers what the
        // workspace would actually show, so opening a result always lands on a row with a detail.
        let filters = Dictionary(
            views.map { ($0.id, controller.filter(for: $0.id)) },
            uniquingKeysWith: { first, _ in first }
        )
        return SavedViewPaletteInput(
            views: views,
            evaluations: evaluations,
            milestones: lastMilestones,
            filters: filters,
            milestoneProgress: milestoneProgress
        )
    }

    /// Records one view as the active one on both surfaces, so the popover and the workspace
    /// never disagree about which view the Command Palette just selected.
    func selectView(_ viewID: String) {
        controller.select(viewID, on: .menuBar)
        controller.select(viewID, on: .workspace)
    }
    private var loadState: SavedViewLoadState = .notYetRequested
    /// The activation rounds are judged against. The app moves this when a profile is activated; a
    /// round that carries an older generation is dropped here rather than reaching either surface.
    ///
    /// An empty id until something activates a profile, so a build with one profile keeps the
    /// v1.9.0 behaviour without anybody setting it.
    private(set) var profileActivation = ProfileActivation(activeProfileID: "")
    /// How many rounds were dropped as stale. Visibility for tests and for a diagnostic line.
    private(set) var discardedRounds = 0
    /// How many rounds belonged to an inactive profile. They never reached a surface.
    private(set) var cachedInactiveRounds = 0
    /// Where a round for an inactive profile goes when its own cache wants it. `nil` means nobody
    /// keeps it yet, which loses the round rather than showing it in the wrong place.
    ///
    /// The whole round is handed over — the evaluation, the row index and the slot readings — not
    /// just the evaluation: the row table and the slot numbers are that profile's own cache once
    /// the cache is partitioned per profile (§3.1), and a sink that only received the evaluation
    /// would have to be widened the day it is first used.
    var inactiveRoundSink: ((
        _ profileID: String,
        _ evaluation: SavedViewsEvaluation,
        _ rows: SavedViewRowSnapshotLookup.Index?,
        _ slotReadings: [String: SlotReading]
    ) -> Void)?

    init(store: any ViewsCatalogStore, controller: SavedViewUIStateController) {
        self.store = store
        self.controller = controller
        let coordinator = SavedViewsUICoordinator(controller: controller)
        self.coordinator = coordinator
        self.workspace = SavedViewWorkspaceModel(coordinator: coordinator)
        // Both surfaces draw the same projection; the workspace reads it through the same context
        // the panel's `allOverview` closure asks, so a filter or profile change lands in both.
        workspace.allOverviewProvider = { [weak self] in self?.allOverview }
    }

    /// Re-read `views.json` and hand the same views to both surfaces. No network, no evaluation.
    func reloadViews() {
        guard let store else { return }
        let snapshot = store.snapshot()
        let loaded: SavedViewsLoad
        if case .unreadable = snapshot.load.problem {
            // Preserve the configured recovery path without treating its fallback as a deletion.
            loaded = store.load()
        } else {
            loaded = snapshot.load
        }
        lastLoad = loaded
        views = loaded.document.views
        // A missing file or a partially decoded catalog cannot establish which views were deleted.
        catalogIsAuthoritative = snapshot.revision != 0 && snapshot.load.problem == nil
            && snapshot.load.diagnostics.isEmpty
        push(evaluation: lastEvaluation, load: loadState)
    }

    /// Hand over one round of evaluation, and this round's pull requests.
    ///
    /// The index is built once by the caller and stored here, so every row of the round asks the same
    /// table. Building it per row would let two rows of one screen see different lists.
    func refresh(
        evaluation: SavedViewsEvaluation,
        load: SavedViewLoadState = .received,
        rows: SavedViewRowSnapshotLookup.Index? = nil,
        slotReadings: [String: SlotReading] = [:],
        ticket: RefreshTicket? = nil,
        milestones: MilestoneViewData = .empty,
        // Team Ops is published with the round it describes and nowhere else. Publishing it after
        // `refresh` returned would let a round that was just discarded still overwrite the window
        // with the previous activation's numbers (Jonathan).
        teamOps: SavedViewWorkspaceModel.TeamOpsRound? = nil
    ) {
        // A round is judged by the activation it was started under, not by the profile it names
        // (§3.3). A round nobody stamped belongs to the activation running now, which is what
        // keeps every existing caller and every fixture behaving exactly as before.
        let ticket = ticket ?? profileActivation.currentTicket()
        switch profileActivation.disposition(for: ticket) {
        case .discard:
            // Drop it whole: no evaluation, no rows, no badge, no notification. Recording it in
            // `noteLoad` would half-apply a round that belongs to an activation that is over.
            discardedRounds += 1
            return
        case .cacheInactive(let profileID):
            // A round for a profile nobody is looking at. It may be kept, and it may not move a
            // pixel: presenting it would put another profile's numbers under this profile's name,
            // which is the failure the generation exists to prevent. Until the cache is
            // partitioned per profile (§3.1) there is often nobody to hand it to, so the round is
            // counted and dropped from the window — lossy, and correct.
            inactiveRoundSink?(profileID, evaluation, rows, slotReadings)
            cachedInactiveRounds += 1
            return
        case .cacheAndPresent:
            break
        }
        lastEvaluation = evaluation
        lastSlotReadings = slotReadings
        lastRowIndex = rows
        lastMilestones = milestones
        // The workspace queries the same table as the panel: one index, two surfaces.
        workspace.setRowIndex(rows)
        workspace.setMilestones(milestones, profileID: profileActivation.activeProfileID)
        // Nil is a real answer here: a personal profile has no Team Ops, so a presented round
        // clears the previous profile's summary rather than leaving it under the new name.
        workspace.setTeamOpsRound(teamOps)
        loadState = load
        push(evaluation: evaluation, load: load)
    }

    /// Move to a profile, which is what makes every round in flight belong to an activation that
    /// is over. Switching to the profile already active is not a switch and changes nothing.
    /// Returns whether this was a real switch. A no-op (same id) keeps the generation, so rounds
    /// already in flight stay valid and nothing needs refreshing.
    @discardableResult
    func activateProfile(
        _ profileID: String,
        profileCount: Int,
        behaviors: [String: InactiveBehavior],
        profileKind: ProfileKind = .personal
    ) -> Bool {
        let before = profileActivation.generation
        profileActivation.activate(profileID)
        let switched = profileActivation.generation != before
        let kindChanged = activeProfileKind != profileKind
        activeProfileKind = profileKind
        if switched {
            // Everything the surfaces hold — the evaluation, the row table, the slot readings and the
            // Team Ops numbers — belongs to the profile that was active a moment ago. A real switch
            // clears it before anything can draw, so the window shows "not read yet" while the new
            // profile's round is in flight instead of the previous profile's rows and totals under
            // the new name. The gate only drops rounds that arrive late; nothing else would take
            // the old round off the screen if the new refresh failed.
            lastEvaluation = nil
            lastSlotReadings = [:]
            lastRowIndex = nil
            lastMilestones = .empty
            loadState = .notYetRequested
            workspace.setRowIndex(nil)
            workspace.setMilestones(.empty, profileID: profileActivation.activeProfileID)
            workspace.setTeamOpsRound(nil)
        }
        // The shared UI state is per profile (§3.1). Moving the scope here keeps the two facts —
        // which profile is active, and which profile's selection is drawn — changing together: the
        // scope has no other writer.
        controller.setProfileScope(profileID)
        profileActivation = ProfileActivation(
            activeProfileID: profileActivation.activeProfileID,
            profileCount: profileCount,
            behaviors: behaviors,
            generation: profileActivation.generation
        )
        if switched {
            // The catalog itself is per profile too (§2.6). Re-read it now — a local read, no
            // network — so the panel lists the new profile's views and draws none of the old
            // evaluation. `reloadViews` is also what decides which catalog is authoritative for the
            // profile on screen, so the previous profile's catalog cannot prune the new profile's
            // filters, pins and scroll anchors.
            reloadViews()
        } else if kindChanged {
            // Same profile, new kind (an edit from personal to team or back): the All projection's
            // sections and guide are derived from the kind, so the surfaces must redraw. A local
            // re-read is enough; nothing about the round on screen changed.
            reloadViews()
        }
        return switched
    }

    /// The ticket a round started right now must carry, for whoever starts one.
    func currentRefreshTicket(for profileID: String? = nil) -> RefreshTicket {
        profileActivation.currentTicket(for: profileID)
    }

    /// Record that a read is in flight or failed, without changing the views.
    func noteLoad(_ load: SavedViewLoadState) {
        loadState = load
        push(evaluation: lastEvaluation, load: load)
    }

    /// The one value the panel takes, built from the state this type already holds.
    ///
    /// The mapping is naming only: which views are offered, in what order, and which one is selected
    /// stay in `SavedViewsUICoordinator`, so the panel cannot grow a second opinion about the list.
    func panelContext(
        openViewsSettings: @escaping () -> Void,
        openWorkspaceView: @escaping (String) -> Void = { _ in },
        performAllGuideAction: @escaping (AllGuideAction) -> Void = { _ in }
    ) -> PRPanelSavedViewsContext {
        PRPanelSavedViewsContext(
            controller: controller,
            tabs: { [coordinator] in coordinator.switcherItems(on: .menuBar).map { PRPanelSavedViewTab(id: $0.viewID, name: $0.name) } },
            rendered: { [coordinator] viewID in coordinator.rendered(viewID: viewID, on: .menuBar) },
            allOverview: { [weak self] in self?.allOverview },
            openViewsSettings: openViewsSettings,
            openWorkspaceView: openWorkspaceView,
            performAllGuideAction: performAllGuideAction,
            // A row's CI and review live in the pull request the app already read; this only looks
            // them up, and a row this round did not describe stays `nil` so the card reports it as
            // not collected rather than as green.
            snapshotRow: { [weak self] repository, number in
                self?.lastRowIndex?.pullRequest(repository: repository, number: number)
            },
            milestoneSnapshotRow: { [weak self] snapshot in
                self?.lastRowIndex?.pullRequest(matching: snapshot)
            },
            // The bar comes from the list this round saved, through the same adapter Settings uses:
            // one arrangement, produced once, read at draw time so a reload moves the bar with it.
            // One producer: the same `menuBarSlots` the status item reads.
            slots: { [weak self] in self?.menuBarSlots ?? PinnedSlotsAdapter.slots(from: []) },
            readings: { [weak self] in self?.menuBarReading(for: $0) },
            milestones: { [weak self] in self?.lastMilestones ?? .empty },
            profileID: { [weak self] in self?.profileActivation.activeProfileID ?? "" }
        )
    }

    private func push(evaluation: SavedViewsEvaluation?, load: SavedViewLoadState) {
        coordinator.update(views: views, evaluation: evaluation, load: load,
                           catalogIsAuthoritative: catalogIsAuthoritative)
        workspace.roundDidChange()
    }
}

#if DEBUG
extension SavedViewsAppContext {
    /// Build a context from a seed instead of from disk, for UI tests.
    ///
    /// The seed's pieces are constructed in code rather than decoded: `SavedViewEvaluation` is not
    /// `Codable` and must not grow a second decoder just to be testable.
    static func applyingFixture(
        _ seed: SavedViewsFixtureSeed,
        /// The pull requests the host's All list holds. Passed in so a fixture row can be matched to a
        /// real pull request: without it every row would read as not collected, and a case could not
        /// tell a matched row from an unmatched one.
        rows: PRList? = nil,
        // A fresh directory per launch: a shared one would carry a previous run's UI state
        // (a filter still applied, a selection still made) into the next case, and the failure
        // would look like a broken panel rather than stale state.
        directory: URL = SavedViewsFixtureMode.fixtureDirectory(),
        clock: @escaping () -> Date = Date.init
    ) -> SavedViewsAppContext {
        let store = FixtureViewsCatalogStore(
            document: SavedViewsDocument(
                version: SavedViewsDocument.currentVersion,
                views: seed.views
            )
        )
        let controller = SavedViewUIStateController(store: SavedViewUIStateStore(directory: directory), clock: clock)
        controller.load()
        let context = SavedViewsAppContext(store: store, controller: controller)
        context.views = seed.views
        context.loadState = seed.load
        let answer = SavedViewsEvaluation(
            generatedAt: clock(),
            views: seed.views.compactMap { seed.evaluations[$0.id] }
        )
        let index = rows.map(SavedViewRowSnapshotLookup.index)
        context.lastRowIndex = index
        context.workspace.setRowIndex(index)
        context.workspace.setMilestones(.empty, profileID: "")
        context.lastEvaluation = answer
        context.lastSlotReadings = SlotReadings.readings(
            slots: context.menuBarSlots,
            pullRequests: rows?.allPRs.filter { $0.state == .open } ?? [],
            openSetComplete: rows != nil,
            evaluations: answer.views
        )
        context.coordinator.update(views: seed.views, evaluation: answer, load: seed.load)
        context.workspace.roundDidChange()
        return context
    }
}

/// The catalog seam a fixture hands over: the seeded views, and no file behind them.
///
/// A fixture builds its catalog in code, so a store that read the fixture directory would answer
/// "no views" on the first profile activation and quietly replace the seed. This keeps a re-read
/// during activation answering the catalog the fixture installed.
final class FixtureViewsCatalogStore: ViewsCatalogStore {
    private var document: SavedViewsDocument

    init(document: SavedViewsDocument) {
        self.document = document
    }

    func snapshot() -> (load: SavedViewsLoad, revision: UInt64) {
        (SavedViewsLoad(document: document, problem: nil, diagnostics: []), 1)
    }

    func load() -> SavedViewsLoad { snapshot().load }

    @discardableResult
    func applyViews(_ views: [SavedViewDefinition], expectedRevision: UInt64) throws -> UInt64? {
        document.views = BuiltinViews.normalized(views)
        // A fixture store keeps no revision anyone else could be based on.
        return nil
    }
}
#endif

#if DEBUG
/// The five UI-test modes, named by `GHPR_SAVED_VIEWS_FIXTURE`.
///
/// There is no fifth mode for "evaluated but empty": `0of0` already means exactly that once
/// membership is known and the row list is empty, and a second name for the same state would invite
/// two fixtures to drift apart.
enum SavedViewsFixtureMode: String, CaseIterable {
    case zeroOfZero = "0of0"
    case twoOfOne = "2of1"
    case membershipUnknown
    case filterRows
    /// More than one `All` section, one PR shared by two of them, and one view only in the cache.
    case allSections

    /// The identifier a UI case clicks; spelled once so a case cannot point at a view nothing seeds.
    static let viewID = "fixture-milestone"

    /// The directory this launch seeds into: the one a UI case named, else a fresh temporary one.
    ///
    /// A named directory lets a case look inside afterwards for the state its own actions caused,
    /// which is a stronger and simpler claim than "two log lines differed".
    static func fixtureDirectory(environment: [String: String] = ProcessInfo.processInfo.environment) -> URL {
        if let named = environment["GHPR_SAVED_VIEWS_FIXTURE_DIR"], !named.isEmpty {
            return URL(fileURLWithPath: named, isDirectory: true)
        }
        return FileManager.default.temporaryDirectory
            .appendingPathComponent("ghpr-saved-views-fixture-\(UUID().uuidString)", isDirectory: true)
    }

    /// The decision, with no trap in it, so a test can ask what a name means.
    ///
    /// Five valid values are the whole set: a misspelling must not become a sixth mode that seeds
    /// nothing, because a UI case would then fail on a missing element and look like broken UI.
    static func mode(for raw: String?) -> SavedViewsFixtureMode? {
        guard let raw, !raw.isEmpty else { return nil }
        return SavedViewsFixtureMode(rawValue: raw)
    }

    /// The mode a launch asked for: `nil` when none was asked for, a loud stop when the name is wrong.
    ///
    /// The name is logged before the trap: in a UI-test host `assertionFailure` traps the process and
    /// the report says the app crashed, which would hide that the argument was simply misspelled.
    static func named(_ raw: String?, environment: [String: String] = ProcessInfo.processInfo.environment) -> SavedViewsFixtureMode? {
        let requested = raw ?? environment[environmentKey]
        guard let requested, !requested.isEmpty else { return nil }
        guard let mode = mode(for: requested) else {
            let message = "GHPR_SAVED_VIEWS_FIXTURE=\(requested) is not one of \(allCases.map(\.rawValue))"
            NSLog("%@", message)
            assertionFailure(message)
            return nil
        }
        return mode
    }

    static let environmentKey = "GHPR_SAVED_VIEWS_FIXTURE"

    /// The seed for this mode: one milestone view, visible, pinned so it also carries a shortcut.
    ///
    /// Every mode carries an evaluation — a mode with none would exercise "no answer this round",
    /// which is a different question from any of these four.
    func seed() -> SavedViewsFixtureSeed {
        if self == .allSections {
            return Self.allSectionsSeed()
        }
        let fetchedAt = Date(timeIntervalSince1970: 1_700_000_000)
        let unknown = self == .membershipUnknown
        let counts: (merged: Int, open: Int) = self == .zeroOfZero ? (0, 0) : (2, 1)
        let progress = SavedViewMilestoneProgress(
            repository: "sampleorg/sampleorg",
            title: "Milestone 1.0",
            mergedCount: counts.merged,
            openCount: counts.open,
            closedUnmergedCount: 0,
            fetchedAt: fetchedAt
        )
        // These numbers name pull requests the fixture host really loads, so a row in this list can be
        // matched to a snapshot row and show real CI and review. The last one is deliberately not in
        // the list: one screen carries both kinds, which is the contrast a matched row has to be read
        // against. The counts are unchanged, so every existing case still sees the same rows.
        var rows: [SavedViewEvaluationPR] = self == .zeroOfZero ? [] : [
            Self.row(number: 1001),
            Self.row(number: 1002, repository: "example/a-very-long-repository-name-for-native-panel-layout"),
            Self.row(number: 9999)
        ]
        if self == .filterRows {
            // A tracked row with no native conflict or CI failure exercises the view-rule
            // badges even when the native indicators have nothing to draw.
            rows[0] = Self.row(number: 1001, blocked: true)
        }
        let answer = SavedViewEvaluation(
            id: Self.viewID,
            name: "Milestone",
            kind: SavedViewKind.milestone.rawValue,
            scope: SavedViewScope.personal.rawValue,
            isPinned: true,
            isHidden: false,
            lastSyncedAt: fetchedAt,
            prs: rows,
            membershipKnown: !unknown,
            progress: progress,
            incompleteSources: []
        )
        let view = SavedViewDefinition(
            id: Self.viewID,
            name: "Milestone",
            icon: "flag",
            kind: .milestone,
            display: ViewDisplay(pinned: true)
        )
        var views = [view]
        var evaluations = [Self.viewID: answer]
        if self == .filterRows, let mention = rows.last,
           let mentionsView = BuiltinViews.definitions.first(where: { $0.id == BuiltinViews.mentionsID }) {
            views.append(mentionsView)
            evaluations[mentionsView.id] = SavedViewEvaluation(
                id: mentionsView.id, name: mentionsView.name, kind: mentionsView.kind.rawValue,
                scope: mentionsView.scope.rawValue, isPinned: false, isHidden: false,
                lastSyncedAt: fetchedAt, prs: [mention], membershipKnown: true,
                progress: nil, incompleteSources: []
            )
        }
        return SavedViewsFixtureSeed(views: views, evaluations: evaluations, load: .received)
    }

    /// `All` with real sections: `My PRs` first, a pinned `Reviews` section after it, and a view
    /// nothing pinned. PR 1001 is in both drawn sections, so the union — not the sum — is what the
    /// bar and the overview must show; PR 9999 is cached but in no section.
    private static func allSectionsSeed() -> SavedViewsFixtureSeed {
        let fetchedAt = Date(timeIntervalSince1970: 1_700_000_000)
        let authored = SavedViewDefinition(
            id: BuiltinViews.authoredID,
            name: "My PRs",
            icon: "person.crop.circle",
            kind: .builtin,
            display: ViewDisplay(pinned: false)
        )
        let reviews = SavedViewDefinition(
            id: BuiltinViews.reviewRequestedID,
            name: "Reviews",
            icon: "eye",
            kind: .builtin,
            display: ViewDisplay(pinned: true)
        )
        let mentions = SavedViewDefinition(
            id: BuiltinViews.mentionsID,
            name: "Mentions",
            icon: "at",
            kind: .builtin,
            display: ViewDisplay(pinned: false)
        )
        func evaluation(_ definition: SavedViewDefinition, _ prs: [SavedViewEvaluationPR]) -> SavedViewEvaluation {
            SavedViewEvaluation(
                id: definition.id,
                name: definition.name,
                kind: definition.kind.rawValue,
                scope: definition.scope.rawValue,
                isPinned: definition.display.pinned,
                isHidden: false,
                lastSyncedAt: fetchedAt,
                prs: prs,
                membershipKnown: true,
                progress: nil,
                incompleteSources: []
            )
        }
        return SavedViewsFixtureSeed(
            views: [authored, reviews, mentions],
            evaluations: [
                authored.id: evaluation(authored, [Self.row(number: 1001)]),
                reviews.id: evaluation(reviews, [
                    Self.row(number: 1001),
                    Self.row(number: 1002, repository: "example/a-very-long-repository-name-for-native-panel-layout")
                ]),
                mentions.id: evaluation(mentions, [Self.row(number: 9999)])
            ],
            load: .received
        )
    }

    private static func row(
        number: Int,
        repository: String = "example/project",
        blocked: Bool = false
    ) -> SavedViewEvaluationPR {
        SavedViewEvaluationPR(
            repository: repository,
            number: number,
            title: "PR \(number)",
            authorLogin: "alice",
            url: URL(string: "https://github.com/\(repository)/pull/\(number)")!,
            stageRaw: PRStage.inReview.rawValue,
            actorRaw: NextActor.reviewer.rawValue,
            blockers: blocked ? [BlockerKind.mergeConflict, .ciFailed, .stale, .unassignedReview].map {
                SavedViewAPIBlocker(kind: $0.rawValue, isBlocking: true, severity: 3, count: nil, since: nil)
            } : [],
            updatedAt: Date(timeIntervalSince1970: 1_700_000_000 + Double(number)),
            mergedAt: nil
        )
    }
}
#endif
