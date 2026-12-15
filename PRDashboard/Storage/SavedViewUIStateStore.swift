import Foundation

// MARK: - Saved Views E · persistence for the shared UI state
//
// The file sits next to `views.json` and follows the same rules as `SavedViewsStore`, because the
// two are read by the same app and one of them silently discarding what the other wrote would be
// indistinguishable from a bug in the user's eyes:
//
// * **Atomic write.** A crash mid-write leaves the previous file, never half of the new one.
// * **A file this build cannot read is not overwritten.** It may be the only copy of state a newer
//   build understands; the app keeps working with defaults and reports the problem instead.
// * **A newer `version` is read-only.** Writing would replace fields this build does not model.
//
// The document is small and written on explicit user actions, so there is no debounce and no timer:
// a write happens when something changed and the change was committed.

enum SavedViewUIStateStoreOutcome: Equatable, Sendable {
    /// No file yet: the app starts from defaults.
    case missing
    case loaded(SavedViewUIState)
    /// The file exists but cannot be decoded. `reason` is for the log, not for the user.
    case unreadable(String)
    /// Written by a newer build. Every write refuses until the file is replaced by that build.
    case newerVersion(Int)
}

enum SavedViewUIStateStoreError: Error, Equatable {
    case readOnlyNewerVersion(Int)
    case unreadableExistingFile
    case encodingFailed
}

final class SavedViewUIStateStore {

    static let fileName = "saved-view-ui-state.json"

    let directory: URL
    private let fileManager: FileManager
    private let writer: (Data, URL) throws -> Void
    private let reader: (URL) throws -> Data

    init(
        directory: URL = SavedViewsStore.defaultDirectory(),
        fileManager: FileManager = .default,
        writer: ((Data, URL) throws -> Void)? = nil,
        reader: ((URL) throws -> Data)? = nil
    ) {
        self.directory = directory
        self.fileManager = fileManager
        self.writer = writer ?? { data, url in try data.write(to: url, options: .atomic) }
        self.reader = reader ?? { url in try Data(contentsOf: url) }
    }

    var fileURL: URL { directory.appendingPathComponent(Self.fileName) }

    private static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }()

    private static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }()

    /// Reads the file. Never throws: a broken file is an outcome the caller reports, not an error
    /// that stops the app from opening.
    ///
    /// "There is no file" and "there is a file I cannot read" are different answers, and only the
    /// first one may be replaced. A file that exists but fails to read is reported as unreadable,
    /// which `save` then refuses to overwrite: it may be the only copy of state a newer build
    /// understands, and a transient read error must not become a deletion.
    ///
    /// The read itself gives the answer. Asking the file system first would add a window for the
    /// file to change underneath us, and `fileExists` reports false when it cannot tell — which
    /// would turn "I could not check" into "there is nothing", the exact substitution this rule
    /// exists to prevent. Only an error that *means* the file is absent is treated as absence.
    func load() -> SavedViewUIStateStoreOutcome {
        do {
            let data = try reader(fileURL)
            // Read the version first: a document from a newer build may still decode, and writing it
            // back would drop whatever that build added.
            if let version = try? Self.decoder.decode(SavedViewUIStateVersionProbe.self, from: data).version,
               version > SavedViewUIState.currentVersion {
                return .newerVersion(version)
            }
            return .loaded(try Self.decoder.decode(SavedViewUIState.self, from: data))
        } catch {
            if Self.isFileNotFound(error) { return .missing }
            return .unreadable(String(describing: error))
        }
    }

    /// Whether an error says the file is absent, as opposed to any other reason the read failed.
    private static func isFileNotFound(_ error: Error) -> Bool {
        let nsError = error as NSError
        if nsError.domain == NSCocoaErrorDomain,
           nsError.code == NSFileReadNoSuchFileError || nsError.code == NSFileNoSuchFileError {
            return true
        }
        if nsError.domain == NSPOSIXErrorDomain, nsError.code == ENOENT {
            return true
        }
        // `Data(contentsOf:)` may wrap the real error; the wrapped one decides.
        if let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? NSError {
            return isFileNotFound(underlying)
        }
        return false
    }

    /// Writes the document, refusing to replace one this build must not touch.
    ///
    /// The refusal is re-checked here rather than trusting an earlier `load()`: another build may
    /// have written the file in between, and silently overwriting it is exactly the damage the rule
    /// exists to prevent.
    func save(_ state: SavedViewUIState) throws {
        switch load() {
        case .newerVersion(let version):
            throw SavedViewUIStateStoreError.readOnlyNewerVersion(version)
        case .unreadable:
            throw SavedViewUIStateStoreError.unreadableExistingFile
        case .missing, .loaded:
            break
        }
        var document = state
        document.version = SavedViewUIState.currentVersion
        guard let data = try? Self.encoder.encode(document) else {
            throw SavedViewUIStateStoreError.encodingFailed
        }
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        try writer(data, fileURL)
    }

    /// Rewrites the file in the shape this build writes — the v1 → v2 step of §2.6.
    ///
    /// Loading a v1 document already folds its global keys into `personal-default` in memory, so this
    /// is read-then-save. It is a single operation rather than a rule the caller reimplements, so the
    /// one thing that runs at the first `profiles.json` write can be tested as itself.
    ///
    /// Never throws: the caller is the profile write's completion, and a UI-state problem must not
    /// become a profile error. A missing file (nothing to migrate), an unreadable one, and one a
    /// newer build owns all leave the bytes alone and return `false`.
    @discardableResult
    func migrateToCurrentShape() -> Bool {
        guard case .loaded(let state) = load() else { return false }
        do {
            try save(state)
            return true
        } catch {
            return false
        }
    }

    private struct SavedViewUIStateVersionProbe: Decodable {
        let version: Int
    }
}
