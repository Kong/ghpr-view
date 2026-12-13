import Foundation

// MARK: - Team Ops · markdown
//
// The socket hands the CLI and MCP a rendered report, exactly as the digest commands do: the app
// owns the aggregation, so a second renderer elsewhere would be a second arithmetic. This file
// only turns a `TeamOpsSummary` into text — it never recomputes a number and never decides what a
// missing number means.

enum TeamOpsRenderer {

    static func markdown(_ summary: TeamOpsSummary) -> String {
        var lines: [String] = []

        lines.append("## Cards")
        lines.append("- active: \(count(summary.cards.active))")
        lines.append("- blocked: \(count(summary.cards.blocked))")
        lines.append("- ready to merge: \(count(summary.cards.readyToMerge))")
        lines.append("- median review wait: \(median(summary.cards.medianReviewWait))")
        lines.append("")

        lines.append("## Bottlenecks")
        if !summary.scope.bottlenecksAreFullSet {
            // An empty array only means "none" when the sources that would fill it were read. A
            // partial pass (unfinished collection, or an unread review-thread/verdict source) is
            // "unknown", never "no blockers" — the same claim the UI refuses to draw.
            lines.append("Unknown until a complete collection reads every blocker source.")
        } else if summary.bottlenecks.isEmpty {
            lines.append("None in this pass.")
        } else {
            // Most severe first: the table is read top-down when someone is deciding what to
            // unblock, and the aggregator already sorts by severity.
            for row in summary.bottlenecks {
                let who = row.login.map { " @\($0)" } ?? ""
                lines.append(
                    "- \(row.kind.rawValue) · \(row.actor.rawValue)\(who) · "
                        + "\(row.prKeys.count) PR(s) · severity \(row.severityScore)"
                )
            }
        }
        lines.append("")

        lines.append("## Review load")
        if summary.reviewLoad.isEmpty {
            lines.append("No roster to load.")
        } else {
            for member in summary.reviewLoad {
                var flags: [String] = []
                if member.isBusy { flags.append("busy") }
                if member.isRecommended { flags.append("recommended") }
                let suffix = flags.isEmpty ? "" : " · \(flags.joined(separator: ", "))"
                let name = member.displayName.map { "\($0) (@\(member.login))" } ?? "@\(member.login)"
                // `—` only where the evidence is missing: a whole row when requests were not read,
                // or just the overdue figure when a counted request has no start. `0` in either
                // place would read as a fact the data cannot support.
                let overdue = member.isUnknown || member.isOverdueUnknown
                    ? "—"
                    : "\(member.overdueReviews)"
                let counts = member.isUnknown
                    ? "— open, \(overdue) overdue"
                    : "\(member.openReviews) open, \(overdue) overdue"
                lines.append("- \(name): \(counts)\(suffix)")
            }
        }
        lines.append("")

        lines.append("## CI common cause")
        if !summary.scope.ciCommonCauseIsFullSet {
            // An unread `.ci` source leaves the shared-failure banner just as unknowable as the
            // bottleneck list; "No shared failing check." would be a positive claim we can't make.
            lines.append("Unknown until a complete collection reads CI status.")
        } else if summary.ciCommonCause.isEmpty {
            lines.append("No shared failing check.")
        } else {
            for row in summary.ciCommonCause {
                lines.append("- \(row.checkName): \(row.prKeys.count) PR(s)")
            }
        }
        lines.append("")

        lines.append("## Standup")
        // Four zeroes would say "nothing happened today". When the view's membership was unknown
        // the buckets were never filled, so the counts are `—` for the same reason the cards are.
        let standup = summary.standupBuckets
        let unknownStandup = TeamOpsCardFormat.placeholder
        // The three verdict rows are blank when a visible open PR arrived without every source that
        // can decide its stage — the merge decision plus the timeline and conversation reads — even
        // though the membership itself was known.
        let verdictPlaceholder = standup.isUnknown || standup.stageUnknownReason != nil
        lines.append("- merged (24h): \(standup.isUnknown ? unknownStandup : "\(standup.mergedLast24h.count)")")
        lines.append("- ready to merge: \(verdictPlaceholder ? unknownStandup : "\(standup.readyToMerge.count)")")
        lines.append("- blocked: \(verdictPlaceholder ? unknownStandup : "\(standup.blocked.count)")")
        lines.append("- in review: \(verdictPlaceholder ? unknownStandup : "\(standup.inReview.count)")")

        if standup.isUnknown {
            lines.append("")
            // `—` needs its reason, or the reader fills in "nothing to report".
            lines.append(
                "> The cards and the standup describe this view's filtered set, and that set was "
                    + "not established for this pass, so their numbers are unknown rather than zero."
            )
        } else if let reason = standup.stageUnknownReason {
            lines.append("")
            // The window prints this same sentence; keeping one copy means they cannot drift.
            lines.append("> \(reason.message)")
        }

        if !summary.degradedMembers.isEmpty {
            lines.append("")
            // Said out loud rather than silently showing fewer rows: the person may be looking
            // for someone who is missing from the table.
            lines.append(
                "> \(summary.degradedMembers.count) member(s) above the roster cap were not "
                    + "evaluated per PR: \(summary.degradedMembers.joined(separator: ", "))."
            )
        }

        if !summary.incompleteSources.isEmpty {
            lines.append("")
            // `—` needs a reason next to it, or it reads as "nothing to report".
            let sources = summary.incompleteSources.map(\.rawValue).sorted().joined(separator: ", ")
            lines.append("> `—` means the number could not be computed; missing sources: \(sources).")
        }

        return lines.joined(separator: "\n")
    }

    /// A count that could not be computed is `—` in both of its flavours: the reason is reported
    /// once, under the tables, instead of being repeated per row.
    private static func count(_ value: CardCount) -> String {
        value.number.map(String.init) ?? "—"
    }

    private static func median(_ value: MedianHours) -> String {
        value.number.map { "\($0)h" } ?? "—"
    }
}
