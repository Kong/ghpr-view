import Foundation

/// What the Milestones view draws, independent of how the sections were aggregated.
///
/// `#59` owns section construction and ordering; these value types are the UI seam. They carry
/// the contract's fields verbatim (stable id, repository, title, due, local `openCount`, optional
/// cached total, snapshot rows) so the same view can be driven by a fixture now and by
/// `MilestoneSections.Result` once the production wiring lands.
struct MilestoneRowViewData: Equatable, Sendable, Identifiable {
    let identity: String
    let repository: String
    let number: Int
    let snapshot: LocalPRSnapshot
    let isBlocked: Bool

    var id: String { identity }
}

struct MilestoneSectionViewData: Equatable, Sendable, Identifiable {
    let id: String
    let repository: String
    let title: String
    let dueOn: Date?
    /// The number of rows this build has collected for the milestone. Never the cached total.
    let openCount: Int
    /// The milestone's partner-wide open count, when the cache read one. Shown only as a label.
    let cachedOpenCount: Int?
    let rows: [MilestoneRowViewData]
    let isTracked: Bool

    var blockedCount: Int { rows.lazy.filter(\.isBlocked).count }
}

struct MilestoneViewData: Equatable, Sendable {
    let sections: [MilestoneSectionViewData]
    let unplacedRowCount: Int
    let droppedTrackedMilestones: Int
    let excludedClosedMilestones: Int

    static let empty = MilestoneViewData(
        sections: [],
        unplacedRowCount: 0,
        droppedTrackedMilestones: 0,
        excludedClosedMilestones: 0
    )

    /// The grouping is known to be partial: either open rows lacked milestone evidence or a
    /// tracked binding could not be placed. Known sections still render; the view says so.
    var groupingMayBeIncomplete: Bool {
        unplacedRowCount > 0 || droppedTrackedMilestones > 0
    }
}

/// Per-profile collapse memory for Milestones sections, keyed by stable section id.
///
/// One profile's folds never leak into another's, and a section keeps its fold when the rounds
/// reorder sections because the id does not change.
struct MilestoneSectionCollapseState: Equatable, Sendable {
    private var byProfile: [String: Set<String>] = [:]

    func isCollapsed(profileID: String, sectionID: String) -> Bool {
        byProfile[profileID]?.contains(sectionID) ?? false
    }

    func collapsedSectionIDs(profileID: String) -> Set<String> {
        byProfile[profileID] ?? []
    }

    mutating func toggle(profileID: String, sectionID: String) {
        var set = byProfile[profileID] ?? []
        if set.contains(sectionID) {
            set.remove(sectionID)
        } else {
            set.insert(sectionID)
        }
        byProfile[profileID] = set
    }

    mutating func setCollapsed(_ collapsed: Bool, profileID: String, sectionID: String) {
        var set = byProfile[profileID] ?? []
        if collapsed {
            set.insert(sectionID)
        } else {
            set.remove(sectionID)
        }
        byProfile[profileID] = set
    }
}

/// The optional deadline label on a section header.
///
/// Takes `now` as an argument so the rendering stays deterministic; no clock is read here.
enum MilestoneDueLabel {
    static func text(dueOn: Date?, now: Date, calendar: Calendar = .current) -> String? {
        guard let dueOn else { return nil }
        let today = calendar.startOfDay(for: now)
        let dueDay = calendar.startOfDay(for: dueOn)
        let days = calendar.dateComponents([.day], from: today, to: dueDay).day ?? 0
        if days < 0 {
            return "Due \(-days)d ago"
        }
        if days == 0 {
            return "Due today"
        }
        if days == 1 {
            return "Due tomorrow"
        }
        return "Due in \(days)d"
    }
}
