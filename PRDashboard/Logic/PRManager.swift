import Foundation
import Combine
import Network
import os

private let logger = Logger(subsystem: "com.prdashboard", category: "PRManager")
enum JiraConnectionState: Equatable {
    case notConfigured
    case configured
    case unauthorized
}


enum CIWatchPlanner {
    static func watchCandidates(from prList: PRList) -> [PullRequest] {
        var seenIDs = Set<Int>()
        return prList.allPRs.filter { pr in
            pr.state == .open &&
                pr.ciIsInFlight &&
                seenIDs.insert(pr.id).inserted
        }
    }

    static func shouldRun(for prList: PRList) -> Bool {
        // Only existence matters here, so short-circuit on the first in-flight PR
        // instead of allocating the full (deduped) candidate list.
        prList.allPRs.contains { $0.state == .open && $0.ciIsInFlight }
    }
}

enum PullRequestFilter {
    static func includes(
        repoFullName: String,
        isArchived: Bool?,
        isDraft: Bool,
        configuration: Configuration
    ) -> Bool {
        let repositoryFilters = configuration.repositories.map { $0.lowercased() }
        let repo = repoFullName.lowercased()
        let matchesRepositoryFilter = Self.matchesRepositoryScope(repoFullName, filters: configuration.repositories)
        let isExplicitlyIncluded = repositoryFilters.contains(repo)

        if !repositoryFilters.isEmpty && !matchesRepositoryFilter {
            return false
        }
        if isArchived == true && !isExplicitlyIncluded {
            return false
        }
        return configuration.showDrafts || !isDraft
    }

    static func apply(_ pullRequests: [PullRequest], configuration: Configuration) -> [PullRequest] {
        pullRequests.filter {
            includes(
                repoFullName: $0.repoFullName,
                isArchived: $0.repositoryIsArchived,
                isDraft: $0.isDraft,
                configuration: configuration
            )
        }
    }

    static func apply(to prList: inout PRList, configuration: Configuration) {
        prList.pullRequests = apply(prList.pullRequests, configuration: configuration)
        prList.mentionedPullRequests = apply(prList.mentionedPullRequests, configuration: configuration)
        prList.directMentionPullRequests = apply(
            prList.directMentionPullRequests,
            configuration: configuration
        )
        prList.mergedPullRequests = apply(prList.mergedPullRequests, configuration: configuration)
    }

    /// Empty filters match every repository. A filter ending in `/` matches that owner or org prefix.
    static func matchesRepositoryScope(_ repoFullName: String, filters: [String]) -> Bool {
        let repositoryFilters = filters.map { $0.lowercased() }
        guard !repositoryFilters.isEmpty else { return true }
        let repo = repoFullName.lowercased()
        return repositoryFilters.contains { filter in
            filter.hasSuffix("/") ? repo.hasPrefix(filter) : repo == filter
        }
    }
}

struct DirectMentionProjection {
    var pullRequests: [PullRequest]
    var mentionedPullRequests: [PullRequest]
    var directMentionPullRequests: [PullRequest]
}

enum DirectMentionProjector {
    static func project(
        entries: [Int: DirectMentionTrackingEntry],
        onto pullRequests: [PullRequest],
        mentionedPullRequests: [PullRequest],
        mergedIDs: Set<Int>
    ) -> DirectMentionProjection {
        var visibleIDs = Set<Int>()

        func projectKnown(
            _ pullRequests: [PullRequest],
            excludingActiveDirectMentions: Bool = false
        ) -> [PullRequest] {
            var projected: [PullRequest] = []
            projected.reserveCapacity(pullRequests.count)

            for var pullRequest in pullRequests {
                if excludingActiveDirectMentions,
                   let entry = entries[pullRequest.id],
                   entry.state.pendingCount > 0,
                   entry.pullRequest.state == .open {
                    continue
                }
                guard pullRequest.state == .open,
                      !mergedIDs.contains(pullRequest.id),
                      visibleIDs.insert(pullRequest.id).inserted else {
                    continue
                }
                let entryIsOpen = entries[pullRequest.id].map {
                    $0.pullRequest.state == .open
                } ?? true
                let pendingCount = entryIsOpen
                    ? (entries[pullRequest.id]?.state.pendingCount ?? 0)
                    : 0
                pullRequest.mentionCount = pendingCount > 0 ? pendingCount : nil
                projected.append(pullRequest)
            }
            return projected
        }

        let projectedPullRequests = projectKnown(pullRequests)
        let projectedMentionedPullRequests = projectKnown(
            mentionedPullRequests,
            excludingActiveDirectMentions: true
        ) + mentionedPullRequests.filter { $0.state == .merged && !mergedIDs.contains($0.id) }

        var directMentionPullRequests: [PullRequest] = []
        for (id, entry) in entries {
            guard entry.state.pendingCount > 0,
                  !visibleIDs.contains(id),
                  !mergedIDs.contains(id),
                  entry.pullRequest.state == .open else {
                continue
            }

            var pullRequest = entry.pullRequest
            pullRequest.category = .directMention
            pullRequest.mentionCount = entry.state.pendingCount
            directMentionPullRequests.append(pullRequest)
        }
        directMentionPullRequests.sort {
            if $0.updatedAt != $1.updatedAt {
                return $0.updatedAt > $1.updatedAt
            }
            return $0.id < $1.id
        }

        return DirectMentionProjection(
            pullRequests: projectedPullRequests,
            mentionedPullRequests: projectedMentionedPullRequests,
            directMentionPullRequests: directMentionPullRequests
        )
    }
}

@MainActor
protocol PRManagerType: AnyObject {
    func enablePolling(_ enabled: Bool)
    func refresh()
}

@MainActor
final class PRManager: PRManagerType, ObservableObject {
    @Published private(set) var prList: PRList = .empty
    /// The last round that finished and published, as one value.
    ///
    /// One value, not four fields (`at`, `username`, fingerprint, list), because the four must move
    /// together: a stamp without its list, or a list whose timestamp was cleared, is exactly the
    /// "screen says X's complete round but the data is Y's" bug. Publish sets it once; sign-out and a
    /// collection-changing configuration change clear it once. The team-wide tables read this,
    /// never the live `prList`, which a refresh repaints with half-finished frames.
    ///
    /// A boot-time empty list and the cached projection are not proof of a complete open set, so
    /// this is `nil` until a real pass publishes.
    struct PublishedRound {
        let at: Date
        let username: String
        /// The collection/judgement fingerprint it was gathered under; a later configuration whose
        /// fingerprint differs invalidates the round (see `collectionFingerprint`).
        let collectionFingerprint: String
        let prList: PRList
    }
    private(set) var lastPublishedRound: PublishedRound?
    /// Derived so the socket/views surfaces that only need the moment keep their behaviour.
    var lastPublishedOpenPRRoundAt: Date? { lastPublishedRound?.at }
    var lastPublishedOpenPRRoundUsername: String? { lastPublishedRound?.username }
    /// The activation the published round was **started** under.
    ///
    /// §3.3: a round is judged by the activation it was sent under, not by the profile that is
    /// active when it lands. Tagging at publish time would stamp a round fetched for the old
    /// profile with the new activation — exactly the case the generation exists to refuse — so the
    /// ticket is taken once in `startRefresh` and carried here unchanged.
    ///
    /// `nil` means "nobody is tracking activations" (older callers, socket-only paths): the round
    /// then belongs to whatever is active now, which is the pre-§3.3 behaviour.
    var lastPublishedRoundTicket: RefreshTicket? { roundStamp.published }
    /// Injected by the app, which is the only layer that knows the activation. Kept as a closure so
    /// this type never learns what a profile is.
    var savedViewsRoundTicketProvider: (() -> RefreshTicket?)?
    /// Stamped in `startRefresh`, published next to `lastPublishedOpenPRRoundAt`.
    private var roundStamp = RefreshRoundStamp()
    @Published private(set) var refreshState: RefreshState = .idle
    @Published private(set) var rateLimitInfo: RateLimitInfo = .empty
    @Published private(set) var restRateLimitInfo: RateLimitInfo = .empty
    @Published private(set) var jiraConnectionState: JiraConnectionState = .notConfigured
    @Published var configuration: Configuration
    @Published private(set) var pinnedPRIdentifiers: Set<String> = []
    @Published private(set) var readReviewThreadIDs: Set<String> = []
    @Published private(set) var updatingBranchPRIDs: Set<Int> = []
    @Published private(set) var loadingHoverDetailPRIDs: Set<Int> = []
    /// Local PR activity monitor. Owned here so it starts with the app, not with the
    /// popover, and so the UI can observe one object for PR and activity state.
    let activityMonitor: PRActivityMonitor
    /// What each notification actually did, per account. The Activity Center draws this and nothing
    /// else: a digest batch says work was announced, not which pull requests reached the person.
    let notificationRecorder = NotificationEventRecorder()
    /// The four-state mute records. Read through `activityMuteState(for:)` so the horizon a card
    /// shows is the horizon delivery honours.
    private let muteStore: PRMuteStoring = UserDefaultsPRMuteStore()
    // Jira health is represented by jiraConnectionState.

    enum RefreshState {
        case idle
        case loading
        case error(Error)
    }

    private enum RefreshTrigger: String {
        case manual
        case timer
        case auth
        case recovery
        case queued
        case configuration
    }

    private struct RecoveryRetryPlan {
        let delay: TimeInterval
        let reason: String
    }

    /// Internal so the comment-shortcut preparer (a separate file) can resolve
    /// canonical PR context through the same authenticated client.
    var apiClient: GitHubAPIClient
    private let jiraClient: JiraAPIClient
    private let notificationManager: NotificationManager
    private let oauthManager: GitHubOAuthManager

    private var timer: Timer?
    private var ciWatchTimer: Timer?
    private var activeRefreshTask: Task<Void, Never>?
    private var ciWatchTask: Task<Void, Never>?
    private var mentionedRefreshTask: Task<Void, Never>?
    private var directMentionTask: Task<Void, Never>?
    private var mentionedRefreshPublishVersion: UInt64 = 0
    private var directMentionTracking: [Int: DirectMentionTrackingEntry] = [:]
    private var recoveryRetryTask: Task<Void, Never>?
    private var queuedRefresh = false
    private var consecutiveTransientFailures = 0
    private var backgroundRefreshGeneration = 0
    private var foregroundRefreshGeneration = 0
    private var lastDirectMentionDiscoveryAt: Date?
    private var lastMentionedRefreshStartedAt: Date?
    private var lastMentionedRefreshSucceededAt: Date?
    private var lastAuthoredMentionReferenceCoverageAt: Date?
    private var lastAuthoredMentionReferenceCoverageUsername: String?
    private var hoverDetailTasks: [Int: Task<Void, Never>] = [:]
    private var hoverDetailCache: [Int: HoverDetailCacheEntry] = [:]
    private let cmuxStatusProvider: CmuxPRStatusProviding?
    private static let maxBaseUpdateStatusRefreshes = 20
    private var cancellables = Set<AnyCancellable>()
    private var isLowPowerMode: Bool = ProcessInfo.processInfo.isLowPowerModeEnabled
    private var isOnExpensiveNetwork: Bool = false
    private var lastObservedAuthState: AuthState?
    private let networkMonitor = NWPathMonitor()
    private static let directMentionDiscoveryInterval: TimeInterval = 60 * 60
    private static let mentionedRefreshThrottle: TimeInterval = 30 * 60
    private static let ciWatchInterval: TimeInterval = 30
    private static let lastDirectMentionDiscoveryAtKey = "PRDashboard.LastDirectMentionDiscoveryAt"
    private static let lastMentionedRefreshSucceededAtKey = "PRDashboard.LastMentionedRefreshSucceededAt"
    private static let lastAuthoredMentionReferenceCoverageAtKey = "PRDashboard.LastAuthoredMentionReferenceCoverageAt"
    private static let lastAuthoredMentionReferenceCoverageUsernameKey = "PRDashboard.LastAuthoredMentionReferenceCoverageUsername"

    private struct HoverDetailCacheEntry {
        let metadata: GitHubAPIClient.PRHoverMetadata
        let prUpdatedAt: Date
        let headCommitOid: String?
        let fetchedAt: Date

        func isUsable(for pr: PullRequest) -> Bool {
            prUpdatedAt == pr.updatedAt &&
                headCommitOid == pr.headCommitOid &&
                Date().timeIntervalSince(fetchedAt) < 10 * 60 &&
                (pr.baseNeedsUpdate != nil || metadata.baseNeedsUpdate != nil)
        }
    }

    init(
        apiClient: GitHubAPIClient,
        jiraClient: JiraAPIClient = JiraAPIClient(),
        notificationManager: NotificationManager,
        oauthManager: GitHubOAuthManager,
        cmuxStatusProvider: CmuxPRStatusProviding? = nil,
        loadKeychainSecrets: Bool = true,
        activityMonitor: PRActivityMonitor? = nil
    ) {
        self.apiClient = apiClient
        self.jiraClient = jiraClient
        self.notificationManager = notificationManager
        self.oauthManager = oauthManager
        self.cmuxStatusProvider = cmuxStatusProvider
        let loadedConfiguration = Self.loadConfiguration()
        self.configuration = loadedConfiguration
        let monitor = activityMonitor ?? PRActivityMonitor(configuration: loadedConfiguration)
        monitor.setAcquisition(apiClient)
        self.activityMonitor = monitor
        apiClient.setUnauthorizedHandler { [weak oauthManager] rejectedToken in
            Task { @MainActor in
                oauthManager?.handleRejectedToken(rejectedToken)
            }
        }
        jiraClient.setUnauthorizedHandler { [weak self] rejectedToken in
            Task { @MainActor in
                Keychain.invalidateJiraAPITokenCache(rejectedToken: rejectedToken)
                guard let self,
                      Keychain.loadJiraAPIToken() == rejectedToken else { return }
                self.jiraConnectionState = .unauthorized
            }
        }
        self.pinnedPRIdentifiers = Self.loadPinnedPRs()
        self.readReviewThreadIDs = Self.loadReadReviewThreadIDs()
        self.lastDirectMentionDiscoveryAt = Self.loadDate(
            forKey: Self.lastDirectMentionDiscoveryAtKey
        )
        self.lastMentionedRefreshSucceededAt = Self.loadDate(
            forKey: Self.lastMentionedRefreshSucceededAtKey
        )
        self.lastAuthoredMentionReferenceCoverageAt = Self.loadDate(
            forKey: Self.lastAuthoredMentionReferenceCoverageAtKey
        )
        self.lastAuthoredMentionReferenceCoverageUsername = UserDefaults.standard.string(
            forKey: Self.lastAuthoredMentionReferenceCoverageUsernameKey
        )

        apiClient.updateGraphQLEndpoint(self.configuration.graphQLEndpoint)
        apiClient.updateProxy(
            urlString: self.configuration.httpProxyURL,
            username: self.configuration.httpProxyUsername,
            password: loadKeychainSecrets ? Keychain.loadProxyPassword() : ""
        )

        self.jiraConnectionState = Self.computeJiraConnectionState(
            config: self.configuration,
            tokenPresent: loadKeychainSecrets && !Keychain.loadJiraAPIToken().isEmpty
        )

        // Mute is a delivery decision, so it is read from the same records the card draws: the
        // account's own horizon and the legacy entry, in that order of precedence. Reading only the
        // legacy list would keep a "mute for two hours" quiet forever.
        monitor.setMutedProvider { [weak self] reference in
            guard let self else { return false }
            let state = self.activityMuteState(for: reference.identifier)
            return PRMutePolicy.isMuted(state, at: Date(), prMerged: false)
        }
        // Every place delivery is decided hands its decision here, and nowhere else writes the
        // ledger. A batch that was queued or a channel that was installed is not delivery. The
        // account is the one that was signed in when the decision was made, not the one signed in
        // when a slow channel returns: a switch in between must not file A's receipt under B.
        monitor.onNotificationDecisions = { [weak self] events, now, account in
            self?.notificationRecorder.record(events, at: now, account: account)
        }
        // Each committed pass settles recorded events against what its cache now knows. The account
        // is the one that performed the pass, so a pass that finishes after a switch still updates
        // the ledger it observed. A PR the cache answered nothing about keeps its conclusion.
        monitor.onNotificationResolution = { [weak self] facts, now, account in
            self?.notificationRecorder.applyResolution(facts, at: now, account: account)
        }

        setupBindings()
    }

    /// Starts activity monitoring immediately after launch, independent of the popover.
    /// Digest channels are injected by the composition root (AppDelegate).
    func startActivityMonitoring() {
        guard configuration.monitorEnabled else { return }
        activityMonitor.applyConfiguration(configuration)
        activityMonitor.start()
    }

    func isPRMuted(reference: PullRequestReference) -> Bool {
        notificationManager.isPRMuted(reference.identifier)
    }

    /// The state the card draws and the pipeline obeys.
    func activityMuteState(for identity: String) -> PRMuteState {
        PRMuteResolver(store: muteStore, account: muteAccount).state(for: identity)
    }

    /// Writes one of the four states. `none` is the unmute: it clears this account's record and this
    /// pull request's legacy entry, and touches nothing else — no other account, no other pull
    /// request.
    func setActivityMuteState(_ state: PRMuteState, reference: PullRequestReference) {
        let resolver = PRMuteResolver(store: muteStore, account: muteAccount)
        switch state {
        case .none:
            // Unmute needs no identity: clearing a legacy entry is a statement about this pull
            // request, and it is the only record that could be keeping it quiet.
            resolver.unmute(reference.identifier)
        case .until(let deadline):
            guard let muteAccount else { return }
            muteStore.set(PRMuteRecord(horizon: .until, until: deadline),
                          account: muteAccount, identity: reference.identifier)
        case .untilMerged:
            guard let muteAccount else { return }
            muteStore.set(PRMuteRecord(horizon: .untilMerged),
                          account: muteAccount, identity: reference.identifier)
        case .legacyIndefinite:
            // Only the pre-account store produces this; the card never writes it.
            return
        }
        activityMonitor.refreshNow()
    }

    /// The identity mute records belong to: the endpoint plus the viewer node id the monitor
    /// observed, so renaming a login does not orphan a record and two servers never share one.
    /// Nil before the first pass, which is also when there is nothing new to mute.
    private var muteAccount: MonitorAccountKey? { activityMonitor.snapshot.account }

    func setPRMuted(_ muted: Bool, reference: PullRequestReference) {
        if muted {
            notificationManager.mutePR(reference.identifier)
        } else {
            notificationManager.unmutePR(reference.identifier)
        }
        activityMonitor.refreshNow()
    }
    private static func computeJiraConnectionState(
        config: Configuration,
        tokenPresent: Bool
    ) -> JiraConnectionState {
        guard tokenPresent,
              !config.jiraEmail.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              JiraAPIClient.isSupportedCloudServerURL(config.jiraServerURL) else {
            return .notConfigured
        }
        return .configured
    }


    deinit {
        activeRefreshTask?.cancel()
        ciWatchTask?.cancel()
        ciWatchTimer?.invalidate()
        directMentionTask?.cancel()
        mentionedRefreshTask?.cancel()
        recoveryRetryTask?.cancel()
        hoverDetailTasks.values.forEach { $0.cancel() }
    }

    private func setupBindings() {
        lastObservedAuthState = oauthManager.authState
        // The ledger follows the account the monitor actually queried, not whatever the credential
        // store says: the same pull request is a different conversation to two people, and a login
        // that was typed but never verified is not an identity.
        activityMonitor.$snapshot
            .map(\.account)
            .removeDuplicates()
            .sink { [weak self] (account: MonitorAccountKey?) in
                guard let self else { return }
                if let account {
                    self.notificationRecorder.bind(account: account)
                } else {
                    self.notificationRecorder.unbind()
                }
            }
            .store(in: &cancellables)

        // Update API client when auth state changes
        oauthManager.$authState
            .dropFirst()  // Skip initial value
            .sink { [weak self] authState in
                guard let self else { return }
                self.handleAuthStateChange(authState)
            }
            .store(in: &cancellables)

        // Forward rate limit info from API client
        apiClient.$rateLimitInfo
            .receive(on: DispatchQueue.main)
            .sink { [weak self] info in
                Task { @MainActor [weak self] in
                    self?.rateLimitInfo = info
                    self?.updateCIWatchTimer()
                }
            }
            .store(in: &cancellables)
        apiClient.$restRateLimitInfo
            .receive(on: DispatchQueue.main)
            .sink { [weak self] info in
                Task { @MainActor [weak self] in self?.restRateLimitInfo = info }
            }
            .store(in: &cancellables)

        // Re-evaluate the fast CI watch whenever the snapshot changes. Deriving it from
        // the single source of truth means any path that surfaces in-flight CI (main poll,
        // manual refresh, direct-mention maintenance, cache load, single-PR refresh) arms the
        // watch — no manual call site can be forgotten. Debounced so a burst of per-field
        // mutations during a refresh collapses into one evaluation, and so the closure reads
        // the committed `prList` rather than the pre-update value @Published delivers.
        $prList
            .debounce(for: .milliseconds(300), scheduler: DispatchQueue.main)
            .sink { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.updateCIWatchTimer()
                }
            }
            .store(in: &cancellables)

        // Observe Low Power Mode changes
        NotificationCenter.default.publisher(for: .NSProcessInfoPowerStateDidChange)
            .sink { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.handlePowerStateChange()
                }
            }
            .store(in: &cancellables)

        // Monitor network status for expensive connections (cellular/hotspot)
        networkMonitor.pathUpdateHandler = { [weak self] path in
            Task { @MainActor [weak self] in
                self?.handleNetworkChange(path)
            }
        }
        networkMonitor.start(queue: DispatchQueue.global(qos: .utility))
    }

    private func handleNetworkChange(_ path: NWPath) {
        let wasExpensive = isOnExpensiveNetwork
        isOnExpensiveNetwork = path.isExpensive
        updateActivityMonitorPause()

        guard configuration.pausePollingOnExpensiveNetwork else { return }

        if isOnExpensiveNetwork && !wasExpensive {
            timer?.invalidate()
            timer = nil
            stopCIWatchTimer(reason: "expensive_network")
            invalidateBackgroundRefreshWork(reason: "expensive_network")
            cancelRecoveryRetry()
        } else if !isOnExpensiveNetwork && wasExpensive {
            if oauthManager.authState.isAuthenticated {
                enablePolling(true)
            }
            updateCIWatchTimer()
        }
    }

    private func handlePowerStateChange() {
        let wasLowPowerMode = isLowPowerMode
        isLowPowerMode = ProcessInfo.processInfo.isLowPowerModeEnabled
        updateActivityMonitorPause()

        guard configuration.pausePollingInLowPowerMode else { return }

        if isLowPowerMode && !wasLowPowerMode {
            timer?.invalidate()
            timer = nil
            stopCIWatchTimer(reason: "low_power_mode")
            invalidateBackgroundRefreshWork(reason: "low_power_mode")
            cancelRecoveryRetry()
        } else if !isLowPowerMode && wasLowPowerMode {
            if oauthManager.authState.isAuthenticated {
                enablePolling(true)
            }
            updateCIWatchTimer()
        }
    }

    /// The activity monitor follows the same pause preferences as UI polling, so a low
    /// power mode or expensive network never triggers background activity reads.
    private func updateActivityMonitorPause() {
        let pausedByLowPower = isLowPowerMode && configuration.pausePollingInLowPowerMode
        let pausedByNetwork = isOnExpensiveNetwork && configuration.pausePollingOnExpensiveNetwork
        activityMonitor.setPaused(pausedByLowPower || pausedByNetwork)
    }

    private func handleAuthStateChange(_ authState: AuthState) {
        let previousAuthState = lastObservedAuthState
        lastObservedAuthState = authState
        guard previousAuthState != authState else { return }

        let credentialsChanged = previousAuthState.map {
            $0.accessToken != authState.accessToken || $0.authMethod != authState.authMethod
        } ?? true
        if credentialsChanged && authState.isAuthenticated {
            cancelRefreshWork(reason: "credentials_changed")
            notificationRecorder.unbind()
            activityMonitor.handleSignOut()
        }
        if !authState.isAuthenticated {
            notificationRecorder.unbind()
        }

        invalidateBackgroundRefreshWork(reason: "auth_state_change")
        apiClient.updateToken(authState.accessToken ?? "")

        if authState.isAuthenticated {
            foregroundRefreshGeneration += 1
            activeRefreshTask = nil
            queuedRefresh = false
            cancelRecoveryRetry(resetFailureCount: true)
            enablePolling(true, refreshTrigger: .auth, refreshIfNeeded: false)
            requestRefresh(trigger: .auth)
            startActivityMonitoring()
        } else {
            enablePolling(false)
            stopCIWatchTimer(reason: "sign_out")
            cancelRefreshWork(reason: "sign_out")
            // Cancels in-flight monitor work without deleting the account's stored
            // history: signing back in resumes from the same checkpoints.
            activityMonitor.handleSignOut()
            prList = .empty
            directMentionTracking = [:]
            hoverDetailTasks.values.forEach { $0.cancel() }
            hoverDetailTasks = [:]
            hoverDetailCache = [:]
            loadingHoverDetailPRIDs = []
            // Clear caches on sign-out
            PRCache.shared.clear()
            PRDetailCache.shared.clear()
            DirectMentionTrackingCache.shared.clear()
            AuthoredMentionReferenceCache.shared.clear()
            AvatarCache.shared.clear()
            lastDirectMentionDiscoveryAt = nil
            Self.saveDate(nil, forKey: Self.lastDirectMentionDiscoveryAtKey)
            lastMentionedRefreshStartedAt = nil
            lastMentionedRefreshSucceededAt = nil
            lastAuthoredMentionReferenceCoverageAt = nil
            lastAuthoredMentionReferenceCoverageUsername = nil
            Self.saveDate(nil, forKey: Self.lastMentionedRefreshSucceededAtKey)
            Self.saveDate(nil, forKey: Self.lastAuthoredMentionReferenceCoverageAtKey)
            UserDefaults.standard.removeObject(
                forKey: Self.lastAuthoredMentionReferenceCoverageUsernameKey
            )
        }
    }

    /// Load cached PR data on startup for immediate display. Legacy mentioned PRs
    /// stay in their own list; direct mention tracking is projected independently.
    func loadCachedData() {
        directMentionTracking = DirectMentionTrackingCache.shared.load()
        if var cached = PRCache.shared.load() {
            prepareCachedPRList(&cached)
            self.prList = cached
            updateCIWatchTimer()
            persistProjectedCaches()
        }
    }

    private func prepareCachedPRList(_ cached: inout PRList) {
        clearCmuxOpenStatus(in: &cached)

        let openPRs = filterByConfiguration(
            cached.pullRequests.filter {
                $0.category.isMyPR || $0.category == .reviewRequest
            }
        )
        let legacyMentionedPRs = filterByConfiguration(
            cached.mentionedPullRequests.filter {
                !(($0.mentionCount ?? 0) > 0 && directMentionTracking[$0.id] != nil)
            }
        )
        let mergedPRs = filterByConfiguration(cached.mergedPullRequests)
        let projection = projectDirectMentions(
            onto: openPRs,
            mentionedPullRequests: legacyMentionedPRs,
            mergedPRs: mergedPRs
        )

        cached.pullRequests = projection.pullRequests
        cached.mentionedPullRequests = projection.mentionedPullRequests
        cached.directMentionPullRequests = projection.directMentionPullRequests
        cached.mergedPullRequests = mergedPRs.map { pr in
            var copy = pr
            copy.mentionCount = nil
            return copy
        }
        applyReadState(to: &cached)
    }

    func enablePolling(_ enabled: Bool) {
        enablePolling(enabled, refreshTrigger: .timer, refreshIfNeeded: true)
    }

    private func enablePolling(_ enabled: Bool, refreshTrigger: RefreshTrigger, refreshIfNeeded: Bool) {
        if !enabled {
            timer?.invalidate()
            timer = nil
            stopCIWatchTimer(reason: "polling_disabled")
            cancelRecoveryRetry()
            return
        }

        guard oauthManager.authState.isAuthenticated else { return }

        if refreshIfNeeded {
            // Check if we need to refresh on open
            let isFirstOpen = !prList.hasUsableData && prList.error == nil && !prList.isLoading
            let timeSinceLastUpdate = Date().timeIntervalSince(prList.lastUpdated)
            let isStale = timeSinceLastUpdate >= configuration.refreshInterval
            if isFirstOpen || configuration.refreshOnOpen || isStale {
                requestRefresh(trigger: refreshTrigger)
            }
        }

        // Only create timer if not already running
        if timer?.isValid == true {
            return
        }

        // Skip timer creation if in Low Power Mode and setting is enabled
        if isLowPowerMode && configuration.pausePollingInLowPowerMode {
            return
        }

        // Skip timer creation if on expensive network and setting is enabled
        if isOnExpensiveNetwork && configuration.pausePollingOnExpensiveNetwork {
            return
        }

        // Schedule periodic refresh using .common mode so timer fires during scrolling
        let interval = max(configuration.refreshInterval, 60)
        let newTimer = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.requestRefresh(trigger: .timer)
            }
        }
        RunLoop.main.add(newTimer, forMode: .common)
        timer = newTimer
    }

    func clearDirectMentionTracking() {
        invalidateBackgroundRefreshWork(reason: "cache_cleared")
        directMentionTracking = [:]
        DirectMentionTrackingCache.shared.clear()
        let projection = DirectMentionProjector.project(
            entries: [:],
            onto: prList.pullRequests,
            mentionedPullRequests: prList.mentionedPullRequests,
            mergedIDs: Set(prList.mergedPullRequests.map(\.id))
        )
        prList.pullRequests = projection.pullRequests
        prList.mentionedPullRequests = projection.mentionedPullRequests
        prList.directMentionPullRequests = []
    }

    func refresh() {
        requestRefresh(trigger: .manual)
    }

    private func requestRefresh(trigger: RefreshTrigger) {
        if trigger != .recovery {
            cancelRecoveryRetry()
        }

        guard oauthManager.authState.isAuthenticated,
              let username = oauthManager.authState.username else {
            return
        }

        guard configuration.isValid else {
            let error = ConfigurationError.invalidRefreshInterval
            prList.isLoading = false
            prList.error = error
            refreshState = .error(error)
            consecutiveTransientFailures = 0
            return
        }

        if trigger != .manual, isRateLimitCritical {
            let resetDate = rateLimitInfo.resetDate
            logger.warning(
                "Skipping refresh due to low rate limit: trigger=\(trigger.rawValue, privacy: .public) remaining=\(self.rateLimitInfo.remaining, privacy: .public)/\(self.rateLimitInfo.limit, privacy: .public) threshold=\(Self.criticalRateLimitThresholdPercent, privacy: .public)% resumeAt=\(resetDate.ISO8601Format(), privacy: .public)"
            )
            scheduleRateLimitResume(at: resetDate)
            return
        }

        guard activeRefreshTask == nil else {
            if !queuedRefresh {
                logger.info("Coalescing refresh request: trigger=\(trigger.rawValue, privacy: .public)")
            }
            queuedRefresh = true
            return
        }

        startRefresh(username: username, trigger: trigger)
    }

    private func startRefresh(username: String, trigger: RefreshTrigger) {
        let refreshGeneration = foregroundRefreshGeneration
        // Stamped here and nowhere else: this is the last moment before the work goes async, so it
        // is the only point where "which activation asked for this round" is still a fact.
        roundStamp.begin(savedViewsRoundTicketProvider?())
        let hadUsableData = prList.hasUsableData
        let visiblePRs = prList.allPRs
        refreshState = .loading
        prList.isLoading = true
        prList.error = nil

        logger.info(
            "Starting refresh: trigger=\(trigger.rawValue, privacy: .public) staleData=\((hadUsableData ? "true" : "false"), privacy: .public)"
        )

        activeRefreshTask = Task { @MainActor [weak self] in
            guard let self else { return }
            #if GHPR_PROFILE
            let profile = PerformanceProfile.begin("RefreshWallTime")
            defer { PerformanceProfile.end(profile) }
            #endif
            defer {
                if self.foregroundRefreshGeneration == refreshGeneration {
                    self.activeRefreshTask = nil
                    if self.queuedRefresh {
                        self.queuedRefresh = false
                        self.requestRefresh(trigger: .queued)
                    }
                }
            }

            do {
                let onProgress: @Sendable ([PullRequest], [PullRequest], GitHubAPIClient.IncrementalStage) async -> Void = { [weak self] openPRs, mergedPRs, stage in
                    guard let self else { return }
                    await self.applyIncrementalProgress(
                        openPRs: openPRs,
                        mergedPRs: mergedPRs,
                        stage: stage,
                        generation: refreshGeneration,
                        username: username
                    )
                }

                let result = try await self.apiClient.fetchIncremental(
                    username: username,
                    existingPRs: visiblePRs,
                    onProgress: onProgress
                )
                guard self.canPublishForegroundRefresh(
                    generation: refreshGeneration,
                    username: username
                ) else {
                    return
                }
                let mentionedRefreshPublishVersion = self.mentionedRefreshPublishVersion
                let unfilteredOpenPRs = result.openPRs
                let unfilteredMergedPRs = result.mergedPRs
                var prs = self.filterByConfiguration(result.openPRs)
                var mergedPRs = self.filterByConfiguration(result.mergedPRs)
                var mentionedPRs = self.filterByConfiguration(
                    self.prList.mentionedPullRequests
                )
                var directMentionPRs = self.filterByConfiguration(
                    self.prList.directMentionPullRequests
                )
                mentionedPRs = await self.apiClient.refreshMentionedCIStatuses(mentionedPRs)
                guard self.canPublishForegroundRefresh(
                    generation: refreshGeneration,
                    username: username
                ) else {
                    return
                }
                directMentionPRs = await self.apiClient.refreshMentionedCIStatuses(
                    directMentionPRs
                )
                guard self.canPublishForegroundRefresh(
                    generation: refreshGeneration,
                    username: username
                ) else {
                    return
                }
                mentionedPRs = self.filterByConfiguration(mentionedPRs)
                directMentionPRs = self.filterByConfiguration(directMentionPRs)

                self.applyReadState(to: &prs)
                self.applyReadState(to: &mentionedPRs)
                self.applyReadState(to: &directMentionPRs)
                self.applyReadState(to: &mergedPRs)

                logger.info(
                    "After filters: \(prs.count) open PRs, \(mentionedPRs.count) mentioned PRs, \(directMentionPRs.count) direct mention PRs, \(mergedPRs.count) merged PRs"
                )

                // Enrich PRs with Jira tickets from body (fetches only for uncached PRs)
                do {
                    let jiraCache = try await apiClient.fetchJiraTickets(
                        for: prs + directMentionPRs + mergedPRs
                    )
                    guard self.canPublishForegroundRefresh(
                        generation: refreshGeneration,
                        username: username
                    ) else {
                        return
                    }
                    GitHubAPIClient.applyJiraTickets(to: &prs, cache: jiraCache)
                    GitHubAPIClient.applyJiraTickets(to: &directMentionPRs, cache: jiraCache)
                    GitHubAPIClient.applyJiraTickets(to: &mergedPRs, cache: jiraCache)
                } catch {
                    logger.error("Failed to enrich Jira tickets: \(error.localizedDescription)")
                }
                guard self.canPublishForegroundRefresh(
                    generation: refreshGeneration,
                    username: username
                ) else {
                    return
                }

                await enrichJiraMetadata(
                    openPRs: &prs,
                    mentionedPRs: &mentionedPRs,
                    directMentionPRs: &directMentionPRs,
                    mergedPRs: &mergedPRs
                )
                guard self.canPublishForegroundRefresh(
                    generation: refreshGeneration,
                    username: username
                ) else {
                    return
                }

                await refreshBaseUpdateStatuses(prs: &prs)
                guard self.canPublishForegroundRefresh(
                    generation: refreshGeneration,
                    username: username
                ) else {
                    return
                }
                await refreshCmuxOpenStatuses(
                    openPRs: &prs,
                    mentionedPRs: &mentionedPRs,
                    directMentionPRs: &directMentionPRs,
                    mergedPRs: &mergedPRs
                )
                guard self.canPublishForegroundRefresh(
                    generation: refreshGeneration,
                    username: username
                ) else {
                    return
                }
                if self.mentionedRefreshPublishVersion != mentionedRefreshPublishVersion {
                    mentionedPRs = self.filterByConfiguration(
                        self.prList.mentionedPullRequests
                    )
                    self.applyReadState(to: &mentionedPRs)
                }
                self.updateDirectMentionTrackingRows(from: directMentionPRs)

                let projection = projectDirectMentions(
                    onto: prs,
                    mentionedPullRequests: mentionedPRs,
                    mergedPRs: mergedPRs
                )
                let newPRList = PRList(
                    lastUpdated: Date(),
                    pullRequests: projection.pullRequests,
                    mentionedPullRequests: projection.mentionedPullRequests,
                    directMentionPullRequests: projection.directMentionPullRequests,
                    mergedPullRequests: mergedPRs.map { pr in
                        var copy = pr
                        copy.mentionCount = nil
                        return copy
                    },
                    isLoading: false,
                    error: nil
                )
                guard self.canPublishForegroundRefresh(
                    generation: refreshGeneration,
                    username: username
                ) else {
                    return
                }
                // One assignment for the whole round: the moment, the account, the configuration it
                // was gathered under, and the list itself land together, so no reader can see a
                // stamp pointing at a different list.
                self.lastPublishedRound = PublishedRound(
                    at: newPRList.lastUpdated,
                    username: username,
                    collectionFingerprint: Self.collectionFingerprint(self.configuration),
                    prList: newPRList
                )
                // Move the stamp with the round it belongs to; leaving the old one in place would
                // let a later push read a previous round's activation.
                self.roundStamp.publish()
                self.prList = newPRList
                self.applyReadState(to: &self.prList)
                self.refreshState = .idle
                self.consecutiveTransientFailures = 0
                self.cancelRecoveryRetry(resetFailureCount: true)

                self.persistProjectedCaches()
                self.updateCIWatchTimer()
                self.scheduleMentionedRefreshIfNeeded(
                    username: username,
                    openPRs: unfilteredOpenPRs,
                    mergedPRs: unfilteredMergedPRs,
                    mode: hadUsableData ? .hot : .cold
                )
                self.scheduleDirectMentionMaintenanceIfNeeded(username: username)
                logger.info(
                    "Refresh succeeded: trigger=\(trigger.rawValue, privacy: .public) openPRs=\(self.prList.pullRequests.count, privacy: .public) mentionedPRs=\(self.prList.mentionedPullRequests.count, privacy: .public) directMentionPRs=\(self.prList.directMentionPullRequests.count, privacy: .public) mergedPRs=\(self.prList.mergedPullRequests.count, privacy: .public)"
                )

            } catch {
                if error is CancellationError || ((error as? APIError)?.isCancellation == true) {
                    if self.oauthManager.authState.isAuthenticated {
                        self.prList.isLoading = false
                        self.prList.error = nil
                        self.refreshState = .idle
                    }
                    logger.debug("Refresh cancelled: trigger=\(trigger.rawValue, privacy: .public)")
                    return
                }

                // Try to fallback to stale cache on API error
                if !self.prList.hasUsableData,
                   var cached = PRCache.shared.load() {
                    self.prepareCachedPRList(&cached)
                    self.prList = cached
                    self.prList.error = error
                } else {
                    self.prList.isLoading = false
                    self.prList.error = error
                }
                self.refreshState = .error(error)

                let showingStaleData = self.prList.hasUsableData
                logger.error(
                    "Refresh failed: trigger=\(trigger.rawValue, privacy: .public) staleData=\((showingStaleData ? "true" : "false"), privacy: .public) error=\(error.localizedDescription, privacy: .public)"
                )

                if !self.queuedRefresh {
                    self.scheduleRecoveryRetry(after: error, trigger: trigger, showingStaleData: showingStaleData)
                }
                self.scheduleDirectMentionMaintenanceIfNeeded(
                    username: username,
                    allowDiscovery: false
                )
                self.updateCIWatchTimer()
            }
        }
    }

    /// Apply `fetchIncremental` progress frame to the published `prList`. Runs on
    /// MainActor. Filters (repositories, drafts) are applied here so the partial
    /// view is consistent with user settings; mention state is projected from the
    /// current tracking store without changing the row's category or placement.
    private func applyIncrementalProgress(
        openPRs: [PullRequest],
        mergedPRs: [PullRequest],
        stage: GitHubAPIClient.IncrementalStage,
        generation: Int,
        username: String
    ) {
        #if GHPR_PROFILE
        let profile = PerformanceProfile.begin("RefreshPublication")
        defer { PerformanceProfile.end(profile) }
        #endif
        guard canPublishForegroundRefresh(generation: generation, username: username) else {
            return
        }
        let filteredOpen = filterByConfiguration(openPRs)
        let filteredMerged = filterByConfiguration(mergedPRs)
        let projection = projectDirectMentions(
            onto: filteredOpen,
            mentionedPullRequests: prList.mentionedPullRequests,
            mergedPRs: filteredMerged
        )

        var updated = prList
        updated.pullRequests = projection.pullRequests
        updated.mentionedPullRequests = projection.mentionedPullRequests
        updated.directMentionPullRequests = projection.directMentionPullRequests
        updated.mergedPullRequests = filteredMerged.map { pr in
            var copy = pr
            copy.mentionCount = nil
            return copy
        }
        updated.isLoading = true
        updated.error = nil
        applyReadState(to: &updated)
        prList = updated
        logger.debug(
            "Incremental progress: stage=\(stage.rawValue, privacy: .public) open=\(projection.pullRequests.count, privacy: .public) mentioned=\(projection.mentionedPullRequests.count, privacy: .public) directMentions=\(projection.directMentionPullRequests.count, privacy: .public) merged=\(filteredMerged.count, privacy: .public)"
        )
    }

    private func scheduleMentionedRefreshIfNeeded(
        username: String,
        openPRs: [PullRequest],
        mergedPRs: [PullRequest],
        mode: GitHubAPIClient.MentionRefreshMode
    ) {
        guard oauthManager.authState.isAuthenticated,
              oauthManager.authState.username == username,
              configuration.isValid else {
            return
        }
        guard mentionedRefreshTask == nil else {
            logger.info("Skipping mentioned refresh because a previous run is still active")
            return
        }
        guard !isRateLimitCritical,
              rateLimitInfo.hasHeadroomForMentions else {
            logger.info("Skipping mentioned refresh because rate limit floor is active")
            return
        }
        guard !isAutomaticRecoveryPaused else {
            logger.info("Skipping mentioned refresh because background polling is paused")
            return
        }

        let now = Date()
        if let lastMentionedRefreshStartedAt,
           now.timeIntervalSince(lastMentionedRefreshStartedAt) < Self.mentionedRefreshThrottle {
            logger.debug("Skipping mentioned refresh due to 30-minute throttle")
            return
        }

        let effectiveMode = effectiveMentionRefreshMode(
            requestedMode: mode,
            username: username
        )
        let options = mentionRefreshOptions(
            mode: effectiveMode,
            username: username,
            now: now
        )
        lastMentionedRefreshStartedAt = now
        let generation = backgroundRefreshGeneration
        logger.info(
            "Starting background mentioned refresh: mode=\(String(describing: effectiveMode), privacy: .public) authoredWindowDays=\(options.authoredReferenceDaysBack, privacy: .public)"
        )

        mentionedRefreshTask = Task(priority: .utility) { @MainActor [weak self] in
            guard let self else { return }
            let activityToken = ProcessInfo.processInfo.beginActivity(
                options: .userInitiatedAllowingIdleSystemSleep,
                reason: "Background mentioned PR refresh"
            )
            defer {
                ProcessInfo.processInfo.endActivity(activityToken)
                if self.backgroundRefreshGeneration == generation {
                    self.mentionedRefreshTask = nil
                }
            }

            let onProgress: @Sendable ([PullRequest]) async -> Void = { [weak self] partial in
                guard let self else { return }
                await self.applyMentionedProgress(
                    partial,
                    generation: generation,
                    username: username
                )
            }

            do {
                var mentionedPRs = try await self.apiClient.fetchMentionedPullRequests(
                    username: username,
                    openPRs: openPRs,
                    mergedPRs: mergedPRs,
                    options: options,
                    onProgress: onProgress
                )
                guard self.canApplyMentionedRefresh(
                    generation: generation,
                    username: username
                ) else {
                    return
                }

                mentionedPRs = self.filterByConfiguration(mentionedPRs)
                self.applyReadState(to: &mentionedPRs)

                do {
                    let jiraCache = try await self.apiClient.fetchJiraTickets(for: mentionedPRs)
                    GitHubAPIClient.applyJiraTickets(to: &mentionedPRs, cache: jiraCache)
                } catch {
                    logger.error(
                        "Failed to enrich mentioned Jira tickets: \(error.localizedDescription)"
                    )
                }

                guard self.canApplyMentionedRefresh(
                    generation: generation,
                    username: username
                ) else {
                    return
                }

                var emptyOpenPRs: [PullRequest] = []
                var emptyMergedPRs: [PullRequest] = []
                var emptyDirectMentionPRs: [PullRequest] = []
                await self.enrichJiraMetadata(
                    openPRs: &emptyOpenPRs,
                    mentionedPRs: &mentionedPRs,
                    directMentionPRs: &emptyDirectMentionPRs,
                    mergedPRs: &emptyMergedPRs
                )
                await self.refreshCmuxOpenStatuses(
                    openPRs: &emptyOpenPRs,
                    mentionedPRs: &mentionedPRs,
                    directMentionPRs: &emptyDirectMentionPRs,
                    mergedPRs: &emptyMergedPRs
                )

                guard self.canApplyMentionedRefresh(
                    generation: generation,
                    username: username
                ) else {
                    return
                }

                self.prList.mentionedPullRequests = mentionedPRs
                self.mentionedRefreshPublishVersion &+= 1
                self.prList.error = nil
                self.recordMentionedRefreshSucceeded(
                    mode: effectiveMode,
                    username: username,
                    at: Date()
                )
                self.applyDirectMentionProjectionAndPersist()
                logger.info(
                    "Background mentioned refresh succeeded: mentionedPRs=\(mentionedPRs.count, privacy: .public)"
                )
            } catch {
                if error is CancellationError || ((error as? APIError)?.isCancellation == true) {
                    logger.debug("Background mentioned refresh cancelled")
                    return
                }
                logger.error(
                    "Background mentioned refresh failed: \(error.localizedDescription, privacy: .public)"
                )
            }
        }
    }

    private func effectiveMentionRefreshMode(
        requestedMode: GitHubAPIClient.MentionRefreshMode,
        username: String
    ) -> GitHubAPIClient.MentionRefreshMode {
        if requestedMode == .hot, !hasAuthoredMentionReferenceCoverage(for: username) {
            return .cold
        }
        return requestedMode
    }

    private func mentionRefreshOptions(
        mode: GitHubAPIClient.MentionRefreshMode,
        username: String,
        now: Date
    ) -> GitHubAPIClient.MentionRefreshOptions {
        let authoredCoverageAt = hasAuthoredMentionReferenceCoverage(for: username)
            ? lastAuthoredMentionReferenceCoverageAt
            : nil
        let authoredGapDays = gapDaysBack(since: authoredCoverageAt, now: now)
        let candidateGapDays = gapDaysBack(since: lastMentionedRefreshSucceededAt, now: now)
        return GitHubAPIClient.MentionRefreshOptions.background(
            mode: mode,
            authoredReferenceDaysBack: mode == .hot ? authoredGapDays : nil,
            descriptionCandidateDaysBack: mode == .hot ? candidateGapDays : nil
        )
    }

    private func gapDaysBack(since date: Date?, now: Date) -> Int? {
        guard let date else { return nil }
        let elapsed = max(0, now.timeIntervalSince(date))
        return max(1, Int(ceil(elapsed / 86_400))) + 1
    }

    private func recordMentionedRefreshSucceeded(
        mode: GitHubAPIClient.MentionRefreshMode,
        username: String,
        at date: Date
    ) {
        lastMentionedRefreshSucceededAt = date
        lastAuthoredMentionReferenceCoverageAt = date
        lastAuthoredMentionReferenceCoverageUsername = username
        Self.saveDate(date, forKey: Self.lastMentionedRefreshSucceededAtKey)
        Self.saveDate(date, forKey: Self.lastAuthoredMentionReferenceCoverageAtKey)
        UserDefaults.standard.set(
            username,
            forKey: Self.lastAuthoredMentionReferenceCoverageUsernameKey
        )

        if mode == .cold {
            logger.debug("Recorded cold mentioned refresh coverage timestamp")
        }
    }

    private func hasAuthoredMentionReferenceCoverage(for username: String) -> Bool {
        lastAuthoredMentionReferenceCoverageAt != nil &&
            lastAuthoredMentionReferenceCoverageUsername?
                .caseInsensitiveCompare(username) == .orderedSame
    }

    private func canApplyMentionedRefresh(generation: Int, username: String) -> Bool {
        backgroundRefreshGeneration == generation &&
            oauthManager.authState.isAuthenticated &&
            oauthManager.authState.username == username &&
            !isAutomaticRecoveryPaused &&
            configuration.isValid
    }

    private func applyMentionedProgress(
        _ partial: [PullRequest],
        generation: Int,
        username: String
    ) {
        guard canApplyMentionedRefresh(generation: generation, username: username) else {
            return
        }
        prList.mentionedPullRequests = filterByConfiguration(partial)
        mentionedRefreshPublishVersion &+= 1
        applyReadState(to: &prList.mentionedPullRequests)
        applyDirectMentionProjection()
        logger.debug(
            "Mentioned refresh progress: published \(self.prList.mentionedPullRequests.count, privacy: .public) partial mentioned PRs"
        )
    }

    private func scheduleDirectMentionMaintenanceIfNeeded(
        username: String,
        allowDiscovery: Bool = true
    ) {
        guard oauthManager.authState.isAuthenticated,
              oauthManager.authState.username == username,
              configuration.isValid else { return }
        guard directMentionTask == nil else {
            logger.info("Skipping direct mention maintenance because a previous run is still active")
            return
        }
        guard !isRateLimitCritical,
              rateLimitInfo.hasHeadroomForMentions else {
            logger.info("Skipping direct mention maintenance because rate limit floor is active")
            return
        }
        guard !isAutomaticRecoveryPaused else {
            logger.info("Skipping direct mention maintenance because background polling is paused")
            return
        }

        let now = Date()
        let shouldDiscover = allowDiscovery && (lastDirectMentionDiscoveryAt.map {
            now.timeIntervalSince($0) >= Self.directMentionDiscoveryInterval
        } ?? true)
        let discoveryStartedAt = shouldDiscover ? now : nil

        let generation = backgroundRefreshGeneration
        let entries = scopedDirectMentionTracking()
        let scopedIDs = Set(directMentionTracking.keys)
        directMentionTask = Task(priority: .utility) { @MainActor [weak self] in
            guard let self else { return }
            let activityToken = ProcessInfo.processInfo.beginActivity(
                options: .userInitiatedAllowingIdleSystemSleep,
                reason: "Background direct mention maintenance"
            )
            defer {
                ProcessInfo.processInfo.endActivity(activityToken)
                if self.backgroundRefreshGeneration == generation {
                    self.directMentionTask = nil
                }
            }

            guard !Task.isCancelled else { return }
            let refreshResult = await self.apiClient.refreshTrackedMentions(
                username: username,
                entries: entries
            )
            guard self.canApplyDirectMentionWork(generation: generation, username: username) else { return }
            self.applyDirectMentionRefresh(refreshResult, generation: generation, username: username)

            guard self.rateLimitInfo.hasHeadroomForMentions,
                  !self.isRateLimitCritical else {
                return
            }
            guard shouldDiscover,
                  !Task.isCancelled,
                  self.canApplyDirectMentionWork(generation: generation, username: username) else {
                return
            }
            let startedAt = discoveryStartedAt ?? now
            self.lastDirectMentionDiscoveryAt = startedAt
            Self.saveDate(startedAt, forKey: Self.lastDirectMentionDiscoveryAtKey)
            let discoveryResult = await self.apiClient.discoverDirectMentions(
                username: username,
                configuration: self.configuration,
                existingEntries: self.scopedDirectMentionTracking()
            )
            guard self.canApplyDirectMentionWork(generation: generation, username: username) else { return }
            self.applyDirectMentionDiscovery(
                discoveryResult,
                generation: generation,
                username: username,
                startedAt: startedAt,
                scopedIDs: scopedIDs
            )
        }
    }

    private func canApplyDirectMentionWork(generation: Int, username: String) -> Bool {
        backgroundRefreshGeneration == generation &&
            oauthManager.authState.isAuthenticated &&
            oauthManager.authState.username == username &&
            !isAutomaticRecoveryPaused &&
            configuration.isValid
    }

    private func applyDirectMentionRefresh(
        _ result: GitHubAPIClient.DirectMentionRefreshResult,
        generation: Int,
        username: String
    ) {
        guard canApplyDirectMentionWork(generation: generation, username: username) else { return }

        var changed = false
        for (id, baseSource) in result.baseSources {
            guard let current = directMentionTracking[id],
                  current.source == baseSource,
                  !result.failedIDs.contains(id) else {
                continue
            }

            if result.closedIDs.contains(id) {
                directMentionTracking.removeValue(forKey: id)
                prList.directMentionPullRequests.removeAll { $0.id == id }
                changed = true
                continue
            }
            if let refreshed = result.refreshed[id] {
                let rebased = rebaseDirectMentionEntry(refreshed, preserving: current)
                if current != rebased
                    || current.pullRequest.isDraft != rebased.pullRequest.isDraft
                    || current.pullRequest.repositoryIsArchived != rebased.pullRequest.repositoryIsArchived {
                    directMentionTracking[id] = rebased
                    changed = true
                }
            }
        }

        guard changed else { return }
        applyDirectMentionProjectionAndPersist()
    }
    private func rebaseDirectMentionEntry(
        _ refreshed: DirectMentionTrackingEntry,
        preserving current: DirectMentionTrackingEntry
    ) -> DirectMentionTrackingEntry {
        var rebased = refreshed
        rebased.pullRequest.graphqlNodeId = current.pullRequest.graphqlNodeId
        rebased.pullRequest.lastCommitAt = current.pullRequest.lastCommitAt
        rebased.pullRequest.headCommitOid = current.pullRequest.headCommitOid
        rebased.pullRequest.baseRefName = current.pullRequest.baseRefName
        rebased.pullRequest.headRefName = current.pullRequest.headRefName
        rebased.pullRequest.baseNeedsUpdate = current.pullRequest.baseNeedsUpdate
        rebased.pullRequest.approvalAuthors = current.pullRequest.approvalAuthors
        rebased.pullRequest.changesRequestedAuthors = current.pullRequest.changesRequestedAuthors
        rebased.pullRequest.reviewThreads = current.pullRequest.reviewThreads
        rebased.pullRequest.category = current.pullRequest.category
        rebased.pullRequest.ciStatus = current.pullRequest.ciStatus
        rebased.pullRequest.checkSuccessCount = current.pullRequest.checkSuccessCount
        rebased.pullRequest.checkFailureCount = current.pullRequest.checkFailureCount
        rebased.pullRequest.checkPendingCount = current.pullRequest.checkPendingCount
        rebased.pullRequest.githubCIState = current.pullRequest.githubCIState
        rebased.pullRequest.myLastReviewState = current.pullRequest.myLastReviewState
        rebased.pullRequest.myLastReviewAt = current.pullRequest.myLastReviewAt
        rebased.pullRequest.reviewRequestedAt = current.pullRequest.reviewRequestedAt
        rebased.pullRequest.myThreadsAllResolved = current.pullRequest.myThreadsAllResolved
        rebased.pullRequest.approvalCount = current.pullRequest.approvalCount
        rebased.pullRequest.changesRequestedCount = current.pullRequest.changesRequestedCount
        rebased.pullRequest.ciExtendedInfo = current.pullRequest.ciExtendedInfo
        rebased.pullRequest.jiraTicket = current.pullRequest.jiraTicket
        rebased.pullRequest.jiraTitle = current.pullRequest.jiraTitle
        rebased.pullRequest.jiraLabels = current.pullRequest.jiraLabels
        rebased.pullRequest.jiraProjectKey = current.pullRequest.jiraProjectKey
        rebased.pullRequest.jiraStatusName = current.pullRequest.jiraStatusName
        rebased.pullRequest.jiraStatusCategoryKey = current.pullRequest.jiraStatusCategoryKey
        rebased.pullRequest.jiraUpdatedAt = current.pullRequest.jiraUpdatedAt
        rebased.pullRequest.jiraMetadataFetchedAt = current.pullRequest.jiraMetadataFetchedAt
        rebased.pullRequest.isOpenInCmux = current.pullRequest.isOpenInCmux
        rebased.pullRequest.mentionCount = nil
        return rebased
    }


    private func applyDirectMentionDiscovery(
        _ result: GitHubAPIClient.DirectMentionDiscoveryResult,
        generation: Int,
        username: String,
        startedAt: Date,
        scopedIDs: Set<Int>
    ) {
        guard canApplyDirectMentionWork(generation: generation, username: username) else { return }

        let now = Date()
        var changed = false
        for (id, discovered) in result.discovered {
            guard PullRequestFilter.includes(
                repoFullName: discovered.pullRequest.repoFullName,
                isArchived: discovered.pullRequest.repositoryIsArchived,
                isDraft: discovered.pullRequest.isDraft,
                configuration: configuration
            ) else {
                continue
            }
            let candidate = directMentionTracking[id].map {
                rebaseDirectMentionEntry(discovered, preserving: $0)
            } ?? discovered
            if directMentionTracking[id] != candidate {
                directMentionTracking[id] = candidate
                changed = true
            }
        }

        for id in result.seenIDs {
            guard var entry = directMentionTracking[id] else { continue }
            let seenAt = max(entry.lastSeenAt, now)
            if entry.lastSeenAt != seenAt {
                entry.lastSeenAt = seenAt
                directMentionTracking[id] = entry
                changed = true
            }
        }

        if result.isComplete {
            for (id, entry) in directMentionTracking
            where scopedIDs.contains(id) &&
                !result.seenIDs.contains(id) &&
                entry.lastSeenAt <= startedAt {
                directMentionTracking.removeValue(forKey: id)
                changed = true
            }
        }

        guard changed else { return }
        applyDirectMentionProjectionAndPersist()
    }

    private func scopedDirectMentionTracking() -> [Int: DirectMentionTrackingEntry] {
        directMentionTracking.filter { _, entry in
            PullRequestFilter.includes(
                repoFullName: entry.pullRequest.repoFullName,
                isArchived: entry.pullRequest.repositoryIsArchived,
                isDraft: entry.pullRequest.isDraft,
                configuration: configuration
            )
        }
    }

    private func projectDirectMentions(
        onto openPRs: [PullRequest],
        mentionedPullRequests: [PullRequest],
        mergedPRs: [PullRequest]
    ) -> DirectMentionProjection {
        DirectMentionProjector.project(
            entries: scopedDirectMentionTracking(),
            onto: openPRs,
            mentionedPullRequests: mentionedPullRequests,
            mergedIDs: Set(mergedPRs.map(\.id))
        )
    }

    private func applyDirectMentionProjectionAndPersist() {
        applyDirectMentionProjection()
        persistProjectedCaches(forceTrackingWrite: true)
        updateCIWatchTimer()
    }
    
    private func updateDirectMentionTrackingRows(from pullRequests: [PullRequest]) {
        for pullRequest in pullRequests {
            guard var entry = directMentionTracking[pullRequest.id] else { continue }
            entry.pullRequest = pullRequest
            entry.pullRequest.mentionCount = nil
            directMentionTracking[pullRequest.id] = entry
        }
    }

    private func applyDirectMentionProjection() {
        let projection = projectDirectMentions(
            onto: prList.pullRequests,
            mentionedPullRequests: prList.mentionedPullRequests,
            mergedPRs: prList.mergedPullRequests
        )
        prList.pullRequests = projection.pullRequests
        prList.mentionedPullRequests = projection.mentionedPullRequests
        prList.directMentionPullRequests = projection.directMentionPullRequests
        prList.mergedPullRequests = prList.mergedPullRequests.map { pr in
            var copy = pr
            copy.mentionCount = nil
            return copy
        }
        applyReadState(to: &prList)
    }

    private func persistProjectedCaches(forceTrackingWrite: Bool = false) {
        DirectMentionTrackingCache.shared.save(
            directMentionTracking,
            force: forceTrackingWrite
        )
        PRCache.shared.saveInBackground(prList)
    }
    private func filterByConfiguration(_ prs: [PullRequest]) -> [PullRequest] {
        PullRequestFilter.apply(prs, configuration: configuration)
    }
    private func enrichJiraMetadata(
        openPRs: inout [PullRequest],
        mentionedPRs: inout [PullRequest],
        directMentionPRs: inout [PullRequest],
        mergedPRs: inout [PullRequest]
    ) async {
        guard jiraConnectionState != .unauthorized else { return }
        var issueKeys: Set<String> = []
        for list in [openPRs, mentionedPRs, directMentionPRs, mergedPRs] {
            for pr in list {
                if let ticket = pr.jiraTicket {
                    issueKeys.insert(JiraMetadataCache.normalizeIssueKey(ticket))
                }
            }
        }
        guard !issueKeys.isEmpty else { return }

        guard let serverURL = JiraAPIClient.normalizedServerURL(configuration.jiraServerURL),
              JiraAPIClient.isSupportedCloudServerURL(serverURL) else { return }
        let email = configuration.jiraEmail.trimmingCharacters(in: .whitespacesAndNewlines)
        let token = Keychain.loadJiraAPIToken()
        guard !email.isEmpty, !token.isEmpty else { return }

        var metadata: [String: JiraIssueMetadata] = [:]
        do {
            metadata = try await jiraClient.fetchMetadata(
                for: issueKeys,
                serverURL: serverURL,
                email: email,
                apiToken: token,
                refreshInterval: configuration.jiraRefreshInterval
            )
        } catch {
            logger.error("Failed to enrich Jira metadata: \(error.localizedDescription, privacy: .public)")
        }

        // Apply whatever metadata we got (may be empty on hard failure, partial on
        // partial failure) and then mark every PR with a ticket as attempted, so the
        // UI stops showing the "Loading" placeholder even when Jira is unreachable.
        applyJiraMetadata(metadata, in: &openPRs)
        applyJiraMetadata(metadata, in: &mentionedPRs)
        applyJiraMetadata(metadata, in: &directMentionPRs)
        applyJiraMetadata(metadata, in: &mergedPRs)
    }

    private func applyJiraMetadata(_ metadata: [String: JiraIssueMetadata], in prs: inout [PullRequest]) {
        let now = Date()
        for index in prs.indices {
            guard let ticket = prs[index].jiraTicket.map(JiraMetadataCache.normalizeIssueKey) else {
                continue
            }
            if let issue = metadata[ticket] {
                prs[index].jiraLabels = issue.labels
                prs[index].jiraProjectKey = issue.projectKey
                prs[index].jiraTitle = issue.title
                prs[index].jiraStatusName = issue.statusName
                prs[index].jiraStatusCategoryKey = issue.statusCategoryKey
                prs[index].jiraUpdatedAt = issue.updatedAt
                prs[index].jiraMetadataFetchedAt = issue.fetchedAt
            } else {
                prs[index].jiraLabels = prs[index].jiraLabels ?? []
                prs[index].jiraMetadataFetchedAt = prs[index].jiraMetadataFetchedAt ?? now
            }
        }
    }

    private func cancelRefreshWork(reason: String) {
        foregroundRefreshGeneration += 1
        lastPublishedRound = nil
        activeRefreshTask?.cancel()
        activeRefreshTask = nil
        queuedRefresh = false
        directMentionTask?.cancel()
        directMentionTask = nil
        mentionedRefreshTask?.cancel()
        mentionedRefreshTask = nil
        cancelRecoveryRetry(resetFailureCount: true)
        refreshState = .idle
        logger.info("Cancelled refresh work: reason=\(reason, privacy: .public)")
    }

    private func canPublishForegroundRefresh(generation: Int, username: String) -> Bool {
        foregroundRefreshGeneration == generation &&
            oauthManager.authState.isAuthenticated &&
            oauthManager.authState.username == username &&
            !Task.isCancelled
    }

    private func invalidateBackgroundRefreshWork(reason: String) {
        backgroundRefreshGeneration += 1
        lastDirectMentionDiscoveryAt = nil
        Self.saveDate(nil, forKey: Self.lastDirectMentionDiscoveryAtKey)
        lastMentionedRefreshStartedAt = nil
        directMentionTask?.cancel()
        directMentionTask = nil
        mentionedRefreshTask?.cancel()
        mentionedRefreshTask = nil
        logger.debug("Invalidated background refresh work: reason=\(reason, privacy: .public)")
    }
    private func cancelRecoveryRetry(resetFailureCount: Bool = false) {
        recoveryRetryTask?.cancel()
        recoveryRetryTask = nil
        if resetFailureCount {
            consecutiveTransientFailures = 0
        }
    }

    private func scheduleRecoveryRetry(after error: Error, trigger: RefreshTrigger, showingStaleData: Bool) {
        guard oauthManager.authState.isAuthenticated else { return }

        guard !isAutomaticRecoveryPaused else {
            logger.info(
                "Skipping recovery retry because polling is paused: trigger=\(trigger.rawValue, privacy: .public)"
            )
            return
        }

        guard let plan = recoveryRetryPlan(for: error) else { return }

        cancelRecoveryRetry()
        let retryAt = Date().addingTimeInterval(plan.delay)
        logger.warning(
            "Scheduling recovery retry: trigger=\(trigger.rawValue, privacy: .public) reason=\(plan.reason, privacy: .public) retryIn=\(plan.delay.formattedSeconds, privacy: .public)s retryAt=\(retryAt.ISO8601Format(), privacy: .public) staleData=\((showingStaleData ? "true" : "false"), privacy: .public)"
        )

        recoveryRetryTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(nanoseconds: plan.delay.nanoseconds)
            } catch {
                return
            }

            guard let self else { return }
            self.recoveryRetryTask = nil
            self.requestRefresh(trigger: .recovery)
        }
    }

    private func recoveryRetryPlan(for error: Error) -> RecoveryRetryPlan? {
        guard let apiError = error as? APIError else {
            consecutiveTransientFailures = 0
            return nil
        }

        if apiError.isCancellation {
            return nil
        }

        // When rate limit is critical, wait for reset regardless of the transient error kind.
        // Otherwise a 502-storm keeps burning remaining quota.
        if isRateLimitCritical {
            consecutiveTransientFailures = 0
            let delay = max(0, rateLimitInfo.resetDate.timeIntervalSinceNow) + Double.random(in: 1...3)
            return RecoveryRetryPlan(delay: delay, reason: "rate_limit_critical")
        }

        switch apiError {
        case .rateLimited(let resetDate):
            consecutiveTransientFailures = 0
            let delay = max(0, resetDate.timeIntervalSinceNow) + Double.random(in: 1...3)
            return RecoveryRetryPlan(delay: delay, reason: "rate_limited")
        case .network(_) where apiError.isTransient,
             .http(_) where apiError.isTransient:
            consecutiveTransientFailures += 1
            let baseDelay: TimeInterval
            switch min(consecutiveTransientFailures, 3) {
            case 1:
                baseDelay = 15
            case 2:
                baseDelay = 30
            default:
                baseDelay = 60
            }
            return RecoveryRetryPlan(
                delay: baseDelay + Double.random(in: 0...3),
                reason: "transient_failure"
            )
        default:
            consecutiveTransientFailures = 0
            return nil
        }
    }

    private static let criticalRateLimitThresholdPercent: Int = 15

    private var isRateLimitCritical: Bool {
        guard rateLimitInfo.limit > 0 else { return false }
        let threshold = max(1, rateLimitInfo.limit * Self.criticalRateLimitThresholdPercent / 100)
        return rateLimitInfo.remaining < threshold && rateLimitInfo.resetDate > Date()
    }

    private func scheduleRateLimitResume(at resetDate: Date) {
        cancelRecoveryRetry()
        consecutiveTransientFailures = 0
        let delay = max(0, resetDate.timeIntervalSinceNow) + Double.random(in: 1...3)
        recoveryRetryTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(nanoseconds: delay.nanoseconds)
            } catch {
                return
            }
            guard let self else { return }
            self.recoveryRetryTask = nil
            self.requestRefresh(trigger: .recovery)
        }
    }

    private var isAutomaticRecoveryPaused: Bool {
        (isLowPowerMode && configuration.pausePollingInLowPowerMode) ||
        (isOnExpensiveNetwork && configuration.pausePollingOnExpensiveNetwork)
    }

    func rerunFailedCI(for pr: PullRequest) async throws -> GitHubAPIClient.WorkflowRerunResult {
        guard let headSHA = pr.headCommitOid else {
            throw APIError.unknown(String(localized: "No head commit SHA available for PR #\(pr.number)"))
        }
        let result = try await apiClient.rerunFailedWorkflows(
            owner: pr.repositoryOwner, repo: pr.repositoryName, headSHA: headSHA
        )
        if result.rerunCount > 0 {
            // Delay then refresh just this PR's CI status instead of all PRs
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                await self?.refreshSinglePRCI(for: pr)
            }
        }
        return result
    }

    func updateBranchWithRebase(for pr: PullRequest) async throws {
        guard !updatingBranchPRIDs.contains(pr.id) else { return }
        guard pr.baseNeedsUpdate == true else { return }
        guard let pullRequestId = pr.graphqlNodeId else {
            throw APIError.unknown(String(localized: "No GitHub node ID available for PR #\(pr.number)"))
        }

        setBranchUpdating(true, for: pr.id)
        defer {
            setBranchUpdating(false, for: pr.id)
        }

        let result = try await apiClient.updatePullRequestBranchWithRebase(
            pullRequestId: pullRequestId,
            expectedHeadOid: pr.headCommitOid
        )
        updateBranchMetadata(for: pr.id, result: result)
        logger.info("Requested rebase branch update for PR #\(pr.number)")

        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            self?.requestRefresh(trigger: .manual)
        }
    }

    func loadHoverDetailIfNeeded(for pr: PullRequest) {
        guard needsHoverDetailFetch(pr) else { return }
        let includeCI = needsHoverCIFetch(pr)

        if let cached = hoverDetailCache[pr.id], cached.isUsable(for: pr) {
            applyHoverMetadata(cached.metadata)
            return
        }

        guard hoverDetailTasks[pr.id] == nil else { return }
        guard rateLimitInfo.hasHeadroomForHoverDetails else {
            logger.warning(
                "Skipping hover detail fetch due to rate-limit floor: remaining=\(self.rateLimitInfo.remaining, privacy: .public)/\(self.rateLimitInfo.limit, privacy: .public)"
            )
            return
        }

        setHoverDetailLoading(true, for: pr.id)
        hoverDetailTasks[pr.id] = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                self.hoverDetailTasks[pr.id] = nil
                self.setHoverDetailLoading(false, for: pr.id)
            }

            do {
                let metadata = try await self.apiClient.fetchHoverMetadata(for: pr, includeCI: includeCI)
                self.hoverDetailCache[pr.id] = HoverDetailCacheEntry(
                    metadata: metadata,
                    prUpdatedAt: pr.updatedAt,
                    headCommitOid: pr.headCommitOid,
                    fetchedAt: Date()
                )
                self.applyHoverMetadata(metadata)
                logger.info("Loaded hover detail metadata for \(pr.repoFullName)#\(pr.number, privacy: .public)")
            } catch {
                if error is CancellationError || ((error as? APIError)?.isCancellation == true) {
                    return
                }
                logger.error("Failed to load hover detail metadata for \(pr.repoFullName)#\(pr.number, privacy: .public): \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    func refreshSinglePRCI(for pr: PullRequest) async {
        do {
            let result = try await apiClient.fetchSinglePRCIStatus(
                owner: pr.repositoryOwner, repo: pr.repositoryName, number: pr.number
            )
            applyCIRefreshResult(result, for: pr)
            updateCIWatchTimer()
            logger.info("Refreshed single PR CI status for #\(pr.number): \(result.ciStatus?.rawValue ?? "nil")")
        } catch {
            if error is CancellationError || ((error as? APIError)?.isCancellation == true) {
                return
            }
            logger.error("Failed to refresh single PR CI for #\(pr.number): \(error.localizedDescription)")
        }
    }

    private func applyCIRefreshResult(
        _ result: GitHubAPIClient.SinglePRCIResult,
        for pr: PullRequest
    ) {
        var updatedPR: PullRequest?

        func apply(to prs: inout [PullRequest]) {
            guard let index = prs.firstIndex(where: { $0.id == pr.id }) else { return }
            prs[index].ciStatus = result.ciStatus
            prs[index].checkSuccessCount = result.checkSuccessCount
            prs[index].checkFailureCount = result.checkFailureCount
            prs[index].checkPendingCount = result.checkPendingCount
            prs[index].githubCIState = result.ciStatus?.rawValue
            prs[index].ciExtendedInfo = result.ciExtendedInfo
            if let headSHA = result.headSHA, !headSHA.isEmpty {
                prs[index].headCommitOid = headSHA
            }
            updatedPR = prs[index]
        }

        apply(to: &prList.pullRequests)
        apply(to: &prList.mentionedPullRequests)
        apply(to: &prList.directMentionPullRequests)
        apply(to: &prList.mergedPullRequests)
        var trackingChanged = false
        if var trackingEntry = directMentionTracking[pr.id] {
            trackingEntry.pullRequest.ciStatus = result.ciStatus
            trackingEntry.pullRequest.checkSuccessCount = result.checkSuccessCount
            trackingEntry.pullRequest.checkFailureCount = result.checkFailureCount
            trackingEntry.pullRequest.checkPendingCount = result.checkPendingCount
            trackingEntry.pullRequest.githubCIState = result.ciStatus?.rawValue
            trackingEntry.pullRequest.ciExtendedInfo = result.ciExtendedInfo
            if let headSHA = result.headSHA, !headSHA.isEmpty {
                trackingEntry.pullRequest.headCommitOid = headSHA
            }
            directMentionTracking[pr.id] = trackingEntry
            trackingChanged = true
        }


        guard updatedPR != nil else { return }
        persistProjectedCaches(forceTrackingWrite: trackingChanged)
    }

    private func updateCIWatchTimer() {
        guard oauthManager.authState.isAuthenticated,
              configuration.isValid,
              !isAutomaticRecoveryPaused,
              !isRateLimitCritical else {
            stopCIWatchTimer(reason: "ci_watch_paused")
            return
        }

        guard CIWatchPlanner.shouldRun(for: prList) else {
            stopCIWatchTimer(reason: "no_in_flight_ci", cancelInFlight: false)
            return
        }

        guard ciWatchTimer?.isValid != true else { return }

        let newTimer = Timer(timeInterval: Self.ciWatchInterval, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.startCIWatchRefresh()
            }
        }
        RunLoop.main.add(newTimer, forMode: .common)
        ciWatchTimer = newTimer
        logger.info("Started fast CI watch timer")
    }

    private func stopCIWatchTimer(reason: String, cancelInFlight: Bool = true) {
        if ciWatchTimer != nil {
            logger.info("Stopped fast CI watch timer: reason=\(reason, privacy: .public)")
        }
        ciWatchTimer?.invalidate()
        ciWatchTimer = nil

        if cancelInFlight {
            ciWatchTask?.cancel()
            ciWatchTask = nil
        }
    }

    private func startCIWatchRefresh() {
        guard ciWatchTask == nil else { return }
        // Intentionally NOT gated on activeRefreshTask. A full refresh runs for tens of
        // seconds (incremental fetch + background direct-mention maintenance); on a
        // >=60s poll interval
        // watch — nearly every tick landed inside a refresh and was dropped. The watch only
        // fetches in-flight PRs and self-pauses under rate-limit pressure, so running it
        // alongside a full refresh is acceptable: snapshot writes are MainActor-serialized
        // and the last writer wins, self-healing on the next tick.

        let candidates = CIWatchPlanner.watchCandidates(from: prList)
        guard !candidates.isEmpty else {
            updateCIWatchTimer()
            return
        }

        ciWatchTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                self.ciWatchTask = nil
                logger.debug("CI watch sweep complete")
                self.updateCIWatchTimer()
            }

            for pr in candidates {
                guard !Task.isCancelled else { return }
                await self.refreshSinglePRCI(for: pr)
            }
        }
    }

    private func refreshBaseUpdateStatuses(prs: inout [PullRequest]) async {
        guard rateLimitInfo.hasHeadroomForHoverDetails else {
            logger.warning(
                "Skipping base update status refresh due to rate-limit floor: remaining=\(self.rateLimitInfo.remaining, privacy: .public)/\(self.rateLimitInfo.limit, privacy: .public)"
            )
            return
        }

        let candidateIndices = prs.indices.filter { index in
            let pr = prs[index]
            return pr.category == .authored &&
                pr.state == .open &&
                !pr.hasBaseConflicts &&
                pr.baseRefName?.isEmpty == false &&
                pr.headRefName?.isEmpty == false
        }.prefix(Self.maxBaseUpdateStatusRefreshes)

        guard !candidateIndices.isEmpty else { return }

        var refreshed = 0
        for index in candidateIndices {
            let pr = prs[index]
            guard let base = pr.baseRefName,
                  let head = pr.headRefName else {
                continue
            }

            do {
                prs[index].baseNeedsUpdate = try await apiClient.fetchBaseNeedsUpdateByCompare(
                    owner: pr.repositoryOwner,
                    repo: pr.repositoryName,
                    base: base,
                    head: head
                )
                refreshed += 1
            } catch {
                logger.warning(
                    "Failed to refresh base update status for \(pr.repoFullName)#\(pr.number, privacy: .public): \(error.localizedDescription, privacy: .public)"
                )
            }
        }

        if refreshed > 0 {
            logger.info("Refreshed base update status for \(refreshed, privacy: .public) authored PRs")
        }
    }

    private func refreshCmuxOpenStatuses(
        openPRs: inout [PullRequest],
        mentionedPRs: inout [PullRequest],
        directMentionPRs: inout [PullRequest],
        mergedPRs: inout [PullRequest]
    ) async {
        guard configuration.openAtCmuxFirst, let cmuxStatusProvider else {
            clearCmuxOpenStatus(
                openPRs: &openPRs,
                mentionedPRs: &mentionedPRs,
                directMentionPRs: &directMentionPRs,
                mergedPRs: &mergedPRs
            )
            return
        }

        let openIdentities = await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                continuation.resume(returning: cmuxStatusProvider.openPRIdentities())
            }
        }

        func apply(to prs: inout [PullRequest]) {
            for index in prs.indices {
                guard let identity = GitHubPRIdentity(url: prs[index].url) else {
                    prs[index].isOpenInCmux = false
                    continue
                }
                prs[index].isOpenInCmux = openIdentities.contains(identity)
            }
        }

        apply(to: &openPRs)
        apply(to: &mentionedPRs)
        apply(to: &directMentionPRs)
        apply(to: &mergedPRs)
        logger.info("Refreshed cmux open status: openPRIdentities=\(openIdentities.count, privacy: .public)")
    }

    private func clearCmuxOpenStatus(
        openPRs: inout [PullRequest],
        mentionedPRs: inout [PullRequest],
        directMentionPRs: inout [PullRequest],
        mergedPRs: inout [PullRequest]
    ) {
        func clear(_ prs: inout [PullRequest]) {
            for index in prs.indices {
                prs[index].isOpenInCmux = nil
            }
        }
        clear(&openPRs)
        clear(&mentionedPRs)
        clear(&directMentionPRs)
        clear(&mergedPRs)
    }

    private func clearCmuxOpenStatus(in prList: inout PRList) {
        clearCmuxOpenStatus(
            openPRs: &prList.pullRequests,
            mentionedPRs: &prList.mentionedPullRequests,
            directMentionPRs: &prList.directMentionPullRequests,
            mergedPRs: &prList.mergedPullRequests
        )
    }

    private func updateBranchMetadata(
        for prID: Int,
        result: GitHubAPIClient.UpdatePullRequestBranchResult
    ) {
        func apply(to prs: inout [PullRequest]) {
            guard let index = prs.firstIndex(where: { $0.id == prID }) else { return }
            if let headCommitOid = result.headCommitOid {
                prs[index].headCommitOid = headCommitOid
            }
            if let lastCommitAt = result.lastCommitAt {
                prs[index].lastCommitAt = lastCommitAt
            }
            prs[index].baseNeedsUpdate = result.baseNeedsUpdate
        }

        apply(to: &prList.pullRequests)
        apply(to: &prList.mentionedPullRequests)
        apply(to: &prList.directMentionPullRequests)
        apply(to: &prList.mergedPullRequests)
    }

    private func needsHoverDetailFetch(_ pr: PullRequest) -> Bool {
        if pr.approvalAuthors == nil || pr.changesRequestedAuthors == nil {
            return true
        }
        if pr.baseNeedsUpdate == nil || pr.baseRefName == nil || pr.headRefName == nil {
            return true
        }
        if needsHoverCIFetch(pr) {
            return true
        }
        return false
    }

    private func needsHoverCIFetch(_ pr: PullRequest) -> Bool {
        (pr.ciStatus == .failure || pr.ciStatus == .unknown || pr.checkFailureCount > 0) &&
            pr.failedWorkflowNames.isEmpty
    }

    private func applyHoverMetadata(_ metadata: GitHubAPIClient.PRHoverMetadata) {
        func apply(to prs: inout [PullRequest]) {
            guard let index = prs.firstIndex(where: { $0.id == metadata.databaseId }) else { return }
            prs[index].graphqlNodeId = metadata.graphqlNodeId ?? prs[index].graphqlNodeId
            prs[index].baseRefName = metadata.baseRefName ?? prs[index].baseRefName
            prs[index].headRefName = metadata.headRefName ?? prs[index].headRefName
            prs[index].baseNeedsUpdate = metadata.baseNeedsUpdate ?? prs[index].baseNeedsUpdate
            prs[index].approvalAuthors = metadata.approvalAuthors
            prs[index].changesRequestedAuthors = metadata.changesRequestedAuthors
            prs[index].approvalCount = metadata.approvalCount
            prs[index].changesRequestedCount = metadata.changesRequestedCount
            if let headCommitOid = metadata.headCommitOid {
                prs[index].headCommitOid = headCommitOid
            }
            if let lastCommitAt = metadata.lastCommitAt {
                prs[index].lastCommitAt = lastCommitAt
            }
            if let ciStatus = metadata.ciStatus {
                prs[index].ciStatus = ciStatus
            }
            if let checkSuccessCount = metadata.checkSuccessCount {
                prs[index].checkSuccessCount = checkSuccessCount
            }
            if let checkFailureCount = metadata.checkFailureCount {
                prs[index].checkFailureCount = checkFailureCount
            }
            if let checkPendingCount = metadata.checkPendingCount {
                prs[index].checkPendingCount = checkPendingCount
            }
            if let githubCIState = metadata.githubCIState {
                prs[index].githubCIState = githubCIState
            }
            if let ciExtendedInfo = metadata.ciExtendedInfo {
                prs[index].ciExtendedInfo = ciExtendedInfo
            }
        }

        apply(to: &prList.pullRequests)
        apply(to: &prList.mentionedPullRequests)
        apply(to: &prList.directMentionPullRequests)
        apply(to: &prList.mergedPullRequests)
        var trackingChanged = false
        if var trackingEntry = directMentionTracking[metadata.databaseId],
           var visible = prList.pullRequests.first(where: { $0.id == metadata.databaseId })
            ?? prList.mentionedPullRequests.first(where: { $0.id == metadata.databaseId })
            ?? prList.directMentionPullRequests.first(where: { $0.id == metadata.databaseId })
            ?? prList.mergedPullRequests.first(where: { $0.id == metadata.databaseId }) {
            visible.mentionCount = nil
            trackingEntry.pullRequest = visible
            directMentionTracking[metadata.databaseId] = trackingEntry
            trackingChanged = true
        }
        persistProjectedCaches(forceTrackingWrite: trackingChanged)
    }

    private func setBranchUpdating(_ isUpdating: Bool, for prID: Int) {
        guard isUpdating != updatingBranchPRIDs.contains(prID) else { return }
        if isUpdating {
            updatingBranchPRIDs.insert(prID)
        } else {
            updatingBranchPRIDs.remove(prID)
        }
    }

    private func setHoverDetailLoading(_ isLoading: Bool, for prID: Int) {
        guard isLoading != loadingHoverDetailPRIDs.contains(prID) else { return }
        if isLoading {
            loadingHoverDetailPRIDs.insert(prID)
        } else {
            loadingHoverDetailPRIDs.remove(prID)
        }
    }

    func updateConfiguration(_ config: Configuration) {
        updateConfiguration(config, jiraTokenChanged: false)
    }

    /// Atomically update the four Jira credential fields. Saves the token to the Keychain,
    /// invalidates the Jira metadata cache if anything material changed, and triggers a single
    /// refresh — coalescing what would otherwise be split between SettingsView and PRManager.
    func updateJiraCredentials(
        serverURL: String,
        email: String,
        apiToken: String,
        refreshInterval: TimeInterval
    ) {
        let normalizedServerURL = JiraAPIClient.normalizedServerURL(serverURL) ?? serverURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedEmail = email.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedToken = apiToken.trimmingCharacters(in: .whitespacesAndNewlines)
        let previousToken = Keychain.loadJiraAPIToken()
        let tokenChanged = previousToken != trimmedToken
        let wasUnauthorized = jiraConnectionState == .unauthorized
        Keychain.saveJiraAPIToken(trimmedToken)

        var newConfig = configuration
        newConfig.jiraServerURL = normalizedServerURL
        newConfig.jiraEmail = trimmedEmail
        newConfig.jiraRefreshInterval = refreshInterval
        updateConfiguration(
            newConfig,
            jiraTokenChanged: tokenChanged || wasUnauthorized
        )
    }

    private func updateConfiguration(_ config: Configuration, jiraTokenChanged: Bool) {
        let configurationChanged = config != configuration
        // Only the fields that change *which* PRs are collected or *how* they are judged start a new
        // round. A colour, a Slack template, a notification target — those save without interrupting
        // an in-flight refresh or dropping a good round; keying on whole-`Configuration` equality
        // made every settings save cancel a collection for no reason.
        let collectionChanged = Self.collectionFingerprint(config) != Self.collectionFingerprint(configuration)
        if configurationChanged || jiraTokenChanged {
            invalidateBackgroundRefreshWork(reason: "configuration_change")
        }
        let previousEndpoint = configuration.graphQLEndpoint
        let endpointChanged = MonitorAccountKey.normalize(previousEndpoint)
            != MonitorAccountKey.normalize(config.graphQLEndpoint)
        if endpointChanged {
            cancelRefreshWork(reason: "endpoint_change")
            notificationRecorder.unbind()
            activityMonitor.handleSignOut()
        }
        let previousOpenAtCmuxFirst = configuration.openAtCmuxFirst
        let previousJiraServerURL = configuration.jiraServerURL
        let previousJiraEmail = configuration.jiraEmail
        configuration = config
        Self.saveConfiguration(config)

        apiClient.updateGraphQLEndpoint(config.graphQLEndpoint)
        apiClient.updateProxy(
            urlString: config.httpProxyURL,
            username: config.httpProxyUsername,
            password: Keychain.loadProxyPassword()
        )

        // A collection-changing config invalidates the round: a foreground round started under the
        // old configuration must not publish and stamp the new one — it would describe a set the new
        // filters never produced — and Team Ops must read "unknown" until a round runs under the new
        // configuration. Bump the generation so the in-flight task's publish is refused, drop it, and
        // forget the published round. `refreshState` goes back to idle only if it was loading; an
        // existing error message stays, because changing a setting should not erase it. A change that
        // does not affect the set (the common save) skips all of this and lets the round stand.
        if collectionChanged {
            foregroundRefreshGeneration += 1
            activeRefreshTask?.cancel()
            activeRefreshTask = nil
            queuedRefresh = false
            lastPublishedRound = nil
            if prList.isLoading {
                prList.isLoading = false
            }
            if case .loading = refreshState {
                refreshState = .idle
            }
        }

        // Restart polling with new interval if currently polling
        if timer != nil {
            enablePolling(true)
        }

        if previousOpenAtCmuxFirst != config.openAtCmuxFirst {
            var updated = prList
            clearCmuxOpenStatus(in: &updated)
            prList = updated
            if config.openAtCmuxFirst {
                requestRefresh(trigger: .manual)
            }
        }

        let jiraServerOrEmailChanged = previousJiraServerURL != config.jiraServerURL
            || previousJiraEmail != config.jiraEmail
        if jiraServerOrEmailChanged || jiraTokenChanged {
            JiraMetadataCache.shared.clear()
            var updated = prList
            clearJiraMetadata(in: &updated)
            prList = updated
            requestRefresh(trigger: .manual)
        }

        jiraConnectionState = Self.computeJiraConnectionState(
            config: config,
            tokenPresent: !Keychain.loadJiraAPIToken().isEmpty
        )
        activityMonitor.applyConfiguration(config)
        updateActivityMonitorPause()
        if endpointChanged && oauthManager.authState.isAuthenticated {
            startActivityMonitoring()
        }
        updateCIWatchTimer()

        // Start the round this configuration needs, unless a path above already did (the cmux and
        // Jira changes each ask for one; `activeRefreshTask`/`queuedRefresh` tell us so). Without
        // this a repository/draft change would leave Team Ops "unknown" until the next timer tick.
        if collectionChanged && activeRefreshTask == nil && !queuedRefresh {
            requestRefresh(trigger: .configuration)
        }
    }

    /// The configuration fields that change **which PRs are collected or how they are judged**, as a
    /// stable string. Two configs with the same fingerprint describe the same set, so a round
    /// gathered under one stays valid under the other.
    ///
    /// Deliberately not `Configuration ==`: that includes Slack templates, notification targets,
    /// proxies and the like, and treating a comment-template edit as a new collection would throw
    /// away a complete round and fire a refresh for nothing. `repositories` is order- and
    /// duplicate-insensitive (the filter is a set), so reordering the list is the same fingerprint.
    nonisolated static func collectionFingerprint(_ config: Configuration) -> String {
        let repos = Set(
            config.repositories
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
        ).sorted()
        return [
            "repos=\(repos.joined(separator: ","))",
            "drafts=\(config.showDrafts)",
            "approvals=\(config.minimumApprovalsForReadyToMerge)",
            "ciExclude=\(config.ciStatusExcludeFilter)",
        ].joined(separator: ";")
    }

    private func clearJiraMetadata(in prList: inout PRList) {
        clearJiraMetadata(in: &prList.pullRequests)
        clearJiraMetadata(in: &prList.mentionedPullRequests)
        clearJiraMetadata(in: &prList.directMentionPullRequests)
        clearJiraMetadata(in: &prList.mergedPullRequests)
    }

    private func clearJiraMetadata(in prs: inout [PullRequest]) {
        for index in prs.indices {
            prs[index].jiraLabels = nil
            prs[index].jiraProjectKey = nil
            prs[index].jiraTitle = nil
            prs[index].jiraStatusName = nil
            prs[index].jiraStatusCategoryKey = nil
            prs[index].jiraUpdatedAt = nil
            prs[index].jiraMetadataFetchedAt = nil
        }
    }

    // MARK: - Review Comment Read State

    func markReviewCommentsRead(for pr: PullRequest) {
        updateReviewCommentReadState(for: pr, isRead: true)
    }

    func markReviewCommentsUnread(for pr: PullRequest) {
        updateReviewCommentReadState(for: pr, isRead: false)
    }

    /// Marks every unresolved thread on the user's own PRs as read in one write.
    /// Review-request PRs are excluded so a reviewer's inbox is not cleared.
    func markAllAuthoredReviewCommentsRead() {
        var threadIDs = Set<String>()
        for pr in prList.pullRequests where pr.category == .authored {
            threadIDs.formUnion(unresolvedReviewThreadIDs(for: pr))
        }
        guard !threadIDs.isEmpty else { return }

        let updated = readReviewThreadIDs.union(threadIDs)
        guard updated != readReviewThreadIDs else { return }

        readReviewThreadIDs = updated
        Self.saveReadReviewThreadIDs(updated)
        refreshReadStateOverlay()

        logger.info(
            "Marked all authored review comments read: threads=\(threadIDs.count, privacy: .public)"
        )
    }

    private func updateReviewCommentReadState(for pr: PullRequest, isRead: Bool) {
        let threadIDs = unresolvedReviewThreadIDs(for: pr)
        guard !threadIDs.isEmpty else { return }

        var updated = readReviewThreadIDs
        if isRead {
            updated.formUnion(threadIDs)
        } else {
            updated.subtract(threadIDs)
        }

        guard updated != readReviewThreadIDs else { return }

        readReviewThreadIDs = updated
        Self.saveReadReviewThreadIDs(updated)
        refreshReadStateOverlay()

        let action = isRead ? "read" : "unread"
        logger.info(
            "Marked review comments \(action, privacy: .public): \(pr.pinIdentifier, privacy: .public) threads=\(threadIDs.count, privacy: .public)"
        )
    }

    private func unresolvedReviewThreadIDs(for pr: PullRequest) -> Set<String> {
        Set(pr.reviewThreads.lazy.filter(\.isUnresolved).map(\.id))
    }

    private func refreshReadStateOverlay() {
        var updated = prList
        applyReadState(to: &updated)
        prList = updated
    }

    private func applyReadState(to prList: inout PRList) {
        applyReadState(to: &prList.pullRequests)
        applyReadState(to: &prList.mentionedPullRequests)
        applyReadState(to: &prList.directMentionPullRequests)
        applyReadState(to: &prList.mergedPullRequests)
    }

    private func applyReadState(to prs: inout [PullRequest]) {
        for prIndex in prs.indices {
            for threadIndex in prs[prIndex].reviewThreads.indices {
                let threadID = prs[prIndex].reviewThreads[threadIndex].id
                prs[prIndex].reviewThreads[threadIndex].isRead = readReviewThreadIDs.contains(threadID)
            }
        }
    }

    // MARK: - Pin PR

    func pinPR(_ identifier: String) {
        // NOTE: Avoid in-place mutation on @Published collections; ensure a new value is assigned
        // so Combine publishes changes and SwiftUI updates immediately.
        var updated = pinnedPRIdentifiers
        updated.insert(identifier)
        pinnedPRIdentifiers = updated
        Self.savePinnedPRs(updated)
    }

    func unpinPR(_ identifier: String) {
        // Same rationale as pinPR(_:): assign a new Set to trigger @Published emission.
        var updated = pinnedPRIdentifiers
        updated.remove(identifier)
        pinnedPRIdentifiers = updated

        Self.savePinnedPRs(updated)
    }

    func togglePinPR(_ identifier: String) {
        if pinnedPRIdentifiers.contains(identifier) {
            unpinPR(identifier)
        } else {
            pinPR(identifier)
        }
    }

    // MARK: - Configuration Persistence

    private static let configurationKey = "PRDashboard.Configuration"
    private static let pinnedPRsKey = "PRDashboard.PinnedPRs"
    private static let readReviewThreadIDsKey = "PRDashboard.ReadReviewThreadIDs"

    private static func loadConfiguration() -> Configuration {
        guard let data = UserDefaults.standard.data(forKey: configurationKey),
              let config = try? JSONDecoder().decode(Configuration.self, from: data) else {
            return .default
        }
        return config
    }

    private static func saveConfiguration(_ config: Configuration) {
        if let data = try? JSONEncoder().encode(config) {
            UserDefaults.standard.set(data, forKey: configurationKey)
        }
    }

    private static func loadDate(forKey key: String) -> Date? {
        UserDefaults.standard.object(forKey: key) as? Date
    }

    private static func saveDate(_ date: Date?, forKey key: String) {
        if let date {
            UserDefaults.standard.set(date, forKey: key)
        } else {
            UserDefaults.standard.removeObject(forKey: key)
        }
    }

    private static func loadStringSet(forKey key: String) -> Set<String> {
        Set(UserDefaults.standard.stringArray(forKey: key) ?? [])
    }

    private static func saveStringSet(_ values: Set<String>, forKey key: String) {
        UserDefaults.standard.set(Array(values), forKey: key)
    }

    private static func loadPinnedPRs() -> Set<String> {
        loadStringSet(forKey: pinnedPRsKey)
    }

    private static func savePinnedPRs(_ identifiers: Set<String>) {
        saveStringSet(identifiers, forKey: pinnedPRsKey)
    }

    private static func loadReadReviewThreadIDs() -> Set<String> {
        loadStringSet(forKey: readReviewThreadIDsKey)
    }

    private static func saveReadReviewThreadIDs(_ identifiers: Set<String>) {
        saveStringSet(identifiers, forKey: readReviewThreadIDsKey)
    }
}
