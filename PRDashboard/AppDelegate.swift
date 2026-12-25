import Cocoa
import Carbon
import Combine
import CryptoKit
import OSLog
import SwiftUI

private let rosterSyncLogger = Logger(subsystem: "com.prdashboard", category: "TeamRosterSync")
private let viewImportLogger = Logger(subsystem: "com.prdashboard", category: "SavedViewImport")

@MainActor
class AppDelegate: NSObject, NSApplicationDelegate {
    var statusBarController: StatusBarController?
    var oauthManager: GitHubOAuthManager?
    var prManager: PRManager?
    /// This pass's evidence, mapped for Saved Views. One runtime for the app: the answers every
    /// view gets must describe the same pass.
    let savedViewsRuntime = SavedViewsRuntime()
    /// The one owner of `profiles.json` for the app, shared by the window and the socket. A second
    /// instance would still be correct — the store serialises on the file — but it would migrate
    /// and re-read for no reason.
    let profileStore = ProfileStore()
    private let savedViewUIStateStore = SavedViewUIStateStore()

    /// The Organizations and Milestones a Settings field may merge into its own list. Session-scoped
    /// and per account: nothing here is written to disk, and an answer for the account the person
    /// left is dropped rather than shown under the account they are on now.
    lazy var inputDirectory = InputDirectory(
        readers: InputDirectory.Readers(
            organizations: { [weak self] in
                guard let client = self?.prManager?.apiClient else {
                    throw InputDirectoryFailure("Sign in to GitHub to read organizations.")
                }
                return try await client.fetchOrganizationLogins()
            },
            teams: { [weak self] organization in
                guard let client = self?.prManager?.apiClient else {
                    throw InputDirectoryFailure("Sign in to GitHub to read teams.")
                }
                return try await client.fetchTeamSlugs(org: organization)
            },
            milestones: { [weak self] repository in
                guard let client = self?.prManager?.apiClient else {
                    throw InputDirectoryFailure("Sign in to GitHub to read milestones.")
                }
                return try await client.fetchOpenMilestones(repo: repository)
            }
        ),
        scope: { [weak self] in self?.inputDirectoryScope() ?? "" }
    )

    /// One roster fetch at a time: a refresh round can arrive while the previous fetch is still in
    /// flight, and two writes racing each other would only make one of them superseded.
    private var teamRosterSyncInFlight = false
    /// The one owner of the Saved Views feature for the app's surfaces. It reads the ProfileStore and is
    /// handed a round of evaluation; it never fetches. Created lazily so the panel can open without
    /// touching disk until it is actually wired.
    private(set) lazy var savedViewsContext: SavedViewsAppContext = {
        let controller = SavedViewUIStateController(
            store: savedViewUIStateStore,
            profileID: profileStore.snapshot().document.activeProfileID
        )
        controller.load()
        // The live catalog is each profile's `views[]` in `profiles.json` (§2.6). The context
        // follows the active profile; activation re-reads on the next round.
        let views = ProfileViewsStore(store: profileStore, profileID: { [weak self] in
            self?.profileStore.snapshot().document.activeProfileID
        })
        return SavedViewsAppContext(store: views, controller: controller)
    }()
    /// The panel's profile switcher (shown only with 2+ profiles). Its switch commits the choice
    /// and then runs the one activation entry, so the panel never touches the store itself.
    let profilePill = ProfilePillModel()
    /// The most recent switch failure (conflict, unknown profile, read-only, unreadable), so a
    /// failed tap is not silent. `nil` after a successful switch.
    private(set) var profileSwitchError: String?
    private var savedViewsWorkspaceWindow: NSWindow?
    var notificationManager: NotificationManager?
    var prLinkOpener: PRLinkOpener?
    var onboardingManager: OnboardingManager?
    var updateManager: UpdateManager?
    var localSocketServer: LocalSocketServer?
    var settingsWindow: NSWindow?
    var updateWindow: NSWindow?
    var jiraSetupWindow: NSWindow?
    var activityWindow: NSWindow?
    /// Activity or Settings switched this menu-bar app to a regular Dock icon.
    /// Closing the last of those windows restores the menu-bar-only policy.
    private var promotedDockIcon = false
    /// Bumped when a Dock window opens, so an earlier close cannot hide the icon after a reopen.
    private var dockPromotionGeneration = 0
    var viewModel: PRListViewModel?
    var jiraSetupCoordinator: JiraSetupCoordinator?
    var presentationCoordinator: AppPresentationCoordinator?
    let settingsNavigation = SettingsNavigation()
    let activityNavigation = ActivityNavigation()
    var extensionPlatformController: ExtensionPlatformController?
    let panelInteraction = PanelInteractionCoordinator()
    #if DEBUG || GHPR_PROFILE
    private var uiuxFixtureHost: UIUXFixtureHost?
    #endif
    var browserPairingWindow: NSWindow?
    var extensionPlatformUITestWindow: NSWindow?
    private var jiraClient: JiraAPIClient?
    private var cancellables = Set<AnyCancellable>()
    private let commandPaletteController = CommandPaletteWindowController()
    private var commandPaletteHotKey: CommandPaletteHotKey?
    private var pendingIncomingURLs: [URL] = []
    private var didCompleteLaunch = false



    func applicationDidFinishLaunching(_ notification: Notification) {
        #if GHPR_PROFILE
        PerformanceProfile.start()
        #endif
        #if DEBUG || GHPR_PROFILE
        var usesFixture = CommandLine.arguments.contains("--ui-testing-uiux")
        #if GHPR_PROFILE
        usesFixture = usesFixture || CommandLine.arguments.contains("--performance-scenario")
        #endif
        if usesFixture {
            let host = UIUXFixtureHost()
            uiuxFixtureHost = host
            host.start()
            return
        }
        #endif
        installIncomingURLHandler()
        NotificationCenter.default.publisher(for: ProfileStore.didMaterialiseNotification)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.savedViewUIStateStore.migrateToCurrentShape()
            }
            .store(in: &cancellables)
        let isExtensionPlatformUITest = CommandLine.arguments.contains {
            $0.hasPrefix("--ui-testing-browser-")
        }
        // Smoke runs use an isolated activity store and install no delivery channel,
        // so observing the monitor never touches real history or sends notifications.
        let isActivitySmokeTest = CommandLine.arguments.contains("--ui-testing-activity-store")

        // 1. Create OAuth manager (loads saved auth automatically outside deterministic UI tests)
        oauthManager = GitHubOAuthManager(loadSavedAuth: !isExtensionPlatformUITest && !isActivitySmokeTest)

        // 2. Create notification manager and request permission
        notificationManager = NotificationManager()
        let jiraClient = JiraAPIClient()
        self.jiraClient = jiraClient
        // 3. Create API client
        let apiClient = GitHubAPIClient(token: oauthManager?.authState.accessToken ?? "")

        // 4. Create PR manager
        prManager = PRManager(
            apiClient: apiClient,
            jiraClient: jiraClient,
            notificationManager: notificationManager!,
            oauthManager: oauthManager!,
            cmuxStatusProvider: CmuxBrowserRouter(),
            loadKeychainSecrets: !isExtensionPlatformUITest,
            activityMonitor: isActivitySmokeTest
                ? PRActivityMonitor(
                    store: PRActivityStore(directoryURL: Self.activitySmokeStoreURL()),
                    configuration: .default
                )
                : nil
        )
        // §3.3: a round is judged by the activation it was **started** under. The manager takes the
        // ticket once, before its work goes async, and hands it back with the published round; all
        // this layer does is say what the activation is right now. Nothing else stamps a round.
        activateSavedViewsProfile(refresh: false)
        prManager?.savedViewsRoundTicketProvider = { [weak self] in
            self?.savedViewsContext.currentRefreshTicket()
        }
        // Every monitor pass becomes Saved Views' evidence, mapped once. Recording it here rather
        // than at request time is what keeps two views in one response describing the same read.
        prManager?.activityMonitor.onObservationPass = { [weak self] outcome, prs in
            guard let self else { return }
            Task { @MainActor in
                await self.savedViewsRuntime.record(outcome: outcome, prs: prs, at: Date())
                // Milestone counters are their own read: a pass over PRs says nothing about how many
                // pull requests a milestone holds in total. Fetched here, behind the same pass, so an
                // evaluation never performs I/O — it reports what has been collected or says it has
                // not.
                // Without a client the milestone counters cannot be read — but `record` has already
                // returned, so this pass's blockers are evidence and must reach the surfaces. The
                // guard therefore wraps only the milestone read, not the push.
                if let client = self.prManager?.apiClient {
                    await self.savedViewsRuntime.refreshMilestones(
                        self.savedViewsContext.views
                    ) { repo, number in
                        let parts = repo.split(separator: "/")
                        guard parts.count == 2 else {
                            throw GitHubAPIClient.MilestoneSummaryError.unusableResponse("repo must be owner/name")
                        }
                        return try await client.fetchMilestoneSummary(
                            owner: String(parts[0]), name: String(parts[1]), number: number
                        )
                    }
                }
                // The push belongs here, after `record` and `refreshMilestones` have written: this is
                // the point where the monitor's evidence exists. `refreshState` tracks the list
                // request and would have pushed before this data landed.
                self.pushSavedViewsRound()
            }
        }
        updateManager = UpdateManager(
            configuration: prManager!.configuration,
            startsAutomaticChecks: UpdateLaunchPolicy.startsAutomaticChecks(
                arguments: CommandLine.arguments
            )
        )
        updateManager?.onRequestPresentation = { [weak self] in
            self?.openUpdateWindow()
        }
        prLinkOpener = PRLinkOpener(configurationProvider: { [weak self] in
            self?.prManager?.configuration ?? .default
        })
        notificationManager?.openURL = { [weak self] url in
            Task { @MainActor in
                await self?.prLinkOpener?.open(url)
            }
        }
        // Digest channels are installed below and rebuilt whenever configuration
        // (proxy, Slack binding) changes.
        configureActivityChannels()
        notificationManager?.openActivity = { [weak self] _ in
            self?.openWorkspaceForActivity()
        }

        // 4.1 Load cached PR data for immediate display
        // 5. Create view model
        let viewModel = PRListViewModel(
            prManager: prManager!,
            oauthManager: oauthManager!,
            linkOpener: prLinkOpener!
        )
        self.viewModel = viewModel
        onboardingManager = OnboardingManager()

        presentationCoordinator = AppPresentationCoordinator { [weak self, weak viewModel] presentation in
            guard let self, let viewModel else { return }
            switch presentation {
            case .settings(let tab):
                self.openSettingsWindow(viewModel: viewModel, tab: tab)
            case .profileSettings(let intent):
                self.openProfileSettingsWindow(viewModel: viewModel, intent: intent)
            case .jiraSetup(let context):
                self.openJiraSetupWindow(context: context, viewModel: viewModel)
            case .workspace(let viewID):
                self.openSavedViewsWorkspace(viewID: viewID)
            }
        }

        viewModel.openSettings = { [weak self] in
            self?.presentationCoordinator?.present(.settings(.general))
        }

        viewModel.openActivity = { [weak self] in
            self?.openWorkspaceForActivity()
        }

        #if DEBUG
        if isActivitySmokeTest,
           let token = ProcessInfo.processInfo.environment["GHPR_SMOKE_TOKEN"],
           !token.isEmpty {
            oauthManager?.applySmokeAuth(
                token: token,
                username: ProcessInfo.processInfo.environment["GHPR_SMOKE_USERNAME"]
            )
        }
        #endif

        let isPRActionsUITest = CommandLine.arguments.contains("--ui-testing-browser-pr-actions") ||
            CommandLine.arguments.contains("--ui-testing-browser-pr-actions-passing")
        let extensionPlatformController = ExtensionPlatformController(
            snapshotProvider: { [weak self] in
#if DEBUG
                if isPRActionsUITest {
                    return ExtensionPlatformUITestFixture.snapshot(
                        hasFailedCI: CommandLine.arguments.contains("--ui-testing-browser-pr-actions")
                    )
                }
#endif
                return AppDelegate.makeLocalSnapshot(
                    oauthManager: self?.oauthManager,
                    prManager: self?.prManager
                )
            },
            rerunFailedJobs: { [weak self] snapshot in
                guard let self,
                      let pr = self.prManager?.prList.allPRs.first(where: {
                          $0.repoFullName.caseInsensitiveCompare(snapshot.repository) == .orderedSame &&
                              $0.number == snapshot.number
                      }),
                      let prManager = self.prManager else {
                    throw BrowserBridgeActionError.pullRequestUnavailable
                }
                return try await prManager.rerunFailedCI(for: pr).rerunCount
            },
            commentShortcut: { [weak self] request in
                guard let prManager = self?.prManager else {
                    throw CommentShortcutPreparationError.shortcutUnavailable
                }
                return try await prManager.prepareCommentShortcut(request)
            },
            commentShortcutCatalog: { [weak self] in
                self?.prManager?.commentShortcutCatalog() ?? []
            },
            storageURL: isExtensionPlatformUITest ? nil : defaultExtensionPlatformStorageURL(),
            appVersion: Self.appInfoValue("CFBundleShortVersionString"),
            ports: isExtensionPlatformUITest ? [0] : Array(48120...48129)
        )
        self.extensionPlatformController = extensionPlatformController
#if DEBUG
        if CommandLine.arguments.contains("--ui-testing-browser-settings") {
            ExtensionPlatformUITestFixture.seedSurfaceHealth(in: extensionPlatformController.store)
        }
#endif

        // 6. Create main view
        profilePill.onSelect = { [weak self] profileID in self?.switchProfile(profileID) }
        let mainView = MainView(
            viewModel: viewModel,
            onboardingManager: onboardingManager!,
            presentationCoordinator: presentationCoordinator,
            savedViews: savedViewsContext,
            extensionPlatformController: extensionPlatformController,
            interaction: panelInteraction,
            profilePill: profilePill
        )

        // 7. Create popover
        let popover = NSPopover()
        popover.contentSize = NSSize(width: PanelMetrics.width, height: PanelMetrics.height)
        popover.behavior = .transient
        popover.contentViewController = NSHostingController(rootView: mainView)
        // The panel grows downward inside whatever the window top leaves.
        panelInteraction.bind(popover: popover)

        // 8. Create status bar controller
        statusBarController = StatusBarController(
            popover: popover,
            onWillShow: { [weak self] in
                self?.prManager?.enablePolling(true)
                self?.panelInteraction.prepareForPresentation(
                    keyboard: self?.statusBarController?.openingFromKeyboard == true
                )
                self?.panelInteraction.setPresented(true)
            },
            onWillClose: { [weak self] in
                self?.panelInteraction.setPresented(false)
            },
            onCheckForUpdates: { [weak self] in
                self?.checkForUpdates(userInitiated: true)
            },
            onMarkAllAsRead: { [weak self] in
                self?.prManager?.markAllAuthoredReviewCommentsRead()
            },
            onOpenCommandPalette: { [weak self] in
                self?.showCommandPalette()
            }
        )
        // The status-item right-click shares the panel's list: one set of items, one active mark,
        // one `switchProfile` entry behind every choice. The list is spliced into the top of the
        // menu rather than hidden behind a submenu.
        statusBarController?.profileSectionProvider = { [weak self] in
            guard let self else { return nil }
            return ProfileSwitchMenu.makeContent(model: self.profilePill) { [weak self] in
                self?.statusBarController?.closeMenu()
                self?.presentationCoordinator?.present(.profileSettings(.manageProfiles))
            }
        }
        panelInteraction.onRequestClose = { [weak self] in
            guard let statusBar = self?.statusBarController else { return }
            statusBar.hidePopover(statusBar, restoringFocus: true)
        }

        // Observe PR list changes to update menu bar notification badge
        prManager?.$prList
            .receive(on: DispatchQueue.main)
            .sink { [weak self] prList in
                self?.statusBarController?.updateListContext(prList)
                // The same event that moves the menu bar's badge moves the Saved Views surfaces.
                // One push, from the pass the app already made: the panel and the workspace never
                // get a round the other one did not.
                self?.pushSavedViewsRound()
            }
            .store(in: &cancellables)

        prManager?.$configuration
            .receive(on: DispatchQueue.main)
            .sink { [weak self] configuration in
                self?.updateManager?.updateConfiguration(configuration)
                // The Slack session follows the proxy preference, so channels are
                // rebuilt whenever configuration changes.
                self?.configureActivityChannels()
            }
            .store(in: &cancellables)

        localSocketServer = LocalSocketServer(
            snapshotProvider: { [weak self] in
                AppDelegate.makeLocalSnapshot(
                    oauthManager: self?.oauthManager,
                    prManager: self?.prManager
                )
            },
            reviewImporter: { [weak extensionPlatformController] repository, number, payload in
                guard let extensionPlatformController else {
                    throw CocoaError(.featureUnsupported)
                }
                return try extensionPlatformController.importReview(
                    repository: repository,
                    number: number,
                    payload: payload
                )
            },
            savedViewsProvider: { [weak self] request, command in
                // Which profile this read is about: the one it names, else the active one. A
                // named profile that does not exist must fail here — answering from the active
                // profile would describe a different person's setup and look like a success.
                let scoped: ProfilesService.ScopedViews = self.map {
                    ProfilesService.scopedViews(request, store: $0.profileStore)
                } ?? .refused(
                    .failure(code: .dataUnavailable, message: "No app to read profiles from.")
                )
                let views: [SavedViewDefinition]
                let readRules: BlockerRules
                let readTeamContext: TeamContext?
                switch scoped {
                case .views(let value, let rules, let teamContext):
                    views = value
                    // The named profile's rules, not the active one's: a request may read a profile
                    // that is not active, and judging it by the active profile's defaults would
                    // report a different person's verdict.
                    readRules = rules
                    readTeamContext = teamContext
                case .refused(let refusal): return refusal
                }
                // One evaluation per request: the list and its digest must describe the same
                // moment, so the closure below is called once by the service, not once per view.
                let snapshot = {
                    AppDelegate.makeLocalSnapshot(
                        oauthManager: self?.oauthManager,
                        prManager: self?.prManager
                    )
                }
                let service = SavedViewsService(
                    evaluate: {
                        guard let self else {
                            // No app to ask: say nothing was read, rather than answer from a
                            // snapshot this closure does not have.
                            return SavedViewsBridge.evaluation(
                                views: views,
                                snapshot: nil,
                                incompleteSources: Set(SourceKind.allCases)
                            )
                        }
                        let local = snapshot()
                        // Joining and judging happen per view: the pass's facts are shared, but
                        // each view's members, rules and gaps are its own.
                        return self.savedViewsRuntime.evaluation(
                            views: views,
                            snapshot: local,
                            viewer: local.auth.username.map { ViewerContext(login: $0) },
                            profileRules: readRules,
                            teamContext: readTeamContext,
                            openSetComplete: self.hasCompleteSavedViewsOpenSet(snapshot: local),
                            lastCollectionAt: self.prManager?.lastPublishedOpenPRRoundAt
                        )
                    },
                    search: { input in
                        // Searching the cache or GitHub from here is not wired yet. Saying so is
                        // the honest answer; returning a stale cache as if it were a search is not.
                        .failure(.dataUnavailable(details: LocalAPIErrorDetails(
                            viewID: nil,
                            repository: nil,
                            milestone: nil,
                            cachedAt: nil,
                            stale: nil
                        )))
                    },
                    detail: { target in
                        // Answered from the pass the list came from — no second read, so a row and
                        // its own detail cannot disagree. A PR that pass never covered answers
                        // `nil`, which the service reports as unavailable; that is a different
                        // statement from "this PR has no checks".
                        self?.savedViewsRuntime.detail(
                            repository: target.repository, number: target.number
                        )
                    },
                    // No refresher is wired in this build: `--refresh` must say so instead of
                    // presenting whatever the cache holds as a completed refresh.
                    refresh: nil
                )
                return service.respond(to: request, command: command)
            },
            profilesProvider: { [weak self] request, command in
                // A switch made over the socket has to re-arm the refresh gate exactly like one
                // made in the UI, or the gate keeps serving the old profile's rounds to a window
                // that is already showing the new one. The observer is set by whoever owns that
                // gate; until then a socket switch only changes the file.
                // The socket reads and writes the same store the window does, so a switch made
                // with `ghpr profile use` is the switch the person sees, and the read that
                // follows on the same connection sees it (§5.4's write-then-read rule).
                ProfilesService.respond(
                    to: request,
                    command: command,
                    store: self?.profileStore ?? ProfileStore(),
                    // The PR facts a team report describes are the ones the Saved Views pass
                    // collected, mapped the same way the views are: a team report built from a
                    // second mapping could disagree with the list next to it. Sorted by
                    // identifier because a dictionary's order is not a fact.
                    prs: { [weak self] in
                        // No app to ask: nothing was collected, which is not "no PRs exist".
                        guard let self else {
                            return ProfilesService.TeamOpsCollection(
                                pullRequests: [],
                                openSetComplete: false
                            )
                        }
                        let local = AppDelegate.makeLocalSnapshot(
                            oauthManager: self.oauthManager,
                            prManager: self.prManager
                        )
                        let mapping = self.savedViewsRuntime.snapshots(
                            headers: SavedViewsRuntime.allRows(in: local)
                        )
                        return ProfilesService.TeamOpsCollection(
                            pullRequests: mapping.snapshots.keys.sorted().compactMap { mapping.snapshots[$0] },
                            // The same predicate the Saved Views answer uses, so the list and the
                            // team report next to it agree on whether this pass is complete.
                            openSetComplete: self.hasCompleteSavedViewsOpenSet(snapshot: local)
                        )
                    },
                    onProfileSwitched: { [weak self] _ in
                        guard let self else { return }
                        self.activateSavedViewsProfile()
                        self.settingsNavigation.profileStoreDidChange()
                    },
                    // A create, edit or import changes the profile list without switching: adopt
                    // the committed document through the same activation entry, which keeps the
                    // active id and only refreshes count, behaviours and the panel's pills.
                    onProfilesWritten: { [weak self] snapshot in
                        guard let self else { return }
                        self.adoptCommittedProfiles(snapshot.document)
                        self.settingsNavigation.profileStoreDidChange()
                        self.pushSavedViewsRound()
                    }
                )
            },
            profileExists: { [weak self] profileID in
                guard let self else { return false }
                return self.profileStore.snapshot().document.profile(id: profileID) != nil
            }
        )
        localSocketServer?.start()
        extensionPlatformController.onPendingPairing = { [weak self] approval in
            self?.openBrowserPairingWindow(approval: approval)
        }
        extensionPlatformController.start()

        // 10. Request notification permission if authenticated
        if oauthManager?.authState.isAuthenticated == true {
            notificationManager?.requestPermission()
            // Monitoring starts with the app, not with the popover: a saved sign-in is
            // enough to observe PR activity in the background.
            prManager?.startActivityMonitoring()
        }

        // 11. Request notification permission after sign-in
        oauthManager?.$authState
            .dropFirst()  // Skip initial value
            .filter { $0.isAuthenticated }
            .sink { [weak self] _ in
                self?.notificationManager?.requestPermission()
            }
            .store(in: &cancellables)

        updateManager?.start()

        configureExtensionPlatformUITestIfRequested(viewModel: viewModel)
        configureCommandPalette()
        didCompleteLaunch = true
        flushPendingIncomingURLs()
    }

    func applicationWillTerminate(_ notification: Notification) {
        NSAppleEventManager.shared().removeEventHandler(
            forEventClass: AEEventClass(kInternetEventClass),
            andEventID: AEEventID(kAEGetURL)
        )
        commandPaletteHotKey?.unregister()
        commandPaletteHotKey = nil
        PRCache.shared.waitForPendingWrites()
        #if GHPR_PROFILE
        let exported = DispatchSemaphore(value: 0)
        PerformanceProfile.finish { _ in exported.signal() }
        _ = exported.wait(timeout: .now() + 2)
        #endif
        localSocketServer?.stop()
        localSocketServer = nil
        extensionPlatformController?.stop()
        extensionPlatformController = nil
    }
    private func configureExtensionPlatformUITestIfRequested(viewModel: PRListViewModel) {
        guard let extensionPlatformController else { return }
        if CommandLine.arguments.contains("--ui-testing-browser-settings") {
            for client in extensionPlatformController.store.pairedClients {
                extensionPlatformController.store.revokeClient(id: client.id)
            }
            let descriptor = BrowserClientDescriptor(
                id: "dev.ghpr.ui-test-client",
                name: "UI Test Client",
                version: "1.0.0",
                requestedScopes: [.prRead, .analysisRead]
            )
            if let pairing = try? extensionPlatformController.store.startPairing(
                descriptor: descriptor,
                bridgeBaseURL: URL(string: "http://127.0.0.1:48120")!
            ) {
                _ = try? extensionPlatformController.store.approvePairingFromNative(
                    id: pairing.requestID,
                    approvedScopes: descriptor.requestedScopes
                )
            }
            browserPairingWindow?.close()
            browserPairingWindow = nil
            presentationCoordinator?.present(.settings(.integrations))
        } else if CommandLine.arguments.contains("--ui-testing-browser-pairing") ||
            CommandLine.arguments.contains("--ui-testing-browser-permission-upgrade") {
            let isUpgrade = CommandLine.arguments.contains("--ui-testing-browser-permission-upgrade")
            let descriptor = BrowserClientDescriptor(
                id: "com.example.team-ci-helper",
                name: "Team CI Helper",
                version: "1.2.0",
                requestedScopes: [
                    .prRead,
                    .analysisRead,
                    .uiContribute,
                    .skillRun
                ],
                requiredScopes: isUpgrade ? [.skillRun] : []
            )
            _ = try? extensionPlatformController.store.startPairing(
                descriptor: descriptor,
                bridgeBaseURL: URL(string: "http://127.0.0.1:48120")!
            )
        }
#if DEBUG
        let hasFailedCI = CommandLine.arguments.contains("--ui-testing-browser-pr-actions")
        let simulateMenuUpdate = CommandLine.arguments.contains(
            "--ui-testing-browser-pr-actions-updating"
        )
        let hasPassingCI = CommandLine.arguments.contains("--ui-testing-browser-pr-actions-passing") ||
            simulateMenuUpdate
        if hasFailedCI || hasPassingCI {
            openExtensionPlatformUITestWindow(
                controller: extensionPlatformController,
                hasFailedCI: hasFailedCI,
                simulateMenuUpdate: simulateMenuUpdate
            )
        }
#endif
    }

#if DEBUG
    private func openExtensionPlatformUITestWindow(
        controller: ExtensionPlatformController,
        hasFailedCI: Bool,
        simulateMenuUpdate: Bool
    ) {
        let window = NSWindow(
            contentViewController: NSHostingController(
                rootView: ExtensionPlatformPRActionsUITestView(
                    controller: controller,
                    hasFailedCI: hasFailedCI
                )
            )
        )
        window.title = "PR Actions"
        window.styleMask = [.titled, .closable]
        window.setContentSize(NSSize(width: 420, height: 190))
        window.center()
        extensionPlatformUITestWindow = window
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)

        guard simulateMenuUpdate else { return }
        NotificationCenter.default.publisher(for: NSMenu.didBeginTrackingNotification)
            .compactMap { $0.object as? NSMenu }
            .filter { menu in
                menu.items.contains { $0.title == "Run Skill" }
            }
            .prefix(1)
            .receive(on: DispatchQueue.main)
            .sink { [weak controller, weak window] _ in
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                    guard let controller else { return }
                    let pr = ExtensionPlatformUITestFixture.passingPullRequest
                    controller.store.setTag(
                        .needsInvestigation,
                        pageKey: GitHubPageContext.pullRequest(
                            repository: pr.repoFullName,
                            number: pr.number
                        ).key,
                        clientID: nil
                    )
                    window?.title = "PR Actions Updated"
                }
            }
            .store(in: &cancellables)
    }
#endif

    private func openJiraSetupWindow(context: JiraSetupContext, viewModel: PRListViewModel) {
        if let jiraSetupWindow {
            jiraSetupWindow.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        guard let jiraClient else { return }
        let config = viewModel.configuration
        let initialServerURL = context.initialServerURL ?? config.jiraServerURL
        let coordinator = JiraSetupCoordinator(
            context: context,
            connectionState: viewModel.jiraConnectionState,
            savedServerURL: initialServerURL,
            savedEmail: config.jiraEmail,
            savedAPIToken: Keychain.loadJiraAPIToken(),
            testConnection: { serverURL, email, token in
                try await jiraClient.testConnection(serverURL: serverURL, email: email, apiToken: token)
            },
            commit: { [weak viewModel] serverURL, email, token in
                viewModel?.updateJiraCredentials(
                    serverURL: serverURL,
                    email: email,
                    apiToken: token,
                    refreshInterval: viewModel?.configuration.jiraRefreshInterval ?? 1800
                )
            },
            openExternalURL: { url in
                NSWorkspace.shared.open(url)
            },
            dismiss: { [weak self] in
                self?.jiraSetupWindow?.close()
                self?.jiraSetupWindow = nil
                self?.jiraSetupCoordinator = nil
            }
        )
        jiraSetupCoordinator = coordinator
        let window = NSWindow(
            contentViewController: NSHostingController(rootView: JiraSetupView(coordinator: coordinator))
        )
        window.title = String(localized: "Connect Jira")
        window.styleMask = [.titled, .closable]
        window.setContentSize(NSSize(width: 480, height: 360))
        window.center()
        window.isReleasedWhenClosed = false
        window.delegate = self
        jiraSetupWindow = window
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private static func activitySmokeStoreURL() -> URL {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("ghpr-activity-smoke", isDirectory: true)
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        return base
    }

    /// The workspace window: three columns over one round of evaluation, retargeted rather than
    /// stacked when another view is asked for.
    private func openSavedViewsWorkspace(viewID: String?) {
        promoteDockIcon()
        SavedViewsWorkspaceWindow.show(
            viewID: viewID,
            model: savedViewsContext.workspace,
            actions: SavedViewsWorkspaceActions(
                openProfileSettings: { [weak self] intent in
                    self?.presentationCoordinator?.present(.profileSettings(intent))
                },
                performAllGuideAction: { [weak self] action in
                    self?.presentationCoordinator?.present(.profileSettings(action.settingsIntent))
                }
            ),
            reusing: &savedViewsWorkspaceWindow,
            delegate: self
        )
    }

    private func openProfileSettingsWindow(
        viewModel: PRListViewModel,
        intent: ProfileSettingsIntent
    ) {
        let snapshot = profileStore.snapshot()
        let route = ProfileSettingsRouting.resolve(intent, in: snapshot.document)
        settingsNavigation.profileExists = { [weak self] profileID in
            guard let self else { return false }
            return self.profileStore.snapshot().document.profile(id: profileID) != nil
        }
        settingsNavigation.activeProfileID = { [weak self] in
            self?.profileStore.snapshot().document.activeProfileID
        }
        settingsNavigation.requestProfileSettingsRoute(route)
        // Routed navigation happens inside the window's own dirty-draft guard: an unavailable
        // target shows its message on the page the person is already on, and Manage Profiles
        // still reaches the management page through Save/Discard/Cancel when a draft is dirty.
        openSettingsWindow(viewModel: viewModel, tab: settingsNavigation.tab)
    }

    private func openWorkspaceForActivity() {
        // Menubar "Activity" and the digest notification now open the Workspace instead of a
        // standalone activity timeline window. A plain open (no named view) shows the view the
        // active profile was already on and records nothing, so it never overwrites what a profile
        // remembered; only a named request persists. With no view to show, open nothing.
        guard savedViewsContext.workspace.workspaceSelection.viewID != nil else { return }
        openSavedViewsWorkspace(viewID: nil)
    }

    // MARK: - Command Palette

    private func configureCommandPalette() {
        commandPaletteController.model.inputProvider = { [weak self] in
            guard let self else { return SavedViewPaletteInput(views: [], evaluations: [:]) }
            return self.savedViewsContext.paletteInput(
                milestoneProgress: self.savedViewsRuntime.milestoneProgressByMilestoneKey()
            )
        }
        commandPaletteController.model.onAction = { [weak self] action in
            self?.performCommandPaletteAction(action)
        }
        let hotKey = CommandPaletteHotKey()
        _ = hotKey.register { [weak self] in
            Task { @MainActor in self?.toggleCommandPalette() }
        }
        commandPaletteHotKey = hotKey
    }

    func toggleCommandPalette() {
        if commandPaletteController.isVisible {
            commandPaletteController.hide()
        } else {
            showCommandPalette()
        }
    }

    func showCommandPalette() {
        statusBarController?.closeMenu()
        commandPaletteController.show()
    }

    /// Performs the palette's chosen item. Selecting a view records it for both surfaces so the
    /// popover and the workspace show the same view; opening a row also opens its detail column.
    private func performCommandPaletteAction(_ action: SavedViewPaletteAction) {
        commandPaletteController.hide()
        switch action {
        case .selectView(let viewID):
            savedViewsContext.selectView(viewID)
            openSavedViewsWorkspace(viewID: viewID)
        case .openMilestoneSection(let sectionID, let title):
            savedViewsContext.selectView(BuiltinViews.milestonesID)
            openSavedViewsWorkspace(viewID: BuiltinViews.milestonesID)
            savedViewsContext.workspace.focusMilestoneSection(sectionID: sectionID, title: title)
        case .openPR(let viewID, let repository, let number):
            savedViewsContext.selectView(viewID)
            savedViewsContext.workspace.open(
                SavedViewRowRef(repository: repository, number: number),
                in: viewID
            )
            openSavedViewsWorkspace(viewID: viewID)
        }
    }

    // MARK: - ghpr:// URL routing (browser view import)

    private func installIncomingURLHandler() {
        NSAppleEventManager.shared().setEventHandler(
            self,
            andSelector: #selector(handleGetURLEvent(_:withReplyEvent:)),
            forEventClass: AEEventClass(kInternetEventClass),
            andEventID: AEEventID(kAEGetURL)
        )
    }

    @objc private func handleGetURLEvent(
        _ event: NSAppleEventDescriptor,
        withReplyEvent replyEvent: NSAppleEventDescriptor
    ) {
        guard let raw = event.paramDescriptor(forKeyword: AEKeyword(keyDirectObject))?.stringValue,
              let url = URL(string: raw) else {
            viewImportLogger.error("Ignoring a ghpr URL event with no readable URL")
            return
        }
        guard didCompleteLaunch else {
            pendingIncomingURLs.append(url)
            return
        }
        handleIncomingURL(url)
    }

    private func flushPendingIncomingURLs() {
        let urls = pendingIncomingURLs
        pendingIncomingURLs.removeAll()
        for url in urls { handleIncomingURL(url) }
    }

    /// Routes an incoming `ghpr://` URL. Only `ghpr://view/import` is acted on and only when the
    /// link passes `SavedViewImportURL.parse`; anything else is logged and ignored, with no window
    /// opened and no write. A valid link opens a prefilled editor in the active profile; nothing
    /// is saved until the person presses Save there.
    @discardableResult
    func handleIncomingURL(_ url: URL) -> Bool {
        switch SavedViewImportRouting.request(
            url,
            navigation: settingsNavigation,
            snapshot: profileStore.snapshot()
        ) {
        case .requested:
            guard let viewModel else {
                // No window can present it; drop the attempt so it cannot replay on a later open.
                settingsNavigation.cancelPendingViewImport()
                settingsNavigation.cancelPendingProfileSettingsRoute()
                viewImportLogger.error("Cannot open view import: the app is not ready")
                return false
            }
            settingsNavigation.profileExists = { [weak self] profileID in
                guard let self else { return false }
                return self.profileStore.snapshot().document.profile(id: profileID) != nil
            }
            settingsNavigation.activeProfileID = { [weak self] in
                self?.profileStore.snapshot().document.activeProfileID
            }
            // Keep the tab where it is: the route takes the window through its dirty-draft guard
            // and enters Profiles itself once it lands, and only then is the editor prefilled.
            openSettingsWindow(viewModel: viewModel, tab: settingsNavigation.tab)
            return true
        case .ignored(let error):
            viewImportLogger.error("Ignored ghpr URL: \(error.localizedDescription, privacy: .public)")
            return false
        case .noActiveProfile:
            viewImportLogger.error("Cannot open view import: the active profile does not exist")
            return false
        }
    }

    private func openActivityWindow(digestBatchID: String? = nil) {
        guard let viewModel else { return }
        activityNavigation.digestBatchID = digestBatchID
        promoteDockIcon()

        if activityWindow == nil {
            let hostingController = NSHostingController(rootView: PRActivityView(
                viewModel: viewModel,
                navigation: activityNavigation,
                recorder: viewModel.notificationRecorder
            ))
            let window = NSWindow(contentViewController: hostingController)
            window.title = String(localized: "Activity")
            window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
            window.setContentSize(NSSize(width: 560, height: 560))
            window.minSize = NSSize(width: 520, height: 420)
            window.center()
            window.isReleasedWhenClosed = false
            window.delegate = self
            activityWindow = window
        }

        if activityWindow?.isMiniaturized == true {
            activityWindow?.deminiaturize(nil)
        }
        activityWindow?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    /// Menu-bar apps have no Dock icon. Activity and Settings are real windows, so they share one until the last closes.
    private func promoteDockIcon() {
        if CommandLine.arguments.contains(where: { $0.hasPrefix("--ui-testing-browser-") }) {
            return
        }
        dockPromotionGeneration &+= 1
        guard NSApp.activationPolicy() != .regular else { return }
        guard NSApp.setActivationPolicy(.regular) else { return }
        promotedDockIcon = true
        NSApp.unhide(nil)
    }

    private func scheduleDockIconRestore() {
        let generation = dockPromotionGeneration
        // Let the close finish before dropping the Dock icon; changing policy mid-close can cancel it.
        DispatchQueue.main.async { [weak self] in
            self?.restoreMenuBarIfIdle(generation: generation)
        }
    }

    private func restoreMenuBarIfIdle(generation: Int) {
        guard promotedDockIcon, generation == dockPromotionGeneration else { return }
        if keepsDockIcon(activityWindow) || keepsDockIcon(settingsWindow) {
            return
        }
        promotedDockIcon = false
        NSApp.setActivationPolicy(.accessory)
    }

    private func keepsDockIcon(_ window: NSWindow?) -> Bool {
        guard let window else { return false }
        return window.isVisible || window.isMiniaturized
    }

    /// Installs the digest channels. Rebuilt on configuration changes so the Slack
    /// session picks up proxy and binding changes instead of staying stale.
    private func configureActivityChannels() {
        guard let notificationManager, let prManager else { return }
        if CommandLine.arguments.contains("--ui-testing-activity-store") {
            // Smoke runs collect activity but never deliver it.
            prManager.activityMonitor.setChannels([])
            return
        }
        let configuration = prManager.configuration
        let slackClient = SlackNotificationClient(
            proxy: GitHubAPIClient.resolvedProxyConfig(
                urlString: configuration.httpProxyURL,
                username: configuration.httpProxyUsername,
                password: Keychain.loadProxyPassword()
            )
        )
        prManager.activityMonitor.setChannels([
            MacOSActivityDigestChannel(notificationManager: notificationManager),
            SlackActivityDigestChannel(
                client: slackClient,
                configurationProvider: { [weak self] in
                    self?.prManager?.configuration ?? .default
                }
            ),
        ])
        // The contract's `focus_mute` is a *delivery* preference of the active profile, read when a
        // digest is about to go out: activation, import and a socket switch all change which profile
        // is active, and reading the committed document here means none of them needs its own
        // wiring. Read from the store, not from a value captured at configuration time, so a switch
        // takes effect on the next digest without rebuilding the channels. No active profile (or no
        // store yet) reads as `normal`: a missing profile must not silently mute someone.
        prManager.activityMonitor.setNotificationModeProvider { [weak self] in
            guard let document = self?.profileStore.snapshot().document,
                  let active = document.profile(id: document.activeProfileID) else {
                return .normal
            }
            return active.notificationMode
        }
    }

    private func openSettingsWindow(viewModel: PRListViewModel, tab: SettingsTab) {
        guard let onboardingManager,
              let updateManager,
              let extensionPlatformController else {
            return
        }

        promoteDockIcon()

        if settingsWindow == nil {
            // Apply the requested tab before creating the window. A pending profile route (or a
            // view import travelling with one) lands inside the new window's `onAppear`; writing
            // this captured value afterwards would overwrite the tab the route just reached.
            settingsNavigation.tab = tab
            let settingsView = SettingsView(
                viewModel: viewModel,
                onboardingManager: onboardingManager,
                updateManager: updateManager,
                extensionPlatformController: extensionPlatformController,
                navigation: settingsNavigation,
                presentationCoordinator: presentationCoordinator,
                onSavedViewsChanged: { [weak self] in self?.pushSavedViewsRound() },
                activateProfile: { [weak self] profileID in
                    self?.activateProfileFromSettings(profileID)
                },
                activateDeletedProfile: { [weak self] document in
                    _ = self?.activateSavedViewsProfile(document: document, thenRefresh: true)
                },
                savedViewsPreview: { [weak self] definition, pinnedDefaults, pinnedTeamContext in
                    guard let self else { return nil }
                    // Reuse the same runtime the panel uses: a preview reads, it never fetches.
                    // One read, used twice: two reads could disagree and the preview must not.
                    let local = AppDelegate.makeLocalSnapshot(
                        oauthManager: self.oauthManager,
                        prManager: self.prManager
                    )
                    let evaluation = self.savedViewsRuntime.evaluation(
                        views: [definition],
                        snapshot: local,
                        viewer: local.auth.username.map { ViewerContext(login: $0) },
                        // The editor's own pinned profile, handed in by the editor, not the profile
                        // that happens to be active now: a draft opened under A keeps writing to A
                        // after a switch to B, so it must also be *judged* by A's defaults or the
                        // preview would promise verdicts the saved view will not have.
                        //
                        // `nil` means the editor had no pinned profile at all (the legacy single-file
                        // store), which is the one case where the active profile is the best
                        // available reading of "this view's rules". A pinned profile that has been
                        // deleted never reaches here: the editor reports that as unavailable rather
                        // than previewing a Save that would be refused.
                        profileRules: pinnedDefaults ?? self.activeProfileDefaults(),
                        teamContext: pinnedTeamContext,
                        openSetComplete: self.hasCompleteSavedViewsOpenSet(snapshot: local),
                        lastCollectionAt: self.prManager?.lastPublishedOpenPRRoundAt
                    )
                    return evaluation.views.first { $0.id == definition.id }
                },
                // The editor's milestone field takes a number or a title. A title is already the
                // fact filtering compares; a number means nothing until this read turns it into
                // that title, which is why the read happens only for a number the person typed.
                milestoneResolver: { [weak self] repo, number in
                    guard let client = self?.prManager?.apiClient else {
                        return .failure(SettingsViewsModel.MilestoneLookupFailure("Sign in to GitHub to look up milestone numbers, or type the milestone title."))
                    }
                    let parts = repo.split(separator: "/")
                    guard parts.count == 2 else {
                        return .failure(SettingsViewsModel.MilestoneLookupFailure("Enter the repository as owner/name before looking up milestone #\(number)."))
                    }
                    do {
                        let summary = try await client.fetchMilestoneSummary(
                            owner: String(parts[0]),
                            name: String(parts[1]),
                            number: number
                        )
                        return .success(summary.title)
                    } catch GitHubAPIClient.MilestoneSummaryError.milestoneNotFound {
                        return .failure(SettingsViewsModel.MilestoneLookupFailure("Milestone #\(number) does not exist in \(repo)."))
                    } catch {
                        return .failure(SettingsViewsModel.MilestoneLookupFailure("Could not look up milestone #\(number): \(error.localizedDescription)"))
                    }
                },
                // The milestone field also offers what this app has already collected: the titles
                // on the pull requests it holds for that repository. Pure local data, so a
                // suggestion never costs a request, and it says nothing about milestones no
                // collected pull request carries.
                milestoneSuggestions: { [weak self] repo in
                    guard let self else { return [] }
                    let local = AppDelegate.makeLocalSnapshot(
                        oauthManager: self.oauthManager,
                        prManager: self.prManager
                    )
                    return MilestoneSuggestions.titles(in: local, repository: repo)
                },
                // The Organization and Repository fields are two halves of the one stored
                // `owner/name`, and their lists are the same local state the milestone suggestions
                // read: repositories the app has collected, plus the team entries the profiles file
                // already carries. Asking for a suggestion never reaches GitHub, which is what keeps
                // the form usable offline and signed-out.
                milestoneOrganizations: { [weak self] in
                    self?.inputCandidateSource().organizations ?? []
                },
                milestoneRepositories: { [weak self] organization in
                    self?.inputCandidateSource().repositories(in: organization) ?? []
                },
                // The account's own Organizations and open Milestones, read only when a button asks
                // for them. The lists above stay what the app has already seen, so every field keeps
                // working offline and signed-out.
                directory: inputDirectory,
                // One projection of local state, asked when the window opens: the Team page's three
                // fields offer what the app already holds, and a suggestion never spends a request.
                inputCandidates: { [weak self] in self?.inputCandidateSource() ?? InputCandidateSource() },
                // The Team page's "Sync now": the fetch is the only new part. Recording goes through
                // TeamMemberSync so the org/slug check and the empty-answer refusal stay in the one
                // place they already live, and the request's pinned revision and active profile make
                // a late answer land nowhere instead of onto a file the person has since changed.
                teamRosterRefresher: { [weak self] request in
                    guard let self, let client = self.prManager?.apiClient else {
                        return .failure(TeamRosterRefreshFailure("Sign in to GitHub to read a team's members."))
                    }
                    do {
                        let logins = try await client.fetchTeamMemberLogins(org: request.org, slug: request.slug)
                        let recorded = try TeamMemberSync.record(
                            logins: logins,
                            org: request.org,
                            slug: request.slug,
                            at: Date(),
                            store: self.profileStore,
                            profileID: request.profileID,
                            expectedRevision: request.revision,
                            expectedActiveProfileID: request.profileID
                        )
                        switch recorded {
                        case .written(let revision):
                            return .success(TeamRosterRefreshOutcome(
                                memberCount: logins.count,
                                revision: revision
                            ))
                        case .unchanged:
                            // Nothing was written, so there is no newer revision to hand the page:
                            // it keeps the one its draft was read at.
                            return .success(TeamRosterRefreshOutcome(memberCount: logins.count, revision: nil))
                        case .superseded:
                            return .failure(TeamRosterRefreshFailure("The team configuration changed while the read was out; nothing was written."))
                        }
                    } catch TeamMemberSync.RecordError.emptyRoster {
                        // An empty answer is a failure to get a roster, so it is recorded as one:
                        // the page says why now, and says it again when it is reopened.
                        let recorded = try? TeamMemberSync.recordFailure(
                            reason: "the team returned no members",
                            org: request.org,
                            slug: request.slug,
                            at: Date(),
                            store: self.profileStore,
                            profileID: request.profileID,
                            expectedRevision: request.revision,
                            expectedActiveProfileID: request.profileID
                        )
                        return .failure(TeamRosterRefreshFailure(
                            "The team returned no members; the previous roster was kept.",
                            revision: recorded?.writtenRevision
                        ))
                    } catch {
                        let reason = "could not read the team: \(error.localizedDescription)"
                        // Recorded so the failure survives the page: reopening it must not look like
                        // a team that simply has no members, and the 24h backoff has to know.
                        let recorded = try? TeamMemberSync.recordFailure(
                            reason: reason,
                            org: request.org,
                            slug: request.slug,
                            at: Date(),
                            store: self.profileStore,
                            profileID: request.profileID,
                            expectedRevision: request.revision,
                            expectedActiveProfileID: request.profileID
                        )
                        return .failure(TeamRosterRefreshFailure(
                            "Could not read the team: \(error.localizedDescription)",
                            revision: recorded?.writtenRevision
                        ))
                    }
                },
                adoptCommittedProfiles: { [weak self] document in
                    // The page hands over the document it just wrote, so the accent bar and the
                    // status menu adopt exactly those bytes instead of re-reading a file that may
                    // have moved on since.
                    self?.adoptCommittedProfiles(document)
                }
            )
            let hostingController = NSHostingController(rootView: settingsView)

            let window = NSWindow(contentViewController: hostingController)
            window.title = String(localized: "Settings")
            window.styleMask = [.titled, .closable, .resizable]
            window.setContentSize(NSSize(width: SettingsWindowMetrics.width, height: SettingsWindowMetrics.height))
            window.contentMinSize = NSSize(width: SettingsWindowMetrics.width, height: SettingsWindowMetrics.height)
            window.center()
            window.isReleasedWhenClosed = false
            window.delegate = self
            settingsWindow = window
        } else {
            settingsNavigation.tab = tab
        }

        settingsWindow?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func openBrowserPairingWindow(approval: PendingPairingApproval) {
        browserPairingWindow?.close()

        let pairingView = BrowserPairingApprovalView(
            controller: extensionPlatformController!,
            approval: approval
        ) { [weak self] in
            self?.browserPairingWindow?.close()
            self?.browserPairingWindow = nil
        }
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 460, height: 430),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.title = String(localized: "Browser Client Permission")
        window.contentViewController = NSHostingController(rootView: pairingView)
        window.center()
        window.isReleasedWhenClosed = false
        browserPairingWindow = window
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func openUpdateWindow() {
        guard let updateManager else { return }

        if updateWindow == nil {
            let updateView = UpdateView(updateManager: updateManager)
            let hostingController = NSHostingController(rootView: updateView)

            let window = NSWindow(contentViewController: hostingController)
            window.title = String(localized: "Software Update")
            window.styleMask = [.titled, .closable]
            window.setContentSize(NSSize(width: 560, height: 520))
            window.center()
            updateWindow = window
        }

        updateWindow?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func checkForUpdates(userInitiated: Bool) {
        if userInitiated {
            openUpdateWindow()
        }

        updateManager?.checkForUpdates(userInitiated: userInitiated)
    }

    /// Every PR row the app is currently showing, across sections. The mapping joins on the
    /// identifier, so a PR that appears in two sections contributes one row.
    static func displayRows(in snapshot: LocalSnapshot?) -> [LocalPRSnapshot] {
        guard let snapshot else { return [] }
        let sections = snapshot.pullRequests
        var seen = Set<String>()
        return (sections.authored + sections.reviewRequests + sections.mentioned
            + sections.directMentions + sections.mergedLast24h)
            .filter { seen.insert("\($0.repository)#\($0.number)").inserted }
    }

    /// Hands both Saved Views surfaces this pass of real data.
    ///
    /// It reads `views.json` (local, no network), evaluates once, and lets the context push that one
    /// evaluation to the panel and the workspace. Nothing here fetches, filters or judges a second
    /// time: `savedViewsRuntime` is the evaluator, and it is the same instance the local API uses.
    /// The shared activation entry (§3.3 / §3.4).
    ///
    /// One entry for every way a profile becomes active: the capsule's switch, startup, and a
    /// socket `use` arriving through the shared store's change signal. Two entries would mean two
    /// opinions about the generation, and the generation is the only thing standing between a late
    /// round and the wrong numbers on screen.
    ///
    /// - Parameters:
    ///   - document: the **committed** `ProfileStore` snapshot. Read from the store, never from a
    ///     draft: a profile that is being edited is not a profile that is active.
    ///   - thenRefresh: start a round when this was a real switch. Startup passes `false` because
    ///     the launch path refreshes anyway, and a no-op never refreshes — the round in flight
    ///     still belongs to the activation that is current.
    /// - Returns: whether this was a real switch (`false` for the same id).
    /// Reads the committed snapshot itself and uses the active profile in it, so a caller only has
    /// to say "this event happened": the capsule after a switch, startup, or the shared store after
    /// a socket `use`. Reading the active id here rather than taking it from the caller is what
    /// keeps "what the file says is active" and "what the window is showing" from drifting apart.
    @discardableResult
    func activateSavedViewsProfile(refresh: Bool = true) -> Bool {
        activateSavedViewsProfile(
            document: profileStore.snapshot().document,
            thenRefresh: refresh
        )
    }

    /// The explicit form, for a caller that already holds the committed document (tests, and the
    /// switch path once it has read the snapshot for its own purposes).
    @discardableResult
    func activateSavedViewsProfile(
        document: ProfilesDocument,
        thenRefresh: Bool = true
    ) -> Bool {
        let behaviors = Dictionary(
            document.profiles.map { ($0.id, $0.inactiveBehavior) },
            uniquingKeysWith: { first, _ in first }
        )
        let switched = savedViewsContext.activateProfile(
            document.activeProfileID,
            profileCount: document.profiles.count,
            behaviors: behaviors,
            profileKind: document.profile(id: document.activeProfileID)?.kind ?? .personal
        )
        if switched {
            // The palette may still be open on the previous profile's entries; recompute now so
            // nothing it shows can be chosen against the new profile.
            commandPaletteController.model.refresh()
            // The badge counts the round on screen, and the activation just cleared that round: it
            // must not keep the previous profile's number until the new one lands.
            statusBarController?.updateSavedViewsBadge(count: savedViewsContext.statusItemBadgeCount)
            if thenRefresh {
                // The round starts after the generation moved, so the ticket it is stamped with is
                // the new activation's -- a round started before the switch keeps the old one by
                // design.
                prManager?.refresh()
            }
        }
        // The panel highlight follows the activation entry, not the button, and it comes from the
        // document this entry adopted. Every activation path goes through here, so a socket switch
        // updates the pill too, and the highlight can never disagree with the gate's profile.
        profilePill.refresh(from: document)
        return switched
    }

    /// Adopt a document the store has just committed — a create, an edit, an import, or a save made
    /// in Settings — without treating it as a switch. The active id is unchanged by those writes,
    /// so the activation entry below only refreshes what it derives from the document (the pill's
    /// list and highlight, the profile count, the inactive behaviours) and starts no new round.
    func adoptCommittedProfiles(_ document: ProfilesDocument) {
        activateSavedViewsProfile(document: document, thenRefresh: false)
    }

    /// Switches the active profile from the panel pill. The commit and the activation live in
    /// `ProfileSwitch` so they can be tested without the rest of the app; this wrapper only keeps
    /// the failure visible and refreshes the pills.
    func switchProfile(_ profileID: String) {
        _ = activateProfileFromSettings(profileID)
    }

    @discardableResult
    func activateProfileFromSettings(_ profileID: String) -> ProfileSwitch.Receipt? {
        let store = profileStore
        do {
            // The activation entry refreshes the pill, so the button and the socket share one
            // source for "what is active now".
            let receipt = try ProfileSwitch.commit(profileID, in: store) { [weak self] in
                self?.activateSavedViewsProfile()
            }
            profileSwitchError = nil
            return receipt
        } catch {
            // The file did not change, so nothing was armed. Keep the reason rather than fail
            // silently; a conflict here is exactly the case the CLI reports too.
            profileSwitchError = String(describing: error)
            profilePill.refresh(from: store)
            return nil
        }
    }

    private func pushSavedViewsRound() {
        let context = savedViewsContext
        context.reloadViews()
        let local = AppDelegate.makeLocalSnapshot(oauthManager: oauthManager, prManager: prManager)
        let prList = prManager?.prList ?? .empty
        // Two completeness questions, two answers. The Saved Views evaluation asks "is nothing in
        // flight right now" and otherwise stays on `hasCompleteSavedViewsOpenSet`; Team Ops asks a
        // stricter one — "is the round on screen a complete pass of the current account" — so a
        // mid-refresh `isLoading` still shows the last complete round's numbers instead of blanking
        // them.
        //
        // The Saved Views numbers (the rail's counts and the menu bar badge) do the same for the
        // whole of a refresh: the frames a refresh publishes are half-finished and carry no
        // complete open set, so a count read from them would blank the numbers until the final
        // frame landed. While the refresh is in flight the numbers stay on the last complete
        // published round of this account (`SavedViewsRoundSource`); outside a refresh, and for a
        // failed one, this is the live list and the original answer.
        let viewsRound = SavedViewsRoundSource.round(
            live: prList,
            liveOpenSetComplete: hasCompleteSavedViewsOpenSet(snapshot: local),
            published: prManager?.lastPublishedRound?.prList,
            publishedIsComplete: teamOpsOpenSetComplete(local: local),
            publishedTicket: prManager?.lastPublishedRoundTicket,
            activeTicket: savedViewsContext.currentRefreshTicket(),
            refreshing: local.refresh.isLoading || local.refresh.status == "loading"
        )
        let viewsOpenSetComplete = viewsRound.openSetComplete
        let viewsLocal = viewsRound.isRetained
            ? AppDelegate.makeLocalSnapshot(
                oauthManager: oauthManager,
                prManager: prManager,
                prList: viewsRound.list
            )
            : local
        // One read of the document for the whole round: the Views evaluation and Team Ops must be
        // judged by the same active profile's defaults, not by two reads that could straddle a
        // switch and describe two different profiles.
        let document = profileStore.snapshot().document
        let evaluation = savedViewsRuntime.evaluation(
            views: context.views,
            snapshot: viewsLocal,
            viewer: local.auth.username.map { ViewerContext(login: $0) },
            profileRules: activeProfileDefaults(in: document),
            teamContext: activeProfileTeamContext(in: document),
            openSetComplete: viewsOpenSetComplete,
            lastCollectionAt: prManager?.lastPublishedOpenPRRoundAt
        )
        // A views file that could not be read is a failure to state, not an empty answer to draw.
        let load: SavedViewLoadState = context.lastLoad?.problem == nil
            ? .received
            : .failed(context.lastLoad?.problem.map(String.init(describing:)) ?? "views.json could not be read")
        // Team Ops travels with the round: `refresh` publishes it only if this round is presented,
        // so a discarded round cannot replace the window's numbers after the fact.
        //
        // The team-wide tables read the **last complete published round**, not the live `prList`:
        // a refresh repaints `prList` with half-finished incremental frames (an index-only frame
        // carries new PRs the pass has not observed yet), and those must never be reported as this
        // round's complete set. The frame-driven list keeps serving the other surfaces; only the
        // team tables switch source. With no published round yet, the source falls back to the live
        // list, and `teamOpsOpenSetComplete` reports "not complete".
        let teamOpsLocal = AppDelegate.makeLocalSnapshot(
            oauthManager: oauthManager,
            prManager: prManager,
            prList: TeamOpsRoundSource.list(
                published: prManager?.lastPublishedRound?.prList,
                live: prList
            )
        )
        let teamOps = teamOpsRound(
            local: teamOpsLocal,
            document: document,
            openSetComplete: teamOpsOpenSetComplete(local: local)
        )
        // Milestones sections come from the same pass's local cache and the same profile's
        // milestone bindings. Blocking is the existing engine's judgement for this profile's
        // Milestones view, not a second rule set invented here.
        let milestones = milestonesRound(local: viewsLocal, document: document, evaluation: evaluation)
        // One index for the round: both surfaces query the same table.
        context.refresh(
            evaluation: evaluation,
            load: load,
            rows: SavedViewRowSnapshotLookup.index(viewsRound.list),
            slotReadings: SlotReadings.readings(
                slots: context.menuBarSlots,
                pullRequests: viewsRound.list.allPRs.filter { $0.state == .open },
                openSetComplete: viewsOpenSetComplete,
                evaluations: evaluation.views
            ),
            // The activation this round was started under, not the one active now. `nil` when the
            // round was not tracked (a views-file change, a fixture), which the context takes as
            // "belongs to the current activation" -- the pre-§3.3 behaviour.
            ticket: prManager?.lastPublishedRoundTicket,
            milestones: milestones,
            teamOps: teamOps
        )
        statusBarController?.updateSavedViewsBadge(count: context.statusItemBadgeCount)
        syncTeamRoster()
    }

    /// The rules the named profile evaluates under.
    ///
    /// Resolves the profile exactly as `teamOpsRound` does — by `activeProfileID`, not the
    /// resolved-active fallback — so a caller that shares one `document` gets one profile's rules
    /// on both surfaces. A profile that cannot be found yields the product defaults, which is what
    /// a fresh or single-profile install behaves like.
    private func activeProfileDefaults(in document: ProfilesDocument) -> BlockerRules {
        document.profile(id: document.activeProfileID)?.defaultBlockerRules ?? BlockerRules()
    }

    private func activeProfileTeamContext(in document: ProfilesDocument) -> TeamContext? {
        document.profile(id: document.activeProfileID)?.teamContext
    }

    /// Convenience for callers that hold no document yet (the Settings preview).
    private func activeProfileDefaults() -> BlockerRules {
        activeProfileDefaults(in: profileStore.snapshot().document)
    }

    /// The Milestones view's sections for this round, built once and handed to both surfaces.
    ///
    /// Blockers are read from the existing `BlockerEngine` output for the active profile's
    /// Milestones view; the UI never re-judges a row. No request is made here: rows come from the
    /// cache the round already holds and counters from the milestone cache.
    private func milestonesRound(
        local: LocalSnapshot,
        document: ProfilesDocument,
        evaluation: SavedViewsEvaluation
    ) -> MilestoneViewData {
        let activeProfile = document.profile(id: document.activeProfileID)
        let profileRules = activeProfile?.defaultBlockerRules ?? BlockerRules()
        return MilestoneRoundBuilder.make(
            runtime: savedViewsRuntime,
            profile: activeProfile,
            snapshot: local,
            evaluation: evaluation,
            profileRules: profileRules,
            viewer: local.auth.username.map { ViewerContext(login: $0) }
        )
    }

    /// Team Ops for this round: the snapshots come from the pass the evaluation already described
    /// (one read, one set of facts), and the workspace applies each view's own filter hit set when
    /// it builds a summary. Nil for a personal profile, which has no roster to report on.
    private func teamOpsRound(
        local: LocalSnapshot,
        document: ProfilesDocument,
        openSetComplete: Bool
    ) -> SavedViewWorkspaceModel.TeamOpsRound? {
        guard let active = document.profile(id: document.activeProfileID) else {
            return nil
        }
        // A Team profile is always reachable in Team Ops, even before a roster exists: the
        // workspace shows the two-step guide instead of hiding the tab. A personal profile still
        // gets no Team Ops tab.
        let teamContext: TeamContext
        if let existing = active.teamContext {
            teamContext = existing
        } else if active.kind == .team {
            teamContext = TeamContext(memberSource: .manual)
        } else {
            return nil
        }
        let mapping = savedViewsRuntime.snapshots(headers: SavedViewsRuntime.allRows(in: local))
        // Sorted so the same pass produces the same input twice; the aggregator does not depend on
        // the order, and a stable one keeps a re-run comparable.
        let allPRs = mapping.snapshots.keys.sorted().compactMap { mapping.snapshots[$0] }
        return SavedViewWorkspaceModel.TeamOpsRound(
            profileID: active.id,
            teamContext: teamContext,
            allPRs: allPRs,
            // Whether this pass actually completed the open set. The workspace withholds the
            // team-wide load and recommendations until it has; an empty pre-collection `allPRs`
            // is "not collected", not "the team has nothing open".
            openSetComplete: openSetComplete,
            rules: active.defaultBlockerRules,
            // The roster state this round started with, not a fetch it is about to do: the fetch
            // runs after the publish and cannot describe this round (§3.3 / CoreBadger).
            syncOutcome: TeamSyncOutcome.derive(
                lastFailure: teamContext.githubTeam?.lastFailure,
                lastSyncedAt: teamContext.githubTeam?.lastSyncedAt
            ),
            now: Date(),
            calendar: .current,
            profileKind: active.kind,
            views: active.views
        )
    }

    /// Keeps a team profile's remote roster current, beside a refresh round and never inside the
    /// activation entry: activation decides which profile is active and which generation rounds
    /// belong to, while a roster fetch is about who the team is. Mixing them would make the gate
    /// depend on the network.
    ///
    /// The socket never does this — `team_load` reads the cache — so a CLI answer can be a day old,
    /// which is the point: a read must not spend the person's GitHub quota.
    private func syncTeamRoster() {
        guard !teamRosterSyncInFlight else { return }
        let profileID = profileStore.snapshot().activeProfileID
        let now = Date()
        guard case .fetch(let org, let slug) = TeamMemberSync.plan(
            store: profileStore,
            profileID: profileID,
            now: now
        ) else { return }

        teamRosterSyncInFlight = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.teamRosterSyncInFlight = false }
            // No client is our own state, not the team's: recording a failure here would make the
            // roster look like it failed to fetch when nothing was ever asked.
            guard let client = self.prManager?.apiClient else {
                rosterSyncLogger.debug("team roster sync skipped: no GitHub client")
                return
            }
            do {
                let logins = try await client.fetchTeamMemberLogins(org: org, slug: slug)
                let recorded = try TeamMemberSync.record(
                    logins: logins,
                    org: org,
                    slug: slug,
                    at: Date(),
                    store: self.profileStore,
                    profileID: profileID
                )
                // A successful background sync just changed the committed roster; recompute Team
                // Ops from the local file instead of waiting for the next round. The nested
                // `syncTeamRoster` returns on the in-flight guard, so this adds no request.
                if case .written = recorded { self.pushSavedViewsRound() }
            } catch {
                // A failed fetch keeps the roster and its timestamp and records the failure, so the
                // parse falls back to the hand-written roster instead of showing stale people as if
                // they were current. An empty answer is named separately: "nobody came back" and
                // "the request failed" are different things to read in the file later.
                let reason: String
                if case TeamMemberSync.RecordError.emptyRoster = error {
                    reason = "the team returned no members"
                } else {
                    reason = "team roster fetch failed: \(error.localizedDescription)"
                }
                let recorded = try? TeamMemberSync.recordFailure(
                    reason: reason,
                    org: org,
                    slug: slug,
                    at: Date(),
                    store: self.profileStore,
                    profileID: profileID
                )
                // A recorded failure is still a write: the Workspace should show why the roster
                // could not be read now, not after the next round.
                if recorded?.writtenRevision != nil { self.pushSavedViewsRound() }
            }
        }
    }

    private func hasCompleteSavedViewsOpenSet(snapshot: LocalSnapshot) -> Bool {
        prManager?.lastPublishedOpenPRRoundAt != nil && snapshot.auth.isAuthenticated
            && !snapshot.refresh.isLoading && snapshot.refresh.status == "idle" && snapshot.refresh.error == nil
    }

    /// Whether Team Ops may treat the round on screen as a complete pass of the current account.
    ///
    /// Deliberately different from `hasCompleteSavedViewsOpenSet`, which asks only "is nothing in
    /// flight". Team Ops draws team-wide tables (load, bottlenecks, CI cause, standup), so the set
    /// behind them must be a *complete pass of this account*: a published round
    /// (`lastPublishedOpenPRRoundAt`) whose username is the signed-in one. That single check covers
    /// the three ways the data can be someone else's or not yet collected:
    ///
    /// * cold start with a disk cache — the list is non-empty but no pass has published, so the
    ///   stamp is nil (it is not persisted);
    /// * a direct A→B account switch — `prList` and the stamp stay A's until B's first pass lands,
    ///   so the username no longer matches;
    /// * a configuration change — the published round is cleared, so the stamp is nil again.
    ///
    /// Workspace team tables read the published list throughout an ordinary refresh.
    /// Incremental frames update the live list while the published round remains available.
    private func teamOpsOpenSetComplete(local: LocalSnapshot) -> Bool {
        TeamOpsRoundCompleteness.isComplete(
            publishedAt: prManager?.lastPublishedOpenPRRoundAt,
            publishedUsername: prManager?.lastPublishedOpenPRRoundUsername,
            auth: local.auth
        )
    }

    private static func makeLocalSnapshot(
        oauthManager: GitHubOAuthManager?,
        prManager: PRManager?,
        prList prListOverride: PRList? = nil
    ) -> LocalSnapshot {
        let refreshStatus: String
        let refreshError: String?
        switch prManager?.refreshState ?? .idle {
        case .idle:
            refreshStatus = "idle"
            refreshError = prManager?.prList.error?.localizedDescription
        case .loading:
            refreshStatus = "loading"
            refreshError = nil
        case .error(let error):
            refreshStatus = "error"
            refreshError = error.localizedDescription
        }

        return LocalSnapshotFactory.makeSnapshot(
            input: LocalSnapshotInput(
                appVersion: appInfoValue("CFBundleShortVersionString"),
                buildVersion: appInfoValue("CFBundleVersion"),
                bundleIdentifier: Bundle.main.bundleIdentifier ?? "unknown",
                authState: oauthManager?.authState ?? .empty,
                prList: prListOverride ?? prManager?.prList ?? .empty,
                rateLimitInfo: prManager?.rateLimitInfo ?? .empty,
                pinnedPRIdentifiers: prManager?.pinnedPRIdentifiers ?? [],
                minimumApprovalsForReadyToMerge: prManager?.configuration.minimumApprovalsForReadyToMerge ??
                    Configuration.default.minimumApprovalsForReadyToMerge,
                refreshStatus: refreshStatus,
                refreshError: refreshError
            )
        )
    }

    private static func appInfoValue(_ key: String) -> String {
        Bundle.main.object(forInfoDictionaryKey: key) as? String ?? "unknown"
    }

    /// Which account the directory cache belongs to.
    ///
    /// The token is the only per-account fact reachable from here, and hashing it keeps it out of a
    /// key that could end up in a log or a crash report. A different token starts a different
    /// cache, which is the isolation the fields need; the value is never shown.
    private func inputDirectoryScope() -> String {
        guard let client = prManager?.apiClient else { return "" }
        let token = client.monitorToken
        guard !token.isEmpty else { return "" }
        return SHA256.hash(data: Data(token.utf8))
            .map { String(format: "%02x", $0) }
            .joined()
    }

    /// One projection of the state a Settings text field may offer, built when asked rather than
    /// cached, so a suggestion list cannot outlive the refresh that changed it. Reads only: the
    /// collected snapshot, the saved team entries, the reviewers its evidence names, and the
    /// repositories the views already name.
    private func inputCandidateSource() -> InputCandidateSource {
        let local = AppDelegate.makeLocalSnapshot(oauthManager: oauthManager, prManager: prManager)
        let document = profileStore.snapshot().document
        let viewRepositories = document.profiles.flatMap { profile in
            profile.views.compactMap { $0.source.milestone?.repo }
        }
        return InputCandidateSource.make(
            snapshot: local,
            profiles: document.profiles,
            extraRepositories: viewRepositories,
            reviewerLogins: reviewerLogins(in: local)
        )
    }

    /// The logins this app has reliable evidence about as reviewers of the collected pull requests.
    ///
    /// Both halves already exist in the cache the Views runtime evaluates: who was asked
    /// (`requestedReviewerLogins`) and who gave a verdict (`latestReviewerStates`). Reading them here
    /// adds no collection and no request — it is the same projection the blocker engine reads.
    private func reviewerLogins(in local: LocalSnapshot?) -> [String] {
        guard let local else { return [] }
        let mapping = savedViewsRuntime.snapshots(headers: SavedViewsRuntime.allRows(in: local))
        var logins: [String] = []
        for snapshot in mapping.snapshots.values {
            logins.append(contentsOf: snapshot.requestedReviewerLogins)
            logins.append(contentsOf: snapshot.latestReviewerStates.keys)
        }
        return logins
    }
}

@MainActor
extension AppDelegate: NSWindowDelegate {
    /// The red button and ⌘W go through here, not through the page's Cancel: an unwritten Views
    /// draft or Profile form has to be offered the same three answers, and a refused save has to
    /// keep the window open rather than close on a draft that never reached the file.
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard sender === settingsWindow else { return true }
        settingsNavigation.cancelPendingProfileSettingsRoute()
        settingsNavigation.cancelPendingRecommendedViewsApply()
        settingsNavigation.cancelPendingViewImport()
        let hasProfileWork = settingsNavigation.hasUnsavedProfileWork()
        let hasWorkspaceWork = settingsNavigation.hasUnsavedWorkspaceWork()
        guard hasProfileWork || hasWorkspaceWork else { return true }
        if hasProfileWork && hasWorkspaceWork {
            let alert = NSAlert()
            alert.messageText = String(localized: "Settings has changes in multiple sections.")
            alert.informativeText = String(localized: "Save or discard each section before closing.")
            alert.addButton(withTitle: String(localized: "OK"))
            alert.runModal()
            return false
        }

        let alert = NSAlert()
        alert.messageText = String(localized: "Settings has unsaved changes.")
        alert.informativeText = String(localized: "Save them before closing, or discard them.")
        alert.addButton(withTitle: String(localized: "Save"))
        alert.addButton(withTitle: String(localized: "Discard Changes"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        switch alert.runModal() {
        case .alertFirstButtonReturn:
            if hasProfileWork {
                return settingsNavigation.saveProfileWork()
            }
            return settingsNavigation.saveWorkspaceWork() == nil
        case .alertSecondButtonReturn:
            if hasProfileWork {
                settingsNavigation.discardProfileWork()
            } else {
                settingsNavigation.discardWorkspaceWork()
            }
            return true
        default:
            return false
        }
    }

    func windowWillClose(_ notification: Notification) {
        let window = notification.object as? NSWindow
        if window === jiraSetupWindow {
            jiraSetupWindow = nil
            jiraSetupCoordinator = nil
            // The red button must not reuse the coordinator.
            return
        }
        if window === activityWindow {
            activityWindow = nil
        } else if window === settingsWindow {
            // The model outlives a tab switch but not the window: drop it so a reopen re-reads.
            settingsNavigation.cancelPendingProfileSettingsRoute()
            settingsNavigation.cancelPendingRecommendedViewsApply()
            settingsNavigation.cancelPendingViewImport()
            settingsNavigation.releaseViewsModel()
            settingsNavigation.releaseWindowHandlers()
            settingsWindow = nil
        } else {
            return
        }
        // Do not treat isMiniaturized here as still-open. This callback can run while that flag is still true.
        scheduleDockIconRestore()
    }

    @objc func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        guard promotedDockIcon else { return true }
        if activityWindow != nil {
            openActivityWindow()
        } else if settingsWindow != nil, let viewModel {
            openSettingsWindow(viewModel: viewModel, tab: settingsNavigation.tab)
        } else {
            openActivityWindow()
        }
        return false
    }
}

#if DEBUG
private enum ExtensionPlatformUITestFixture {
    static let pullRequest = makePullRequest(hasFailedCI: true)
    static let passingPullRequest = makePullRequest(hasFailedCI: false)
    @MainActor
    static func seedSurfaceHealth(in store: ExtensionPlatformStore) {
        store.reportSurfaceHealth(
            surface: BrowserSurfaceV2.checksJobTrailing.rawValue,
            state: .missing,
            detail: "UI fixture: exact Checks job anchor missing"
        )
        store.reportSurfaceHealth(
            surface: BrowserSurfaceV2.actionsJobAfterFailureSummary.rawValue,
            state: .ambiguous,
            detail: "UI fixture: multiple Actions failure summaries matched"
        )
    }


    private static func makePullRequest(hasFailedCI: Bool) -> PullRequest {
        PullRequest(
            id: 1238,
            number: 1238,
            title: hasFailedCI ? "UI fixture failed check" : "UI fixture passing checks",
            author: "octocat",
            authorAvatarURL: nil,
            repositoryOwner: "example-org",
            repositoryName: "example-repo",
            url: URL(string: "https://github.com/example-org/example-repo/pull/1238")!,
            state: .open,
            isDraft: false,
            createdAt: Date(timeIntervalSince1970: 1_775_000_000),
            updatedAt: Date(timeIntervalSince1970: 1_775_000_100),
            mergedAt: nil,
            body: nil,
            conversationComments: [],
            lastCommitAt: Date(timeIntervalSince1970: 1_775_000_100),
            headCommitOid: "0123456789abcdef",
            reviewThreads: [],
            category: .authored,
            hasBaseConflicts: false,
            ciStatus: hasFailedCI ? .failure : .success,
            checkSuccessCount: hasFailedCI ? 3 : 4,
            checkFailureCount: hasFailedCI ? 1 : 0,
            checkPendingCount: 0,
            myLastReviewState: nil,
            myLastReviewAt: nil,
            reviewRequestedAt: nil,
            myThreadsAllResolved: true,
            approvalCount: 2,
            changesRequestedCount: 0,
            ciExtendedInfo: CIExtendedInfo(
                isRunning: false,
                workflows: [
                    CIWorkflowInfo(
                        name: "unit-test",
                        isWorkflow: true,
                        successCount: hasFailedCI ? 3 : 4,
                        failureCount: hasFailedCI ? 1 : 0,
                        pendingCount: 0
                    )
                ]
            )
        )
    }

    static func snapshot(hasFailedCI: Bool) -> LocalSnapshot {
        let fixture = hasFailedCI ? pullRequest : passingPullRequest
        return LocalSnapshotFactory.makeSnapshot(
            input: LocalSnapshotInput(
                appVersion: "1.0.0",
                buildVersion: "1",
                bundleIdentifier: "com.example.ghpr-ui-test",
                authState: AuthState(accessToken: nil, username: "octocat", authMethod: nil),
                prList: PRList(
                    lastUpdated: Date(timeIntervalSince1970: 1_775_000_100),
                    pullRequests: [fixture],
                    isLoading: false,
                    error: nil
                ),
                rateLimitInfo: RateLimitInfo(
                    limit: 5_000,
                    remaining: 4_999,
                    resetDate: Date(timeIntervalSince1970: 1_775_003_600)
                ),
                pinnedPRIdentifiers: [],
                minimumApprovalsForReadyToMerge: 2,
                refreshStatus: "idle",
                refreshError: nil
            ),
            now: Date(timeIntervalSince1970: 1_775_000_100)
        )
    }
}

@MainActor
private struct ExtensionPlatformPRActionsUITestView: View {
    @ObservedObject var controller: ExtensionPlatformController
    let hasFailedCI: Bool

    private var pullRequest: PullRequest {
        hasFailedCI
            ? ExtensionPlatformUITestFixture.pullRequest
            : ExtensionPlatformUITestFixture.passingPullRequest
    }

    private var latestRun: SkillRun? {
        controller.store.runs(
            pageKey: GitHubPageContext.pullRequest(
                repository: pullRequest.repoFullName,
                number: pullRequest.number
            ).key
        ).first
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("PR Actions")
                .font(.headline)
            PRRowView(
                pr: pullRequest,
                onOpen: {},
                onOpenJira: { _ in },
                onCopyURL: {},
                onRerunFailedCI: {},
                onAnalyzeCIFailure: {},
                onOpenRawDiagnostics: {},
                onRunSkill: { skillID in
                    Task { @MainActor in
                        _ = try? await controller.runRevisionSkill(
                            id: skillID,
                            repository: pullRequest.repoFullName,
                            number: pullRequest.number
                        )
                    }
                },
                onInstallBrowserUserscript: {},
                runnableSkills: controller.runnableRevisionSkills(),
                extensionRun: controller.activeRun(
                    repository: pullRequest.repoFullName,
                    number: pullRequest.number
                ),
                extensionAnalysis: controller.latestAnalysis(
                    repository: pullRequest.repoFullName,
                    number: pullRequest.number
                ),
                extensionTags: controller.tags(
                    repository: pullRequest.repoFullName,
                    number: pullRequest.number
                )
            )
            Text("Tags: \(controller.tags(repository: pullRequest.repoFullName, number: pullRequest.number).map(\.displayName).sorted().joined(separator: ", "))")
                .accessibilityIdentifier("pr-action-tags")
            Text(
                "Analysis: \(controller.latestAnalysis(repository: pullRequest.repoFullName, number: pullRequest.number)?.verdict.displayName ?? "None")"
            )
            .accessibilityIdentifier("pr-action-analysis")
            Text("Last run: \(latestRun?.status.displayName ?? "None")")
                .accessibilityIdentifier("pr-action-last-run")
        }
        .padding()
        .frame(width: 420, height: 190)
    }
}
#endif
