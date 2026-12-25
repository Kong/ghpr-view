import AppKit
import SwiftUI

/// Navigation and actions the workspace hands to its content. Injected by the app so a view never
/// reaches for a window or Settings store it does not own.
struct SavedViewsWorkspaceActions {
    var openProfileSettings: (ProfileSettingsIntent) -> Void = { _ in }
    var performAllGuideAction: (AllGuideAction) -> Void = { _ in }
}

// MARK: - Saved Views E · the workspace window
//
// Native three columns: views on the left, the selected view's rows in the middle, and the row the
// user opened on the right. Every value here comes from `SavedViewWorkspaceModel`, which in turn
// takes them from the adapter: this file lays them out and judges nothing. In particular it never
// decides whether a list is empty — `columns` is nil only when the round has no answer for the view,
// and that case says so rather than drawing an empty list.

struct SavedViewWorkspaceView: View {
    @ObservedObject var model: SavedViewWorkspaceModel
    var actions: SavedViewsWorkspaceActions = SavedViewsWorkspaceActions()
    @State private var mode: Mode = .views
    @State private var showingAll = false
    @State private var milestoneCollapseState = MilestoneSectionCollapseState()

    /// The two things this window can show. Team Ops is offered only when the active profile has a
    /// team roster, so a personal profile never gets a tab that can only say "no team".
    private enum Mode: Hashable {
        case views
        case teamOps
    }

    /// The window shows whichever view the model's profile-scoped selection resolves to; opening it
    /// on a particular view is `SavedViewsWorkspaceWindow.show(viewID:)`'s job, not a private copy.
    init(model: SavedViewWorkspaceModel, actions: SavedViewsWorkspaceActions = SavedViewsWorkspaceActions()) {
        self.model = model
        self.actions = actions
    }

    var body: some View {
        VStack(spacing: 0) {
            if model.hasTeamOps {
                Picker("Workspace", selection: $mode) {
                    Text("Views").tag(Mode.views)
                    Text("Team Ops").tag(Mode.teamOps)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
                .padding(.vertical, 6)
                .accessibilityIdentifier("workspace-mode")
                Divider()
            }
            if mode == .teamOps, model.hasTeamOps {
                TeamOpsView(
                    summary: model.teamOps(for: currentViewID),
                    setup: model.teamOpsSetup,
                    onOpenTeamSettings: { actions.openProfileSettings(.editTeam) },
                    onApplyTeamViews: { actions.openProfileSettings(.applyRecommendedViews) },
                    onOpenViewsSettings: { actions.openProfileSettings(.editViews) }
                )
                    .accessibilityIdentifier("workspace-team-ops")
            } else {
                HSplitView {
                    sidebar
                        .frame(minWidth: 180, idealWidth: 220, maxWidth: 320)
                    rowsColumn
                        .frame(minWidth: 320, idealWidth: 520)
                    detailColumn
                        .frame(minWidth: 260, idealWidth: 360, maxWidth: 560)
                }
            }
        }
        .frame(minWidth: 820, minHeight: 460)
        // No identifiers of my own here. Two were added for a UI case and both turned out to be absent
        // from the accessibility tree — an identifier on `HSplitView` and one on a zero-size,
        // transparent `Text` — so a case asserting them could never pass for the right reason. The
        // window carries its own identifier and the sidebar already exposes which row is selected.
        .onAppear {
            // A personal profile has no Team Ops: leaving the mode on it would show an empty pane
            // after a switch.
            if !model.hasTeamOps { mode = .views }
        }
        .onChange(of: model.hasTeamOps) { hasTeamOps in
            if !hasTeamOps { mode = .views }
        }
    }

    // MARK: - Left

    private var sidebar: some View {
        List(selection: Binding(
            get: { showingAll ? PinnedSlots.allID : model.workspaceSelection.viewID },
            set: { viewID in
                if viewID == PinnedSlots.allID {
                    showingAll = true
                } else {
                    showingAll = false
                    model.selectWorkspace(viewID)
                }
            }
        )) {
            Text("All")
                .tag(PinnedSlots.allID)
            ForEach(model.switcherItems(), id: \.viewID) { item in
                HStack(spacing: 6) {
                    Text(item.name)
                        .lineLimit(1)
                    if item.hasFilter {
                        Image(systemName: "line.3.horizontal.decrease.circle")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .tag(item.viewID)
            }
        }
    }

    // MARK: - Middle

    @ViewBuilder
    private var rowsColumn: some View {
        if showingAll {
            if let overview = model.allOverview {
                ScrollView {
                    AllOverviewSectionsView(
                        overview: overview,
                        isCollapsed: { model.isAllSectionCollapsed($0) },
                        toggleSection: { model.toggleAllSection($0) },
                        openView: { viewID in
                            showingAll = false
                            model.selectWorkspace(viewID)
                        },
                        guideAction: actions.performAllGuideAction,
                        rowContent: workspaceAllRow,
                        milestoneRowContent: workspaceAllMilestoneRow
                    )
                    .padding(8)
                }
                .accessibilityIdentifier("workspace-all-overview")
            } else {
                statusMessage(Text("All has not been read yet"))
            }
        } else {
            let columns = columns
            let phase = columns?.phase ?? model.unevaluatedPhase
            Group {
                if currentViewID == BuiltinViews.milestonesID, phase.showsMilestoneSections {
                    milestoneRows(model.milestones(for: currentViewID) ?? .empty, phase: phase)
                } else {
                    switch phase {
                    case .notYetEvaluated:
                        statusMessage(Text("This view has not been read yet."))
                    case .loading:
                        statusMessage(Text("Loading…"))
                    case .failed(let reason):
                        statusMessage(Text("Could not load: \(reason)"))
                    case .membershipUnknown:
                        statusMessage(Text("This view's PRs are unknown right now"))
                    case .incomplete(let sources):
                        VStack(alignment: .leading, spacing: 8) {
                            Text("Some sources were not read: \(sources.joined(separator: ", "))")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 8)
                            if let columns, !columns.rows.isEmpty {
                                rowsList(columns.rows)
                            } else {
                                statusMessage(Text("No PRs in the data collected so far."))
                            }
                        }
                    case .ready:
                        if let columns, !columns.rows.isEmpty {
                            rowsList(columns.rows)
                        } else {
                            statusMessage(columns?.hasActiveFilter == true ? Text("No PRs match this filter") : Text("No PRs"))
                        }
                    }
                }
            }
        }
    }

    private func milestoneRows(_ data: MilestoneViewData, phase: SavedViewPhase) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 8) {
                if let focus = model.milestoneSectionFocus {
                    HStack(spacing: 8) {
                        Text("Milestone: \(focus.title)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        Spacer(minLength: 8)
                        Button("Show All Milestones") { model.clearMilestoneSectionFocus() }
                            .buttonStyle(.link)
                            .font(.caption)
                    }
                    .accessibilityElement(children: .contain)
                    .accessibilityIdentifier("workspace-milestone-focus")
                }
                MilestoneSectionsView(
                    data: data,
                    profileID: model.activeMilestoneProfileID,
                    collapseState: $milestoneCollapseState,
                    now: Date(),
                    isFilterActive: model.hasMilestoneFilter(for: currentViewID),
                    phase: phase,
                    rowContent: { row in AnyView(milestoneRowView(row)) }
                )
            }
            .padding(8)
        }
    }

    private func milestoneRowView(_ row: MilestoneRowViewData) -> some View {
        let saved = row.savedViewRow
        let open = { model.open(saved.ref, in: currentViewID) }
        return Group {
            if let pr = model.matchedMilestonePR(for: row.snapshot) {
                PRRowView(pr: pr, onOpen: open, onOpenJira: { _ in }, onCopyURL: {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(saved.url.absoluteString, forType: .string)
                }, isPinned: saved.isPinned, showJiraTicket: false,
                savedViewBlockers: saved.blockers)
            } else {
                ExternalSavedPRRow(row: saved, onOpen: open)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("workspace-row-\(saved.ref.identifier)")
    }

    private func workspaceAllRow(_ row: SavedViewRow, viewID: String) -> AnyView {
        let open = { model.open(row.ref, in: PinnedSlots.allID) }
        if let pr = model.matchedPR(for: row) {
            return AnyView(PRRowView(pr: pr, onOpen: open, onOpenJira: { _ in }, onCopyURL: {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(row.url.absoluteString, forType: .string)
            }, isPinned: row.isPinned, showJiraTicket: false, savedViewBlockers: row.blockers)
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("workspace-all-row-\(viewID)-\(row.ref.identifier)"))
        }
        return AnyView(ExternalSavedPRRow(row: row, onOpen: open)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("workspace-all-row-\(viewID)-\(row.ref.identifier)"))
    }

    private func workspaceAllMilestoneRow(_ row: MilestoneRowViewData) -> AnyView {
        let saved = row.savedViewRow
        let open = { model.open(saved.ref, in: PinnedSlots.allID) }
        if let pr = model.matchedMilestonePR(for: row.snapshot) {
            return AnyView(PRRowView(pr: pr, onOpen: open, onOpenJira: { _ in }, onCopyURL: {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(saved.url.absoluteString, forType: .string)
            }, isPinned: saved.isPinned, showJiraTicket: false, savedViewBlockers: saved.blockers)
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("workspace-all-milestone-row-\(saved.ref.identifier)"))
        }
        return AnyView(ExternalSavedPRRow(row: saved, onOpen: open)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("workspace-all-milestone-row-\(saved.ref.identifier)"))
    }

    private func rowsList(_ rows: [SavedViewRow]) -> some View {
        List {
            ForEach(rows, id: \.ref) { row in
                rowView(row)
            }
        }
    }

    private func rowView(_ row: SavedViewRow) -> some View {
        let open = { model.open(row.ref, in: currentViewID) }
        return Group {
            if let pr = model.matchedPR(for: row) {
                PRRowView(pr: pr, onOpen: open, onOpenJira: { _ in }, onCopyURL: {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(row.url.absoluteString, forType: .string)
                }, isPinned: row.isPinned, showJiraTicket: false,
                savedViewBlockers: row.blockers)
            } else {
                ExternalSavedPRRow(row: row, onOpen: open)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("workspace-row-\(row.ref.identifier)")
    }

    // MARK: - Right

    private var detailColumn: some View {
        let detail = showingAll ? model.allDetail : (columns?.detail ?? model.milestoneDetail(for: currentViewID))
        return Group {
            if let detail {
                ScrollView {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(detail.title)
                            .font(.headline)
                        Text(detail.url.absoluteString)
                            .font(.caption)
                            .textSelection(.enabled)
                        if detail.blockers.isEmpty {
                            Text("No blockers")
                                .font(.caption)
                        } else {
                            ForEach(Array(detail.blockers.enumerated()), id: \.offset) { _, blocker in
                                Text(blocker.kind)
                                    .font(.caption)
                            }
                        }
                    }
                    .padding()
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            } else {
                Text("Select a pull request")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    private func statusMessage(_ text: Text) -> some View {
        text
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var currentViewID: String {
        // Already resolved against the catalog: a stored id this profile does not have falls back to
        // a visible view instead of leaving the middle column on "has not been read yet".
        model.workspaceSelection.viewID ?? ""
    }

    private var columns: SavedViewWorkspaceColumns? {
        model.columns(for: currentViewID)
    }
}
