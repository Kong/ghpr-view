import SwiftUI

extension SavedViewPhase {
    /// The phases in which the Milestones view draws its sections. `membershipUnknown` is included
    /// on purpose: partial evidence still has known sections, and the view itself says the grouping
    /// may be incomplete instead of hiding them behind a generic unknown message.
    var showsMilestoneSections: Bool {
        switch self {
        case .ready, .incomplete, .membershipUnknown: return true
        case .notYetEvaluated, .loading, .failed: return false
        }
    }
}

/// The Milestones built-in view as sections, shared by the panel and the Workspace window.
///
/// Rows are supplied by the caller so both surfaces keep using the full `PRRowView` and its row
/// actions; this view owns only the section frame, the header, folding and the explicit empty and
/// incomplete-evidence states.
struct MilestoneSectionsView: View {
    let data: MilestoneViewData
    let profileID: String
    @Binding var collapseState: MilestoneSectionCollapseState
    let now: Date
    var calendar: Calendar = .current
    var isFilterActive: Bool = false
    var phase: SavedViewPhase = .ready
    let rowContent: (MilestoneRowViewData) -> AnyView

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let sources = MilestoneSectionsMessages.sourcesNotice(for: phase) {
                notice(sources, identifier: "milestone-sources-incomplete")
            }
            if let unknown = MilestoneSectionsMessages.membershipNotice(for: phase) {
                notice(unknown, identifier: "milestone-membership-unknown")
            }
            if data.groupingMayBeIncomplete {
                incompleteNotice
            }
            if data.sections.isEmpty {
                if let empty = MilestoneSectionsMessages.emptyState(for: phase, isFilterActive: isFilterActive) {
                    emptyState(empty.title, detail: empty.detail)
                }
            } else {
                ForEach(data.sections) { section in
                    sectionView(section)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var incompleteNotice: some View {
        VStack(alignment: .leading, spacing: 2) {
            if data.unplacedRowCount > 0 {
                Text("Grouping may be incomplete: milestone evidence was not read for \(data.unplacedRowCount) open PR(s).")
            }
            if data.droppedTrackedMilestones > 0 {
                Text("\(data.droppedTrackedMilestones) tracked milestone(s) could not be placed.")
            }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .accessibilityIdentifier("milestone-grouping-incomplete")
    }

    private func notice(_ text: String, identifier: String) -> some View {
        Text(text)
            .font(.caption)
            .foregroundStyle(.secondary)
            .accessibilityIdentifier(identifier)
    }

    private func emptyState(_ title: String, detail: String?) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.system(size: 12, weight: .medium))
            if let detail {
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("milestone-empty-state")
    }

    private func sectionView(_ section: MilestoneSectionViewData) -> some View {
        let isCollapsed = collapseState.isCollapsed(profileID: profileID, sectionID: section.id)
        return VStack(alignment: .leading, spacing: 4) {
            Button {
                collapseState.toggle(profileID: profileID, sectionID: section.id)
            } label: {
                header(section, isCollapsed: isCollapsed)
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("milestone-section-toggle-\(section.id)")
            .accessibilityValue(isCollapsed ? "collapsed" : "expanded")

            if !isCollapsed {
                if section.rows.isEmpty {
                    Text(MilestoneSectionsMessages.sectionEmptyMessage(isFilterActive: isFilterActive))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.leading, 16)
                        .accessibilityIdentifier("milestone-section-empty-\(section.id)")
                } else {
                    LazyVStack(alignment: .leading, spacing: 4) {
                        ForEach(section.rows) { row in
                            rowContent(row)
                                .accessibilityElement(children: .contain)
                                .accessibilityIdentifier("milestone-row-\(row.identity)")
                        }
                    }
                    .padding(.leading, 4)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("milestone-section-\(section.id)")
    }

    private func header(_ section: MilestoneSectionViewData, isCollapsed: Bool) -> some View {
        HStack(spacing: 6) {
            Image(systemName: isCollapsed ? "chevron.right" : "chevron.down")
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(.secondary)
                .frame(width: 10)
            Text("\(section.repository) / \(section.title)")
                .font(.system(size: 12, weight: .semibold))
                .lineLimit(1)
                .truncationMode(.middle)
            if section.isTracked {
                Image(systemName: "pin.fill")
                    .font(.system(size: 8))
                    .foregroundStyle(.secondary)
                    .accessibilityLabel("Tracked milestone")
            }
            Spacer(minLength: 6)
            if let due = MilestoneDueLabel.text(dueOn: section.dueOn, now: now, calendar: calendar) {
                Text(due)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Text("\(section.openCount) Open PR\(section.openCount == 1 ? "" : "s")")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            if let cached = section.cachedOpenCount {
                Text("· \(cached) total")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                    .accessibilityLabel("\(cached) open PRs on GitHub")
            }
        }
        .padding(.vertical, 3)
        .padding(.horizontal, 4)
        .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 5))
        .contentShape(Rectangle())
    }
}

/// The loading and emptiness wording the Milestones section layer shows, shared by the menu bar
/// panel and the Workspace window.
///
/// Keeping the decisions as pure functions lets both surfaces (and their tests) agree that an
/// unknown membership is never drawn as "no milestones", and that partial sources keep their
/// notice while the sections that are known still render.
enum MilestoneSectionsMessages {
    static let noMilestones = "No milestones yet"
    static let noMilestonesDetail = "Milestones appear here when a tracked milestone exists or a collected open PR belongs to one."
    static let filteredEmpty = "No PRs match this filter"
    static let membershipUnknown = "This view's PRs are unknown right now"
    static let partialEmpty = "No PRs in the data collected so far."
    static let sectionEmpty = "No open PRs in this milestone yet."

    static func sourcesNotice(for phase: SavedViewPhase) -> String? {
        if case .incomplete(let sources) = phase, !sources.isEmpty {
            return "Some sources were not read: \(sources.joined(separator: ", "))"
        }
        return nil
    }

    static func membershipNotice(for phase: SavedViewPhase) -> String? {
        phase == .membershipUnknown ? membershipUnknown : nil
    }

    static func emptyState(
        for phase: SavedViewPhase,
        isFilterActive: Bool
    ) -> (title: String, detail: String?)? {
        if isFilterActive { return (filteredEmpty, nil) }
        switch phase {
        case .membershipUnknown:
            // The unknown notice above already says the state.
            return nil
        case .incomplete:
            return (partialEmpty, nil)
        case .ready:
            return (noMilestones, noMilestonesDetail)
        case .notYetEvaluated, .loading, .failed:
            return (noMilestones, noMilestonesDetail)
        }
    }

    static func sectionEmptyMessage(isFilterActive: Bool) -> String {
        isFilterActive ? filteredEmpty : sectionEmpty
    }
}
