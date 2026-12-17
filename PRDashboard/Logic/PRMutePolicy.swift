import Foundation

// MARK: - Mute · four states, two eras
//
// The app has two kinds of mute record and they mean different things:
//
// * The pre-profile store (`muted_pr_identifiers`) holds a bare identifier with no account and no
//   horizon. Nobody can say who wrote it or when it should end, so it ends only when a person says
//   so — including after the pull request merges.
// * A card action writes a record that names its account and its horizon: two hours, a day, or
//   until the pull request merges.
//
// Reading `nil` for both "not muted" and "legacy muted" is how a menu ends up releasing something
// the person still wanted quiet, so the legacy record is its own state.

enum PRMuteState: Equatable, Sendable {
    case none
    case until(Date)
    case untilMerged
    /// Only the old identifier store can produce this. No account, no horizon, unmute only.
    case legacyIndefinite
}

enum PRMutePolicy {
    /// The record that governs a pull request right now.
    ///
    /// The legacy record wins when it exists: it cannot expire and a merge does not release it, so
    /// showing the new record instead would draw a card whose stated horizon disagrees with the
    /// delivery the pipeline actually performs.
    static func effective(new: PRMuteState?, legacy: Bool) -> PRMuteState {
        if legacy { return .legacyIndefinite }
        return new ?? .none
    }

    static func isMuted(_ state: PRMuteState, at now: Date, prMerged: Bool) -> Bool {
        switch state {
        case .none: return false
        case .until(let until): return now < until
        case .untilMerged: return !prMerged
        case .legacyIndefinite: return true
        }
    }
}

/// The identity a card asks the mute store about.
///
/// A record is written under `PullRequestReference.identifier` — `owner/repo#number` in the
/// capitalisation GitHub spells it — because that is the identity delivery consults. The activity
/// ledger, though, keys every row by the lower-cased identity it groups on. Asking the store with the
/// ledger's spelling therefore misses every record on a repository with a capital in its name: the
/// card draws "Mute" while delivery stays quiet. The card asks with the same reference the write
/// used whenever it can name the monitored pull request, and keeps the ledger's spelling only for a
/// pull request the monitor no longer holds. No stored key is renamed: scoped records and the legacy
/// identifier list keep the spelling they were written with.
enum ActivityMuteLookup {
    static func identity(ledger: String, matched: PullRequestReference?) -> String {
        matched?.identifier ?? ledger
    }
}

/// What one account's mute record for one pull request looks like on disk.
struct PRMuteRecord: Codable, Equatable, Sendable {
    enum Horizon: String, Codable, Sendable {
        case until
        case untilMerged
    }

    var horizon: Horizon
    /// Only for `.until`. A record with `.until` and no date would never expire, so it is read as
    /// `.untilMerged` rather than trusted.
    var until: Date?

    init(horizon: Horizon, until: Date? = nil) {
        self.horizon = horizon
        self.until = until
    }

    static func hours(_ hours: Double, from now: Date) -> PRMuteRecord {
        PRMuteRecord(horizon: .until, until: now.addingTimeInterval(hours * 3600))
    }

    func state() -> PRMuteState {
        switch horizon {
        case .until:
            guard let until else { return .untilMerged }
            return .until(until)
        case .untilMerged:
            return .untilMerged
        }
    }
}

/// Where mute records live. A protocol so the policy can be tested without UserDefaults and so a
/// future store can move without touching the rule.
protocol PRMuteStoring {
    /// The new record for this account and pull request, if this account wrote one.
    func record(account: MonitorAccountKey, identity: String) -> PRMuteRecord?
    func set(_ record: PRMuteRecord, account: MonitorAccountKey, identity: String)
    /// The account's own record only. The legacy store is deliberately not touched here.
    func clear(account: MonitorAccountKey, identity: String)
    /// The pre-account identifiers. Never attributed to a login.
    func legacyIdentities() -> Set<String>
    func clearLegacy(identity: String)
}

/// `UserDefaults`-backed store: one dictionary per account, plus the legacy array untouched.
final class UserDefaultsPRMuteStore: PRMuteStoring {
    private let defaults: UserDefaults
    /// The key the app has always used for a bare identifier list. Read and written as-is so a
    /// record made before this change keeps exactly the meaning it had.
    static let legacyKey = "muted_pr_identifiers"
    /// Records are keyed by the account's stable identity, never its login: a login can be renamed or
    /// reused, and lowercasing it would fold two endpoints that differ only by case into one store. The
    /// digest is the same fixed-length, case-canonical value the activity history and the notification
    /// ledger use, so all three agree on which account a record belongs to.
    static func key(for account: MonitorAccountKey) -> String {
        "pr_mute_records.\(account.identityDigest)"
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    func record(account: MonitorAccountKey, identity: String) -> PRMuteRecord? {
        let all = defaults.dictionary(forKey: Self.key(for: account)) ?? [:]
        guard let raw = all[identity] as? [String: Any],
              let horizon = raw["horizon"] as? String,
              let parsed = PRMuteRecord.Horizon(rawValue: horizon) else { return nil }
        let until = (raw["until"] as? Double).map { Date(timeIntervalSince1970: $0) }
        return PRMuteRecord(horizon: parsed, until: until)
    }

    func set(_ record: PRMuteRecord, account: MonitorAccountKey, identity: String) {
        var all = defaults.dictionary(forKey: Self.key(for: account)) ?? [:]
        var stored: [String: Any] = ["horizon": record.horizon.rawValue]
        if let until = record.until { stored["until"] = until.timeIntervalSince1970 }
        all[identity] = stored
        defaults.set(all, forKey: Self.key(for: account))
    }

    func clear(account: MonitorAccountKey, identity: String) {
        var all = defaults.dictionary(forKey: Self.key(for: account)) ?? [:]
        guard all.removeValue(forKey: identity) != nil else { return }
        defaults.set(all, forKey: Self.key(for: account))
    }

    func legacyIdentities() -> Set<String> {
        Set(defaults.stringArray(forKey: Self.legacyKey) ?? [])
    }

    func clearLegacy(identity: String) {
        let existing = legacyIdentities()
        guard existing.contains(identity) else { return }
        var updated = existing
        updated.remove(identity)
        defaults.set(Array(updated).sorted(), forKey: Self.legacyKey)
    }
}

/// The read a card performs: the effective state, and the one action that ends it.
struct PRMuteResolver {
    let store: PRMuteStoring
    /// Nil until the viewer identity is resolved. A legacy record still reads as muted and can still be
    /// cleared — it is a statement about the pull request, not about an account — but no new record is
    /// read or written, because there is no account to attribute it to.
    let account: MonitorAccountKey?

    func state(for identity: String) -> PRMuteState {
        PRMutePolicy.effective(
            new: account.flatMap { store.record(account: $0, identity: identity) }?.state(),
            legacy: store.legacyIdentities().contains(identity)
        )
    }

    /// Ends the mute for this pull request on this account. The legacy entry for this pull request
    /// goes too — that is the record the card was showing — but no other account and no other pull
    /// request is touched.
    func unmute(_ identity: String) {
        if let account { store.clear(account: account, identity: identity) }
        store.clearLegacy(identity: identity)
    }
}
