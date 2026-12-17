import Foundation

// MARK: - Activity Center · grouping, denoising and resolution
//
// One pure function over recorded events. Three rules, each one a bug the naive version has:
//
// * **`Notified` filters first, then groups.** Grouping a suppressed twin with a delivered event
//   would both inflate the count and pull the card forward in time — the card would claim a
//   delivery that never happened, at a moment the user was not told.
// * **A group's resolution is its newest event's.** Resolution is a fact about the pull request now,
//   and the newest event was judged against the newest cache. An older resolved event cannot close a
//   group that has since reopened.
// * **Unknown facts close nothing.** A missing `ciPassed` is not a pass; a missing `merged` is not
//   a merge. Only a fact the cache answered can move an event into `Resolved`.
enum NotificationTimelineBuilder {

    static func build(
        events: [NotificationEvent],
        options: NotificationTimelineOptions = NotificationTimelineOptions()
    ) -> NotificationTimeline {
        let visible = events.filter { event in
            if options.hideSelf, event.isSelf { return false }
            if options.hideBots, event.isBot { return false }
            return true
        }

        // Notified is built from delivered events only; allEvents keeps everything the filters left.
        let notifiedGroups = groups(in: visible.filter(\.wasSent), window: options.mergeWindow)
        let allGroups = groups(in: visible, window: options.mergeWindow)

        let notifiedGroupsMapped = notifiedGroups.map(entry(from:))
        let allGroupsMapped = allGroups.map(entry(from:))

        return NotificationTimeline(
            notified: notifiedGroupsMapped.filter { !$0.resolution.isResolved },
            allEvents: allGroupsMapped.filter { !$0.resolution.isResolved },
            // Resolved keeps each section's own scope: a group the user was never told about is not
            // "resolved notification", it is simply an event that stopped mattering. Both are built
            // from the grouping the section above them uses, so resolving a card cannot change its
            // count, its date or its anchor in only one of the two ranges.
            notifiedResolved: notifiedGroupsMapped.filter(\.resolution.isResolved),
            allResolved: allGroupsMapped.filter(\.resolution.isResolved)
        )
    }

    /// Applies what the local cache now says, without touching the recorded deliveries.
    ///
    /// The reason decides which fact closes the event: a CI event is resolved by CI going green, a
    /// review request by the pull request merging or closing, a changes-requested event by an
    /// approval or by the pull request going away. Anything the reason does not name stays active.
    static func resolved(
        _ event: NotificationEvent,
        facts: NotificationCacheFacts?
    ) -> NotificationResolution {
        guard let facts else { return .active }
        if facts.merged == true { return .resolved(.merged) }
        if facts.closed == true { return .resolved(.closed) }
        switch event.reason {
        case .ciFailed:
            if facts.ciPassed == true { return .resolved(.ciPassed) }
        case .changesRequested:
            if facts.approved == true { return .resolved(.approved) }
        case .reviewRequested, .mention, .readyToMerge, .other:
            break
        }
        return .active
    }

    /// Updates a stored conclusion only when this pass has enough evidence to establish a new one
    /// or contradict the old one. A partial cache answer (for example, CI without a header) cannot
    /// turn a previously confirmed merge back into an active event.
    static func updatedResolution(
        _ event: NotificationEvent,
        facts: NotificationCacheFacts,
        current: NotificationResolution
    ) -> NotificationResolution {
        let next = resolved(event, facts: facts)
        switch current {
        case .active:
            return next
        case .resolved(let reason):
            if case .resolved(.merged) = next { return next }
            if case .resolved(.closed) = next { return next }

            let contradictsCurrent: Bool
            switch reason {
            case .merged:
                contradictsCurrent = facts.merged == false
            case .closed:
                contradictsCurrent = facts.closed == false
            case .ciPassed:
                contradictsCurrent = facts.ciPassed == false
            case .approved:
                contradictsCurrent = facts.approved == false
            }
            return contradictsCurrent ? next : current
        }
    }

    /// The ring the store keeps: seven days or two hundred events, whichever is reached first.
    ///
    /// Oldest go first and the surviving order is untouched, so an id that was just recorded cannot
    /// be evicted by a trim that also decided to sort.
    static func trimmed(
        _ events: [NotificationEvent],
        now: Date,
        maxAge: TimeInterval = 7 * 24 * 60 * 60,
        maxCount: Int = 200
    ) -> [NotificationEvent] {
        let recent = events.filter { now.timeIntervalSince($0.triggeredAt) < maxAge }
        guard recent.count > maxCount else { return recent }
        return Array(recent.suffix(maxCount))
    }

    // MARK: - Grouping

    private struct Group {
        var events: [NotificationEvent]
    }

    /// Groups by pull request and reason, cutting a new group whenever consecutive events are more
    /// than `window` apart. Events enter newest-first so a cut is a comparison with the previous one.
    private static func groups(in events: [NotificationEvent], window: TimeInterval) -> [Group] {
        let ordered = events.sorted { lhs, rhs in
            if lhs.triggeredAt != rhs.triggeredAt { return lhs.triggeredAt > rhs.triggeredAt }
            return lhs.id < rhs.id
        }
        var result: [Group] = []
        var open: [String: Int] = [:]
        for event in ordered {
            if let index = open[event.groupKey],
               let previous = result[index].events.last,
               previous.triggeredAt.timeIntervalSince(event.triggeredAt) <= window {
                result[index].events.append(event)
                continue
            }
            result.append(Group(events: [event]))
            open[event.groupKey] = result.count - 1
        }
        return result
    }

    private static func entry(from group: Group) -> NotificationTimelineEntry {
        let newest = group.events[0]
        // Anchor on the oldest event so the card keeps one identity as newer events join the window.
        let anchor = group.events.last ?? newest
        let channels = NotificationChannel.allCases.filter { channel in
            group.events.contains { $0.sentChannels.contains(channel) }
        }
        return NotificationTimelineEntry(
            id: anchor.id,
            pr: newest.pr,
            triggeredAt: newest.triggeredAt,
            reason: newest.reason,
            count: group.events.count,
            channels: channels,
            // The newest judgement, not the union: a group reopened by a new failure is active again
            // even though its first event was resolved before.
            resolution: newest.resolution,
            ruleHit: newest.ruleHit,
            // A card is read only when every event behind it is: one unread detail is still
            // something the person has not seen, and marking the card read would hide it.
            isRead: group.events.allSatisfy(\.isRead),
            // The upstream source ids (what the digest covered), newest first and deduped. The card's
            // own `id` above is the ledger anchor for read state; these are what a click intersects.
            eventIDs: orderedSourceEventIDs(of: group.events),
            details: group.events
        )
    }

    private static func orderedSourceEventIDs(of events: [NotificationEvent]) -> [String] {
        var seen = Set<String>()
        return events.compactMap { event in
            let sourceID = event.sourceEventID ?? event.id
            return seen.insert(sourceID).inserted ? sourceID : nil
        }
    }
}

// MARK: - Cache facts

/// What the monitor's committed cache can prove about a pull request, as resolution reads it.
///
/// The facts come from observations a pass already committed — the header/review/CI checkpoints —
/// and this pass's CI capture. Nothing here issues a request, and a question the cache did not
/// answer stays `nil` rather than being guessed: "CI did not answer" must not close an event.
/// A pull request the cache holds no answer for is left out of the dictionary entirely, which is
/// how a later pass tells "this PR left the monitored set" from "this PR is not merged".
enum NotificationCacheFactsBuilder {
    static func facts(
        prs: [MonitoredPR],
        captures: [String: MonitorCICapture] = [:]
    ) -> [String: NotificationCacheFacts] {
        var result: [String: NotificationCacheFacts] = [:]
        for pr in prs {
            guard let facts = facts(for: pr, capture: captures[pr.prNodeID]) else { continue }
            result[pr.reference.identifier.lowercased()] = facts
        }
        return result
    }

    /// One pull request's facts, or `nil` when the cache answered none of them. A header checkpoint
    /// is a complete observation, so its state is a real answer either way: `open` proves "not
    /// merged, not closed" as much as `merged` proves the opposite. Without that checkpoint the
    /// cache answers neither, and an older conclusion stands.
    static func facts(for pr: MonitoredPR, capture: MonitorCICapture?) -> NotificationCacheFacts? {
        var facts = NotificationCacheFacts()
        if let header = pr.checkpoint(for: .header)?.header {
            facts.merged = header.state == .merged
            facts.closed = header.state == .closed
            switch header.reviewDecision?.uppercased() {
            case "APPROVED":
                facts.approved = true
            case "CHANGES_REQUESTED", "REVIEW_REQUIRED":
                facts.approved = false
            default:
                break
            }
        }
        facts.ciPassed = ciPassed(pr: pr, capture: capture)
        return facts.hasAnswers ? facts : nil
    }

    /// This pass's capture is the freshest CI answer and wins when it is trustworthy and for the
    /// current head. A complete pending capture stays unknown rather than borrowing an older result;
    /// an incomplete or mismatched capture proves nothing, so a same-head `.ci` checkpoint may answer
    /// instead. A green answer needs every check completed and successful; a definite failure is
    /// enough to say "not green"; anything still running or unreadable is `nil`.
    private static func ciPassed(pr: MonitoredPR, capture: MonitorCICapture?) -> Bool? {
        if let capture,
           !capture.ciUntrusted,
           isCurrentHead(capture.headOID, currentHead: pr.headOID) {
            if let rollup = capture.rollupState { return rollupPassed(rollup) }
            if !capture.evaluationChecks.isEmpty {
                return passed(checks: capture.evaluationChecks.map { ($0.status, $0.conclusion) })
            }
            return nil
        }
        guard let ci = pr.checkpoint(for: .ci)?.ci,
              isCurrentHead(ci.headOID, currentHead: pr.headOID),
              !ci.checks.isEmpty else { return nil }
        let checks = ci.checks.filter { check in
            guard let checkHead = check.headOID else { return true }
            return checkHead == pr.headOID
        }
        guard !checks.isEmpty else { return nil }
        return passed(checks: checks.map { ($0.status, $0.conclusion) })
    }

    private static func isCurrentHead(_ observedHead: String?, currentHead: String?) -> Bool {
        guard let observedHead, !observedHead.isEmpty,
              let currentHead, !currentHead.isEmpty else { return false }
        return observedHead == currentHead
    }

    private static func rollupPassed(_ raw: String) -> Bool? {
        switch raw.uppercased() {
        case "SUCCESS": return true
        case "FAILURE", "ERROR": return false
        // `PENDING`/`EXPECTED` describe a run that has not decided yet: not a pass, not a failure.
        // They do not contradict an earlier definitive result on their own.
        default: return nil
        }
    }

    private static func passed(checks: [(status: String, conclusion: String?)]) -> Bool? {
        var sawUnanswered = false
        for check in checks {
            guard check.status.uppercased() == "COMPLETED" else {
                sawUnanswered = true
                continue
            }
            guard let conclusion = check.conclusion?.uppercased() else {
                sawUnanswered = true
                continue
            }
            switch conclusion {
            case "SUCCESS", "SKIPPED", "NEUTRAL":
                continue
            case "FAILURE", "ACTION_REQUIRED", "TIMED_OUT", "CANCELLED", "STALE", "STARTUP_FAILURE":
                return false
            default:
                sawUnanswered = true
            }
        }
        return sawUnanswered ? nil : true
    }
}

/// The recorded ring, as the store persists it.
struct NotificationEventLedger: Codable, Equatable, Sendable {
    var schemaVersion: Int = 1
    var events: [NotificationEvent] = []

    /// Insert or update by id. A second channel's receipt updates the first record; a repeat of the
    /// same underlying event never becomes a second row.
    mutating func record(_ event: NotificationEvent, now: Date) {
        if let index = events.firstIndex(where: { $0.id == event.id }) {
            var merged = events[index]
            var deliveries = merged.deliveries
            let wasDelivered = deliveries.contains { $0.outcome.isSent }
            for incoming in event.deliveries {
                if let existing = deliveries.firstIndex(where: { $0.channel == incoming.channel }) {
                    // A channel that already delivered is evidence the person was told; a later
                    // suppression on that channel (focus mute, mute-PR) must not erase it, or the
                    // card silently leaves Notified. Likewise a recorded failure is evidence the send
                    // was attempted, so a later suppression must not erase it either. A real receipt
                    // still upgrades a non-sent row, and two rows of equal standing take the newer one.
                    let existingOutcome = deliveries[existing].outcome
                    let shouldReplace: Bool
                    if existingOutcome.isSent {
                        shouldReplace = false
                    } else if incoming.outcome.isSent {
                        shouldReplace = true
                    } else {
                        shouldReplace = incoming.outcome.precedence >= existingOutcome.precedence
                    }
                    if shouldReplace { deliveries[existing] = incoming }
                } else {
                    deliveries.append(incoming)
                }
            }
            merged.deliveries = deliveries
            // Notified's time is when the person was actually told. A record first intercepted and
            // only later delivered keeps its first real receipt's moment — the interception was not a
            // notification. Once a record has been delivered, a second channel or a later suppression
            // leaves that confirmed moment alone.
            if !wasDelivered, deliveries.contains(where: { $0.outcome.isSent }) {
                merged.triggeredAt = event.triggeredAt
            }
            if merged.ruleHit == nil { merged.ruleHit = event.ruleHit }
            // A freshly recorded event defaults to `.active`; that default must never close a row an
            // earlier cache fact already resolved. Only a concrete resolution overrides, and the next
            // local-cache pass re-judges the rest.
            if event.resolution != .active { merged.resolution = event.resolution }
            events[index] = merged
        } else {
            events.append(event)
        }
        events = NotificationTimelineBuilder.trimmed(events, now: now)
    }

    func timeline(options: NotificationTimelineOptions = NotificationTimelineOptions()) -> NotificationTimeline {
        NotificationTimelineBuilder.build(events: events, options: options)
    }

    /// Marks the events behind a card read. Unknown ids are ignored, so a card the trim has since
    /// evicted cannot resurrect a record.
    @discardableResult
    mutating func markRead(ids: Set<String>, at date: Date) -> Bool {
        var changed = false
        for index in events.indices where ids.contains(events[index].id) && events[index].readAt == nil {
            events[index].readAt = date
            changed = true
        }
        return changed
    }
}
