import Foundation

// MARK: - Activity Center · what actually happened to a notification
//
// A digest batch says "this work was announced". It cannot say which of its pull requests were
// actually sent, on which channel, or that a later pass suppressed the same work under
// `focus_mute`. The Activity Center's first section is supposed to be "what most recently reached
// me", so the pipeline records the delivery decision itself: a `sent` outcome only ever comes from
// a channel that returned a receipt, and everything else says why it was not sent.

enum NotificationEventReason: String, Codable, CaseIterable, Sendable {
    case ciFailed = "ci_failed"
    case reviewRequested = "review_requested"
    case mention
    case changesRequested = "changes_requested"
    case readyToMerge = "ready_to_merge"
    case other
}

enum NotificationChannel: String, Codable, CaseIterable, Sendable {
    case macOS
    case sound
    case badge
    case slack
    case raft
}

/// Why an event was not delivered. A reason that just says "suppressed" would not let a reader
/// separate "the profile was in focus mute" from "this pull request is muted until tomorrow".
enum NotificationSuppressionReason: String, Codable, CaseIterable, Sendable {
    case focusMute = "focus_mute"
    case notificationsOff = "notifications_off"
    case mutePR = "mute_pr"
    case muteLegacy = "mute_legacy"
    case digestWindow = "digest_window"
    case optionalCI = "optional_ci"
    case notRequiredCI = "not_required_ci"
    case selfAction = "self_action"
    case botAuthor = "bot_author"
    case duplicate
}

struct NotificationDeliveryRecord: Codable, Equatable, Sendable {
    enum Outcome: Codable, Equatable, Sendable {
        case sent(receipt: String?)
        case suppressed(NotificationSuppressionReason)
        /// Tried and did not get through. Kept distinct from `suppressed`: one is a decision, the
        /// other is a failure, and only the first belongs in `All Events` as an explanation.
        case failed(message: String)

        var isSent: Bool {
            if case .sent = self { return true }
            return false
        }

        /// How much this outcome tells us about one channel, for merging a later receipt into an
        /// earlier one. A real delivery beats a definite failure, which beats a mere decision not to
        /// send: a later `focus_mute`/mute-PR suppression must never erase the record of a send that
        /// was actually attempted and failed, while a successful retry still upgrades that failure.
        var precedence: Int {
            switch self {
            case .sent: return 3
            case .failed: return 2
            case .suppressed: return 1
            }
        }
    }

    let channel: NotificationChannel
    var outcome: Outcome
}

enum NotificationResolutionReason: String, Codable, Sendable {
    case ciPassed = "ci_passed"
    case approved
    case merged
    case closed
}

enum NotificationResolution: Codable, Equatable, Sendable {
    case active
    case resolved(NotificationResolutionReason)

    var isResolved: Bool {
        if case .resolved = self { return true }
        return false
    }
}

/// The pull request an event is about, reduced to what a card shows.
struct NotificationEventPR: Codable, Equatable, Sendable, Hashable {
    /// Lower-cased `owner/repo#number`, the identity the rest of the app uses.
    let identity: String
    let url: URL
    let title: String
    let author: String
}

struct NotificationEvent: Codable, Equatable, Identifiable, Sendable {
    /// Stable and unique per underlying change. Several channels updating one change share this id,
    /// so a receipt is an update, never a second row.
    let id: String
    /// The upstream source event this record was produced from — the `PRActivityEvent.id` the digest
    /// reports in `coveredEventIDs`. The ledger key above is the read/upsert identity; this is what a
    /// click intersects to find the card that announced a batch. Optional so a record written before
    /// this field existed still decodes, and so a synthetic event can fall back to `id`.
    var sourceEventID: String?
    let pr: NotificationEventPR
    /// When this change was delivered. A record first intercepted and only later sent takes the
    /// delivery's own moment once it arrives; see `NotificationEventLedger.record`.
    var triggeredAt: Date
    let reason: NotificationEventReason
    /// The rule that decided deliverability, in words a person can read.
    var ruleHit: String?
    let isSelf: Bool
    let isBot: Bool
    var deliveries: [NotificationDeliveryRecord]
    var resolution: NotificationResolution
    /// When a person marked this event read, if they did. Optional rather than a Bool so a ledger
    /// written before this field existed still decodes: an absent value is "not marked", and old
    /// records must not fail to load over a field that only adds a blue dot.
    var readAt: Date?

    init(
        id: String,
        sourceEventID: String? = nil,
        pr: NotificationEventPR,
        triggeredAt: Date,
        reason: NotificationEventReason,
        ruleHit: String? = nil,
        isSelf: Bool = false,
        isBot: Bool = false,
        deliveries: [NotificationDeliveryRecord] = [],
        resolution: NotificationResolution = .active,
        readAt: Date? = nil
    ) {
        self.id = id
        self.sourceEventID = sourceEventID
        self.pr = pr
        self.triggeredAt = triggeredAt
        self.reason = reason
        self.ruleHit = ruleHit
        self.isSelf = isSelf
        self.isBot = isBot
        self.deliveries = deliveries
        self.resolution = resolution
        self.readAt = readAt
    }

    /// Same pull request, same kind of change: the pair a 15-minute merge window groups on.
    var groupKey: String { "\(pr.identity)|\(reason.rawValue)" }

    /// The evidence the `Notified` section is built from. Nothing else may imply it: a batch that
    /// was queued, a channel that was available or an intent to send are not delivery.
    var wasSent: Bool { deliveries.contains { $0.outcome.isSent } }

    var isRead: Bool { readAt != nil }

    var sentChannels: [NotificationChannel] {
        deliveries.filter { $0.outcome.isSent }.map(\.channel)
    }

    /// The first reason the event was not sent, if it has one. Used by the detail view, never to
    /// decide membership of `Notified`.
    var suppressionReason: NotificationSuppressionReason? {
        for delivery in deliveries {
            if case .suppressed(let reason) = delivery.outcome { return reason }
        }
        return nil
    }

    /// A channel that was tried and did not get through. Kept apart from a suppression: one is the
    /// pipeline choosing silence, the other is the pipeline failing to speak, and a reader deciding
    /// whether to trust a card needs to see which happened.
    var failedDeliveries: [NotificationDeliveryFailure] {
        deliveries.compactMap { delivery in
            guard case .failed(let message) = delivery.outcome else { return nil }
            return NotificationDeliveryFailure(channel: delivery.channel, message: message)
        }
    }

    /// What this event's deliveries amount to, one rule so a card and its detail rows cannot describe
    /// the same event differently. The three answers are kept apart on purpose: a channel that failed
    /// is not a rule that held the event back, and a background status change is neither — nothing
    /// was attempted, it was only recorded.
    var deliveryStanding: NotificationDeliveryStanding {
        NotificationDeliveryStanding(
            delivered: sentChannels,
            failed: failedDeliveries,
            heldBack: wasSent ? nil : suppressionReason
        )
    }
}

struct NotificationDeliveryFailure: Equatable, Sendable {
    let channel: NotificationChannel
    /// What the channel said, verbatim. A failure that does not say why is still a failure, so an
    /// empty message stays empty rather than being replaced by an invented reason.
    let message: String
}

struct NotificationDeliveryStanding: Equatable, Sendable {
    /// Channels that returned a receipt. One delivering channel is enough for the card to count as
    /// notified, and it does not hide a failure on another channel.
    var delivered: [NotificationChannel]
    /// Channels that were tried and did not get through.
    var failed: [NotificationDeliveryFailure]
    /// The rule that kept it quiet, when no channel delivered anything.
    var heldBack: NotificationSuppressionReason?

    /// Nothing was attempted: the event was recorded as an observation, not as a notification. A
    /// background status change belongs in `All events` and must not be described as held back.
    var isObservationOnly: Bool { delivered.isEmpty && failed.isEmpty && heldBack == nil }
}

/// What this round's local cache knows about one pull request, as resolution needs it.
///
/// Every field is optional because a fact that was not collected must leave the event unresolved
/// instead of closing it: "CI did not answer" is not "CI is green".
struct NotificationCacheFacts: Equatable, Sendable {
    var ciPassed: Bool?
    var approved: Bool?
    var merged: Bool?
    var closed: Bool?

    init(ciPassed: Bool? = nil, approved: Bool? = nil, merged: Bool? = nil, closed: Bool? = nil) {
        self.ciPassed = ciPassed
        self.approved = approved
        self.merged = merged
        self.closed = closed
    }

    /// Whether the cache answered anything at all. A facts value with no answers is not evidence,
    /// so callers drop it rather than letting it read as "not merged, not closed, not green".
    var hasAnswers: Bool {
        ciPassed != nil || approved != nil || merged != nil || closed != nil
    }
}

/// What the UI asked for: the two relaxations, each off by default in the model and on in the
/// product as the card specifies.
struct NotificationTimelineOptions: Equatable, Sendable {
    var hideBots: Bool
    var hideSelf: Bool
    var mergeWindow: TimeInterval

    init(hideBots: Bool = true, hideSelf: Bool = true, mergeWindow: TimeInterval = 15 * 60) {
        self.hideBots = hideBots
        self.hideSelf = hideSelf
        self.mergeWindow = mergeWindow
    }
}

/// One card: a change, or several of the same kind inside one merge window.
struct NotificationTimelineEntry: Equatable, Sendable, Identifiable {
    /// The group's anchor: the id of the oldest event behind the card. It does not move when a newer
    /// event joins the same window, so a digest click or a scroll target stays pointed at the card
    /// the user actually saw — the newest event's id would churn every time the window grew.
    let id: String
    let pr: NotificationEventPR
    /// The newest trigger in the group. A suppressed twin never pulls this forward.
    let triggeredAt: Date
    let reason: NotificationEventReason
    let count: Int
    /// Channels that actually delivered inside this group.
    let channels: [NotificationChannel]
    let resolution: NotificationResolution
    let ruleHit: String?
    let isRead: Bool
    /// Every event behind the card, newest first. The digest maps `coveredEventIDs` against this to
    /// find the visible card that actually delivered a batch item.
    let eventIDs: [String]
    /// The events behind the card, newest first, for the expandable detail.
    let details: [NotificationEvent]
}

/// Which half of the recorded timeline the list draws. "Notified" is what reached the person;
/// "All events" also holds what was held back, and says why.
enum NotificationTimelineRange: Hashable {
    case notified
    case all
}

struct NotificationTimeline: Equatable, Sendable {
    /// Groups with real delivery evidence, newest first.
    let notified: [NotificationTimelineEntry]
    /// Every group this build holds, newest first.
    let allEvents: [NotificationTimelineEntry]
    /// Groups whose issue is gone, collected at the bottom and collapsed by default — for each range,
    /// from that range's own grouping. A resolved *notification* counts and dates only what was
    /// delivered; resolving a card must not let a held-back event rewrite what the person was told.
    let notifiedResolved: [NotificationTimelineEntry]
    let allResolved: [NotificationTimelineEntry]
}

extension NotificationTimeline {
    /// The cards one range draws, active section first. Resolved keeps its own grouping, so a card
    /// carries the same anchor on both sides of the divider.
    func cards(in range: NotificationTimelineRange) -> [NotificationTimelineEntry] {
        switch range {
        case .notified: return notified + notifiedResolved
        case .all: return allEvents + allResolved
        }
    }

    /// The card that holds an event this batch delivered, looked for among the cards the range is
    /// actually drawing. Two ranges can anchor the same pull request differently — Notified dates a
    /// card from the event that reached the person, All events from the earliest one, held back or
    /// not — so a click has to search the range on screen or it lands on nothing.
    func card(covering covered: Set<String>, in range: NotificationTimelineRange) -> NotificationTimelineEntry? {
        cards(in: range).first { !covered.isDisjoint(with: Set($0.eventIDs)) }
    }
}
