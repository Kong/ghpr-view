import XCTest
@testable import PRDashboard

/// Storage, configuration and comment-template boundaries.
final class PRActivityModelsTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ghpr-activity-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    private func makeStore() -> PRActivityStore {
        PRActivityStore(fileManager: .default, directoryURL: directory)
    }

    private func account(nodeID: String = "MDQ6VXNlcjE=", login: String = "octocat", endpoint: String = "") -> MonitorAccountKey {
        MonitorAccountKey(endpoint: endpoint, viewerNodeID: nodeID, login: login)
    }

    // MARK: - Configuration back-compatibility

    func testConfigurationDecodesWithoutActivityKeys() throws {
        let json = """
        {
          "refreshInterval": 300,
          "repositories": ["owner/repo"],
          "showDrafts": true,
          "notificationsEnabled": true,
          "refreshOnOpen": false,
          "ciStatusExcludeFilter": "review",
          "pausePollingInLowPowerMode": true,
          "pausePollingOnExpensiveNetwork": true,
          "showMyReviewStatus": false
        }
        """

        let configuration = try JSONDecoder().decode(Configuration.self, from: Data(json.utf8))

        XCTAssertTrue(configuration.monitorEnabled, "Monitoring must default to enabled for existing installs")
        XCTAssertEqual(configuration.digestChannels, [.macOS], "Existing installs must keep delivering to macOS only")
        XCTAssertEqual(configuration.notificationEventKindFilter, Set(PRActivityEventKind.allCases), "Default categories include merge notifications")
        XCTAssertFalse(configuration.isSlackDeliveryConfigured, "Slack must stay unconfigured until a DM binding is verified")
        XCTAssertTrue(configuration.commentShortcuts.isEmpty, "Comment shortcuts must default to empty")
        XCTAssertFalse(
            configuration.isRepositoryNotified("someone/else"),
            "Activity follows the PR list repository filter when the digest filter is empty"
        )
        XCTAssertTrue(
            configuration.isRepositoryNotified("owner/repo"),
            "An empty digest filter follows the PR list filter"
        )
    }

    func testNotificationEventKindsCanExplicitlySelectNone() {
        var configuration = Configuration.default
        configuration.notificationEventKinds = [Configuration.noNotificationEventKinds]

        XCTAssertTrue(configuration.notificationEventKindFilter.isEmpty, "The explicit none sentinel must produce an empty category filter")
    }

    func testConfigurationRoundTripsActivityPreferences() throws {
        var configuration = Configuration.default
        configuration.monitorEnabled = false
        configuration.notificationTargets = [DigestChannel.slack.rawValue, DigestChannel.macOS.rawValue]
        configuration.notificationEventKinds = [PRActivityEventKind.ciCheckFailed.rawValue]
        configuration.notificationRepositories = ["owner/repo"]
        configuration.slackEnabled = true
        configuration.slackWorkspaceID = "T123"
        configuration.slackWorkspaceName = "Example"
        configuration.slackUserID = "U123"
        configuration.slackDMChannelID = "D123"
        configuration.slackMessageTemplate = "Review queue:\n{{digest}}"
        configuration.commentShortcuts = [
            CommentShortcut(displayName: "Ask for tests", template: "Please add tests for {{pr_url}}")
        ]

        let data = try JSONEncoder().encode(configuration)
        let decoded = try JSONDecoder().decode(Configuration.self, from: data)

        XCTAssertEqual(decoded, configuration)
        XCTAssertTrue(decoded.isSlackDeliveryConfigured)
        XCTAssertTrue(decoded.isRepositoryNotified("OWNER/REPO"), "Repository matching must be case-insensitive")
        XCTAssertFalse(decoded.isRepositoryNotified("other/repo"))
    }
    @MainActor
    func testExplicitlyFollowedPRAppearsAsActivityGroupWithoutReminderItems() {
        let followed = MonitoredPR(
            prNodeID: "PR_FOLLOWED",
            reference: PullRequestReference(owner: "owner", repo: "repo", number: 7),
            origins: [.explicit],
            isExplicitlyTracked: true,
            discoveredAt: Date(timeIntervalSince1970: 1_700_000_000),
            lastObservedAt: Date(timeIntervalSince1970: 1_700_000_100)
        )
        var snapshot = PRActivitySnapshot.idle
        snapshot.monitoredPRs = [followed]

        let groups = PRListViewModel.activityItemGroups(
            in: snapshot,
            configuration: .default,
            now: Date(timeIntervalSince1970: 1_700_000_200)
        )

        XCTAssertEqual(groups.count, 1, "An explicitly followed PR must render even before it has action items")
        XCTAssertEqual(groups.first?.pr.prNodeID, "PR_FOLLOWED", "The followed PR must appear once")
        XCTAssertTrue(groups.first?.items.isEmpty == true, "Following alone must not create a reminder item")
        XCTAssertEqual(groups.reduce(0) { $0 + PRActivityEngine.reminders(from: $1.items).count }, 0,
                       "A followed PR without action items must not increase the reminder count")
    }


    // MARK: - Store

    func testStoreRoundTripsAccountState() throws {
        let store = makeStore()
        let key = account()
        var state = PRActivityAccountState(account: key, updatedAt: Date(timeIntervalSince1970: 1_700_000_000))
        state.monitoredPRs = [
            MonitoredPR(
                prNodeID: "PR_1",
                reference: PullRequestReference(owner: "owner", repo: "repo", number: 7),
                origins: [.authored],
                isExplicitlyTracked: true,
                discoveredAt: Date(timeIntervalSince1970: 1_700_000_000),
                lastObservedAt: Date(timeIntervalSince1970: 1_700_000_100)
            )
        ]
        state.hasEstablishedBaseline = true

        try store.persist(state)
        let loaded = try XCTUnwrap(try store.load(account: key))

        XCTAssertEqual(loaded.account, key)
        XCTAssertEqual(loaded.monitoredPRs.count, 1)
        XCTAssertEqual(loaded.monitoredPRs[0].prNodeID, "PR_1")
        XCTAssertTrue(loaded.monitoredPRs[0].isExplicitlyTracked)
        XCTAssertTrue(loaded.hasEstablishedBaseline)
    }

    func testStoreKeepsAccountHistoriesSeparate() throws {
        let store = makeStore()
        let first = account(nodeID: "MDQ6VXNlcjE=", login: "alice")
        let second = account(nodeID: "MDQ6VXNlcjI=", login: "bob")

        var firstState = PRActivityAccountState(account: first, updatedAt: Date())
        firstState.events = [makeEvent(prNodeID: "PR_1", id: "event-1")]
        try store.persist(firstState)

        XCTAssertNil(try store.load(account: second), "A different account must not see the first account's history")
        XCTAssertEqual(try store.load(account: first)?.events.count, 1)
        XCTAssertEqual(store.storedAccountSlugs().count, 1)
    }

    /// Two GraphQL paths on one host can report the same viewer node ID. They are still different
    /// accounts to the store and must never share a history file.
    func testSameHostDifferentEndpointPathsKeepSeparateHistories() throws {
        let store = makeStore()
        let graphQL = account(nodeID: "U_SAME", login: "alice", endpoint: "https://ghe.example.com/api/graphql")
        let proxy = account(nodeID: "U_SAME", login: "alice", endpoint: "https://ghe.example.com/proxy/graphql")

        var graphQLState = PRActivityAccountState(account: graphQL, updatedAt: Date())
        graphQLState.events = [makeEvent(prNodeID: "PR_1", id: "event-graphql")]
        try store.persist(graphQLState)
        var proxyState = PRActivityAccountState(account: proxy, updatedAt: Date())
        proxyState.events = [makeEvent(prNodeID: "PR_2", id: "event-proxy")]
        try store.persist(proxyState)

        XCTAssertNotEqual(store.fileURL(for: graphQL), store.fileURL(for: proxy), "Different endpoints must use different files")
        XCTAssertEqual(try store.load(account: graphQL)?.events.map(\.id), ["event-graphql"])
        XCTAssertEqual(try store.load(account: proxy)?.events.map(\.id), ["event-proxy"])
    }

    /// Two endpoints that differ only by the case of their final path segment must not share a file.
    /// A reversible Base64 slug would encode `.../x/aaa` → `YWFh` and `.../x/aaG` → `YWFH`, which
    /// collide after any case-folding (case-insensitive APFS, or a lowercased key downstream). The
    /// SHA-256 slug keeps them distinct.
    func testEndpointPathsDifferingOnlyByCaseKeepSeparateHistories() throws {
        let store = makeStore()
        // These exact paths are the adversarial pair: their Base64 encodings end in `YWFh` vs `YWFH`, so a
        // slug built from Base64 would collide once lowercased (case-insensitive APFS, or a lowercased key).
        let lower = account(nodeID: "U_SAME", login: "alice", endpoint: "https://host/x/aaa")
        let upper = account(nodeID: "U_SAME", login: "alice", endpoint: "https://host/x/aaG")

        XCTAssertEqual(
            Data(lower.endpoint.utf8).base64EncodedString().lowercased(),
            Data(upper.endpoint.utf8).base64EncodedString().lowercased(),
            "Precondition: a lowercased Base64 slug would treat these two endpoints as one"
        )

        XCTAssertNotEqual(lower.storageSlug, upper.storageSlug)
        XCTAssertNotEqual(
            lower.storageSlug.lowercased(),
            upper.storageSlug.lowercased(),
            "The slug must stay distinct after case-folding"
        )
        XCTAssertNotEqual(store.fileURL(for: lower), store.fileURL(for: upper))
        XCTAssertNotEqual(
            NotificationEventStore.key(for: lower),
            NotificationEventStore.key(for: upper),
            "The notification ledger must key off the same distinct identity"
        )

        var lowerState = PRActivityAccountState(account: lower, updatedAt: Date())
        lowerState.events = [makeEvent(prNodeID: "PR_1", id: "event-lower")]
        try store.persist(lowerState)
        var upperState = PRActivityAccountState(account: upper, updatedAt: Date())
        upperState.events = [makeEvent(prNodeID: "PR_2", id: "event-upper")]
        try store.persist(upperState)

        XCTAssertEqual(try store.load(account: lower)?.events.map(\.id), ["event-lower"])
        XCTAssertEqual(try store.load(account: upper)?.events.map(\.id), ["event-upper"])
    }

    /// v1 files are named by host + node ID only. A same-host sibling endpoint shares that name, so a
    /// v1 file is adopted only when its decoded account identity actually matches the account asked for.
    func testLegacyV1HistoryIsAdoptedOnlyWhenTheDecodedIdentityMatches() throws {
        let store = makeStore()
        let original = account(nodeID: "U_LEGACY", login: "alice", endpoint: "https://ghe.example.com/api/graphql")
        let sibling = account(nodeID: "U_LEGACY", login: "alice", endpoint: "https://ghe.example.com/proxy/graphql")

        var state = PRActivityAccountState(account: original, updatedAt: Date())
        state.events = [makeEvent(prNodeID: "PR_1", id: "event-1")]
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(state).write(to: store.legacyFileURL(for: original))

        // The original account continues its v1 history and migrates to the new, endpoint-aware slug.
        XCTAssertEqual(try store.load(account: original)?.events.count, 1, "A matching v1 history is continued")
        XCTAssertTrue(FileManager.default.fileExists(atPath: store.fileURL(for: original).path), "Adopted history moves to the new slug")

        // The sibling shares the legacy host+node-ID name but is a different endpoint: it must not inherit it.
        XCTAssertNil(try store.load(account: sibling), "A different endpoint must not adopt a shared v1 file")
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: store.legacyFileURL(for: original).path),
            "A non-matching sibling must leave the v1 file untouched for its real owner"
        )

        var siblingState = PRActivityAccountState(account: sibling, updatedAt: Date())
        siblingState.events = [makeEvent(prNodeID: "PR_2", id: "event-sibling")]
        try store.persist(siblingState)
        XCTAssertEqual(try store.load(account: original)?.events.map(\.id), ["event-1"], "The original endpoint keeps its migrated history")
        XCTAssertEqual(try store.load(account: sibling)?.events.map(\.id), ["event-sibling"], "The sibling gets its own history")
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: store.legacyFileURL(for: original).path),
            "Writing the sibling must not overwrite or remove the non-matching legacy file"
        )
    }

    func testNewSlugWithMismatchedDecodedIdentityIsRejectedAndPreserved() throws {
        let store = makeStore()
        let requested = account(nodeID: "U_REQUESTED", login: "alice", endpoint: "https://ghe.example.com/api/graphql")
        let wrong = account(nodeID: "U_WRONG", login: "bob", endpoint: "https://ghe.example.com/api/graphql")
        var wrongState = PRActivityAccountState(account: wrong, updatedAt: Date())
        wrongState.events = [makeEvent(prNodeID: "PR_1", id: "wrong-event")]

        let url = store.fileURL(for: requested)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(wrongState)
        try data.write(to: url)

        XCTAssertThrowsError(try store.load(account: requested), "A new-path identity mismatch is a read failure")
        XCTAssertEqual(try Data(contentsOf: url), data, "The mismatched file remains untouched for diagnosis")
    }

    /// A history written before the non-required CI decision existed must still decode. An
    /// `Optional` decodes a missing key as nil; a non-optional one would throw and the store would
    /// report the user's own checkpoint as a corrupt file.
    func testAStateWrittenBeforeTheNonRequiredCIDecisionStillDecodes() throws {
        var state = PRActivityAccountState(account: account(), updatedAt: Date())
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        var json = try XCTUnwrap(
            JSONSerialization.jsonObject(with: try encoder.encode(state)) as? [String: Any]
        )
        json.removeValue(forKey: "provenNonRequiredCIEventIDs")

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let decoded = try decoder.decode(
            PRActivityAccountState.self,
            from: try JSONSerialization.data(withJSONObject: json)
        )
        XCTAssertTrue(decoded.provenNonRequiredCI.isEmpty, "an absent field means nothing was proven")

        state.storeProvenNonRequiredCI(["evt-ci"])
        XCTAssertEqual(state.provenNonRequiredCI, ["evt-ci"])
        state.storeProvenNonRequiredCI([])
        XCTAssertNil(state.provenNonRequiredCIEventIDs, "an empty decision set is not written")
    }

    func testAccountIdentityUsesEndpointAndNodeIDButIgnoresLoginChanges() {
        let account = self.account(nodeID: "U_SAME", login: "old-name", endpoint: "https://ghe.example.com/api/graphql")
        let renamed = self.account(nodeID: "U_SAME", login: "new-name", endpoint: "https://ghe.example.com/api/graphql")
        let siblingPath = self.account(nodeID: "U_SAME", login: "old-name", endpoint: "https://ghe.example.com/proxy/graphql")

        XCTAssertTrue(account.isSameAccount(as: renamed), "A renamed login is still the same account")
        XCTAssertFalse(account.isSameAccount(as: siblingPath), "A different endpoint path is a different account")
    }

    func testStoreRejectsCorruptFileAndLeavesItInPlace() throws {
        let store = makeStore()
        let key = account()
        let url = store.fileURL(for: key)
        let corrupt = Data("{ not json".utf8)
        try corrupt.write(to: url)

        XCTAssertThrowsError(try store.load(account: key)) { error in
            guard case PRActivityStoreError.corruptFile = error else {
                return XCTFail("Expected a corruptFile error, got \(error)")
            }
        }
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: url.path),
            "A corrupt history file must be preserved so the user can recover it"
        )
        XCTAssertEqual(try Data(contentsOf: url), corrupt, "The file must not be rewritten or reset")
    }

    func testStoreWriteFailureLeavesPreviousFileIntact() throws {
        let store = makeStore()
        let key = account()
        var state = PRActivityAccountState(account: key, updatedAt: Date())
        try store.persist(state)
        let before = try Data(contentsOf: store.fileURL(for: key))

        // A directory where the file should be makes the atomic write fail.
        try FileManager.default.removeItem(at: store.fileURL(for: key))
        try FileManager.default.createDirectory(at: store.fileURL(for: key), withIntermediateDirectories: true)

        state.updatedAt = Date().addingTimeInterval(60)
        XCTAssertThrowsError(try store.persist(state)) { error in
            guard case PRActivityStoreError.writeFailed = error else {
                return XCTFail("Expected a writeFailed error, got \(error)")
            }
        }
        XCTAssertNotEqual(try? Data(contentsOf: store.fileURL(for: key)), before)
        XCTAssertNil(try? store.load(account: key)?.updatedAt, "A failed write must not become readable state")
    }

    // MARK: - Comment shortcuts

    func testCommentShortcutRendersSupportedVariables() throws {
        let shortcut = CommentShortcut(displayName: "Ask", template: "{{repository}}#{{pr_number}} @ {{head_sha}}\n{{diff_url}}")
        let values = CommentShortcutValues(
            context: .pullRequest,
            repository: "owner/repo",
            prNumber: 12,
            prURL: URL(string: "https://github.com/owner/repo/pull/12"),
            headSHA: "abc123",
            commentURL: nil,
            commentBody: nil
        )

        XCTAssertEqual(
            try shortcut.render(with: values),
            "owner/repo#12 @ abc123\nhttps://github.com/owner/repo/pull/12/files"
        )
    }

    func testCommentShortcutRejectsUnknownVariable() {
        let shortcut = CommentShortcut(displayName: "Bad", template: "{{ticket}} please")

        XCTAssertEqual(
            CommentShortcutTemplate.validate(template: shortcut.template),
            .unknownVariable("ticket")
        )
    }

    func testCommentShortcutRejectsCommentVariablesOutsideAComment() {
        let shortcut = CommentShortcut(displayName: "Reply", template: "about {{comment_body}}")
        let values = CommentShortcutValues(
            context: .pullRequest,
            repository: "owner/repo",
            prNumber: 12,
            prURL: URL(string: "https://github.com/owner/repo/pull/12"),
            headSHA: nil,
            commentURL: nil,
            commentBody: "text"
        )

        XCTAssertThrowsError(try shortcut.render(with: values)) { error in
            XCTAssertEqual(
                error as? CommentShortcutError,
                .variableNotAvailableInContext(variable: "comment_body", context: .pullRequest)
            )
        }
    }

    func testCommentShortcutReportsMissingContextInsteadOfBorrowingAnotherPR() {
        let shortcut = CommentShortcut(displayName: "SHA", template: "{{head_sha}}")
        let values = CommentShortcutValues(
            context: .reviewComment,
            repository: "owner/repo",
            prNumber: 12,
            prURL: URL(string: "https://github.com/owner/repo/pull/12"),
            headSHA: nil,
            commentURL: nil,
            commentBody: nil
        )

        XCTAssertThrowsError(try shortcut.render(with: values)) { error in
            XCTAssertEqual(
                error as? CommentShortcutError,
                .missingContext(variable: "head_sha", context: .reviewComment)
            )
        }
    }

    func testCommentShortcutApplicabilityHonoursContextsAndRepositories() {
        let shortcut = CommentShortcut(
            displayName: "Ask",
            template: "hi",
            contexts: [.reviewComment],
            repositoryScopes: ["owner/repo"]
        )

        XCTAssertTrue(shortcut.applies(to: .reviewComment, repository: "owner/repo"))
        XCTAssertFalse(shortcut.applies(to: .pullRequest, repository: "owner/repo"))
        XCTAssertFalse(shortcut.applies(to: .reviewComment, repository: "other/repo"))

        var disabled = shortcut
        disabled.isEnabled = false
        XCTAssertFalse(disabled.applies(to: .reviewComment, repository: "owner/repo"))
    }

    func testMonitoredPRCheckpointsRoundTrip() throws {
        var pr = MonitoredPR(
            prNodeID: "PR_9",
            reference: PullRequestReference(owner: "owner", repo: "repo", number: 9),
            origins: [.reviewed],
            discoveredAt: Date(timeIntervalSince1970: 1_700_000_000),
            lastObservedAt: Date(timeIntervalSince1970: 1_700_000_000)
        )
        pr.setCheckpoint(
            MonitorSourceCheckpoint(
                header: MonitorHeaderSnapshot(
                    state: .open,
                    isDraft: false,
                    title: "Title",
                    url: nil,
                    headOID: "sha1",
                    baseRefName: "main",
                    headRefName: "feature",
                    updatedAt: Date(timeIntervalSince1970: 1_700_000_000),
                    isArchived: false
                ),
                reviews: [CheckpointReview(id: "R_1", author: "alice", authorNodeID: "U_1", state: "APPROVED", submittedAt: nil, commitOID: "sha1")],
                threads: [CheckpointThread(id: "T_1", isResolved: false, isOutdated: false, path: "a.swift", line: 3, commentIDs: ["C_1"], rootAuthorNodeID: "U_1", participantNodeIDs: ["U_1"])]
            ),
            for: .reviewThreads
        )
        pr.setSequence(2, for: .reviewThreads)

        let data = try JSONEncoder().encode(pr)
        let decoded = try JSONDecoder().decode(MonitoredPR.self, from: data)

        XCTAssertEqual(decoded.sequence(for: .reviewThreads), 2)
        XCTAssertEqual(decoded.checkpoint(for: .reviewThreads)?.threads?.first?.commentIDs, ["C_1"])
    }

    func testScopeDenialWarningNamesTheMissingPermission() {
        let detail = "Your token has not been granted the required scopes to execute this query. The 'id' field requires one of the following scopes: ['read:org', 'read:discussion'], but your token has only been granted the: ['read:user', 'repo', 'workflow'] scopes."
        let reason = MonitorIncompleteReason(kind: .graphQLErrors, statusCode: nil, detail: detail)

        XCTAssertEqual(
            reason.warningQualifier,
            "missing scope: read:org or read:discussion",
            "a permission failure must name the missing scope in the collapsed warning"
        )
        XCTAssertEqual(
            reason.warningDetail,
            "Missing permission: one of read:org, read:discussion. Current token: read:user, repo, workflow.",
            "the expanded warning must state which permission is missing and what the token has"
        )

        let other = MonitorIncompleteReason(kind: .graphQLErrors, statusCode: nil, detail: "alias pr_0 could not be decoded")
        XCTAssertEqual(other.warningQualifier, "graphQLErrors", "a non-scope GraphQL error must keep its kind")
        XCTAssertEqual(other.warningDetail, "alias pr_0 could not be decoded")
    }


    @MainActor
    func testNotificationRoutingPreservesBatchAndCurrentHistoryStates() throws {
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        let states: [PRActionState] = [.open, .handled, .snoozed, .recovered, .superseded]
        let items = states.enumerated().map { index, state in
            PRActionItem(id: "item-\(index)", prNodeID: "PR_1", reference: PullRequestReference(owner: "example", repo: "project", number: 1), reasons: [.authoredPRCIFailure], actionKinds: [.fixCI], eventIDs: ["event-\(index)"], revision: .empty, state: state, createdAt: date, stateUpdatedAt: date, snoozedUntil: state == .snoozed ? date.addingTimeInterval(3600) : nil, coveredEventIDs: [], evidenceURLs: [])
        }
        let selected = DigestBatch(id: "selected", createdAt: date, entries: [], coveredEventIDs: [], coveredActionItemIDs: items.map(\.id), omittedEntryCount: 0, deliveries: [])
        var snapshot = PRActivitySnapshot.idle
        snapshot.actionItems = items
        snapshot.batches = [selected] + (0..<6).map { index in
            DigestBatch(id: "new-\(index)", createdAt: date.addingTimeInterval(Double(index + 1)), entries: [], coveredEventIDs: [], coveredActionItemIDs: [], omittedEntryCount: 0, deliveries: [])
        }
        let before = snapshot
        guard case .available(let batch, let resolved) = ActivityNavigation.resolve(batchID: selected.id, snapshot: snapshot) else {
            return XCTFail("A selected batch outside the five recent deliveries must resolve")
        }
        XCTAssertEqual(batch, selected)
        XCTAssertEqual(resolved.map(\.state), states)
        XCTAssertEqual(snapshot, before, "Routing cannot reopen, dismiss, or otherwise mutate reminders")
        guard case .none = ActivityNavigation.resolve(batchID: nil, snapshot: snapshot) else { return XCTFail("Ordinary entry has no notification context") }
        guard case .missing(let missing) = ActivityNavigation.resolve(batchID: "expired", snapshot: snapshot) else { return XCTFail("Missing history needs an explanation") }
        XCTAssertEqual(missing, "expired")
        let navigation = ActivityNavigation(digestBatchID: selected.id)
        let revision = navigation.requestRevision
        navigation.digestBatchID = selected.id
        XCTAssertEqual(navigation.requestRevision, revision + 1)
        navigation.digestBatchID = selected.id
        XCTAssertEqual(navigation.requestRevision, revision + 2, "Reopening the same notification is a fresh reveal request")
        navigation.digestBatchID = nil
        XCTAssertNil(navigation.digestBatchID)
        XCTAssertEqual(navigation.requestRevision, revision + 3)
        navigation.digestBatchID = nil
        XCTAssertEqual(navigation.requestRevision, revision + 4)
        XCTAssertEqual(NotificationManager.activityBatchID(from: ["digest_batch_id": selected.id]), selected.id)
        XCTAssertNil(NotificationManager.activityBatchID(from: ["digestBatchID": selected.id]))
        XCTAssertNil(NotificationManager.activityBatchID(from: ["digest_batch_id": 12]))
    }

    func testNativeDigestLimitsEntriesCountsRemainderAndOmitsPrivateContent() {
        let entries = (1...5).map { number in
            DigestEntry(prNodeID: "PR_\(number)", reference: PullRequestReference(owner: "example", repo: "project", number: number), title: "PRIVATE_TITLE_\(number)", reasons: [.authoredPRCIFailure], actionKinds: [.fixCI], changeKinds: [.ciCheckFailed], eventCount: 99, actionItemIDs: ["item-\(number)"], evidenceURLs: [])
        }
        var batch = DigestBatch(id: "batch", createdAt: Date(timeIntervalSince1970: 1_700_000_000), entries: entries, coveredEventIDs: [], coveredActionItemIDs: [], omittedEntryCount: 7, deliveries: [])
        let body = PRActivityDigestFormatter.nativeBody(for: batch)
        let lines = body.split(separator: "\n")
        XCTAssertEqual(lines.count, 4)
        for number in 1...3 { XCTAssertTrue(body.contains("example/project#\(number)")) }
        for number in 4...5 { XCTAssertFalse(body.contains("example/project#\(number)")) }
        XCTAssertTrue(lines.last?.contains("9") == true, "Two hidden entries plus seven omitted PRs")
        XCTAssertFalse(body.contains("PRIVATE_TITLE"))
        XCTAssertFalse(body.contains("99"), "Events are not PR counts")
        XCTAssertEqual(PRActivityDigestFormatter.nativeTitle(for: batch), "5 PRs need attention (+7 more)")
        let slack = PRActivityDigestFormatter.slackText(for: batch)
        XCTAssertTrue(slack.hasPrefix("*5 PRs need attention*"), "Native overflow wording must not change the Slack protocol")
        XCTAssertTrue(slack.contains("PRIVATE_TITLE_5"))
        batch.entries = Array(entries.prefix(1))
        batch.omittedEntryCount = 0
        XCTAssertEqual(PRActivityDigestFormatter.nativeBody(for: batch).split(separator: "\n").count, 1)
        XCTAssertEqual(PRActivityDigestFormatter.nativeTitle(for: batch), "1 PR needs attention")
        batch.entries = []
        XCTAssertTrue(PRActivityDigestFormatter.nativeBody(for: batch).isEmpty)
    }

    // MARK: - Helpers

    private func makeEvent(prNodeID: String, id: String) -> PRActivityEvent {
        PRActivityEvent(
            id: id,
            identityKey: "review:R_1:APPROVED",
            kind: .reviewSubmitted,
            prNodeID: prNodeID,
            reference: PullRequestReference(owner: "owner", repo: "repo", number: 1),
            actor: "alice",
            actorNodeID: "U_1",
            isFromViewer: false,
            subjectIsViewer: false,
            isBotActor: false,
            containsDirectMention: false,
            occurredAt: Date(timeIntervalSince1970: 1_700_000_000),
            url: nil,
            revision: PRActivityRevision(headOID: "sha1", reviewID: "R_1"),
            sourceChangeSequence: 1
        )
    }
}
