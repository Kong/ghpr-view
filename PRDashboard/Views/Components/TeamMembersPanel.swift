import SwiftUI

// MARK: - Settings · the team roster and its SLAs
//
// The roster has four states (§2.3 + errata E8/E9) and only one of them is "here are the members".
// This file turns `ResolvedMembers` into something a view can draw without judging anything: an
// empty roster and an unavailable roster are different facts, and only the unavailable one may use
// an empty state that says "no team", because the other one really is a team of nobody.

struct TeamMembersDisplay: Equatable {
    struct Row: Equatable {
        let login: String
        /// What to show as the person's name: the resolved display name, or the login.
        let title: String
        /// Nil means no SLA has been set — shown as `—`, never as a default of 0 hours.
        let slaHours: Int?
    }

    enum State: Equatable {
        /// No roster can be produced at all. The page shows an empty state, not "0 members".
        case unavailable
        /// There is a roster. `stale` means it came from an expired sync (state 2).
        case members(stale: Bool)
    }

    let state: State
    let rows: [Row]
    /// Human-readable reasons, in the order the resolution produced them.
    let notes: [String]

    init(_ resolved: ResolvedMembers) {
        notes = resolved.diagnostics.map(\.message)
        if resolved.isUnavailable {
            state = .unavailable
            rows = []
        } else {
            state = .members(stale: resolved.isStale)
            rows = resolved.members.map {
                Row(login: $0.login, title: $0.displayName ?? $0.login, slaHours: $0.slaHours)
            }
        }
    }

    /// A visible member count, or nil when there is no roster to count. Deliberately nil rather than
    /// 0 for the unavailable state: "we could not read the roster" is not "nobody is on the team".
    var memberCount: Int? {
        if case .members = state { return rows.count }
        return nil
    }
}

struct TeamMembersSettingsSection: View {
    let display: TeamMembersDisplay

    var body: some View {
        Section("Team members") {
            switch display.state {
            case .unavailable:
                Text("The team roster is not available. Nothing here means an empty team.")
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("settings-team-members-unavailable")
            case .members(let stale):
                if stale {
                    Text("This roster comes from an expired sync.")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
                if display.rows.isEmpty {
                    Text("The roster is empty.")
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(display.rows, id: \.login) { row in
                        HStack {
                            Text(row.title)
                            if row.title != row.login {
                                Text(row.login)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Text(row.slaHours.map { "\($0)h SLA" } ?? "— SLA")
                                .font(.callout.monospacedDigit())
                                .foregroundStyle(row.slaHours == nil ? .secondary : .primary)
                        }
                    }
                }
            }
            ForEach(display.notes, id: \.self) { note in
                Text(note)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }
}

// MARK: - Settings · reading the active profile's roster
//
// The page shows committed state, so it asks the resolver the "no fetch ran" question: the cached
// roster's own freshness decides whether it is stale. A live pass's outcome belongs to the refresh
// path that actually fetched (it passes its own `syncOutcome` to the Team Ops aggregator); deriving
// one here would claim a sync this page never saw.
//
// A recorded failure is the one thing taken from the file, and it comes through the same derivation
// the socket and the Workspace use: `.failed` degrades the roster to the hand-written list (E8),
// while a recorded success is reported as "no fetch" so the cache's timestamp decides freshness.

/// The editable copy of one profile's team configuration. The page edits this, never the file:
/// Save is the only path into `profiles.json`, and it goes through the same validation the store
/// applies so a refusal can be shown before anything is written.
struct TeamRosterDraft: Equatable {
    var memberSource: MemberSource
    /// Logins as the person wrote them. Comparison is case-insensitive, like GitHub's.
    var members: [String]
    /// SLA hours per member, keyed by the lowercased login. Absent means no SLA is set.
    var slaHours: [String: Int]
    var org: String
    var slug: String

    init(context: TeamContext) {
        memberSource = context.memberSource
        members = context.members.map(\.login)
        var hours: [String: Int] = [:]
        for entry in context.members {
            let key = entry.login.lowercased()
            if let override = context.memberOverrides.first(where: { $0.key.lowercased() == key }),
               let value = override.value.slaHours {
                hours[key] = value
            }
        }
        slaHours = hours
        org = context.githubTeam?.org ?? ""
        slug = context.githubTeam?.slug ?? ""
    }
}

/// Fetches one GitHub team's logins and records them the way the refresh path already does.
/// Returns how many logins came back, or why the read failed; the page never reaches GitHub itself.
/// Why a roster read failed, in words the page can show.
struct TeamRosterRefreshFailure: Error, Equatable {
    var message: String
    /// The revision this attempt wrote, when it wrote one — a failure that still recorded itself
    /// moved the file, and the page has to move with it or its next save looks stale.
    var revision: UInt64?
    init(_ message: String, revision: UInt64? = nil) {
        self.message = message
        self.revision = revision
    }
}

/// What one "Sync now" came back with.
struct TeamRosterRefreshOutcome: Equatable {
    let memberCount: Int
    /// The revision the write transaction produced, when this answer changed the file. Nil means
    /// nothing was written, so there is no newer state for the editor to save against.
    let revision: UInt64?
}

/// One "Sync now", frozen when the person clicked it.
///
/// The answer travels back through a fetch that takes seconds, so it must be able to say what it
/// was for. The revision is the file the page had read: a write of this answer onto a later file
/// would be an answer about a configuration nobody is looking at any more — and the page's own
/// guard could only stop it from being *shown*, not from landing.
struct TeamRosterRequest: Equatable {
    let profileID: String
    let org: String
    let slug: String
    let revision: UInt64
}

typealias TeamRosterRefresher = (_ request: TeamRosterRequest) async -> Result<TeamRosterRefreshOutcome, TeamRosterRefreshFailure>

@MainActor
final class SettingsTeamMembersModel: ObservableObject {
    /// The active profile's name; nil when the document has no active profile at all.
    @Published private(set) var profileName: String?
    /// The active profile's roster; nil when the profile has no team context to resolve one from.
    @Published private(set) var display: TeamMembersDisplay?
    /// Why the document could not be read cleanly, when it could not.
    @Published private(set) var problem: String?
    /// The editable copy of the active profile's configuration; nil when the profile cannot hold
    /// one (a personal profile) or there is no active profile.
    @Published private(set) var draft: TeamRosterDraft?
    /// The state the draft was loaded from, for "are there unsaved edits".
    private var savedDraft: TeamRosterDraft?
    /// The file this page's draft was read from.
    ///
    /// A save compares against it, not against the file as it stands at the moment of the click:
    /// the draft describes *this* state, and writing it onto a later file would put an old roster
    /// and old SLAs back over whatever changed in the meantime. Only the page itself may move it —
    /// its own save, or a sync it asked for once the fields it edits are proven unchanged.
    private var loadedRevision: UInt64 = 0
    /// The active profile the draft belongs to. A refresh answer for another profile is dropped.
    private var draftProfileID: String?
    @Published private(set) var isRefreshing = false
    /// One sentence about the roster's last sync, read from the committed file.
    @Published private(set) var syncSummary: String = "Never synced."
    /// The outcome of the last Save or Refresh, shown under the buttons.
    @Published private(set) var message: String?
    /// Why Save would be refused, computed from the draft before touching the store.
    var issues: [String] { draft.map(Self.issues(in:)) ?? [] }
    var hasChanges: Bool { draft != nil && draft != savedDraft }

    private let store: ProfileStore
    private let now: () -> Date
    /// Injected by the app once the window exists: the page never reaches GitHub itself.
    var refresher: TeamRosterRefresher?
    /// What the three text fields may offer. The same local projection the milestone editor uses:
    /// organizations and team slugs already in the profiles document, plus the logins the
    /// collected pull requests and their reviewers carry. Empty by default, which leaves every
    /// field a plain text field.
    var candidateSource = InputCandidateSource()

    /// The account's own directories, when this build can read them. Nil leaves the fields on the
    /// local lists. Asked for by the buttons beside the fields, never on a keystroke.
    var directory: InputDirectory?
    @Published private(set) var directoryNotice: String?
    @Published private(set) var directoryBusy = false
    var canRefreshDirectories: Bool { directory?.isAvailable == true }

    /// Organizations the field offers: what the app has seen, then what the account belongs to
    /// **now**. Read live rather than copied, so a page left open across an account switch cannot
    /// keep offering the previous account's organizations.
    var organizationCandidates: [String] {
        CandidateMatching.deduplicated(candidateSource.organizations
                                       + (directory?.current.organizations ?? []))
    }

    /// Team slugs the field offers for the organization typed above it, from the same live answer.
    func teamSlugCandidates(in organization: String) -> [String] {
        let owner = organization.trimmingCharacters(in: .whitespacesAndNewlines)
        var values = candidateSource.teamSlugs(in: owner)
        if !owner.isEmpty {
            values.append(contentsOf: directory?.current.teams[owner.lowercased()] ?? [])
        }
        return CandidateMatching.deduplicated(values)
    }

    /// Reads the organizations the signed-in account belongs to. Nothing is read on a keystroke.
    func refreshDirectoryOrganizations() {
        guard let directory, directory.isAvailable else { return }
        directoryBusy = true
        directoryNotice = nil
        Task { @MainActor [weak self] in
            let result = await directory.organizations()
            guard let self else { return }
            self.directoryBusy = false
            switch result {
            case .success(let names):
                self.directoryNotice = names.isEmpty
                    ? "This account belongs to no organization."
                    : String(localized: "Read \(names.count) organization(s).")
            case .failure(let failure):
                self.directoryNotice = String(localized: "Could not read organizations: \(failure.message)")
            }
        }
    }

    /// Reads the teams the account can see in the organization its draft names.
    func refreshDirectoryTeams() {
        guard let directory, directory.isAvailable else { return }
        let org = draft?.org.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !org.isEmpty else {
            directoryNotice = "Type the organization first."
            return
        }
        directoryBusy = true
        directoryNotice = nil
        Task { @MainActor [weak self] in
            let result = await directory.teams(in: org)
            guard let self else { return }
            self.directoryBusy = false
            switch result {
            case .success(let slugs):
                self.directoryNotice = slugs.isEmpty
                    ? String(localized: "This account can see no team in \(org).")
                    : String(localized: "Read \(slugs.count) team(s) in \(org).")
            case .failure(let failure):
                self.directoryNotice = String(localized: "Could not read \(org)'s teams: \(failure.message)")
            }
        }
    }

    /// Revisiting the page shows what this session already read for this account — the fields read
    /// the cache live — and asks once for the organization list if this account has none yet.
    func restoreDirectoryCache() {
        guard let directory, directory.isAvailable else { return }
        if !directory.current.organizationsLoaded {
            refreshDirectoryOrganizations()
        }
    }

    init(
        store: ProfileStore? = nil,
        now: @escaping () -> Date = Date.init,
        refresher: TeamRosterRefresher? = nil
    ) {
        self.store = store ?? Self.defaultStore()
        self.now = now
        self.refresher = refresher
        reload()
    }

    /// A UI test can point this at a temporary directory so the page never reads the human's
    /// `profiles.json`. The shipped build always uses the default location.
    private static func defaultStore() -> ProfileStore {
        #if DEBUG
        if let path = ProcessInfo.processInfo.environment["GHPR_PROFILES_DIR"], !path.isEmpty {
            return ProfileStore(directory: URL(fileURLWithPath: path, isDirectory: true))
        }
        #endif
        return ProfileStore()
    }

    func reload() {
        let snapshot = store.snapshot()
        loadCommittedState(snapshot)
        // Only a page-level reload replaces the draft: opening the page, or a Discard, which is the
        // person asking for the file's version. A sync answer never does — see
        // `refreshCommittedState` for why.
        guard let active = snapshot.document.profile(id: snapshot.activeProfileID) else {
            draft = nil
            savedDraft = nil
            draftProfileID = nil
            return
        }
        if let context = active.teamContext {
            adopt(TeamRosterDraft(context: context), profileID: active.id, revision: snapshot.revision)
        } else if active.kind == .team {
            // A team profile that has never been configured still needs an editable draft: the page
            // is where the first configuration comes from.
            let empty = TeamRosterDraft(context: TeamContext(memberSource: .manual))
            adopt(empty, profileID: active.id, revision: snapshot.revision)
        } else {
            draft = nil
            savedDraft = nil
            draftProfileID = nil
        }
    }

    /// What entering this page does. A clean page is read again from the file, draft and base
    /// together — that is what "open the page" means. A page holding unsaved edits keeps them: a tab
    /// switch has nothing to say about the roster the person is in the middle of writing, so only
    /// the committed side is drawn again.
    ///
    /// The trade-off is deliberate and follows the same rule as a sync answer: on a dirty page the
    /// base stays where it was, so if the file moved underneath, the next save is refused as stale
    /// and Discard is the way to the file's version.
    func revisit() {
        // The lists under the fields are per account and already read once this session; showing
        // them again costs nothing and is not a request.
        restoreDirectoryCache()
        guard hasChanges else {
            reload()
            return
        }
        refreshCommittedState(in: store.snapshot(), adoptingRevision: nil)
    }

    /// Re-reads the committed side, then moves this page's save base onto the revision the write
    /// transaction produced — never onto a revision read afterwards.
    ///
    /// The request is pinned to `loadedRevision`, so the store only writes when the file still holds
    /// exactly what this page read; the revision that comes back is therefore this page's own write
    /// and nothing else. A re-read, by contrast, can already contain a write that landed after ours,
    /// and adopting that would hand away the protection the next save needs.
    ///
    /// Only the committed side is re-read: the roster the file holds and how its last sync went. The
    /// draft, the profile it belongs to and the revision it is saved against are left exactly as the
    /// person left them — a sync writes the team cache, never the members or their SLAs, so a re-read
    /// has nothing to say about what is on screen, and replacing the draft would only throw away
    /// edits the answer is not about.
    /// The same, drawn from a snapshot the caller already took. One read decides both what the page
    /// may show and whether it may show anything: a second read would let the profile change between
    /// the two, and the page would name one profile while the draft holds another.
    private func refreshCommittedState(in snapshot: ProfilesSnapshot, adoptingRevision: UInt64?) {
        loadCommittedState(snapshot, viewing: draftProfileID)
        guard let adoptingRevision else { return }
        loadedRevision = adoptingRevision
    }

    /// Draws the committed side of the file: the roster and the sentence about its last sync. It
    /// never touches the draft, which is why a sync answer can call it without risking an edit.
    ///
    /// `profileID` is the profile to draw: the one the draft belongs to, when the caller has one. A
    /// page that edits its own profile keeps showing that profile even if the file's active profile
    /// has moved on — the title, the roster and the draft have to name the same thing.
    private func loadCommittedState(_ snapshot: ProfilesSnapshot, viewing profileID: String? = nil) {
        problem = snapshot.diagnostics.map(\.message).first ?? snapshot.problem.map { String(describing: $0) }
        guard let active = snapshot.document.profile(id: profileID ?? snapshot.activeProfileID) else {
            profileName = nil
            display = nil
            return
        }
        profileName = active.name
        guard let context = active.teamContext else {
            display = nil
            syncSummary = "Never synced."
            return
        }
        let cache = context.githubTeam
        syncSummary = Self.summary(cache: cache)
        display = TeamMembersDisplay(resolveTeamMembers(
            context,
            sync: TeamSyncOutcome.derive(lastFailure: cache?.lastFailure, lastSyncedAt: cache?.lastSyncedAt),
            now: now()
        ))
    }

    /// Takes a draft read from the file as the page's base. Called by `reload()` only: every caller
    /// of that is the person asking for the file's version — the page opening, or a Discard.
    private func adopt(_ loaded: TeamRosterDraft, profileID: String, revision: UInt64) {
        draft = loaded
        savedDraft = loaded
        draftProfileID = profileID
        loadedRevision = revision
    }

    private static func summary(cache: GitHubTeamCache?) -> String {
        guard let cache else { return "Never synced." }
        if let failure = cache.lastFailure {
            let stamp = failure.at.formatted(date: .abbreviated, time: .shortened)
            return "Last attempt failed (\(stamp)): \(failure.reason)"
        }
        guard let at = cache.lastSyncedAt else { return "Never synced." }
        let count = cache.logins.count
        return "Last synced \(at.formatted(date: .abbreviated, time: .shortened)): \(count) member\(count == 1 ? "" : "s")."
    }

    // MARK: - Editing the draft

    func setMemberSource(_ source: MemberSource) {
        draft?.memberSource = source
    }

    func setOrg(_ text: String) {
        draft?.org = text
    }

    func setSlug(_ text: String) {
        draft?.slug = text
    }

    /// Adds a login, case-insensitively unique. Returns false when it was already there, so the
    /// field can clear only on a real add.
    @discardableResult
    func addMember(_ login: String) -> Bool {
        guard var draft else { return false }
        let trimmed = login.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        guard !draft.members.contains(where: { $0.caseInsensitiveCompare(trimmed) == .orderedSame }) else {
            return false
        }
        draft.members.append(trimmed)
        self.draft = draft
        return true
    }

    func removeMember(_ login: String) {
        draft?.members.removeAll { $0.caseInsensitiveCompare(login) == .orderedSame }
        // The override itself stays in the file: it is a preference about a person, not membership.
        draft?.slaHours.removeValue(forKey: login.lowercased())
    }

    func setSLA(_ hours: Int?, for login: String) {
        guard let hours else {
            draft?.slaHours.removeValue(forKey: login.lowercased())
            return
        }
        draft?.slaHours[login.lowercased()] = max(1, hours)
    }

    func discard() {
        // Discard means "my changes go, the file's version stays" — so it has to read the file, not
        // the copy this page loaded. After a conflict the loaded copy is the stale one, and a
        // discard that restored it would leave the page refusing every save with no way back.
        reload()
        message = nil
    }

    // MARK: - Validation

    static func issues(in draft: TeamRosterDraft) -> [String] {
        var issues: [String] = []
        let org = draft.org.trimmingCharacters(in: .whitespacesAndNewlines)
        let slug = draft.slug.trimmingCharacters(in: .whitespacesAndNewlines)
        if draft.memberSource != .manual {
            if org.isEmpty { issues.append(String(localized: "Enter the GitHub organization for the team.")) }
            if slug.isEmpty { issues.append(String(localized: "Enter the team slug (the last part of github.com/orgs/<org>/teams/<slug>).")) }
            if org.contains("/") || slug.contains("/") {
                issues.append(String(localized: "Organization and team slug are separate: write them without a slash."))
            }
        }
        if draft.memberSource == .manual && draft.members.isEmpty {
            issues.append(String(localized: "A hand-written roster needs at least one member."))
        }
        if draft.members.count > TeamLimits.maxMembers {
            issues.append(String(localized: "A team can have at most \(TeamLimits.maxMembers) members."))
        }
        if Set(draft.members.map { $0.lowercased() }).count != draft.members.count {
            issues.append(String(localized: "Two members have the same login."))
        }
        if draft.members.contains(where: { $0.range(of: "^[a-zA-Z0-9-]+$", options: .regularExpression) == nil }) {
            issues.append(String(localized: "Logins use letters, digits and hyphens only."))
        }
        return issues
    }

    // MARK: - Saving

    /// Writes the draft into the active profile. One transaction, one revision check: a stale file
    /// is reported instead of overwritten, and a refusal keeps the draft on screen.
    @discardableResult
    func save() -> Bool {
        if case .saved = save(withViews: nil) { return true }
        return false
    }

    /// What the window's single Save did. The window writes this roster and the Views catalog
    /// together, so the answer names the page that refused rather than a bare Bool.
    enum WindowSaveResult: Equatable {
        /// Both drafts reached the file. `views` is the catalog the transaction wrote for the Views
        /// page, already normalised the way the file holds it; `nil` when that page was not saved.
        case saved(views: [SavedViewDefinition]?, revision: UInt64)
        /// This page refused; `message` carries the sentence it shows.
        case teamRefused
        /// The Views draft refused; the sentence belongs on that page.
        case viewsRefused(String)
    }

    /// The revision this page's draft was read at. The window compares every page's base against
    /// one read of the file, so a page that missed an external write refuses the whole click
    /// instead of overwriting what it never saw.
    var saveBase: UInt64 { loadedRevision }

    /// The `profiles.json` this page writes, for the window to prove both pages point at the same
    /// file. A matching revision is not proof: two files can hold identical bytes.
    var profilesFileURL: URL { store.fileURL }

    /// Called once this page's own write has committed, with the revision the draft was based on
    /// and the one the transaction produced. The window hands that pair to the other page so its
    /// draft is not refused by a save the person just made here.
    var onOwnWrite: ((_ before: UInt64, _ written: UInt64) -> Void)?

    /// Called once a roster write has committed — the window's Save, or a "Sync now" that wrote
    /// the file. The app recomputes Team Ops from the committed roster on this signal so the
    /// Workspace does not keep showing "not set up" until the next round happens on its own.
    /// Never called for a refusal or a sync that wrote nothing.
    var onRosterCommitted: (() -> Void)?

    /// Moves this page's base onto a revision this window wrote, and only when the draft is based
    /// on the revision that write replaced. Any other base means something this page never saw also
    /// moved the file, and the next save has to be refused as stale.
    func adoptOwnWrite(from before: UInt64, to written: UInt64) {
        guard loadedRevision == before else { return }
        loadedRevision = written
    }

    /// Writes this page's draft and, when the window is saving both pages, the Views catalog in
    /// the same transaction.
    ///
    /// Both drafts live in one `profiles.json`, so one compare-and-swap writes them: a refusal
    /// writes neither, and one page's own write can never make the other page look stale. The
    /// catalog may belong to a different profile than this page (the editor pins the profile it
    /// was opened for), so each draft is applied to its own entry before that single write.
    func save(withViews viewsDraft: PendingViewsDraft?) -> WindowSaveResult {
        guard let draft, let profileID = draftProfileID else { return .teamRefused }
        let before = loadedRevision
        let snapshot = store.snapshot()
        // The Views page is asked first — its validation and then its staleness — because it is the
        // page the window lands on when both refuse: two failures stop at the earlier page rather
        // than depending on call order. A stale Views draft therefore beats an invalid roster.
        if let viewsDraft {
            let violations = SavedViewsStore.violations(in: viewsDraft.views)
            guard violations.isEmpty else {
                return .viewsRefused(SettingsViewsModel.sentence(for: violations))
            }
            // Every page's base has to be this read of the file. A page that missed any write is
            // refused here, before anything is written — whatever that write touched: the rule is
            // the revision, not whether the fields on screen happen to look the same.
            //
            // This window's own writes do not make a page look stale: the writer hands the other
            // page the pair it saw, `(before, written)`, and that page moves only when its base is
            // still `before` (`adoptOwnWrite`). Nothing else advances a base, so a version this
            // page never saw stays refused.
            guard viewsDraft.revision == snapshot.revision else {
                return .viewsRefused(SettingsViewsModel.staleDraftMessage)
            }
        }
        let problems = Self.issues(in: draft)
        guard problems.isEmpty else {
            message = problems[0]
            return .teamRefused
        }
        guard snapshot.revision == loadedRevision else {
            message = Self.staleDraftMessage
            return .teamRefused
        }
        guard let index = snapshot.document.profiles.firstIndex(where: { $0.id == profileID }),
              snapshot.document.profiles[index].kind == .team else {
            message = Self.missingProfileMessage
            return .teamRefused
        }
        var document = snapshot.document
        Self.apply(draft, to: &document.profiles[index])
        if let viewsDraft {
            let catalogProfileID = viewsDraft.profileID ?? document.activeProfileID
            guard let catalogIndex = document.profiles.firstIndex(where: { $0.id == catalogProfileID }) else {
                return .viewsRefused(Self.missingProfileMessage)
            }
            document.profiles[catalogIndex].views = ViewsCatalogDraft.applying(
                viewsDraft.views,
                to: document.profiles[catalogIndex].views
            )
        }
        do {
            // Pinned to the revision this transaction read, which the guards above proved every
            // participating page was based on. The store refuses anything else, so a write that
            // lands between this read and this commit is caught instead of quietly putting an old
            // roster back over newer edits.
            let written = try store.applyProfiles(document, expectedRevision: snapshot.revision)
            // Everything the page shows afterwards comes out of the transaction's own snapshot: the
            // draft the store wrote (normalised the way the file holds it), the committed roster and
            // the base. Nothing is read again — a re-read could already carry a write that landed
            // after this one, and the page would show someone else's roster under "Saved." and hand
            // the next save a base it does not own.
            loadCommittedState(written, viewing: profileID)
            let writtenContext = written.document.profile(id: profileID)?.teamContext
            // Draft and saved draft come from the same snapshot, or the page would call itself
            // changed the moment it finished saving: the store normalises what it writes (trimmed
            // org and slug, one override key per person) and the typed text does not.
            let saved = writtenContext.map { TeamRosterDraft(context: $0) } ?? draft
            adopt(saved, profileID: profileID, revision: written.revision)
            // An adoption reads the transaction's own snapshot, never a fresh read: a re-read can
            // already carry a write that landed after this one.
            let writtenCatalog = viewsDraft.flatMap { pending in
                written.document
                    .profile(id: pending.profileID ?? written.document.activeProfileID)?
                    .views
            }
            message = "Saved."
            onOwnWrite?(before, written.revision)
            // A combined write is already announced by the Views page's own `onSaved`; this
            // signal is for the Team-only path, where nothing else tells the app to recompute.
            if viewsDraft == nil { onRosterCommitted?() }
            return .saved(views: writtenCatalog, revision: written.revision)
        } catch let error as ProfilesStoreError {
            message = Self.describe(error)
            return .teamRefused
        } catch {
            message = "Could not save: \(error.localizedDescription)"
            return .teamRefused
        }
    }

    /// The file's entry for this page's draft: the roster, the SLAs and the team it names.
    static func apply(_ draft: TeamRosterDraft, to profile: inout Profile) {
        var context = profile.teamContext ?? TeamContext(memberSource: draft.memberSource)
        context.memberSource = draft.memberSource
        context.members = draft.members.map { TeamMemberEntry(login: $0) }
        for login in draft.members {
            let key = login.lowercased()
            // Write under the key the file already uses for this person. Choosing the login as
            // typed would leave "Ann" and "ann" side by side as two overrides for one member.
            let writeKey = context.memberOverrides.keys.first { $0.lowercased() == key } ?? login
            var override = context.memberOverrides[writeKey] ?? MemberOverride()
            override.slaHours = draft.slaHours[key]
            context.memberOverrides[writeKey] = override
        }
        if draft.memberSource != .manual {
            // The sync path only follows a cache that already names the team it should ask for.
            // Seeding it here is what makes the configuration the page just accepted syncable at
            // all; without it the profile looks configured and stays `.upToDate` forever.
            let org = draft.org.trimmingCharacters(in: .whitespacesAndNewlines)
            let slug = draft.slug.trimmingCharacters(in: .whitespacesAndNewlines)
            if let existing = context.githubTeam, existing.org == org, existing.slug == slug {
                // Same team: what the cache knows is still about this team.
            } else {
                // A different team: the members, the sync time and the failure all belong to the
                // team it no longer names. Keeping them would show the old roster as fresh for up
                // to a day, and hold a failure over a team that never had one.
                context.githubTeam = GitHubTeamCache(org: org, slug: slug)
            }
        }
        profile.teamContext = context
    }

    private static func describe(_ error: ProfilesStoreError) -> String {
        switch error {
        case .invalidProfile(let violations), .importRejected(let violations):
            return violations.map { violation in
                switch violation {
                case .manualRosterIsEmpty: return "A hand-written roster needs at least one member."
                case .tooManyMembers(_, let count): return "Too many members: \(count)."
                case .duplicateMember: return "Two members have the same login."
                case .personalProfileHasTeamContext: return "A personal profile cannot hold a team."
                default: return String(describing: violation)
                }
            }.first ?? "The file was refused."
        case .revisionConflict:
            return staleDraftMessage
        case .readOnly:
            return "The profiles file is read-only."
        default:
            return String(describing: error)
        }
    }

    /// The one sentence a refused save uses, whichever way the refusal was reached: the check
    /// before the store, or the compare-and-swap inside it. Both mean the same thing to the person
    /// reading it, and both lead to the same way out.
    static let staleDraftMessage = "The team configuration was updated elsewhere while this page was open, so nothing was saved. Your edits are still here; Discard drops them and loads the latest configuration."

    /// The profile this page edits can be renamed or deleted by another writer while the draft is
    /// open; a Save then has nothing to write into.
    static let missingProfileMessage = "The profile this page edits no longer exists."

    // MARK: - Refreshing the remote roster

    /// Asks for the team's members now, then re-reads the file so the status line tells the truth
    /// about what was recorded. An answer that arrives after the active profile changed is
    /// discarded: it was fetched for a configuration that is no longer on this page.
    func refresh() async {
        guard let draft, draft.memberSource != .manual else { return }
        guard let refresher, let profileID = draftProfileID else {
            message = "This build cannot read GitHub teams."
            return
        }
        let problems = Self.issues(in: draft)
        guard problems.isEmpty else {
            message = problems[0]
            return
        }
        // The read is for the team as it is saved: the answer is recorded against the team the
        // file names, and a request built from a team nobody has saved yet would be refused by
        // that check with a message about the configuration having changed, which is not what
        // happened. Ask for the save instead, and leave the rest of the edits alone.
        if let savedDraft, !Self.targetsTheSameTeam(draft, savedDraft) {
            message = "Save these team settings first: Sync now reads the roster for the team as it is saved."
            return
        }
        // The request is frozen here, before the await: the profile, the team and the file the
        // page is showing are what this answer is about, and the write is refused if any of them
        // has moved by the time it comes back.
        let snapshot = store.snapshot()
        guard snapshot.activeProfileID == profileID else {
            message = "The team on this page is no longer the active profile."
            return
        }
        // The read is for the file this page loaded, the same one a save would write onto. If it
        // has moved, the answer would be recorded against a state the page never showed.
        guard snapshot.revision == loadedRevision else {
            message = "The team configuration was updated elsewhere while this page was open. Your edits are still here; Discard drops them and loads the latest configuration."
            return
        }
        let request = TeamRosterRequest(
            profileID: profileID,
            org: draft.org.trimmingCharacters(in: .whitespacesAndNewlines),
            slug: draft.slug.trimmingCharacters(in: .whitespacesAndNewlines),
            revision: loadedRevision
        )
        isRefreshing = true
        defer { isRefreshing = false }
        let result = await refresher(request)
        // One read answers both questions — is this still the page that asked, and what may it
        // show. Two reads would let the profile move in between, and the page would then name one
        // profile while the draft holds another.
        let delivered = store.snapshot()
        guard delivered.activeProfileID == profileID, draftProfileID == profileID else { return }
        // Past this point the page is still the page that asked, and still reading the same file: if
        // a discard (which re-reads) or a save moved the base while the read was out, the answer
        // belongs to a state nobody is looking at — the whole answer is dropped, its sentence and
        // its status line included, not just the revision it would have moved.
        guard loadedRevision == request.revision else { return }
        switch result {
        case .success(let answer):
            message = answer.memberCount == 0
                ? "The team returned no members; the previous roster and its failure were kept."
                : "Synced \(answer.memberCount) member\(answer.memberCount == 1 ? "" : "s")."
            // The save base follows the write this answer made — the transaction's own revision, not
            // anything read afterwards — so the person can go on and save what they were editing.
            refreshCommittedState(in: delivered, adoptingRevision: answer.revision)
            if answer.revision != nil { onRosterCommitted?() }
        case .failure(let reason):
            message = reason.message
            // A failure that still recorded itself wrote the file, and the page has to move with it:
            // a base left behind would refuse the person's next save as stale and send them off to
            // reopen the page, which would lose the edits this whole path exists to keep. A failure
            // that wrote nothing carries no revision and moves nothing.
            refreshCommittedState(in: delivered, adoptingRevision: reason.revision)
            if reason.revision != nil { onRosterCommitted?() }
        }
    }

    /// Whether both drafts would ask for the same roster: the same source and the same team.
    private static func targetsTheSameTeam(_ lhs: TeamRosterDraft, _ rhs: TeamRosterDraft) -> Bool {
        let trimmed = { (text: String) in text.trimmingCharacters(in: .whitespacesAndNewlines) }
        return lhs.memberSource == rhs.memberSource
            && trimmed(lhs.org) == trimmed(rhs.org)
            && trimmed(lhs.slug) == trimmed(rhs.slug)
    }
}

struct TeamMembersSettingsPage: View {
    @ObservedObject var model: SettingsTeamMembersModel
    @State private var newMember = ""

    var body: some View {
        if let profileName = model.profileName {
            Section("Profile") {
                LabeledContent("Members are resolved for", value: profileName)
                    .accessibilityIdentifier("settings-team-members-profile")
                if let problem = model.problem {
                    Text(problem)
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
            }
            if let draft = model.draft {
                editor(draft: draft)
                // The committed roster the rest of the app resolves against, read-only: the editable
                // list above is the hand-written one, and it is not what a sync-filled team shows.
                if let display = model.display {
                    TeamMembersSettingsSection(display: display)
                }
            } else {
                Section("Team members") {
                    Text("This profile is personal, so it has no team roster to configure.")
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("settings-team-members-personal")
                }
            }
        } else {
            Section("Team members") {
                Text("No profile is active, so there is no roster to show.")
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("settings-team-members-no-profile")
            }
        }
    }

    private func editor(draft: TeamRosterDraft) -> some View {
        Group {
            Section("Members come from") {
                Picker("Source", selection: Binding(
                    get: { draft.memberSource },
                    set: { model.setMemberSource($0) }
                )) {
                    Text("Hand-written list").tag(MemberSource.manual)
                    Text("GitHub team").tag(MemberSource.githubTeam)
                    Text("Both").tag(MemberSource.hybrid)
                }
                .pickerStyle(.segmented)
                .accessibilityIdentifier("settings-team-source")

                if draft.memberSource != .manual {
                    // Suggestions only: every value can still be typed, which is what keeps a team
                    // configurable offline or before its first sync. The lists are the same local
                    // projections the milestone editor uses — no keystroke asks GitHub.
                    LabeledContent("Organization") {
                        CandidateField(
                            prompt: "org (e.g. SampleOrg)",
                            text: Binding(
                                get: { draft.org },
                                set: { model.setOrg($0) }
                            ),
                            candidates: model.organizationCandidates,
                            identifier: "settings-team-org"
                        )
                    }
                    LabeledContent("Team slug") {
                        CandidateField(
                            prompt: "team slug (e.g. gateway-core)",
                            text: Binding(
                                get: { draft.slug },
                                set: { model.setSlug($0) }
                            ),
                            candidates: model.teamSlugCandidates(in: draft.org),
                            identifier: "settings-team-slug"
                        )
                    }
                    LabeledContent("Roster") {
                        Text(model.syncSummary)
                            .foregroundStyle(.secondary)
                    }
                    // The two lists above are what the app has seen. These read the account's own
                    // organizations and teams: pressed, not typed for, and a failure leaves both
                    // lists exactly as they were.
                    if model.canRefreshDirectories {
                        HStack(spacing: 8) {
                            Button {
                                model.refreshDirectoryOrganizations()
                            } label: {
                                Label("Refresh organizations", systemImage: "arrow.clockwise")
                            }
                            .controlSize(.small)
                            .disabled(model.directoryBusy)
                            .accessibilityIdentifier("settings-team-refresh-orgs")
                            Button {
                                model.refreshDirectoryTeams()
                            } label: {
                                Label("Refresh teams", systemImage: "arrow.clockwise")
                            }
                            .controlSize(.small)
                            .disabled(model.directoryBusy
                                      || draft.org.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                            .help("Reads the teams this account can see in the organization above.")
                            .accessibilityIdentifier("settings-team-refresh-teams")
                            Spacer(minLength: 0)
                        }
                        if let notice = model.directoryNotice {
                            Text(notice)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                                .accessibilityIdentifier("settings-team-directory-notice")
                        }
                    }
                    Button(model.isRefreshing ? "Syncing…" : "Sync now") {
                        Task { await model.refresh() }
                    }
                    .disabled(model.isRefreshing)
                    .accessibilityIdentifier("settings-team-refresh")
                }
            }

            Section("Members") {
                if draft.members.isEmpty {
                    Text(draft.memberSource == .manual
                         ? "No members yet."
                         : "No hand-written members. A GitHub team's roster appears below once it has synced.")
                        .foregroundStyle(.secondary)
                }
                ForEach(draft.members, id: \.self) { login in
                    HStack {
                        Text(login)
                        Spacer()
                        // A dash says "empty" but not what belongs there; the field takes an
                        // optional integer, so the example carries the unit the label spells out.
                        TextField("e.g. 24", value: slaBinding(login, in: draft), format: .number)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 64)
                            .accessibilityIdentifier("settings-team-sla-\(login)")
                        Text("h SLA")
                            .foregroundStyle(.secondary)
                        Button {
                            model.removeMember(login)
                        } label: {
                            Image(systemName: "minus.circle")
                        }
                        .buttonStyle(.borderless)
                        .accessibilityIdentifier("settings-team-remove-\(login)")
                    }
                }
                HStack {
                    CandidateField(
                        prompt: "GitHub login (e.g. octocat)",
                        text: $newMember,
                        candidates: model.candidateSource.members(
                            inTeamSlug: draft.slug,
                            organization: draft.org,
                            draftMembers: draft.members
                        ),
                        identifier: "settings-team-new-member"
                    )
                    Button("Add") {
                        if model.addMember(newMember) { newMember = "" }
                    }
                    .accessibilityIdentifier("settings-team-add-member")
                }
            }

            Section("Unsaved changes") {
                ForEach(model.issues, id: \.self) { issue in
                    Text(issue)
                        .font(.callout)
                        .foregroundStyle(.red)
                }
                HStack {
                    Button("Save team changes") { model.save() }
                        .disabled(!model.hasChanges || !model.issues.isEmpty)
                        .accessibilityIdentifier("settings-team-save")
                    Button("Discard") { model.discard() }
                        .disabled(!model.hasChanges)
                        .accessibilityIdentifier("settings-team-discard")
                    if let message = model.message {
                        Text(message)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
    }

    /// SLA hours for one member: empty means no SLA, and the model treats anything unparsable the
    /// same way rather than writing a number the person did not mean.
    private func slaBinding(_ login: String, in draft: TeamRosterDraft) -> Binding<Int?> {
        Binding(
            get: { draft.slaHours[login.lowercased()] },
            set: { model.setSLA($0, for: login) }
        )
    }
}
