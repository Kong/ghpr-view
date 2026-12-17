import Foundation

/// The recorded ring, one ledger per account.
///
/// Per account because the same pull request is a different conversation to two people: a mute or a
/// read state decided under one login must not follow the next one. The key carries the stable account
/// identity, so a switch loads the other ledger instead of rewriting this one.
final class NotificationEventStore {
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    /// The ledger key is the account's stable identity — endpoint + viewer node ID — never the login,
    /// which can be renamed or reused. Two people who share a login string are still two accounts.
    /// Uses the same fixed-length, case-canonical encoding as the activity store and the mute records,
    /// so two endpoints differing only by case can't fold into one ledger.
    static func key(for account: MonitorAccountKey) -> String {
        "notification_event_ledger.\(account.identityDigest)"
    }

    func load(account: MonitorAccountKey) -> NotificationEventLedger {
        guard let data = defaults.data(forKey: Self.key(for: account)),
              let ledger = try? JSONDecoder().decode(NotificationEventLedger.self, from: data) else {
            // An unreadable file is an empty ledger, not a crash: the ring is a convenience, and the
            // events it held are reconstructed from the next passes.
            return NotificationEventLedger()
        }
        return ledger
    }

    func save(_ ledger: NotificationEventLedger, account: MonitorAccountKey) {
        guard let data = try? JSONEncoder().encode(ledger) else { return }
        defaults.set(data, forKey: Self.key(for: account))
    }
}

/// Records what the pipeline decided and answers the Activity Center's reads.
///
/// It holds no rules of its own: the monitor says what was sent or suppressed, the cache says
/// whether an issue is gone. This type merges, trims, persists and hands out the timeline.
@MainActor
final class NotificationEventRecorder: ObservableObject {
    @Published private(set) var ledger: NotificationEventLedger = NotificationEventLedger()
    private let store: NotificationEventStore
    private(set) var account: MonitorAccountKey?

    init(store: NotificationEventStore = NotificationEventStore()) {
        self.store = store
    }

    /// The bound account's display login, for the UI only. Identity is `account`; a login can be
    /// renamed or reused, so it never decides which ledger a record belongs to.
    var login: String { account?.login ?? "" }

    /// Loads the ledger for the account now signed in. Called on sign-in and on a switch; the other
    /// account's ledger stays on disk untouched.
    func bind(account newAccount: MonitorAccountKey) {
        if let account, account.isSameAccount(as: newAccount) {
            // Same account, possibly a refreshed login: keep the loaded ledger, update the display name.
            self.account = newAccount
            return
        }
        account = newAccount
        ledger = store.load(account: newAccount)
    }

    func unbind() {
        account = nil
        ledger = NotificationEventLedger()
    }

    /// Records into the account that made the delivery decision, not whichever account is bound now.
    /// A channel can return after the person has switched accounts; writing that late receipt into the
    /// current ledger would tell the new account it was told about someone else's pull request. When
    /// the sending account is the one still bound, the published ledger updates; otherwise the other
    /// account's ledger is loaded, updated and saved on disk without disturbing the bound one.
    func record(_ events: [NotificationEvent], at now: Date, account writeAccount: MonitorAccountKey) {
        guard !events.isEmpty else { return }
        if let account, account.isSameAccount(as: writeAccount) {
            for event in events {
                ledger.record(event, now: now)
            }
            store.save(ledger, account: writeAccount)
        } else {
            var other = store.load(account: writeAccount)
            for event in events {
                other.record(event, now: now)
            }
            store.save(other, account: writeAccount)
        }
    }

    /// Records into the currently bound account. Convenience for callers that cannot carry the
    /// send-time account; the monitor always passes it so a late receipt stays with its account.
    func record(_ events: [NotificationEvent], at now: Date) {
        guard let account else { return }
        record(events, at: now, account: account)
    }

    /// Applies the cache's current facts to what has already been recorded. Only the resolution
    /// changes; deliveries are evidence and are never rewritten by a later read.
    ///
    /// An event whose pull request is absent from `facts` keeps the resolution it already has. That
    /// is not the same as "active": a pull request that left the monitored set (the cache was trimmed,
    /// the PR stopped being tracked) answers nothing now, so a confirmed merge or close stands and an
    /// open event stays open. Only a fact for that PR can move it either way.
    ///
    /// The account is the one whose pass produced the facts, not whichever account is bound now: a
    /// pass that finishes after a switch must update the ledger it observed, never the new one.
    func applyResolution(_ facts: [String: NotificationCacheFacts], at now: Date, account writeAccount: MonitorAccountKey) {
        if let account, account.isSameAccount(as: writeAccount) {
            if apply(facts, to: &ledger) { store.save(ledger, account: writeAccount) }
        } else {
            var other = store.load(account: writeAccount)
            if apply(facts, to: &other) { store.save(other, account: writeAccount) }
        }
    }

    /// Applies facts to the currently bound account's ledger.
    func applyResolution(_ facts: [String: NotificationCacheFacts], at now: Date) {
        guard let account else { return }
        applyResolution(facts, at: now, account: account)
    }

    private func apply(_ facts: [String: NotificationCacheFacts], to ledger: inout NotificationEventLedger) -> Bool {
        var changed = false
        for index in ledger.events.indices {
            let event = ledger.events[index]
            guard let eventFacts = facts[event.pr.identity] else { continue }
            let resolved = NotificationTimelineBuilder.updatedResolution(
                event,
                facts: eventFacts,
                current: event.resolution
            )
            if resolved != event.resolution {
                ledger.events[index].resolution = resolved
                changed = true
            }
        }
        return changed
    }

    func timeline(options: NotificationTimelineOptions = NotificationTimelineOptions()) -> NotificationTimeline {
        ledger.timeline(options: options)
    }

    /// Marks every event behind a card read. A card is identified by its newest event id, so the
    /// caller passes the ids of the details it is showing; marking the whole group read is the same
    /// statement as "the person has seen this card".
    func markRead(_ ids: Set<String>, at now: Date) {
        guard let account else { return }
        guard !ids.isEmpty, ledger.markRead(ids: ids, at: now) else { return }
        store.save(ledger, account: account)
    }
}
