import AppKit
import SwiftUI

// MARK: - Saved Views in the menu bar panel (#30)
//
// The panel is where a saved view is *used*: switch between the views that carry a shortcut, filter
// the selected view, read its milestone bar, and jump to the Workspace window for the long form.
//
// Two rules this file is built on:
//
// * **Nothing here decides.** Selection, the filter, the pin order and the shortcut map all live in
//   `SavedViewUIStateController`; the rows, the counts and the progress all arrive already derived in
//   `SavedViewRenderedView`. A second opinion in a view is how two surfaces start disagreeing about
//   the same number.
// * **"Unknown" is drawn as unknown.** A count that could not be established is `nil`, a phase that
//   is not `.ready` says which way it is not ready, and a milestone bar without a `completion` shows
//   its counts and no percentage — never `0%`.

// MARK: - The one value the panel takes

/// A switcher entry as the panel needs it: identity plus the label to draw.
///
/// Deliberately narrower than the catalog: a name, an id, and nothing the panel could be tempted to
/// recompute. `shortcutIndex` and `hasFilter` are read from the controller so they cannot drift.
struct PRPanelSavedViewTab: Identifiable, Equatable {
    let id: String
    let name: String
}

/// Everything the panel needs to draw Saved Views, injected as one optional value.
///
/// When the app has not wired Saved Views yet, this is `nil` and the panel draws exactly what it
/// drew before — the reason adding this file cannot change existing behaviour.
struct PRPanelSavedViewsContext {
    let controller: SavedViewUIStateController
    /// The tabs to offer, catalog order, hidden views already excluded.
    let tabs: () -> [PRPanelSavedViewTab]
    /// This view's derived rows, or nil when this round has no evaluation for it.
    let rendered: (String) -> SavedViewRenderedView?
    /// The current profile's dynamic All projection, shared with the Workspace and its total.
    var allOverview: () -> AllOverview? = { nil }
    /// Open the native Settings window directly on the Views page.
    let openViewsSettings: () -> Void
    /// Open one named view in the Workspace. Used by All section titles, including unpinned views.
    var openWorkspaceView: (String) -> Void = { _ in }
    /// Route a single-slot All guide action through the shared Settings router.
    var performAllGuideAction: (AllGuideAction) -> Void = { _ in }
    var nativeRow: ((SavedViewRow, PullRequest, @escaping () -> Void) -> AnyView)? = nil
    /// The snapshot row for a PR, when the app can associate one.
    ///
    /// `nil` means this PR is not in the snapshot. That is not the same as "no CI" or "no conflict":
    /// the card draws it as not collected. Association is looked up here, once per row, and never
    /// re-derived in the view.
    var snapshotRow: ((_ repository: String, _ number: Int) -> PullRequest?)? = nil
    /// The native pull request matching a Milestones row's winning observation. Milestones chooses
    /// the newest copy of a pull request, which need not be the copy `snapshotRow` kept for the key.
    var milestoneSnapshotRow: ((_ snapshot: LocalPRSnapshot) -> PullRequest?)? = nil
    /// The bar the saved list implies, in slot order.
    ///
    /// Produced by `PinnedSlotsAdapter.slots(from:)` from the list this round actually saved — the
    /// panel never derives a second arrangement, and it does not care whether Settings is open.
    /// The default is the fixed slot alone: a panel wired without a list shows `All` and nothing it
    /// cannot vouch for.
    var slots: () -> PinnedSlots = {
        PinnedSlots(pinning: [], fixed: PinnedSlots.allID, resolving: { _ in false })
    }
    /// This round's reading for a slot. `nil` means the round did not read it, which the bar draws
    /// as no number at all rather than as a zero.
    ///
    /// The panel computes none of this itself: the same readings feed the status item, so a number
    /// on the bar and a number in the menu bar cannot come from two different sums.
    var readings: (String) -> SlotReading? = { _ in nil }
    /// This round's Milestones sections, built for the active profile.
    var milestones: () -> MilestoneViewData = { .empty }
    /// The profile those sections belong to; fold state is keyed by it so profiles cannot share it.
    var profileID: () -> String = { "" }
}

// MARK: - Switcher, filter, progress

struct PRPanelSavedViewsBar: View {
    let context: PRPanelSavedViewsContext
    @ObservedObject var controller: SavedViewUIStateController
    /// The selected view, nil for "All" (the panel's ordinary list).
    let selectedViewID: String?
    let onSelect: (String?) -> Void
    let onToggleNumber: (String) -> Void
    let activePriorityViewID: String?
    let onClearPriority: () -> Void

    @State private var filterText: String = ""
    @FocusState private var filterFocused: Bool

    private var tabs: [PRPanelSavedViewTab] { context.tabs() }
    private var activeFilter: SavedViewQuickFilter? {
        guard let selectedViewID else { return nil }
        return controller.filter(for: selectedViewID)
    }

    private var hasFilter: Bool { activeFilter?.isEmpty == false }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                switcher
                Spacer(minLength: 0)
                Button(action: context.openViewsSettings) {
                    Image(systemName: "slider.horizontal.3")
                        .frame(width: 26, height: 26)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Open Views Settings")
                .accessibilityLabel("Open Views Settings")
                .accessibilityIdentifier("panel-saved-view-settings")
            }

            if let selectedViewID {
                filterRow(for: selectedViewID)
            }
            if let selectedViewID, activePriorityViewID == selectedViewID {
                HStack {
                    Text("Showing high-priority PRs")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Clear", action: onClearPriority)
                        .buttonStyle(.link)
                        .accessibilityIdentifier("panel-saved-view-clear-priority")
                }
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("panel-saved-view-priority-filter")
            }
        }
        // `children: .contain` must come first: without it the identifier turns this bar into a
        // single element and every descendant inherits it, which erased the buttons' own ids.
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("panel-saved-views-bar")
        .onChange(of: selectedViewID) { newValue in
            // The field shows the selected view's stored filter, not a leftover from the last view.
            filterText = newValue.map { controller.filter(for: $0).text } ?? ""
        }
        .onAppear {
            filterText = selectedViewID.map { controller.filter(for: $0).text } ?? ""
        }
    }

    /// One row, drawn by the same rail Settings previews.
    ///
    /// It replaces the old two-line switcher rather than sitting beside it: two bars would be two
    /// appearances for one arrangement. Reads are `nil` here on purpose — a number the panel has
    /// not been given is not drawn as a zero.
    private var switcher: some View {
        // The fixed `All` slot draws the projection's union, not the round's whole open list: a view's
        // rows are filtered, and one pull request can be in two sections. Every other slot reads the
        // round's own value, unchanged.
        let allReading = context.allOverview().map(AllSlotReading.reading(for:))
        let reading: (String) -> SlotReading? = { id in
            id == PinnedSlots.allID ? allReading : context.readings(id)
        }
        let items = SavedViewsRail.items(
            slots: context.slots(),
            isPreview: false,
            title: { id in
                if id == PinnedSlots.allID { return "All" }
                return tabs.first { $0.id == id }?.name ?? id
            },
            reading: reading,
            isSubFilterOn: { $0 == activePriorityViewID }
        )
        return SavedViewsRailTrack(
            arrangement: SavedViewsRailTrack.Arrangement(
                profileID: controller.profileID,
                items: items,
                selection: selectedViewID ?? PinnedSlots.allID
            ),
            onSelect: { id in onSelect(id == PinnedSlots.allID ? nil : id) },
            onToggleNumber: onToggleNumber
        )
    }

    private func filterRow(for viewID: String) -> some View {
        HStack(spacing: 6) {
            TextField("Filter this view", text: $filterText)
                .textFieldStyle(.plain)
                .focused($filterFocused)
                .onSubmit { commitFilter(for: viewID) }
                .onExitCommand {
                    // Esc: clear the filter when there is one, otherwise let the panel close.
                    if activePriorityViewID == viewID {
                        onClearPriority()
                    } else if hasFilter || !filterText.isEmpty {
                        filterText = ""
                        commitFilter(for: viewID)
                    } else {
                        filterFocused = false
                    }
                }
                .accessibilityIdentifier("panel-saved-view-filter")

            if hasFilter {
                Button {
                    filterText = ""
                    controller.clearFilter(for: viewID)
                } label: {
                    Image(systemName: "xmark.circle.fill")
                }
                .buttonStyle(.plain)
                .help("Clear this view's filter")
                .accessibilityIdentifier("panel-saved-view-filter-clear")
            }
        }
    }

    /// Commits free text only; stage / actor / blocking facets stay as they are, because the panel
    /// shows one text field and must not silently reset the other parts of the filter.
    private func commitFilter(for viewID: String) {
        var filter = controller.filter(for: viewID)
        filter.text = filterText
        controller.setFilter(filter, for: viewID)
    }
}

/// Draws the filter rail for one Profile and cross-fades it when the committed Profile changes.
///
/// The rail's identity is the Profile id, not the selection, and that is the whole point
/// (`SavedViewsRailTransitionPlanner`): switching filters inside a Profile keeps the same view so the
/// glass slides, while switching Profile replaces the view so the two arrangements — four cells and
/// one, say — are each drawn at their own size and never interpolate their widths. The fade is the
/// only thing the transition adds; the layout is not animated between the two shapes.
private struct SavedViewsRailTrack: View {
    /// One drawn arrangement: the cells, which one is selected, and the Profile that produced them.
    /// Kept together so the rail can hold the *old* arrangement (items and selection) while the new
    /// one is already being drawn — the old layer fades using its own layout, not the new one's.
    struct Arrangement: Equatable {
        let profileID: String
        let items: [SavedViewsRailItem]
        let selection: String?
    }

    /// The arrangement the caller wants drawn now.
    let arrangement: Arrangement
    let onSelect: (String) -> Void
    let onToggleNumber: (String) -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// What the interactive rail draws. Mirrors `arrangement`; it lags it only for the one update that
    /// swaps a Profile, which is what lets the frame change and the snap happen in the same update.
    @State private var shown: Arrangement
    /// The arrangement fading out, kept whole so it draws with its own cells and selection.
    @State private var outgoing: Arrangement?
    @State private var shownOpacity: Double = 1
    @State private var outgoingOpacity: Double = 0
    /// Snap the glass to its destination for the update that swaps a Profile, then release it.
    @State private var snapFrames = false
    /// Bumped when a cross-dissolve begins (and when an instant swap cancels one). It both cancels any
    /// in-flight `task` and, being an id the task restarts on, lets the initial 0/1 opacities be laid
    /// out *before* the animation runs — otherwise SwiftUI coalesces the two writes and the fade never
    /// draws its start frame.
    @State private var fadeToken = 0

    init(
        arrangement: Arrangement,
        onSelect: @escaping (String) -> Void,
        onToggleNumber: @escaping (String) -> Void
    ) {
        self.arrangement = arrangement
        self.onSelect = onSelect
        self.onToggleNumber = onToggleNumber
        _shown = State(initialValue: arrangement)
    }

    var body: some View {
        // `leading`, not the default centre: the outgoing arrangement may be wider than the incoming
        // one, and both share the same left edge so the row does not jump when the wider one finishes
        // fading.
        ZStack(alignment: .leading) {
            if let outgoing {
                // The old arrangement, purely decorative for the length of the fade: it cannot take a
                // click or reach assistive readers, so once a switch starts only the new rail is
                // operable.
                rail(outgoing)
                    .opacity(outgoingOpacity)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
            rail(shown)
                .opacity(shownOpacity)
        }
        .onChange(of: arrangement) { newValue in
            switch SavedViewsRailTransitionPlanner.plan(
                fromProfileID: shown.profileID,
                toProfileID: newValue.profileID,
                reduceMotion: reduceMotion
            ) {
            case .crossDissolve:
                beginCrossDissolve(to: newValue)
            case .instant:
                // Reduce Motion: swap straight away and cancel any fade still in flight.
                fadeToken &+= 1
                endCrossDissolve()
                shown = newValue
            case .none:
                // Same Profile: only the new layer's content changes. The old layer and the fade
                // progress are left alone — a background count or selection update must not cut a
                // cross-dissolve that is still running.
                shown = newValue
            }
        }
    }

    /// Stage a cross-dissolve: the new arrangement is drawn but starts fully transparent, the old one
    /// starts opaque. The animation is started one runloop later, so the frame with those initial
    /// opacities is laid out first — starting it in the same update lets SwiftUI coalesce the two
    /// writes and the fade never draws its start frame.
    private func beginCrossDissolve(to newValue: Arrangement) {
        outgoing = shown
        shown = newValue
        snapFrames = true
        shownOpacity = 0
        outgoingOpacity = 1
        fadeToken &+= 1
        let token = fadeToken
        Task { @MainActor in
            await Task.yield()
            guard fadeToken == token else { return }
            withAnimation(.easeInOut(duration: SavedViewsRailTransitionPlanner.fadeDuration)) {
                shownOpacity = 1
                outgoingOpacity = 0
            }
            try? await Task.sleep(
                nanoseconds: UInt64((SavedViewsRailTransitionPlanner.fadeDuration + 0.02) * 1_000_000_000)
            )
            guard fadeToken == token else { return }
            endCrossDissolve()
        }
    }

    /// Put the rail back to a single steady layer.
    private func endCrossDissolve() {
        outgoing = nil
        outgoingOpacity = 0
        shownOpacity = 1
        snapFrames = false
    }

    private func rail(_ arrangement: Arrangement) -> some View {
        SavedViewsFilterRail(
            items: arrangement.items,
            selection: arrangement.selection,
            isPreview: false,
            isEnabled: true,
            onSelect: onSelect,
            onToggleNumber: onToggleNumber,
            // By slot position, so the key and the cell cannot disagree — computed from this
            // arrangement's own cells, so the fading layer's shortcuts match its cells too.
            keyHint: { id in arrangement.items.firstIndex { $0.id == id }.map { $0 + 1 } },
            snapFrames: snapFrames
        )
        // Key each layer by its Profile so a switch inserts a *fresh* rail that measures its own
        // geometry from scratch — the new pill is placed where the new cells actually are, not
        // carried over from the old arrangement's frames.
        .id(arrangement.profileID)
    }
}

struct PRPanelSavedViewProgressCard: View {
    let progress: SavedViewProgressDisplay

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Text(progress.title)
                    .font(.system(size: 11, weight: .semibold))
                    .lineLimit(1)
                Spacer(minLength: 0)
                // Only a known completion becomes a percentage. Counts without it is the honest
                // rendering of `merged=0, open=0`: the bar and its numbers, no 0%.
                if progress.hasPercentage, let completion = progress.completion {
                    Text(Self.percentageText(completion))
                        .font(.system(size: 11, weight: .semibold, design: .rounded))
                        .monospacedDigit()
                        .accessibilityIdentifier("panel-saved-view-progress-percentage")
                }
            }

            HStack(spacing: 10) {
                counter("Merged", progress.mergedCount)
                counter("Open", progress.openCount)
                counter("Closed", progress.closedUnmergedCount)
                Spacer(minLength: 0)
                // Freshness is the milestone read's own age, not the panel's last refresh.
                // TODO(#30, CoreBadger): switch to `progress.isStale(answeredAt:)` once the
                // `fetchedAt` passthrough lands; until then the age is shown as unknown rather than
                // guessed from `lastSyncedAt`, which is a different read.
                Text("age unknown")
                    .font(.system(size: 9))
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("panel-saved-view-progress-fetched")
            }
        }
        .padding(7)
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(Color.primary.opacity(0.05))
        )
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("panel-saved-view-progress")
    }

    private func counter(_ label: String, _ value: Int?) -> some View {
        HStack(spacing: 3) {
            Text(label)
                .font(.system(size: 9))
                .foregroundStyle(.secondary)
            Text(value.map(String.init) ?? "—")
                .font(.system(size: 10, weight: .medium, design: .rounded))
                .monospacedDigit()
        }
    }

    /// Whole percent for display, the same rounding the terminal and the Workspace use.
    static func percentageText(_ completion: Double) -> String {
        "\(Int((completion * 100).rounded()))%"
    }
}

// MARK: - The selected view's body

struct PRPanelSavedViewBody: View {
    let view: SavedViewRenderedView
    /// The panel's own context: a row's CI and review come from the pull request this context can
    /// look up, and an action that would do nothing is not offered.
    let context: PRPanelSavedViewsContext
    let onOpen: (SavedViewRow) -> Void
    let onTogglePin: (SavedViewRowRef) -> Void
    var priorityIdentities: Set<PullRequestIdentity>? = nil

    private var displayedRows: [SavedViewRow] {
        guard let priorityIdentities else { return view.allRows }
        return view.allRows.filter {
            priorityIdentities.contains(PullRequestIdentity(repository: $0.ref.repository, number: $0.ref.number))
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let progress = view.progress {
                PRPanelSavedViewProgressCard(progress: progress)
            }
            phaseBlock
        }
    }

    /// The phase decides what may be said. `.membershipUnknown` says so instead of showing an empty
    /// list, and an incomplete round says which sources were missing rather than "no PRs".
    @ViewBuilder
    private var phaseBlock: some View {
        switch view.phase {
        case .notYetEvaluated:
            message("Not evaluated yet", code: "notYetEvaluated")
        case .loading:
            message("Loading\u{2026}", code: "loading")
        case .failed(let reason):
            message("Could not load: \(reason)", code: "failed")
        case .membershipUnknown:
            message("This view's PRs are unknown right now", code: "membershipUnknown")
        case .ready, .incomplete:
            if case .incomplete(let sources) = view.phase, !sources.isEmpty {
                message("Some sources were not read: \(sources.joined(separator: ", "))", code: "incomplete")
            }
            rows
        }
    }

    @ViewBuilder
    private var rows: some View {
        if displayedRows.isEmpty {
            // Two different facts share one blank list, and saying the wrong one is a lie: a view
            // with no PRs is not the same as a filter that excluded them all.
            if view.filter.isEmpty && priorityIdentities == nil {
                message("No PRs", code: "empty")
            } else {
                message("No PRs match this filter", code: "noMatches")
            }
        } else {
            LazyVStack(alignment: .leading, spacing: 4) {
                ForEach(displayedRows, id: \.ref) { row in
                    let identity = "\(row.ref.identifier)"
                    Group {
                        if let matched = context.snapshotRow?(row.ref.repository, row.ref.number),
                           let native = context.nativeRow {
                            native(row, matched, { onTogglePin(row.ref) })
                        } else {
                            ExternalSavedPRRow(row: row, onOpen: { onOpen(row) }, onPin: { onTogglePin(row.ref) })
                        }
                    }
                    .accessibilityElement(children: .contain)
                    .accessibilityIdentifier("panel-saved-row-\(identity)")
                }
            }
        }
    }

    /// The phase is identified **by name**, not by its sentence: a test then asserts which phase
    /// rendered through the one channel this suite has proved (identifiers), and a copy edit cannot
    /// silently turn a real assertion into a passing one.
    private func message(_ text: String, code: String) -> some View {
        Text(text)
            .font(.system(size: 11))
            .foregroundStyle(.secondary)
            .padding(.vertical, 4)
            .accessibilityIdentifier("panel-saved-view-phase-\(code)")
    }

    /// The count line: unknown stays unknown.
    static func countText(_ count: SavedViewCount) -> String {
        guard let total = count.total else { return "PRs unknown" }
        if let blocked = count.blocked {
            return "\(total) PRs · \(blocked) blocked"
        }
        return "\(total) PRs"
    }
}

// MARK: - The Milestones view's sections

/// Draws the built-in Milestones view through the shared section view.
///
/// The panel keeps the same full `PRRowView` the `All` list uses by resolving each row back to its
/// `PullRequest` through the round's existing lookup; the quick filter is the stored panel filter
/// for this view, applied to the section rows without writing back into the round.
struct PRPanelMilestoneBody: View {
    let view: SavedViewRenderedView
    let context: PRPanelSavedViewsContext
    let onOpen: (SavedViewRow) -> Void
    let onTogglePin: (SavedViewRowRef) -> Void
    var priorityIdentities: Set<PullRequestIdentity>? = nil

    @State private var collapseState = MilestoneSectionCollapseState()

    private var displayedSections: MilestoneViewData {
        context.milestones().filtered(
            by: view.filter,
            priorityIdentities: priorityIdentities,
            pinOrder: context.controller.pinOrder(for: view.viewID)
        )
    }

    var body: some View {
        MilestoneSectionsView(
            data: displayedSections,
            profileID: context.profileID(),
            collapseState: $collapseState,
            now: Date(),
            isFilterActive: !view.filter.isEmpty || priorityIdentities != nil,
            phase: view.phase,
            rowContent: rowContent
        )
    }

    private func rowContent(_ row: MilestoneRowViewData) -> AnyView {
        let saved = row.savedViewRow
        let identifier = saved.ref.identifier
        let content: AnyView
        if let matched = context.milestoneSnapshotRow?(row.snapshot),
           let native = context.nativeRow {
            content = native(saved, matched, { onTogglePin(saved.ref) })
        } else {
            content = AnyView(ExternalSavedPRRow(
                row: saved,
                onOpen: { onOpen(saved) },
                onPin: { onTogglePin(saved.ref) }
            ))
        }
        return AnyView(content
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("panel-saved-row-\(identifier)"))
    }
}

// MARK: - The list area

/// Owns the choice between a saved view and the panel's ordinary list.
///
/// It observes the controller directly, so the selection is read from the one place that stores it,
/// and a change redraws this area instead of relying on the panel noticing.
struct PRPanelSavedViewsArea: View {
    let context: PRPanelSavedViewsContext
    /// The panel's ordinary body. Drawn unchanged while "All" is selected.
    let fallback: AnyView
    /// The panel's search field. `All` narrows its sections with it, as the ordinary list did
    /// before the sections replaced it; the fallback body reads it through the panel snapshot.
    let query: String
    /// The panel's active facet selections. The ordinary list applied them through the same
    /// predicate; `All` sections narrow by them with or without a query.
    let selections: [FacetFieldID: Set<String>]
    @ObservedObject private var controller: SavedViewUIStateController
    @Environment(\.panelGeometryInteraction) private var interaction
    @State private var priorityViewID: String?

    init(
        context: PRPanelSavedViewsContext,
        fallback: AnyView,
        query: String = "",
        selections: [FacetFieldID: Set<String>] = [:]
    ) {
        self.context = context
        self.fallback = fallback
        self.query = query
        self.selections = selections
        _controller = ObservedObject(wrappedValue: context.controller)
    }

    private var selectedViewID: String? { controller.menuBarListViewID }

    private var activePriorityReading: SlotReading? {
        guard let selectedViewID, selectedViewID == priorityViewID,
              let reading = context.readings(selectedViewID), reading.hasSubFilter, reading.count != nil
        else { return nil }
        return reading
    }

    private func togglePriority(_ id: String) {
        guard id != PinnedSlots.allID, let reading = context.readings(id),
              reading.hasSubFilter, reading.count != nil else { return }
        if priorityViewID == id, selectedViewID == id {
            priorityViewID = nil
        } else {
            priorityViewID = id
            controller.select(id, on: .menuBar)
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            PRPanelSavedViewsBar(
                context: context,
                controller: controller,
                selectedViewID: selectedViewID,
                onSelect: { id in
                    priorityViewID = nil
                    controller.select(id, on: .menuBar)
                },
                onToggleNumber: togglePriority,
                activePriorityViewID: activePriorityReading == nil ? nil : selectedViewID,
                onClearPriority: { priorityViewID = nil }
            )
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            Divider()

            if let selectedViewID {
                if let rendered = context.rendered(selectedViewID) {
                    ScrollView {
                        Group {
                            if selectedViewID == BuiltinViews.milestonesID,
                               rendered.phase.showsMilestoneSections {
                                PRPanelMilestoneBody(
                                    view: rendered,
                                    context: context,
                                    onOpen: { row in NSWorkspace.shared.open(row.url) },
                                    onTogglePin: { ref in controller.togglePin(ref, in: selectedViewID) },
                                    priorityIdentities: activePriorityReading?.filterIdentities
                                )
                            } else {
                                PRPanelSavedViewBody(
                                    view: rendered,
                                    context: context,
                                    onOpen: { row in NSWorkspace.shared.open(row.url) },
                                    onTogglePin: { ref in controller.togglePin(ref, in: selectedViewID) },
                                    priorityIdentities: activePriorityReading?.filterIdentities
                                )
                            }
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 8)
                    }
                } else {
                    // No evaluation for this view yet. Said plainly, rather than drawn as an empty
                    // list that would read as "this view has no PRs".
                    Text("This view has not been evaluated yet")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 8)
                }
            } else {
                if let overview = context.allOverview() {
                    let searching = AllOverviewSearch.isActive(query, selections: selections)
                    let filtered = AllOverviewSearch.filtered(
                        overview,
                        query: query,
                        selections: selections,
                        pullRequest: { row in context.snapshotRow?(row.ref.repository, row.ref.number) }
                    )
                    ScrollView {
                        AllOverviewSectionsView(
                            overview: filtered,
                            isCollapsed: { context.controller.isAllSectionCollapsed($0) },
                            toggleSection: { context.controller.toggleAllSection($0) },
                            openView: context.openWorkspaceView,
                            guideAction: context.performAllGuideAction,
                            rowContent: allRowContent,
                            milestoneRowContent: allMilestoneRowContent,
                            isSearching: searching
                        )
                        .padding(.horizontal, 10)
                        .padding(.vertical, 8)
                    }
                } else {
                    fallback
                }
            }
        }
        .onChange(of: selectedViewID) { id in
            if id != priorityViewID { priorityViewID = nil }
        }
        .onAppear {
            let priority = $priorityViewID
            interaction?.isSavedViewListDisplayed = { [weak controller] in controller?.menuBarListViewID != nil }
            interaction?.onClearSavedViewPriority = {
                guard priority.wrappedValue != nil else { return false }
                priority.wrappedValue = nil
                return true
            }
        }
        .onDisappear {
            interaction?.onClearSavedViewPriority = nil
            interaction?.isSavedViewListDisplayed = nil
        }
    }

    private func allRowContent(_ row: SavedViewRow, viewID: String) -> AnyView {
        let togglePin = { context.controller.togglePin(row.ref, in: viewID) }
        if let matched = context.snapshotRow?(row.ref.repository, row.ref.number),
           let native = context.nativeRow {
            return native(row, matched, togglePin)
        }
        return AnyView(ExternalSavedPRRow(
            row: row,
            onOpen: { NSWorkspace.shared.open(row.url) },
            onPin: togglePin
        ))
    }

    private func allMilestoneRowContent(_ row: MilestoneRowViewData) -> AnyView {
        let saved = row.savedViewRow
        let togglePin = { context.controller.togglePin(saved.ref, in: BuiltinViews.milestonesID) }
        if let matched = context.milestoneSnapshotRow?(row.snapshot),
           let native = context.nativeRow {
            return native(saved, matched, togglePin)
        }
        return AnyView(ExternalSavedPRRow(
            row: saved,
            onOpen: { NSWorkspace.shared.open(saved.url) },
            onPin: togglePin
        ))
    }
}
