import SwiftUI
import ServiceManagement
import AppKit

enum SettingsWindowMetrics {
    /// Wide enough for the six-item sidebar plus the full-width profile editor without clipping
    /// the section picker, the form fields or the bottom Save button.
    static let width: CGFloat = 780
    static let height: CGFloat = 580
    static let sidebarWidth: CGFloat = 180
}

/// Settings pages. Add a preference to an existing page unless it is its own product surface.
enum SettingsTab: String, CaseIterable, Identifiable {
    case profiles
    case general
    case pullRequests
    case alerts
    case integrations
    case advanced
    case views
    case team

    static var allCases: [SettingsTab] {
        [.profiles, .general, .pullRequests, .alerts, .integrations, .advanced]
    }

    static var globalCases: [SettingsTab] {
        [.general, .pullRequests, .alerts, .integrations, .advanced]
    }

    var id: String { rawValue }

    var title: LocalizedStringKey {
        switch self {
        case .general: return "General"
        case .profiles: return "Profiles"
        case .pullRequests: return "Pull Requests"
        case .views: return "Views"
        case .team: return "Team"
        case .alerts: return "Alerts"
        case .integrations: return "Integrations"
        case .advanced: return "Advanced"
        }
    }

    var symbol: String {
        switch self {
        case .general: return "gearshape"
        case .profiles: return "person.crop.rectangle.stack"
        case .pullRequests: return "list.bullet.rectangle"
        case .views: return "bookmark"
        case .team: return "person.3"
        case .alerts: return "bell"
        case .integrations: return "puzzlepiece.extension"
        case .advanced: return "wrench.and.screwdriver"
        }
    }
}

@MainActor
final class SettingsNavigation: ObservableObject {
    @Published var tab: SettingsTab = .general
    /// Created once per Settings window: the Views draft has to survive a tab switch, and the
    /// window's own Save and red button have to reach the very same model.
    private var storedViewsModel: SettingsViewsModel?
    private var storedViewsProfileID: String?

    func viewsModel(
        previewProvider: SettingsViewsModel.PreviewProvider?,
        milestoneResolver: SettingsViewsModel.MilestoneResolver? = nil,
        milestoneSuggestions: SettingsViewsModel.MilestoneSuggestionProvider? = nil,
        milestoneOrganizations: SettingsViewsModel.OrganizationSuggestionProvider? = nil,
        milestoneRepositories: SettingsViewsModel.RepositorySuggestionProvider? = nil,
        directory: InputDirectory? = nil,
        profileID: String? = nil,
        onSaved: (() -> Void)?,
        replacingStored: Bool = false
    ) -> SettingsViewsModel {
        if !replacingStored,
           storedViewsProfileID == profileID,
           let storedViewsModel { return storedViewsModel }
        let model = SettingsViewsModel(
            previewProvider: previewProvider,
            milestoneResolver: milestoneResolver,
            milestoneSuggestions: milestoneSuggestions,
            milestoneOrganizations: milestoneOrganizations,
            milestoneRepositories: milestoneRepositories,
            directory: directory,
            profileID: profileID,
            onSaved: onSaved
        )
        storedViewsModel = model
        storedViewsProfileID = profileID
        return model
    }

    /// Asked by the window delegate before the red button takes the window away.
    var hasUnsavedViewsWork: Bool { storedViewsModel?.hasUnsavedWork == true }

    @discardableResult
    func saveViews() -> Bool { storedViewsModel?.saveNow() ?? true }

    func discardViews() { storedViewsModel?.discardEverything() }

    /// Called when the Settings window goes away: the next visit must read the file again rather
    /// than inherit whatever the last visit's draft happened to be.
    func releaseViewsModel() {
        storedViewsModel = nil
        storedViewsProfileID = nil
    }

    /// A one-shot request from Team Ops' setup guide to apply the Team recommended preset to a
    /// Team profile's Views draft. It names the profile that asked: the Settings window pins the
    /// profile it opened for, and a preset run on another profile's draft would edit the wrong
    /// one. The request stays here until it has been applied once, so closing and reopening
    /// Settings never replays a request that already ran.
    struct RecommendedViewsApplyRequest: Equatable, Sendable {
        let profileID: String
        let serial: Int
        let preset: RecommendedViews.Preset?
    }

    @Published private(set) var pendingRecommendedViewsApply: RecommendedViewsApplyRequest?
    @Published private(set) var pendingProfileSettingsRoute: ProfileSettingsRouteRequest?
    @Published private(set) var pendingViewImport: ViewImportRequest?

    private var nextRecommendedViewsApplySerial = 0
    private var nextProfileSettingsRouteSerial = 0
    private var nextViewImportSerial = 0

    /// Whether the captured target still exists, asked at consumption time as well as capture.
    /// The app installs the live store's read; a standalone navigation assumes it does.
    var profileExists: (String) -> Bool = { _ in true }
    /// The compatibility pages can only edit the active profile. The consolidated page will use
    /// the captured id directly; until then, an intervening profile switch ends the route safely.
    var activeProfileID: () -> String? = { nil }
    var hasUnsavedProfileWork: () -> Bool = { false }
    var saveProfileWork: () -> Bool = { true }
    var discardProfileWork: () -> Void = {}
    var hasUnsavedWorkspaceWork: () -> Bool = { false }
    var saveWorkspaceWork: () -> SettingsTab? = { nil }
    var discardWorkspaceWork: () -> Void = {}
    var reloadAfterExternalProfileWrite: () -> Void = {}

    var hasUnsavedWindowWork: Bool {
        hasUnsavedProfileWork() || hasUnsavedWorkspaceWork()
    }

    func profileStoreDidChange() {
        guard !hasUnsavedWindowWork else { return }
        reloadAfterExternalProfileWrite()
    }

    func requestApplyRecommendedViews(
        profileID: String,
        preset: RecommendedViews.Preset? = nil
    ) {
        nextRecommendedViewsApplySerial &+= 1
        pendingRecommendedViewsApply = RecommendedViewsApplyRequest(
            profileID: profileID,
            serial: nextRecommendedViewsApplySerial,
            preset: preset
        )
    }

    /// Clears the request once it has been handed to the draft it named. Only the request that is
    /// still pending is cleared: a newer one is not cancelled by an older window.
    func consumeRecommendedViewsApply(_ request: RecommendedViewsApplyRequest) {
        guard pendingRecommendedViewsApply == request else { return }
        pendingRecommendedViewsApply = nil
    }

    /// Ends one attempt without applying it. Matching the exact request keeps a newer request
    /// alive when an older window or save finishes late.
    func cancelRecommendedViewsApply(_ request: RecommendedViewsApplyRequest) {
        consumeRecommendedViewsApply(request)
    }

    func requestProfileSettingsRoute(_ route: ProfileSettingsRoute) -> ProfileSettingsRouteRequest {
        // A newer route replaces the one a pending import was travelling with; that import can no
        // longer land on the page it asked for, so it does not get to replay on the new page.
        if let replaced = pendingProfileSettingsRoute {
            cancelViewImport(forRoute: replaced)
        }
        nextProfileSettingsRouteSerial &+= 1
        let request = ProfileSettingsRouteRequest(route: route, serial: nextProfileSettingsRouteSerial)
        pendingProfileSettingsRoute = request
        return request
    }

    func consumeProfileSettingsRoute(_ request: ProfileSettingsRouteRequest) {
        guard pendingProfileSettingsRoute == request else { return }
        pendingProfileSettingsRoute = nil
    }

    func cancelProfileSettingsRoute(_ request: ProfileSettingsRouteRequest) {
        cancelViewImport(forRoute: request)
        consumeProfileSettingsRoute(request)
    }

    enum ProfileSettingsRouteAnswerOutcome: Equatable {
        case proceed
        case cancelled
        case saveFailed(SettingsTab?)
        case profileUnavailable
        case activeProfileChanged
        case superseded
    }

    func answerProfileSettingsRoute(
        _ request: ProfileSettingsRouteRequest,
        owner: ProfileSettingsRouteGuard.DraftOwner,
        answer: SettingsViewsLeaveGuard.Answer
    ) -> ProfileSettingsRouteAnswerOutcome {
        guard pendingProfileSettingsRoute == request else { return .superseded }
        guard answer != .cancel else {
            cancelProfileSettingsRoute(request)
            return .cancelled
        }
        let route = request.route
        let targetIsAvailable = route.profileID.map(profileExists) ?? false
        if !targetIsAvailable, route.intent != .manageProfiles {
            cancelProfileSettingsRoute(request)
            return .profileUnavailable
        }
        if targetIsAvailable, activeProfileID() != route.profileID {
            cancelProfileSettingsRoute(request)
            return .activeProfileChanged
        }

        switch (owner, answer) {
        case (.profileForm, .save):
            guard saveProfileWork() else {
                cancelProfileSettingsRoute(request)
                return .saveFailed(.profiles)
            }
        case (.profileForm, .discard):
            discardProfileWork()
        case (.workspacePages, .save):
            if let refused = saveWorkspaceWork() {
                cancelProfileSettingsRoute(request)
                return .saveFailed(refused)
            }
        case (.workspacePages, .discard):
            discardWorkspaceWork()
        case (_, .cancel):
            cancelProfileSettingsRoute(request)
            return .cancelled
        }

        guard pendingProfileSettingsRoute == request else { return .superseded }
        let targetStillAvailable = route.profileID.map(profileExists) ?? false
        if !targetStillAvailable, route.intent != .manageProfiles {
            cancelProfileSettingsRoute(request)
            return .profileUnavailable
        }
        if targetStillAvailable, activeProfileID() != route.profileID {
            cancelProfileSettingsRoute(request)
            return .activeProfileChanged
        }
        return .proceed
    }

    func cancelPendingProfileSettingsRoute() {
        if let request = pendingProfileSettingsRoute {
            cancelProfileSettingsRoute(request)
        }
        // The window is going away (or the attempt was abandoned): nothing that was waiting to
        // prefill an editor in it may stay behind and pop up on the next open.
        pendingViewImport = nil
    }

    func cancelPendingRecommendedViewsApply() {
        guard let request = pendingRecommendedViewsApply else { return }
        cancelRecommendedViewsApply(request)
    }

    /// A one-shot request from a `ghpr://view/import` link to open a prefilled new-view editor in
    /// one profile. It never writes: only Save in that editor commits anything.
    struct ViewImportRequest: Equatable, Sendable {
        let profileID: String
        let serial: Int
        /// The Settings route this import travels with. The route takes the window through its
        /// dirty-draft guard; after that lands, the import fills the editor it named. Nil for a
        /// request made without a route (a standalone prefill).
        let routeSerial: Int?
        let prefill: SavedViewImportPrefill
    }

    @discardableResult
    func requestViewImport(profileID: String, prefill: SavedViewImportPrefill) -> ViewImportRequest {
        nextViewImportSerial &+= 1
        let request = ViewImportRequest(
            profileID: profileID,
            serial: nextViewImportSerial,
            routeSerial: pendingProfileSettingsRoute?.serial,
            prefill: prefill
        )
        pendingViewImport = request
        return request
    }

    /// Clears the request once it reached the editor it named. Only the matching request clears,
    /// so a newer link is not cancelled by an older window.
    func consumeViewImport(_ request: ViewImportRequest) {
        guard pendingViewImport == request else { return }
        pendingViewImport = nil
    }

    func cancelViewImport(_ request: ViewImportRequest) {
        consumeViewImport(request)
    }

    func cancelPendingViewImport() {
        pendingViewImport = nil
    }

    /// Ends the pending view import when it belongs to this route, or when it stands alone.
    /// An import already paired with a newer route survives an older attempt being cancelled late.
    func cancelViewImport(forRoute request: ProfileSettingsRouteRequest) {
        guard let pending = pendingViewImport else { return }
        guard let routeSerial = pending.routeSerial, routeSerial != request.serial else {
            pendingViewImport = nil
            return
        }
    }

    func releaseWindowHandlers() {
        hasUnsavedProfileWork = { false }
        saveProfileWork = { true }
        discardProfileWork = {}
        hasUnsavedWorkspaceWork = { false }
        saveWorkspaceWork = { nil }
        discardWorkspaceWork = {}
        reloadAfterExternalProfileWrite = {}
        activeProfileID = { nil }
        profileExists = { _ in true }
    }
}

/// Applies Team Ops' one-shot recommended-views request to a Settings Views draft.
///
/// The request names the Team profile that asked. A Settings window pins the profile it opened
/// for; when that is not the requested profile the draft on screen is left exactly as it is and
/// both the page and navigation explain that the attempt ended. Reopening Settings cannot replay it.
@MainActor
enum RecommendedViewsApplyHandler {
    enum Outcome: Equatable {
        case noRequest
        case waitingForDraft
        case applied(profileID: String)
        case profileMismatch(editingProfileID: String?)
        case profileRemoved(profileID: String)
    }

    static let mismatchMessage =
        "These views belong to another profile. They were not changed; reopen Settings for that profile and choose Apply Recommended Views again."

    static let removedMessage =
        "That profile no longer exists, so the recommended views were not applied."

    @discardableResult
    static func handle(_ navigation: SettingsNavigation, model: SettingsViewsModel?) -> Outcome {
        guard let request = navigation.pendingRecommendedViewsApply else { return .noRequest }
        guard navigation.profileExists(request.profileID) else {
            navigation.cancelRecommendedViewsApply(request)
            model?.report(removedMessage)
            return .profileRemoved(profileID: request.profileID)
        }
        guard let model else { return .waitingForDraft }
        guard model.editingProfileID == request.profileID else {
            model.report(mismatchMessage)
            navigation.cancelRecommendedViewsApply(request)
            return .profileMismatch(editingProfileID: model.editingProfileID)
        }
        model.applyRecommendedViews(preset: request.preset)
        navigation.consumeRecommendedViewsApply(request)
        return .applied(profileID: request.profileID)
    }
}

/// Opens a prefilled new-view editor for a `ghpr://view/import` link.
///
/// The link names no profile of its own: the app captures the active profile when the link
/// arrives and pins it here. The editor only opens when the Views draft on screen belongs to that
/// profile; anything else ends visibly without touching either profile. Nothing is written — the
/// person still has to commit and Save, and Cancel leaves the file untouched.
@MainActor
enum SavedViewsImportHandler {
    enum Outcome: Equatable {
        case noRequest
        case notOnProfiles
        case waitingForDraft
        case applied(profileID: String)
        case profileMismatch(editingProfileID: String?)
        case profileRemoved(profileID: String)
        case editorBusy
    }

    static let mismatchMessage =
        String(localized: "This link belongs to another profile. Open Settings for the active profile and try again; nothing was changed.")

    static let removedMessage =
        String(localized: "That profile no longer exists, so the imported view was not opened.")

    static let editorBusyMessage =
        String(localized: "Finish or cancel the view you are editing before importing another one.")

    @discardableResult
    static func handle(
        _ navigation: SettingsNavigation,
        model: SettingsViewsModel?,
        tab: SettingsTab = .profiles
    ) -> Outcome {
        guard let request = navigation.pendingViewImport else { return .noRequest }
        // An editor opened while another page is showing would be an invisible draft holding the
        // window's "Unsaved changes"; only the Profiles page applies the prefill.
        guard tab == .profiles else { return .notOnProfiles }
        guard navigation.profileExists(request.profileID) else {
            navigation.cancelViewImport(request)
            model?.report(removedMessage)
            return .profileRemoved(profileID: request.profileID)
        }
        guard let model else { return .waitingForDraft }
        guard model.editingProfileID == request.profileID else {
            model.report(mismatchMessage)
            navigation.cancelViewImport(request)
            return .profileMismatch(editingProfileID: model.editingProfileID)
        }
        guard model.beginImport(request.prefill) else {
            model.report(editorBusyMessage)
            navigation.cancelViewImport(request)
            return .editorBusy
        }
        navigation.consumeViewImport(request)
        return .applied(profileID: request.profileID)
    }
}

/// What a `ghpr://view/import` link asks Settings to do, decided without opening anything.
///
/// The import does not become a tab change of its own: it travels with the existing profile
/// settings route, so the window's dirty-draft guard, its profile checks and its cancellation all
/// apply exactly as they do for every other route. The tab is left where it is for the caller to
/// open Settings on, and the page enters Profiles itself once the route lands.
@MainActor
enum SavedViewImportRouting {
    enum Outcome: Equatable {
        case requested(profileID: String, route: ProfileSettingsRouteRequest, viewImport: SettingsNavigation.ViewImportRequest)
        case ignored(SavedViewImportURLError)
        case noActiveProfile
    }

    static func request(
        _ url: URL,
        navigation: SettingsNavigation,
        snapshot: ProfilesSnapshot
    ) -> Outcome {
        switch SavedViewImportURL.parse(url) {
        case .failure(let error):
            return .ignored(error)
        case .success(let prefill):
            let document = snapshot.document
            let activeID = document.activeProfileID
            guard document.profile(id: activeID) != nil else { return .noActiveProfile }
            let route = navigation.requestProfileSettingsRoute(ProfileSettingsRoute(
                intent: .editViews,
                profileID: activeID,
                section: .viewsAndMenuBar,
                recommendedPreset: nil
            ))
            let viewImport = navigation.requestViewImport(profileID: activeID, prefill: prefill)
            return .requested(profileID: activeID, route: route, viewImport: viewImport)
        }
    }
}

enum ProfileSettingsRouteGuard {
    enum DraftOwner: Equatable {
        case profileForm
        case workspacePages
    }

    /// Where a route can actually land, judged against the profile that exists right now.
    enum Target: Equatable {
        case profile(String)
        /// Manage Profiles still opens the management page when the active id names no profile.
        case manageProfilesWithoutTarget
        /// A profile-specific entry whose captured target is gone: a visible unavailable state,
        /// never a fallback to another profile.
        case targetUnavailable
    }

    enum Decision: Equatable {
        case proceed
        case confirm(DraftOwner)
        case multipleDrafts
    }

    static func target(
        of route: ProfileSettingsRoute,
        profileExists: (String) -> Bool
    ) -> Target {
        if let profileID = route.profileID, profileExists(profileID) {
            return .profile(profileID)
        }
        return route.intent == .manageProfiles ? .manageProfilesWithoutTarget : .targetUnavailable
    }

    static func decision(
        profileFormIsDirty: Bool,
        viewsAreDirty: Bool,
        teamIsDirty: Bool
    ) -> Decision {
        let workspaceIsDirty = viewsAreDirty || teamIsDirty
        if profileFormIsDirty && workspaceIsDirty { return .multipleDrafts }
        if profileFormIsDirty { return .confirm(.profileForm) }
        if workspaceIsDirty { return .confirm(.workspacePages) }
        return .proceed
    }
}

extension ProfileSettingsSection {
    /// The old page each profile section used to live on. The consolidated Settings window
    /// decides where a route lands from `ProfileSettingsRoute.settingsTab`; this mapping keeps
    /// the legacy route-receipt assertions honest.
    var legacyTab: SettingsTab {
        switch self {
        case .basicAndTeam, .advanced: return .profiles
        case .viewsAndMenuBar: return .views
        }
    }
}


struct SettingsDraft {
    var refreshInterval: Double = 60
    var refreshOnOpen: Bool = true
    var repositories: String = ""
    var showDrafts: Bool = true
    var minimumApprovalsForReadyToMerge: Int = 1
    var notificationsEnabled: Bool = true
    var ciStatusExcludeFilter: String = "review"
    var pausePollingInLowPowerMode: Bool = true
    var pausePollingOnExpensiveNetwork: Bool = true
    var showMyReviewStatus: Bool = false
    var automaticallyCheckForUpdates: Bool = true
    var openAtCmuxFirst: Bool = false
    var graphQLEndpoint: String = ""
    var httpProxyURL: String = ""
    var httpProxyUsername: String = ""
    var httpProxyPassword: String = ""
    var jiraServerURL: String = ""
    var newPATToken = ""
    var monitorEnabled: Bool = true
    var notificationTargets: Set<DigestChannel> = [.macOS]
    var notificationEventKinds: Set<PRActivityEventKind> = Set(PRActivityEventKind.allCases)
    var notificationRepositories: String = ""
    var slackEnabled = false
    var slackMessageTemplate = "{{digest}}"
    var slackBotToken: String = ""
    var slackUserID: String = ""
    var commentShortcuts: [CommentShortcut] = []
}

/// A Views draft prepared for the window's single Save.
///
/// The window writes this catalog and the team roster in one transaction over `profiles.json`, so
/// it needs what the page already holds: which profile the catalog belongs to (`nil` = the active
/// one), the catalog itself, and the revision it was read at. That revision is compared with the
/// other page's against one read of the file; a page whose base has moved is refused, which is why
/// this app's own writes hand the new revision over instead of leaving the other page to guess.
struct PendingViewsDraft: Equatable {
    var profileID: String?
    var views: [SavedViewDefinition]
    var revision: UInt64
}

enum SlackSetupState: Equatable {
    case idle
    case verifying
    case connected(String)
    case failure(String)
}

enum JiraConnectionTestState: Equatable {
    case idle
    case testing
    case success(String?)
    case failure(String)
}

struct SettingsStatus {
    var authState: AuthState
    var launchAtLogin: Bool
    var isValidatingPAT: Bool
    var patErrorMessage: String?
    var currentVersionDescription: String
    var updateCheckButtonTitle: LocalizedStringKey
    var isUpdateBusy: Bool
    var isUpdateCheckInProgress: Bool
    var jiraConnectionState: JiraConnectionState
    var jiraTest: JiraConnectionTestState
    var slack: SlackSetupState
    var isSlackDeliveryConfigured: Bool
    var slackWorkspaceName: String
    var connectedSlackUserID: String
    var browser: BrowserIntegrationPresentation
}

struct SettingsActions {
    var save: (SettingsDraft) -> Void
    var cancel: () -> Void
    var signOut: () -> Void
    var signIn: () -> Void
    var switchToOAuth: () -> Void
    var clearPATError: () -> Void
    var checkForUpdates: () -> Void
    var resetOnboarding: () -> Void
    var clearCaches: () -> Void
    var resetJiraTest: () -> Void
    var sendSlackTest: () -> Void
    var switchToPAT: (String) -> Void
    var setLaunchAtLogin: (Bool) -> Void
    var openJiraSetup: (String) -> Void
    var testJira: (String) -> Void
    var verifySlack: (String, String) -> Void
    var browser: BrowserIntegrationActions
}

struct SettingsView: View {
    @ObservedObject var viewModel: PRListViewModel
    @ObservedObject var onboardingManager: OnboardingManager
    @ObservedObject var updateManager: UpdateManager
    @ObservedObject var extensionPlatformController: ExtensionPlatformController
    @ObservedObject var navigation: SettingsNavigation
    var presentationCoordinator: AppPresentationCoordinator? = nil
    /// Called after Saved Views were saved to disk, so the app can re-read what its surfaces draw.
    var onSavedViewsChanged: (() -> Void)? = nil
    /// Commits a profile selection through the same activation entry as the panel switcher.
    var activateProfile: ((String) -> ProfileSwitch.Receipt?)? = nil
    var activateDeletedProfile: ((ProfilesDocument) -> Void)? = nil
    /// Injected by the app so the Views page reuses its own read-only evaluation for previews.
    var savedViewsPreview: SettingsViewsModel.PreviewProvider? = nil
    /// Injected by the app so a typed milestone number can be turned into the title filtering
    /// compares. The page never opens its own GitHub path.
    var milestoneResolver: SettingsViewsModel.MilestoneResolver? = nil
    /// Injected by the app so the milestone field can offer titles it has already collected.
    var milestoneSuggestions: SettingsViewsModel.MilestoneSuggestionProvider? = nil
    /// Injected by the app so the milestone editor can offer organizations it has already seen.
    var milestoneOrganizations: SettingsViewsModel.OrganizationSuggestionProvider? = nil
    /// Injected by the app so the Repository field narrows to one organization's repositories.
    var milestoneRepositories: SettingsViewsModel.RepositorySuggestionProvider? = nil
    /// Injected by the app so the Organization and Milestone fields can refresh the account's real
    /// directories. Nil leaves them on the local lists, which is what an unsigned build shows.
    var directory: InputDirectory? = nil
    /// Injected by the app so the Team page's fields can offer organizations, team slugs and logins
    /// the app has already seen. Asked when the window appears; never per keystroke.
    var inputCandidates: (() -> InputCandidateSource)? = nil
    /// Injected by the app so the Team page can ask for a roster without reaching GitHub itself.
    var teamRosterRefresher: TeamRosterRefresher? = nil
    /// Handed the document the Profiles page just committed.
    var adoptCommittedProfiles: ((ProfilesDocument) -> Void)? = nil
    @Environment(\.dismiss) private var dismiss

    @State private var launchAtLogin: Bool = SMAppService.mainApp.status == .enabled
    @State private var draft = SettingsDraft()
    @State private var jiraConnectionTestState: JiraConnectionTestState = .idle
    @State private var jiraConnectionTestTask: Task<Void, Never>?
    @State private var slackState: SlackSetupState = .idle
    @State private var slackTask: Task<Void, Never>?
    @State private var agentInstallStatuses = BrowserIntegrationView.loadAgentStatuses()
    @State private var agentInstallError: String?

    var body: some View {
        SettingsContent(onSavedViewsChanged: onSavedViewsChanged,
                        activateProfile: activateProfile,
                        activateDeletedProfile: activateDeletedProfile,
                        draft: $draft, status: status, navigation: navigation, actions: actions,
                        raftExternalAgentIntegration: RaftExternalAgentIntegration.shared,
                        savedViewsPreview: savedViewsPreview,
                        milestoneResolver: milestoneResolver,
                        inputCandidates: inputCandidates,
                        milestoneSuggestions: milestoneSuggestions,
                        milestoneOrganizations: milestoneOrganizations,
                        milestoneRepositories: milestoneRepositories,
                        directory: directory,
                        teamRosterRefresher: teamRosterRefresher,
                        adoptCommittedProfiles: adoptCommittedProfiles)
            .onAppear(perform: loadCurrentSettings)
            .onDisappear {
                jiraConnectionTestTask?.cancel()
                jiraConnectionTestTask = nil
                slackTask?.cancel()
                slackTask = nil
            }
    }

    private var status: SettingsStatus {
        SettingsStatus(
            authState: viewModel.authState,
            launchAtLogin: launchAtLogin,
            isValidatingPAT: viewModel.isValidatingPAT,
            patErrorMessage: viewModel.patError?.localizedDescription,
            currentVersionDescription: currentVersionDescription,
            updateCheckButtonTitle: updateCheckButtonTitle,
            isUpdateBusy: isUpdateBusy,
            isUpdateCheckInProgress: isUpdateCheckInProgress,
            jiraConnectionState: viewModel.jiraConnectionState,
            jiraTest: jiraConnectionTestState,
            slack: slackState,
            isSlackDeliveryConfigured: viewModel.configuration.isSlackDeliveryConfigured,
            slackWorkspaceName: viewModel.configuration.slackWorkspaceName,
            connectedSlackUserID: viewModel.configuration.slackUserID,
            browser: BrowserIntegrationView.presentation(
                controller: extensionPlatformController,
                agentInstallStatuses: agentInstallStatuses,
                agentInstallError: agentInstallError
            )
        )
    }

    private var actions: SettingsActions {
        SettingsActions(
            save: save,
            cancel: { dismiss() },
            signOut: { viewModel.signOut(); dismiss() },
            signIn: { viewModel.signIn(); dismiss() },
            switchToOAuth: { viewModel.signOut(); viewModel.signIn(); dismiss() },
            clearPATError: { viewModel.clearPATError() },
            checkForUpdates: { updateManager.checkForUpdates(userInitiated: true) },
            resetOnboarding: { onboardingManager.reset(); dismiss() },
            clearCaches: { viewModel.clearCaches(); dismiss() },
            resetJiraTest: resetJiraConnectionTest,
            sendSlackTest: sendSlackTestMessage,
            switchToPAT: { token in viewModel.signOut(); viewModel.signInWithPAT(token) },
            setLaunchAtLogin: { enabled in
                do {
                    if enabled {
                        try SMAppService.mainApp.register()
                    } else {
                        try SMAppService.mainApp.unregister()
                    }
                    launchAtLogin = enabled
                } catch {
                    launchAtLogin = SMAppService.mainApp.status == .enabled
                }
            },
            openJiraSetup: openJiraSetupGuide,
            testJira: testStoredJiraConnection,
            verifySlack: verifySlackConnection,
            browser: BrowserIntegrationView.actions(
                controller: extensionPlatformController,
                installForAllAgents: {
                    do {
                        agentInstallStatuses = try BrowserIntegrationView.installAgents()
                        agentInstallError = nil
                    } catch {
                        agentInstallStatuses = BrowserIntegrationView.loadAgentStatuses()
                        agentInstallError = error.localizedDescription
                    }
                }
            )
        )
    }

    private var currentVersionDescription: String {
        let version = updateManager.currentVersionString.trimmingCharacters(in: .whitespacesAndNewlines)
        let build = updateManager.currentBuildString.trimmingCharacters(in: .whitespacesAndNewlines)
        let versionPrefix = version.hasPrefix("v") ? version : "v\(version)"

        if build.isEmpty {
            return "\(versionPrefix) [\(GitVersion.displayString)]"
        }

        return "\(versionPrefix) (\(build)) [\(GitVersion.displayString)]"
    }

    private var updateCheckButtonTitle: LocalizedStringKey {
        switch updateManager.state {
        case .checking:
            return "Checking…"
        case .refreshingHomebrew:
            return "Checking Homebrew…"
        case .downloading:
            return "Downloading…"
        case .readyToInstall:
            return "Ready to Install"
        case .installing:
            return "Installing…"
        case .idle, .upToDate, .available, .homebrewAvailable, .unsupportedInstallLocation, .error:
            return "Check for Updates…"
        }
    }
    private func testStoredJiraConnection(_ serverURL: String) {
        guard let normalizedJiraServerURL = JiraAPIClient.normalizedServerURL(serverURL) else { return }
        let email = viewModel.configuration.jiraEmail
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let apiToken = Keychain.loadJiraAPIToken()
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !email.isEmpty, !apiToken.isEmpty else { return }

        jiraConnectionTestTask?.cancel()
        jiraConnectionTestState = .testing
        jiraConnectionTestTask = Task {
            do {
                let result = try await JiraAPIClient().testConnection(
                    serverURL: normalizedJiraServerURL,
                    email: email,
                    apiToken: apiToken
                )
                guard !Task.isCancelled else { return }
                jiraConnectionTestState = .success(
                    result.displayName ?? result.emailAddress
                )
            } catch {
                guard !Task.isCancelled else { return }
                jiraConnectionTestState = .failure(error.localizedDescription)
            }
            jiraConnectionTestTask = nil
        }
    }

    private func resetJiraConnectionTest() {
        jiraConnectionTestTask?.cancel()
        jiraConnectionTestTask = nil
        jiraConnectionTestState = .idle
    }

    private func openJiraSetupGuide(_ serverURL: String) {
        guard let normalizedJiraServerURL = JiraAPIClient.normalizedServerURL(serverURL),
              JiraAPIClient.isSupportedCloudServerURL(normalizedJiraServerURL)
        else { return }
        draft.jiraServerURL = normalizedJiraServerURL
        presentationCoordinator?.present(
            .jiraSetup(
                JiraSetupContext(
                    source: .settings,
                    initialServerURL: normalizedJiraServerURL
                )
            )
        )
    }


    private var isUpdateCheckInProgress: Bool {
        if case .checking = updateManager.state {
            return true
        }

        return false
    }

    private var isUpdateBusy: Bool {
        switch updateManager.state {
        case .checking, .refreshingHomebrew, .downloading, .readyToInstall, .installing:
            return true
        case .idle, .upToDate, .available, .homebrewAvailable, .unsupportedInstallLocation, .error:
            return false
        }
    }

    private func loadCurrentSettings() {
        let config = viewModel.configuration
        draft.refreshInterval = config.refreshInterval
        draft.refreshOnOpen = config.refreshOnOpen
        draft.repositories = config.repositories.joined(separator: ", ")
        draft.showDrafts = config.showDrafts
        draft.minimumApprovalsForReadyToMerge = config.minimumApprovalsForReadyToMerge
        draft.notificationsEnabled = config.notificationsEnabled
        draft.ciStatusExcludeFilter = config.ciStatusExcludeFilter
        draft.pausePollingInLowPowerMode = config.pausePollingInLowPowerMode
        draft.pausePollingOnExpensiveNetwork = config.pausePollingOnExpensiveNetwork
        draft.showMyReviewStatus = config.showMyReviewStatus
        draft.automaticallyCheckForUpdates = config.automaticallyCheckForUpdates
        draft.openAtCmuxFirst = config.openAtCmuxFirst
        draft.graphQLEndpoint = config.graphQLEndpoint
        draft.httpProxyURL = config.httpProxyURL
        draft.httpProxyUsername = config.httpProxyUsername
        draft.httpProxyPassword = Keychain.loadProxyPassword()
        draft.jiraServerURL = config.jiraServerURL
        draft.monitorEnabled = config.monitorEnabled
        draft.notificationTargets = Set(config.digestChannels.filter { $0 == .macOS })
        draft.notificationEventKinds = config.notificationEventKindFilter
        draft.notificationRepositories = config.notificationRepositories.joined(separator: ", ")
        draft.slackBotToken = Keychain.loadSlackBotToken()
        draft.slackUserID = config.slackUserID
        draft.slackEnabled = config.slackEnabled
        draft.slackMessageTemplate = config.slackMessageTemplate
        draft.commentShortcuts = config.commentShortcuts
        slackState = config.isSlackDeliveryConfigured
            ? .connected(config.slackWorkspaceName)
            : .idle
    }
    private func verifySlackConnection(_ botToken: String, _ slackUserID: String) {
        let token = botToken.trimmingCharacters(in: .whitespacesAndNewlines)
        let userID = slackUserID.trimmingCharacters(in: .whitespacesAndNewlines)
        slackTask?.cancel()
        slackState = .verifying
        slackTask = Task { @MainActor in
            let client = SlackNotificationClient(
                proxy: GitHubAPIClient.resolvedProxyConfig(
                    urlString: viewModel.configuration.httpProxyURL,
                    username: viewModel.configuration.httpProxyUsername,
                    password: Keychain.loadProxyPassword()
                )
            )
            do {
                let connection = try await client.verifyAndConnect(token: token, userID: userID)
                guard !Task.isCancelled else { return }
                Keychain.saveSlackBotToken(token)
                var config = viewModel.configuration
                config.slackEnabled = true
                config.slackWorkspaceID = connection.workspaceID
                config.slackWorkspaceName = connection.workspaceName
                config.slackUserID = connection.userID
                config.slackDMChannelID = connection.channelID
                viewModel.configuration = config
                slackState = .connected(connection.workspaceName)
            } catch {
                guard !Task.isCancelled else { return }
                let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                switch SlackVerificationFailurePolicy.policy(for: error) {
                case .clearStoredConnection:
                    Keychain.deleteSlackBotToken()
                    var config = viewModel.configuration
                    config.slackEnabled = false
                    config.slackWorkspaceID = ""
                    config.slackWorkspaceName = ""
                    config.slackDMChannelID = ""
                    viewModel.configuration = config
                case .keepExistingConnection:
                    break
                }
                slackState = .failure(message)
            }
        }
    }

    private func sendSlackTestMessage() {
        let token = Keychain.loadSlackBotToken()
        let configuration = viewModel.configuration
        guard configuration.isSlackDeliveryConfigured, !token.isEmpty else {
            slackState = .failure(String(localized: "Connect Slack before sending a test message."))
            return
        }
        slackTask?.cancel()
        slackState = .verifying
        slackTask = Task { @MainActor in
            let client = SlackNotificationClient(
                proxy: GitHubAPIClient.resolvedProxyConfig(
                    urlString: configuration.httpProxyURL,
                    username: configuration.httpProxyUsername,
                    password: Keychain.loadProxyPassword()
                )
            )
            let connection = SlackConnection(
                workspaceID: configuration.slackWorkspaceID,
                workspaceName: configuration.slackWorkspaceName,
                botUserID: "",
                botName: "",
                channelID: configuration.slackDMChannelID,
                channelName: nil,
                userID: configuration.slackUserID
            )
            do {
                _ = try await client.sendTestMessage(token: token, connection: connection)
                guard !Task.isCancelled else { return }
                slackState = .connected(configuration.slackWorkspaceName)
            } catch {
                guard !Task.isCancelled else { return }
                slackState = .failure((error as? LocalizedError)?.errorDescription ?? error.localizedDescription)
            }
        }
    }
    private func save(_ draft: SettingsDraft) {
        let repos = draft.repositories
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }

        let trimmedProxyURL = draft.httpProxyURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedProxyUsername = draft.httpProxyUsername.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedJiraServerURL = draft.jiraServerURL.trimmingCharacters(in: .whitespacesAndNewlines)

        // Build config carrying current (pre-save) Jira fields; updateJiraCredentials
        // overwrites them atomically below so cache invalidation + refresh fire once.
        let existingJira = viewModel.configuration
        let config = Configuration(
            refreshInterval: draft.refreshInterval,
            repositories: repos,
            showDrafts: draft.showDrafts,
            minimumApprovalsForReadyToMerge: draft.minimumApprovalsForReadyToMerge,
            notificationsEnabled: draft.notificationsEnabled,
            refreshOnOpen: draft.refreshOnOpen,
            ciStatusExcludeFilter: draft.ciStatusExcludeFilter,
            pausePollingInLowPowerMode: draft.pausePollingInLowPowerMode,
            pausePollingOnExpensiveNetwork: draft.pausePollingOnExpensiveNetwork,
            showMyReviewStatus: draft.showMyReviewStatus,
            automaticallyCheckForUpdates: draft.automaticallyCheckForUpdates,
            openAtCmuxFirst: draft.openAtCmuxFirst,
            graphQLEndpoint: draft.graphQLEndpoint.trimmingCharacters(in: .whitespacesAndNewlines),
            httpProxyURL: trimmedProxyURL,
            httpProxyUsername: trimmedProxyUsername,
            jiraServerURL: existingJira.jiraServerURL,
            jiraEmail: existingJira.jiraEmail,
            jiraRefreshInterval: existingJira.jiraRefreshInterval,
            monitorEnabled: draft.monitorEnabled,
            notificationTargets: draft.notificationTargets.map(\.rawValue).sorted(),
            notificationEventKinds: draft.notificationEventKinds.isEmpty
                ? [Configuration.noNotificationEventKinds]
                : draft.notificationEventKinds.map(\.rawValue).sorted(),
            notificationRepositories: draft.notificationRepositories
                .split(separator: ",")
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty },
            slackEnabled: draft.slackEnabled,
            slackWorkspaceName: existingJira.slackWorkspaceName,
            slackWorkspaceID: existingJira.slackWorkspaceID,
            slackUserID: existingJira.slackUserID,
            slackDMChannelID: existingJira.slackDMChannelID,
            slackMessageTemplate: draft.slackMessageTemplate,
            commentShortcuts: draft.commentShortcuts
        )

        if trimmedProxyURL.isEmpty {
            Keychain.deleteProxyPassword()
        } else {
            Keychain.saveProxyPassword(draft.httpProxyPassword)
        }
        viewModel.configuration = config
        viewModel.updateJiraCredentials(
            serverURL: trimmedJiraServerURL,
            email: existingJira.jiraEmail,
            apiToken: Keychain.loadJiraAPIToken(),
            refreshInterval: existingJira.jiraRefreshInterval
        )
        dismiss()
    }
}

struct SettingsContent: View {
    /// Reaches the Saved Views page so a successful save can re-read what the app draws.
    var onSavedViewsChanged: (() -> Void)? = nil
    /// Uses AppDelegate's shared profile activation path, including the new-profile refresh round.
    var activateProfile: ((String) -> ProfileSwitch.Receipt?)? = nil
    var activateDeletedProfile: ((ProfilesDocument) -> Void)? = nil
    @Binding var draft: SettingsDraft
    var status: SettingsStatus
    @ObservedObject var navigation: SettingsNavigation
    var actions: SettingsActions
    var raftExternalAgentIntegration: RaftExternalAgentIntegration? = nil
    /// Injected by the app so the Views page reuses its own read-only evaluation for previews.
    var savedViewsPreview: SettingsViewsModel.PreviewProvider? = nil
    /// Injected by the app so a typed milestone number resolves to its title without the page
    /// reaching GitHub itself.
    var milestoneResolver: SettingsViewsModel.MilestoneResolver? = nil
    /// Injected by the app so the Team page's fields offer what the app has already seen.
    var inputCandidates: (() -> InputCandidateSource)? = nil
    /// Injected by the app so the milestone field can offer titles it has already collected.
    var milestoneSuggestions: SettingsViewsModel.MilestoneSuggestionProvider? = nil
    /// Injected by the app so the Organization field can offer organizations already seen.
    var milestoneOrganizations: SettingsViewsModel.OrganizationSuggestionProvider? = nil
    /// Injected by the app so the Repository field narrows to one organization's repositories.
    var milestoneRepositories: SettingsViewsModel.RepositorySuggestionProvider? = nil
    /// Injected by the app so the Organization and Milestone fields can refresh the account's real
    /// directories. Nil leaves both fields on their local lists.
    var directory: InputDirectory? = nil
    /// Injected by the app so the Team page can ask for a roster without reaching GitHub itself.
    var teamRosterRefresher: TeamRosterRefresher? = nil
    /// Handed the document a profile write just committed, so the panel's accent bar and the status
    /// menu show the bytes the store wrote rather than a second read.
    var adoptCommittedProfiles: ((ProfilesDocument) -> Void)? = nil
    @State private var showPATSwitchSheet = false
    @StateObject private var viewsLeave = SettingsViewsLeaveGuard()
    @State private var showLeaveConfirmation = false
    @State private var viewsModel: SettingsViewsModel?
    /// The active profile's roster. Read on open and again whenever its page is selected, since the
    /// roster can change underneath the window.
    @StateObject private var teamMembers = SettingsTeamMembersModel()
    /// The Profiles page. Its list is re-read whenever the page is selected, so a profile created by
    /// the CLI or another window shows up without reopening Settings.
    @StateObject private var profileSettings = ProfileSettingsModel()
    @StateObject private var profilesWorkspace = ProfilesSettingsWorkspaceModel()
    @State private var profileSection: ProfileSettingsSection = .basicAndTeam
    @State private var pendingProfileRouteConfirmation: ProfileSettingsRouteRequest?
    @State private var profileRouteDraftOwner: ProfileSettingsRouteGuard.DraftOwner?
    @State private var showProfileRouteConfirmation = false
    @State private var profileRouteNotice: String?
    @State private var showProfileRouteNotice = false
    @State private var showClearCacheConfirmation = false
    @State private var showAllEventCategories = false
    @State private var agentPromptCopied = false
    @State private var agentPromptFeedbackTask: Task<Void, Never>?

    private let refreshIntervalOptions: [(LocalizedStringKey, Double)] = [
        ("1 minute", 60),
        ("2 minutes", 120),
        ("5 minutes", 300),
        ("10 minutes", 600),
        ("15 minutes", 900),
        ("30 minutes", 1800)
    ]

    private var sidebarSelection: Binding<SettingsTab?> {
        Binding(
            get: { navigation.tab },
            set: { newTab in
                guard let tab = newTab else { return }
                // A dirty Views draft survives a tab switch only by accident today, so ask first.
                if viewsLeave.requestLeave(to: .tab(tab)) {
                    showLeaveConfirmation = true
                } else {
                    navigation.tab = tab
                    // Entering the Team page refreshes it without throwing away edits in progress:
                    // the page itself decides between "read it again" and "keep what is typed".
                    if tab == .team { teamMembers.revisit() }
                }
            }
        )
    }

    var body: some View {
        HStack(spacing: 0) {
            List(selection: sidebarSelection) {
                Section {
                    ForEach([SettingsTab.profiles]) { tab in
                        Label(tab.title, systemImage: tab.symbol)
                            .tag(tab)
                            .accessibilityIdentifier("settings-page-\(tab.rawValue)")
                    }
                }
                Section("Global") {
                    ForEach(SettingsTab.globalCases) { tab in
                        Label(tab.title, systemImage: tab.symbol)
                            .tag(tab)
                            .accessibilityIdentifier("settings-page-\(tab.rawValue)")
                    }
                }
            }
            .listStyle(.sidebar)
            .frame(width: SettingsWindowMetrics.sidebarWidth)
            .overlay(alignment: .trailing) {
                Divider()
            }
            .accessibilityIdentifier("settings-sidebar")

            VStack(spacing: 0) {
                // Profiles carries its own single-line context bar at the top of the right pane;
                // the other five pages keep the large page title.
                if navigation.tab != .profiles {
                    Text(navigation.tab.title)
                        .font(.title2)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding()
                }

                settingsForm
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                Divider()

                HStack(spacing: 12) {
                    Spacer(minLength: 8)
                    if settingsHasUnsavedChanges {
                        Label("Unsaved changes", systemImage: "exclamationmark.circle.fill")
                            .font(.callout)
                            .foregroundStyle(.orange)
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                            .accessibilityIdentifier("settings-window-unsaved")
                    }
                    Button("Cancel", role: .cancel) {
                        if viewsLeave.requestLeave(to: .close) {
                            showLeaveConfirmation = true
                        } else {
                            navigation.discardViews()
                            profilesWorkspace.discard()
                            viewsModel?.reload()
                            actions.cancel()
                        }
                    }
                        .keyboardShortcut(.cancelAction)
                        .fixedSize()
                        .accessibilityIdentifier("settings-window-cancel")
                    Button("Save") {
                        guard saveAllProfileSettingsWork() else { return }
                        actions.save(draft)
                    }
                        .keyboardShortcut(.defaultAction)
                        .buttonStyle(.borderedProminent)
                        .disabled(showPATSwitchSheet || profileSettings.form != nil)
                        .fixedSize()
                        .accessibilityIdentifier("settings-window-save")
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
                .frame(maxWidth: .infinity)
            }
            .frame(
                minWidth: SettingsWindowMetrics.width - SettingsWindowMetrics.sidebarWidth,
                maxWidth: .infinity,
                maxHeight: .infinity
            )
        }
        .frame(minWidth: SettingsWindowMetrics.width, minHeight: SettingsWindowMetrics.height)
        .onChange(of: navigation.tab) { tab in
            // The sidebar, the leave-confirmation and `Manage Profiles…` all arrive here by setting
            // `navigation.tab`, so one place handles entering and leaving for every entry point:
            // entering loads the list (or keeps the form already being filled), leaving drops it.
            if tab == .profiles {
                enterProfilesTab()
            } else {
                profileSettings.leavePage()
            }
            // A `ghpr://view/import` prefill opens only after entering the tab has finished: the
            // entry's own reload must not wipe the editor it just opened.
            handlePendingViewImport()
        }
        .onChange(of: navigation.pendingRecommendedViewsApply) { _ in
            RecommendedViewsApplyHandler.handle(navigation, model: viewsModel)
        }
        .onChange(of: navigation.pendingViewImport) { _ in
            handlePendingViewImport()
        }
        .onChange(of: navigation.pendingProfileSettingsRoute) { _ in
            handlePendingProfileSettingsRoute()
        }
        .onAppear {
            if navigation.tab == .profiles {
                profileSettings.show()
                profilesWorkspace.show()
            }
            let model = makeViewsModel(profileID: profilesWorkspace.selectedProfileID)
            // The Team page reads and writes the same profiles file, so its fetch entry point is
            // handed over here rather than found by the page itself.
            teamMembers.refresher = teamRosterRefresher
            profilesWorkspace.rosterRefresher = teamRosterRefresher
            profilesWorkspace.onRosterCommitted = onSavedViewsChanged
            profilesWorkspace.onProfileCommitted = onSavedViewsChanged
            profilesWorkspace.profileActivator = activateProfile
            profilesWorkspace.activateDeletedProfile = activateDeletedProfile
            // Its Organization and Team fields read the same account directories the milestone
            // editor does — one session cache, not a second one per page.
            teamMembers.directory = directory
            teamMembers.restoreDirectoryCache()
            // Same reasoning for its text fields: one read of local state per window, not a
            // request per keystroke.
            teamMembers.candidateSource = inputCandidates?() ?? InputCandidateSource()
            navigation.hasUnsavedProfileWork = {
                profileSettings.form != nil
                    || profileSettings.hasUnsavedWork
                    || (profileSettings.form == nil && profilesWorkspace.hasUnsavedWork)
            }
            navigation.saveProfileWork = {
                if profileSettings.form != nil {
                    guard let profileID = profileSettings.saveForm() else { return false }
                    profilesWorkspace.reload(selecting: profileID)
                    selectWorkspaceProfile(profileID)
                    return true
                }
                return saveAllProfileSettingsWork()
            }
            navigation.discardProfileWork = {
                profileSettings.cancelForm()
                profilesWorkspace.discard()
                viewsModel?.reload()
            }
            // The Profiles page writes the same file; the app is told so its accent bar and status
            // menu follow a create, edit or import without waiting for a restart.
            profileSettings.adoptCommittedProfiles = adoptCommittedProfiles
            profilesWorkspace.adoptCommittedProfiles = adoptCommittedProfiles
            installViewsModel(model)
            navigation.reloadAfterExternalProfileWrite = {
                profileSettings.show()
                profilesWorkspace.reload()
                teamMembers.reload()
                if viewsModel?.editingProfileID == profilesWorkspace.selectedProfileID {
                    viewsModel?.reload()
                } else {
                    installViewsModel(makeViewsModel(replacingStored: true))
                }
            }
            RecommendedViewsApplyHandler.handle(navigation, model: viewsModel)
            let tabBeforeRoute = navigation.tab
            handlePendingProfileSettingsRoute()
            if navigation.tab == tabBeforeRoute {
                handlePendingViewImport()
            }
        }
        .sheet(isPresented: $showPATSwitchSheet) { patSwitchSheet }
        .confirmationDialog(
            "Settings has unsaved changes.",
            isPresented: $showLeaveConfirmation,
            titleVisibility: .visible
        ) {
            Button("Save") { finishLeaving(.save) }
            Button("Discard Changes", role: .destructive) { finishLeaving(.discard) }
            Button("Cancel", role: .cancel) { _ = viewsLeave.answer(.cancel) }
        } message: {
            Text("Save or discard the current changes before leaving.")
        }
        .confirmationDialog(
            "Settings has unsaved changes.",
            isPresented: $showProfileRouteConfirmation,
            titleVisibility: .visible
        ) {
            Button("Save") { answerProfileSettingsRoute(.save) }
            Button("Discard Changes", role: .destructive) { answerProfileSettingsRoute(.discard) }
            Button("Cancel", role: .cancel) { answerProfileSettingsRoute(.cancel) }
        } message: {
            Text("Save or discard the current changes before opening the requested profile section.")
        }
        .alert("Profile settings could not be opened.", isPresented: $showProfileRouteNotice) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(profileRouteNotice ?? "")
        }
        .environment(\.openURL, OpenURLAction { url in
            actions.browser.openURL(url)
            return .handled
        })
    }

    private func makeViewsModel(
        replacingStored: Bool = false,
        profileID: String? = nil
    ) -> SettingsViewsModel {
        navigation.viewsModel(
            previewProvider: savedViewsPreview,
            milestoneResolver: milestoneResolver,
            milestoneSuggestions: milestoneSuggestions,
            milestoneOrganizations: milestoneOrganizations,
            milestoneRepositories: milestoneRepositories,
            directory: directory,
            profileID: profileID ?? profilesWorkspace.selectedProfileID,
            onSaved: onSavedViewsChanged,
            replacingStored: replacingStored
        )
    }

    /// Entering the Profiles tab: show both pages, bring the Views model in line with the selected
    /// profile, and re-read a clean model. Every entry point that changes `navigation.tab` reaches
    /// this before a pending `ghpr://view/import` prefill is applied.
    private func enterProfilesTab() {
        profileSettings.show()
        let hadWorkspaceDraft = profilesWorkspace.hasUnsavedWork
        profilesWorkspace.show()
        if viewsModel?.editingProfileID != profilesWorkspace.selectedProfileID {
            if let selectedProfileID = profilesWorkspace.selectedProfileID {
                selectWorkspaceProfile(selectedProfileID)
            }
        } else if !hadWorkspaceDraft {
            viewsModel?.reload()
        }
    }

    private func installViewsModel(_ model: SettingsViewsModel) {
        viewsModel = model
        viewsLeave.isDirty = { navigation.hasUnsavedWindowWork }
        navigation.hasUnsavedWorkspaceWork = {
            profilesWorkspace.hasUnsavedWork || model.hasUnsavedWork || teamMembers.hasChanges
        }
        navigation.saveWorkspaceWork = {
            if profilesWorkspace.hasUnsavedWork || model.hasUnsavedWork {
                guard !teamMembers.hasChanges, saveProfileWorkspaceDraft() else { return .profiles }
                return nil
            }
            return SettingsWindowSave(views: model, team: teamMembers).run()
        }
        navigation.discardWorkspaceWork = {
            profilesWorkspace.discard()
            model.discardEverything()
            teamMembers.discard()
        }
        // The two pages write one file. Each hands the other the pair it wrote, so a save made
        // here never makes the other page's draft look stale — and a revision neither page saw
        // still does. Reinstall when a profile switch replaces the Views draft owner.
        SettingsWindowSave.installReceipts(views: model, team: teamMembers, profiles: profileSettings)
        SettingsWindowSave.installRosterRefresh(team: teamMembers, onSavedViewsChanged: onSavedViewsChanged)
        let viewsURL = model.profilesFileURL
        let teamURL = teamMembers.profilesFileURL
        let profilesURL = profilesWorkspace.profilesFileURL
        profilesWorkspace.onOwnWrite = { [weak model, weak teamMembers, weak profileSettings] before, written in
            if SettingsViewsModel.sameProfilesFile(profilesURL, teamURL) {
                teamMembers?.adoptOwnWrite(from: before, to: written)
            }
            if SettingsViewsModel.sameProfilesFile(profilesURL, viewsURL) {
                model?.adoptOwnWrite(from: before, to: written)
            }
            if SettingsViewsModel.sameProfilesFile(profilesURL, profileSettings?.profilesFileURL) {
                profileSettings?.adoptOwnWrite(from: before, to: written)
            }
        }
    }

    private func saveProfileWorkspaceDraft() -> Bool {
        guard let viewsModel else { return profilesWorkspace.save() }
        if viewsModel.editingProfileID == profilesWorkspace.selectedProfileID {
            viewsModel.commitEditing()
            guard viewsModel.editor == nil else { return false }
            profilesWorkspace.updateDraft { $0.views = viewsModel.draft }
        }
        guard !teamMembers.hasChanges else { return false }
        guard profilesWorkspace.save() else { return false }
        viewsModel.reload()
        return true
    }

    private func saveAllProfileSettingsWork() -> Bool {
        if profileSettings.form != nil {
            guard let profileID = profileSettings.saveForm() else { return false }
            profilesWorkspace.reload(selecting: profileID)
            selectWorkspaceProfile(profileID)
            return true
        }
        let profileDraftIsDirty = profilesWorkspace.hasUnsavedWork || viewsModel?.hasUnsavedWork == true
        if profileDraftIsDirty {
            guard !teamMembers.hasChanges else {
                showProfileSettingsRouteNotice(
                    "The Profiles workspace and older Team page have separate drafts. Save or discard them separately."
                )
                return false
            }
            guard saveProfileWorkspaceDraft() else { return false }
        }
        guard let refused = SettingsWindowSave(
            views: profileDraftIsDirty ? nil : viewsModel,
            team: teamMembers
        ).run() else { return true }
        navigation.tab = refused
        return false
    }

    private func selectWorkspaceProfile(_ profileID: String) {
        let model = makeViewsModel(replacingStored: true, profileID: profileID)
        installViewsModel(model)
    }

    private func handlePendingProfileSettingsRoute(using draftModel: SettingsViewsModel? = nil) {
        guard let request = navigation.pendingProfileSettingsRoute else { return }
        let route = request.route
        let target = ProfileSettingsRouteGuard.target(
            of: route,
            profileExists: navigation.profileExists
        )
        switch target {
        case .targetUnavailable:
            cancelProfileSettingsRoute(request, notice: ProfileSettingsRouting.unavailableMessage(for: route))
            return
        case .profile(let profileID):
            guard navigation.activeProfileID() == profileID else {
                cancelProfileSettingsRoute(
                    request,
                    notice: "The active profile changed before Settings opened. Nothing was changed; try again."
                )
                return
            }
        case .manageProfilesWithoutTarget:
            break
        }
        guard (draftModel ?? self.viewsModel) != nil else { return }
        let decision = ProfileSettingsRouteGuard.decision(
            profileFormIsDirty: profileSettings.form != nil,
            viewsAreDirty: profilesWorkspace.hasUnsavedWork
                || (draftModel ?? viewsModel)?.hasUnsavedWork == true,
            teamIsDirty: teamMembers.hasChanges
        )
        if (profilesWorkspace.hasUnsavedWork || (draftModel ?? viewsModel)?.hasUnsavedWork == true)
            && teamMembers.hasChanges {
            cancelProfileSettingsRoute(
                request,
                notice: "The Profiles workspace and older Team page have separate drafts. Save or discard them before trying this shortcut again."
            )
            return
        }
        switch decision {
        case .multipleDrafts:
            cancelProfileSettingsRoute(
                request,
                notice: "The profile form and Profiles workspace have separate drafts. Save or discard them before trying this shortcut again."
            )
        case .confirm(let owner):
            pendingProfileRouteConfirmation = request
            profileRouteDraftOwner = owner
            showProfileRouteConfirmation = true
        case .proceed:
            finishProfileSettingsRoute(request)
        }
    }

    private func answerProfileSettingsRoute(_ answer: SettingsViewsLeaveGuard.Answer) {
        guard let request = pendingProfileRouteConfirmation,
              navigation.pendingProfileSettingsRoute == request,
              let owner = profileRouteDraftOwner else { return }
        pendingProfileRouteConfirmation = nil
        profileRouteDraftOwner = nil

        switch navigation.answerProfileSettingsRoute(request, owner: owner, answer: answer) {
        case .proceed:
            finishProfileSettingsRoute(request)
        case .profileUnavailable:
            navigation.cancelPendingViewImport()
            showProfileSettingsRouteNotice(ProfileSettingsRouting.unavailableMessage(for: request.route))
        case .activeProfileChanged:
            navigation.cancelPendingViewImport()
            showProfileSettingsRouteNotice(
                "The requested profile is no longer active. The current draft was left unchanged."
            )
        case .saveFailed(let refused):
            navigation.cancelPendingViewImport()
            if let refused { navigation.tab = refused }
        case .cancelled, .superseded:
            // The navigation layer already dropped the view import paired with the cancelled
            // route. A superseded attempt leaves a newer route's own import untouched.
            return
        }
    }

    private func finishProfileSettingsRoute(_ request: ProfileSettingsRouteRequest) {
        guard navigation.pendingProfileSettingsRoute == request else { return }
        let route = request.route
        switch ProfileSettingsRouteGuard.target(
            of: route,
            profileExists: navigation.profileExists
        ) {
        case .targetUnavailable:
            cancelProfileSettingsRoute(request, notice: ProfileSettingsRouting.unavailableMessage(for: route))
            return
        case .manageProfilesWithoutTarget:
            navigation.consumeProfileSettingsRoute(request)
            profileSettings.show()
            profileSection = route.workspaceSection
            navigation.tab = route.settingsTab
            return
        case .profile(let profileID):
            landProfileSettingsRoute(request, profileID: profileID)
        }
    }

    private func landProfileSettingsRoute(
        _ request: ProfileSettingsRouteRequest,
        profileID: String
    ) {
        let route = request.route
        guard navigation.profileExists(profileID),
              navigation.activeProfileID() == profileID else {
            cancelProfileSettingsRoute(
                request,
                notice: ProfileSettingsRouting.unavailableMessage(for: route)
            )
            return
        }
        if profilesWorkspace.selectedProfileID != profileID {
            guard profilesWorkspace.selectProfile(profileID) else {
                cancelProfileSettingsRoute(request, notice: ProfileSettingsRouting.unavailableMessage(for: route))
                return
            }
            selectWorkspaceProfile(profileID)
        } else if viewsModel?.editingProfileID != profileID {
            selectWorkspaceProfile(profileID)
        }
        guard let targetViewsModel = viewsModel,
              targetViewsModel.editingProfileID == profileID else {
            cancelProfileSettingsRoute(
                request,
                notice: "The requested profile's draft is unavailable. Nothing was changed; try again."
            )
            return
        }

        if route.intent == .applyRecommendedViews {
            guard let preset = route.recommendedPreset,
                  targetViewsModel.applyRecommendedViews(preset: preset) else {
                cancelProfileSettingsRoute(
                    request,
                    notice: "Recommended views could not be applied to the requested profile."
                )
                return
            }
            profilesWorkspace.updateDraft { $0.views = targetViewsModel.draft }
        }

        profileSection = route.workspaceSection
        navigation.consumeProfileSettingsRoute(request)
        profileSettings.show()
        let tabChanges = navigation.tab != route.settingsTab
        navigation.tab = route.settingsTab
        // When the tab changes, the tab-entry handler enters Profiles (which may reload the Views
        // model) and only then calls `handlePendingViewImport()`; prefilling here would be wiped.
        if !tabChanges {
            handlePendingViewImport()
        }
    }

    private func cancelProfileSettingsRoute(
        _ request: ProfileSettingsRouteRequest,
        notice: String
    ) {
        navigation.cancelProfileSettingsRoute(request)
        navigation.cancelPendingViewImport()
        pendingProfileRouteConfirmation = nil
        profileRouteDraftOwner = nil
        showProfileSettingsRouteNotice(notice)
    }

    /// Applies a `ghpr://view/import` request once the Profiles route (profile selection and the
    /// Views section) has landed. While a route is still waiting on the person, the request waits
    /// with it instead of landing on the wrong profile's draft.
    private func handlePendingViewImport() {
        guard navigation.tab == .profiles,
              navigation.pendingViewImport != nil,
              navigation.pendingProfileSettingsRoute == nil else { return }
        SavedViewsImportHandler.handle(navigation, model: viewsModel, tab: navigation.tab)
    }

    private func showProfileSettingsRouteNotice(_ notice: String) {
        profileRouteNotice = notice
        showProfileRouteNotice = true
    }

    /// Acts on the user's answer: write or drop the draft, then go where they wanted to go. A save
    /// that fails leaves the page open and the draft intact, which is the whole point of asking.
    private func finishLeaving(_ answer: SettingsViewsLeaveGuard.Answer) {
        let destination = viewsLeave.answer(answer)
        guard let destination else { return }

        let workspaceIsDirty = profilesWorkspace.hasUnsavedWork || viewsModel?.hasUnsavedWork == true
        let decision = ProfileSettingsRouteGuard.decision(
            profileFormIsDirty: profileSettings.form != nil,
            viewsAreDirty: workspaceIsDirty,
            teamIsDirty: teamMembers.hasChanges
        )
        if (profileSettings.form != nil && (workspaceIsDirty || teamMembers.hasChanges))
            || (workspaceIsDirty && teamMembers.hasChanges) {
            showProfileSettingsRouteNotice(
                "These Settings drafts cannot be committed as one change. Save or discard them separately, then try again."
            )
            return
        }
        switch answer {
        case .save:
            switch decision {
            case .proceed:
                break
            case .confirm(let owner):
                if !saveLegacyDraft(owner) {
                    if owner == .workspacePages { navigation.tab = .profiles }
                    return
                }
            case .multipleDrafts:
                showProfileSettingsRouteNotice(
                    "These older Settings pages cannot save all of these drafts together. Save or discard each page, then try again."
                )
                return
            }
        case .discard:
            switch decision {
            case .proceed:
                break
            case .confirm(let owner):
                discardLegacyDraft(owner)
            case .multipleDrafts:
                showProfileSettingsRouteNotice(
                    "These older Settings pages cannot discard all of these drafts together. Discard each page, then try again."
                )
                return
            }
        case .cancel:
            return
        }
        switch destination {
        case .tab(let tab):
            navigation.tab = tab
            // Same entry as the sidebar: leaving the Views page lands on Team the same way a click
            // does, so it gets the same treatment rather than a stale roster.
            if tab == .team { teamMembers.revisit() }
        case .close: actions.cancel()
        }
    }

    private func saveLegacyDraft(_ owner: ProfileSettingsRouteGuard.DraftOwner) -> Bool {
        switch owner {
        case .profileForm:
            return navigation.saveProfileWork()
        case .workspacePages:
            return navigation.saveWorkspaceWork() == nil
        }
    }

    private func discardLegacyDraft(_ owner: ProfileSettingsRouteGuard.DraftOwner) {
        switch owner {
        case .profileForm:
            navigation.discardProfileWork()
        case .workspacePages:
            navigation.discardWorkspaceWork()
        }
    }

    private var settingsHasUnsavedChanges: Bool {
        guard navigation.tab == .profiles else { return navigation.hasUnsavedWindowWork }
        return profileSettings.form != nil
            || profileSettings.hasUnsavedWork
            || profilesWorkspace.hasUnsavedWork
            || viewsModel?.hasUnsavedWork == true
            || teamMembers.hasChanges
    }

    private func copyAgentPrompt() {
        let context = profilesWorkspace.committedAgentPromptContext
        let cli = ProfileAgentCLILocator.resolve()
        let prompt = ProfileAgentPrompt.make(
            profiles: context.profiles,
            activeProfileID: context.activeProfileID,
            cli: cli
        )
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        guard pasteboard.setString(prompt, forType: .string) else { return }
        agentPromptCopied = true
        agentPromptFeedbackTask?.cancel()
        agentPromptFeedbackTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard !Task.isCancelled else { return }
            agentPromptCopied = false
        }
    }

    @ViewBuilder
    private var settingsForm: some View {
        if navigation.tab == .profiles {
            if let viewsModel {
                ProfilesSettingsWorkspace(
                    model: profilesWorkspace,
                    packageModel: profileSettings,
                    viewsModel: viewsModel,
                    section: $profileSection,
                    inputCandidates: inputCandidates?() ?? InputCandidateSource(),
                    directory: directory,
                    onProfileSelected: selectWorkspaceProfile,
                    promptCopied: agentPromptCopied,
                    onCopyAgentPrompt: copyAgentPrompt
                )
            } else {
                ProgressView()
            }
        } else {
            Form {
                switch navigation.tab {
                case .general:
                    generalSettings
                case .pullRequests:
                    pullRequestSettings
                case .views:
                    if let viewsModel {
                        SettingsViewsSection(model: viewsModel)
                    }
                case .team:
                    TeamMembersSettingsPage(model: teamMembers)
                case .profiles:
                    EmptyView()
                case .alerts:
                    alertSettings
                case .integrations:
                    integrationSettings
                case .advanced:
                    advancedSettings
                }
            }
            .formStyle(.grouped)
        }
    }
    @ViewBuilder
    private var generalSettings: some View {
        Section("Account") {
            if status.authState.isAuthenticated {
                HStack {
                    CachedAvatarView(
                        url: status.authState.username.flatMap {
                            URL(string: "https://github.com/\($0).png?size=64")
                        },
                        authorInitial: status.authState.username ?? "Signed in"
                    )
                    .frame(width: 32, height: 32)
                    .clipShape(Circle())

                    VStack(alignment: .leading, spacing: 4) {
                        Text(status.authState.username ?? "Signed in")
                            .font(.headline)

                        HStack(spacing: 4) {
                            Image(systemName: status.authState.authMethod == .pat ? "key" : "person.badge.shield.checkmark")
                                .font(.system(size: 10))
                            Text(status.authState.authMethod == .pat ? "Personal Access Token" : "GitHub OAuth")
                                .font(.caption)
                        }
                        .foregroundColor(.secondary)
                    }

                    Spacer()

                    Button("Sign Out") {
                        actions.signOut()
                    }
                    .foregroundColor(.red)
                }
                .padding(.vertical, 4)

                Divider()

                if status.authState.authMethod == .pat {
                    Button("Switch to GitHub OAuth") {
                        actions.switchToOAuth()
                    }
                    .font(.system(size: 12))
                } else {
                    Button("Switch to Personal Access Token") {
                        showPATSwitchSheet = true
                    }
                    .font(.system(size: 12))
                }
            } else {
                Button("Sign in with GitHub") {
                    actions.signIn()
                }
                .buttonStyle(.borderedProminent)
            }
        }

        Section("General") {
            Toggle("Launch at login", isOn: Binding(
                get: { status.launchAtLogin },
                set: actions.setLaunchAtLogin
            ))
            .accessibilityIdentifier("settings-launch-at-login")

            HStack {
                Toggle("Open PRs in cmux first", isOn: $draft.openAtCmuxFirst)
                HelpHint("If the same PR is already open in cmux, switch to it and reload it. Otherwise, open the PR in your default browser.\n\nRequires cmux → Settings → Socket Control set to “Automation” (the default “cmux only” rejects connections from other apps).")
            }
        }

        Section("Refresh") {
            Picker("Refresh Interval", selection: $draft.refreshInterval) {
                ForEach(refreshIntervalOptions, id: \.1) { option in
                    Text(option.0).tag(option.1)
                }
            }

            Toggle("Refresh when opened", isOn: $draft.refreshOnOpen)
        }

        Section("Power & Network") {
            Toggle("Pause background refresh in Low Power Mode", isOn: $draft.pausePollingInLowPowerMode)
            Toggle("Pause background refresh on cellular/hotspot", isOn: $draft.pausePollingOnExpensiveNetwork)
        }

        Section("Updates") {
            HStack {
                Text("Current version")
                Spacer()
                Text(status.currentVersionDescription)
                    .foregroundColor(.secondary)
                    .textSelection(.enabled)
            }

            Toggle("Automatically check for updates", isOn: $draft.automaticallyCheckForUpdates)

            HStack {
                Button {
                    actions.checkForUpdates()
                } label: {
                    Label(status.updateCheckButtonTitle, systemImage: "arrow.clockwise")
                }
                .disabled(status.isUpdateBusy)

                if status.isUpdateCheckInProgress {
                    ProgressView()
                        .controlSize(.small)
                }

                Spacer()
            }
        }
    }

    @ViewBuilder
    private var pullRequestSettings: some View {
        Section("Filters") {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("Repositories (comma-separated, leave empty for all)")
                    HelpHint("Filter PRs to specific repos. Format: owner/repo, comma-separated (e.g., owner/repo1, owner/repo2). Leave empty to show PRs from all repos.")
                    Spacer()
                }
                TextField("", text: $draft.repositories,
                          prompt: Text("owner/repo, owner/repo2 (empty = all repositories)"))
                    .labelsHidden()
                    .accessibilityLabel("Repositories (comma-separated, leave empty for all)")
                    .textFieldStyle(.roundedBorder)
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            Toggle("Show draft PRs", isOn: $draft.showDrafts)
                .accessibilityIdentifier("settings-show-drafts")
                .accessibilityValue(draft.showDrafts ? "1" : "0")

            Toggle("Show my review status badges", isOn: $draft.showMyReviewStatus)

            VStack(alignment: .leading, spacing: 6) {
                Stepper(
                    "Minimum approvals for “Ready to merge”: \(draft.minimumApprovalsForReadyToMerge)",
                    value: $draft.minimumApprovalsForReadyToMerge,
                    in: 1...10
                )
                HelpHint("Only PRs with at least this many approvals, successful CI, and no change requests are counted as ready to merge.")
            }

            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("CI status exclude filter")
                    HelpHint("Exclude CI status checks whose name contains this keyword (e.g., \"review\" hides checks like \"code-review\"). Leave empty to include all checks.")
                    Spacer()
                }
                TextField("", text: $draft.ciStatusExcludeFilter, prompt: Text("keyword (e.g. review)"))
                    .labelsHidden()
                    .accessibilityLabel("CI status exclude filter")
                    .textFieldStyle(.roundedBorder)
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    @ViewBuilder
    private var alertSettings: some View {
        Section("Notifications") {
            Toggle("Enable notifications", isOn: $draft.notificationsEnabled)
                .accessibilityIdentifier("settings-enable-notifications")
            Text("Notifications are digests of activity that needs your attention, not one alert per event.")
                .font(.caption)
                .foregroundColor(.secondary)
        }

        Section("Activity Monitoring") {
            Toggle("Monitor PR activity in the background", isOn: $draft.monitorEnabled)
            Text("Collects reviews, comments, thread state, review requests and CI for PRs you author, review or comment on. It only runs while PR Dashboard is running; nothing is stored outside this Mac.")
                .font(.caption)
                .foregroundColor(.secondary)

            VStack(alignment: .leading, spacing: 4) {
                Text("Deliver digests to")
                    .font(.caption)
                Toggle("macOS notification", isOn: digestChannelBinding(.macOS))
                    .toggleStyle(.checkbox)
            }

            Text("At most one digest every 30 minutes, and only when there is new work. Muting a PR or turning notifications off affects delivery only; activity keeps being collected.")
                .font(.caption)
                .foregroundColor(.secondary)

            eventCategoryPicker

            TextField(
                "Only these repositories (empty = the PR list filter)",
                text: $draft.notificationRepositories,
                prompt: Text("owner/repo")
            )
            .textFieldStyle(.roundedBorder)
        }
        Section("Slack") {
            Toggle("Enable Slack notifications", isOn: $draft.slackEnabled)
                .accessibilityIdentifier("settings-slack-enabled")
            if draft.slackEnabled {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Create a Slack app with chat:write, im:write and users:read, install it, then enter its bot token and your Slack user ID. ghpr only sends a direct message to you.")
                        .font(.caption)
                        .foregroundColor(.secondary)

                    SecureField("Bot token", text: $draft.slackBotToken, prompt: Text("xoxb-…"))
                        .textFieldStyle(.roundedBorder)
                        .autocorrectionDisabled(true)
                    TextField("Your Slack user ID", text: $draft.slackUserID, prompt: Text("U0123ABCDEF"))
                        .textFieldStyle(.roundedBorder)
                        .autocorrectionDisabled(true)

                    HStack(spacing: 8) {
                        Button {
                            actions.verifySlack(draft.slackBotToken, draft.slackUserID)
                        } label: {
                            Label("Verify and Connect", systemImage: "checkmark.seal")
                        }
                        .disabled(status.slack == .verifying
                                  || draft.slackBotToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                  || draft.slackUserID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                        Button {
                            actions.sendSlackTest()
                        } label: {
                            Label("Send test DM", systemImage: "paperplane")
                        }
                        .disabled(status.slack == .verifying || !status.isSlackDeliveryConfigured)

                        if status.slack == .verifying {
                            ProgressView().controlSize(.small)
                        }
                    }

                    slackStatusView
                    if status.isSlackDeliveryConfigured {
                        Text("Connected: \(status.slackWorkspaceName) · \(status.connectedSlackUserID)")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }

                    VStack(alignment: .leading, spacing: 4) {
                        Text("Message template")
                            .font(.caption)
                        TextEditor(text: $draft.slackMessageTemplate)
                            .font(.system(.body, design: .monospaced))
                            .frame(minHeight: 72, maxHeight: 120)
                            .accessibilityLabel("Slack message template")
                        Text("Use {{digest}} for the generated activity digest.")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                }
            }
        }
        if let raftExternalAgentIntegration {
            RaftExternalAgentSettingsSection(integration: raftExternalAgentIntegration)
        }
    }

    @ViewBuilder
    private var integrationSettings: some View {
        Section("Jira") {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("Jira server")
                        .accessibilityIdentifier("settings-jira")
                    HelpHint("Jira Cloud server URL, for example https://company.atlassian.net. Email, API token, and connection testing are completed in the setup guide.")
                    Spacer()
                }
                TextField(
                    "",
                    text: $draft.jiraServerURL,
                    prompt: Text("https://company.atlassian.net")
                )
                .labelsHidden()
                .accessibilityLabel("Jira server")
                .textFieldStyle(.roundedBorder)
                .autocorrectionDisabled(true)
                .onChange(of: draft.jiraServerURL) { newValue in
                    let trimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
                    if trimmed != newValue {
                        draft.jiraServerURL = trimmed
                    }
                    actions.resetJiraTest()
                }

                if let jiraServerValidationMessage {
                    Label(jiraServerValidationMessage, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundColor(.orange)
                }
            }

            Button(jiraSetupButtonTitle) {
                actions.openJiraSetup(draft.jiraServerURL)
            }
            .disabled(!canOpenJiraSetupGuide)
            HStack(spacing: 8) {
                Button {
                    actions.testJira(draft.jiraServerURL)
                } label: {
                    Label("Test Connection", systemImage: "checkmark.seal")
                }
                .disabled(
                    !hasStoredJiraCredentials ||
                        status.jiraTest == .testing
                )

                if status.jiraTest == .testing {
                    ProgressView()
                        .controlSize(.small)
                }

                Spacer()
            }

            jiraConnectionTestResultView

            Text("Enter the Jira site here, then use the guide to add your Atlassian email and API token and test the connection.")
                .font(.caption)
                .foregroundColor(.secondary)
        }

        Section("Browser Integration") {
            BrowserIntegrationContent(presentation: status.browser, actions: actions.browser)
        }

        Section("Comment Shortcuts") {
            CommentShortcutSettingsSection(shortcuts: $draft.commentShortcuts)
        }

    }

    @ViewBuilder
    private var advancedSettings: some View {
        Section("Developer Options") {
            Button("Show onboarding again") {
                actions.resetOnboarding()
            }
            .accessibilityIdentifier("settings-show-onboarding-again")

            Button("Clear cached PR data") {
                showClearCacheConfirmation = true
            }
            .foregroundColor(.red)
            .confirmationDialog(
                "Clear cached PR data?",
                isPresented: $showClearCacheConfirmation,
                titleVisibility: .visible
            ) {
                Button("Clear", role: .destructive) {
                    actions.clearCaches()
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("This removes all cached PRs, details, mentions, and avatars. The next refresh will refetch everything from GitHub.")
            }

            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("GraphQL endpoint override")
                    HelpHint("Route GitHub GraphQL requests through a proxy URL. Leave empty to use https://api.github.com/graphql. OAuth endpoints are not affected.")
                    Spacer()
                }
                TextField(
                    "",
                    text: $draft.graphQLEndpoint,
                    prompt: Text("https://example.com/graphql")
                )
                .labelsHidden()
                .accessibilityLabel("GraphQL endpoint override")
                .textFieldStyle(.roundedBorder)
                .autocorrectionDisabled(true)
                .multilineTextAlignment(.leading)
                .frame(maxWidth: .infinity, alignment: .leading)
                .onChange(of: draft.graphQLEndpoint) { newValue in
                    let trimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
                    if trimmed != newValue {
                        draft.graphQLEndpoint = trimmed
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("HTTP proxy")
                    HelpHint("Route GitHub API requests through an HTTP proxy. Format: http://host:port. Leave empty to connect directly. Username and password are optional.")
                    Spacer()
                }
                TextField(
                    "",
                    text: $draft.httpProxyURL,
                    prompt: Text("http://proxy.example.com:8080")
                )
                .labelsHidden()
                .accessibilityLabel("HTTP proxy URL")
                .textFieldStyle(.roundedBorder)
                .autocorrectionDisabled(true)
                .onChange(of: draft.httpProxyURL) { newValue in
                    let trimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
                    if trimmed != newValue {
                        draft.httpProxyURL = trimmed
                    }
                }

                TextField(
                    "",
                    text: $draft.httpProxyUsername,
                    prompt: Text("Proxy username (optional)")
                )
                .labelsHidden()
                .accessibilityLabel("HTTP proxy username")
                .textFieldStyle(.roundedBorder)
                .autocorrectionDisabled(true)

                SecureField(
                    "",
                    text: $draft.httpProxyPassword,
                    prompt: Text("Proxy password (optional)")
                )
                .labelsHidden()
                .accessibilityLabel("HTTP proxy password")
                .textFieldStyle(.roundedBorder)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var patSwitchSheet: some View {
        VStack(spacing: 20) {
            Text("Switch to Personal Access Token")
                .font(.headline)

            Text("This will sign you out and use a new token for authentication.")
                .font(.subheadline)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)

            SecureField("Enter Personal Access Token", text: $draft.newPATToken)
                .textFieldStyle(.roundedBorder)
                .padding(.horizontal)

            if let error = status.patErrorMessage {
                Text(error)
                    .font(.caption)
                    .foregroundColor(.red)
                    .multilineTextAlignment(.center)
            }

            HStack(spacing: 12) {
                Button("Cancel") {
                    showPATSwitchSheet = false
                    draft.newPATToken = ""
                    actions.clearPATError()
                }
                .buttonStyle(.bordered)
                .keyboardShortcut(.cancelAction)

                Button("Switch") {
                    actions.switchToPAT(draft.newPATToken)
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(draft.newPATToken.isEmpty || status.isValidatingPAT)
            }

            if status.isValidatingPAT {
                ProgressView()
                    .scaleEffect(0.8)
            }
        }
        .frame(width: 350, height: 250)
        .padding()
        .onChange(of: status.authState.isAuthenticated) { isAuthenticated in
            if isAuthenticated {
                showPATSwitchSheet = false
                draft.newPATToken = ""
                actions.cancel()
            }
        }
    }
    private var jiraSetupButtonTitle: LocalizedStringKey {
        switch status.jiraConnectionState {
        case .notConfigured: return "Connect Jira…"
        case .unauthorized: return "Reconnect Jira…"
        case .configured: return "Guided Jira Setup…"
        }
    }
    private var normalizedJiraServerURL: String? {
        JiraAPIClient.normalizedServerURL(draft.jiraServerURL)
    }

    private var jiraServerValidationMessage: String? {
        let trimmed = draft.jiraServerURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        guard let normalizedJiraServerURL else {
            return "Enter a valid Jira site URL."
        }
        guard JiraAPIClient.isSupportedCloudServerURL(normalizedJiraServerURL) else {
            return "Only Jira Cloud sites (*.atlassian.net) are supported."
        }
        return nil
    }

    private var canOpenJiraSetupGuide: Bool {
        normalizedJiraServerURL != nil &&
            jiraServerValidationMessage == nil
    }
    private var hasStoredJiraCredentials: Bool {
        status.jiraConnectionState != .notConfigured && canOpenJiraSetupGuide
    }

    @ViewBuilder
    private var jiraConnectionTestResultView: some View {
        switch status.jiraTest {
        case .idle, .testing:
            EmptyView()
        case .success(let account):
            HStack(spacing: 6) {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundColor(.green)
                Text("Jira connected")
                if let account, !account.isEmpty {
                    Text(account)
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
            .font(.caption)
        case .failure(let message):
            HStack(alignment: .top, spacing: 6) {
                Image(systemName: "xmark.circle.fill")
                    .foregroundColor(.red)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Jira connection failed")
                    Text(message)
                        .foregroundColor(.secondary)
                        .lineLimit(2)
                }
            }
            .font(.caption)
        }
    }

    private func digestChannelBinding(_ channel: DigestChannel) -> Binding<Bool> {
        Binding(
            get: { draft.notificationTargets.contains(channel) },
            set: { isOn in
                if isOn {
                    draft.notificationTargets.insert(channel)
                } else {
                    draft.notificationTargets.remove(channel)
                }
            }
        )
    }


    private var eventCategoryPicker: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text("Event categories")
                    .font(.caption)
                Spacer()
                Button("Select all") {
                    draft.notificationEventKinds = Set(PRActivityEventKind.allCases)
                }
                .buttonStyle(.borderless)
                Button("Select none") {
                    draft.notificationEventKinds = []
                }
                .buttonStyle(.borderless)
            }

            EventCategoryFlowLayout(horizontalSpacing: 6, verticalSpacing: 6) {
                ForEach(visibleEventKinds, id: \.self) { kind in
                    eventCategoryChip(kind)
                }
            }

            if PRActivityEventKind.allCases.count > 8 {
                Button(showAllEventCategories ? "Show fewer" : "Show all (\(PRActivityEventKind.allCases.count))") {
                    showAllEventCategories.toggle()
                }
                .buttonStyle(.borderless)
                .font(.caption)
            }
        }
        .padding(.top, 4)
    }

    private var visibleEventKinds: [PRActivityEventKind] {
        showAllEventCategories
            ? PRActivityEventKind.allCases
            : Array(PRActivityEventKind.allCases.prefix(7)) + [.prMerged]
    }

    private func eventCategoryChip(_ kind: PRActivityEventKind) -> some View {
        let isSelected = draft.notificationEventKinds.contains(kind)
        return Button {
            if isSelected {
                draft.notificationEventKinds.remove(kind)
            } else {
                draft.notificationEventKinds.insert(kind)
            }
        } label: {
            HStack(spacing: 5) {
                if isSelected {
                    Image(systemName: "checkmark")
                        .font(.system(size: 10, weight: .semibold))
                }
                Text(PRActivityDigestFormatter.changeLabel(kind))
                    .font(.system(size: 12))
                    .lineLimit(1)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .foregroundColor(isSelected ? Color.accentColor : Color.secondary)
            .background(isSelected ? Color.accentColor.opacity(0.10) : Color.clear, in: Capsule())
            .overlay {
                Capsule().strokeBorder(
                    isSelected ? Color.accentColor : Color.secondary.opacity(0.45),
                    style: StrokeStyle(lineWidth: isSelected ? 1.2 : 1, dash: isSelected ? [] : [3, 3])
                )
            }
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("settings-event-\(kind.rawValue)")
        .accessibilityValue(isSelected ? "Selected" : "Not selected")
    }

    private var slackStatusView: some View {
        Group {
            switch status.slack {
            case .idle:
                EmptyView()
            case .verifying:
                Text("Checking the token and the DM target…")
                    .font(.caption)
                    .foregroundColor(.secondary)
            case .connected(let workspace):
                Label("Connected to \(workspace)", systemImage: "checkmark.circle.fill")
                    .font(.caption)
                    .foregroundColor(.green)
            case .failure(let message):
                Label(message, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundColor(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
    struct HelpHint: View {
        let text: String
        @State private var isShown = false
        @State private var hoverTask: Task<Void, Never>?

        init(_ text: String) {
            self.text = text
        }

        var body: some View {
            Button {
                hoverTask?.cancel()
                hoverTask = nil
                isShown.toggle()
            } label: {
                Image(systemName: "questionmark.circle")
                    .frame(minWidth: 20, minHeight: 20)
            }
                .buttonStyle(.plain)
                .foregroundColor(.secondary)
                .accessibilityLabel(Text("Help"))
                .accessibilityHint(Text(text))
                .onHover { hovering in
                    hoverTask?.cancel()
                    if hovering {
                        hoverTask = Task {
                            try? await Task.sleep(nanoseconds: 500_000_000)
                            if !Task.isCancelled {
                                await MainActor.run { isShown = true }
                            }
                        }
                    } else {
                        isShown = false
                    }
                }
                .popover(isPresented: $isShown, arrowEdge: .top) {
                    Text(text)
                        .font(.system(size: 12))
                        .padding(10)
                        .frame(width: 280, alignment: .leading)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .onDisappear {
                    hoverTask?.cancel()
                    hoverTask = nil
                    isShown = false
                }
        }
    }
}

private struct EventCategoryFlowLayout: Layout {
    var horizontalSpacing: CGFloat
    var verticalSpacing: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let result = layout(subviews, width: proposal.width ?? .infinity)
        return result.size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let result = layout(subviews, width: bounds.width)
        for (subview, frame) in zip(subviews, result.frames) {
            subview.place(at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY), proposal: .unspecified)
        }
    }

    private func layout(_ subviews: Subviews, width: CGFloat) -> (size: CGSize, frames: [CGRect]) {
        var frames: [CGRect] = []
        var x: CGFloat = 0
        var y: CGFloat = 0
        var rowHeight: CGFloat = 0
        var contentWidth: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > 0, x + size.width > width {
                y += rowHeight + verticalSpacing
                x = 0
                rowHeight = 0
            }
            frames.append(CGRect(origin: CGPoint(x: x, y: y), size: size))
            x += size.width + horizontalSpacing
            rowHeight = max(rowHeight, size.height)
            contentWidth = max(contentWidth, x - horizontalSpacing)
        }

        return (CGSize(width: min(contentWidth, width), height: subviews.isEmpty ? 0 : y + rowHeight), frames)
    }
}

// MARK: - Saved views page

/// Draft-first model for Settings → Views: the page edits a local copy, and only
/// `save()` touches the store, so cancelling leaves `views.json` untouched.
@MainActor
/// What a drag payload dropped inside the Settings page asks for.
///
/// Both gestures arrive as strings on the same shared format, so the decision is a pure
/// function of the payload: a cell dragged off the menu bar removes a pin, a pool row being
/// reordered moves one. Keeping it here rather than inline in the two drop handlers means the
/// rules can be tested without a window, which is where the two payload bugs lived.
enum SettingsViewsDrop {
    /// The payload a pool row starts its drag with. It goes through the shared encoder so the
    /// menu-bar preview reads the same `pool:` origin the rail's own cells use: a hand-built
    /// `pool<id>` never matched, and dragging a pool row onto a slot pinned nothing.
    nonisolated static func poolPayload(_ id: String) -> String {
        SavedViewsRail.DragPayload.encode(id, from: .pool)
    }

    /// The view a drop on the removal area unpins, or nil when the drag began in a pool.
    nonisolated static func viewToUnpin(_ payload: String) -> String? {
        let (origin, id) = SavedViewsRail.DragPayload.split(payload)
        guard origin == .bar, !id.isEmpty else { return nil }
        return id
    }

    /// The view a drop on a pool row moves, or nil when the drag began anywhere else.
    nonisolated static func viewToMove(_ payload: String) -> String? {
        let (origin, id) = SavedViewsRail.DragPayload.split(payload)
        guard origin == .pool, !id.isEmpty else { return nil }
        return id
    }
}

final class SettingsViewsModel: ObservableObject {
    @Published private(set) var saved: [SavedViewDefinition] = []
    @Published private(set) var draft: [SavedViewDefinition] = []
    @Published private(set) var isReadOnly = false
    @Published private(set) var loadProblem: String?
    @Published var errorMessage: String?

    private let store: any ViewsCatalogStore
    /// Called after a save has actually been written, so the app can re-read the views it draws.
    /// Set by whoever owns the surfaces; the settings page does not reach into them.
    private let onSaved: (() -> Void)?
    /// The revision the draft was read at, so saving can refuse to overwrite newer work.
    /// Set when a template was dropped on a slot: the slot waits for the editor to produce a
    /// valid view, and only then does it get filled. Dropping a template must not occupy a slot
    /// with nothing, so the slot holds no value until the draft passes validation.
    @Published var pendingSlot: Int?
    /// True while the editor was opened by the Labels template, which allows exactly one label.
    @Published var templateRequestsOneLabel = false
    private var baseRevision: UInt64 = 0
    /// The document the draft was read from, so validating a new view can see the IDs already
    /// in use without going back to disk.
    private var currentDocument: SavedViewsDocument?

    /// Reads an evaluation for a draft definition. It is injected by the app's Settings
    /// construction point so the editor reuses the app's own read-only path instead of
    /// opening a second one. Nil means this build cannot preview, and the page says so.
    ///
    /// The second argument is the **pinned profile's** blocker defaults, supplied by this editor's
    /// own store (`editingProfileDefaults`) rather than resolved by the provider from the active
    /// profile: the editor pins the profile it was opened for, and the person can switch the active
    /// profile while the draft is open. A provider that resolved the active profile itself would
    /// preview a draft under one profile's rules while Save writes another's.
    ///
    /// `nil` means the store pins no profile at all (the legacy single file), and the provider
    /// supplies its own fallback. A pinned profile that has been deleted never reaches the provider:
    /// the page reports the preview as unavailable instead, because a Save would be refused.
    typealias PreviewProvider = (SavedViewDefinition, BlockerRules?, TeamContext?) -> SavedViewEvaluation?

    private let previewProvider: PreviewProvider?

    /// Turns a milestone number into its title (`owner/name`, number → title). Injected for the
    /// same reason as the preview: the page does not open its own GitHub path. Nil means this
    /// build cannot look numbers up, and the editor says so instead of refusing silently.
    typealias MilestoneResolver = (_ repo: String, _ number: Int) async -> Result<String, MilestoneLookupFailure>

    /// Why a number could not be turned into a title, in words the editor can show.
    struct MilestoneLookupFailure: Error, Equatable {
        var message: String
        init(_ message: String) { self.message = message }
    }

    private let milestoneResolver: MilestoneResolver?

    /// The milestone titles this app has already seen in one repository's collected pull requests,
    /// offered as quick input. Injected for the same reason as the resolver: the page does not hold
    /// a snapshot of its own. Nil means this build offers no suggestions, and the field stays a
    /// plain text field.
    typealias MilestoneSuggestionProvider = (_ repo: String) -> [String]

    private let milestoneSuggestionProvider: MilestoneSuggestionProvider?

    /// What the milestone field offers for the repository it currently names. Answers change as the
    /// repository changes, because the provider is asked with the draft's own repository text.
    var milestoneSuggestions: [String] {
        guard let editor, editor.kind == .milestone, let provider = milestoneSuggestionProvider else {
            return []
        }
        // A repository the person has not confirmed is still being typed: asking for its milestones
        // would query the wrong repository on every keystroke, and offer titles from a repository
        // they are about to leave.
        guard isMilestoneRepositoryConfirmed else { return [] }
        let repo = editor.milestoneRepo.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !repo.isEmpty else { return [] }
        return CandidateMatching.deduplicated(provider(repo) + directoryMilestoneTitles(for: repo))
    }

    /// This repository's open milestones as the session already knows them, read live: the account
    /// the fields belong to right now, and the repository they name right now. A copy taken when the
    /// editor opened would keep showing the previous account's answer, and would not come back after
    /// the repository was switched away from and back to.
    private func directoryMilestones(for repo: String) -> [OpenMilestone] {
        directory?.current.milestones[repo.lowercased()] ?? []
    }

    private func directoryMilestoneTitles(for repo: String) -> [String] {
        directoryMilestones(for: repo).map(\.title)
    }

    /// Organizations the milestone editor offers. The two fields below are a presentation of the
    /// one stored `owner/name`; nothing about what is saved changes.
    typealias OrganizationSuggestionProvider = () -> [String]
    /// Repositories under one organization, as full `owner/name` names.
    typealias RepositorySuggestionProvider = (_ organization: String) -> [String]

    private let organizationSuggestionProvider: OrganizationSuggestionProvider?
    private let repositorySuggestionProvider: RepositorySuggestionProvider?

    /// Everything the Organization field offers: owners of collected repositories first, then the
    /// organizations cached team rosters live in.
    var milestoneOrganizationSuggestions: [String] {
        guard let editor, editor.kind == .milestone else { return [] }
        // What the app has already seen first, then what the account's own directory answered: the
        // local names are the ones this person was working in a moment ago.
        return CandidateMatching.deduplicated((organizationSuggestionProvider?() ?? []) + (directory?.current.organizations ?? []))
    }

    /// The first half of the draft's `owner/name`.
    var milestoneOrganization: String {
        guard let editor, editor.kind == .milestone else { return "" }
        return RepositoryName.organization(of: editor.milestoneRepo)
    }

    /// The second half. The field shows this alone, so the parent's name is not repeated in it.
    var milestoneRepositoryName: String {
        guard let editor, editor.kind == .milestone else { return "" }
        return RepositoryName.name(of: editor.milestoneRepo)
    }

    /// Repositories the Repository field offers once an organization is named.
    var milestoneRepositorySuggestions: [String] {
        guard let editor, editor.kind == .milestone, let provider = repositorySuggestionProvider else {
            return []
        }
        let organization = RepositoryName.organization(of: editor.milestoneRepo)
        guard !organization.isEmpty else { return [] }
        return provider(organization)
    }

    /// Writes the Organization field. The repository name stays, because it is still a name — what
    /// changes is whose it is. A milestone already chosen for the previous repository is dropped:
    /// a title or number belongs to the repository it was read in.
    ///
    /// Clearing the field clears the repository with it. A repository name without an owner is not
    /// a repository, and keeping the bare name behind would read back as an organization of its own
    /// (`joined(organization: "", name: "repo")` is just `"repo"`), which is how a cleared field
    /// used to refill itself.
    func setMilestoneOrganization(_ value: String) {
        guard var current = editor, current.kind == .milestone else { return }
        let typed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        let next: String
        if typed.isEmpty {
            next = ""
        } else if typed.contains("/") {
            // A pasted `owner/name` fills both halves from whichever field received it.
            next = RepositoryName.joined(
                organization: RepositoryName.organization(of: typed),
                name: RepositoryName.name(of: typed)
            )
        } else {
            next = RepositoryName.joined(
                organization: typed,
                name: RepositoryName.name(of: current.milestoneRepo)
            )
        }
        writeMilestoneRepo(next, into: &current)
    }

    /// Writes the Repository field. A pasted `owner/name` fills both halves instead of landing in
    /// the name, so the two fields together still accept what the one field used to.
    func setMilestoneRepositoryName(_ value: String) {
        guard var current = editor, current.kind == .milestone else { return }
        let organization = RepositoryName.organization(of: current.milestoneRepo)
        let joined: String
        if value.contains("/") {
            joined = RepositoryName.joined(
                organization: RepositoryName.organization(of: value),
                name: RepositoryName.name(of: value)
            )
        } else if organization.isEmpty {
            // No organization to hang a bare name off yet; the field is disabled in this state, and
            // storing the name alone would read back as an organization.
            return
        } else {
            joined = RepositoryName.joined(
                organization: organization,
                name: value
            )
        }
        writeMilestoneRepo(joined, into: &current)
    }

    /// The repository text the person has finished typing. A field change starts the count again,
    /// so switching the organization keeps the repository *name* on screen but nothing is queried
    /// for it until the person confirms it under the new owner.
    @Published private(set) var confirmedMilestoneRepository: String?

    /// Whether the draft's repository has been confirmed since it last changed. Until it has, the
    /// milestone list and the number lookup stay silent: they would otherwise query a repository
    /// mid-edit and answer for the owner the person just left.
    var isMilestoneRepositoryConfirmed: Bool {
        guard let editor, editor.kind == .milestone,
              let confirmed = confirmedMilestoneRepository else { return false }
        let current = editor.milestoneRepo.trimmingCharacters(in: .whitespacesAndNewlines)
        guard current.contains("/") else { return false }
        return confirmed.compare(current, options: .caseInsensitive) == .orderedSame
    }

    /// Called when the Repository field is submitted or loses focus. A half-filled form (no
    /// organization, or no repository name) confirms nothing.
    func confirmMilestoneRepository() {
        guard let editor, editor.kind == .milestone else { return }
        let current = editor.milestoneRepo.trimmingCharacters(in: .whitespacesAndNewlines)
        guard current.contains("/"), RepositoryName.name(of: current).isEmpty == false else { return }
        confirmedMilestoneRepository = current
        resolveMilestoneIfNeeded()
    }

    // MARK: - Account directories

    /// Reads the organizations the signed-in account belongs to. One request, asked for by the
    /// person: typing in a field never reaches GitHub, and nothing is read on a keystroke.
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
                    ? String(localized: "This account belongs to no organization.")
                    : String(localized: "Read \(names.count) organization(s).")
            case .failure(let failure):
                // The field goes on offering what the app already knows, and goes on accepting
                // anything typed: a failed read costs suggestions, never an edit.
                self.directoryNotice = String(localized: "Could not read organizations: \(failure.message)")
            }
        }
    }

    /// Reads the open milestones of the repository this draft has settled on. Closed milestones
    /// are never read: a view that keeps collecting pull requests cannot match them.
    func refreshDirectoryMilestones() {
        guard let directory, directory.isAvailable, let editor, editor.kind == .milestone else { return }
        guard isMilestoneRepositoryConfirmed else {
            directoryNotice = String(localized: "Confirm the repository before reading its milestones.")
            return
        }
        let repo = editor.milestoneRepo.trimmingCharacters(in: .whitespacesAndNewlines)
        directoryBusy = true
        directoryNotice = nil
        Task { @MainActor [weak self] in
            let result = await directory.openMilestones(in: repo)
            guard let self else { return }
            self.directoryBusy = false
            switch result {
            case .success(let milestones):
                self.directoryNotice = milestones.isEmpty
                    ? String(localized: "\(repo) has no open milestone.")
                    : String(localized: "Read \(milestones.count) open milestone(s) in \(repo).")
            case .failure(let failure):
                self.directoryNotice = String(localized: "Could not read \(repo)'s milestones: \(failure.message)")
            }
        }
    }

    /// What the session already knows for this account and this draft, shown without a request:
    /// reopening the editor on a repository read a minute ago never reads it again.
    private func restoreDirectoryCache(for draft: SavedViewDraft) {
        guard let directory else { return }
        // The organization list is read once per account per session, not once per keystroke and
        // not once per editor: a person who never touches the button still gets a useful list. The
        // answer for a different account does not count as "loaded", so switching accounts asks
        // again the next time an editor opens.
        if draft.kind == .milestone, !directory.current.organizationsLoaded {
            refreshDirectoryOrganizations()
        }
    }

    /// The one write path for both fields. Changing which repository the view names invalidates the
    /// milestone chosen for the old one, so the editor drops it here rather than letting a stale
    /// title sit under a repository it was never read in.
    private func writeMilestoneRepo(_ repo: String, into draft: inout SavedViewDraft) {
        let previous = draft.milestoneRepo.trimmingCharacters(in: .whitespacesAndNewlines)
        let next = repo.trimmingCharacters(in: .whitespacesAndNewlines)
        guard previous.compare(next, options: .caseInsensitive) != .orderedSame else {
            // Same repository, different capitalisation. The person typed it, so the text they
            // typed is what the field keeps — but no milestone is invalidated, because nothing
            // about which repository this is has changed.
            if previous != next {
                draft.milestoneRepo = next
                editor = draft
            }
            return
        }
        // The repository text changed, so whatever was confirmed no longer describes this draft.
        confirmedMilestoneRepository = nil
        draft.milestoneRepo = next
        if !previous.isEmpty {
            draft.milestoneIdentifier = ""
            draft.milestoneTitle = nil
            draft.milestoneNumber = nil
            draft.milestoneResolvedFor = draft.currentMilestoneResolutionKey
            milestoneLookupTask?.cancel()
            milestoneLookupTask = nil
            milestoneLookup = .idle
        }
        editor = draft
        refreshEditorIssues()
    }

    /// What the milestone-number lookup is doing, shown beside the field it belongs to.
    enum MilestoneLookup: Equatable {
        case idle
        case lookingUp(Int)
        case resolved(Int, title: String)
        case failed(Int, message: String)
    }
    @Published private(set) var milestoneLookup: MilestoneLookup = .idle
    private var milestoneLookupTask: Task<Void, Never>?

    /// Where the Organization and Milestone fields can read the account's real directories from.
    /// Nil means this build cannot, and both fields keep their local list and stay free text.
    private let directory: InputDirectory?

    /// One sentence about the last directory read, shown beside the button that asked for it.
    @Published private(set) var directoryNotice: String?
    @Published private(set) var directoryBusy = false
    /// Organizations the account belongs to, as of the last successful read.

    /// Whether this build can read directories at all, so the page can leave the button out
    /// instead of showing one that does nothing.
    var canRefreshDirectories: Bool { directory?.isAvailable == true }

    /// The profile this editor writes to, named for the page header (errata (b)).
    ///
    /// Read from `store.editingProfileID` — the same pinned id the write path uses — so the label
    /// cannot disagree with the write target, and switching the active profile leaves it unchanged.
    /// Nil when the store does not edit a named profile (the legacy single-file store).
    var editingProfileTitle: String? { store.editingProfileName }

    /// The id of the profile this draft writes to, from the same pinned store the write uses.
    /// Team Ops' apply request names a profile, and the page has to know whether this draft is it.
    var editingProfileID: String? { store.editingProfileID }

    init(
        store: (any ViewsCatalogStore)? = nil,
        previewProvider: PreviewProvider? = nil,
        milestoneResolver: MilestoneResolver? = nil,
        milestoneSuggestions: MilestoneSuggestionProvider? = nil,
        milestoneOrganizations: OrganizationSuggestionProvider? = nil,
        milestoneRepositories: RepositorySuggestionProvider? = nil,
        directory: InputDirectory? = nil,
        profileID: String? = nil,
        onSaved: (() -> Void)? = nil
    ) {
        self.store = store ?? Self.defaultStore(profileID: profileID)
        // An explicitly requested Debug fixture takes precedence over the wired app provider.
        self.previewProvider = Self.fixturePreviewProvider() ?? previewProvider
        self.milestoneResolver = milestoneResolver
        self.milestoneSuggestionProvider = Self.fixtureMilestoneSuggestionProvider() ?? milestoneSuggestions
        self.organizationSuggestionProvider = Self.fixtureOrganizationSuggestionProvider() ?? milestoneOrganizations
        self.repositorySuggestionProvider = Self.fixtureRepositorySuggestionProvider() ?? milestoneRepositories
        self.directory = directory
        self.onSaved = onSaved
        reload()
    }

    /// A UI test can ask for a fixed preview without any app wiring. Debug only, and it is
    /// still a real evaluation of the draft's definition, not a canned screen.
    private static func fixturePreviewProvider() -> PreviewProvider? {
        #if DEBUG
        if let mode = ProcessInfo.processInfo.environment["GHPR_VIEWS_PREVIEW_FIXTURE"], !mode.isEmpty {
            return { definition, _, _ in SettingsPreviewFixture.preview(mode: mode, for: definition) }
        }
        #endif
        return nil
    }

    /// A UI test can hand the milestone field a fixed set of suggestions without a snapshot.
    /// The value is `owner/name=title,title;owner/other=title`, which also lets a test watch the
    /// list change when the repository field changes. Debug only.
    private static func fixtureMilestoneSuggestionProvider() -> MilestoneSuggestionProvider? {
        #if DEBUG
        guard let raw = ProcessInfo.processInfo.environment["GHPR_VIEWS_MILESTONE_SUGGESTIONS"],
              !raw.isEmpty else { return nil }
        var byRepo: [String: [String]] = [:]
        for entry in raw.split(separator: ";") {
            let halves = entry.split(separator: "=", maxSplits: 1)
            guard halves.count == 2 else { continue }
            let titles = halves[1].split(separator: ",").map(String.init)
            byRepo[halves[0].lowercased()] = titles
        }
        return { repo in
            byRepo[repo.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()] ?? []
        }
        #else
        return nil
        #endif
    }

    /// A UI test can name the organizations its Repository field should narrow to, and the
    /// repositories each one holds: `SampleOrg=sampleorg/sampleorg,sampleorg/client;acme=acme/alpha`. Debug only;
    /// it exists so a smoke test can watch the cascade with no snapshot and no network.
    private static func fixtureOrganizationSuggestionProvider() -> OrganizationSuggestionProvider? {
        #if DEBUG
        guard let raw = ProcessInfo.processInfo.environment["GHPR_VIEWS_MILESTONE_REPOSITIONS"],
              !raw.isEmpty else { return nil }
        let organizations = raw.split(separator: ";").compactMap { entry -> String? in
            entry.split(separator: "=", maxSplits: 1).first.map(String.init)
        }
        return { CandidateMatching.deduplicated(organizations) }
        #else
        return nil
        #endif
    }

    private static func fixtureRepositorySuggestionProvider() -> RepositorySuggestionProvider? {
        #if DEBUG
        guard let raw = ProcessInfo.processInfo.environment["GHPR_VIEWS_MILESTONE_REPOSITIONS"],
              !raw.isEmpty else { return nil }
        var byOrganization: [String: [String]] = [:]
        for entry in raw.split(separator: ";") {
            let halves = entry.split(separator: "=", maxSplits: 1)
            guard halves.count == 2 else { continue }
            byOrganization[halves[0].lowercased()] = halves[1].split(separator: ",").map(String.init)
        }
        return { organization in
            byOrganization[organization.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()] ?? []
        }
        #else
        return nil
        #endif
    }

    /// A UI test points `GHPR_VIEWS_DIR` at a temporary directory so a save never
    /// touches the real `views.json`; the shipped build always uses the default.
    ///
    /// The shipped editor writes the profile's `views[]` in `profiles.json`. The profile the
    /// editor was opened for is pinned here, at open time, so a Save after switching to another
    /// profile still writes the profile the draft was edited under, not the one active at Save.
    private static func defaultStore(profileID: String?) -> any ViewsCatalogStore {
        #if DEBUG
        if let path = ProcessInfo.processInfo.environment["GHPR_VIEWS_DIR"], !path.isEmpty {
            return SavedViewsStore(directory: URL(fileURLWithPath: path, isDirectory: true))
        }
        if let path = ProcessInfo.processInfo.environment["GHPR_PROFILES_DIR"], !path.isEmpty {
            let profileStore = ProfileStore(directory: URL(fileURLWithPath: path, isDirectory: true))
            let pinned = profileID ?? profileStore.snapshot().document.activeProfileID
            return ProfileViewsStore(store: profileStore, profileID: { pinned })
        }
        #endif
        let profileStore = ProfileStore()
        let pinned = profileID ?? profileStore.snapshot().document.activeProfileID
        return ProfileViewsStore(store: profileStore, profileID: { pinned })
    }

    var hasChanges: Bool { draft != saved }

    /// Dirtiness as the user experiences it: an edit still sitting in the editor counts, because
    /// closing the window would throw that away just as surely as an unwritten draft.
    var hasUnsavedWork: Bool { hasChanges || editor != nil }

    /// The one sentence a refused save uses, whichever page noticed: the draft describes a file
    /// that has since moved, and the way out is the same either way.
    static let staleDraftMessage = String(localized: "The saved views changed elsewhere; reload before saving your edits.")

    /// What the window's single Save can do with this page.
    enum WindowDraft: Equatable {
        /// Nothing here would be written.
        case nothingToSave
        /// The page refuses before anything else is attempted: a read-only file, or a row that did
        /// not commit.
        case refused
        /// Ready to join the window's transaction.
        case ready(PendingViewsDraft)
    }

    /// The draft as the window's Save sees it.
    ///
    /// Committing the open row is part of the gate, not a detail of the write: a save that took the
    /// draft and ignored the editor would drop the view being typed, and a row that fails to commit
    /// keeps the whole click from writing anything.
    func windowDraft() -> WindowDraft {
        guard !(isReadOnly && hasChanges) else { return .refused }
        if let sentence = Self.refreshPolicyRefusal(for: draft, against: saved) {
            report(sentence)
            return .refused
        }
        commitEditing()
        guard editor == nil else { return .refused }
        guard hasChanges else { return .nothingToSave }
        return .ready(PendingViewsDraft(
            profileID: store.editingProfileID,
            views: draft,
            revision: baseRevision
        ))
    }

    /// One sentence for the first new or edited view whose refresh policy breaks the editor's
    /// rules, or nil. A legacy file may already hold an out-of-bounds value; an untouched value
    /// keeps saving other fields, while anything introduced or changed here is still refused.
    static func refreshPolicyRefusal(
        for views: [SavedViewDefinition],
        against saved: [SavedViewDefinition]
    ) -> String? {
        for view in views {
            if saved.first(where: { $0.id == view.id })?.refreshPolicy == view.refreshPolicy {
                continue
            }
            if let issue = view.refreshPolicy.validationIssues.first {
                return String(localized: "Cannot save \(view.name): \(issue.message)")
            }
        }
        return nil
    }

    /// Takes the catalog the window's transaction wrote, and the revision that transaction
    /// produced, without reading the file again: a re-read can already carry a write that landed
    /// after this one, and adopting that would hand away the protection the next save needs.
    func adoptWindowWrite(_ views: [SavedViewDefinition], revision: UInt64) {
        saved = views
        draft = views
        baseRevision = revision
        currentDocument?.views = views
        // The same notice the page's own save gives: the catalog reached the file, so whatever
        // draws it has to re-read rather than keep showing the views from before this click.
        onSaved?()
    }

    /// Puts a sentence on the page when the window's save was refused for a reason this page holds.
    func report(_ sentence: String) {
        errorMessage = sentence
    }

    /// The revision this page's draft was read at, for the window's one read of the file.
    var saveBase: UInt64 { baseRevision }

    /// The `profiles.json` this page writes, for proving both pages point at the same file. A
    /// matching revision is not proof: two different files can hold identical bytes and so an
    /// identical revision.
    var profilesFileURL: URL? { store.documentURL }

    /// Whether two pages' stores resolve to the same `profiles.json`. Compared by resolved path
    /// rather than raw `URL` equality, because `NSTemporaryDirectory()` yields `/var/...` where the
    /// real path is `/private/var/...` and the two would otherwise read as different files.
    static func sameProfilesFile(_ a: URL?, _ b: URL?) -> Bool {
        guard let a, let b else { return false }
        return a.resolvingSymlinksInPath().standardizedFileURL.path
            == b.resolvingSymlinksInPath().standardizedFileURL.path
    }

    /// Called once this page's own write has committed, with the revision the draft was based on
    /// and the one the transaction produced.
    ///
    /// The other page of this window writes the same file. Handing it this pair is what keeps that
    /// page's draft from looking stale after a save the person just made here — and only that page:
    /// a version neither page saw is still refused.
    var onOwnWrite: ((_ before: UInt64, _ written: UInt64) -> Void)?

    /// Moves this page's base onto a revision this window wrote, and only when the draft is based
    /// on the revision that write replaced. Any other base means something this page never saw also
    /// moved the file, and the next save has to be refused as stale.
    func adoptOwnWrite(from before: UInt64, to written: UInt64) {
        guard baseRevision == before else { return }
        baseRevision = written
    }

    /// The one write path both Save buttons and the close confirmation use. Returns whether the
    /// draft reached the store, so a caller can stay on the page when it did not.
    @discardableResult
    func saveNow() -> Bool {
        // A read-only file was never writable, so "saved" would be a lie even though nothing threw.
        guard !(isReadOnly && hasChanges) else { return false }
        if let sentence = Self.refreshPolicyRefusal(for: draft, against: saved) {
            errorMessage = sentence
            return false
        }
        commitEditing()
        // A refused edit leaves an open editor behind: that is a failed save, not a silent one.
        guard editor == nil else { return false }
        guard hasChanges else { return true }
        save()
        return errorMessage == nil
    }

    /// The menu shortcut preview follows physical positions in the same draft rail.
    var shortcuts: [String: Int] {
        let slots = draftSlots
        return Dictionary(uniqueKeysWithValues: slots.pinnedViewIDs().compactMap { id in
            slots.slot(of: id).map { (id, $0 + 1) }
        })
    }

    func reload() {
        cancelEditing()
        errorMessage = nil
        readCatalog()
    }

    private func readCatalog() {
        let snapshot = store.snapshot()
        currentDocument = snapshot.load.document
        saved = snapshot.load.document.views
        draft = saved
        baseRevision = snapshot.revision
        isReadOnly = snapshot.load.isReadOnly
        loadProblem = snapshot.load.problem.map { String(describing: $0) }
    }

    func cancel() {
        draft = saved
        errorMessage = nil
    }

    /// What the store can say about the profile this draft writes to, for choosing a preset.
    var recommendedViewsContext: RecommendedViews.Context? { store.editingProfileContext }

    /// Pins the recommended views for the editing profile's kind, changing only the draft. The
    /// 400pt preview reads the same draft, Cancel restores the saved catalog, and nothing reaches
    /// the store until Save — the same path every other edit on this page takes.
    @discardableResult
    func applyRecommendedViews(
        preset requestedPreset: RecommendedViews.Preset? = nil,
        context suppliedContext: RecommendedViews.Context? = nil
    ) -> Bool {
        guard !isReadOnly else { return false }
        let context = suppliedContext ?? store.editingProfileContext
        let preset = requestedPreset ?? context?.preset ?? .personal
        let next = RecommendedViews.applying(
            to: draft,
            preset: preset,
            defaults: context?.defaultBlockerRules ?? BlockerRules(),
            teamScope: context?.teamScope
        )
        guard next != draft else { return false }
        draft = next
        return true
    }

    /// Throws away everything the page is holding, not just the list: an open editor, the slot a
    /// template was waiting for, and the intent behind it. Discarding while leaving those behind
    /// means the next visit to the page shows an edit the user already said no to.
    func discardEverything() {
        cancelEditing()
        cancel()
    }

    /// The one reorder. The arrow buttons and a drag both describe a destination; neither writes
    /// the array itself, so the two gestures cannot end up with different ideas of the order.
    func reorder(_ id: String, to destination: Int) {
        guard let index = draft.firstIndex(where: { $0.id == id }),
              draft.indices.contains(destination),
              index != destination
        else { return }
        let moved = draft.remove(at: index)
        draft.insert(moved, at: destination)
    }

    func move(_ id: String, by offset: Int) {
        guard let index = draft.firstIndex(where: { $0.id == id }) else { return }
        reorder(id, to: index + offset)
    }

    /// Reorders the pool so `id` lands where `targetID` sits, pushing the rest along. The list
    /// order is what the next save writes, so a drag must land exactly where the ↑/↓ buttons
    /// would put it — same array, one place that knows how to move a row.
    func move(_ id: String, before targetID: String) {
        guard id != targetID,
              let from = draft.firstIndex(where: { $0.id == id }),
              let target = draft.firstIndex(where: { $0.id == targetID })
        else { return }
        // Dropping a row on another row means "in front of it", which is a destination index.
        reorder(id, to: from < target ? target - 1 : target)
    }

    func togglePin(_ id: String) {
        guard let index = draft.firstIndex(where: { $0.id == id }) else { return }
        draft[index].display.pinned.toggle()
    }

    /// Changes one view's refresh policy in the draft the Views page and the window Save share.
    /// Nothing reaches the file until Save, and the policy rules are checked on that path.
    func updateRefreshPolicy(_ id: String, _ change: (inout ViewRefreshPolicy) -> Void) {
        guard let index = draft.firstIndex(where: { $0.id == id }) else { return }
        change(&draft[index].refreshPolicy)
    }

    func rename(_ id: String, to name: String) {
        guard let index = draft.firstIndex(where: { $0.id == id }), !draft[index].isBuiltin else { return }
        draft[index].name = name
    }

    func delete(_ id: String) {
        guard let view = draft.first(where: { $0.id == id }), !view.isBuiltin else { return }
        draft.removeAll { $0.id == id }
    }

    // MARK: - Editing one view

    /// The view being edited, or nil when the editor is closed. Editing never touches the
    /// store: only `commitEditing` puts the result into the draft, and only Save writes it.
    @Published var editor: SavedViewDraft?
    /// Why the last commit was refused. Shown inside the editor, and it never reaches the file.
    @Published private(set) var editorIssues: [DraftValidationIssue] = []

    func beginNewView(kind: SavedViewKind = .search) {
        beginEditing(SavedViewDraft(kind: kind))
    }

    /// Opens the new-view editor prefilled from a `ghpr://view/import` link. This only fills the
    /// draft: the person still commits and Saves it like any other new view, and Cancel writes
    /// nothing. Returns false while another editor is open, so unsaved typing is never replaced.
    @discardableResult
    func beginImport(_ prefill: SavedViewImportPrefill) -> Bool {
        guard editor == nil else { return false }
        switch prefill {
        case .search(let query, let repository):
            var draft = SavedViewDraft(kind: .search)
            draft.name = uniqueImportName(base: "GitHub Search")
            // The page's repository is part of what the search meant; keep it in the query the
            // editor shows (and the person can still edit or remove before saving).
            draft.query = SavedViewImportURL.searchQuery(query, repository: repository)
            beginEditing(draft)
            return true
        case .milestone(let repository, let number):
            var draft = SavedViewDraft(kind: .milestone, milestoneRepo: repository)
            draft.name = uniqueImportName(base: "Milestone #\(number)")
            draft.milestoneIdentifier = String(number)
            draft.milestoneResolvedFor = SavedViewDraft.milestoneResolutionKey(
                repo: repository,
                identifier: String(number)
            )
            draft.milestoneTitle = nil
            draft.milestoneNumber = nil
            beginEditing(draft)
            // The title comes from GitHub's answer, never from the link: digits alone cannot
            // filter until the milestone has been read.
            resolveMilestoneIfNeeded()
            return true
        }
    }

    /// A name whose slug is free in the saved document and the open draft. The person can rename
    /// it before committing; this only spares them an identifier-taken refusal on Save.
    private func uniqueImportName(base: String) -> String {
        let taken = Set(draftIDs).union(currentDocument?.views.map(\.id) ?? [])
        let limit = SavedViewDefinition.nameLengthRange.upperBound
        func fits(_ name: String) -> Bool {
            let slug = SavedViewsDraftValidator.slug(from: name)
            return !slug.isEmpty && !taken.contains(slug) && name.count <= limit
        }
        if fits(base) { return base }
        var index = 2
        while true {
            let suffix = " \(index)"
            let trimmedBase = String(base.prefix(max(0, limit - suffix.count)))
            let candidate = trimmedBase + suffix
            if fits(candidate) { return candidate }
            index += 1
        }
    }

    func beginEdit(_ id: String) {
        guard let view = draft.first(where: { $0.id == id }), !view.isBuiltin else { return }
        beginEditing(SavedViewDraft(editing: view))
    }

    private func beginEditing(_ draft: SavedViewDraft) {
        // A template's slot and validation only apply to that editor. The drop handler sets them
        // after opening a new editor, and opening any unrelated editor clears both.
        pendingSlot = nil
        templateRequestsOneLabel = false
        editorIssues = []
        preview = nil
        previewNote = nil
        previewUnavailable = false
        milestoneLookup = Self.milestoneLookupState(for: draft)
        milestoneLookupTask?.cancel()
        milestoneLookupTask = nil
        // A repository that came from the saved file is one the person already chose; only a change
        // made in this editor has to be confirmed again.
        let savedRepository = draft.milestoneRepo.trimmingCharacters(in: .whitespacesAndNewlines)
        confirmedMilestoneRepository = savedRepository.contains("/") ? savedRepository : nil
        restoreDirectoryCache(for: draft)
        // The previous draft's preview verdict does not carry over: this editor may be for a view
        // whose profile is perfectly fine, and the notice says otherwise.
        previewTargetMissing = false
        editor = draft
    }

    func cancelEditing() {
        editor = nil
        milestoneLookupTask?.cancel()
        milestoneLookupTask = nil
        milestoneLookup = .idle
        confirmedMilestoneRepository = nil
        editorIssues = []
        preview = nil
        previewNote = nil
        previewUnavailable = false
        previewTargetMissing = false
        // A cancelled template drop must not leave a slot waiting: otherwise the next unrelated
        // new or edited view would land in the slot this one gave up.
        pendingSlot = nil
        templateRequestsOneLabel = false
    }

    /// The preview of the editor's current draft, or nil before one was asked for. It only
    /// reads: no write, no reminder, no request of its own.
    @Published private(set) var preview: SavedViewDraftPreview?
    /// Why the preview is not simply a match count: a milestone nobody has read yet, or a round
    /// that did not cover every open pull request. Shown under the summary, so "0 of 0 fetched,
    /// total unknown" is explained instead of left to look like a broken answer.
    ///
    /// Written together with `preview` — always set on the same line, and cleared together. Two
    /// facts follow from that pairing and the rule in `previewNote(for:definition:)`, and the screen
    /// leans on both: an incomplete preview always has a note, so the warning is never silent; and a
    /// note only appears with a preview, so it can never describe an answer that is gone. Anything
    /// that clears one on its own breaks that — clear both, or the screen will state stale facts.
    @Published private(set) var previewNote: String?
    /// True when this build has no provider, so the page must say so instead of showing 0.
    @Published private(set) var previewUnavailable = false
    /// True when the profile this draft was opened for no longer exists. Distinct from
    /// `previewUnavailable`: this build can preview, but there is no profile left for the result to
    /// belong to — a Save is refused, so a preview would show an outcome that cannot happen.
    @Published private(set) var previewTargetMissing = false

    /// The identifiers the page's draft already uses. Validation reads this beside the saved
    /// document, so a view added but not yet saved still reserves its ID for the next one.
    private var draftIDs: Set<String> {
        Set(draft.map(\.id))
    }

    func requestPreview() {
        guard let editor else { return }
        if requiresMilestoneLookup(editor) { resolveMilestoneIfNeeded() }
        guard case .ok(let definition, _) = SavedViewsDraftValidator.validate(editor, existing: currentDocument, takenIDs: draftIDs) else {
            editorIssues = {
                if case .invalid(let issues) = SavedViewsDraftValidator.validate(editor, existing: currentDocument, takenIDs: draftIDs) { return issues }
                return []
            }()
            preview = nil
            previewNote = nil
            previewUnavailable = false
            previewTargetMissing = false
            return
        }
        // A profile that no longer exists has no future Save to describe, so there is nothing
        // honest to draw. Falling back to the active profile's rules here would show verdicts the
        // Save can never produce — it is refused instead — so this state says "unavailable" rather
        // than quietly previewing someone else's profile.
        let pinned = store.editingProfileDefaults
        if case .missing = pinned {
            preview = nil
            previewNote = nil
            previewUnavailable = false
            previewTargetMissing = true
            return
        }
        previewUnavailable = false
        previewTargetMissing = false
        guard let previewProvider,
              let evaluation = previewProvider(definition, pinned.rules, store.editingProfileContext?.team) else {
            preview = nil
            previewNote = nil
            previewUnavailable = true
            return
        }
        let draftPreview = SavedViewDraftPreview(evaluation: evaluation)
        preview = draftPreview
        previewNote = Self.previewNote(for: draftPreview, definition: definition)
    }

    /// The sentence under the summary. "0 of 0 fetched, total unknown" is a true answer to a
    /// question the person did not ask; these say which reason produced it.
    ///
    /// A title-only milestone view is a permanent state, not a wait: counters are keyed by
    /// `owner/repo#number`, so no refresh will ever produce progress for a view that has no
    /// number. The note says that instead of promising a total later.
    private static func previewNote(for preview: SavedViewDraftPreview, definition: SavedViewDefinition) -> String? {
        if !preview.isComplete {
            return String(localized: "This round did not read every open pull request, so the preview cannot give a total.")
        }
        if definition.kind == .milestone {
            if definition.source.milestone?.number == nil {
                return String(localized: "This view has no milestone number, so delivery progress is not counted. The list is filtered by milestone title.")
            }
            if preview.total == 0 {
                return String(localized: "No tracked pull request in this repository carries this milestone title this round.")
            }
        }
        return nil
    }

    /// True when the draft's milestone field holds a number whose title the editor does not have.
    /// Digits alone cannot filter — filtering compares titles — so this is the one state that
    /// needs a read before the view can mean anything.
    private func requiresMilestoneLookup(_ draft: SavedViewDraft) -> Bool {
        guard draft.kind == .milestone else { return false }
        let identifier = draft.milestoneIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
        guard Int(identifier) != nil else { return false }
        return draft.milestoneResolvedFor != draft.currentMilestoneResolutionKey
            || (draft.milestoneTitle ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Reads one milestone's title by its number, when the field asks for it.
    ///
    /// The answer is written only if the editor still holds the repository and identifier the read
    /// was started for: a person who types `42`, then changes the repository before the answer
    /// lands, must not receive a title from the repository they left.
    func resolveMilestoneIfNeeded() {
        guard let editor, editor.kind == .milestone else { return }
        let identifier = editor.milestoneIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let number = Int(identifier) else {
            milestoneLookupTask?.cancel()
            milestoneLookupTask = nil
            milestoneLookup = .idle
            return
        }
        guard requiresMilestoneLookup(editor) else {
            milestoneLookup = .resolved(number, title: editor.milestoneTitle ?? "")
            return
        }
        guard let resolver = milestoneResolver else {
            milestoneLookup = .failed(
                number,
                message: String(localized: "This build cannot look up milestone numbers. Type the milestone title instead.")
            )
            return
        }
        let repo = editor.milestoneRepo.trimmingCharacters(in: .whitespacesAndNewlines)
        guard repo.split(separator: "/").count == 2 else {
            milestoneLookup = .failed(
                number,
                message: String(localized: "Enter the repository as owner/name before looking up milestone #\(number).")
            )
            return
        }
        if case .lookingUp(let inFlight) = milestoneLookup, inFlight == number { return }
        milestoneLookupTask?.cancel()
        milestoneLookup = .lookingUp(number)
        milestoneLookupTask = Task { @MainActor [weak self] in
            let result = await resolver(repo, number)
            guard !Task.isCancelled, let self else { return }
            guard var current = self.editor,
                  current.kind == .milestone,
                  current.milestoneRepo.trimmingCharacters(in: .whitespacesAndNewlines) == repo,
                  current.milestoneIdentifier.trimmingCharacters(in: .whitespacesAndNewlines) == identifier
            else { return }
            switch result {
            case .success(let title):
                current.milestoneTitle = title
                current.milestoneNumber = number
                current.milestoneResolvedFor = SavedViewDraft.milestoneResolutionKey(
                    repo: repo,
                    identifier: identifier
                )
                self.editor = current
                self.milestoneLookup = .resolved(number, title: title)
                // The refusal this number produced no longer applies.
                self.refreshEditorIssues()
            case .failure(let message):
                self.milestoneLookup = .failed(number, message: message.message)
            }
        }
    }

    /// Re-runs validation after a lookup changed the draft, so a refusal does not outlive its cause.
    private func refreshEditorIssues() {
        guard let editor else { return }
        if case .invalid(let issues) = SavedViewsDraftValidator.validate(
            editor, existing: currentDocument, takenIDs: draftIDs
        ) {
            editorIssues = issues
        } else {
            editorIssues = []
        }
    }

    /// Fills the milestone field from a suggestion. The suggestion is a title, so the binding
    /// becomes title-only: any number an earlier lookup produced belonged to another identifier and
    /// is dropped, and the resolved key moves with the field so `build()` cannot resurrect it.
    func chooseMilestoneSuggestion(_ title: String) {
        guard var current = editor, current.kind == .milestone else { return }
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        current.milestoneIdentifier = trimmed
        current.milestoneTitle = trimmed
        // A suggestion read from GitHub brings its number with it, so picking one records both
        // facts at once. A title that came from the collected pull requests has no number to add.
        let repo = current.milestoneRepo.trimmingCharacters(in: .whitespacesAndNewlines)
        current.milestoneNumber = directoryMilestones(for: repo)
            .first { $0.title.compare(trimmed, options: .caseInsensitive) == .orderedSame }?
            .number
        current.milestoneResolvedFor = SavedViewDraft.milestoneResolutionKey(
            repo: current.milestoneRepo,
            identifier: trimmed
        )
        editor = current
        milestoneLookupTask?.cancel()
        milestoneLookupTask = nil
        milestoneLookup = .idle
        refreshEditorIssues()
    }

    /// What the field says about the number it already holds, for an editor that opens on one.
    private static func milestoneLookupState(for draft: SavedViewDraft) -> MilestoneLookup {
        guard draft.kind == .milestone else { return .idle }
        // The draft decides whether a number is honestly displayable; this only renders it. Reading
        // the field's digits here would announce a `#…` for a title that happens to be a number, or
        // for an answer that belonged to a repository the editor has since changed.
        guard let number = draft.resolvedNumberForDisplay,
              let title = draft.milestoneTitle else { return .idle }
        return .resolved(number, title: title)
    }

    /// Validates the whole draft in one pass and puts the result into the page's draft.
    /// An invalid draft is refused here, before any store call, so the editor can explain
    /// itself without the file being involved at all.
    /// The bar the page's draft implies. The preview and the drag handling both read this, and the
    /// menu bar reads the same adapter, so there is one answer to "which views are in the bar".
    var draftSlots: PinnedSlots {
        PinnedSlotsAdapter.slots(from: draft)
    }

    /// One entry point for every pin change, whether a drag, a button or a keyboard shortcut: the
    /// gesture decides which call, not how the draft is written.
    func pinView(_ id: String, at slot: Int) {
        applySlots(draftSlots.pin(id, at: slot))
    }

    /// Use the same admission and effect for a hover and the actual drop.
    func dropEffect(_ viewID: String, on slot: Int, fromPool: Bool) -> PinnedSlots.DropEffect {
        guard !isReadOnly, viewID != PinnedSlots.allID else { return .none }
        let slots = draftSlots
        if fromPool {
            guard draft.contains(where: { $0.id == viewID && !$0.isHidden }) else { return .none }
        } else {
            guard slots.pinnedViewIDs().contains(viewID) else { return .none }
        }
        return slots.dropEffect(of: viewID, on: slot, fromPool: fromPool)
    }

    @discardableResult
    func dropView(_ viewID: String, on slot: Int, fromPool: Bool) -> Bool {
        guard dropEffect(viewID, on: slot, fromPool: fromPool).changesAnything else { return false }
        applySlots(draftSlots.dropping(viewID, on: slot, fromPool: fromPool))
        return true
    }

    /// Templates are not views until their editor commits; this is only the predicted shape.
    func templateDropEffect(on slot: Int) -> PinnedSlots.DropEffect {
        guard !isReadOnly, slot > 0, slot < PinnedSlots.slotCount else { return .none }
        return draftSlots.pinnedViewIDs().count == PinnedSlots.pinnedCapacity ? .replaces : .inserts
    }

    func unpinSlot(at slot: Int) {
        applySlots(draftSlots.unpin(at: slot))
    }

    func moveSlot(from: Int, to: Int) {
        applySlots(draftSlots.move(from: from, to: to))
    }

    private func applySlots(_ slots: PinnedSlots) {
        draft = PinnedSlotsAdapter.applying(slots, to: draft)
    }

    func commitEditing() {
        guard let editor else { return }
        // A number that has not been looked up cannot be saved as a milestone, so pressing Commit
        // starts the read instead of only refusing: the person is told once what is happening.
        if requiresMilestoneLookup(editor) { resolveMilestoneIfNeeded() }
        // A label template is one label, not a search box: anything that would produce zero or
        // several labels is refused here, so an "empty" label view can never reach the bar.
        if templateRequestsOneLabel {
            let labels = SearchQueryConditions(query: editor.query).labels
            guard labels.count == 1 else {
                editorIssues = [.labelTemplateNeedsOneLabel]
                return
            }
        }
        switch SavedViewsDraftValidator.validate(editor, existing: currentDocument, takenIDs: draftIDs) {
        case .invalid(let issues):
            editorIssues = issues
        case .ok(let definition, _):
            if let index = draft.firstIndex(where: { $0.id == definition.id }) {
                draft[index] = definition
            } else {
                draft.append(definition)
            }
            let created = definition.id
            self.editor = nil
            editorIssues = []
            templateRequestsOneLabel = false
            if let slot = pendingSlot {
                pendingSlot = nil
                dropView(created, on: slot, fromPool: true)
            }
        }
    }

    /// Saves the draft in one store transaction. On a stale draft the file is left alone and
    /// the draft stays on screen, so the user does not lose the edits they just made.
    func save() {
        guard !isReadOnly else { return }
        if let sentence = Self.refreshPolicyRefusal(for: draft, against: saved) {
            errorMessage = sentence
            return
        }
        let before = baseRevision
        do {
            let written = try store.applyViews(draft, expectedRevision: before)
            errorMessage = nil
            // Before the re-read, so the pair names this transaction and nothing that landed after
            // it: the other page moves only if it was based on exactly what this write replaced.
            if let written { onOwnWrite?(before, written) }
            readCatalog()
            // Only after the write succeeded: a failed save leaves the previous views in force, and
            // re-evaluating then would draw a change the user does not have.
            onSaved?()
        } catch SavedViewsStoreError.previewIsStale {
            errorMessage = Self.staleDraftMessage
        } catch {
            errorMessage = Self.describe(error)
        }
    }

    /// The store reports a stable code, so the page shows a sentence instead of a
    /// stringified Swift error.
    private static func describe(_ error: Error) -> String {
        if let storeError = error as? SavedViewsStoreError {
            switch storeError {
            case .readOnly:
                return String(localized: "The saved views file was written by a newer version and is read-only.")
            case .lockUnavailable(let reason):
                return String(localized: "Could not lock the saved views file (\(reason)). Try again.")
            case .fileUnreadable:
                return String(localized: "The saved views file exists but cannot be read, so it was left untouched.")
            case .invalidDraft(let violations):
                return Self.sentence(for: violations)
            default:
                return String(localized: "Saving the views failed: \(String(describing: storeError))")
            }
        }
        return String(localized: "Saving the views failed: \(String(describing: error))")
    }

    /// Each violation already carries a stable case, so the sentence is built from those
    /// rather than from whatever text the store happened to print.
    ///
    /// Shared with the window's transaction, which validates this page's draft before it writes
    /// anything: two spellings of "a view has no name" would drift apart.
    static func sentence(for violations: [SavedViewsDefinitionViolation]) -> String {
        let reasons = violations.map { violation -> String in
            switch violation {
            case .missingName:
                return String(localized: "a view has no name")
            case .nameTooLong(let length):
                return String(localized: "a name is too long (\(length) characters)")
            case .invalidIdentifier(let identifier):
                return String(localized: "\"\(identifier)\" is not a valid identifier")
            case .duplicateIdentifier(let identifier):
                return String(localized: "\"\(identifier)\" is used by two views")
            }
        }
        let list = Set(reasons).sorted().joined(separator: "; ")
        return String(localized: "Nothing was saved: \(list).")
    }
}

@MainActor
struct SettingsWindowSave {
    let views: SettingsViewsModel?
    let team: SettingsTeamMembersModel

    /// Shown when the two pages edit different `profiles.json` files and both have a draft. Not the
    /// stale sentence: nothing moved elsewhere, so Reload is the wrong advice — the person has to
    /// save one page at a time. Only reachable under a DEBUG/test override that points each page at
    /// its own directory; the shipped build has the two pages on one file.
    static let crossFileMessage =
        "These two pages edit different profiles files, so one Save cannot write both. Save each page on its own."

    /// Connects the two pages' `(before, written)` receipts, and only when they write the same
    /// `profiles.json`. Two pages on different files never advance each other's base — even when
    /// the files hold identical bytes and so an identical revision. Both the window's `onAppear`
    /// and the regression tests call this one function, so a test exercises the production wiring
    /// rather than a copy of it.
    static func installReceipts(
        views: SettingsViewsModel?,
        team: SettingsTeamMembersModel,
        profiles: ProfileSettingsModel? = nil
    ) {
        let viewsURL = views?.profilesFileURL
        let teamURL = team.profilesFileURL
        let profilesURL = profiles?.profilesFileURL

        // Installed from `onAppear`, which can run more than once; clearing first stops a second
        // pass from stacking adopters onto the closures.
        views?.onOwnWrite = nil
        team.onOwnWrite = nil
        profiles?.onOwnWrite = nil

        // Every pair is connected only when both pages resolve to the same `profiles.json`. A
        // matching revision is not proof of a shared file, so the file check comes first.
        if let views {
            views.onOwnWrite = { [weak team, weak profiles] before, written in
                if SettingsViewsModel.sameProfilesFile(viewsURL, teamURL) {
                    team?.adoptOwnWrite(from: before, to: written)
                }
                if SettingsViewsModel.sameProfilesFile(viewsURL, profilesURL) {
                    profiles?.adoptOwnWrite(from: before, to: written)
                }
            }
        }
        team.onOwnWrite = { [weak views, weak profiles] before, written in
            if SettingsViewsModel.sameProfilesFile(teamURL, viewsURL) {
                views?.adoptOwnWrite(from: before, to: written)
            }
            if SettingsViewsModel.sameProfilesFile(teamURL, profilesURL) {
                profiles?.adoptOwnWrite(from: before, to: written)
            }
        }
        if let profiles {
            profiles.onOwnWrite = { [weak views, weak team] before, written in
                if SettingsViewsModel.sameProfilesFile(profilesURL, viewsURL) {
                    views?.adoptOwnWrite(from: before, to: written)
                }
                if SettingsViewsModel.sameProfilesFile(profilesURL, teamURL) {
                    team?.adoptOwnWrite(from: before, to: written)
                }
            }
        }
    }

    /// Connects the Team page's committed-roster signal to the round push the window was given, so
    /// saving the roster alone (or a sync that wrote it) recomputes Team Ops from the file's roster
    /// right away. Assigning replaces any previous closure, so a second `onAppear` cannot stack.
    static func installRosterRefresh(
        team: SettingsTeamMembersModel,
        onSavedViewsChanged: (() -> Void)?
    ) {
        team.onRosterCommitted = onSavedViewsChanged
    }

    /// Writes what the window's Save owns. Returns the page to land on when something refused, or
    /// `nil` when the window may close.
    ///
    /// The Views page is asked first, because it is also the page the window falls back to when both
    /// refuse: two refusals stop at the earlier page rather than depending on the order of checks
    /// inside the write.
    func run() -> SettingsTab? {
        guard let views else { return saveRoster() }
        switch views.windowDraft() {
        case .refused:
            return .views
        case .nothingToSave:
            return saveRoster()
        case .ready(let pending):
            guard SettingsViewsModel.sameProfilesFile(views.profilesFileURL, team.profilesFileURL) else {
                return saveOnSeparateFiles()
            }
            guard team.hasChanges else {
                // A clean roster page takes the window's original path: it writes nothing and
                // adopts nothing.
                return views.saveNow() ? nil : .views
            }
            switch team.save(withViews: pending) {
            case .saved(let catalog, let revision):
                if let catalog { views.adoptWindowWrite(catalog, revision: revision) }
                return nil
            case .teamRefused:
                return .team
            case .viewsRefused(let sentence):
                views.report(sentence)
                return .views
            }
        }
    }

    /// The two pages do not write the same file: a legacy standalone `views.json`, or a DEBUG
    /// override that points each page at its own `profiles.json`. Even when those files hold
    /// identical bytes and so an identical revision, they are not one file, so one click never
    /// writes both.
    private func saveOnSeparateFiles() -> SettingsTab? {
        guard views != nil else { return .views }
        // The legacy standalone `views.json` path keeps its original two-step handling.
        if views?.profilesFileURL == nil {
            guard views?.saveNow() == true else { return .views }
            return saveRoster()
        }
        // Two different `profiles.json` files: saving both at once would write two places from one
        // click, so refuse the whole click and keep both drafts. Saving one page on its own still
        // reaches that page's own file.
        if team.hasChanges {
            views?.report(Self.crossFileMessage)
            return .views
        }
        return views?.saveNow() == true ? nil : .views
    }

    /// The roster page alone, for the clicks that never opened a Views draft.
    private func saveRoster() -> SettingsTab? {
        guard team.hasChanges else { return nil }
        return team.save() ? nil : .team
    }
}

/// Keeps the Views draft from being thrown away without a word.
///
/// The page owns the draft, the window owns the buttons, so the two need one place that answers
/// "is this dirty?" and "where was the user going?". Answers are kept here rather than in the
/// window because they have to survive the confirmation sheet opening and closing.
final class SettingsViewsLeaveGuard: ObservableObject {
    /// Where the user tried to go. Empty means no question is open.
    enum Destination: Equatable {
        case tab(SettingsTab)
        case close
    }

    enum Answer: Equatable {
        case save
        case discard
        case cancel
    }

    /// The page that knows what is dirty. A stored copy would go stale the moment the editor is
    /// opened without typing, so the guard asks rather than remembers.
    var isDirty: () -> Bool = { false }

    @Published private(set) var pendingDestination: Destination?

    var hasUnsavedChanges: Bool { isDirty() }

    /// Records where the user wanted to go. Returns whether the question has to be asked.
    @discardableResult
    func requestLeave(to destination: Destination) -> Bool {
        guard isDirty() else { return false }
        pendingDestination = destination
        return true
    }

    /// Takes the answer and returns where the user may now go, or `nil` when they chose to stay.
    func answer(_ answer: Answer) -> Destination? {
        let destination = pendingDestination
        pendingDestination = nil
        switch answer {
        case .cancel:
            return nil
        case .save, .discard:
            return destination
        }
    }
}

struct SettingsViewsSection: View {
    /// Owned by the Settings window, not by this page: a draft has to outlive a tab switch, and the
    /// window's own Save and close button have to reach the same model.
    @ObservedObject var model: SettingsViewsModel
    var isProfileTransaction = false
    var recommendedViewsContext: RecommendedViews.Context? = nil

    @ViewBuilder
    var body: some View {
        if isProfileTransaction {
            content
        } else {
            Section("Saved Views") {
                content
            }
        }
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: 14) {
            if let title = model.editingProfileTitle {
                Label("Editing profile: \(title)", systemImage: "person.crop.circle")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("settings-views-editing-profile")
            }
            if model.isReadOnly {
                Text("This file was written by a newer version of the app, so the views cannot be edited here.")
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("settings-views-read-only")
            }
            if let problem = model.loadProblem, !model.isReadOnly {
                Text("Started with the built-in views: \(problem)")
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("settings-views-load-problem")
            }

            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("Menu Bar Preview")
                        .font(.headline)
                    Spacer(minLength: 8)
                    Button("Apply Recommended Views") {
                        if let recommendedViewsContext {
                            model.applyRecommendedViews(context: recommendedViewsContext)
                        } else {
                            model.applyRecommendedViews()
                        }
                    }
                    .disabled(model.isReadOnly)
                    .help("Update this profile's draft with recommended menu bar views")
                    .accessibilityIdentifier("settings-views-apply-recommended")
                }
                pinnedPreview
            }

            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .firstTextBaseline) {
                    Text("Views Library")
                        .font(.headline)
                    Spacer(minLength: 8)
                    Menu {
                        Button {
                            model.beginNewView(kind: .search)
                        } label: {
                            Label("New Search View", systemImage: "line.3.horizontal.decrease.circle")
                        }
                        .accessibilityIdentifier("settings-views-new-search")
                        Button {
                            model.beginNewView(kind: .milestone)
                        } label: {
                            Label("New Milestone View", systemImage: "flag")
                        }
                        .accessibilityIdentifier("settings-views-new-milestone")
                    } label: {
                        Label("New View…", systemImage: "plus")
                    }
                    .disabled(model.isReadOnly)
                    .accessibilityIdentifier("settings-views-new-menu")
                }

                libraryGroup(
                    title: "Built-in",
                    emptyText: "No built-in views",
                    identifier: "settings-views-pool-builtin",
                    views: model.draft.filter(\.isBuiltin)
                )
                libraryGroup(
                    title: "Custom",
                    emptyText: "No custom views",
                    identifier: "settings-views-pool-custom",
                    views: model.draft.filter { !$0.isBuiltin }
                )
            }

            if !isProfileTransaction {
                HStack {
                    Button("Save") { model.save() }
                        .accessibilityIdentifier("settings-views-save")
                        .disabled(!model.hasChanges || model.isReadOnly)
                    Button("Cancel") { model.cancel() }
                        .accessibilityIdentifier("settings-views-cancel")
                        .disabled(!model.hasChanges)
                    Button("Reload") { model.reload() }
                        .help("Read the saved views again and discard the draft")
                        .accessibilityIdentifier("settings-views-reload")
                }
            }
            if let error = model.errorMessage {
                Text(error).foregroundStyle(.red)
                    .accessibilityIdentifier("settings-views-error")
            }
            if model.editor != nil {
                SettingsViewEditor(model: model)
                    .padding(.top, 2)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func libraryGroup(
        title: LocalizedStringKey,
        emptyText: LocalizedStringKey,
        identifier: String,
        views: [SavedViewDefinition]
    ) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.secondary)
                .accessibilityIdentifier(identifier)
            if views.isEmpty {
                Text(emptyText)
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                    .frame(maxWidth: .infinity, minHeight: 28, alignment: .leading)
            } else {
                ForEach(views, id: \.id) { view in
                    row(view)
                }
            }
        }
    }

    /// Drop a pinned rail item here to remove it from the menu bar without changing library order.
    private var unpinDropTarget: some View {
        HStack(spacing: 6) {
            Image(systemName: "rectangle.slash")
            Text("Drag a pinned view here to remove it from the menu bar")
                .font(.caption)
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, minHeight: 30, alignment: .leading)
        .padding(.horizontal, 10)
        .background(
            RoundedRectangle(cornerRadius: 7)
                .strokeBorder(.secondary.opacity(0.4), style: StrokeStyle(lineWidth: 1, dash: [4]))
        )
        .accessibilityIdentifier("settings-views-drop-out")
        .dropDestination(for: String.self) { dropped, _ in
            guard !model.isReadOnly else { return false }
            var removed = false
            for payload in dropped {
                guard let id = SettingsViewsDrop.viewToUnpin(payload) else { continue }
                if let slot = model.draftSlots.slot(of: id) {
                    model.unpinSlot(at: slot)
                    removed = true
                }
            }
            return removed
        }
    }

    private var sectionDescription: String {
        model.isReadOnly
            ? String(localized: "Views are read-only in this version.")
            : String(localized: "Drag rows to reorder. Drag a view to the preview to pin it.")
    }

    private func ruleSummary(for view: SavedViewDefinition) -> String {
        let kind: String
        let rule: String
        switch view.kind {
        case .builtin:
            kind = String(localized: "Built-in")
            rule = builtinSummary(for: view)
        case .search:
            kind = view.scope == .teamImported ? String(localized: "Team search") : String(localized: "Search")
            let query = view.source.query?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            rule = query.isEmpty ? String(localized: "All open pull requests") : query
        case .milestone:
            kind = String(localized: "Milestone")
            if let milestone = view.source.milestone {
                rule = [milestone.repo, milestone.title].filter { !$0.isEmpty }.joined(separator: " · ")
            } else {
                rule = String(localized: "Milestone not configured")
            }
        }
        return [kind, rule].filter { !$0.isEmpty }.joined(separator: " · ")
    }

    private func builtinSummary(for view: SavedViewDefinition) -> String {
        switch view.id {
        case BuiltinViews.authoredID: return String(localized: "Pull requests you opened")
        case BuiltinViews.reviewRequestedID: return String(localized: "Waiting for your review")
        case BuiltinViews.mentionsID: return String(localized: "Pull requests mentioning you")
        case BuiltinViews.blockedID: return String(localized: "Pull requests with blockers")
        case BuiltinViews.readyID: return String(localized: "Ready to merge")
        case BuiltinViews.ciFailingID: return String(localized: "Pull requests with failing CI")
        case BuiltinViews.unassignedID: return String(localized: "Team pull requests without an owner")
        case BuiltinViews.draftsID: return String(localized: "Draft pull requests")
        case BuiltinViews.milestonesID: return String(localized: "Open pull requests by milestone")
        default: return view.scope == .teamImported ? String(localized: "Imported team view") : String(localized: "Built-in view")
        }
    }

    /// The menu bar preview draws the same 400pt rail and draft drop model used by the app.
    private var pinnedPreview: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(sectionDescription)
                .font(.caption)
                .foregroundStyle(.secondary)
                .accessibilityIdentifier("settings-views-preview-note")
            HStack {
                Spacer(minLength: 0)
                SavedViewsFilterRail(
                    items: railItems,
                    selection: nil,
                    isPreview: true,
                    isEnabled: !model.isReadOnly,
                    onSelect: { _ in },
                    onToggleNumber: { _ in },
                    keyHint: { id in
                        model.draftSlots.slot(of: id).map { $0 + 1 }
                    },
                    drag: RailDragSupport(
                        canDrag: { index in index > 0 },
                        payload: { index in
                            let occupants = model.draftSlots.occupants
                            guard index < occupants.count else { return "" }
                            switch occupants[index] {
                            case .view(let id), .unknown(let id):
                                return SavedViewsRail.DragPayload.encode(id, from: .bar)
                            case .fixed, .empty:
                                return ""
                            }
                        },
                        effect: { index, payload in
                            let split = SavedViewsRail.DragPayload.split(payload)
                            guard split.origin == .bar || split.origin == .pool else { return .none }
                            return model.dropEffect(
                                split.id,
                                on: index,
                                fromPool: split.origin == .pool
                            )
                        },
                        drop: { index, payload in
                            let split = SavedViewsRail.DragPayload.split(payload)
                            guard split.origin == .bar || split.origin == .pool else { return false }
                            return model.dropView(
                                split.id,
                                on: index,
                                fromPool: split.origin == .pool
                            )
                        }
                    )
                )
                .frame(width: 400)
                .accessibilityIdentifier("settings-views-preview")
                Spacer(minLength: 0)
            }
            .frame(maxWidth: .infinity)
            unpinDropTarget
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(
            Color(nsColor: .underPageBackgroundColor),
            in: RoundedRectangle(cornerRadius: 11, style: .continuous)
        )
    }

    private var railItems: [SavedViewsRailItem] {
        SavedViewsRail.items(
            slots: model.draftSlots,
            isPreview: true,
            title: { id in
                // The fixed cell's id never appears in the draft, so it has no definition to look up.
                if id == PinnedSlots.allID {
                    return String(localized: "All")
                }
                guard let view = model.draft.first(where: { $0.id == id }) else { return id }
                if view.isBuiltin, let key = view.titleKey {
                    return NSLocalizedString(key, comment: "Saved view name")
                }
                return view.name
            },
            // The page has no evaluation of its own, so it reports "unknown" rather than zero:
            // a number the page invents would be a claim about data it never read.
            reading: { _ in nil },
            isSubFilterOn: { _ in false }
        )
    }

    private func pinTitle(_ view: SavedViewDefinition) -> LocalizedStringKey {
        view.display.pinned ? "Unpin" : "Pin"
    }

    private func pinHelp(_ view: SavedViewDefinition) -> LocalizedStringKey {
        view.display.pinned ? "Remove from the menu bar order" : "Pin to the menu bar order"
    }

    @ViewBuilder
    private func row(_ view: SavedViewDefinition) -> some View {
        let shortcut = model.shortcuts[view.id]
        let slot = model.draftSlots.slot(of: view.id)
        HStack(spacing: 8) {
            // Six dots, laid out in SwiftUI so the grip keeps the same shape on every macOS version.
            VStack(spacing: 2) {
                ForEach(0..<3, id: \.self) { _ in
                    HStack(spacing: 2) {
                        ForEach(0..<2, id: \.self) { _ in
                            Circle().fill(.secondary).frame(width: 2.5, height: 2.5)
                        }
                    }
                }
            }
            .frame(width: 12)
            .contentShape(Rectangle())
            .help("Drag to reorder, or drag onto the menu bar to pin")
            .accessibilityIdentifier("settings-view-grip-\(view.id)")
            Image(systemName: view.icon ?? "bookmark")
                .foregroundStyle(.secondary)
                .frame(width: 18)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    if view.isBuiltin {
                        // Built-in titles are product names: the page renders the localisation key
                        // rather than the name stored in the file.
                        Text(LocalizedStringKey(view.titleKey ?? view.name))
                            .lineLimit(1)
                    } else {
                        TextField("Name", text: Binding(
                            get: { model.draft.first { $0.id == view.id }?.name ?? view.name },
                            set: { model.rename(view.id, to: $0) }
                        ), prompt: Text("e.g. Release blockers"))
                        .textFieldStyle(.plain)
                        .lineLimit(1)
                        .disabled(model.isReadOnly)
                    }
                    if let slot {
                        Text("Slot \(slot + 1)")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(
                                Capsule().fill(Color.secondary.opacity(0.14))
                            )
                            .accessibilityIdentifier("settings-view-slot-\(view.id)")
                    }
                    if let shortcut {
                        Text("⌘\(shortcut)")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .accessibilityIdentifier("settings-view-shortcut-\(view.id)")
                    }
                }
                Text(ruleSummary(for: view))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Spacer(minLength: 4)
            Button(pinTitle(view)) { model.togglePin(view.id) }
                .help(pinHelp(view))
                .disabled(model.isReadOnly)
            Button { model.move(view.id, by: -1) } label: { Image(systemName: "chevron.up") }
                .help("Move up")
                .accessibilityLabel("Move \(view.name) up")
                .accessibilityIdentifier("settings-view-move-up-\(view.id)")
                .disabled(model.isReadOnly || model.draft.first?.id == view.id)
            Button { model.move(view.id, by: 1) } label: { Image(systemName: "chevron.down") }
                .help("Move down")
                .accessibilityLabel("Move \(view.name) down")
                .accessibilityIdentifier("settings-view-move-down-\(view.id)")
                .disabled(model.isReadOnly || model.draft.last?.id == view.id)
            if !view.isBuiltin {
                // The editor is the only place a query or milestone can change, so a committed
                // view needs a way back into it short of deleting and recreating the row.
                Button { model.beginEdit(view.id) } label: { Image(systemName: "pencil") }
                    .help("Edit this view")
                    .accessibilityLabel("Edit \(view.name)")
                    .accessibilityIdentifier("settings-view-edit-\(view.id)")
                    .disabled(model.isReadOnly)
                Button { model.delete(view.id) } label: { Image(systemName: "trash") }
                    .help("Delete this view")
                    .accessibilityLabel("Delete \(view.name)")
                    .accessibilityIdentifier("settings-view-delete-\(view.id)")
                    .disabled(model.isReadOnly)
            }
        }
        .frame(height: 32)
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(Color(nsColor: .controlBackgroundColor))
        )
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("settings-view-row-\(view.id)")
        // The origin in the payload marks this as a row being reordered, so the "drop here to
        // unpin" area can tell it apart from a cell dragged off the menu bar.
        .onDrag { NSItemProvider(object: SettingsViewsDrop.poolPayload(view.id) as NSString) }
        .dropDestination(for: String.self) { dropped, _ in
            guard !model.isReadOnly else { return false }
            for payload in dropped {
                guard let id = SettingsViewsDrop.viewToMove(payload) else { continue }
                model.move(id, before: view.id)
            }
            return true
        }
    }
}


/// Previews a UI test can ask for without any app wiring. Debug only: each mode is a real
/// evaluation shape of the draft's own definition, so the page still renders what it would
/// in production for that data.
#if DEBUG
enum SettingsPreviewFixture {
    static func preview(mode: String, for definition: SavedViewDefinition) -> SavedViewEvaluation? {
        let count: Int
        var membershipKnown = true
        var incompleteSources: [String] = []
        switch mode {
        case "3of5":
            count = 5
        case "membershipUnknown":
            count = 0
            membershipKnown = false
        case "sourcesUnreadable":
            count = 2
            incompleteSources = ["authored"]
        default:
            return nil
        }
        let prs = (1...max(count, 1)).prefix(count).map { number in
            SavedViewEvaluationPR(
                repository: "sampleorg/client",
                number: number,
                title: "PR \(number)",
                authorLogin: nil,
                url: URL(string: "https://github.com/sampleorg/client/pull/\(number)")!,
                stageRaw: "open",
                actorRaw: "reviewer",
                blockers: [],
                updatedAt: Date(timeIntervalSince1970: 0),
                mergedAt: nil
            )
        }
        return SavedViewEvaluation(
            id: definition.id,
            name: definition.name,
            kind: definition.kind.rawValue,
            scope: definition.scope.rawValue,
            isPinned: definition.display.pinned,
            isHidden: false,
            lastSyncedAt: nil,
            prs: Array(prs),
            membershipKnown: membershipKnown,
            progress: nil,
            incompleteSources: incompleteSources
        )
    }
}
#endif

/// The editor for one view. It edits a copy: nothing here touches the store, and closing it
/// without committing leaves both the page's draft and `views.json` as they were.
private struct SettingsViewEditor: View {
    @ObservedObject var model: SettingsViewsModel
    /// A click on the name field does not make it the first responder, while a click on the
    /// fields below it does, so the editor hands the field focus when it appears: the field
    /// the user came for is the field they type into.
    @FocusState private var nameHasFocus: Bool
    var body: some View {
        if let draft = model.editor {
            VStack(alignment: .leading, spacing: 16) {
                Group {
                    if let existingID = draft.existingID {
                        Text("Edit \(existingID)")
                    } else {
                        Text("New view")
                    }
                }
                .font(.headline)

                Text("Fields marked * are required.")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                fieldRow("Name", required: true) {
                    TextField("e.g. Release blockers", text: binding(\.name, fallback: ""))
                        .textFieldStyle(.roundedBorder)
                        .focused($nameHasFocus)
                        .accessibilityIdentifier("settings-view-editor-name")
                }

                Picker("Kind", selection: binding(\.kind, fallback: .search)) {
                    Text("Search").tag(SavedViewKind.search)
                    Text("Milestone").tag(SavedViewKind.milestone)
                }
                .pickerStyle(.segmented)
                .accessibilityIdentifier("settings-view-editor-kind")

                Divider()

                switch draft.kind {
                case .search:
                    fieldRow("Query", required: true) {
                        TextField("e.g. is:pr is:open label:bug", text: binding(\.query, fallback: ""))
                            .textFieldStyle(.roundedBorder)
                            .accessibilityIdentifier("settings-view-editor-query")
                    }
                    // The same query seen as conditions. Both directions write through the one
                    // raw string, so what the user typed and what the form shows never diverge.
                    Picker("State", selection: conditionsBinding(\.state, fallback: nil)) {
                        Text("Any").tag(SearchQueryConditions.State?.none)
                        Text("Open").tag(SearchQueryConditions.State?.some(.open))
                        Text("Closed").tag(SearchQueryConditions.State?.some(.closed))
                    }
                    .pickerStyle(.segmented)
                    .accessibilityIdentifier("settings-view-editor-state")
                    Toggle("Assigned to me", isOn: conditionsBinding(\.assignedToViewer, fallback: false))
                        .accessibilityIdentifier("settings-view-editor-assignee")
                    Toggle("Review requested from me",
                           isOn: conditionsBinding(\.reviewRequestedFromViewer, fallback: false))
                        .accessibilityIdentifier("settings-view-editor-review-requested")
                case .milestone:
                    // Two fields, one stored fact: the binding is still `owner/name`. The
                    // organization comes first because every list below it hangs off it, and the
                    // repository field stays disabled until it is answered rather than offering
                    // every repository the app has ever seen.
                    fieldRow("Organization", required: true,
                             hint: "Pick the organization first: the repository and milestone lists narrow to it.") {
                        CandidateField(
                            prompt: "org (e.g. SampleOrg)",
                            text: Binding(
                                get: { model.milestoneOrganization },
                                set: { model.setMilestoneOrganization($0) }
                            ),
                            candidates: model.milestoneOrganizationSuggestions,
                            identifier: "settings-view-editor-milestone-org"
                        )
                    }
                    // The list under the field is what the app has seen. This asks GitHub for the
                    // organizations the account actually belongs to — once, when pressed, never on
                    // a keystroke.
                    if model.canRefreshDirectories {
                        HStack(spacing: 8) {
                            Button {
                                model.refreshDirectoryOrganizations()
                            } label: {
                                Label("Refresh organizations", systemImage: "arrow.clockwise")
                            }
                            .controlSize(.small)
                            .disabled(model.directoryBusy)
                            .accessibilityIdentifier("settings-view-editor-milestone-refresh-orgs")
                            Spacer(minLength: 0)
                        }
                    }
                    fieldRow("Repository", required: true) {
                        CandidateField(
                            prompt: "repository (e.g. sample-repo)",
                            text: Binding(
                                get: { model.milestoneRepositoryName },
                                set: { model.setMilestoneRepositoryName($0) }
                            ),
                            candidates: model.milestoneRepositorySuggestions,
                            identifier: "settings-view-editor-milestone-repo",
                            isEnabled: !model.milestoneOrganization
                                .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                            disabledExplanation: "Choose an organization first.",
                            submit: { model.confirmMilestoneRepository() },
                            onChoose: { _ in model.confirmMilestoneRepository() },
                            focusChanged: { focused in
                                // Leaving the field is the person saying "this is the repository":
                                // only then is it safe to offer or look up its milestones.
                                guard !focused else { return }
                                model.confirmMilestoneRepository()
                            }
                        )
                    }
                    // One field, because "which milestone" is one choice: GitHub's number and the
                    // title people know it by name the same thing, and asking for both invited a
                    // number to be typed into a text role (or the reverse).
                    fieldRow("Milestone (title or number)", required: true,
                             hint: "Type the milestone title, e.g. aigw-2.4.1, or GitHub's number, e.g. 42.") {
                        CandidateField(
                            prompt: "aigw-2.4.1 or 42",
                            text: binding(\.milestoneIdentifier, fallback: ""),
                            candidates: model.milestoneSuggestions,
                            identifier: "settings-view-editor-milestone",
                            isEnabled: !model.milestoneOrganization
                                .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                            disabledExplanation: "Choose an organization and repository first.",
                            submit: {
                                // The keyboard path only asks once the repository is the one the
                                // person settled on; Save still resolves what the draft holds.
                                guard model.isMilestoneRepositoryConfirmed else { return }
                                model.resolveMilestoneIfNeeded()
                            },
                            // Picking a suggestion records that title. A title can be a year or a
                            // build number ("2026"), and the Return path would read it as GitHub's
                            // milestone number instead.
                            onChoose: { title in model.chooseMilestoneSuggestion(title) },
                            focusChanged: { focused in
                                // Leaving the field starts the number lookup, so nobody has to
                                // discover that pressing Commit first is what starts it.
                                guard !focused, model.isMilestoneRepositoryConfirmed else { return }
                                model.resolveMilestoneIfNeeded()
                            }
                        )
                    }
                    milestoneLookupStatus
                    if model.canRefreshDirectories {
                        HStack(spacing: 8) {
                            Button {
                                model.refreshDirectoryMilestones()
                            } label: {
                                Label("Refresh open milestones", systemImage: "arrow.clockwise")
                            }
                            .controlSize(.small)
                            .disabled(model.directoryBusy || !model.isMilestoneRepositoryConfirmed)
                            .help("Reads this repository's open milestones. Closed milestones are never listed: a view keeps collecting new pull requests.")
                            .accessibilityIdentifier("settings-view-editor-milestone-refresh")
                            Spacer(minLength: 0)
                        }
                        if let notice = model.directoryNotice {
                            Text(notice)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                                .accessibilityIdentifier("settings-view-editor-milestone-directory-notice")
                        }
                    }
                    milestoneSuggestionRow
                    // "Count merged pull requests" and "Additional query" are not drawn: nothing in
                    // the local milestone filter reads them, so a control here would look like it
                    // did something. The values still travel through the draft, so an existing
                    // view keeps them across a rename or a title change.
                case .builtin:
                    EmptyView()
                }

                Divider()

                ForEach(model.editorIssues, id: \.code) { issue in
                    Text(issue.message)
                        .font(.callout)
                        .foregroundStyle(.red)
                        .accessibilityIdentifier("settings-view-editor-issue-\(issue.code)")
                }

                HStack(spacing: 10) {
                    Button("Commit") { model.commitEditing() }
                        .accessibilityIdentifier("settings-view-editor-commit")
                    Button("Cancel") { model.cancelEditing() }
                        .accessibilityIdentifier("settings-view-editor-cancel")
                    Button("Preview") { model.requestPreview() }
                        .accessibilityIdentifier("settings-view-editor-preview")
                }

                if model.previewUnavailable {
                    Text("A preview is not available in this build.")
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("settings-view-preview-unavailable")
                }
                if model.previewTargetMissing {
                    Text("The profile this view belongs to no longer exists, so it cannot be saved or previewed.")
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("settings-view-preview-target-missing")
                }
                if let preview = model.preview {
                    Text(preview.summary)
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("settings-view-preview-summary")
                    if let note = model.previewNote {
                        Text(note)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            // One explanation, not two: when the answer is incomplete this line *is*
                            // the warning, so it carries the incomplete identifier. A note beside a
                            // complete answer is only an explanation, and keeps its own identifier.
                            // The identifier encodes *whether the answer is complete*, not what the
                            // sentence says — the same text can legitimately appear under either
                            // name, so do not "unify" these two back into one.
                            .accessibilityIdentifier(preview.isComplete
                                ? "settings-view-preview-note"
                                : "settings-view-preview-incomplete")
                    }
                    ForEach(Array(preview.shown.enumerated()), id: \.offset) { index, pr in
                        Text(verbatim: "\(pr.repository)#\(pr.number) \(pr.title)")
                            .accessibilityIdentifier("settings-view-preview-row-\(index)")
                    }
                    // Fallback, not dead weight: a note exists for every incomplete answer today, so
                    // this branch does not render. It stays so that an incomplete preview can never
                    // end up silent if the note rule changes.
                    if !preview.isComplete, model.previewNote == nil {
                        Text("This list may be incomplete.")
                            .foregroundStyle(.secondary)
                            .accessibilityIdentifier("settings-view-preview-incomplete")
                    }
                }
            }
            .task {
                // The form lays the editor out after the first pass; focusing any earlier is
                // dropped on the floor. This is the delay that makes the field take focus.
                do {
                    try await Task.sleep(nanoseconds: 80_000_000)
                } catch {
                    return
                }
                guard !Task.isCancelled else { return }
                nameHasFocus = true
            }
        }
    }

    /// One labelled input. The border is the point: an unstyled field inside a Form reads as text
    /// on the page, so the person cannot see where typing goes or that a field is waiting for them.
    private func fieldRow<Content: View>(
        _ label: LocalizedStringKey,
        required: Bool = false,
        hint: LocalizedStringKey? = nil,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 4) {
                Text(label)
                    .font(.subheadline)
                    .fontWeight(.medium)
                if required {
                    Text("*")
                        .font(.subheadline)
                        .foregroundStyle(.red)
                } else {
                    Text("Optional")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            content()
                .frame(maxWidth: .infinity)
            if let hint {
                Text(hint)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    /// What the milestone lookup is doing, said where the number was typed. Silence here would
    /// leave the person guessing why Commit keeps refusing a number that looks fine.
    @ViewBuilder private var milestoneLookupStatus: some View {
        switch model.milestoneLookup {
        case .idle:
            EmptyView()
        case .lookingUp(let number):
            Text("Looking up milestone #\(number)…")
                .font(.caption)
                .foregroundStyle(.secondary)
                .accessibilityIdentifier("settings-view-editor-milestone-looking-up")
        case .resolved(let number, let title):
            Text("Milestone #\(number) is “\(title)”.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .accessibilityIdentifier("settings-view-editor-milestone-resolved")
        case .failed(_, let message):
            Text(message)
                .font(.callout)
                .foregroundStyle(.red)
                .accessibilityIdentifier("settings-view-editor-milestone-lookup-failed")
        }
    }

    /// Where the field's suggestions come from, in one sentence. It used to be a second copy of
    /// the same titles as link buttons; now the field itself offers them, so only the provenance
    /// stays — a repository with nothing collected simply shows no sentence.
    @ViewBuilder private var milestoneSuggestionRow: some View {
        if !model.milestoneSuggestions.isEmpty {
            Text("Suggestions come from this repository's collected pull requests.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .accessibilityIdentifier("settings-view-editor-milestone-suggestion-source")
        }
    }

    /// A binding into the query's conditions: setting one rewrites the raw query, so the text
    /// field above and these controls always describe the same query.
    private func conditionsBinding<Value>(
        _ keyPath: WritableKeyPath<SearchQueryConditions, Value>,
        fallback: Value
    ) -> Binding<Value> {
        Binding(
            get: { SearchQueryConditions(query: model.editor?.query ?? "")[keyPath: keyPath] },
            set: { newValue in
                guard var draft = model.editor else { return }
                var conditions = SearchQueryConditions(query: draft.query)
                conditions[keyPath: keyPath] = newValue
                draft.query = conditions.query
                model.editor = draft
            }
        )
    }

    /// Writes through to the model's editor, so the page keeps a single copy of the draft.
    private func binding<Value>(_ keyPath: WritableKeyPath<SavedViewDraft, Value>, fallback: Value) -> Binding<Value> {
        Binding(
            get: { model.editor?[keyPath: keyPath] ?? fallback },
            set: { model.editor?[keyPath: keyPath] = $0 }
        )
    }
}
