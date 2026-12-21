import Foundation

/// What a response that just arrived is allowed to do.
///
/// Three separate answers live here because they are three separate questions, and code that
/// answers two of them with one `if` is how a stale reply ends up on the screen:
///
/// * **is it still relevant** — the activation generation (§3.3),
/// * **where may it be stored** — always the profile that asked, never the active one,
/// * **may it move the UI** — only when it belongs to the active profile.
enum RefreshDisposition: Equatable, Sendable {
    /// The answer belongs to an activation that is over. Nothing is written, nothing is shown.
    case discard
    /// The answer is good and belongs to a profile that is not active. It goes to that profile's
    /// own cache, and the window does not change: the numbers on screen are another profile's.
    case cacheInactive(profileID: String)
    /// The answer is good and belongs to the active profile.
    case cacheAndPresent
}

/// The identity a request was sent under.
///
/// `profileID` alone is not enough: after A → B → A an old answer for A carries the same id as
/// the current profile, and comparing ids alone would accept it. The generation is what makes
/// "same profile, older activation" distinguishable from "same profile, current activation".
struct RefreshTicket: Equatable, Sendable {
    let profileID: String
    let generation: UInt64

    init(profileID: String, generation: UInt64) {
        self.profileID = profileID
        self.generation = generation
    }
}

/// The activation state every decision is made against.
///
/// This is a value, not a manager: the app owns one and replaces it on every switch, so a
/// decision can be replayed in a test from a fixed snapshot instead of from whatever the app
/// happened to be doing.
struct ProfileActivation: Equatable, Sendable {
    /// The profile the window shows.
    private(set) var activeProfileID: String
    /// Counts activations, not profiles. Every real switch increments it, so a ticket minted
    /// before the switch carries a different number and cannot be mistaken for a current one.
    private(set) var generation: UInt64
    /// How many profiles exist. One profile is the v1.9.0 shape and must behave exactly like it.
    private(set) var profileCount: Int
    /// Only profiles that differ from `.quiet` are stored; `behaviors[id] ?? .quiet` reads it.
    private(set) var behaviors: [String: InactiveBehavior]

    init(
        activeProfileID: String,
        profileCount: Int = 1,
        behaviors: [String: InactiveBehavior] = [:],
        generation: UInt64 = 0
    ) {
        self.activeProfileID = activeProfileID
        self.profileCount = max(profileCount, 1)
        self.behaviors = behaviors
        self.generation = generation
    }

    // MARK: - Activation

    /// Move to `profileID`, or stay exactly where we are.
    ///
    /// A switch to the profile that is already active is not a switch: §5.4 makes it a no-op end
    /// to end (the store writes nothing), so bumping the generation here would throw away
    /// in-flight answers that are still perfectly valid.
    mutating func activate(_ profileID: String) {
        guard profileID != activeProfileID else { return }
        activeProfileID = profileID
        generation &+= 1
    }

    /// The ticket a request sent right now would carry.
    func currentTicket(for profileID: String? = nil) -> RefreshTicket {
        RefreshTicket(profileID: profileID ?? activeProfileID, generation: generation)
    }

    // MARK: - §3.3 the hard rule

    func disposition(for ticket: RefreshTicket) -> RefreshDisposition {
        guard ticket.generation == generation else { return .discard }
        guard ticket.profileID != activeProfileID else { return .cacheAndPresent }
        // A request for an inactive profile should not have been sent unless that profile asked
        // to keep polling; if it arrives anyway it is still discarded rather than stored, because
        // nothing will ever read a cache that this profile's policy says must not be kept fresh.
        return behavior(for: ticket.profileID).polling == .continue
            ? .cacheInactive(profileID: ticket.profileID)
            : .discard
    }

    // MARK: - Non-active decisions

    func behavior(for profileID: String) -> InactiveBehavior {
        behaviors[profileID] ?? .quiet
    }

    /// Whether this profile's own data may be kept fresh while it is not the active one.
    func mayRefresh(_ profileID: String) -> Bool {
        profileID == activeProfileID || behavior(for: profileID).polling == .continue
    }

    /// Whether this profile's numbers may reach the Dock badge / menu bar count.
    ///
    /// With a single profile this is the v1.9.0 answer for the active profile and a flat refusal
    /// for anything else, which is what "no cross-profile badge merging" means in practice.
    func contributesToBadge(_ profileID: String) -> Bool {
        if profileID == activeProfileID { return true }
        guard profileCount > 1 else { return false }
        return behavior(for: profileID).badge == .include
    }

    /// Whether a notification about this profile may be delivered.
    func mayNotify(_ profileID: String) -> Bool {
        if profileID == activeProfileID { return true }
        guard profileCount > 1 else { return false }
        return behavior(for: profileID).notifications == .allow
    }

    /// §3.4: the switcher capsule is not rendered at all with one profile.
    var showsProfileSwitcher: Bool { profileCount > 1 }

    /// Profiles whose timers may run. With one profile this is exactly the active one, so
    /// nothing is kept alive for a profile that does not exist.
    var refreshableProfiles: [String] {
        guard profileCount > 1 else { return [activeProfileID] }
        return [activeProfileID]
            + behaviors.keys.filter { $0 != activeProfileID && behavior(for: $0).polling == .continue }.sorted()
    }
}

/// Carries the activation a round was started under from the start of the fetch to its publish.
///
/// Two fields, not one: a round in flight and the round last published are different answers, and
/// a surface that renders the published one must not see the next round's ticket while that round
/// is still fetching. Publishing always moves the in-flight stamp over, so a round can never
/// inherit the activation of the round before it.
struct RefreshRoundStamp: Equatable, Sendable {
    private(set) var inFlight: RefreshTicket?
    private(set) var published: RefreshTicket?

    init(inFlight: RefreshTicket? = nil, published: RefreshTicket? = nil) {
        self.inFlight = inFlight
        self.published = published
    }

    /// The round is about to go async. Nothing else may stamp it afterwards.
    mutating func begin(_ ticket: RefreshTicket?) {
        inFlight = ticket
    }

    /// The round landed. `published` becomes whatever this round was stamped with, including
    /// `nil`, so an untracked round does not keep a previous round's activation alive.
    mutating func publish() {
        published = inFlight
        inFlight = nil
    }
}

/// Whether Team Ops may treat the round on screen as a complete pass of the current account.
///
/// The team-wide tables (load, bottlenecks, CI cause, standup) may only be filled from a set that is
/// a *complete pass of this account*. Two facts decide that, kept separate because they fail for
/// different reasons:
///
/// * a pass must have published at all — `publishedAt != nil`. A cold start that loaded a disk cache,
///   or a collection-changing configuration drop, leaves this nil: the source list may be non-empty,
///   but it is not a pass we ran under the current state;
/// * the pass must be this account's — `publishedUsername == auth.username`. A direct A→B switch
///   keeps the previous round until B's first pass lands, so a matching timestamp alone is not
///   enough.
///
/// `isLoading` is deliberately **not** part of this, because the tables read the last *published*
/// round rather than the live list (see `TeamOpsRoundSource`). A refresh in progress repaints the
/// live list with half-finished frames, but those never reach the team tables, so the last complete
/// round keeps describing them and there is nothing to flicker.
///
/// This is distinct from the Saved Views `openSetComplete` (`hasCompleteSavedViewsOpenSet`), which
/// asks the narrower "is nothing in flight right now". The two are intentionally not merged.
enum TeamOpsRoundCompleteness {
    static func isComplete(
        publishedAt: Date?,
        publishedUsername: String?,
        auth: LocalAuthSnapshot
    ) -> Bool {
        guard auth.isAuthenticated, let username = auth.username else { return false }
        guard publishedAt != nil else { return false }
        // Compare two present strings. `publishedUsername` may still be nil (an older round with no
        // attribution); that must read as "not current", never as a nil==nil match.
        return publishedUsername == username
    }
}

/// Which PR list the Team Ops team-wide tables read.
///
/// Not the live `prList`: a foreground refresh repaints it with incremental frames — an index-only
/// frame carries new PRs the pass has not observed yet, so a table built from it would report a
/// complete set that is a half-finished pass. The last complete *published* round is the only list
/// that describes a finished pass. With no published round (cold start, a just-cleared round) the
/// live list stands in, and `TeamOpsRoundCompleteness` reports it as not complete so the tables show
/// "unknown".
enum TeamOpsRoundSource {
    static func list(published: PRList?, live: PRList) -> PRList {
        published ?? live
    }
}

/// Which pull-request list the Saved Views numbers (the rail's counts and the menu bar badge) read.
///
/// A foreground refresh repaints the live `prList` with half-finished incremental frames
/// (`PRManager.applyIncrementalProgress`), and every frame publishes a Saved Views round. Those
/// frames are not a complete open set, so a count built from them has no number to show: the rail's
/// numbers and the menu bar badge blanked for the whole refresh and came back only when the final
/// frame landed. While a refresh is in flight, the numbers keep describing the last complete
/// published round of the current account instead — the same "complete pass of this account"
/// `TeamOpsRoundCompleteness` asks for. Everything else — a cold start with no published round, a
/// round cleared by a configuration change, another account's round, a failed refresh — falls back
/// to the live list and its own completeness answer, so "unknown" still reaches the screen when
/// there is nothing complete to keep. A round published for a previous profile activation is not
/// retained either: switching profiles under the same account clears the surfaces, and the old
/// profile's number must not come back while the new profile's first refresh is in flight. A
/// failed refresh is deliberately not "in flight": it leaves the round incomplete, unknown, exactly
/// as before.
enum SavedViewsRoundSource {
    struct Round {
        /// The list the evaluation and the slot readings are built from.
        let list: PRList
        /// Whether that list is a complete open set of the current account.
        let openSetComplete: Bool
        /// True when `list` is the retained published round rather than the live list.
        let isRetained: Bool
    }

    static func round(
        live: PRList,
        liveOpenSetComplete: Bool,
        published: PRList?,
        publishedIsComplete: Bool,
        publishedTicket: RefreshTicket?,
        activeTicket: RefreshTicket?,
        refreshing: Bool
    ) -> Round {
        guard refreshing, publishedIsComplete,
              publishedBelongsToActiveActivation(publishedTicket: publishedTicket, activeTicket: activeTicket),
              let published else {
            return Round(list: live, openSetComplete: liveOpenSetComplete, isRetained: false)
        }
        return Round(list: published, openSetComplete: true, isRetained: true)
    }

    /// A round with no ticket came from a caller that does not track activations; it keeps the
    /// pre-§3.3 behavior and belongs to whatever is active now. A stamped round is usable only by
    /// the exact activation that requested it: same profile and same generation.
    private static func publishedBelongsToActiveActivation(
        publishedTicket: RefreshTicket?,
        activeTicket: RefreshTicket?
    ) -> Bool {
        guard let publishedTicket else { return true }
        return publishedTicket == activeTicket
    }
}
