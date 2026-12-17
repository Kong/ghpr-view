import Foundation

/// A parsed JSON value, kept only for fields this build does not model.
///
/// A newer build may add a key to `profiles.json`; rewriting the file must not delete it. Since
/// the store re-encodes the whole document, those keys are carried as values rather than dropped.
enum ProfileJSONValue: Equatable, Sendable {
    case null
    case bool(Bool)
    /// Whole numbers are kept whole. `NSNumber` also answers yes to `as? Bool` for JSON `0`, `1`
    /// and `1.0`, so the Boolean test below must be the Core Foundation one; and `doubleValue`
    /// silently rounds integers past 2^53, which is a change to a value this build promised to
    /// keep.
    case integer(Int64)
    case unsignedInteger(UInt64)
    case double(Double)
    /// A decimal literal with more significant digits than a `Double` can hold arrives as
    /// `NSDecimalNumber`; `doubleValue` would round it, so its own `Decimal` is carried instead.
    case decimal(Decimal)
    case string(String)
    case array([ProfileJSONValue])
    case object([String: ProfileJSONValue])

    init?(any value: Any) {
        switch value {
        case is NSNull: self = .null
        case let number as NSNumber where CFGetTypeID(number as CFTypeRef) == CFBooleanGetTypeID():
            self = .bool(number.boolValue)
        case let number as NSDecimalNumber:
            self = .decimal(number.decimalValue)
        case let number as NSNumber:
            switch String(cString: number.objCType) {
            case "q": self = .integer(number.int64Value)
            case "Q": self = .unsignedInteger(number.uint64Value)
            default: self = .double(number.doubleValue)
            }
        case let value as String: self = .string(value)
        case let value as [Any]:
            let converted = value.compactMap(ProfileJSONValue.init(any:))
            guard converted.count == value.count else { return nil }
            self = .array(converted)
        case let value as [String: Any]:
            var object: [String: ProfileJSONValue] = [:]
            for (key, element) in value {
                guard let converted = ProfileJSONValue(any: element) else { return nil }
                object[key] = converted
            }
            self = .object(object)
        default:
            return nil
        }
    }

    var anyValue: Any {
        switch self {
        case .null: return NSNull()
        case .bool(let value): return value
        case .integer(let value): return value
        case .unsignedInteger(let value): return value
        case .double(let value): return value
        case .decimal(let value): return value
        case .string(let value): return value
        case .array(let values): return values.map(\.anyValue)
        case .object(let values): return values.mapValues(\.anyValue)
        }
    }
}

/// Keys this build does not understand, remembered per container so a rewrite keeps them.
///
/// A container is named by its path in the document, with an array element written as
/// `key#id` when the elements carry an `id` (profiles, views) or `login` (members) and as
/// `key#index` otherwise. Keeping the path rather than a flat per-profile bag is what makes a
/// key nested inside `teamContext` survive as well as one sitting on the profile itself: the
/// depth of something a newer build added is not our business, keeping it is.
///
/// A profile that is deleted takes its own keys — at any depth — with it, because no path under
/// `profiles#<id>` is applied once that id is gone.
struct ProfileJSONExtras: Equatable, Sendable {
    var containers: [String: [String: ProfileJSONValue]] = [:]

    var isEmpty: Bool { containers.isEmpty }
}

private enum ProfilesRead {
    case missing
    case data(Data)
    case failed(String)
}

/// The single read-modify-write entry for `profiles.json`.
///
/// Everything a profile needs lives in this one file, so every write is a whole-document
/// compare-and-swap: read under an exclusive lock, refuse if the caller's revision is stale,
/// then replace the file atomically. Two writers cannot interleave, and a Settings draft
/// computed earlier cannot silently overwrite newer edits.
///
/// Three rules shape the implementation and are easy to get wrong:
///
/// * **The store owns both timestamps.** A caller that passes its own `updatedAt` is ignored.
///   Otherwise a draft that stamps `now` on every save makes "an unchanged save does not touch
///   the file" unreachable — the bytes always differ — and a unit test that builds a candidate
///   without touching the timestamp stays green while the rule is dead.
/// * **Migration never invents a time.** v1's `views.json` has no timestamps at all, so the only
///   honest source is that file's modification date; when it cannot be read the fields stay
///   `nil` rather than borrowing `now` or the epoch.
/// * **A no-op save writes nothing.** The comparison ignores the two timestamps, so "the values
///   are already right" means the same bytes, not "close enough".
final class ProfileStore {

    static let fileName = ProfilesDocument.fileName
    /// Exposed for the schema migration and for tests that must place a file next to it.
    static let legacyViewsFileName = SavedViewsStore.fileName
    /// Posted after **any** instance performs the first `profiles.json` write — the moment §2.6 picks
    /// for moving the shared UI state into its per-profile shape.
    ///
    /// A notification rather than a closure on one store: the first write can come from any of the
    /// app's instances (the profile editor builds its own), and a callback held by one of them would
    /// silently miss it.
    static let didMaterialiseNotification = Notification.Name("PRDashboard.ProfileStore.didMaterialiseProfilesFile")

    let directory: URL
    private let fileManager: FileManager
    private let clock: () -> Date
    private var fileLockDescriptor: Int32?
    /// Shared across every store instance pointing at the same file: two instances with their
    /// own in-process locks would still race on the same bytes.
    private static let lockRegistry = LockRegistry()
    private var lock: NSLock { Self.lockRegistry.lock(for: fileURL.path) }

    init(
        directory: URL = SavedViewsStore.defaultDirectory(),
        fileManager: FileManager = .default,
        clock: @escaping () -> Date = Date.init
    ) {
        self.directory = directory
        self.fileManager = fileManager
        self.clock = clock
    }

    var fileURL: URL { directory.appendingPathComponent(Self.fileName) }
    var legacyViewsURL: URL { directory.appendingPathComponent(Self.legacyViewsFileName) }

    // MARK: - Read

    /// Document, problems and revision from **one** locked read.
    ///
    /// `activeProfileID` and `revision` therefore come from the same bytes: there is no moment
    /// where a caller can pair one profile's id with another read's revision.
    func snapshot() -> ProfilesSnapshot {
        lock.lock()
        defer { lock.unlock() }
        do {
            try acquireFileLock(shared: true)
        } catch {
            // §2.5: an unavailable lock is reported, never ignored. The read still happens —
            // writes are atomic renames, so the bytes are whole — but every write entry will
            // refuse, and the caller learns why instead of silently racing a writer.
            return buildSnapshot(
                from: readLocked(),
                lockDiagnostic: "profiles.json could not be locked: \(error)"
            )
        }
        defer { releaseFileLock() }
        return buildSnapshot(from: readLocked())
    }

    /// The revision of the current file, from one locked read. Callers that need a document too
    /// must use `snapshot()`: reading twice can straddle a concurrent write.
    func revision() -> UInt64 {
        lock.lock()
        defer { lock.unlock() }
        try? acquireFileLock(shared: true)
        defer { releaseFileLock() }
        return revisionFor(readLocked())
    }

    private func readLocked() -> ProfilesRead {
        guard fileManager.fileExists(atPath: fileURL.path) else { return .missing }
        do {
            return .data(try Data(contentsOf: fileURL))
        } catch {
            return .failed(error.localizedDescription)
        }
    }

    private func revisionFor(_ read: ProfilesRead) -> UInt64 {
        guard case .data(let data) = read else { return 0 }
        return FNV1a.hash(data)
    }

    private func buildSnapshot(from read: ProfilesRead, lockDiagnostic: String? = nil) -> ProfilesSnapshot {
        var built = decodeSnapshot(from: read)
        if let lockDiagnostic {
            built.diagnostics.append(SavedViewsDiagnostic(lockDiagnostic))
        }
        return built
    }

    private func decodeSnapshot(from read: ProfilesRead) -> ProfilesSnapshot {
        switch read {
        case .missing:
            // No file yet: the profile list is whatever migration derives, but nothing is
            // written. Browsing must never create files (§2.6).
            let legacy = readLegacyUnlocked()
            let migrated = migrationCandidate(legacy: legacy)
            // A legacy `views.json` from a newer build is readable but not trustworthy: migrating it
            // would drop the fields this build cannot decode on the first save. Keep the person able
            // to look, but refuse every write so the original file survives for a compatible build.
            let unsupported = legacy.unsupportedVersion
            return ProfilesSnapshot(
                document: migrated.document,
                problem: unsupported.map { .unsupportedVersion(found: $0) },
                diagnostics: migrated.diagnostics,
                revision: 0,
                isReadOnly: unsupported != nil
            )

        case .failed(let reason):
            return ProfilesSnapshot(
                document: ProfilesDocument(),
                problem: .unreadable(backupURL: nil),
                diagnostics: [SavedViewsDiagnostic("profiles.json could not be read: \(reason)")],
                revision: 0,
                isReadOnly: true
            )

        case .data(let data):
            guard let decoded = try? ProfilesCodec.decode(data) else {
                return ProfilesSnapshot(
                    document: ProfilesDocument(),
                    problem: .unreadable(backupURL: nil),
                    diagnostics: [SavedViewsDiagnostic("profiles.json could not be decoded")],
                    revision: FNV1a.hash(data),
                    isReadOnly: true
                )
            }
            if decoded.schemaVersion > ProfilesDocument.currentVersion {
                // A newer build wrote this. Read what we understand, refuse every write: the
                // alternative is silently downgrading somebody's profiles.
                return ProfilesSnapshot(
                    document: decoded,
                    problem: .unsupportedVersion(found: decoded.schemaVersion),
                    diagnostics: [
                        SavedViewsDiagnostic(
                            "profiles.json was written by a newer build (schema \(decoded.schemaVersion))"
                        )
                    ],
                    revision: FNV1a.hash(data),
                    isReadOnly: true
                )
            }
            return ProfilesSnapshot(
                document: decoded,
                problem: nil,
                diagnostics: fixes(for: decoded),
                revision: FNV1a.hash(data),
                isReadOnly: false,
                extras: ProfilesCodec.extras(in: data)
            )
        }
    }

    /// Repairs that are safe to apply in memory but that must not be written unless the person
    /// changes something: an over-pinned profile is trimmed to three (the UI cannot show more),
    /// and a dangling `activeProfileID` falls back to the first profile.
    private func fixes(for document: ProfilesDocument) -> [SavedViewsDiagnostic] {
        var diagnostics: [SavedViewsDiagnostic] = []
        if document.resolvedActiveProfile?.id != document.activeProfileID, !document.profiles.isEmpty {
            diagnostics.append(
                SavedViewsDiagnostic("activeProfileID \"\(document.activeProfileID)\" does not exist; using the first profile")
            )
        }
        for profile in document.profiles where profile.pinnedViewCount > Profile.maxPinnedViews {
            diagnostics.append(
                SavedViewsDiagnostic(
                    "profile \"\(profile.id)\" has \(profile.pinnedViewCount) pinned views; only \(Profile.maxPinnedViews) are shown",
                    viewID: nil
                )
            )
        }
        return diagnostics
    }

    // MARK: - v1 migration

    /// The v1 state, read **without** taking the lock: `§2.5` makes migration a composite action
    /// (read `views.json` → write its backup → write `profiles.json`) held under one lock, so
    /// calling something that locks again here would deadlock against ourselves.
    private struct LegacyState {
        var exists = false
        var data: Data?
        var modifiedAt: Date?
        var document: SavedViewsDocument?
        /// Set when `views.json` declares a version this build does not understand. The document is
        /// then **not** adopted: migrating a partially understood file would materialise a profile
        /// missing fields this build cannot decode, and a later read would ignore the original.
        var unsupportedVersion: Int?
        var diagnostics: [SavedViewsDiagnostic] = []
    }

    private func readLegacyUnlocked() -> LegacyState {
        guard fileManager.fileExists(atPath: legacyViewsURL.path) else { return LegacyState() }

        var state = LegacyState(exists: true)
        state.data = try? Data(contentsOf: legacyViewsURL)
        state.modifiedAt = (try? fileManager.attributesOfItem(atPath: legacyViewsURL.path))?[.modificationDate] as? Date

        if let data = state.data {
            if let decoded = try? SavedViewsDecoder.decode(data) {
                if decoded.document.version > SavedViewsDocument.currentVersion {
                    // A newer build wrote this. The v1 reader (`SavedViewsStore.buildLoad`) refused
                    // to adopt it and ran read-only; migration must keep that guard, or the first
                    // save writes a `profiles.json` without the fields this build cannot decode and
                    // the original catalog is never read again.
                    state.unsupportedVersion = decoded.document.version
                    state.diagnostics = decoded.diagnostics + [
                        SavedViewsDiagnostic(
                            "views.json uses version \(decoded.document.version) but this build supports \(SavedViewsDocument.currentVersion); running read-only."
                        )
                    ]
                } else {
                    state.document = decoded.document
                    state.diagnostics = decoded.diagnostics
                }
            } else {
                state.diagnostics = [SavedViewsDiagnostic("views.json could not be decoded; built-in views are used")]
            }
        } else {
            state.diagnostics = [SavedViewsDiagnostic("views.json could not be read")]
        }
        return state
    }

    /// The profile list derived from v1, in memory only.
    ///
    /// Deterministic by construction: the timestamps come from the file's modification date, so
    /// migrating twice produces the same bytes. `Date()` here would break exactly the idempotency
    /// the contract promises.
    private func migrationCandidate(legacy: LegacyState) -> (document: ProfilesDocument, diagnostics: [SavedViewsDiagnostic]) {
        guard legacy.exists else {
            // First launch with neither file: the built-in views, and nothing written (§2.6).
            let profile = Profile(
                id: ProfilesDocument.defaultProfileID,
                name: ProfilesDocument.defaultProfileName,
                kind: .personal,
                views: BuiltinViews.normalized([])
            )
            return (ProfilesDocument(profiles: [profile]), [])
        }

        var diagnostics = legacy.diagnostics
        let stamp = legacy.modifiedAt
        if stamp == nil {
            // Not `now`, not the epoch: the moment is genuinely unknown, and both stand-ins
            // would look like facts later.
            diagnostics.append(
                SavedViewsDiagnostic("views.json modification date is unavailable; profile timestamps left empty")
            )
        }

        let profile = Profile(
            id: ProfilesDocument.defaultProfileID,
            name: ProfilesDocument.defaultProfileName,
            kind: .personal,
            // The v1 reader always normalized on the way in (`SavedViewsStore.buildLoad`), so a
            // legacy file that omits a built-in still showed every built-in. Copying the raw
            // decode here would make the upgrade drop them until some later save restored them;
            // `normalized` is a pure function of the file and the fixed definitions, so it keeps
            // migration deterministic.
            views: BuiltinViews.normalized(legacy.document?.views ?? []),
            badgePolicy: legacy.document?.badgePolicy,
            createdAt: stamp,
            updatedAt: stamp
        )
        return (ProfilesDocument(profiles: [profile]), diagnostics)
    }

    /// Copy v1 aside before the first `profiles.json` exists, so a downgrade still finds the file
    /// the person had. An existing backup is never overwritten: it is the only true pre-migration
    /// snapshot, and a second migration attempt must not replace it with an already-migrated copy.
    private func backupLegacyIfNeeded(_ legacy: LegacyState) throws {
        guard legacy.exists, let data = legacy.data else { return }
        let backupURL = directory.appendingPathComponent(Self.legacyViewsFileName + ".v1.bak")
        guard !fileManager.fileExists(atPath: backupURL.path) else { return }
        do {
            try data.write(to: backupURL, options: .atomic)
        } catch {
            throw ProfilesStoreError.encodingFailed
        }
    }

    // MARK: - Write

    /// Replace the whole document if the caller's revision is current.
    func applyProfiles(_ document: ProfilesDocument, expectedRevision: UInt64) throws -> ProfilesSnapshot {
        // A save is an explicit action: it materialises a pending migration.
        try mutate(expectedRevision: expectedRevision, materialiseWithoutChange: true) { _, _ in document }
    }

    /// Make `profileID` active. The only entry that changes `activeProfileID`.
    ///
    /// Order matters and has no exception: check the revision first, decide whether to write
    /// second. "The target is already active" is a result of passing the check, not a reason to
    /// skip it — otherwise a stale client's switch to the value it already has reports success,
    /// and the error surfaces at some later, unrelated write.
    func use(profileID: String, expectedRevision: UInt64) throws -> ProfilesSnapshot {
        try mutate(expectedRevision: expectedRevision, materialiseWithoutChange: false) { current, _ in
            guard current.profile(id: profileID) != nil else {
                throw ProfilesStoreError.unknownProfile(profileID)
            }
            var next = current
            next.activeProfileID = profileID
            return next
        }
    }

    /// Add a profile from a draft. The caller presents the revision it read — the same rule
    /// `applyProfiles` follows, for the same reason: without it, "create" could quietly overwrite
    /// a file that changed since the form was filled.
    func createProfile(_ draft: ProfileDraft, expectedRevision: UInt64) throws -> ProfilesSnapshot {
        try mutate(expectedRevision: expectedRevision, materialiseWithoutChange: true) { current, _ in
            // Inside the lock, so "this name is free" answers about the bytes being written.
            let violations = draft.creationViolations(against: current.profiles)
            guard violations.isEmpty else { throw ProfilesStoreError.invalidProfile(violations) }
            var next = current
            next.profiles.append(draft.makeProfile())
            return next
        }
    }

    func createProfile(
        _ configuration: ProfileCreationConfiguration,
        expectedRevision: UInt64
    ) throws -> ProfilesSnapshot {
        try mutate(expectedRevision: expectedRevision, materialiseWithoutChange: true) { current, _ in
            let draft = ProfileDraft(
                id: configuration.id,
                name: configuration.name,
                kind: configuration.kind,
                members: configuration.teamContext?.members.map(\.login) ?? [],
                views: configuration.views
            )
            let violations = draft.creationViolations(against: current.profiles)
            guard violations.isEmpty else { throw ProfilesStoreError.invalidProfile(violations) }
            var next = current
            next.profiles.append(configuration.makeProfile())
            return next
        }
    }

    /// Edit the fields a draft owns. Everything a draft does not carry — the identifier, the
    /// kind, the views, the roster, the badge policy — stays exactly as it is on disk, so editing
    /// a name cannot drop somebody's curated views.
    func updateProfile(
        id: String,
        draft: ProfileDraft,
        expectedRevision: UInt64
    ) throws -> ProfilesSnapshot {
        try mutate(expectedRevision: expectedRevision, materialiseWithoutChange: true) { current, _ in
            guard let index = current.profiles.firstIndex(where: { $0.id == id }) else {
                throw ProfilesStoreError.unknownProfile(id)
            }
            // The profile's own row is in this list: `editViolations` knows it is not a collision,
            // and only compares names when the draft actually changes one.
            let violations = draft.editViolations(
                against: current.profiles,
                current: current.profiles[index]
            )
            guard violations.isEmpty else { throw ProfilesStoreError.invalidProfile(violations) }
            var next = current
            var profile = next.profiles[index]
            profile.name = draft.name
            profile.icon = draft.icon
            profile.accent = draft.accent
            profile.notificationMode = draft.notificationMode
            next.profiles[index] = profile
            return next
        }
    }

    func updateProfile(_ draft: ProfileEditDraft) throws -> ProfilesSnapshot {
        try mutate(expectedRevision: draft.baseRevision, materialiseWithoutChange: true) { current, _ in
            try ProfileEditTransaction.document(applying: draft, to: current)
        }
    }

    /// Copy a saved profile into a new one, as one write.
    ///
    /// The copy carries everything the profile configures — views and pinned slots, badge policy,
    /// blocker rules, notification mode, inactive behaviour and the team context — but never the
    /// source's identifier or name: both stay valid and unique against the document being written.
    /// The active profile is not changed; choosing the copy belongs to the caller.
    @discardableResult
    func duplicateProfile(
        id: String,
        expectedRevision: UInt64
    ) throws -> (snapshot: ProfilesSnapshot, duplicatedID: String) {
        var duplicatedID = id
        let snapshot = try mutate(
            expectedRevision: expectedRevision,
            materialiseWithoutChange: true,
            extrasTransform: { extras, before, after in
                guard let copy = after.profiles.first(where: { before.profile(id: $0.id) == nil }) else {
                    return extras
                }
                return Self.copyProfileExtras(from: id, to: copy.id, in: extras)
            }
        ) { current, _ in
            guard let source = current.profile(id: id) else {
                throw ProfilesStoreError.unknownProfile(id)
            }
            let takenIDs = Set(current.profiles.map(\.id))
            let takenNames = Set(current.profiles.map(\.name))
            var copy = source
            copy.id = Self.uniqueDuplicateIdentifier(base: source.id, taken: takenIDs)
            let copyName = Self.fit(
                source.name,
                suffix: " copy",
                to: Profile.nameLengthRange.upperBound
            )
            copy.name = Self.uniqueName(base: copyName, taken: takenNames)
            // The copy is a new row: it must not inherit the source's creation or edit timestamps.
            copy.createdAt = nil
            copy.updatedAt = nil
            duplicatedID = copy.id
            var next = current
            next.profiles.append(copy)
            return next
        }
        return (snapshot, duplicatedID)
    }

    /// Remove a profile in one write.
    ///
    /// The default profile is permanent, and the caller's revision must be current. Deleting the
    /// active profile moves the active pointer to `personal-default` in the same write. A
    /// hand-edited older document may be missing that default; the transaction then adds it
    /// rather than leaving the pointer dangling or the document empty. Deleting an inactive
    /// profile leaves a healthy active pointer alone.
    @discardableResult
    func deleteProfile(id: String, expectedRevision: UInt64) throws -> ProfilesSnapshot {
        try mutate(expectedRevision: expectedRevision, materialiseWithoutChange: true) { current, _ in
            guard let index = current.profiles.firstIndex(where: { $0.id == id }) else {
                throw ProfilesStoreError.unknownProfile(id)
            }
            guard id != ProfilesDocument.defaultProfileID else {
                throw ProfilesStoreError.builtinNotDeletable(id)
            }
            var next = current
            next.profiles.remove(at: index)
            // Removing the active row — or finding the pointer already dangling — leaves the
            // document without a valid active profile; both land on the default in this same write.
            let activeExists = next.profile(id: next.activeProfileID) != nil
            if !activeExists {
                if next.profile(id: ProfilesDocument.defaultProfileID) == nil {
                    let takenNames = Set(next.profiles.map(\.name))
                    next.profiles.insert(Self.defaultProfile(takenNames: takenNames), at: 0)
                }
                next.activeProfileID = ProfilesDocument.defaultProfileID
            }
            return next
        }
    }

    /// The same default profile first-run migration derives: the built-in view set, no team
    /// context. Its name gains a suffix only if an older document already uses it.
    private static func defaultProfile(takenNames: Set<String>) -> Profile {
        Profile(
            id: ProfilesDocument.defaultProfileID,
            name: uniqueName(base: ProfilesDocument.defaultProfileName, taken: takenNames),
            kind: .personal,
            views: BuiltinViews.normalized([])
        )
    }

    private static func copyProfileExtras(
        from sourceID: String,
        to copiedID: String,
        in extras: ProfileJSONExtras
    ) -> ProfileJSONExtras {
        let sourcePrefix = "profiles/id#\(sourceID)"
        let copiedPrefix = "profiles/id#\(copiedID)"
        var copied = extras
        for (path, values) in extras.containers
        where path == sourcePrefix || path.hasPrefix(sourcePrefix + "/") {
            copied.containers[copiedPrefix + String(path.dropFirst(sourcePrefix.count))] = values
        }
        return copied
    }

    /// - Parameter materialiseWithoutChange: whether an explicit save may create the file even
    ///   though the derived document already has the requested content. A save may; a `use` of the
    ///   profile that is already active may not — §5.4 says that switch writes nothing, and a CLI
    ///   no-op silently creating `profiles.json` is exactly the surprise that rule forbids.
    private func mutate(
        expectedRevision: UInt64?,
        materialiseWithoutChange: Bool,
        extrasTransform: (ProfileJSONExtras, ProfilesDocument, ProfilesDocument) -> ProfileJSONExtras = { extras, _, _ in extras },
        _ body: (ProfilesDocument, ProfilesSnapshot) throws -> ProfilesDocument
    ) throws -> ProfilesSnapshot {
        try mutateReportingChange(
            expectedRevision: expectedRevision,
            materialiseWithoutChange: materialiseWithoutChange,
            dryRun: false,
            extrasTransform: extrasTransform,
            body
        ).snapshot
    }

    /// The body of every write, plus the one caller that must not write: `applyProfile --dry-run`.
    /// `dryRun` runs the lock, the revision check and the whole validation, then stops before the
    /// file is touched and reports whether the candidate differs from what is on disk. Running the
    /// same code is what makes a dry run answer about the write that would really happen.
    private func mutateReportingChange(
        expectedRevision: UInt64?,
        materialiseWithoutChange: Bool,
        dryRun: Bool,
        extrasTransform: (ProfileJSONExtras, ProfilesDocument, ProfilesDocument) -> ProfileJSONExtras = { extras, _, _ in extras },
        _ body: (ProfilesDocument, ProfilesSnapshot) throws -> ProfilesDocument
    ) throws -> (snapshot: ProfilesSnapshot, changed: Bool) {
        lock.lock()
        defer { lock.unlock() }
        try acquireFileLock(shared: false)
        defer { releaseFileLock() }

        let read = readLocked()
        let current = buildSnapshot(from: read)
        guard !current.isReadOnly else { throw ProfilesStoreError.readOnly }
        if case .failed = read { throw ProfilesStoreError.fileUnreadable }
        // Compare-and-swap happens before the candidate is even looked at: a stale caller must
        // not be able to influence the result, not even by having its document validated.
        // `nil` means "whatever is current": only import uses it, and only because import never
        // replaces anything — it appends a new profile. Everything that can overwrite data must
        // present the revision it read.
        if let expectedRevision, current.revision != expectedRevision {
            throw ProfilesStoreError.revisionConflict(expected: expectedRevision, actual: current.revision)
        }

        let base = current.document
        var next = try validated(try body(base, current))
        let contentChanged = !contentEqual(next, base)
        if dryRun { return (current, contentChanged) }

        // Store-owned timestamps. `createdAt` is preserved for anything already on disk and only
        // minted for a profile that did not exist; `updatedAt` moves only when the *content*
        // changes, which is what makes "an unchanged save does not touch the file" reachable.
        let now = clock()
        for index in next.profiles.indices {
            let id = next.profiles[index].id
            if let before = base.profile(id: id) {
                next.profiles[index].createdAt = before.createdAt
                if !contentEqual(next.profiles[index], before) {
                    next.profiles[index].updatedAt = now
                } else {
                    next.profiles[index].updatedAt = before.updatedAt
                }
            } else {
                next.profiles[index].createdAt = next.profiles[index].createdAt ?? now
                next.profiles[index].updatedAt = now
            }
        }

        // Nothing moved — not the profiles, not the active id — so the file is not touched.
        //
        // Except when there is no file yet: "unchanged" compares against what is on disk, and a
        // pending migration has only ever existed in memory. Returning early there would report a
        // successful save that creates nothing, and the next snapshot would migrate again.
        let fileExists: Bool
        if case .missing = read { fileExists = false } else { fileExists = true }

        if contentEqual(next, base) {
            // The values are already right. What that means depends on who asked:
            // an explicit save may still need to create the file (first migration), a `use` of the
            // already-active profile must not.
            guard !fileExists, materialiseWithoutChange else { return (current, false) }
        }

        if !fileExists {
            try backupLegacyIfNeeded(readLegacyUnlocked())
        }
        let extras = extrasTransform(current.extras, base, next)
        let written = try write(next, replacing: read, extras: extras)
        if !fileExists { NotificationCenter.default.post(name: Self.didMaterialiseNotification, object: nil) }
        return (written, true)
    }

    private func write(
        _ document: ProfilesDocument,
        replacing read: ProfilesRead,
        extras: ProfileJSONExtras = ProfileJSONExtras()
    ) throws -> ProfilesSnapshot {
        let data: Data
        do {
            data = try ProfilesCodec.encode(document, preserving: extras)
        } catch {
            throw ProfilesStoreError.encodingFailed
        }
        if case .data(let existing) = read, existing == data { return buildSnapshot(from: read) }
        do {
            try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
            try data.write(to: fileURL, options: .atomic)
        } catch {
            throw ProfilesStoreError.encodingFailed
        }
        return buildSnapshot(from: .data(data))
    }

    /// Content equality, ignoring the two store-owned timestamps. Two profiles that differ only
    /// in when they were last touched are the same profile.
    private func contentEqual(_ lhs: Profile, _ rhs: Profile) -> Bool {
        var left = lhs
        var right = rhs
        left.createdAt = nil
        left.updatedAt = nil
        right.createdAt = nil
        right.updatedAt = nil
        return left == right
    }

    private func contentEqual(_ lhs: ProfilesDocument, _ rhs: ProfilesDocument) -> Bool {
        guard lhs.activeProfileID == rhs.activeProfileID,
              lhs.schemaVersion == rhs.schemaVersion,
              lhs.profiles.count == rhs.profiles.count
        else { return false }
        return zip(lhs.profiles, rhs.profiles).allSatisfy { contentEqual($0, $1) }
    }

    // MARK: - Validation

    private func validated(_ document: ProfilesDocument) throws -> ProfilesDocument {
        var violations: [ProfileViolation] = []
        var seen = Set<String>()

        for profile in document.profiles {
            if !profile.isValidIdentifier {
                violations.append(.invalidIdentifier(profile.id))
            }
            if !profile.isValidName {
                violations.append(.invalidName(profile.id))
            }
            if !seen.insert(profile.id).inserted {
                violations.append(.duplicateIdentifier(profile.id))
            }
            if profile.pinnedViewCount > Profile.maxPinnedViews {
                violations.append(.tooManyPinnedViews(profile.id, count: profile.pinnedViewCount))
            }
            switch profile.kind {
            case .personal:
                if profile.teamContext != nil {
                    violations.append(.personalProfileHasTeamContext(profile.id))
                }
            case .team:
                guard let team = profile.teamContext else {
                    violations.append(.teamProfileMissingContext(profile.id))
                    continue
                }
                // A sync-provided roster may legitimately leave the hand-written list empty
                // (errata E9); only a manual roster has to name somebody.
                if team.memberSource == .manual && team.members.isEmpty {
                    violations.append(.manualRosterIsEmpty(profile.id))
                }
                if team.members.count > TeamLimits.maxMembers {
                    violations.append(.tooManyMembers(profile.id, count: team.members.count))
                }
                if Set(team.members.map { $0.login.lowercased() }).count != team.members.count {
                    violations.append(.duplicateMember(profile.id))
                }
            }
        }

        if document.profiles.isEmpty {
            violations.append(.noProfiles)
        }
        if !document.profiles.isEmpty, document.profile(id: document.activeProfileID) == nil {
            violations.append(.unknownActiveProfile(document.activeProfileID))
        }
        guard violations.isEmpty else {
            throw ProfilesStoreError.invalidProfile(violations)
        }
        return document
    }

    // MARK: - Export / import (§2.7)

    /// A profile as it travels between people: everything except when it was created or touched.
    /// Those two belong to whoever imports it, so shipping them would either be ignored (and
    /// mislead) or be adopted (and lie about the new machine's history).
    struct Package: Equatable, Codable, Sendable {
        static let currentVersion = 2

        var schemaVersion: Int
        var exportedAt: Date
        /// Display and audit only; it never decides a conflict.
        var sourceProfileID: String
        var profile: Payload

        struct Payload: Equatable, Codable, Sendable {
            var id: String
            var name: String
            var kind: ProfileKind
            var icon: String?
            var accent: String?
            var views: [SavedViewDefinition]
            var badgePolicy: BadgePolicy?
            var defaultBlockerRules: BlockerRules
            var notificationMode: NotificationMode
            var inactiveBehavior: InactiveBehavior
            var teamContext: TeamContext?

            init(_ profile: Profile) {
                id = profile.id
                name = profile.name
                kind = profile.kind
                icon = profile.icon
                accent = profile.accent
                views = profile.views
                badgePolicy = profile.badgePolicy
                defaultBlockerRules = profile.defaultBlockerRules
                notificationMode = profile.notificationMode
                inactiveBehavior = profile.inactiveBehavior
                teamContext = profile.teamContext
            }

            var asProfile: Profile {
                Profile(
                    id: id,
                    name: name,
                    kind: kind,
                    icon: icon,
                    accent: accent,
                    views: views,
                    badgePolicy: badgePolicy,
                    defaultBlockerRules: defaultBlockerRules,
                    notificationMode: notificationMode,
                    inactiveBehavior: inactiveBehavior,
                    teamContext: teamContext
                )
            }
        }
    }

    func exportPackage(profileID: String) throws -> Data {
        let snapshot = self.snapshot()
        guard let profile = snapshot.document.profile(id: profileID) else {
            throw ProfilesStoreError.unknownProfile(profileID)
        }
        let package = Package(
            schemaVersion: Package.currentVersion,
            exportedAt: clock(),
            sourceProfileID: profile.id,
            profile: Package.Payload(profile)
        )
        do {
            return try ProfilesCodec.encode(package)
        } catch {
            throw ProfilesStoreError.encodingFailed
        }
    }

    /// Import a package as a **new** profile, never over an existing one.
    ///
    /// This deliberately differs from view-level import, which may overwrite: a profile is a whole
    /// personal context, so replacing one would delete the recipient's views, badge policy and team
    /// roster in a single click. A collision therefore gets a new id rather than the old profile's
    /// grave.
    @discardableResult
    func importProfile(
        _ data: Data,
        expectedRevision: UInt64? = nil
    ) throws -> (snapshot: ProfilesSnapshot, importedID: String, replacedRevision: UInt64) {
        let package: Package
        do {
            package = try ProfilesCodec.decode(package: data)
        } catch {
            throw ProfilesStoreError.importRejected([.unreadablePackage])
        }

        // A package written by a newer build may carry fields this build drops on decode, so
        // importing it would silently downgrade the sender's profile. Refuse before touching the
        // document — the same rule profiles.json applies to its own schemaVersion.
        guard package.schemaVersion <= Package.currentVersion else {
            throw ProfilesStoreError.importRejected([.unsupportedPackageVersion(found: package.schemaVersion)])
        }

        var imported = package.profile.asProfile
        // Never into the personal defaults: a team package must not replace somebody's own setup.
        guard imported.id != ProfilesDocument.defaultProfileID else {
            throw ProfilesStoreError.importRejected([.cannotImportOverDefaultProfile])
        }
        // "Reminders off by default": no notification and no badge contribution until asked.
        imported.notificationMode = .focusMute
        if var policy = imported.badgePolicy {
            policy.includeViewIds = []
            imported.badgePolicy = policy
        } else {
            imported.badgePolicy = BadgePolicy(includeViewIds: [], countMode: .default)
        }

        var replacedRevision: UInt64 = 0
        let snapshot: ProfilesSnapshot
        do {
            snapshot = try mutate(expectedRevision: expectedRevision, materialiseWithoutChange: true) { document, current in
                // The revision this import is about to replace, read under the same lock as the
                // write. A Settings window uses it to tell its other page "this was this window's
                // write", instead of letting that page call the move an outside edit.
                replacedRevision = current.revision
                let takenIDs = Set(document.profiles.map(\.id))
                let takenNames = Set(document.profiles.map(\.name))
                var candidate = imported
                // Both collisions are decided independently: a package whose id is free but whose
                // name is taken still needs a name that reads differently, or the list shows two
                // identical names and the person cannot tell which is theirs.
                candidate.id = Self.uniqueIdentifier(base: imported.id, taken: takenIDs)
                candidate.name = Self.uniqueName(base: imported.name, taken: takenNames)
                var next = document
                next.profiles.append(candidate)
                // Activating someone else's setup unasked is a surprise; §2.7 keeps imports inactive.
                return next
            }
        } catch ProfilesStoreError.invalidProfile(let violations) {
            // Import either lands whole or not at all: a half-imported package is worse than none.
            throw ProfilesStoreError.importRejected(violations)
        }
        let importedID = snapshot.document.profiles.last?.id ?? imported.id
        return (snapshot, importedID, replacedRevision)
    }

    // MARK: - Apply (§2.7 package shape, used as an edit)

    /// Replace an existing profile's configuration from an exported package, under the same lock
    /// and compare-and-swap as every other write.
    ///
    /// The package is the editable form of `exportPackage`: name, icon, accent, views, badge
    /// policy, blocker rules, notification mode, inactive behaviour and team context all move
    /// together. What identifies the profile does not: the target is the id the caller named, its
    /// kind must still be the one it was created with, its timestamps stay store-owned, and
    /// `activeProfileID` is never touched. A package built for another profile is refused rather
    /// than applied to this one: its name and contents describe that profile, not this one.
    ///
    /// `dryRun` runs the same lock, revision check and validation and stops before writing.
    /// Returns the snapshot that resulted (the untouched current one for a dry run) and whether
    /// the candidate differs from the document that was read. A write that changes nothing does
    /// not touch the file.
    @discardableResult
    func applyProfile(
        _ data: Data,
        id: String,
        expectedRevision: UInt64,
        dryRun: Bool = false
    ) throws -> (snapshot: ProfilesSnapshot, changed: Bool) {
        let package: Package
        do {
            package = try ProfilesCodec.decode(package: data)
        } catch {
            throw ProfilesStoreError.importRejected([.unreadablePackage])
        }
        guard package.schemaVersion <= Package.currentVersion else {
            throw ProfilesStoreError.importRejected(
                [.unsupportedPackageVersion(found: package.schemaVersion)]
            )
        }
        guard package.profile.id == id else {
            throw ProfilesStoreError.importRejected(
                [.identityMismatch(target: id, package: package.profile.id)]
            )
        }
        let payload = package.profile
        return try mutateReportingChange(
            expectedRevision: expectedRevision,
            materialiseWithoutChange: false,
            dryRun: dryRun
        ) { current, _ in
            guard let index = current.profiles.firstIndex(where: { $0.id == id }) else {
                throw ProfilesStoreError.unknownProfile(id)
            }
            let existing = current.profiles[index]
            // `kind` decides what the profile *is* (personal vs team); switching it would turn a
            // personal setup into a team one in place. Changing kind is create + delete.
            guard payload.kind == existing.kind else {
                throw ProfilesStoreError.invalidProfile(
                    [.kindIsIdentity(id: id, current: existing.kind, package: payload.kind)]
                )
            }
            // Same rule an edit follows: a name the caller did not change is never re-judged
            // (older files may share one), but a new name cannot collide with another profile.
            if payload.name != existing.name,
               current.profiles.contains(where: { $0.id != id && $0.name == payload.name }) {
                throw ProfilesStoreError.invalidProfile([.duplicateName(payload.name)])
            }
            var next = current
            var updated = existing
            updated.name = payload.name
            updated.icon = payload.icon
            updated.accent = payload.accent
            updated.views = payload.views
            updated.badgePolicy = payload.badgePolicy
            updated.defaultBlockerRules = payload.defaultBlockerRules
            updated.notificationMode = payload.notificationMode
            updated.inactiveBehavior = payload.inactiveBehavior
            updated.teamContext = payload.teamContext
            next.profiles[index] = updated
            return next
        }
    }

    private static func uniqueDuplicateIdentifier(base: String, taken: Set<String>) -> String {
        var index = 1
        var suffix = "-copy"
        var candidate = fit(base, suffix: suffix, to: Profile.maxIdentifierLength)
        while taken.contains(candidate) {
            index += 1
            suffix = "-copy-\(index)"
            candidate = fit(base, suffix: suffix, to: Profile.maxIdentifierLength)
        }
        return candidate
    }

    private static func uniqueIdentifier(base: String, taken: Set<String>) -> String {
        guard taken.contains(base) else { return base }
        var index = 2
        var suffix = "-imported"
        var candidate = fit(base, suffix: suffix, to: Profile.maxIdentifierLength)
        while taken.contains(candidate) {
            index += 1
            suffix = "-imported-\(index)"
            candidate = fit(base, suffix: suffix, to: Profile.maxIdentifierLength)
        }
        return candidate
    }

    private static func uniqueName(base: String, taken: Set<String>) -> String {
        guard taken.contains(base) else { return base }
        var index = 2
        var suffix = " (\(index))"
        var candidate = fit(base, suffix: suffix, to: Profile.nameLengthRange.upperBound)
        while taken.contains(candidate) {
            index += 1
            suffix = " (\(index))"
            candidate = fit(base, suffix: suffix, to: Profile.nameLengthRange.upperBound)
        }
        return candidate
    }

    /// `base` shortened just enough that `suffix` fits within `limit`, so a collision-generated id or
    /// name stays valid. Keeping at least one character of `base` preserves a leading `[a-z0-9]` for
    /// an id; trailing whitespace is dropped so a name does not end up with a double space before its
    /// suffix.
    private static func fit(_ base: String, suffix: String, to limit: Int) -> String {
        let room = max(1, limit - suffix.count)
        let head = String(base.prefix(room))
        let trimmed = head.replacingOccurrences(of: "\\s+$", with: "", options: .regularExpression)
        return (trimmed.isEmpty ? String(head.prefix(1)) : trimmed) + suffix
    }

    // MARK: - File lock

    private func acquireFileLock(shared: Bool) throws {
        do {
            try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        } catch {
            throw ProfilesStoreError.lockUnavailable(reason: error.localizedDescription)
        }
        // §2.5: the lock file name is not ours to change. Renaming it would give an old app
        // instance and a new one separate locks on the same bytes.
        let lockURL = directory.appendingPathComponent(Self.legacyViewsFileName + ".lock")
        let descriptor = open(lockURL.path, O_CREAT | O_RDWR, 0o644)
        guard descriptor >= 0 else {
            throw ProfilesStoreError.lockUnavailable(reason: String(cString: strerror(errno)))
        }
        guard flock(descriptor, shared ? LOCK_SH : LOCK_EX) == 0 else {
            let reason = String(cString: strerror(errno))
            close(descriptor)
            throw ProfilesStoreError.lockUnavailable(reason: reason)
        }
        fileLockDescriptor = descriptor
    }

    private func releaseFileLock() {
        guard let descriptor = fileLockDescriptor else { return }
        flock(descriptor, LOCK_UN)
        close(descriptor)
        fileLockDescriptor = nil
    }
}

enum TeamLimits {
    /// Beyond this the planner degrades per-PR evaluation instead of exploding the window.
    static let maxMembers = 25
}

enum ProfileViolation: Equatable, Sendable {
    case noProfiles
    case invalidIdentifier(String)
    case invalidName(String)
    case duplicateIdentifier(String)
    case duplicateName(String)
    case tooManyPinnedViews(String, count: Int)
    case personalProfileHasTeamContext(String)
    case teamProfileMissingContext(String)
    case manualRosterIsEmpty(String)
    case tooManyMembers(String, count: Int)
    case duplicateMember(String)
    case unknownActiveProfile(String)
    case unreadablePackage
    case unsupportedPackageVersion(found: Int)
    case cannotImportOverDefaultProfile
    /// `apply` named a target and handed it a package that was built for a different profile.
    case identityMismatch(target: String, package: String)
    /// `apply` cannot turn a personal profile into a team one (or back) in place.
    case kindIsIdentity(id: String, current: ProfileKind, package: ProfileKind)
}

enum ProfilesStoreError: Error, Equatable {
    case readOnly
    case fileUnreadable
    case lockUnavailable(reason: String)
    case encodingFailed
    case unknownProfile(String)
    case builtinNotDeletable(String)
    /// The caller's revision is stale: they must re-read before writing.
    case revisionConflict(expected: UInt64, actual: UInt64)
    case invalidProfile([ProfileViolation])
    case importRejected([ProfileViolation])
}

struct ProfilesSnapshot: Equatable, Sendable {
    var document: ProfilesDocument
    var problem: ProfilesProblem?
    var diagnostics: [SavedViewsDiagnostic]
    /// FNV-1a of the bytes this document came from; `0` when the file does not exist yet.
    var revision: UInt64
    var isReadOnly: Bool
    /// Fields written by a newer build. Carried, never interpreted, and written back on save.
    var extras: ProfileJSONExtras = ProfileJSONExtras()

    var activeProfileID: String { document.activeProfileID }
}

enum ProfilesCodec {
    static func encoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }

    static func decoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }

    static func encode(_ document: ProfilesDocument) throws -> Data {
        try encoder().encode(document)
    }

    /// Encode, then write back any key this build does not model.
    ///
    /// The plain encoder is used when there is nothing to preserve, so a file without unknown
    /// fields keeps byte-for-byte the shape it has always had; the JSON-object round trip only
    /// pays when a newer build actually left something behind.
    static func encode(_ document: ProfilesDocument, preserving extras: ProfileJSONExtras) throws -> Data {
        let plain = try encode(document)
        guard !extras.isEmpty else { return plain }
        guard var object = try JSONSerialization.jsonObject(with: plain) as? [String: Any] else {
            throw ProfilesStoreError.encodingFailed
        }
        object = Self.restore(extras, into: object)
        return try JSONSerialization.data(
            withJSONObject: object,
            options: [.prettyPrinted, .sortedKeys]
        )
    }

    static func decode(_ data: Data) throws -> ProfilesDocument {
        try decoder().decode(ProfilesDocument.self, from: data)
    }
    /// Unknown keys, by container.
    ///
    /// The reference is this build's own encoding of what it just decoded, not a list of key
    /// names: anything the encoder does not produce is by definition something this build does
    /// not understand, at whatever depth it sits. That keeps a nested key from being dropped just
    /// because nobody maintained a list of known nested keys.
    ///
    /// Best effort: a file whose bytes do not re-encode to objects simply yields no extras, which
    /// is no worse than the decode that already failed.
    static func extras(in data: Data) -> ProfileJSONExtras {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let decoded = try? decode(data),
              let reference = try? JSONSerialization.jsonObject(with: encode(decoded)) as? [String: Any]
        else { return ProfileJSONExtras() }

        var boxes: [String: [String: ProfileJSONValue]] = [:]
        walk(unknown: root, against: reference, path: [], perform: { path, unknown in
            guard !unknown.isEmpty else { return }
            var converted: [String: ProfileJSONValue] = [:]
            for (key, value) in unknown {
                guard let value = ProfileJSONValue(any: value) else { return }
                converted[key] = value
            }
            boxes[path.joined(separator: "/")] = converted
        })
        return ProfileJSONExtras(containers: boxes)
    }

    /// The one traversal both directions use, so capture and restore cannot disagree about where
    /// a container is: they name it the same way and visit the same ones.
    ///
    /// `perform` receives the path and the keys `source` has that `reference` does not.
    private static func walk(
        unknown source: Any,
        against reference: Any,
        path: [String],
        perform: ([String], [String: Any]) -> Void
    ) {
        if let sourceObject = source as? [String: Any], let referenceObject = reference as? [String: Any] {
            var unknown: [String: Any] = [:]
            for (key, value) in sourceObject where referenceObject[key] == nil {
                unknown[key] = value
            }
            perform(path, unknown)
            for (key, referenceValue) in referenceObject {
                guard let sourceValue = sourceObject[key] else { continue }
                walk(unknown: sourceValue, against: referenceValue, path: path + [key], perform: perform)
            }
            return
        }
        guard let sourceArray = source as? [Any], let referenceArray = reference as? [Any] else { return }
        // Elements are paired by identity when they carry one, so an inserted or reordered
        // element does not attach one element's unknown keys to another.
        if let identity = arrayIdentity(of: referenceArray) {
            let sourceByID = Dictionary(sourceArray.compactMap { element -> (String, Any)? in
                guard let object = element as? [String: Any], let id = object[identity] as? String else { return nil }
                return (id, element)
            }, uniquingKeysWith: { first, _ in first })
            for element in referenceArray {
                guard let object = element as? [String: Any], let id = object[identity] as? String,
                      let counterpart = sourceByID[id] else { continue }
                walk(unknown: counterpart, against: element, path: path + ["\(identity)#\(id)"], perform: perform)
            }
            return
        }
        for index in referenceArray.indices where index < sourceArray.count {
            walk(
                unknown: sourceArray[index],
                against: referenceArray[index],
                path: path + ["#\(index)"],
                perform: perform
            )
        }
    }

    private static func arrayIdentity(of array: [Any]) -> String? {
        guard let first = array.first as? [String: Any] else { return nil }
        if first["id"] != nil { return "id" }
        if first["login"] != nil { return "login" }
        return nil
    }

    /// Put the remembered containers back. Same traversal on the way out, so a path captured
    /// there is found here; nothing is overwritten, because a key this build did produce is this
    /// build's answer and the newer build's leftover only fills what is missing.
    static func restore(_ extras: ProfileJSONExtras, into object: [String: Any]) -> [String: Any] {
        func visit(_ node: Any, path: [String]) -> Any {
            if var dictionary = node as? [String: Any] {
                if let unknown = extras.containers[path.joined(separator: "/")] {
                    for (key, value) in unknown where dictionary[key] == nil {
                        dictionary[key] = value.anyValue
                    }
                }
                for (key, value) in dictionary {
                    dictionary[key] = visit(value, path: path + [key])
                }
                return dictionary
            }
            if let array = node as? [Any] {
                let identity = arrayIdentity(of: array)
                return array.enumerated().map { index, element -> Any in
                    if let identity,
                       let object = element as? [String: Any],
                       let id = object[identity] as? String {
                        return visit(element, path: path + ["\(identity)#\(id)"])
                    }
                    return visit(element, path: path + ["#\(index)"])
                }
            }
            return node
        }
        return visit(object, path: []) as? [String: Any] ?? object
    }


    static func encode(_ package: ProfileStore.Package) throws -> Data {
        try encoder().encode(package)
    }

    static func decode(package data: Data) throws -> ProfileStore.Package {
        try decoder().decode(ProfileStore.Package.self, from: data)
    }
}
