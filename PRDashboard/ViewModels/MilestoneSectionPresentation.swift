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
    let blockers: [SavedViewAPIBlocker]
    let stageRaw: String
    let actorRaw: String
    let isPinned: Bool

    var id: String { identity }

    init(
        identity: String,
        repository: String,
        number: Int,
        snapshot: LocalPRSnapshot,
        isBlocked: Bool,
        blockers: [SavedViewAPIBlocker] = [],
        stageRaw: String = SavedViewsBridge.unknownStage,
        actorRaw: String = SavedViewsBridge.unknownStage,
        isPinned: Bool = false
    ) {
        self.identity = identity
        self.repository = repository
        self.number = number
        self.snapshot = snapshot
        self.isBlocked = isBlocked
        self.blockers = blockers
        self.stageRaw = stageRaw
        self.actorRaw = actorRaw
        self.isPinned = isPinned
    }

    func withPinned(_ pinned: Bool) -> MilestoneRowViewData {
        MilestoneRowViewData(
            identity: identity,
            repository: repository,
            number: number,
            snapshot: snapshot,
            isBlocked: isBlocked,
            blockers: blockers,
            stageRaw: stageRaw,
            actorRaw: actorRaw,
            isPinned: pinned
        )
    }

    /// The row shape the existing native `PRRowView` and workspace row actions already consume.
    var savedViewRow: SavedViewRow {
        let url = URL(string: snapshot.url)
            ?? URL(string: "https://github.com/\(snapshot.repository)/pull/\(snapshot.number)")!
        return SavedViewRow(
            ref: SavedViewRowRef(repository: snapshot.repository, number: snapshot.number),
            title: snapshot.title,
            authorLogin: snapshot.author.isEmpty ? nil : snapshot.author,
            url: url,
            stageRaw: stageRaw,
            actorRaw: actorRaw,
            stage: PRStage(rawValue: stageRaw),
            actor: NextActor(rawValue: actorRaw),
            blockers: blockers,
            updatedAt: snapshot.updatedAt,
            mergedAt: snapshot.mergedAt,
            isPinned: isPinned
        )
    }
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

    init(_ result: MilestoneSections.Result) {
        sections = result.sections.map { section in
            return MilestoneSectionViewData(
                id: section.id,
                repository: section.repository,
                title: section.title,
                dueOn: section.dueOn,
                openCount: section.openCount,
                cachedOpenCount: section.cachedOpenCount,
                rows: section.rows.map { row in
                    return MilestoneRowViewData(
                        identity: row.identity,
                        repository: row.repository,
                        number: row.number,
                        snapshot: row.snapshot,
                        isBlocked: row.isBlocked,
                        blockers: row.blockers,
                        stageRaw: row.stageRaw ?? SavedViewsBridge.unknownStage,
                        actorRaw: row.actorRaw ?? SavedViewsBridge.unknownStage
                    )
                },
                isTracked: section.isTracked
            )
        }
        unplacedRowCount = result.unplacedRowCount
        droppedTrackedMilestones = result.droppedTrackedMilestones
        excludedClosedMilestones = result.excludedClosedMilestones
    }

    init(
        sections: [MilestoneSectionViewData],
        unplacedRowCount: Int,
        droppedTrackedMilestones: Int,
        excludedClosedMilestones: Int
    ) {
        self.sections = sections
        self.unplacedRowCount = unplacedRowCount
        self.droppedTrackedMilestones = droppedTrackedMilestones
        self.excludedClosedMilestones = excludedClosedMilestones
    }

    /// Applies the surface's active quick filter to every section's rows. Sections stay in place;
    /// their local open count follows the rows actually shown, and clearing the filter restores the
    /// original round because it is never written back.
    func filtered(
        by filter: SavedViewQuickFilter,
        priorityIdentities: Set<PullRequestIdentity>? = nil,
        pinOrder: SavedViewPinOrder? = nil
    ) -> MilestoneViewData {
        let pinned = pinOrder.map { Set($0.pinned) }
        let narrowed = sections.map { section in
            let rows = section.rows.compactMap { row -> MilestoneRowViewData? in
                let shown = pinned.map { row.withPinned($0.contains(row.savedViewRow.ref)) } ?? row
                if let priorityIdentities, !priorityIdentities.contains(
                    PullRequestIdentity(repository: shown.repository, number: shown.number)
                ) {
                    return nil
                }
                let matches = filter.matches(
                    repository: shown.repository,
                    number: shown.number,
                    title: shown.snapshot.title,
                    authorLogin: shown.snapshot.author,
                    stageRaw: shown.stageRaw,
                    actorRaw: shown.actorRaw,
                    hasBlockingBlocker: shown.isBlocked || shown.blockers.contains { $0.isBlocking },
                    mergedAt: shown.snapshot.mergedAt
                )
                return matches ? shown : nil
            }
            return MilestoneSectionViewData(
                id: section.id,
                repository: section.repository,
                title: section.title,
                dueOn: section.dueOn,
                openCount: rows.count,
                cachedOpenCount: section.cachedOpenCount,
                rows: rows,
                isTracked: section.isTracked
            )
        }
        return MilestoneViewData(
            sections: narrowed,
            unplacedRowCount: unplacedRowCount,
            droppedTrackedMilestones: droppedTrackedMilestones,
            excludedClosedMilestones: excludedClosedMilestones
        )
    }

    func filteringRows(_ include: (MilestoneRowViewData) -> Bool) -> MilestoneViewData {
        MilestoneViewData(
            sections: sections.map { section in
                let rows = section.rows.filter(include)
                return MilestoneSectionViewData(
                    id: section.id,
                    repository: section.repository,
                    title: section.title,
                    dueOn: section.dueOn,
                    openCount: rows.count,
                    cachedOpenCount: section.cachedOpenCount,
                    rows: rows,
                    isTracked: section.isTracked
                )
            },
            unplacedRowCount: unplacedRowCount,
            droppedTrackedMilestones: droppedTrackedMilestones,
            excludedClosedMilestones: excludedClosedMilestones
        )
    }

    /// Keeps only the named sections (the Command Palette jumping to one cached milestone). The
    /// round's grouping flags stay as they are: they describe the round, not the narrowed view.
    func filteringSections(_ sectionIDs: Set<String>) -> MilestoneViewData {
        MilestoneViewData(
            sections: sections.filter { sectionIDs.contains($0.id) },
            unplacedRowCount: unplacedRowCount,
            droppedTrackedMilestones: droppedTrackedMilestones,
            excludedClosedMilestones: excludedClosedMilestones
        )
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

/// Builds one round's Milestones sections from the shared evaluation and the builder's winning
/// observations.
///
/// The shared evaluation knows the winning observation of each pull request; its answer is reused
/// rather than judging the list's first copy. When membership is withheld because some rows could
/// not be placed, the sections that are still known keep their cards by judging just their winning
/// rows through the same engine entry.
@MainActor
enum MilestoneRoundBuilder {
    static func make(
        runtime: SavedViewsRuntime,
        profile: Profile?,
        snapshot: LocalSnapshot?,
        evaluation: SavedViewsEvaluation,
        profileRules: BlockerRules,
        viewer: ViewerContext?,
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> MilestoneViewData {
        let milestoneDefinition = profile?.views.first(where: { $0.id == BuiltinViews.milestonesID })
        let milestoneRules = milestoneDefinition?.blockerRules.resolved(defaults: profileRules) ?? profileRules
        var evaluations: [String: SavedViewEvaluationInput] = [:]
        if let milestoneView = evaluation.views.first(where: { $0.id == BuiltinViews.milestonesID }),
           milestoneView.membershipKnown {
            for pr in milestoneView.prs {
                evaluations["\(pr.repository)#\(pr.number)"] = SavedViewEvaluationInput(
                    stageRaw: pr.stageRaw,
                    actorRaw: pr.actorRaw,
                    blockers: pr.blockers
                )
            }
        } else if let viewer {
            let winners = runtime.milestoneSections(
                profile: profile,
                snapshot: snapshot,
                profileViewRows: [],
                evaluations: [:]
            )
            let winningRows = winners.sections.flatMap { $0.rows.map(\.snapshot) }
            evaluations = runtime.evaluations(
                headers: winningRows,
                rules: milestoneRules,
                viewer: viewer,
                now: now,
                calendar: calendar
            )
        }
        let result = runtime.milestoneSections(
            profile: profile,
            snapshot: snapshot,
            profileViewRows: [],
            evaluations: evaluations,
            observationRound: { _ in nil },
            isBlocked: { _ in false }
        )
        return MilestoneViewData(result)
    }
}
