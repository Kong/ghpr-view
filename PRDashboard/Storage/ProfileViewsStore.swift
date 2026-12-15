import Foundation

// MARK: - The views catalog seam
//
// Before Phase 2 the app read and wrote one `views.json` through `SavedViewsStore`. Phase 2 moves
// the views into `profiles.json`, one `views[]` per profile (§2.6 / §10 item 8): after migration
// `views.json` is read-only history, and every read and write of the live catalog goes through
// `ProfileStore`.
//
// `ViewsCatalogStore` is the seam the surfaces depend on. It is deliberately narrow and the write
// side is a **closed** operation: `applyViews` takes a whole draft and the revision it was read at
// and does read → validate → compare-and-swap inside the implementation. A caller never holds a
// revision or composes a new document itself, because "read a snapshot, edit it, write it back"
// is exactly how a concurrent edit to another profile gets reverted (the lost-update shape that a
// single-profile test cannot catch).
protocol ViewsCatalogStore {
    /// The committed catalog and the revision it was read at. `revision` is what `applyViews`
    /// expects back; a draft built from an older revision is refused rather than written.
    func snapshot() -> (load: SavedViewsLoad, revision: UInt64)
    /// The committed catalog. No network, no write.
    func load() -> SavedViewsLoad
    /// Validate `views`, then write them only if the underlying document is still at
    /// `expectedRevision`. A stale draft throws `SavedViewsStoreError.previewIsStale`.
    ///
    /// Returns the revision the transaction produced, when this store can name it: the Settings
    /// window hands that to the other page so its draft is not refused by this app's own write.
    /// `nil` for the legacy single-file store, which writes a different file.
    @discardableResult
    func applyViews(_ views: [SavedViewDefinition], expectedRevision: UInt64) throws -> UInt64?
    /// The name of the profile this store writes to, when it edits exactly one — `nil` for the
    /// legacy single-file store, which knows no profiles. The Settings editor shows this so a pinned
    /// editor states which profile a Save will reach instead of leaving the person to guess.
    ///
    /// Answered by the store itself, from the same document its writes go to, so the label and the
    /// write target cannot come from two different reads.
    var editingProfileName: String? { get }
    /// The id of that profile, when one is pinned. The Settings window writes the Views draft and
    /// the Team draft in one transaction over this file, and has to reach the same profile the
    /// editor was opened for — not whichever profile happens to be active at Save.
    var editingProfileID: String? { get }

    /// The `profiles.json` this store writes, when it writes one. The Settings window compares it
    /// against the roster page's file so the two drafts share a transaction only when they really
    /// are the same file — a matching revision is not enough, since two different files can hold
    /// identical bytes and so an identical revision. `nil` for a store that writes another file
    /// (the legacy single-file editor), which can never join the window's transaction.
    var documentURL: URL? { get }

    /// What this store can say about the profile a draft will be written to, for evaluating the
    /// draft **before** it is saved.
    ///
    /// Same reason as `editingProfileName`: the editor is pinned to the profile it was opened for,
    /// while the active profile can switch underneath it. A preview resolved from "the active
    /// profile" therefore describes a different profile than the Save will reach as soon as the
    /// person switches — with different defaults and a draft that leaves the overrides unset, the
    /// preview shows membership and verdicts the saved view will not have. Answered from the same
    /// document, and by the same profile resolution, as the write path.
    ///
    /// Three states rather than one optional, because the two "nothing to use" cases call for
    /// different answers: with no pinned profile at all the active profile's rules are the best
    /// available reading, while a pinned profile that has been deleted has no future Save to
    /// describe.
    var editingProfileDefaults: EditorProfileDefaults { get }

    /// The pinned profile a recommended-views preset is being applied for: its kind decides which
    /// preset, and its defaults and team context are what a team preset needs. Nil when the store
    /// edits no named profile (the legacy single-file store).
    var editingProfileContext: RecommendedViews.Context? { get }
}

extension ViewsCatalogStore {
    /// Default: this store does not edit a named profile.
    var editingProfileName: String? { nil }
    /// Default: no pinned id.
    var editingProfileID: String? { nil }
    /// Default: no shared `profiles.json`.
    var documentURL: URL? { nil }
    /// Default: this store pins no profile, so there are no pinned defaults either.
    var editingProfileDefaults: EditorProfileDefaults { .noPin }

    /// Default: no profile to take a kind, SLA or team from.
    var editingProfileContext: RecommendedViews.Context? { nil }
}

/// What a whole catalog draft means once it is written over what the file holds.
///
/// One definition, because three callers now compose it: the settings editor's own save, the
/// legacy single-file save, and the window transaction that writes this catalog together with the
/// team roster. Three copies of "a built-in keeps its identity, a missing one is restored" is how
/// the two surfaces drift apart.
enum ViewsCatalogDraft {
    /// The stored catalog as `draft` means it: the draft supplies the order and every
    /// user-editable field; a built-in keeps the identity fields it was stored with, and one the
    /// draft omits is restored rather than dropped.
    static func applying(
        _ draft: [SavedViewDefinition],
        to stored: [SavedViewDefinition]
    ) -> [SavedViewDefinition] {
        let storedByID = Dictionary(stored.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let draftIDs = Set(draft.map(\.id))
        var next: [SavedViewDefinition] = []
        for view in draft {
            guard let existing = storedByID[view.id], existing.isBuiltin else {
                next.append(view)
                continue
            }
            var locked = view
            locked.name = existing.name
            locked.icon = existing.icon
            locked.kind = existing.kind
            locked.source = existing.source
            next.append(locked)
        }
        for existing in stored where existing.isBuiltin && !draftIDs.contains(existing.id) {
            next.append(existing)
        }
        return BuiltinViews.normalized(next)
    }
}

/// The three states a `ViewsCatalogStore` can be in about the profile its draft will be written to.
enum EditorProfileDefaults: Equatable {
    /// The named profile the editor was opened for, with its blocker rules.
    case available(BlockerRules)
    /// The store edits no named profile (the legacy single-file store). The active profile is the
    /// only profile either side could name, so its rules are the best available reading — not a
    /// claim that a Save will reach it.
    case noPin
    /// The named profile no longer exists. Its Save is refused (`unknownView`), so a preview would
    /// describe a result that can never be produced; the page reports it as unavailable instead.
    case missing

    /// The rules to judge the draft by, or `nil` when the caller must fall back.
    var rules: BlockerRules? {
        if case .available(let rules) = self { return rules }
        return nil
    }
}

/// The legacy `views.json` store already has exactly these three operations, so it satisfies the
/// seam unchanged — the migration path still needs it to read the old file and write its `.bak`.
extension SavedViewsStore: ViewsCatalogStore {}

/// Reads and writes one profile's `views[]` inside `profiles.json`.
///
/// `profileID` is resolved per call, not stored, so one instance can follow the active profile for
/// the app context while an editor pins the profile it was opened for (a draft must be written to
/// the profile it was edited under, not to whichever profile happens to be active at Save).
///
/// Writes go through `ProfileStore.applyProfiles` under the revision this store just read, and
/// only the target profile's `views` is assigned — every other profile, and every other field of
/// the target profile, is carried over from that fresh snapshot. That is the shape
/// `TeamMemberSync` uses: re-read, touch only your own field, CAS on the revision you just read.
final class ProfileViewsStore: ViewsCatalogStore {
    private let store: ProfileStore
    private let profileID: () -> String?

    init(store: ProfileStore, profileID: @escaping () -> String?) {
        self.store = store
        self.profileID = profileID
    }

    /// The pinned profile's name, read from the same document the writes go to.
    ///
    /// A profile that no longer exists keeps its id but is marked `(missing)`: a plain name there
    /// would read like an ordinary profile and hide the one moment the label matters most, since a
    /// Save will refuse exactly then.
    var editingProfileName: String? {
        guard let id = profileID() else { return nil }
        let document = store.snapshot().document
        guard let profile = document.profile(id: id) else { return "\(id) (missing)" }
        return profile.name
    }

    /// The pin itself, not a name: the window's transaction writes the catalog into this profile
    /// even when the active profile has moved on.
    var editingProfileID: String? { profileID() }

    /// The exact file this store writes, so the window can prove both pages point at it.
    var documentURL: URL? { store.fileURL }

    /// What the pinned profile offers the preview, resolved here rather than by the caller so the
    /// *pin* and the resolution stay one thing.
    ///
    /// A named target answers exactly: present → its rules, gone → `.missing`, because a Save for it
    /// is refused and nothing can be previewed as a result. An unnamed store follows the write
    /// path's three-level fallback to say which profile a Save would reach, and answers `.noPin`
    /// only when even that finds nothing — leaving the caller's own fallback in charge there.
    var editingProfileDefaults: EditorProfileDefaults {
        let document = store.snapshot().document
        if let namedID = profileID() {
            guard let pinned = document.profile(id: namedID) else { return .missing }
            return .available(pinned.defaultBlockerRules)
        }
        return resolvedProfile(in: document).map { .available($0.defaultBlockerRules) } ?? .noPin
    }

    /// The profile the write path would reach, reduced to what a recommended-views preset reads.
    /// A pinned profile that no longer exists answers nil: its Save would be refused, so there is
    /// no preset to compute for it.
    var editingProfileContext: RecommendedViews.Context? {
        let document = store.snapshot().document
        if let namedID = profileID() {
            guard let pinned = document.profile(id: namedID) else { return nil }
            return RecommendedViews.Context(
                kind: pinned.kind,
                defaultBlockerRules: pinned.defaultBlockerRules,
                team: pinned.teamContext
            )
        }
        return resolvedProfile(in: document).map {
            RecommendedViews.Context(
                kind: $0.kind,
                defaultBlockerRules: $0.defaultBlockerRules,
                team: $0.teamContext
            )
        }
    }

    /// The profile this store currently points at, or the active one, or the first one — a build
    /// with a single profile keeps working without anything naming an id.
    private func resolvedProfile(in document: ProfilesDocument) -> Profile? {
        let wanted = profileID() ?? ""
        return document.profiles.first { $0.id == wanted }
            ?? document.profiles.first { $0.id == document.activeProfileID }
            ?? document.profiles.first
    }

    func snapshot() -> (load: SavedViewsLoad, revision: UInt64) {
        let snapshot = store.snapshot()
        // A profile that cannot be found presents an empty catalog rather than a failure: the
        // panel still opens, and a write will report the missing profile on its own. Resolve once
        // so `views` and `badgePolicy` cannot come from two different profiles.
        let profile = resolvedProfile(in: snapshot.document)
        let catalog = SavedViewsDocument(
            version: SavedViewsDocument.currentVersion,
            badgePolicy: profile?.badgePolicy,
            views: profile?.views ?? []
        )
        // The document's own outcome travels with the catalog. An unreadable or newer-schema
        // `profiles.json` must not arrive as a successful empty catalog: the caller treats a clean
        // read as authoritative and prunes the active profile's filters, pins and scroll anchors,
        // and restoring the file afterwards cannot restore them. The problem also carries the
        // read-only answer for a schema this build does not understand.
        let load = SavedViewsLoad(
            document: catalog,
            problem: snapshot.problem.map(Self.savedViewsProblem),
            // Only a problem's diagnostics travel: the document either decodes whole or not at
            // all, so a benign repair ("an over-pinned profile was trimmed") does not make the
            // catalog any less complete. A cleanup warning must not quietly disable pruning.
            diagnostics: snapshot.problem == nil ? [] : snapshot.diagnostics
        )
        return (load, snapshot.revision)
    }

    func load() -> SavedViewsLoad { snapshot().load }

    /// `ProfilesProblem` and `SavedViewsProblem` are deliberately the same two shapes, so a reader
    /// of the views seam answers exactly what the document said.
    private static func savedViewsProblem(_ problem: ProfilesProblem) -> SavedViewsProblem {
        switch problem {
        case .unreadable(let backupURL): return .unreadable(backupURL: backupURL)
        case .unsupportedVersion(let found): return .unsupportedVersion(found: found)
        }
    }

    @discardableResult
    func applyViews(_ views: [SavedViewDefinition], expectedRevision: UInt64) throws -> UInt64? {
        let violations = SavedViewsStore.violations(in: views)
        guard violations.isEmpty else { throw SavedViewsStoreError.invalidDraft(violations) }

        // Re-read for the write: the document we edit must be the one on disk now, or the CAS
        // below would replay stale state over someone else's edit.
        let snapshot = store.snapshot()
        guard snapshot.revision == expectedRevision else { throw SavedViewsStoreError.previewIsStale }

        // A named target is answered exactly: a draft opened for a profile that has since been
        // deleted is refused, never redirected into whichever profile happens to be active. A read
        // may fall back so the panel still opens; a write may not, or the pin would not hold.
        let namedID = profileID()
        let target: Profile?
        if let namedID {
            guard let found = snapshot.document.profiles.first(where: { $0.id == namedID }) else {
                throw SavedViewsStoreError.unknownView(namedID)
            }
            target = found
        } else {
            target = resolvedProfile(in: snapshot.document)
        }
        guard let target,
              let index = snapshot.document.profiles.firstIndex(where: { $0.id == target.id }) else {
            throw SavedViewsStoreError.unknownView(namedID ?? "")
        }

        var document = snapshot.document
        // A built-in keeps the identity fields it was stored with; only its presentation is the
        // user's to change. One the draft omits is restored rather than dropped.
        document.profiles[index].views = ViewsCatalogDraft.applying(
            views,
            to: document.profiles[index].views
        )

        do {
            let written = try store.applyProfiles(document, expectedRevision: snapshot.revision)
            return written.revision
        } catch let error as ProfilesStoreError {
            if case .revisionConflict = error { throw SavedViewsStoreError.previewIsStale }
            throw error
        }
    }
}
