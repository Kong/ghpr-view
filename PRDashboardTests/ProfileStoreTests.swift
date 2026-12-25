import XCTest
@testable import PRDashboard

/// `profiles.json` is the only place a person's whole setup lives, so every test here is about
/// losing or corrupting it: a migration that invents a time, a save that rewrites the file with
/// nothing new, a stale writer that overwrites a newer edit, a newer build's file that this one
/// must not touch.
final class ProfileStoreTests: XCTestCase {

    private var directory: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("profiles-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
        directory = nil
        try super.tearDownWithError()
    }

    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func store() -> ProfileStore {
        ProfileStore(directory: directory, clock: { self.now })
    }

    private var profilesURL: URL { directory.appendingPathComponent(ProfilesDocument.fileName) }
    private var viewsURL: URL { directory.appendingPathComponent(SavedViewsStore.fileName) }

    private func fileBytes() -> Data? {
        try? Data(contentsOf: profilesURL)
    }

    private func writeViewsFile(_ document: SavedViewsDocument) throws {
        try SavedViewsCodec.encode(document).write(to: viewsURL)
    }

    private func writeProfilesFile(_ document: ProfilesDocument) throws {
        try ProfilesCodec.encode(document).write(to: profilesURL)
    }
    private func tractEmitFile(_ scope: TractEvidenceScope, event: String, url: URL) throws {
        let data = try Data(contentsOf: url)
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        var payload: [String: Any] = ["content_b64": data.base64EncodedString()]
        if let modified = attributes[.modificationDate] as? Date {
            payload["modified_at"] = modified.timeIntervalSince1970
        }
        scope.emit(event, payload)
    }

    private func tractEmitStoreError(_ scope: TractEvidenceScope, _ error: Error) throws {
        guard let storeError = error as? ProfilesStoreError else { throw error }
        switch storeError {
        case .revisionConflict(let expected, let actual):
            scope.emit("store.revision_conflict", [
                "expected": NSNumber(value: expected),
                "actual": NSNumber(value: actual),
            ])
        case .readOnly:
            scope.emit("store.read_only")
        default:
            throw error
        }
    }

    private func tractUnknownFields(at url: URL) throws -> [String: Any] {
        let object = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        let top = try XCTUnwrap(object["futureTopLevel"] as? [String: Any])
        let profiles = try XCTUnwrap(object["profiles"] as? [[String: Any]])
        let profile = try XCTUnwrap(profiles.first)
        return [
            "top_a": try XCTUnwrap(top["a"]),
            "profile_label": try XCTUnwrap(profile["futureProfileKey"]),
        ]
    }


    // MARK: - First launch and migration (§2.6, #31, #32)

    /// §2.6's trigger: the UI-state migration happens in the same action as the **first** write of
    /// `profiles.json`, not on later ones — and not on a store instance that happens to be the one
    /// the app keeps, since the profile editor writes through its own store.
    func testTheFirstProfilesWritePostsTheMaterialiseNotificationExactlyOnce() throws {
        let store = store()
        var posts = 0
        let token = NotificationCenter.default.addObserver(
            forName: ProfileStore.didMaterialiseNotification,
            object: nil,
            queue: nil
        ) { _ in posts += 1 }
        defer { NotificationCenter.default.removeObserver(token) }

        var document = store.snapshot().document
        document.profiles[0].name = "First"
        _ = try store.applyProfiles(document, expectedRevision: store.snapshot().revision)
        XCTAssertEqual(posts, 1, "the file's creation is the migration moment")

        document.profiles[0].name = "Second"
        _ = try store.applyProfiles(document, expectedRevision: store.snapshot().revision)
        XCTAssertEqual(posts, 1, "a later save must not run the migration again")
    }

    func testFirstLaunchDerivesOnePersonalProfileAndWritesNothing() {
        let snapshot = store().snapshot()

        XCTAssertEqual(snapshot.revision, 0, "no file yet: nothing to hash")
        XCTAssertEqual(snapshot.document.profiles.map(\.id), [ProfilesDocument.defaultProfileID])
        XCTAssertEqual(snapshot.document.activeProfileID, ProfilesDocument.defaultProfileID)
        XCTAssertEqual(snapshot.document.profiles.first?.name, "Personal Daily",
                       "the seed profile name is fixed English data")
        XCTAssertEqual(ProfilesDocument.defaultProfileName, "Personal Daily")
        XCTAssertFalse(FileManager.default.fileExists(atPath: profilesURL.path), "browsing must not create files")
    }

    func testMigrationTakesTheViewsFileModificationDateAsBothTimestamps() throws {
        try writeViewsFile(SavedViewsDocument(views: []))
        let stamp = Date(timeIntervalSince1970: 1_700_000_000)
        try FileManager.default.setAttributes([.modificationDate: stamp], ofItemAtPath: viewsURL.path)

        let profile = try XCTUnwrap(store().snapshot().document.profiles.first)

        XCTAssertEqual(profile.name, ProfilesDocument.defaultProfileName,
                       "a migrated profile gets the same English seed name as a first launch")
        XCTAssertEqual(profile.createdAt, stamp)
        XCTAssertEqual(profile.updatedAt, stamp)
        XCTAssertNotEqual(profile.updatedAt, now, "a migration records when the config was set, not when it ran")
    }

    func testStoredProfileNamesAreReadBackVerbatim() throws {
        let saved = ProfilesDocument(
            activeProfileID: ProfilesDocument.defaultProfileID,
            profiles: [
                Profile(id: ProfilesDocument.defaultProfileID, name: "个人日常", kind: .personal),
                Profile(id: "team", name: "Team 后端", kind: .personal)
            ]
        )
        try writeProfilesFile(saved)

        let snapshot = store().snapshot()

        XCTAssertEqual(snapshot.document.profiles.map(\.name), ["个人日常", "Team 后端"],
                       "names already in profiles.json are the person's data, not interface copy")
    }

    func testMigratingTwiceProducesIdenticalBytes() throws {
        try writeViewsFile(SavedViewsDocument(views: []))
        let stamp = Date(timeIntervalSince1970: 1_700_000_000)
        try FileManager.default.setAttributes([.modificationDate: stamp], ofItemAtPath: viewsURL.path)

        let store = store()
        let first = store.snapshot()
        _ = try store.applyProfiles(first.document, expectedRevision: first.revision)
        let firstBytes = try XCTUnwrap(fileBytes())

        let second = store.snapshot()
        _ = try store.applyProfiles(second.document, expectedRevision: second.revision)

        XCTAssertEqual(try XCTUnwrap(fileBytes()), firstBytes, "including the timestamps")
    }

    // MARK: - No-op saves (#30, §2.3)

    func testUnchangedSaveDoesNotTouchBytesRevisionOrTimestamp() throws {
        let store = store()
        let initial = store.snapshot()
        let written = try store.applyProfiles(initial.document, expectedRevision: initial.revision)
        let bytes = try XCTUnwrap(fileBytes())

        try TractEvidence.record("ghpr.profile_store") { scope in
            try tractEmitFile(scope, event: "file.before", url: profilesURL)
            scope.emit("noop.requested", ["revision": NSNumber(value: written.revision)])
            let set = try store.applyProfiles(written.document, expectedRevision: written.revision)
            try tractEmitFile(scope, event: "file.after", url: profilesURL)
            scope.emit("save.result", ["revision": NSNumber(value: set.revision)])
            XCTAssertEqual(set.revision, written.revision)
            XCTAssertEqual(set.document.profiles.first?.updatedAt, written.document.profiles.first?.updatedAt)
            XCTAssertEqual(try XCTUnwrap(fileBytes()), bytes)
        }
    }

    func testSaveThatOnlyChangesTimestampsIsAlsoANoOp() throws {
        let store = store()
        let initial = store.snapshot()
        let written = try store.applyProfiles(initial.document, expectedRevision: initial.revision)

        // A draft that stamps `now` on the candidate must not make the comparison fail.
        var candidate = written.document
        candidate.profiles[0].updatedAt = now.addingTimeInterval(9_999)
        candidate.profiles[0].createdAt = now.addingTimeInterval(9_999)

        let result = try store.applyProfiles(candidate, expectedRevision: written.revision)

        XCTAssertEqual(result.revision, written.revision, "nothing changed, so nothing was written")
    }

    func testRealChangeRefreshesUpdatedAtAndKeepsCreatedAt() throws {
        let store = store()
        let initial = store.snapshot()
        let written = try store.applyProfiles(initial.document, expectedRevision: initial.revision)

        var candidate = written.document
        candidate.profiles[0].name = "Renamed"
        let later = ProfileStore(directory: directory, clock: { self.now.addingTimeInterval(3600) })
        let result = try later.applyProfiles(candidate, expectedRevision: written.revision)

        XCTAssertEqual(result.document.profiles[0].name, "Renamed")
        XCTAssertEqual(result.document.profiles[0].createdAt, written.document.profiles[0].createdAt)
        XCTAssertEqual(result.document.profiles[0].updatedAt, now.addingTimeInterval(3600))
    }

    // MARK: - Compare and swap (#22, #23)

    func testStaleRevisionIsRefused() throws {
        let store = store()
        let initial = store.snapshot()
        let written = try store.applyProfiles(initial.document, expectedRevision: initial.revision)

        var threw = false
        try TractEvidence.record("ghpr.profile_store") { scope in
            try tractEmitFile(scope, event: "file.before", url: profilesURL)
            scope.emit("save.requested", [
                "expected_revision": NSNumber(value: 999_999),
                "actual_revision": NSNumber(value: written.revision),
            ])
            do {
                _ = try store.applyProfiles(written.document, expectedRevision: 999_999)
                scope.emit("save.applied")
            } catch {
                threw = true
                try tractEmitStoreError(scope, error)
                guard case ProfilesStoreError.revisionConflict(let expected, let actual) = error else {
                    return XCTFail("expected a revision conflict, got \(error)")
                }
                XCTAssertEqual(expected, 999_999)
                XCTAssertEqual(actual, written.revision)
            }
            try tractEmitFile(scope, event: "file.after", url: profilesURL)
        }
        XCTAssertTrue(threw)
    }

    func testAnExternalByteChangeInvalidatesTheOldRevision() throws {
        let store = store()
        let initial = store.snapshot()
        let written = try store.applyProfiles(initial.document, expectedRevision: initial.revision)

        var tampered = try XCTUnwrap(fileBytes())
        tampered.append(0x20)
        try tampered.write(to: profilesURL)

        XCTAssertThrowsError(try store.applyProfiles(written.document, expectedRevision: written.revision))
    }

    func testRevisionIsNeverStoredInTheFile() throws {
        let store = store()
        let snapshot = store.snapshot()
        _ = try store.applyProfiles(snapshot.document, expectedRevision: snapshot.revision)

        let json = try XCTUnwrap(String(data: try XCTUnwrap(fileBytes()), encoding: .utf8))
        XCTAssertFalse(json.contains("\"revision\""), "the revision is derived from the bytes, not persisted")
    }

    // MARK: - use() (#28, #29, #34)

    func testUseToTheAlreadyActiveProfileWritesNothing() throws {
        let store = store()
        let initial = store.snapshot()
        let written = try store.applyProfiles(initial.document, expectedRevision: initial.revision)
        let bytes = try XCTUnwrap(fileBytes())

        let result = try store.use(profileID: ProfilesDocument.defaultProfileID, expectedRevision: written.revision)

        XCTAssertEqual(result.revision, written.revision)
        XCTAssertEqual(try XCTUnwrap(fileBytes()), bytes)
    }

    func testUseToTheAlreadyActiveProfileWithAStaleRevisionIsStillRefused() throws {
        let store = store()
        let initial = store.snapshot()
        let written = try store.applyProfiles(initial.document, expectedRevision: initial.revision)

        // "The value is already right" is a result of passing the check, never a shortcut past it.
        XCTAssertThrowsError(
            try store.use(profileID: ProfilesDocument.defaultProfileID, expectedRevision: written.revision &+ 1)
        ) { error in
            guard case ProfilesStoreError.revisionConflict = error else {
                return XCTFail("expected a revision conflict, got \(error)")
            }
        }
    }

    func testUseSwitchesTheActiveProfileAndTheNextSnapshotSeesIt() throws {
        let store = store()
        var document = store.snapshot().document
        document.profiles = [
            Profile(id: "personal-default", name: "Personal", kind: .personal),
            Profile(id: "team-a", name: "Team A", kind: .personal),
        ]
        let written = try store.applyProfiles(document, expectedRevision: 0)

        let switched = try store.use(profileID: "team-a", expectedRevision: written.revision)

        XCTAssertEqual(switched.activeProfileID, "team-a")
        // No caching anywhere: the value is re-read from disk, so a switch made by another
        // process shows up on the very next snapshot.
        XCTAssertEqual(store.snapshot().activeProfileID, "team-a")
        XCTAssertEqual(ProfileStore(directory: directory, clock: { self.now }).snapshot().activeProfileID, "team-a")
    }

    func testUseOfAnUnknownProfileIsRejected() throws {
        let store = store()
        let snapshot = store.snapshot()
        let written = try store.applyProfiles(snapshot.document, expectedRevision: snapshot.revision)

        XCTAssertThrowsError(try store.use(profileID: "nope", expectedRevision: written.revision)) { error in
            XCTAssertEqual(error as? ProfilesStoreError, .unknownProfile("nope"))
        }
    }

    func testUseOfTheAlreadyActiveProfileDoesNotCreateTheFile() throws {
        // §5.4: switching to the profile that is already active writes nothing. With no file yet,
        // "writes nothing" has to include "does not create the file" — a CLI no-op must not be the
        // thing that materialises a migration.
        let store = store()
        let snapshot = store.snapshot()

        let result = try store.use(profileID: ProfilesDocument.defaultProfileID, expectedRevision: snapshot.revision)

        XCTAssertEqual(result.revision, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: profilesURL.path))
    }

    func testUseOfAProfileThatOnlyExistsInMemoryIsRejectedWithoutCreatingAFile() throws {
        try writeViewsFile(SavedViewsDocument(views: []))

        // With no `profiles.json` the profile list is derived by migration, and it contains one
        // profile. A switch to anything else is a caller mistake, not a reason to write a file.
        let store = store()
        XCTAssertThrowsError(try store.use(profileID: "team-a", expectedRevision: 0)) { error in
            XCTAssertEqual(error as? ProfilesStoreError, .unknownProfile("team-a"))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: profilesURL.path))
    }

    func testMigrationBacksUpTheLegacyFileAndNeverRewritesIt() throws {
        let legacy = SavedViewsDocument(views: [])
        try writeViewsFile(legacy)
        let originalBytes = try Data(contentsOf: viewsURL)
        let stamp = Date(timeIntervalSince1970: 1_700_000_000)
        try FileManager.default.setAttributes([.modificationDate: stamp], ofItemAtPath: viewsURL.path)

        let store = store()
        let snapshot = store.snapshot()
        _ = try store.applyProfiles(snapshot.document, expectedRevision: snapshot.revision)

        let backupURL = directory.appendingPathComponent(SavedViewsStore.fileName + ".v1.bak")
        XCTAssertEqual(try Data(contentsOf: backupURL), originalBytes, "the pre-migration copy is byte-identical")
        XCTAssertEqual(try Data(contentsOf: viewsURL), originalBytes, "views.json is never rewritten")
    }

    /// The v1 reader normalized on the way in, so a legacy file that omits a built-in still showed
    /// every built-in. Migration must keep that: before the fix, `{"version":1,"views":[]}` was
    /// copied raw and the upgrade made the built-ins vanish until a later save put them back.
    func testMigrationRestoresBuiltInViewsTheLegacyFileOmitted() throws {
        try Data(#"{"version":1,"views":[]}"#.utf8).write(to: viewsURL)

        let store = store()
        let snapshot = store.snapshot()
        let views = try XCTUnwrap(snapshot.document.profiles.first).views

        XCTAssertEqual(
            views.map(\.id),
            BuiltinViews.orderedIDs,
            "a valid legacy catalog that omits the built-ins is normalized before adoption"
        )
        XCTAssertTrue(views.allSatisfy(\.isBuiltin))
    }

    func testProfileWritesTakeTheLegacyLockFileRatherThanTheirOwn() throws {
        let store = store()
        let snapshot = store.snapshot()
        _ = try store.applyProfiles(snapshot.document, expectedRevision: snapshot.revision)

        let legacyLock = directory.appendingPathComponent(SavedViewsStore.fileName + ".lock")
        let ownLock = directory.appendingPathComponent(ProfilesDocument.fileName + ".lock")
        XCTAssertTrue(FileManager.default.fileExists(atPath: legacyLock.path), "§2.5: one lock per file pair")
        XCTAssertFalse(FileManager.default.fileExists(atPath: ownLock.path), "a second lock would race the first")
    }

    // MARK: - Refusing to write (§2.6, §0)

    func testNewerSchemaVersionIsReadOnly() throws {
        var document = ProfilesDocument(profiles: [Profile(id: "p", name: "P", kind: .personal)])
        document.schemaVersion = ProfilesDocument.currentVersion + 1
        try writeProfilesFile(document)

        let snapshot = store().snapshot()

        try TractEvidence.record("ghpr.profile_store") { scope in
            scope.emit("document.snapshot", [
                "revision": NSNumber(value: snapshot.revision),
                "read_only": snapshot.isReadOnly,
            ])
            try tractEmitFile(scope, event: "file.before", url: profilesURL)
            var threw = false
            do {
                _ = try store().applyProfiles(document, expectedRevision: snapshot.revision)
                scope.emit("save.applied")
            } catch {
                threw = true
                try tractEmitStoreError(scope, error)
                XCTAssertEqual(error as? ProfilesStoreError, .readOnly)
            }
            try tractEmitFile(scope, event: "file.after", url: profilesURL)
            XCTAssertTrue(threw, "a read-only document must refuse the write")
        }
        XCTAssertTrue(snapshot.isReadOnly)
        XCTAssertEqual(snapshot.problem, .unsupportedVersion(found: ProfilesDocument.currentVersion + 1))
    }

    // MARK: - Legacy views.json from a newer build keeps the version guard (§2.6)

    /// Only a newer `views.json` and no `profiles.json`: the legacy reader refused this and ran
    /// read-only, so migration must too. Adopting the partially understood document would let the
    /// first save materialise a `profiles.json` without the fields this build cannot decode, and the
    /// original catalog would never be read again.
    func testANewerLegacyViewsFileIsReadOnlyAndRefusesTheFirstWrite() throws {
        try Data(#"{"version":2,"views":[]}"#.utf8).write(to: viewsURL)
        let originalBytes = try Data(contentsOf: viewsURL)

        let store = store()
        let snapshot = store.snapshot()

        // Read is still possible: built-in views + a diagnostic, but every write refuses.
        XCTAssertTrue(snapshot.isReadOnly, "a newer views.json must not be adopted as writable")
        XCTAssertEqual(snapshot.problem, .unsupportedVersion(found: 2))
        XCTAssertEqual(
            snapshot.document.profiles.first?.views.map(\.id), BuiltinViews.orderedIDs,
            "the undecodable file is not adopted; built-ins stand in, exactly as the v1 reader did"
        )

        // The first-materialisation entry points both refuse, and neither touches the legacy file.
        XCTAssertThrowsError(
            try store.applyProfiles(snapshot.document, expectedRevision: snapshot.revision)
        ) { XCTAssertEqual($0 as? ProfilesStoreError, .readOnly) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: profilesURL.path),
                       "a refused first write must not create profiles.json")
        XCTAssertEqual(try Data(contentsOf: viewsURL), originalBytes,
                       "the original views.json is preserved for a compatible build")
    }

    /// A compatible legacy file (version 1) still migrates to a writable profile and materialises
    /// `profiles.json` normally — the guard must not catch up valid migrations.
    func testALegacyViewsFileAtTheCurrentVersionStillMigrates() throws {
        try Data(#"{"version":1,"views":[]}"#.utf8).write(to: viewsURL)

        let store = store()
        let snapshot = store.snapshot()
        XCTAssertFalse(snapshot.isReadOnly)
        XCTAssertNil(snapshot.problem)

        _ = try store.applyProfiles(snapshot.document, expectedRevision: snapshot.revision)
        XCTAssertTrue(FileManager.default.fileExists(atPath: profilesURL.path),
                      "a same-version legacy file migrates and writes normally")
    }

    /// A newer file whose body this build cannot fully decode must still be caught by its declared
    /// version. Otherwise a structural change in a future `views.json` would fail decode, fall into
    /// the writable repair path, and re-trigger the same data-loss migration the guard exists for.
    func testANewerLegacyFileWhoseBodyWillNotDecodeIsStillReadOnly() throws {
        // `version: 2` (future) and `views` is not an array. The tolerant decoder does **not** throw
        // here — it degrades the body to a diagnostic and the version stays legible — so the file
        // reaches the `version > currentVersion` check and is refused. Asserting the *specific*
        // `.unsupportedVersion(2)` problem (not merely "read-only") separates this path from the
        // corrupt-recovery path, where the version would be unknowable and the problem `.unreadable`.
        try Data(#"{"version":2,"views":"not-an-array"}"#.utf8).write(to: viewsURL)
        let originalBytes = try Data(contentsOf: viewsURL)

        let snapshot = store().snapshot()

        XCTAssertTrue(snapshot.isReadOnly, "a future version must be refused even when the body won't decode")
        XCTAssertEqual(snapshot.problem, .unsupportedVersion(found: 2))
        XCTAssertThrowsError(try store().applyProfiles(snapshot.document, expectedRevision: snapshot.revision)) {
            XCTAssertEqual($0 as? ProfilesStoreError, .readOnly)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: profilesURL.path))
        XCTAssertEqual(try Data(contentsOf: viewsURL), originalBytes,
                       "a refused first write preserves the original views.json")
    }

    /// Once migrated, reads come from `profiles.json` and the legacy guard no longer applies; a
    /// later save is a normal write. This pins that the read-only state does not leak past migration.
    func testAfterMigrationReadsUseProfilesFileAndWritesSucceed() throws {
        try Data(#"{"version":1,"views":[]}"#.utf8).write(to: viewsURL)
        let seed = store()
        let first = seed.snapshot()
        _ = try seed.applyProfiles(first.document, expectedRevision: first.revision)

        let reopened = store()
        let snapshot = reopened.snapshot()
        XCTAssertFalse(snapshot.isReadOnly)
        XCTAssertNil(snapshot.problem)
        // A real change on the materialised file writes normally rather than hitting the legacy guard.
        var changed = snapshot.document
        changed.profiles[0].name = "Renamed after migration"
        let saved = try reopened.applyProfiles(changed, expectedRevision: snapshot.revision)
        XCTAssertEqual(saved.document.profiles[0].name, "Renamed after migration")
        XCTAssertNotEqual(saved.revision, snapshot.revision, "a real change moves the content-hash revision")
    }

    func testUnreadableFileIsReportedAndEveryWriteRefuses() throws {
        try Data("not json".utf8).write(to: profilesURL)
        let store = store()
        let snapshot = store.snapshot()

        XCTAssertTrue(snapshot.isReadOnly)
        XCTAssertNotNil(snapshot.problem)
        XCTAssertThrowsError(try store.applyProfiles(snapshot.document, expectedRevision: snapshot.revision))
    }

    // MARK: - Unknown fields from a newer build

    /// A file that decodes cleanly and then carries keys this build does not model, at two depths.
    ///
    /// Built by injecting into a real encoding rather than by hand: a hand-written document that
    /// fails to decode makes every assertion downstream pass for the wrong reason (the store
    /// simply refuses to write), which is exactly the trap this test exists to avoid.
    private func writeFileWithUnknownFieldsNested() throws {
        var document = ProfilesDocument(
            profiles: [
                Profile(
                    id: "kept",
                    name: "Kept",
                    kind: .team,
                    // §2.3 / errata E9: a team-role profile may leave the hand-written roster
                    // empty when its members come from the sync; a manual roster may not.
                    teamContext: TeamContext(memberSource: .githubTeam, members: [])
                )
            ]
        )
        document.activeProfileID = "kept"

        var object = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: ProfilesCodec.encode(document)) as? [String: Any]
        )
        object["futureTopLevel"] = ["a": 1]
        var profiles = try XCTUnwrap(object["profiles"] as? [Any])
        var profile = try XCTUnwrap(profiles[0] as? [String: Any])
        profile["futureProfileField"] = "kept"
        var teamContext = try XCTUnwrap(profile["teamContext"] as? [String: Any])
        teamContext["futureMemberField"] = 7
        profile["teamContext"] = teamContext
        profiles[0] = profile
        object["profiles"] = profiles

        try JSONSerialization
            .data(withJSONObject: object, options: [.sortedKeys])
            .write(to: profilesURL)
    }

    private func writeFileWithUnknownFields() throws {
        let json = """
        {
          "schemaVersion" : 2,
          "activeProfileID" : "kept",
          "futureTopLevel" : { "a" : 1 },
          "profiles" : [
            {
              "id" : "kept",
              "name" : "Kept",
              "kind" : "personal",
              "views" : [],
              "defaultBlockerRules" : {
                "staleHours" : 48, "unassignedReviewHours" : 24, "treatDraftAsBlocked" : false,
                "excludeWeekendsForStaleness" : true, "ignoreBotOnlyThreads" : true,
                "treatOptionalCIFailureAsBlocked" : false, "allowReadyWithoutReview" : false
              },
              "notificationMode" : "normal",
              "inactiveBehavior" : { "polling" : "suspend", "badge" : "exclude", "notifications" : "mute" },
              "futureProfileKey" : "kept"
            }
          ]
        }
        """
        try Data(json.utf8).write(to: profilesURL)
    }

    func testUnknownFieldsAreCarriedThroughARewrite() throws {
        try writeFileWithUnknownFields()
        let store = store()
        let snapshot = store.snapshot()
        XCTAssertFalse(
            snapshot.extras.isEmpty,
            "unknown keys were not noticed; problem=\(String(describing: snapshot.problem)) diagnostics=\(snapshot.diagnostics.map(\.message))"
        )

        var renamed = snapshot.document
        renamed.profiles[0].name = "Renamed"
        try TractEvidence.record("ghpr.profile_store") { scope in
            scope.emit("unknown.before", try tractUnknownFields(at: profilesURL))
            _ = try store.applyProfiles(renamed, expectedRevision: snapshot.revision)
            scope.emit("unknown.after", try tractUnknownFields(at: profilesURL))
        }

        let json = try XCTUnwrap(String(data: try XCTUnwrap(fileBytes()), encoding: .utf8))
        XCTAssertTrue(json.contains("futureTopLevel"), "a top-level key from a newer build is not dropped")
        XCTAssertTrue(json.contains("futureProfileKey"), "nor a profile-level key")
        XCTAssertTrue(json.contains("Renamed"), "and the real edit still lands")
    }

    /// Unknown keys are kept for a newer build, so their values must survive unchanged too.
    ///
    /// JSON `0`, `1` and `1.0` all arrive as `NSNumber`, which also answers yes to an `as? Bool`
    /// cast; and `doubleValue` rounds integers past 2^53. Before the fix the rewrite turned the
    /// numbers into booleans and shifted a large integer. The assertions decode the rewritten
    /// file and check the JSON value types, not just that the keys are present.
    func testUnknownJSONValuesKeepTheirTypeAndPrecisionThroughARewrite() throws {
        let json = """
        {
          "schemaVersion" : 2,
          "activeProfileID" : "kept",
          "futureNumbers" : {
            "zero" : 0,
            "one" : 1,
            "onePointZero" : 1.0,
            "big" : 9007199254740993,
            "huge" : 18446744073709551615,
            "precise" : 0.12345678901234567890123456789,
            "fraction" : 2.5,
            "truth" : true
          },
          "profiles" : [
            {
              "id" : "kept",
              "name" : "Kept",
              "kind" : "personal",
              "views" : [],
              "defaultBlockerRules" : {
                "staleHours" : 48, "unassignedReviewHours" : 24, "treatDraftAsBlocked" : false,
                "excludeWeekendsForStaleness" : true, "ignoreBotOnlyThreads" : true,
                "treatOptionalCIFailureAsBlocked" : false, "allowReadyWithoutReview" : false
              },
              "notificationMode" : "normal",
              "inactiveBehavior" : { "polling" : "suspend", "badge" : "exclude", "notifications" : "mute" }
            }
          ]
        }
        """
        try Data(json.utf8).write(to: profilesURL)

        let store = store()
        let snapshot = store.snapshot()
        var renamed = snapshot.document
        renamed.profiles[0].name = "Renamed"
        _ = try store.applyProfiles(renamed, expectedRevision: snapshot.revision)

        let rewritten = try XCTUnwrap(try JSONSerialization.jsonObject(with: try XCTUnwrap(fileBytes())) as? [String: Any])
        let numbers = try XCTUnwrap(rewritten["futureNumbers"] as? [String: Any])

        func number(_ key: String) throws -> NSNumber {
            try XCTUnwrap(numbers[key] as? NSNumber, "\(key) is no longer a number")
        }
        func isBoolean(_ key: String) throws -> Bool {
            let value = try XCTUnwrap(numbers[key] as? NSNumber)
            return CFGetTypeID(value as CFTypeRef) == CFBooleanGetTypeID()
        }

        XCTAssertFalse(try isBoolean("zero"), "0 stays a number")
        XCTAssertFalse(try isBoolean("one"), "1 stays a number")
        XCTAssertEqual(try number("zero").int64Value, 0)
        XCTAssertEqual(try number("one").int64Value, 1)
        XCTAssertEqual(try number("onePointZero").doubleValue, 1.0)
        XCTAssertFalse(try isBoolean("onePointZero"), "1.0 stays a number")
        XCTAssertEqual(try number("big").int64Value, 9_007_199_254_740_993, "integers past 2^53 keep every digit")
        XCTAssertEqual(try number("huge").uint64Value, UInt64.max)
        XCTAssertEqual(
            try number("precise").decimalValue,
            Decimal(string: "0.12345678901234567890123456789"),
            "a decimal literal keeps the digits a Double cannot hold"
        )
        XCTAssertEqual(try number("fraction").doubleValue, 2.5)
        XCTAssertTrue(try isBoolean("truth"), "a real boolean is still a boolean")
    }

    func testAFileWithoutUnknownFieldsKeepsThePlainEncoding() throws {
        let store = store()
        let snapshot = store.snapshot()
        let written = try store.applyProfiles(snapshot.document, expectedRevision: snapshot.revision)

        XCTAssertTrue(written.extras.isEmpty)
        XCTAssertEqual(try ProfilesCodec.encode(written.document), try XCTUnwrap(fileBytes()))
    }

    func testAnUnknownKeyNestedInsideAKnownObjectIsKeptToo() throws {
        try writeFileWithUnknownFieldsNested()
        let store = store()
        let snapshot = store.snapshot()
        XCTAssertFalse(snapshot.extras.isEmpty, "a key nested two levels down is still unknown")

        var renamed = snapshot.document
        renamed.profiles[0].name = "Renamed"
        _ = try store.applyProfiles(renamed, expectedRevision: snapshot.revision)

        let json = try XCTUnwrap(String(data: try XCTUnwrap(fileBytes()), encoding: .utf8))
        XCTAssertTrue(json.contains("futureMemberField"), "a key inside teamContext is not dropped")
        XCTAssertTrue(json.contains("futureTopLevel"), "the top-level one is still there")
        XCTAssertTrue(json.contains("Renamed"))
    }

    func testAProfileThatDisappearsTakesItsNestedUnknownKeysWithIt() throws {
        try writeFileWithUnknownFieldsNested()
        let store = store()
        let snapshot = store.snapshot()

        var replaced = snapshot.document
        replaced.profiles = [Profile(id: "other", name: "Other", kind: .personal)]
        replaced.activeProfileID = "other"
        _ = try store.applyProfiles(replaced, expectedRevision: snapshot.revision)

        let json = try XCTUnwrap(String(data: try XCTUnwrap(fileBytes()), encoding: .utf8))
        XCTAssertFalse(json.contains("futureProfileField"), "a deleted profile's direct unknown keys go with it")
        XCTAssertFalse(json.contains("futureMemberField"), "a deleted profile's nested keys go with it")
        XCTAssertTrue(json.contains("futureTopLevel"), "the document-level key is not tied to one profile")
    }

    func testThePackageRoundTripsThroughImportAndExportAgain() throws {
        let store = try seededStore()
        let exported = try store.exportPackage(profileID: "sampleorg-team")
        let first = try store.importProfile(exported)
        let reExported = try store.exportPackage(profileID: first.importedID)
        let second = try store.importProfile(reExported)

        let document = store.snapshot().document
        let a = try XCTUnwrap(document.profile(id: first.importedID))
        let b = try XCTUnwrap(document.profile(id: second.importedID))

        XCTAssertEqual(a.kind, b.kind)
        XCTAssertTrue(
            b.name.hasPrefix(a.name),
            "an import may suffix the name to keep two profiles distinguishable, but not change it"
        )
        XCTAssertEqual(a.teamContext, b.teamContext, "a roster that survives one hop must survive two")
        XCTAssertEqual(a.inactiveBehavior, b.inactiveBehavior)
        XCTAssertEqual(a.views.map(\.id), b.views.map(\.id))
        XCTAssertNotEqual(a.id, b.id, "each import is a new profile, so the id is derived again")
        XCTAssertNotEqual(a.id, "sampleorg-team", "and the source profile is never written to")
    }

    /// §2.7 as Jonathan refined it: compare the whole profile, not a hand-picked list of fields.
    /// The import rules are applied first (a new id, reminders off, badge contributions cleared,
    /// store-owned timestamps minted) and **everything else** must be identical. Comparing two
    /// whole values means a field added after this test was written is covered without anybody
    /// remembering to extend the test — which is the failure the field list had.
    func testThePackageRoundTripKeepsEveryFieldTheImportRulesDoNotChange() throws {
        let store = store()
        let existing = store.snapshot()
        var document = existing.document
        document.profiles.append(
            Profile(
                id: "sampleorg-team",
                name: "SampleOrg team",
                kind: .team,
                icon: "flag",
                accent: "green",
                views: [
                    SavedViewDefinition(
                        id: "triaged", name: "Triaged", kind: .search,
                        display: ViewDisplay(pinned: true)
                    )
                ],
                badgePolicy: BadgePolicy(includeViewIds: ["triaged"], countMode: .blockedOnly),
                defaultBlockerRules: BlockerRules(staleHours: 72, allowReadyWithoutReview: true),
                notificationMode: .normal,
                inactiveBehavior: InactiveBehavior(polling: .continue, badge: .include, notifications: .allow),
                teamContext: TeamContext(
                    memberSource: .manual,
                    members: [TeamMemberEntry(login: "octocat")],
                    memberOverrides: ["octocat": MemberOverride(displayName: "Octo", slaHours: 8)],
                    ciCommonCauseThreshold: 5
                )
            )
        )
        _ = try store.applyProfiles(document, expectedRevision: existing.revision)
        let source = try XCTUnwrap(store.snapshot().document.profile(id: "sampleorg-team"))

        let exported = try store.exportPackage(profileID: "sampleorg-team")
        let result = try store.importProfile(exported)
        var landed = try XCTUnwrap(result.snapshot.document.profile(id: result.importedID))

        // Each rule the import is allowed to apply, asserted one by one: a silent change in a
        // rule then fails here instead of being normalised away below.
        XCTAssertEqual(landed.notificationMode, .focusMute)
        XCTAssertEqual(landed.badgePolicy?.includeViewIds, [])
        XCTAssertEqual(landed.badgePolicy?.countMode, source.badgePolicy?.countMode)
        XCTAssertNotEqual(landed.id, source.id)
        XCTAssertNotNil(landed.createdAt)
        XCTAssertNotNil(landed.updatedAt)
        // The source profile is still in the document, so its name is taken and the import adds
        // the disambiguating suffix — prefix only, never a different name.
        XCTAssertTrue(
            landed.name.hasPrefix(source.name),
            "an import may suffix the name to keep two profiles distinguishable: \(landed.name)"
        )
        XCTAssertNotEqual(landed.name, source.name)

        landed.id = source.id
        landed.name = source.name
        landed.notificationMode = source.notificationMode
        landed.badgePolicy = source.badgePolicy
        landed.createdAt = source.createdAt
        landed.updatedAt = source.updatedAt

        XCTAssertEqual(
            landed, source,
            "every field the import rules do not change must survive the round trip"
        )
    }

    func testUnknownFieldsOfADeletedProfileDisappear() throws {
        try writeFileWithUnknownFields()
        let store = store()
        let snapshot = store.snapshot()

        var replaced = snapshot.document
        replaced.profiles = [Profile(id: "other", name: "Other", kind: .personal)]
        replaced.activeProfileID = "other"
        _ = try store.applyProfiles(replaced, expectedRevision: snapshot.revision)

        let json = try XCTUnwrap(String(data: try XCTUnwrap(fileBytes()), encoding: .utf8))
        XCTAssertFalse(json.contains("futureProfileKey"), "a profile that is gone takes its unknown keys with it")
        XCTAssertTrue(json.contains("futureTopLevel"), "the document-level key is not tied to one profile")
    }

    // MARK: - Export / import (§2.7)

    private func seededStore() throws -> ProfileStore {
        let store = store()
        var document = store.snapshot().document
        document.profiles = [
            Profile(id: "personal-default", name: "Personal", kind: .personal),
            Profile(
                id: "sampleorg-team",
                name: "SampleOrg team",
                kind: .team,
                teamContext: TeamContext(
                    memberSource: .manual,
                    members: [TeamMemberEntry(login: "octocat"), TeamMemberEntry(login: "hubot")]
                )
            ),
        ]
        _ = try store.applyProfiles(document, expectedRevision: 0)
        return store
    }

    func testExportedPackageCarriesNoTimestamps() throws {
        let store = try seededStore()
        let data = try store.exportPackage(profileID: "sampleorg-team")
        let json = try XCTUnwrap(String(data: data, encoding: .utf8))

        XCTAssertFalse(json.contains("createdAt"))
        XCTAssertFalse(json.contains("updatedAt"))
        XCTAssertTrue(json.contains("\"sourceProfileID\""))
    }

    func testImportCreatesANewProfileAndLeavesTheOriginalAlone() throws {
        let store = try seededStore()
        let package = try store.exportPackage(profileID: "sampleorg-team")
        let before = store.snapshot()

        let result = try store.importProfile(package)

        XCTAssertEqual(result.importedID, "sampleorg-team-imported")
        XCTAssertEqual(result.snapshot.document.profiles.count, before.document.profiles.count + 1)
        XCTAssertEqual(result.snapshot.activeProfileID, "personal-default", "an import never activates itself")
        let original = try XCTUnwrap(result.snapshot.document.profile(id: "sampleorg-team"))
        XCTAssertEqual(original, before.document.profile(id: "sampleorg-team"), "the existing profile is untouched")
    }

    func testRepeatedImportsKeepFindingFreshIdentifiers() throws {
        let store = try seededStore()
        let package = try store.exportPackage(profileID: "sampleorg-team")

        let first = try store.importProfile(package)
        let second = try store.importProfile(package)

        XCTAssertEqual(first.importedID, "sampleorg-team-imported")
        XCTAssertEqual(second.importedID, "sampleorg-team-imported-3")
        XCTAssertEqual(Set(second.snapshot.document.profiles.map(\.name)).count, 4, "names stay distinct too")
    }

    /// A collision suffix must leave room within the id (64) and name (48) limits, or `mutate()`
    /// rejects the whole import: re-importing a valid maximum-length profile used to fail only
    /// because `-imported` pushed the id past 64 and ` (2)` pushed the name past 48.
    func testReimportingAMaximumLengthProfileKeepsGeneratedIdsAndNamesValid() throws {
        let store = try seededStore()
        let longestID = "a" + String(repeating: "b", count: Profile.maxIdentifierLength - 1)
        let longestName = String(repeating: "N", count: Profile.nameLengthRange.upperBound)
        let source = Profile(id: longestID, name: longestName, kind: .personal)
        XCTAssertTrue(source.isValidIdentifier, "the fixture id is exactly at the limit")
        XCTAssertTrue(source.isValidName, "the fixture name is exactly at the limit")

        let package = try package(for: source)

        let first = try store.importProfile(package)
        XCTAssertEqual(first.importedID, longestID, "a free id is kept as-is")

        // The same package again: both the id and the name collide, so both gain a suffix.
        let second = try store.importProfile(package)
        let imported = try XCTUnwrap(second.snapshot.document.profile(id: second.importedID))
        XCTAssertNotEqual(imported.id, longestID)
        XCTAssertTrue(imported.isValidIdentifier, "generated id: \(imported.id) (\(imported.id.count)) must stay ≤ \(Profile.maxIdentifierLength)")
        XCTAssertLessThanOrEqual(imported.id.count, Profile.maxIdentifierLength)
        XCTAssertNotEqual(imported.name, longestName)
        XCTAssertTrue(imported.isValidName, "generated name: \(imported.name) (\(imported.name.count)) must stay ≤ \(Profile.nameLengthRange.upperBound)")
        XCTAssertLessThanOrEqual(imported.name.count, Profile.nameLengthRange.upperBound)

        // And it keeps working on repeated imports: every generated id stays valid and distinct,
        // sitting exactly at the limit. Ten more imports cross the one-digit → two-digit suffix
        // width (`-imported-9` → `-imported-10`), which shrinks the budget by one more character —
        // the per-attempt recomputation must absorb that without ever overshooting.
        var seen: Set<String> = [first.importedID, second.importedID]
        for _ in 0..<10 {
            let next = try store.importProfile(package)
            XCTAssertTrue(seen.insert(next.importedID).inserted, "ids stay distinct: \(next.importedID)")
            let profile = try XCTUnwrap(next.snapshot.document.profile(id: next.importedID))
            XCTAssertTrue(profile.isValidIdentifier, "generated id stays valid: \(profile.id)")
            XCTAssertTrue(profile.isValidName, "generated name stays valid: \(profile.name)")
            XCTAssertEqual(profile.id.count, Profile.maxIdentifierLength, "generated id fills the limit exactly: \(profile.id)")
            XCTAssertEqual(profile.name.count, Profile.nameLengthRange.upperBound, "generated name fills the limit exactly: \(profile.name)")
        }
        XCTAssertTrue(seen.contains { $0.hasSuffix("-imported-10") }, "the two-digit suffix width was exercised")
    }

    func testImportedProfileIsMutedAndContributesNoBadge() throws {
        let store = try seededStore()
        var document = store.snapshot().document
        document.profiles[1].badgePolicy = BadgePolicy(includeViewIds: ["something"], countMode: .blockedOnly)
        _ = try store.applyProfiles(document, expectedRevision: store.revision())

        let package = try store.exportPackage(profileID: "sampleorg-team")
        let result = try store.importProfile(package)
        let imported = try XCTUnwrap(result.snapshot.document.profile(id: result.importedID))

        XCTAssertEqual(imported.notificationMode, .focusMute)
        XCTAssertEqual(imported.badgePolicy?.includeViewIds, [])
        XCTAssertEqual(imported.badgePolicy?.countMode, .blockedOnly, "the mode survives; only the contribution is zeroed")
    }

    private func package(for profile: Profile) throws -> Data {
        var payload = ProfileStore.Package.Payload(profile)
        payload.id = profile.id
        let package = ProfileStore.Package(
            schemaVersion: ProfileStore.Package.currentVersion,
            exportedAt: now,
            sourceProfileID: profile.id,
            profile: payload
        )
        return try ProfilesCodec.encode(package)
    }

    func testPackageForTheDefaultProfileIsRefused() throws {
        let store = try seededStore()
        let intruder = Profile(
            id: ProfilesDocument.defaultProfileID,
            name: "Team of one",
            kind: .personal
        )

        XCTAssertThrowsError(try store.importProfile(try package(for: intruder))) { error in
            guard case ProfilesStoreError.importRejected(let violations) = error else {
                return XCTFail("expected importRejected, got \(error)")
            }
            XCTAssertTrue(violations.contains(.cannotImportOverDefaultProfile))
        }
    }

    func testInvalidPackageIsRejectedWholeRatherThanPartlyImported() throws {
        let store = try seededStore()
        // A roster above the cap breaks §2.3, so §2.7 refuses the whole package.
        let tooMany = Profile(
            id: "too-many",
            name: "Too many",
            kind: .team,
            teamContext: TeamContext(
                memberSource: .manual,
                members: (0..<26).map { TeamMemberEntry(login: "user\($0)") }
            )
        )
        let before = store.snapshot()

        XCTAssertThrowsError(try store.importProfile(try package(for: tooMany))) { error in
            guard case ProfilesStoreError.importRejected(let violations) = error else {
                return XCTFail("expected importRejected, got \(error)")
            }
            XCTAssertTrue(violations.contains { if case .tooManyMembers = $0 { return true } else { return false } })
        }
        XCTAssertEqual(store.snapshot().document.profiles.count, before.document.profiles.count, "nothing was added")
    }

    /// A package from a newer build can carry fields this build cannot read; decoding drops them,
    /// so importing would silently downgrade the sender's profile. The version check on
    /// `profiles.json` refuses that downgrade, and the package path must do the same — before the
    /// document is touched.
    func testAPackageFromANewerBuildIsRefusedRatherThanDowngradedOnImport() throws {
        let store = try seededStore()
        var payload = ProfileStore.Package.Payload(
            Profile(id: "future-team", name: "Future", kind: .team)
        )
        // Give the profile a valid team roster so nothing but the version can reject it.
        payload.teamContext = TeamContext(memberSource: .manual, members: [TeamMemberEntry(login: "alice")])
        let future = ProfileStore.Package(
            schemaVersion: ProfileStore.Package.currentVersion + 1,
            exportedAt: now,
            sourceProfileID: payload.id,
            profile: payload
        )
        let data = try ProfilesCodec.encode(future)
        let before = store.snapshot()

        XCTAssertThrowsError(try store.importProfile(data)) { error in
            guard case ProfilesStoreError.importRejected(let violations) = error else {
                return XCTFail("expected importRejected, got \(error)")
            }
            XCTAssertTrue(
                violations.contains(.unsupportedPackageVersion(found: ProfileStore.Package.currentVersion + 1)),
                "the newer schema version is the reason the import is refused"
            )
        }
        XCTAssertEqual(store.snapshot().document.profiles.count, before.document.profiles.count, "nothing was added")
    }

    /// The boundary: a package at this build's version is still accepted, so the guard refuses
    /// only the future, not the present.
    func testAPackageAtTheCurrentVersionImportsNormally() throws {
        let store = try seededStore()
        let package = try store.exportPackage(profileID: "sampleorg-team")
        let result = try store.importProfile(package)
        XCTAssertNotNil(result.snapshot.document.profile(id: result.importedID))
    }

    // MARK: - Validation

    func testDocumentsThatCannotBeRenderedAreRejectedWhole() throws {
        let store = store()
        let base = store.snapshot()
        _ = try store.applyProfiles(base.document, expectedRevision: base.revision)
        let current = store.snapshot()

        let pinned = (0..<4).map { index in
            SavedViewDefinition(
                id: "v\(index)",
                name: "V\(index)",
                kind: .search,
                display: ViewDisplay(pinned: true)
            )
        }
        var overPinned = current.document
        overPinned.profiles[0].views = pinned
        XCTAssertThrowsError(try store.applyProfiles(overPinned, expectedRevision: current.revision))

        var duplicate = current.document
        duplicate.profiles = [
            Profile(id: "same", name: "A", kind: .personal),
            Profile(id: "same", name: "B", kind: .personal),
        ]
        XCTAssertThrowsError(try store.applyProfiles(duplicate, expectedRevision: current.revision))

        var personalWithTeam = current.document
        personalWithTeam.profiles[0].teamContext = TeamContext(memberSource: .manual, members: [TeamMemberEntry(login: "x")])
        XCTAssertThrowsError(try store.applyProfiles(personalWithTeam, expectedRevision: current.revision))
    }

    func testTeamProfileMayLeaveTheHandWrittenRosterEmptyButManualMayNot() throws {
        let store = store()
        var document = ProfilesDocument(
            activeProfileID: "team",
            profiles: [
                Profile(
                    id: "team",
                    name: "Team",
                    kind: .team,
                    teamContext: TeamContext(memberSource: .githubTeam, githubTeam: GitHubTeamCache(org: "SampleOrg", slug: "core"))
                )
            ]
        )
        XCTAssertNoThrow(try store.applyProfiles(document, expectedRevision: 0))

        var manual = store.snapshot().document
        manual.profiles[0].teamContext = TeamContext(memberSource: .manual)
        XCTAssertThrowsError(try store.applyProfiles(manual, expectedRevision: store.revision())) { error in
            guard case ProfilesStoreError.invalidProfile(let violations) = error else {
                return XCTFail("expected violations, got \(error)")
            }
            XCTAssertTrue(violations.contains(.manualRosterIsEmpty("team")))
        }
    }

    // MARK: - Create and edit (#52)

    func testCreateAddsAProfileWithoutTouchingTheActiveOne() throws {
        let store = try seededStore()
        let before = store.snapshot()

        let snapshot = try store.createProfile(
            ProfileDraft(id: "side-project", name: "Side project", kind: .personal),
            expectedRevision: before.revision
        )

        XCTAssertEqual(snapshot.document.profiles.count, before.document.profiles.count + 1)
        XCTAssertEqual(snapshot.activeProfileID, before.activeProfileID, "creating never switches")
        let created = try XCTUnwrap(snapshot.document.profile(id: "side-project"))
        // The same built-in set a first-run personal profile gets: the reading paths use
        // `profile.views` directly, so an empty list would hide Mentions and its siblings.
        XCTAssertEqual(created.views, BuiltinViews.normalized([]))
        XCTAssertTrue(created.views.contains { $0.id == BuiltinViews.mentionsID })
        XCTAssertLessThanOrEqual(created.pinnedViewCount, Profile.maxPinnedViews)
        XCTAssertNil(created.teamContext)
        XCTAssertEqual(created.createdAt, now, "the store owns the timestamp")
        XCTAssertEqual(
            snapshot.document.profile(id: "sampleorg-team"),
            before.document.profile(id: "sampleorg-team"),
            "the profiles already on disk are untouched"
        )
    }

    /// A team profile carries a hand-written roster, and the store rejects an empty one: a creation
    /// that asked for a team without naming anybody is refused whole, not stored half-formed.
    func testCreateTeamProfileRequiresAMember() throws {
        let store = try seededStore()
        let before = store.snapshot()

        XCTAssertThrowsError(
            try store.createProfile(
                ProfileDraft(id: "team-b", name: "Team B", kind: .team),
                expectedRevision: before.revision
            )
        ) { error in
            guard case ProfilesStoreError.invalidProfile(let violations) = error else {
                return XCTFail("expected violations, got \(error)")
            }
            XCTAssertTrue(violations.contains(.manualRosterIsEmpty("team-b")))
        }
        XCTAssertEqual(store.snapshot(), before, "a refused creation writes nothing")

        let snapshot = try store.createProfile(
            ProfileDraft(id: "team-b", name: "Team B", kind: .team, members: ["octocat"]),
            expectedRevision: before.revision
        )
        XCTAssertEqual(
            snapshot.document.profile(id: "team-b")?.teamContext?.members,
            [TeamMemberEntry(login: "octocat")]
        )
    }

    func testCreateRejectsADuplicateIdentifierOrName() throws {
        let store = try seededStore()
        let revision = store.revision()

        XCTAssertThrowsError(
            try store.createProfile(
                ProfileDraft(id: "sampleorg-team", name: "Another team", kind: .personal),
                expectedRevision: revision
            )
        ) { error in
            guard case ProfilesStoreError.invalidProfile(let violations) = error else {
                return XCTFail("expected violations, got \(error)")
            }
            XCTAssertTrue(violations.contains(.duplicateIdentifier("sampleorg-team")))
        }
        XCTAssertThrowsError(
            try store.createProfile(
                ProfileDraft(id: "new-id", name: "SampleOrg team", kind: .personal),
                expectedRevision: revision
            )
        ) { error in
            guard case ProfilesStoreError.invalidProfile(let violations) = error else {
                return XCTFail("expected violations, got \(error)")
            }
            XCTAssertTrue(violations.contains(.duplicateName("SampleOrg team")))
        }
    }

    func testCreateOnAStaleRevisionWritesNothing() throws {
        let store = try seededStore()
        let before = store.snapshot()

        XCTAssertThrowsError(
            try store.createProfile(
                ProfileDraft(id: "side-project", name: "Side project", kind: .personal),
                expectedRevision: before.revision - 1
            )
        ) { error in
            guard case ProfilesStoreError.revisionConflict = error else {
                return XCTFail("expected a conflict, got \(error)")
            }
        }
        XCTAssertEqual(store.snapshot(), before)
    }

    func testCreateProfileConfigurationPersistsCompleteViewsAndUnconfiguredTeam() throws {
        let store = try seededStore()
        let before = store.snapshot()
        let releaseView = SavedViewDefinition(
            id: "release-watch",
            name: "Release Watch",
            icon: "tag",
            kind: .milestone,
            source: SavedViewSource(milestone: MilestoneBinding(repo: "SampleOrg/sampleorg", title: "Next", number: 42)),
            refreshPolicy: ViewRefreshPolicy(mode: .background, intervalSeconds: 600, maxItems: 80)
        )
        let configuration = ProfileCreationConfiguration(
            id: "team-delivery",
            name: "Team Delivery",
            kind: .team,
            icon: "person.3",
            accent: "#0f0",
            views: [releaseView],
            badgePolicy: BadgePolicy(includeViewIds: ["release-watch"], countMode: .blockedOnly),
            defaultBlockerRules: BlockerRules(staleHours: 72, unassignedReviewHours: 36),
            notificationMode: .focusMute,
            inactiveBehavior: InactiveBehavior(
                polling: .continue,
                badge: .include,
                notifications: .allow
            ),
            teamContext: TeamContext(memberSource: .githubTeam)
        )

        let written = try store.createProfile(configuration, expectedRevision: before.revision)
        let created = try XCTUnwrap(store.snapshot().document.profile(id: "team-delivery"))
        XCTAssertEqual(created, written.document.profile(id: "team-delivery"))
        XCTAssertEqual(created.kind, .team)
        XCTAssertEqual(created.teamContext, TeamContext(memberSource: .githubTeam))
        XCTAssertEqual(created.badgePolicy, configuration.badgePolicy)
        XCTAssertEqual(created.defaultBlockerRules, configuration.defaultBlockerRules)
        XCTAssertEqual(created.notificationMode, .focusMute)
        XCTAssertEqual(created.inactiveBehavior, configuration.inactiveBehavior)
        XCTAssertEqual(created.views.first { $0.id == "release-watch" }, releaseView)

        var edit = ProfileEditTransaction.draft(for: created, revision: written.revision)
        edit.basics.name = "Team Delivery Updated"
        let outcome = try ProfileEditTransaction.save(edit, store: store)
        let reread = try XCTUnwrap(outcome.written.document.profile(id: "team-delivery"))
        XCTAssertEqual(outcome.before, written.revision)
        XCTAssertEqual(outcome.after, outcome.written.revision)
        XCTAssertEqual(reread.name, "Team Delivery Updated")
        XCTAssertEqual(reread.teamContext, TeamContext(memberSource: .githubTeam))
    }

    func testUnifiedProfileEditCommitsEverySectionAndPreservesTeamOverrides() throws {
        let store = try seededStore()
        var document = store.snapshot().document
        let view = SavedViewDefinition(
            id: "release",
            name: "Release",
            kind: .search,
            refreshPolicy: ViewRefreshPolicy(mode: .background, intervalSeconds: 300, maxItems: 40)
        )
        var context = try XCTUnwrap(document.profile(id: "sampleorg-team")).teamContext
        context?.memberOverrides["octocat"] = MemberOverride(displayName: "Octo", slaHours: 36)
        document.profiles[1].views = [view]
        document.profiles[1].teamContext = context
        document.profiles[1].badgePolicy = BadgePolicy(includeViewIds: ["release"], countMode: .allOpen)
        let seeded = try store.applyProfiles(document, expectedRevision: store.revision())
        let target = try XCTUnwrap(seeded.document.profile(id: "sampleorg-team"))
        let other = try XCTUnwrap(seeded.document.profile(id: "personal-default"))
        var draft = ProfileEditTransaction.draft(for: target, revision: seeded.revision)
        XCTAssertEqual(ProfileEditTransaction.dirty(draft, against: target), .clean)

        draft.basics.name = "Gateway Team"
        draft.basics.accent = "#123456"
        draft.team?.context.members.append(TeamMemberEntry(login: "new-member"))
        draft.views[0].refreshPolicy = ViewRefreshPolicy(mode: .background, intervalSeconds: 900, maxItems: 90)
        draft.advanced.badgePolicy = BadgePolicy(includeViewIds: ["release"], countMode: .blockedOnly)
        draft.advanced.inactiveBehavior = InactiveBehavior(polling: .continue, badge: .include, notifications: .allow)
        draft.advanced.defaultBlockerRules = BlockerRules(staleHours: 96, allowReadyWithoutReview: true)

        XCTAssertEqual(
            ProfileEditTransaction.dirty(draft, against: target),
            .dirty([.basics, .team, .views, .advanced])
        )
        let outcome = try ProfileEditTransaction.save(draft, store: store)
        let updated = try XCTUnwrap(outcome.written.document.profile(id: "sampleorg-team"))

        XCTAssertEqual(updated.name, "Gateway Team")
        XCTAssertEqual(updated.accent, "#123456")
        XCTAssertEqual(updated.views[0].refreshPolicy.intervalSeconds, 900)
        XCTAssertEqual(updated.badgePolicy?.countMode, .blockedOnly)
        XCTAssertEqual(updated.inactiveBehavior, draft.advanced.inactiveBehavior)
        XCTAssertEqual(updated.defaultBlockerRules, draft.advanced.defaultBlockerRules)
        XCTAssertEqual(updated.teamContext?.members.map(\.login), ["octocat", "hubot", "new-member"])
        XCTAssertEqual(updated.teamContext?.memberOverrides["octocat"], MemberOverride(displayName: "Octo", slaHours: 36))
        XCTAssertEqual(outcome.written.document.profile(id: "personal-default"), other)
    }

    func testUnifiedEditConflictAndDeletedTargetLeaveDraftAndFileUntouched() throws {
        let store = try seededStore()
        let original = try XCTUnwrap(store.snapshot().document.profile(id: "sampleorg-team"))
        var draft = ProfileEditTransaction.draft(for: original, revision: store.revision())
        draft.basics.name = "Draft name"
        draft.views.append(SavedViewDefinition(id: "draft-view", name: "Draft", kind: .search))
        draft.advanced.defaultBlockerRules.staleHours = 72
        let retainedDraft = draft

        _ = try store.updateProfile(
            id: "sampleorg-team",
            draft: ProfileDraft(id: "sampleorg-team", name: "External name", kind: .team),
            expectedRevision: store.revision()
        )
        let bytesAfterExternalWrite = try XCTUnwrap(fileBytes())
        XCTAssertThrowsError(try ProfileEditTransaction.save(draft, store: store)) { error in
            guard case ProfilesStoreError.revisionConflict = error else {
                return XCTFail("expected a revision conflict, got \(error)")
            }
        }
        XCTAssertEqual(draft, retainedDraft)
        XCTAssertEqual(try XCTUnwrap(fileBytes()), bytesAfterExternalWrite)

        let latest = store.snapshot()
        let deletedTarget = try XCTUnwrap(latest.document.profile(id: "sampleorg-team"))
        var withoutTarget = latest.document
        withoutTarget.profiles.removeAll { $0.id == "sampleorg-team" }
        withoutTarget.activeProfileID = "personal-default"
        _ = try store.applyProfiles(withoutTarget, expectedRevision: latest.revision)
        let bytesAfterDeletion = try XCTUnwrap(fileBytes())
        // A form opened before the deletion still holds the revision from before it: the store's
        // CAS refuses it first, and the file stays exactly as the deletion left it.
        var staleAfterDeletion = ProfileEditTransaction.draft(for: deletedTarget, revision: latest.revision)
        staleAfterDeletion.basics.accent = "#abcdef"
        let retainedStaleDraft = staleAfterDeletion
        XCTAssertThrowsError(try ProfileEditTransaction.save(staleAfterDeletion, store: store)) { error in
            guard case ProfilesStoreError.revisionConflict = error else {
                return XCTFail("expected a revision conflict, got \(error)")
            }
        }
        XCTAssertEqual(staleAfterDeletion, retainedStaleDraft)
        XCTAssertEqual(try XCTUnwrap(fileBytes()), bytesAfterDeletion)

        // The deletion moved the revision, so a form holding the old one is refused as a conflict
        // before its draft is even read. A save that carries the current revision but still names
        // the deleted profile is the store's own unknown-target refusal.
        var deletedDraft = ProfileEditTransaction.draft(for: deletedTarget, revision: store.revision())
        deletedDraft.basics.accent = "#abcdef"
        let retainedDeletedDraft = deletedDraft

        XCTAssertThrowsError(try ProfileEditTransaction.save(deletedDraft, store: store)) { error in
            guard case ProfilesStoreError.unknownProfile("sampleorg-team") = error else {
                return XCTFail("expected the target deletion, got \(error)")
            }
        }
        XCTAssertEqual(deletedDraft, retainedDeletedDraft)
        XCTAssertEqual(try XCTUnwrap(fileBytes()), bytesAfterDeletion)
    }

    func testBlockerRulePresetsOnlyReplaceTheTwoHoursFields() {
        let custom = BlockerRules(
            staleHours: 100,
            unassignedReviewHours: 80,
            treatDraftAsBlocked: true,
            excludeWeekendsForStaleness: false,
            ignoreBotOnlyThreads: false,
            treatOptionalCIFailureAsBlocked: true,
            allowReadyWithoutReview: true
        )

        XCTAssertEqual(ProfileEditTransaction.rules(for: .relaxed, current: custom), BlockerRules(
            staleHours: 48,
            unassignedReviewHours: 48,
            treatDraftAsBlocked: true,
            excludeWeekendsForStaleness: false,
            ignoreBotOnlyThreads: false,
            treatOptionalCIFailureAsBlocked: true,
            allowReadyWithoutReview: true
        ))
        XCTAssertEqual(ProfileEditTransaction.rules(for: .standard, current: custom).staleHours, 24)
        XCTAssertEqual(ProfileEditTransaction.rules(for: .standard, current: custom).unassignedReviewHours, 24)
        XCTAssertEqual(ProfileEditTransaction.rules(for: .releaseWatch, current: custom).staleHours, 12)
        XCTAssertEqual(ProfileEditTransaction.rules(for: .releaseWatch, current: custom).unassignedReviewHours, 12)
        XCTAssertTrue(ProfileEditTransaction.rules(for: .releaseWatch, current: custom).treatOptionalCIFailureAsBlocked)
        XCTAssertTrue(ProfileEditTransaction.rules(for: .releaseWatch, current: custom).allowReadyWithoutReview)
        XCTAssertFalse(ProfileEditTransaction.rules(for: .releaseWatch, current: custom).excludeWeekendsForStaleness)
        XCTAssertFalse(ProfileEditTransaction.rules(for: .releaseWatch, current: custom).ignoreBotOnlyThreads)
        XCTAssertTrue(ProfileEditTransaction.rules(for: .releaseWatch, current: custom).treatDraftAsBlocked)
    }

    /// An edit changes the fields a draft owns and nothing else: views, roster, kind and badge
    /// policy stay as they were, so renaming a team profile cannot drop its curated setup.
    func testUpdateKeepsEverythingTheDraftDoesNotOwn() throws {
        let store = try seededStore()
        var document = store.snapshot().document
        let view = SavedViewDefinition(id: "mine", name: "Mine", kind: .search)
        document.profiles[1].views = [view]
        document.profiles[1].badgePolicy = BadgePolicy(includeViewIds: ["mine"], countMode: .default)
        let withViews = try store.applyProfiles(document, expectedRevision: store.revision())
        let original = try XCTUnwrap(withViews.document.profile(id: "sampleorg-team"))

        let snapshot = try store.updateProfile(
            id: "sampleorg-team",
            draft: ProfileDraft(
                id: "sampleorg-team",
                name: "Demo Gateway",
                kind: .personal,   // ignored: an edit cannot change the kind
                icon: "bolt",
                accent: "#0f0",
                notificationMode: .focusMute
            ),
            expectedRevision: withViews.revision
        )

        let edited = try XCTUnwrap(snapshot.document.profile(id: "sampleorg-team"))
        XCTAssertEqual(edited.name, "Demo Gateway")
        XCTAssertEqual(edited.icon, "bolt")
        XCTAssertEqual(edited.accent, "#0f0")
        XCTAssertEqual(edited.notificationMode, .focusMute)
        XCTAssertEqual(edited.kind, original.kind)
        XCTAssertEqual(edited.views, original.views)
        XCTAssertEqual(edited.badgePolicy, original.badgePolicy)
        XCTAssertEqual(edited.teamContext, original.teamContext)
        XCTAssertEqual(edited.createdAt, original.createdAt)

        // Persistence, not just the returned snapshot: a store that never saw this instance reads
        // the edit back from the file.
        let reopened = self.store().snapshot().document.profile(id: "sampleorg-team")
        XCTAssertEqual(reopened?.name, "Demo Gateway")
        XCTAssertEqual(reopened?.views, original.views)
    }

    func testUpdateOnAStaleRevisionWritesNothing() throws {
        let store = try seededStore()
        let before = store.snapshot()

        XCTAssertThrowsError(
            try store.updateProfile(
                id: "sampleorg-team",
                draft: ProfileDraft(id: "sampleorg-team", name: "Demo Gateway", kind: .team),
                expectedRevision: before.revision - 1
            )
        ) { error in
            guard case ProfilesStoreError.revisionConflict = error else {
                return XCTFail("expected a conflict, got \(error)")
            }
        }
        XCTAssertEqual(store.snapshot(), before)
    }

    func testUpdateRefusesANameAnotherProfileAlreadyUses() throws {
        let store = try seededStore()
        let before = store.snapshot()

        XCTAssertThrowsError(
            try store.updateProfile(
                id: "sampleorg-team",
                draft: ProfileDraft(id: "sampleorg-team", name: "Personal", kind: .team),
                expectedRevision: before.revision
            )
        ) { error in
            guard case ProfilesStoreError.invalidProfile(let violations) = error else {
                return XCTFail("expected violations, got \(error)")
            }
            XCTAssertTrue(violations.contains(.duplicateName("Personal")))
        }
        XCTAssertEqual(store.snapshot(), before)
    }

    /// A form shows the whole list; its own row is not a name collision. Passing every profile to
    /// `editViolations` must not make an unchanged name look taken — only another profile's name.
    func testEditViolationsIgnoreTheProfileBeingEdited() throws {
        let store = try seededStore()
        let profiles = store.snapshot().document.profiles
        let target = try XCTUnwrap(profiles.first { $0.id == "sampleorg-team" })

        let unchanged = ProfileDraft(id: target.id, name: target.name, kind: target.kind)
        XCTAssertEqual(unchanged.editViolations(against: profiles), [])

        let taken = ProfileDraft(id: target.id, name: "Personal", kind: target.kind)
        XCTAssertEqual(taken.editViolations(against: profiles), [.duplicateName("Personal")])
    }

    /// Two profiles written before names were kept apart may share one. Changing only an accent
    /// must save: the name is not being touched, so it is not a new collision.
    func testAnEditSavesWhenALegacyDuplicateNameIsLeftAlone() throws {
        let store = store()
        let legacy = ProfilesDocument(
            activeProfileID: "one",
            profiles: [
                Profile(id: "one", name: "SampleOrg", kind: .personal, accent: "#111"),
                Profile(id: "two", name: "SampleOrg", kind: .personal, accent: "#222"),
            ]
        )
        let seeded = try store.applyProfiles(legacy, expectedRevision: 0)

        let snapshot = try store.updateProfile(
            id: "two",
            draft: ProfileDraft(id: "two", name: "SampleOrg", kind: .personal, accent: "#0f0"),
            expectedRevision: seeded.revision
        )

        XCTAssertEqual(snapshot.document.profile(id: "two")?.accent, "#0f0")
        XCTAssertEqual(snapshot.document.profile(id: "one")?.name, "SampleOrg")
    }

    /// The row an edit changes comes from the id the store was asked to edit, so a draft carrying
    /// somebody else's id must not lend that row's name an exemption: renaming `one` to `two`'s
    /// name is a collision even when the draft says it is `two`.
    func testAnEditCannotBorrowAnExemptionFromAForeignDraftIdentifier() throws {
        let store = store()
        let seeded = try store.applyProfiles(
            ProfilesDocument(
                activeProfileID: "one",
                profiles: [
                    Profile(id: "one", name: "One", kind: .personal),
                    Profile(id: "two", name: "Two", kind: .personal),
                ]
            ),
            expectedRevision: 0
        )

        XCTAssertThrowsError(
            try store.updateProfile(
                id: "one",
                draft: ProfileDraft(id: "two", name: "Two", kind: .personal),
                expectedRevision: seeded.revision
            )
        ) { error in
            guard case ProfilesStoreError.invalidProfile(let violations) = error else {
                return XCTFail("expected violations, got \(error)")
            }
            XCTAssertTrue(violations.contains(.duplicateName("Two")))
        }
        XCTAssertEqual(store.snapshot(), seeded, "a refused edit writes nothing")

        // The same rule for the message: an invalid name is reported against the row being edited,
        // not against whichever id the draft happened to carry.
        XCTAssertThrowsError(
            try store.updateProfile(
                id: "one",
                draft: ProfileDraft(id: "two", name: " ", kind: .personal),
                expectedRevision: seeded.revision
            )
        ) { error in
            guard case ProfilesStoreError.invalidProfile(let violations) = error else {
                return XCTFail("expected violations, got \(error)")
            }
            XCTAssertTrue(violations.contains(.invalidName("one")))
        }
    }

    /// The identifier and the name collide independently: a package whose id is free but whose
    /// name is already in the list must still come in with a different name, or the list shows two
    /// identical names and nobody can tell them apart.
    func testImportRenamesWhenOnlyTheNameCollides() throws {
        let store = try seededStore()
        let source = try XCTUnwrap(store.snapshot().document.profile(id: "sampleorg-team"))
        var renamed = source
        renamed.id = "sampleorg-team-copy"
        renamed.name = "SampleOrg team"
        let package = ProfileStore.Package(
            schemaVersion: ProfileStore.Package.currentVersion,
            exportedAt: now,
            sourceProfileID: renamed.id,
            profile: ProfileStore.Package.Payload(renamed)
        )

        let result = try store.importProfile(try ProfilesCodec.encode(package))

        XCTAssertEqual(result.importedID, "sampleorg-team-copy", "the id was free, so it keeps it")
        XCTAssertEqual(
            result.snapshot.document.profile(id: "sampleorg-team-copy")?.name,
            "SampleOrg team (2)",
            "the name was taken, so it is made unique"
        )
        XCTAssertEqual(
            result.snapshot.document.profile(id: "sampleorg-team")?.name,
            "SampleOrg team",
            "the existing profile keeps its name"
        )
    }

    // MARK: - Duplicate and delete transactions

    private func richProfile(id: String, name: String) -> Profile {
        Profile(
            id: id,
            name: name,
            kind: .team,
            icon: "flag.fill",
            accent: "#34c759",
            views: [
                SavedViewDefinition(
                    id: "triaged",
                    name: "Triaged",
                    icon: "tray",
                    kind: .search,
                    scope: .teamImported,
                    source: SavedViewSource(query: "is:open org:sampleorg"),
                    display: ViewDisplay(pinned: true),
                    refreshPolicy: ViewRefreshPolicy(mode: .background, intervalSeconds: 900, maxItems: 20)
                ),
                SavedViewDefinition(id: "later", name: "Later", kind: .search),
            ],
            badgePolicy: BadgePolicy(includeViewIds: ["triaged"], countMode: .blockedOnly),
            defaultBlockerRules: BlockerRules(staleHours: 72, allowReadyWithoutReview: true),
            notificationMode: .focusMute,
            inactiveBehavior: InactiveBehavior(polling: .continue, badge: .include, notifications: .allow),
            teamContext: TeamContext(
                memberSource: .hybrid,
                members: [TeamMemberEntry(login: "octocat"), TeamMemberEntry(login: "hubot")],
                memberOverrides: ["octocat": MemberOverride(displayName: "Octo", slaHours: 8)],
                githubTeam: GitHubTeamCache(
                    org: "sampleorg",
                    slug: "core",
                    lastSyncedAt: now.addingTimeInterval(-600),
                    logins: ["octocat", "hubot"]
                ),
                loadThresholds: LoadThresholds(overdueReviewHours: 12, busyOpenReviews: 4),
                ciCommonCauseThreshold: 5,
                nudgeTemplate: "hey @{login} ({repo}#{number})"
            )
        )
    }

    private func seededTransactionStore(active: String = "sampleorg-team") throws -> ProfileStore {
        let store = store()
        let document = ProfilesDocument(
            activeProfileID: active,
            profiles: [
                Profile(id: ProfilesDocument.defaultProfileID, name: "Personal", kind: .personal),
                richProfile(id: "sampleorg-team", name: "SampleOrg team"),
                Profile(id: "spare", name: "Spare", kind: .personal),
            ]
        )
        _ = try store.applyProfiles(document, expectedRevision: 0)
        return store
    }

    func testDuplicateCopiesEveryConfiguredFieldAndLeavesTheActivePointerAlone() throws {
        let store = try seededTransactionStore(active: "sampleorg-team")
        let before = store.snapshot()
        let source = try XCTUnwrap(before.document.profile(id: "sampleorg-team"))

        let result = try store.duplicateProfile(id: "sampleorg-team", expectedRevision: before.revision)

        XCTAssertEqual(result.duplicatedID, "sampleorg-team-copy")
        XCTAssertEqual(result.snapshot.activeProfileID, "sampleorg-team", "a copy is never activated unasked")
        XCTAssertEqual(store.snapshot().activeProfileID, "sampleorg-team")
        XCTAssertEqual(result.snapshot.document.profiles.map(\.id), ["personal-default", "sampleorg-team", "spare", "sampleorg-team-copy"])
        XCTAssertEqual(result.snapshot.document.profile(id: "sampleorg-team"), source, "the source is untouched")

        var landedSource = source
        landedSource.createdAt = nil
        landedSource.updatedAt = nil
        var copy = try XCTUnwrap(result.snapshot.document.profile(id: "sampleorg-team-copy"))
        XCTAssertEqual(copy.name, "SampleOrg team copy")
        XCTAssertEqual(copy.createdAt, now)
        XCTAssertEqual(copy.updatedAt, now)
        copy.id = source.id
        copy.name = source.name
        copy.createdAt = nil
        copy.updatedAt = nil
        XCTAssertEqual(copy, landedSource, "every configured field survives the copy")
        XCTAssertEqual(ProfileStore(directory: directory, clock: { self.now }).snapshot(), result.snapshot)
    }

    func testDuplicateCarriesUnknownFieldsWithTheCopiedProfile() throws {
        try writeFileWithUnknownFieldsNested()
        let store = store()
        let before = store.snapshot()
        XCTAssertFalse(before.extras.isEmpty)

        let result = try store.duplicateProfile(id: "kept", expectedRevision: before.revision)
        let object = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: XCTUnwrap(fileBytes())) as? [String: Any]
        )
        let profiles = try XCTUnwrap(object["profiles"] as? [[String: Any]])
        let source = try XCTUnwrap(profiles.first { $0["id"] as? String == "kept" })
        let copy = try XCTUnwrap(profiles.first { $0["id"] as? String == result.duplicatedID })

        XCTAssertEqual(source["futureProfileField"] as? String, "kept")
        XCTAssertEqual(copy["futureProfileField"] as? String, "kept")
        XCTAssertEqual((source["teamContext"] as? [String: Any])?["futureMemberField"] as? Int, 7)
        XCTAssertEqual((copy["teamContext"] as? [String: Any])?["futureMemberField"] as? Int, 7)
        XCTAssertNotNil(object["futureTopLevel"], "document-level unknown data remains single and unchanged")
    }

    func testRepeatedDuplicatesKeepBothIdentifierAndNameUnique() throws {
        let store = try seededTransactionStore()
        let firstSnapshot = store.snapshot()
        let first = try store.duplicateProfile(id: "sampleorg-team", expectedRevision: firstSnapshot.revision)
        let second = try store.duplicateProfile(id: "sampleorg-team", expectedRevision: first.snapshot.revision)
        let fromCopy = try store.duplicateProfile(id: "sampleorg-team-copy", expectedRevision: second.snapshot.revision)

        XCTAssertEqual(first.duplicatedID, "sampleorg-team-copy")
        XCTAssertEqual(second.duplicatedID, "sampleorg-team-copy-2")
        XCTAssertEqual(second.snapshot.document.profile(id: "sampleorg-team-copy-2")?.name, "SampleOrg team copy (2)")
        XCTAssertEqual(fromCopy.duplicatedID, "sampleorg-team-copy-copy")
        XCTAssertEqual(fromCopy.snapshot.document.profile(id: "sampleorg-team-copy-copy")?.name, "SampleOrg team copy copy")
        let ids = fromCopy.snapshot.document.profiles.map(\.id)
        let names = fromCopy.snapshot.document.profiles.map(\.name)
        XCTAssertEqual(Set(ids).count, ids.count)
        XCTAssertEqual(Set(names).count, names.count)
    }

    func testDuplicatesOfMaximumLengthProfilesStayValidAndUnique() throws {
        let store = store()
        let longID = "a" + String(repeating: "b", count: Profile.maxIdentifierLength - 1)
        let longName = "Team " + String(repeating: "x", count: Profile.nameLengthRange.upperBound - 5)
        XCTAssertTrue(Profile(id: longID, name: longName, kind: .personal).isValidIdentifier)
        XCTAssertTrue(Profile(id: longID, name: longName, kind: .personal).isValidName)
        _ = try store.applyProfiles(
            ProfilesDocument(activeProfileID: longID, profiles: [
                Profile(id: longID, name: longName, kind: .personal)
            ]),
            expectedRevision: 0
        )

        let first = try store.duplicateProfile(id: longID, expectedRevision: store.revision())
        let second = try store.duplicateProfile(id: first.duplicatedID, expectedRevision: first.snapshot.revision)

        for id in [first.duplicatedID, second.duplicatedID] {
            let profile = try XCTUnwrap(second.snapshot.document.profile(id: id))
            XCTAssertTrue(profile.isValidIdentifier, "\(id) must still match the identifier pattern")
            XCTAssertLessThanOrEqual(id.count, Profile.maxIdentifierLength)
            XCTAssertTrue(profile.isValidName, "\(profile.name) must fit the name limit")
            XCTAssertLessThanOrEqual(profile.name.count, Profile.nameLengthRange.upperBound)
            XCTAssertNotEqual(profile.id, longID)
            XCTAssertNotEqual(profile.name, longName)
        }
        XCTAssertNotEqual(first.duplicatedID, second.duplicatedID)
        XCTAssertNotEqual(
            first.snapshot.document.profile(id: first.duplicatedID)?.name,
            second.snapshot.document.profile(id: second.duplicatedID)?.name
        )
        XCTAssertEqual(Set(second.snapshot.document.profiles.map(\.id)).count, 3)
        XCTAssertEqual(Set(second.snapshot.document.profiles.map(\.name)).count, 3)
    }

    func testDeleteInactiveProfileLeavesAHealthyActivePointerAlone() throws {
        let store = try seededTransactionStore(active: "sampleorg-team")
        let before = store.snapshot()

        let deleted = try store.deleteProfile(id: "spare", expectedRevision: before.revision)

        XCTAssertEqual(deleted.activeProfileID, "sampleorg-team")
        XCTAssertEqual(deleted.document.profiles.map(\.id), ["personal-default", "sampleorg-team"])
        XCTAssertNil(deleted.document.profile(id: "spare"))
        XCTAssertEqual(store.snapshot(), deleted)
        XCTAssertNotEqual(deleted.revision, before.revision)
        XCTAssertEqual(deleted.document.profile(id: "sampleorg-team")?.updatedAt, before.document.profile(id: "sampleorg-team")?.updatedAt)
    }

    func testDeletingTheActiveProfileSwitchesToPersonalDefaultInOneWrite() throws {
        let store = try seededTransactionStore(active: "sampleorg-team")
        let before = store.snapshot()

        let deleted = try store.deleteProfile(id: "sampleorg-team", expectedRevision: before.revision)

        XCTAssertEqual(deleted.activeProfileID, ProfilesDocument.defaultProfileID)
        XCTAssertEqual(deleted.document.profiles.map(\.id), ["personal-default", "spare"])
        XCTAssertEqual(store.snapshot(), deleted, "the returned snapshot is the single committed state")
        XCTAssertEqual(store.snapshot().revision, deleted.revision, "no second write is needed to activate")
        let onDisk = try ProfilesCodec.decode(try XCTUnwrap(fileBytes()))
        XCTAssertEqual(onDisk.activeProfileID, ProfilesDocument.defaultProfileID)
    }

    func testDeletingTheActiveProfileWhenTheDefaultIsMissingRepairsTheDocumentInTheSameWrite() throws {
        let store = store()
        let written = try store.applyProfiles(
            ProfilesDocument(
                activeProfileID: "team",
                profiles: [
                    Profile(id: "team", name: "Team", kind: .team, teamContext: TeamContext(memberSource: .manual, members: [TeamMemberEntry(login: "octocat")])),
                    Profile(id: "other", name: "Other", kind: .personal),
                ]
            ),
            expectedRevision: 0
        )

        let deleted = try store.deleteProfile(id: "team", expectedRevision: written.revision)

        XCTAssertEqual(deleted.activeProfileID, ProfilesDocument.defaultProfileID)
        XCTAssertEqual(deleted.document.profiles.map(\.id), [ProfilesDocument.defaultProfileID, "other"])
        let defaultProfile = try XCTUnwrap(deleted.document.profile(id: ProfilesDocument.defaultProfileID))
        XCTAssertEqual(defaultProfile.kind, .personal)
        XCTAssertTrue(defaultProfile.isValidIdentifier)
        XCTAssertTrue(defaultProfile.isValidName)
        XCTAssertEqual(defaultProfile.name, ProfilesDocument.defaultProfileName,
                       "the repaired default carries the English seed name")
        XCTAssertEqual(defaultProfile.views, BuiltinViews.normalized([]), "the repaired default has the same built-in views as first-run migration")
        XCTAssertEqual(store.snapshot(), deleted)
        _ = try store.deleteProfile(id: "other", expectedRevision: deleted.revision)
        XCTAssertEqual(store.snapshot().document.profiles.map(\.id), [ProfilesDocument.defaultProfileID])
    }

    func testDeletingTheOnlyProfileLeavesAPersonalDefaultRatherThanAnEmptyDocument() throws {
        let store = store()
        let written = try store.applyProfiles(
            ProfilesDocument(
                activeProfileID: "team",
                profiles: [Profile(id: "team", name: "Team", kind: .personal)]
            ),
            expectedRevision: 0
        )

        let deleted = try store.deleteProfile(id: "team", expectedRevision: written.revision)

        XCTAssertEqual(deleted.document.profiles.map(\.id), [ProfilesDocument.defaultProfileID])
        XCTAssertEqual(deleted.activeProfileID, ProfilesDocument.defaultProfileID)
        XCTAssertEqual(store.snapshot(), deleted)
    }

    func testDeleteRefusesTheDefaultUnknownTargetReadOnlyAndStaleRevisionWithoutWriting() throws {
        let store = try seededTransactionStore(active: "sampleorg-team")
        let before = store.snapshot()
        let bytes = try XCTUnwrap(fileBytes())

        XCTAssertThrowsError(
            try store.deleteProfile(id: ProfilesDocument.defaultProfileID, expectedRevision: before.revision)
        ) { error in
            XCTAssertEqual(error as? ProfilesStoreError, .builtinNotDeletable(ProfilesDocument.defaultProfileID))
        }
        XCTAssertEqual(try XCTUnwrap(fileBytes()), bytes)

        XCTAssertThrowsError(try store.deleteProfile(id: "ghost", expectedRevision: before.revision)) { error in
            XCTAssertEqual(error as? ProfilesStoreError, .unknownProfile("ghost"))
        }
        XCTAssertThrowsError(try store.duplicateProfile(id: "ghost", expectedRevision: before.revision)) { error in
            XCTAssertEqual(error as? ProfilesStoreError, .unknownProfile("ghost"))
        }
        XCTAssertEqual(try XCTUnwrap(fileBytes()), bytes)

        let switched = try store.use(profileID: "spare", expectedRevision: before.revision)
        let afterSwitch = try XCTUnwrap(fileBytes())
        XCTAssertThrowsError(try store.deleteProfile(id: "spare", expectedRevision: before.revision)) { error in
            guard case ProfilesStoreError.revisionConflict(let expected, let actual) = error else {
                return XCTFail("expected a revision conflict, got \(error)")
            }
            XCTAssertEqual(expected, before.revision)
            XCTAssertEqual(actual, switched.revision)
        }
        XCTAssertThrowsError(try store.duplicateProfile(id: "sampleorg-team", expectedRevision: before.revision)) { error in
            guard case ProfilesStoreError.revisionConflict(let expected, let actual) = error else {
                return XCTFail("expected a revision conflict, got \(error)")
            }
            XCTAssertEqual(expected, before.revision)
            XCTAssertEqual(actual, switched.revision)
        }
        XCTAssertEqual(try XCTUnwrap(fileBytes()), afterSwitch, "refused writes leave the newer state intact")

        try Data("not json".utf8).write(to: profilesURL)
        XCTAssertThrowsError(
            try store.deleteProfile(id: "sampleorg-team", expectedRevision: store.snapshot().revision)
        ) { error in
            XCTAssertEqual(error as? ProfilesStoreError, .readOnly)
        }
        XCTAssertThrowsError(
            try store.duplicateProfile(id: "sampleorg-team", expectedRevision: store.snapshot().revision)
        ) { error in
            XCTAssertEqual(error as? ProfilesStoreError, .readOnly)
        }
        XCTAssertEqual(try XCTUnwrap(fileBytes()), Data("not json".utf8))
    }

    // MARK: - Whole-profile apply (#83)

    private func packageData(for profile: Profile, schemaVersion: Int = 2) throws -> Data {
        try ProfilesCodec.encode(
            ProfileStore.Package(
                schemaVersion: schemaVersion,
                exportedAt: now,
                sourceProfileID: profile.id,
                profile: ProfileStore.Package.Payload(profile)
            )
        )
    }

    /// A package edited from the export shape moves every configurable field in one CAS write:
    /// views, roster, blocker rules, notification mode, badge policy and accent. What identifies
    /// the profile — id, kind, store-owned timestamps — and which profile is active stay put.
    func testApplyReplacesTheWholeConfigurationInOneWriteAndKeepsIdentityAndActiveProfile() throws {
        let store = try seededStore()
        let before = store.snapshot()
        XCTAssertEqual(before.activeProfileID, "personal-default")
        var edited = try XCTUnwrap(before.document.profile(id: "sampleorg-team"))
        edited.name = "SampleOrg Platform"
        edited.icon = "🛠"
        edited.accent = "#123456"
        edited.views = [
            SavedViewDefinition(id: "review-queue", name: "Review queue", kind: .search),
            SavedViewDefinition(id: "release-watch", name: "Release watch", kind: .milestone)
        ]
        edited.teamContext = TeamContext(
            memberSource: .manual,
            members: [TeamMemberEntry(login: "alice"), TeamMemberEntry(login: "carol")]
        )
        edited.defaultBlockerRules.staleHours = 12
        edited.notificationMode = .focusMute
        edited.badgePolicy = BadgePolicy(includeViewIds: ["review-queue"], countMode: .default)

        let result = try store.applyProfile(
            packageData(for: edited),
            id: "sampleorg-team",
            expectedRevision: before.revision
        )

        XCTAssertTrue(result.changed)
        XCTAssertNotEqual(result.snapshot.revision, before.revision, "the write moved the revision")
        XCTAssertEqual(result.snapshot.activeProfileID, "personal-default", "apply never switches")
        let landed = try XCTUnwrap(result.snapshot.document.profile(id: "sampleorg-team"))
        XCTAssertEqual(landed.id, "sampleorg-team")
        XCTAssertEqual(landed.kind, .team, "kind is identity")
        XCTAssertEqual(landed.createdAt, before.document.profile(id: "sampleorg-team")?.createdAt)
        XCTAssertEqual(landed.name, "SampleOrg Platform")
        XCTAssertEqual(landed.icon, "🛠")
        XCTAssertEqual(landed.accent, "#123456")
        XCTAssertEqual(landed.views, edited.views)
        XCTAssertEqual(landed.teamContext, edited.teamContext)
        XCTAssertEqual(landed.defaultBlockerRules.staleHours, 12)
        XCTAssertEqual(landed.notificationMode, .focusMute)
        XCTAssertEqual(landed.badgePolicy, edited.badgePolicy)
        XCTAssertEqual(
            result.snapshot.document.profile(id: "personal-default"),
            before.document.profile(id: "personal-default"),
            "the other profile is untouched"
        )
        // What was written is what a fresh store reads back.
        let reread = ProfileStore(directory: directory, clock: { self.now }).snapshot()
        XCTAssertEqual(reread.document.profile(id: "sampleorg-team"), landed)
    }

    /// A dry run runs the lock, the revision check and the whole validation, then stops: the file
    /// is byte-identical, the revision does not move, and the answer is the one a real write would
    /// have given (`changed` true for a difference, false for the same contents).
    func testADryRunValidatesAndReportsChangedWithoutTouchingTheFile() throws {
        let store = try seededStore()
        let before = store.snapshot()
        let bytesBefore = try XCTUnwrap(fileBytes())
        var edited = try XCTUnwrap(before.document.profile(id: "sampleorg-team"))
        edited.name = "SampleOrg Platform"

        let dry = try store.applyProfile(
            packageData(for: edited),
            id: "sampleorg-team",
            expectedRevision: before.revision,
            dryRun: true
        )
        XCTAssertTrue(dry.changed)
        XCTAssertEqual(dry.snapshot.revision, before.revision)
        XCTAssertEqual(try XCTUnwrap(fileBytes()), bytesBefore)
        XCTAssertEqual(store.snapshot().document.profile(id: "sampleorg-team")?.name, "SampleOrg team")

        let unchangedDry = try store.applyProfile(
            packageData(for: try XCTUnwrap(before.document.profile(id: "sampleorg-team"))),
            id: "sampleorg-team",
            expectedRevision: before.revision,
            dryRun: true
        )
        XCTAssertFalse(unchangedDry.changed, "same contents: a real apply would write nothing")
        XCTAssertEqual(try XCTUnwrap(fileBytes()), bytesBefore)
    }

    func testApplyingTheSameContentsWritesNothing() throws {
        let store = try seededStore()
        let before = store.snapshot()
        let bytesBefore = try XCTUnwrap(fileBytes())
        let same = try XCTUnwrap(before.document.profile(id: "sampleorg-team"))

        let result = try store.applyProfile(
            packageData(for: same),
            id: "sampleorg-team",
            expectedRevision: before.revision
        )
        XCTAssertFalse(result.changed)
        XCTAssertEqual(result.snapshot.revision, before.revision)
        XCTAssertEqual(try XCTUnwrap(fileBytes()), bytesBefore)
    }

    /// A stale revision is refused before the package is even looked at: no field moves and the
    /// bytes that are on disk stay exactly as they were.
    func testApplyWithAStaleRevisionConflictsAndLeavesTheFileAlone() throws {
        let store = try seededStore()
        let before = store.snapshot()
        var edited = try XCTUnwrap(before.document.profile(id: "sampleorg-team"))
        edited.name = "SampleOrg Platform"
        let package = try packageData(for: edited)

        // Move the file with an unrelated write: the earlier read is now stale.
        var moved = store.snapshot().document
        moved.profiles[0].name = "Personal renamed"
        _ = try store.applyProfiles(moved, expectedRevision: before.revision)
        let bytesBefore = try XCTUnwrap(fileBytes())

        XCTAssertThrowsError(
            try store.applyProfile(package, id: "sampleorg-team", expectedRevision: before.revision)
        ) { error in
            guard case ProfilesStoreError.revisionConflict(let expected, let actual) = error else {
                return XCTFail("expected a revision conflict, got \(error)")
            }
            XCTAssertEqual(expected, before.revision)
            XCTAssertEqual(actual, store.revision())
        }
        XCTAssertEqual(try XCTUnwrap(fileBytes()), bytesBefore)
        XCTAssertEqual(store.snapshot().document.profile(id: "sampleorg-team")?.name, "SampleOrg team")
    }

    /// A package carries the id it was exported from. Applying it to a different id is refused:
    /// the name and contents describe the source, not the target.
    func testApplyRefusesAPackageBuiltForAnotherProfile() throws {
        let store = try seededStore()
        let before = store.snapshot()
        var other = try XCTUnwrap(before.document.profile(id: "sampleorg-team"))
        other.name = "Renamed"

        XCTAssertThrowsError(
            try store.applyProfile(
                packageData(for: other),
                id: "personal-default",
                expectedRevision: before.revision
            )
        ) { error in
            guard case ProfilesStoreError.importRejected(let violations) = error else {
                return XCTFail("expected an import rejection, got \(error)")
            }
            XCTAssertEqual(
                violations,
                [.identityMismatch(target: "personal-default", package: "sampleorg-team")]
            )
        }
        XCTAssertEqual(store.snapshot().document, before.document)
    }

    /// `kind` is part of what a profile is: a package cannot turn a personal profile into a team
    /// one in place, and the refusal leaves both profiles as they were.
    func testApplyCannotChangeTheKindOfAProfile() throws {
        let store = try seededStore()
        let before = store.snapshot()
        var personal = try XCTUnwrap(before.document.profile(id: "personal-default"))
        personal.kind = .team
        personal.teamContext = TeamContext(
            memberSource: .manual,
            members: [TeamMemberEntry(login: "alice")]
        )

        XCTAssertThrowsError(
            try store.applyProfile(
                packageData(for: personal),
                id: "personal-default",
                expectedRevision: before.revision
            )
        ) { error in
            guard case ProfilesStoreError.invalidProfile(let violations) = error else {
                return XCTFail("expected an invalid profile, got \(error)")
            }
            XCTAssertEqual(
                violations,
                [.kindIsIdentity(id: "personal-default", current: .personal, package: .team)]
            )
        }
        XCTAssertEqual(store.snapshot().document, before.document)
    }

    /// Validation runs for apply exactly as for a save: a package with an invalid view or a name
    /// another profile already uses is refused whole, not written field by field.
    func testApplyRejectsAnInvalidPackageWithoutPartiallyWriting() throws {
        let store = try seededStore()
        let before = store.snapshot()
        let bytesBefore = try XCTUnwrap(fileBytes())
        var edited = try XCTUnwrap(before.document.profile(id: "sampleorg-team"))
        edited.name = "Personal" // taken by personal-default
        edited.views = [SavedViewDefinition(id: "ok-view", name: "OK", kind: .search)]

        XCTAssertThrowsError(
            try store.applyProfile(
                packageData(for: edited),
                id: "sampleorg-team",
                expectedRevision: before.revision
            )
        ) { error in
            guard case ProfilesStoreError.invalidProfile(let violations) = error else {
                return XCTFail("expected an invalid profile, got \(error)")
            }
            XCTAssertTrue(violations.contains(.duplicateName("Personal")), "\(violations)")
        }
        XCTAssertEqual(try XCTUnwrap(fileBytes()), bytesBefore)

        var unreadable = try XCTUnwrap(before.document.profile(id: "sampleorg-team"))
        unreadable.name = "Another"
        let newerSchema = try packageData(for: unreadable, schemaVersion: 3)
        XCTAssertThrowsError(
            try store.applyProfile(newerSchema, id: "sampleorg-team", expectedRevision: before.revision)
        ) { error in
            guard case ProfilesStoreError.importRejected(let violations) = error else {
                return XCTFail("expected an import rejection, got \(error)")
            }
            XCTAssertEqual(violations, [.unsupportedPackageVersion(found: 3)])
        }
        XCTAssertThrowsError(
            try store.applyProfile(Data("not json".utf8), id: "sampleorg-team", expectedRevision: before.revision)
        ) { error in
            XCTAssertEqual(error as? ProfilesStoreError, .importRejected([.unreadablePackage]))
        }
        XCTAssertEqual(try XCTUnwrap(fileBytes()), bytesBefore)
    }

    /// Import is append-only and used to run unguarded (`expectedRevision: nil`). With a revision
    /// it is the same lock and the same compare-and-swap as every other write: a stale pin adds
    /// nothing and leaves the bytes alone.
    func testImportWithAStaleRevisionAddsNothingAndLeavesTheBytesAlone() throws {
        let store = try seededStore()
        let before = store.snapshot()
        let bytesBefore = try XCTUnwrap(fileBytes())
        let package = try store.exportPackage(profileID: "sampleorg-team")

        XCTAssertThrowsError(
            try store.importProfile(package, expectedRevision: before.revision &+ 1)
        ) { error in
            guard case ProfilesStoreError.revisionConflict(let expected, let actual) = error else {
                return XCTFail("expected a revision conflict, got \(error)")
            }
            XCTAssertEqual(expected, before.revision &+ 1)
            XCTAssertEqual(actual, before.revision)
        }
        XCTAssertEqual(store.snapshot().document.profiles.map(\.id), ["personal-default", "sampleorg-team"])
        XCTAssertEqual(try XCTUnwrap(fileBytes()), bytesBefore)

        let accepted = try store.importProfile(package, expectedRevision: before.revision)
        XCTAssertEqual(accepted.importedID, "sampleorg-team-imported")
        XCTAssertEqual(accepted.replacedRevision, before.revision)
        XCTAssertNotEqual(accepted.snapshot.revision, before.revision)
    }
}
