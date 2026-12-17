import SwiftUI

/// The de-duplicated summary and the All sections shared by the panel and Workspace.
///
/// This view does no projection work: the sections, rows, counts, phases and Milestones grouping all
/// arrive in the one `AllOverview` built for the current refresh. `openView` is deliberately separate
/// from folding — on the panel it opens the named Workspace view, and in Workspace it selects that
/// view in place.
struct AllOverviewSectionsView: View {
    let overview: AllOverview
    let isCollapsed: (String) -> Bool
    let toggleSection: (String) -> Void
    let openView: (String) -> Void
    let guideAction: (AllGuideAction) -> Void
    let rowContent: (SavedViewRow, String) -> AnyView
    let milestoneRowContent: (MilestoneRowViewData) -> AnyView
    /// True while the panel's search field narrows these sections. The overview handed in is
    /// already filtered, so this only decides the empty-result sentence.
    var isSearching: Bool = false

    @State private var milestoneCollapseState = MilestoneSectionCollapseState()

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            total
            if overview.setup != .configured {
                AllSectionGuideView(
                    presentation: .singleSlot(for: overview.profileKind),
                    perform: guideAction
                )
            }
            if overview.sections.isEmpty {
                if overview.setup == .configured {
                    Text(isSearching ? "No PRs match this search" : "No All sections")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier(isSearching ? "all-sections-no-matches" : "all-sections-empty")
                }
            } else {
                if isSearching, visibleRowCount == 0 {
                    Text("No PRs match this search")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.vertical, 3)
                        .accessibilityIdentifier("all-sections-no-matches")
                }
                ForEach(overview.sections) { section in
                    sectionView(section)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("all-overview")
    }

    private var visibleRowCount: Int {
        overview.sections.reduce(0) { partial, section in
            let childRows = section.milestones?.sections.reduce(0) { $0 + $1.rows.count } ?? 0
            return partial + max(section.rows.count, childRows)
        }
    }

    private var total: some View {
        HStack(spacing: 5) {
            Text("All")
                .font(.system(size: 12, weight: .semibold))
            Spacer(minLength: 6)
            Text(totalText)
                .font(.caption)
                .foregroundStyle(.secondary)
                .accessibilityIdentifier("all-overview-total")
        }
        .padding(.horizontal, 4)
    }

    private var totalText: String {
        switch overview.total {
        case .complete(let count): return "\(count) unique PR\(count == 1 ? "" : "s")"
        case .incomplete(let partial): return "\(partial)+ known PR\(partial == 1 ? "" : "s") · partial"
        case .unknown: return "Unique PR count unknown"
        }
    }

    private func sectionView(_ section: AllSection) -> some View {
        let folded = isCollapsed(section.viewID)
        return VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Button {
                    toggleSection(section.viewID)
                } label: {
                    Image(systemName: folded ? "chevron.right" : "chevron.down")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 12, height: 20)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(folded ? "Expand \(section.title)" : "Collapse \(section.title)")
                .accessibilityIdentifier("all-section-toggle-\(section.viewID)")
                .accessibilityValue(folded ? "collapsed" : "expanded")

                Button {
                    openView(section.viewID)
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: section.icon ?? "list.bullet.rectangle")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.secondary)
                        Text(section.title)
                            .font(.system(size: 12, weight: .semibold))
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Open \(section.title)")
                .accessibilityIdentifier("all-section-open-\(section.viewID)")

                Spacer(minLength: 6)
                Text(Self.countText(section.count))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .accessibilityIdentifier("all-section-count-\(section.viewID)")
            }
            .padding(.vertical, 3)
            .padding(.horizontal, 4)
            .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 5))
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("all-section-header-\(section.viewID)")

            if !folded {
                sectionContents(section)
                    .padding(.leading, 4)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("all-section-\(section.viewID)")
    }

    @ViewBuilder
    private func sectionContents(_ section: AllSection) -> some View {
        if section.isMilestoneAggregate,
           section.phase.showsMilestoneSections,
           let milestones = section.milestones {
            MilestoneSectionsView(
                data: milestones,
                profileID: overview.profileID,
                collapseState: $milestoneCollapseState,
                now: Date(),
                phase: section.phase,
                rowContent: milestoneRowContent
            )
        } else {
            switch section.phase {
            case .notYetEvaluated:
                phaseMessage("This view has not been read yet.", code: "not-evaluated", viewID: section.viewID)
            case .loading:
                phaseMessage("Loading…", code: "loading", viewID: section.viewID)
            case .failed(let reason):
                phaseMessage("Could not load: \(reason)", code: "failed", viewID: section.viewID)
            case .membershipUnknown:
                phaseMessage("This view's PRs are unknown right now", code: "unknown", viewID: section.viewID)
            case .incomplete(let sources):
                VStack(alignment: .leading, spacing: 5) {
                    if !sources.isEmpty {
                        Text("Some sources were not read: \(sources.joined(separator: ", "))")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    flatRows(section)
                }
            case .ready:
                flatRows(section)
            }
        }
    }

    @ViewBuilder
    private func flatRows(_ section: AllSection) -> some View {
        if section.rows.isEmpty {
            Text("No PRs")
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(.vertical, 3)
                .accessibilityIdentifier("all-section-empty-\(section.viewID)")
        } else {
            LazyVStack(alignment: .leading, spacing: 4) {
                ForEach(section.rows, id: \.ref) { row in
                    rowContent(row, section.viewID)
                        .accessibilityElement(children: .contain)
                        .accessibilityIdentifier("all-row-\(section.viewID)-\(row.ref.identifier)")
                }
            }
        }
    }

    private func phaseMessage(_ message: String, code: String, viewID: String) -> some View {
        Text(message)
            .font(.caption)
            .foregroundStyle(.secondary)
            .padding(.vertical, 3)
            .accessibilityIdentifier("all-section-phase-\(code)-\(viewID)")
    }

    static func countText(_ count: SavedViewCount) -> String {
        guard let total = count.total else { return "PRs unknown" }
        if let blocked = count.blocked {
            return "\(total) PRs · \(blocked) blocked"
        }
        return "\(total) PRs"
    }
}
