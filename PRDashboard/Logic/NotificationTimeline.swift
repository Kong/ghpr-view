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
