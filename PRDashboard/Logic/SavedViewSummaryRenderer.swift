import Foundation

/// Renders a Saved View as Markdown for the release and standup templates.
///
/// Pure: no clock, no environment, no ordering that depends on `Set` iteration. The one time
/// source is `input.generatedAt`, and every ordering rule has an explicit tiebreak, so the same
/// input renders the same bytes on every machine and every run.
enum SavedViewSummaryRenderer {

    static func render(_ input: SavedViewSummaryInput, options: SavedViewSummaryOptions = SavedViewSummaryOptions()) -> String {
        switch options.template {
        case .release:
            return renderRelease(input, options: options)
        case .standup:
            return renderStandup(input, options: options)
        }
    }

    // MARK: - Release

    static func renderRelease(_ input: SavedViewSummaryInput, options: SavedViewSummaryOptions) -> String {
        let labels = Labels()
        let ordered = input.prs.filter { $0.stageRaw != PRStage.closed.rawValue }
        var groups: [Group] = [
            Group(title: labels.blocked, prs: ordered.filter { $0.stage == .blocked }, options: options),
            Group(title: labels.ready, prs: ordered.filter { $0.stage == .ready }, options: options),
            Group(title: labels.inReview, prs: ordered.filter { $0.stage == .inReview }, options: options),
            Group(title: labels.draft, prs: ordered.filter { $0.stage == .draft }, options: options),
            // An unknown stage is still a PR in this view; a heading of its own is honest, and
            // dropping it would hide work.
            Group(
                title: labels.other,
                prs: ordered.filter { PRStage(rawValue: $0.stageRaw) == nil },
                options: options
            )
        ]
        if options.includeMerged {
            groups.append(Group(title: labels.merged, prs: ordered.filter { $0.stage == .merged }, options: options))
        }

        var lines: [String] = []
        lines.append(header(input, labels: labels, titleSuffix: labels.releaseSuffix))
        if let progress = input.progress {
            lines.append(progressLine(progress, prs: ordered, labels: labels, options: options))
        } else {
            // Without a milestone there is no share to report, but the counts are still the
            // first thing a reader looks for.
            let blocked = ordered.filter { $0.stage == .blocked }.count
            let ready = ordered.filter { $0.stage == .ready }.count
            lines.append("\(blocked) \(labels.blocked.lowercased()) · \(ready) \(labels.ready.lowercased())")
        }
        if !input.incompleteSources.isEmpty {
            lines.append("")
            lines.append(incompleteNote(input.incompleteSources, labels: labels))
        }
        if groups.allSatisfy({ $0.prs.isEmpty }) {
            lines.append("")
            lines.append(labels.noMatches)
            return lines.joined(separator: "\n")
        }

        lines.append(contentsOf: renderGroups(groups, now: input.generatedAt, limit: options.limit, labels: labels, options: options))
        return lines.joined(separator: "\n")
    }

    // MARK: - Standup

    static func renderStandup(_ input: SavedViewSummaryInput, options: SavedViewSummaryOptions) -> String {
        let labels = Labels()
        let ordered = input.prs.filter { $0.stageRaw != PRStage.closed.rawValue }
        // Stage first, then whose turn it is. Only `.ready` may sit under "Ready to merge"; a
        // blocked PR whose turn is unknown keeps its own stage heading instead of being
        // advertised as shippable.
        let open = ordered.filter { $0.stage != .merged }
        let waitingOnMe = open.filter { $0.stage != .ready && $0.primaryActor == .me }
        let waitingOnOthers = open.filter {
            $0.stage != .ready && ($0.primaryActor == .author || $0.primaryActor == .reviewer || $0.primaryActor == .infra)
        }
        let ready = open.filter { $0.stage == .ready }
        // `NextActor.none` is spelled out: on an optional actor, a bare `.none` means "no value",
        // not "nobody's turn", and comparing against it silently matched nothing.
        let saysNobody = { (pr: SavedViewSummaryPR) in (pr.primaryActor ?? NextActor.none) == NextActor.none }
        // An unknown stage and a known turn still belongs with that turn: the standup answers
        // "is it my move", and listing such a PR twice would inflate the count it reports.
        let unknownStageUnknownActor = { (pr: SavedViewSummaryPR) in pr.stage == nil && saysNobody(pr) }
        let unknownInReview = open.filter { $0.stage == .inReview && saysNobody($0) }
        let other = open.filter(unknownStageUnknownActor)
        let unknownDraft = open.filter { $0.stage == .draft && saysNobody($0) }
        // A blocked PR with an unknown turn belongs in no bucket above; it gets its own heading
        // rather than vanishing. Silently dropping a blocker is worse than showing one extra.
        let unknownBlocked = open.filter { $0.stage == .blocked && saysNobody($0) }
        // Real merge time decides this, not the stage: a PR merged last week can be in the same
        // snapshot. A merge time in the future is a clock problem, not news.
        let merged = ordered.filter { pr in
            guard pr.stage == .merged, let mergedAt = pr.mergedAt else { return false }
            return mergedAt <= input.generatedAt
                && mergedAt >= input.generatedAt.addingTimeInterval(-24 * 60 * 60)
        }

        var groups: [Group] = [
            Group(title: labels.waitingOnMe, prs: waitingOnMe, options: options),
            Group(title: labels.waitingOnOthers, prs: waitingOnOthers, options: options),
            Group(title: labels.blocked, prs: unknownBlocked, options: options),
            Group(title: labels.ready, prs: ready, options: options),
            Group(title: labels.inReview, prs: unknownInReview, options: options),
            Group(title: labels.draft, prs: unknownDraft, options: options),
            Group(title: labels.other, prs: other, options: options)
        ]
        if options.includeMerged {
            groups.append(Group(title: labels.mergedLast24h, prs: merged, options: options))
        }

        let day = dayString(input.generatedAt, calendar: options.calendar)
        var lines: [String] = []
        lines.append(header(input, labels: labels, titleSuffix: "Standup \(day)"))
        if !input.incompleteSources.isEmpty {
            lines.append("")
            lines.append(incompleteNote(input.incompleteSources, labels: labels))
        }
        if groups.allSatisfy({ $0.prs.isEmpty }) {
            lines.append("")
            lines.append(labels.noMatches)
            return lines.joined(separator: "\n")
        }

        lines.append(contentsOf: renderGroups(groups, now: input.generatedAt, limit: options.limit, labels: labels, options: options))
        return lines.joined(separator: "\n")
    }

    // MARK: - Pieces

    private struct Group {
        let title: String
        let prs: [SavedViewSummaryPR]

        init(title: String, prs: [SavedViewSummaryPR], options: SavedViewSummaryOptions) {
            self.title = title
            self.prs = Group.sort(prs)
        }

        /// Repository, then number numerically: `#7` before `#99` before `#100`.
        private static func sort(_ prs: [SavedViewSummaryPR]) -> [SavedViewSummaryPR] {
            prs.sorted { lhs, rhs in
                if lhs.repository != rhs.repository { return lhs.repository < rhs.repository }
                if lhs.number != rhs.number { return lhs.number < rhs.number }
                return lhs.title < rhs.title
            }
        }
    }

    private static func header(
        _ input: SavedViewSummaryInput,
        labels: Labels,
        titleSuffix: String
    ) -> String {
        let name: String
        if let progress = input.progress {
            name = "\(progress.repository) \(progress.title)"
        } else {
            name = input.viewName
        }
        return "## \(name) — \(titleSuffix)"
    }

    private static func progressLine(
        _ progress: SavedViewMilestoneProgress,
        prs: [SavedViewSummaryPR],
        labels: Labels,
        options: SavedViewSummaryOptions
    ) -> String {
        var parts: [String] = []
        if let done = progress.mergedCount, let total = progress.denominator, total > 0,
           let completion = progress.completion {
            let percent = Int((completion * 100).rounded())
            parts.append("\(done)/\(total) \(labels.merged) (\(percent)%)")
        } else if let done = progress.mergedCount {
            // No denominator: state what is known, claim no share.
            parts.append("\(done) \(labels.merged.lowercased())")
        } else if let open = progress.openCount {
            parts.append("\(open) \(labels.open)")
        }
        if let dueOn = progress.dueOn {
            parts.append("\(labels.due) \(dayString(dueOn, calendar: options.calendar))")
        }
        let blocked = prs.filter { $0.stage == .blocked }.count
        let ready = prs.filter { $0.stage == .ready }.count
        parts.append("\(blocked) \(labels.blocked.lowercased())")
        parts.append("\(ready) \(labels.ready.lowercased())")
        return parts.joined(separator: " · ")
    }

    private static func incompleteNote(_ sources: Set<SourceKind>, labels: Labels) -> String {
        // Fixed order: `SourceKind.allCases`, never Set iteration order.
        let names = SourceKind.allCases.filter { sources.contains($0) }.map(\.rawValue)
        return "_\(labels.incomplete): \(names.joined(separator: ", "))_"
    }

    private static func itemLine(
        _ pr: SavedViewSummaryPR,
        now: Date,
        labels: Labels,
        options: SavedViewSummaryOptions
    ) -> String {
        var parts: [String] = []
        parts.append("[\(pr.repository)#\(pr.number)](\(pr.url.absoluteString)) \(displayTitle(pr.title))")
        if let author = pr.authorLogin, !author.isEmpty {
            parts.append("@\(author)")
        }
        // Only blockers that actually block: "not your turn yet" is not a blocker in a summary
        // that people paste into Slack.
        // A stage this build does not know is carried into the line rather than inferred from the
        // heading, which can only say "Other".
        if pr.stage == nil {
            parts.append("stage \(pr.stageRaw)")
        }
        // Same for a turn this build cannot name: dropping it would make the item look
        // unassigned, which is a different fact.
        if pr.primaryActor == nil {
            parts.append("owner \(pr.actorRaw)")
        }
        for blocker in blockingBlockers(pr.blockers) {
            parts.append(code(blocker))
        }
        if let duration = durationText(for: pr, now: now, options: options) {
            parts.append(duration)
        }
        return "- " + parts.joined(separator: " · ")
    }

    private static func blockingBlockers(_ blockers: [SavedViewSummaryBlocker]) -> [SavedViewSummaryBlocker] {
        blockers
            .filter(\.isBlocking)
            .sorted { lhs, rhs in
                if lhs.severity != rhs.severity { return lhs.severity > rhs.severity }
                return lhs.kind < rhs.kind
            }
    }

    private static func code(_ blocker: SavedViewSummaryBlocker) -> String {
        if let count = blocker.count {
            return "`\(blocker.kind):\(count)`"
        }
        return "`\(blocker.kind)`"
    }

    /// Oldest blocking reason: how long this PR has been stuck, not how long ago it was touched.
    private static func durationText(
        for pr: SavedViewSummaryPR,
        now: Date,
        options: SavedViewSummaryOptions
    ) -> String? {
        guard let since = blockingBlockers(pr.blockers).compactMap(\.since).min() else { return nil }
        // How long the reason has been true, measured to the render time — not to the last
        // update, which would make an old blocker look fresh just because someone commented.
        guard let hours = BlockerEngine.effectiveHours(
            from: since,
            to: now > since ? now : since,
            excludeWeekends: options.excludeWeekends,
            calendar: options.calendar
        ) else { return nil }
        let whole = max(0, Int(hours.rounded(.down)))
        if whole < 48 { return "\(whole)h" }
        return "\(whole / 24)d"
    }

    private static func displayTitle(_ title: String) -> String {
        let flattened = title
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .split(separator: " ", omittingEmptySubsequences: true)
            .joined(separator: " ")
        let limit = 120
        guard flattened.count > limit else { return flattened }
        let prefix = flattened.prefix(limit)
        if let lastSpace = prefix.lastIndex(of: " ") {
            return String(prefix[..<lastSpace]) + "…"
        }
        return String(prefix) + "…"
    }

    /// Group headings always state how many matched; a heading only says "shown of matched"
    /// when the limit cut that group. The trailing line uses the matched count after filtering,
    /// never the view's total or the milestone denominator.
    private static func renderGroups(
        _ groups: [Group],
        now: Date,
        limit: Int?,
        labels: Labels,
        options: SavedViewSummaryOptions
    ) -> [String] {
        let matched = groups.reduce(0) { $0 + $1.prs.count }
        let cap = limit.map { max(0, $0) }
        var lines: [String] = []
        var emitted = 0
        // The limit takes PR lines, never headings: a reader must still learn that two PRs are
        // ready to merge even when the budget ran out inside the blocked section.
        for group in groups where !group.prs.isEmpty {
            let remaining = cap.map { max(0, $0 - emitted) } ?? group.prs.count
            let shown = min(remaining, group.prs.count)
            lines.append("")
            if shown == group.prs.count {
                lines.append("### \(group.title) (\(group.prs.count))")
            } else {
                lines.append("### \(group.title) (\(shown) \(labels.ofShown) \(group.prs.count))")
            }
            for pr in group.prs.prefix(shown) {
                lines.append(itemLine(pr, now: now, labels: labels, options: options))
                emitted += 1
            }
        }
        if let cap, matched > emitted, emitted >= cap {
            lines.append("")
            lines.append("_\(labels.showing) \(emitted) \(labels.of) \(matched)._")
        }
        return lines
    }

    static func dayString(_ date: Date, calendar: Calendar) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = calendar.timeZone
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: date)
    }

    // MARK: - Wording

    private struct Labels {
        let blocked = "Blocked"
        let ready = "Ready to merge"
        let inReview = "In review"
        let draft = "Draft"
        let other = "Other"
        let merged = "Merged"
        let open = "open"
        let waitingOnMe = "Waiting on me"
        let waitingOnOthers = "Waiting on others"
        let mergedLast24h = "Merged in the last 24h"
        let releaseSuffix = "Release blockers"
        let noMatches = "No pull requests match this view."
        let incomplete = "Data incomplete"
        let due = "due"
        let showing = "Showing"
        let of = "of"
        /// Joins "shown" and "matched" in a group heading: `3 of 7`.
        let ofShown = "of"
    }
}
