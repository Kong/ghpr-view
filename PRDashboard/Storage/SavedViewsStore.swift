import Foundation

/// A definition that cannot be written back: the draft form checks the same rules
/// through `SavedViewsDraftValidator`, and this is the store's path for a whole draft.
enum SavedViewsDefinitionViolation: Error, Equatable, Sendable {
    case missingName
    case nameTooLong(Int)
    case invalidIdentifier(String)
    case duplicateIdentifier(String)
}

enum SavedViewsStoreError: Error, Equatable {
    /// The file was written by a newer build; every write entry refuses to touch it.
    case readOnly
    case invalidDraft([SavedViewsDefinitionViolation])
    case builtinNotDeletable(String)
    /// Reordering must name every view exactly once, otherwise the list would leak or
    /// duplicate entries.
    case reorderMismatch
    case unknownView(String)
    case previewIsStale
    case encodingFailed
    /// The file exists but cannot be read. Writing would replace the only copy of
    /// whatever it holds, so every write entry refuses until the user resolves it.
    case fileUnreadable
    /// The lock file could not be opened or locked. Settings can offer a retry; the
    /// underlying reason is kept for the log.
    case lockUnavailable(reason: String)
}

/// The single read-modify-write entry for `views.json`. Every mutating operation loads
/// the file under the lock, edits it and writes it back atomically, so two writers cannot
/// interleave and a preview computed earlier cannot silently overwrite newer edits.
final class SavedViewsStore {

    static let fileName = "views.json"

    let directory: URL
    private let fileManager: FileManager
    private let clock: () -> Date
    private var fileLockDescriptor: Int32?
    /// Shared across every store instance pointing at the same file, because two
    /// instances with their own locks would still race on the same bytes.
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

    static func defaultDirectory(fileManager: FileManager = .default) -> URL {
        let base = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fileManager.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support", isDirectory: true)
        let name: String
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil {
            name = "com.prdashboard-xctest-savedviews-\(ProcessInfo.processInfo.processIdentifier)"
        } else {
            name = "PRDashboard"
        }
        return base.appendingPathComponent(name, isDirectory: true)
    }

    var fileURL: URL { directory.appendingPathComponent(Self.fileName) }

    // MARK: - Reading

    private enum FileRead {
        case missing
        case failed(String)
        case data(Data)
    }

    /// One raw read, used by every entry point so a document and its revision always come
    /// from the same bytes.
    private func readLocked() -> FileRead {
        guard fileManager.fileExists(atPath: fileURL.path) else { return .missing }
        do {
            return .data(try Data(contentsOf: fileURL))
        } catch {
            return .failed(error.localizedDescription)
        }
    }

    private func revisionFor(_ read: FileRead) -> UInt64 {
        guard case .data(let data) = read else { return 0 }
        return FNV1a.hash(data)
    }

    /// Document and revision from a single read, with no side effects at all.
    func snapshot() -> (load: SavedViewsLoad, revision: UInt64) {
        lock.lock()
        defer { lock.unlock() }
        try? acquireFileLock(shared: true)
        defer { releaseFileLock() }
        let read = readLocked()
        return (buildLoad(from: read), revisionFor(read))
    }

    /// The revision of the current file, from one locked read.
    func revision() -> UInt64 {
        lock.lock()
        defer { lock.unlock() }
        try? acquireFileLock(shared: true)
        defer { releaseFileLock() }
        return revisionFor(readLocked())
    }

    /// Everything a caller needs to show the configuration, decoded from one read.
    ///
    /// Parse failures are reported, never repaired here: moving a file aside is a write and
    /// belongs to `load()`, which holds the exclusive lock for it.
    private func buildLoad(from read: FileRead) -> SavedViewsLoad {
        let builtins = SavedViewsDocument(views: BuiltinViews.normalized([]))
        switch read {
        case .missing:
            return SavedViewsLoad(document: builtins, problem: nil, diagnostics: [])
        case .failed(let reason):
            return SavedViewsLoad(
                document: builtins,
                problem: .unreadable(backupURL: nil),
                diagnostics: [SavedViewsDiagnostic("views.json could not be read: \(reason)")]
            )
        case .data(let data):
            do {
                let decoded = try SavedViewsDecoder.decode(data)
                if decoded.document.version > SavedViewsDocument.currentVersion {
                    return SavedViewsLoad(
                        document: builtins,
                        problem: .unsupportedVersion(found: decoded.document.version),
                        diagnostics: decoded.diagnostics + [
                            SavedViewsDiagnostic("The file uses version \(decoded.document.version) but this build supports \(SavedViewsDocument.currentVersion); running read-only.")
                        ]
                    )
                }
                return SavedViewsLoad(
                    document: SavedViewsDocument(
                        version: SavedViewsDocument.currentVersion,
                        badgePolicy: decoded.document.badgePolicy,
                        views: BuiltinViews.normalized(decoded.document.views)
                    ),
                    problem: nil,
                    diagnostics: decoded.diagnostics
                )
            } catch {
                return SavedViewsLoad(
                    document: builtins,
                    problem: .unreadable(backupURL: nil),
                    diagnostics: [SavedViewsDiagnostic("views.json could not be parsed; the built-in views were loaded and the file was left untouched.")]
                )
            }
        }
    }

    /// Parses, and only moves a file aside when it can take the exclusive lock and the
    /// bytes are still the broken ones it probed. This is the launch recovery path.
    func load() -> SavedViewsLoad {
        lock.lock()
        defer { lock.unlock() }

        let probe = readLocked()
        guard isUnparsable(probe) else { return buildLoad(from: probe) }

        // Without the exclusive lock nothing is moved: a read-only fallback keeps the only
        // copy intact and lets the next launch try again.
        do {
            try acquireFileLock(shared: false)
        } catch {
            // Nothing is moved, and the diagnostic says why: this one is fixed by
            // restarting, while a failed move needs the user to look at the file.
            var load = buildLoad(from: probe)
            load.diagnostics = [SavedViewsDiagnostic("views.json could not be parsed; it was left in place because the configuration lock is unavailable, so recovery was not attempted.")]
            return load
        }
        defer { releaseFileLock() }

        // Re-read under the lock: another writer may have replaced the broken bytes with a
        // good document while this call was waiting, and that one must never be moved.
        let confirmed = readLocked()
        guard isUnparsable(confirmed), case .data(let bytes) = confirmed else {
            return buildLoad(from: confirmed)
        }
        guard let backup = backupUnreadableFile(expected: bytes) else {
            return buildLoad(from: confirmed)
        }
        return SavedViewsLoad(
            document: SavedViewsDocument(views: BuiltinViews.normalized([])),
            problem: .unreadable(backupURL: backup),
            diagnostics: [SavedViewsDiagnostic("views.json could not be parsed; it was moved aside and the built-in views were loaded.")]
        )
    }

    /// A file that exists and has bytes, but cannot be decoded with the tolerant parser.
    private func isUnparsable(_ read: FileRead) -> Bool {
        guard case .data(let data) = read else { return false }
        return (try? SavedViewsDecoder.decode(data)) == nil
    }

    // MARK: - Read-modify-write

    /// The single write entry. Reads once, refuses to write over a file it could not fully
    /// understand, and skips the write when nothing changed.
    @discardableResult
    func mutate<T>(_ body: (inout SavedViewsDocument) throws -> T) throws -> T {
        try mutate(requiringRevision: nil, body)
    }

    /// Applies a whole draft in one transaction, so a failure leaves the file as it was.
    ///
    /// The draft supplies the order and every user-editable field; a built-in keeps the
    /// identity fields it was stored with, and one the draft omits is restored rather than
    /// dropped. `expectedRevision` comes from `snapshot()`, so a draft that went stale while
    /// the page was open throws `previewIsStale` instead of overwriting newer work.
    @discardableResult
    func applyViews(_ views: [SavedViewDefinition], expectedRevision: UInt64) throws -> UInt64? {
        let violations = Self.violations(in: views)
        guard violations.isEmpty else { throw SavedViewsStoreError.invalidDraft(violations) }
        try mutate(requiringRevision: expectedRevision) { document in
            let stored = Dictionary(document.views.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            let draftIDs = Set(views.map(\.id))
            var next: [SavedViewDefinition] = []
            for view in views {
                guard let existing = stored[view.id], existing.isBuiltin else {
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
            for existing in document.views where existing.isBuiltin && !draftIDs.contains(existing.id) {
                next.append(existing)
            }
            document.views = BuiltinViews.normalized(next)
        }
        // This store writes `views.json`, not the `profiles.json` the roster page edits: there is
        // no shared revision to hand over.
        return nil
    }

    /// The rules a whole draft has to satisfy before it is written. It mirrors the form
    /// validator, and adds the one check that one is not asked to do: two rows in the same
    /// draft cannot claim the same identifier.
    static func violations(in views: [SavedViewDefinition]) -> [SavedViewsDefinitionViolation] {
        var violations: [SavedViewsDefinitionViolation] = []
        var seen: Set<String> = []
        for view in views {
            let name = view.name.trimmingCharacters(in: .whitespacesAndNewlines)
            if name.isEmpty { violations.append(.missingName) }
            if name.count > SavedViewDefinition.nameLengthRange.upperBound {
                violations.append(.nameTooLong(name.count))
            }
            if view.id.range(of: SavedViewDefinition.idPattern, options: .regularExpression) == nil {
                violations.append(.invalidIdentifier(view.id))
            }
            if !seen.insert(view.id).inserted { violations.append(.duplicateIdentifier(view.id)) }
        }
        return violations
    }

    /// The same write transaction, optionally refusing to start when the bytes it read are
    /// not the ones the caller based its work on. The revision comes from the bytes this
    /// transaction already read, never from a second read.
    @discardableResult
    private func mutate<T>(
        requiringRevision expected: UInt64?,
        _ body: (inout SavedViewsDocument) throws -> T
    ) throws -> T {
        lock.lock()
        defer { lock.unlock() }
        try acquireFileLock(shared: false)
        defer { releaseFileLock() }

        let read = readLocked()
        let loaded = buildLoad(from: read)
        if loaded.isReadOnly { throw SavedViewsStoreError.readOnly }
        if case .unreadable = loaded.problem { throw SavedViewsStoreError.fileUnreadable }

        if let expected, revisionFor(read) != expected { throw SavedViewsStoreError.previewIsStale }

        var document = loaded.document
        let result = try body(&document)
        try writeLocked(document, replacing: read)
        return result
    }

    /// Moves the unreadable file aside so the next launch starts clean instead of
    /// re-failing on the same bytes and piling up identical backups. The expected bytes are
    /// checked again right before the move, so a document written by someone else in the
    /// meantime is never the one that gets moved.
    private func backupUnreadableFile(expected: Data) -> URL? {
        guard case .data(let current) = readLocked(), current == expected else { return nil }
        let stamp = ISO8601DateFormatter().string(from: clock())
            .replacingOccurrences(of: ":", with: "-")
        var backup = directory.appendingPathComponent("\(Self.fileName).invalid-\(stamp)")
        var suffix = 2
        while fileManager.fileExists(atPath: backup.path) {
            backup = directory.appendingPathComponent("\(Self.fileName).invalid-\(stamp)-\(suffix)")
            suffix += 1
        }
        do {
            try fileManager.moveItem(at: fileURL, to: backup)
            return backup
        } catch {
            return nil
        }
    }

    // MARK: - Team package preview

    /// Computes a package preview from one locked read, so the document and the revision
    /// it is based on can never come from different moments.
    func previewPackage(_ data: Data) throws -> TeamImportPreview {
        lock.lock()
        defer { lock.unlock() }
        try acquireFileLock(shared: true)
        defer { releaseFileLock() }
        let read = readLocked()
        let loaded = buildLoad(from: read)
        // A preview nobody could commit is not worth showing.
        if loaded.isReadOnly { throw SavedViewsStoreError.readOnly }
        if case .unreadable = loaded.problem { throw SavedViewsStoreError.fileUnreadable }
        return try TeamViewsPackage.preview(data, into: loaded.document, baseRevision: revisionFor(read))
    }

    /// Commits a preview only if the file has not changed since the preview was made.
    @discardableResult
    func commit(_ preview: TeamImportPreview) throws -> SavedViewsDocument {
        try mutate(requiringRevision: preview.baseRevision) { document in
            document = preview.document
            return document
        }
    }

    // MARK: - Individual mutations

    func upsert(_ view: SavedViewDefinition) throws {
        try mutate { document in
            if let index = document.views.firstIndex(where: { $0.id == view.id }) {
                var updated = view
                if document.views[index].isBuiltin,
                   let canonical = BuiltinViews.definitions.first(where: { $0.id == view.id }) {
                    // Built-ins keep identity, name, icon and query; pin, grouping,
                    // hidden flag and reminders follow the edit.
                    updated.kind = .builtin
                    updated.scope = .personal
                    updated.name = canonical.name
                    updated.icon = canonical.icon
                    updated.source = canonical.source
                }
                document.views[index] = updated
            } else {
                document.views.append(view)
            }
        }
    }

    func delete(id: String) throws {
        try mutate { document in
            guard let index = document.views.firstIndex(where: { $0.id == id }) else {
                throw SavedViewsStoreError.unknownView(id)
            }
            guard !document.views[index].isBuiltin else {
                throw SavedViewsStoreError.builtinNotDeletable(id)
            }
            document.views.remove(at: index)
        }
    }

    func reorder(ids: [String]) throws {
        try mutate { document in
            let current = Set(document.views.map(\.id))
            guard ids.count == current.count, Set(ids) == current else {
                throw SavedViewsStoreError.reorderMismatch
            }
            let byID = Dictionary(uniqueKeysWithValues: document.views.map { ($0.id, $0) })
            document.views = ids.compactMap { byID[$0] }
        }
    }

    func setPinned(id: String, _ pinned: Bool) throws {
        try mutate { document in
            guard let index = document.views.firstIndex(where: { $0.id == id }) else {
                throw SavedViewsStoreError.unknownView(id)
            }
            document.views[index].display.pinned = pinned
        }
    }

    func setHidden(id: String, _ hidden: Bool) throws {
        try mutate { document in
            guard let index = document.views.firstIndex(where: { $0.id == id }) else {
                throw SavedViewsStoreError.unknownView(id)
            }
            document.views[index].isHidden = hidden
        }
    }

    /// A detached view becomes a personal one, so later imports of the same package stop
    /// updating it.
    func detach(id: String) throws {
        try mutate { document in
            guard let index = document.views.firstIndex(where: { $0.id == id }) else {
                throw SavedViewsStoreError.unknownView(id)
            }
            document.views[index].scope = .personal
        }
    }

    func setBadgePolicy(_ policy: BadgePolicy?) throws {
        try mutate { document in
            document.badgePolicy = policy
        }
    }

    // MARK: - Cross-process lock

    /// Lock order, everywhere and in this order only: the in-process `NSLock` for this path
    /// first, then the `flock` on the lock file. `flock` applies per open file description,
    /// so two descriptors in one process would also block each other; that is why the
    /// `NSLock` is not optional and must never be taken after the file lock.
    private func acquireFileLock(shared: Bool) throws {
        do {
            try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        } catch {
            throw SavedViewsStoreError.lockUnavailable(reason: error.localizedDescription)
        }
        let lockURL = directory.appendingPathComponent(Self.fileName + ".lock")
        let descriptor = open(lockURL.path, O_CREAT | O_RDWR, 0o644)
        guard descriptor >= 0 else {
            throw SavedViewsStoreError.lockUnavailable(reason: String(cString: strerror(errno)))
        }
        guard flock(descriptor, shared ? LOCK_SH : LOCK_EX) == 0 else {
            let reason = String(cString: strerror(errno))
            close(descriptor)
            throw SavedViewsStoreError.lockUnavailable(reason: reason)
        }
        fileLockDescriptor = descriptor
    }

    private func releaseFileLock() {
        guard let descriptor = fileLockDescriptor else { return }
        flock(descriptor, LOCK_UN)
        close(descriptor)
        fileLockDescriptor = nil
    }

    // MARK: - Write

    private func writeLocked(_ document: SavedViewsDocument, replacing read: FileRead) throws {
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        let data: Data
        do {
            data = try SavedViewsCodec.encode(document)
        } catch {
            throw SavedViewsStoreError.encodingFailed
        }
        // Writing identical bytes would still move the revision, which would mark an
        // unrelated pending import preview as stale.
        if case .data(let existing) = read, existing == data { return }
        try data.write(to: fileURL, options: .atomic)
    }
}

enum FNV1a {
    static func hash(_ data: Data) -> UInt64 {
        var value: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in data {
            value ^= UInt64(byte)
            value = value &* 0x1000_0000_01b3
        }
        return value
    }
}

/// One lock per file path, shared by every store instance in this process.
final class LockRegistry {
    private let guardLock = NSLock()
    private var locks: [String: NSLock] = [:]

    func lock(for path: String) -> NSLock {
        guardLock.lock()
        defer { guardLock.unlock() }
        if let existing = locks[path] { return existing }
        let created = NSLock()
        locks[path] = created
        return created
    }
}
