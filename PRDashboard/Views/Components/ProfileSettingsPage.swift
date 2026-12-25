import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// The editable copy of a profile the form shows.
///
/// A value type on purpose: "are there unsaved edits" is `form != savedForm`, and a failed save
/// keeps exactly this value so nothing the person typed is lost.
struct ProfileFormDraft: Equatable {
    var id: String = ""
    var name: String = ""
    var kind: ProfileKind = .personal
    var icon: String = ""
    var accent: String = ""
    var notificationMode: NotificationMode = .normal
    /// Comma- or space-separated logins, as typed. Only a new team profile uses it.
    var members: String = ""
    /// The view catalog this new profile would be created with once a recommended preset has been
    /// applied. Nil until an explicit Apply: a profile nobody asked to preset keeps the built-in
    /// default catalog it has always been created with.
    var views: [SavedViewDefinition]?

    init() {}

    init(profile: Profile) {
        id = profile.id
        name = profile.name
        kind = profile.kind
        icon = profile.icon ?? ""
        accent = profile.accent ?? ""
        notificationMode = profile.notificationMode
        members = profile.teamContext?.members.map(\.login).joined(separator: ", ") ?? ""
    }

    static func parseMembers(_ text: String) -> [String] {
        text.split(whereSeparator: { ", \n\t".contains($0) })
            .map { String($0).trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }

    /// What the store is asked to write. Fields the form leaves blank stay `nil` rather than empty
    /// strings: an empty accent is "automatic", which `ProfileAccentAssignment` turns into a
    /// colour that avoids the rest of the list.
    func asProfileDraft() -> ProfileDraft {
        let trimmedIcon = icon.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedAccent = accent.trimmingCharacters(in: .whitespacesAndNewlines)
        return ProfileDraft(
            id: id.trimmingCharacters(in: .whitespacesAndNewlines),
            name: name.trimmingCharacters(in: .whitespacesAndNewlines),
            kind: kind,
            icon: trimmedIcon.isEmpty ? nil : trimmedIcon,
            accent: trimmedAccent.isEmpty ? nil : trimmedAccent,
            notificationMode: notificationMode,
            members: Self.parseMembers(members),
            views: views
        )
    }
}

/// The Settings → Profiles page on its own: the profile list, a create/edit form, and package import
/// and export.
///
/// Every write goes through the same `ProfileStore` entry points the CLI uses — `createProfile`,
/// `updateProfile`, `importProfile`, `exportPackage` — so the page cannot invent its own rules. The
/// form keeps the revision it read; a save that meets a newer file is refused and the draft stays.
@MainActor
final class ProfileSettingsModel: ObservableObject {
    @Published private(set) var profiles: [Profile] = []
    @Published private(set) var activeProfileID: String = ""
    /// Why the profiles file could not be read cleanly, when it could not.
    @Published private(set) var problem: String?
    /// Safe repairs and recoveries the store applied in memory, such as a dangling active id
    /// falling back to the first profile. Shown so the person can see why Settings opened oddly
    /// and choose an active profile.
    @Published private(set) var diagnostics: [String] = []
    /// The outcome of the last save, import or export.
    @Published private(set) var message: String?
    /// The open form, or `nil` for the list.
    @Published private(set) var form: ProfileFormDraft?
    /// The profile the form edits; `nil` while creating a new one.
    @Published private(set) var editingID: String?

    private var currentRevision: UInt64 = 0
    private var savedForm: ProfileFormDraft?
    /// The revision the open form was built on. It only moves when a new form opens — never on a
    /// refresh, so a conflict cannot be replayed onto a file the person has not seen.
    private var formRevision: UInt64 = 0
    private let store: ProfileStore

    /// The `profiles.json` this page writes, for proving the Settings window's pages share a file.
    var profilesFileURL: URL? { store.fileURL }

    /// Called once this page's own write has committed, with the revision that write replaced and
    /// the one it produced. The window's other pages write the same file; handing them this pair
    /// keeps their drafts from looking stale after a write the person just made here.
    var onOwnWrite: ((_ before: UInt64, _ written: UInt64) -> Void)?

    /// Moves this page's base onto a revision the same window wrote, and only when the page is
    /// based on the revision that write replaced. Any other base means something this page never
    /// saw also moved the file, and the next save still has to be refused as stale.
    func adoptOwnWrite(from before: UInt64, to written: UInt64) {
        if currentRevision == before { currentRevision = written }
        if formRevision == before { formRevision = written }
    }

    /// Handed the document that was just written, so the app adopts the same bytes the store
    /// committed (the panel's accent bar, the status menu's list) instead of re-reading a file that
    /// may have moved on since.
    var adoptCommittedProfiles: ((ProfilesDocument) -> Void)?
    /// Injected so the file panels can be replaced in tests.
    var chooseImportFile: (() -> URL?)?
    var chooseExportFile: ((String) -> URL?)?

    init(store: ProfileStore? = nil, adoptCommittedProfiles: ((ProfilesDocument) -> Void)? = nil) {
        self.store = store ?? Self.defaultStore()
        self.adoptCommittedProfiles = adoptCommittedProfiles
    }

    private static func defaultStore() -> ProfileStore {
        #if DEBUG
        if let path = ProcessInfo.processInfo.environment["GHPR_PROFILES_DIR"], !path.isEmpty {
            return ProfileStore(directory: URL(fileURLWithPath: path, isDirectory: true))
        }
        #endif
        return ProfileStore()
    }

    // MARK: - Reading

    func reload() {
        adopt(store.snapshot())
    }

    private func adopt(_ snapshot: ProfilesSnapshot) {
        profiles = snapshot.document.profiles
        activeProfileID = snapshot.document.activeProfileID
        currentRevision = snapshot.revision
        problem = snapshot.problem.map(Self.describe(problem:))
        diagnostics = snapshot.diagnostics.map(\.message)
    }

    /// Called when the page is entered. The list is re-read so a profile created elsewhere shows up;
    /// a form already being filled is left exactly as it is, because opening the page again is not a
    /// reason to throw away typing.
    func show() {
        if form == nil {
            message = nil
            reload()
        } else {
            refreshListOnly()
        }
    }

    /// Called when the page is left for another one. The draft is dropped, so a page the person is
    /// no longer looking at cannot hold the window's Save hostage.
    func leavePage() {
        form = nil
        savedForm = nil
        editingID = nil
    }

    /// Called when the page is left for another one: the next visit starts on the list.
    func revisit() {
        form = nil
        savedForm = nil
        editingID = nil
        message = nil
        reload()
    }

    /// A read that updates the list but leaves an open form's revision alone.
    private func refreshListOnly() {
        let snapshot = store.snapshot()
        profiles = snapshot.document.profiles
        activeProfileID = snapshot.document.activeProfileID
        problem = snapshot.problem.map(Self.describe(problem:))
    }

    func profile(id: String) -> Profile? {
        profiles.first { $0.id == id }
    }

    var hasUnsavedWork: Bool {
        guard let form else { return false }
        return form != savedForm
    }

    // MARK: - Form

    func beginCreate() {
        // A form already being filled wins: opening another one would replace what is typed.
        guard form == nil else { return }
        // One read provides both what the form shows and the revision it will save against, so the
        // draft and its base can never come from two different versions of the file.
        let snapshot = store.snapshot()
        adopt(snapshot)
        form = ProfileFormDraft()
        savedForm = form
        editingID = nil
        formRevision = snapshot.revision
        message = nil
    }

    func beginEdit(_ id: String) {
        guard form == nil else { return }
        let snapshot = store.snapshot()
        adopt(snapshot)
        guard let profile = snapshot.document.profile(id: id) else { return }
        form = ProfileFormDraft(profile: profile)
        savedForm = form
        editingID = id
        formRevision = snapshot.revision
        message = nil
    }

    func cancelForm() {
        form = nil
        savedForm = nil
        editingID = nil
        message = nil
    }

    func updateForm(_ change: (inout ProfileFormDraft) -> Void) {
        guard var form else { return }
        let previousKind = form.kind
        change(&form)
        if editingID == nil, form.kind != previousKind, form.views != nil {
            let preset: RecommendedViews.Preset = form.kind == .team ? .team : .personal
            var views = form.views ?? BuiltinViews.normalized([])
            if previousKind == .team, form.kind == .personal {
                views = RecommendedViews.neutralizingTeamPreset(in: views)
            }
            form.views = RecommendedViews.applying(
                to: views,
                preset: preset
            )
        }
        self.form = form
    }

    /// Pins the recommended views into the open new-profile form only. The preview reads the same
    /// draft; Cancel drops it and nothing reaches `profiles.json` until Create succeeds.
    @discardableResult
    func applyRecommendedViews() -> Bool {
        guard var form, editingID == nil else { return false }
        let preset: RecommendedViews.Preset = form.kind == .team ? .team : .personal
        let next = RecommendedViews.applying(
            to: form.views ?? BuiltinViews.normalized([]),
            preset: preset
        )
        guard next != form.views else { return false }
        form.views = next
        self.form = form
        return true
    }

    /// What the new-profile preview rail draws: the draft's own views once applied, otherwise the
    /// built-in set creation would start from.
    var formPreviewViews: [SavedViewDefinition] {
        form?.views ?? BuiltinViews.normalized([])
    }

    /// What the form itself can see before touching the store. The store re-checks everything under
    /// its lock; this is for showing the person what is wrong while they type.
    var violations: [ProfileViolation] {
        guard let form else { return [] }
        let draft = form.asProfileDraft()
        var violations: [ProfileViolation] = []
        if let editingID, let current = profile(id: editingID) {
            // The whole list is fine to pass: the store's rule exempts the profile being edited and
            // does not call an unchanged legacy name a conflict.
            violations = draft.editViolations(against: profiles, current: current)
        } else {
            violations = draft.creationViolations(against: profiles)
        }
        // A new team profile is created with a hand-written roster, which cannot be empty.
        if editingID == nil, draft.kind == .team, draft.members.isEmpty {
            violations.append(.manualRosterIsEmpty(draft.id))
        }
        return violations
    }

    var canSave: Bool {
        form != nil && violations.isEmpty
    }

    @discardableResult
    func saveForm() -> String? {
        guard let form else { return nil }
        let draft = form.asProfileDraft()
        let isEditing = editingID != nil
        do {
            let snapshot: ProfilesSnapshot
            let committedID: String
            if let editingID {
                snapshot = try store.updateProfile(id: editingID, draft: draft, expectedRevision: formRevision)
                committedID = editingID
            } else {
                snapshot = try store.createProfile(draft, expectedRevision: formRevision)
                committedID = draft.id
            }
            // Adopt the bytes that were just committed: the panel's bar and the status menu show
            // what the store actually wrote, not a second read that could have moved on.
            // The receipt goes out before the re-read so it names this transaction, not anything
            // that landed after it.
            onOwnWrite?(formRevision, snapshot.revision)
            adoptCommittedProfiles?(snapshot.document)
            self.form = nil
            savedForm = nil
            self.editingID = nil
            message = isEditing
                ? String(localized: "Saved “\(draft.name)”.")
                : String(localized: "Created “\(draft.name)”.")
            reload()
            return committedID
        } catch {
            handleFailure(error, keepingDraft: true)
            return nil
        }
    }

    // MARK: - Import and export

    @discardableResult
    func importFromFile() -> String? {
        guard let url = (chooseImportFile ?? Self.openImportPanel)() else { return nil }
        do {
            let data = try Data(contentsOf: url)
            let result = try store.importProfile(data)
            // An import appends a profile without replacing anything, so it has no expected
            // revision of its own. The store reports the revision it actually replaced under its
            // lock; that is the only base another page may safely adopt.
            onOwnWrite?(result.replacedRevision, result.snapshot.revision)
            // Import can run while a create/edit form is open. The form's typing survives, and its
            // pinned base advances only when it was based on exactly what the import replaced.
            if form != nil, formRevision == result.replacedRevision {
                formRevision = result.snapshot.revision
            }
            adoptCommittedProfiles?(result.snapshot.document)
            message = String(localized: "Imported “\(result.importedID)” as a new profile. Notifications are off for it.")
            reload()
            return result.importedID
        } catch {
            handleFailure(error, keepingDraft: false)
            return nil
        }
    }

    func export(_ id: String) {
        guard let url = (chooseExportFile ?? Self.saveExportPanel)(id) else { return }
        do {
            let data = try store.exportPackage(profileID: id)
            try data.write(to: url)
            message = String(localized: "Exported “\(url.lastPathComponent)”.")
        } catch {
            handleFailure(error, keepingDraft: false)
        }
    }

    // MARK: - Failure text

    private func handleFailure(_ error: Error, keepingDraft: Bool) {
        switch error {
        case ProfilesStoreError.revisionConflict(_, let actual):
            // The draft describes the file as it was read. Overwriting a newer one would replay old
            // values over someone else's change, so the save is refused and the input is kept.
            message = String(localized: "The profiles file changed since this form was opened (revision \(String(actual))). Your edits are kept — cancel and reopen the profile to see the latest, then save again.")
            reload()
        case ProfilesStoreError.invalidProfile(let violations):
            message = Self.describe(violations)
        case ProfilesStoreError.importRejected(let violations):
            message = Self.describe(violations)
        case ProfilesStoreError.readOnly:
            message = String(localized: "The profiles file is newer than this build and is read-only.")
        case ProfilesStoreError.fileUnreadable:
            message = String(localized: "The profiles file could not be read.")
        default:
            message = error.localizedDescription
        }
        if !keepingDraft {
            reload()
        }
    }

    private static func describe(_ violations: [ProfileViolation]) -> String {
        String(localized: "Cannot save: \(ProfilesService.localizedDescription(violations)).")
    }

    private static func describe(problem: ProfilesProblem) -> String {
        switch problem {
        case .unreadable:
            return String(localized: "The profiles file could not be read; fix it before editing profiles.")
        case .unsupportedVersion(let found):
            return String(localized: "The profiles file is schema \(String(found)), newer than this build supports; it is read-only.")
        }
    }

    // MARK: - File panels

    private static func openImportPanel() -> URL? {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.message = String(localized: "Choose a .ghpr-profile.json package to import as a new profile.")
        return panel.runModal() == .OK ? panel.url : nil
    }

    private static func saveExportPanel(id: String) -> URL? {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.json]
        panel.nameFieldStringValue = "\(id).ghpr-profile.json"
        panel.message = String(localized: "Export this profile as a package.")
        return panel.runModal() == .OK ? panel.url : nil
    }
}

@MainActor
final class ProfilesSettingsWorkspaceModel: ObservableObject {
    @Published private(set) var profiles: [Profile] = []
    @Published private(set) var activeProfileID = ""
    @Published private(set) var selectedProfileID: String?
    @Published private(set) var draft: ProfileEditDraft?
    @Published private(set) var diagnostics: [String] = []
    @Published private(set) var problem: String?
    @Published private(set) var message: String?
    @Published private(set) var isReadOnly = false
    @Published private(set) var isRefreshingRoster = false

    private let store: ProfileStore
    private var savedProfile: Profile?
    private var currentRevision: UInt64 = 0
    private var createRevision: UInt64?
    private var selectionEpoch = 0
    private var activeRefreshToken: UUID?

    var onOwnWrite: ((_ before: UInt64, _ written: UInt64) -> Void)?
    var onProfileCommitted: (() -> Void)?
    var adoptCommittedProfiles: ((ProfilesDocument) -> Void)?
    var onCreated: ((String) -> Void)?
    var onRosterCommitted: (() -> Void)?
    var profileActivator: ((String) -> ProfileSwitch.Receipt?)?
    var activateDeletedProfile: ((ProfilesDocument) -> Void)?
    /// The app's GitHub roster reader. Injected by Settings; the page never reaches GitHub itself.
    var rosterRefresher: TeamRosterRefresher?

    init(store: ProfileStore? = nil) {
        if let store {
            self.store = store
        } else {
            #if DEBUG
            if let path = ProcessInfo.processInfo.environment["GHPR_PROFILES_DIR"], !path.isEmpty {
                self.store = ProfileStore(directory: URL(fileURLWithPath: path, isDirectory: true))
            } else {
                self.store = ProfileStore()
            }
            #else
            self.store = ProfileStore()
            #endif
        }
        reload()
    }

    var profilesFileURL: URL { store.fileURL }

    var selectedProfile: Profile? {
        guard let selectedProfileID else { return nil }
        return profiles.first { $0.id == selectedProfileID }
    }

    var recommendedViewsContext: RecommendedViews.Context? {
        guard let selectedProfile, let draft else { return nil }
        return RecommendedViews.Context(
            kind: selectedProfile.kind,
            defaultBlockerRules: draft.advanced.defaultBlockerRules,
            team: draft.team?.context
        )
    }

    /// The prompt context is read from the store at copy time: a dirty Settings window keeps an
    /// older `profiles` list, so it must never stand in for what is committed. A failed read
    /// yields an empty context instead of a stale one.
    var committedAgentPromptContext: (profiles: [Profile], activeProfileID: String) {
        let snapshot = store.snapshot()
        guard snapshot.problem == nil, !snapshot.isReadOnly else { return ([], "") }
        return (snapshot.document.profiles, snapshot.document.activeProfileID)
    }

    var hasUnsavedWork: Bool {
        guard let draft, let savedProfile else { return false }
        if case .dirty = ProfileEditTransaction.dirty(draft, against: savedProfile) { return true }
        return false
    }

    var dirtySections: Set<ProfileEditSection> {
        guard let draft, let savedProfile else { return [] }
        if case .dirty(let sections) = ProfileEditTransaction.dirty(draft, against: savedProfile) {
            return sections
        }
        return []
    }

    func reload(selecting requestedID: String? = nil) {
        cancelRosterRefresh()
        let snapshot = store.snapshot()
        profiles = snapshot.document.profiles
        activeProfileID = snapshot.document.activeProfileID
        currentRevision = snapshot.revision
        isReadOnly = snapshot.isReadOnly
        diagnostics = snapshot.diagnostics.map(\.message)
        problem = snapshot.problem.map(Self.describe(problem:))

        let nextID = requestedID
            ?? selectedProfileID.flatMap { id in snapshot.document.profile(id: id) == nil ? nil : id }
            ?? snapshot.document.resolvedActiveProfile?.id
            ?? snapshot.document.profiles.first?.id
        guard let nextID, let profile = snapshot.document.profile(id: nextID) else {
            selectionEpoch += 1
            selectedProfileID = nil
            savedProfile = nil
            draft = nil
            return
        }
        selectionEpoch += 1
        selectedProfileID = nextID
        savedProfile = profile
        draft = ProfileEditTransaction.draft(for: profile, revision: snapshot.revision)
        message = nil
    }

    func refreshListKeepingDraft() {
        let snapshot = store.snapshot()
        profiles = snapshot.document.profiles
        activeProfileID = snapshot.document.activeProfileID
        diagnostics = snapshot.diagnostics.map(\.message)
        problem = snapshot.problem.map(Self.describe(problem:))
        isReadOnly = snapshot.isReadOnly
    }

    func show() {
        if hasUnsavedWork {
            refreshListKeepingDraft()
        } else {
            reload(selecting: selectedProfileID)
        }
    }

    @discardableResult
    func selectProfile(_ id: String) -> Bool {
        let snapshot = store.snapshot()
        guard let profile = snapshot.document.profile(id: id) else {
            refreshListKeepingDraft()
            message = String(localized: "That profile is no longer available. The current draft is unchanged.")
            return false
        }
        cancelRosterRefresh()
        profiles = snapshot.document.profiles
        activeProfileID = snapshot.document.activeProfileID
        currentRevision = snapshot.revision
        isReadOnly = snapshot.isReadOnly
        selectionEpoch += 1
        selectedProfileID = id
        savedProfile = profile
        draft = ProfileEditTransaction.draft(for: profile, revision: snapshot.revision)
        message = nil
        return true
    }

    func updateDraft(_ change: (inout ProfileEditDraft) -> Void) {
        guard var draft else { return }
        change(&draft)
        self.draft = draft
        message = nil
    }

    func applyRecommendedViews() -> Bool {
        guard var draft, let profile = selectedProfile, !isReadOnly else { return false }
        let context = RecommendedViews.Context(
            kind: profile.kind,
            defaultBlockerRules: draft.advanced.defaultBlockerRules,
            team: draft.team?.context
        )
        let next = RecommendedViews.applying(
            to: draft.views,
            preset: context.preset,
            defaults: context.defaultBlockerRules,
            teamScope: context.teamScope
        )
        guard next != draft.views else { return false }
        draft.views = next
        self.draft = draft
        message = nil
        return true
    }

    func save() -> Bool {
        guard let draft, let savedProfile else { return true }
        guard hasUnsavedWork else { return true }
        guard !isReadOnly else {
            message = String(localized: "The profiles file is read-only in this version.")
            return false
        }
        let basic = ProfileDraft(
            id: savedProfile.id,
            name: draft.basics.name.trimmingCharacters(in: .whitespacesAndNewlines),
            kind: savedProfile.kind
        )
        let violations = basic.editViolations(against: profiles, current: savedProfile)
        guard violations.isEmpty else {
            message = String(localized: "Cannot save: \(ProfilesService.localizedDescription(violations)).")
            return false
        }
        if let refusal = SettingsViewsModel.refreshPolicyRefusal(
            for: draft.views,
            against: savedProfile.views
        ) {
            message = refusal
            return false
        }
        if draft.views != savedProfile.views {
            let violations = SavedViewsStore.violations(in: draft.views)
            guard violations.isEmpty else {
                message = SettingsViewsModel.sentence(for: violations)
                return false
            }
        }
        do {
            let outcome = try ProfileEditTransaction.save(draft, store: store)
            onOwnWrite?(outcome.before, outcome.after)
            adoptCommittedProfiles?(outcome.written.document)
            profiles = outcome.written.document.profiles
            activeProfileID = outcome.written.document.activeProfileID
            currentRevision = outcome.after
            guard let writtenProfile = outcome.written.document.profile(id: draft.profileID) else {
                message = String(localized: "The profile was removed before the save completed.")
                return false
            }
            self.savedProfile = writtenProfile
            self.draft = ProfileEditTransaction.draft(for: writtenProfile, revision: outcome.after)
            message = String(localized: "Saved “\(writtenProfile.name)”.")
            onProfileCommitted?()
            return true
        } catch {
            message = Self.describe(error)
            refreshListKeepingDraft()
            return false
        }
    }

    func discard() {
        reload(selecting: selectedProfileID)
    }

    @discardableResult
    func prepareToCreate() -> ProfilesSnapshot {
        let snapshot = store.snapshot()
        createRevision = snapshot.revision
        message = nil
        return snapshot
    }

    @discardableResult
    func create(_ outcome: ProfileTemplateOutcome) throws -> String {
        let configuration = ProfileCreationConfiguration(
            id: outcome.id,
            name: outcome.name,
            kind: outcome.kind,
            icon: outcome.icon,
            accent: outcome.accent,
            views: outcome.views,
            badgePolicy: outcome.badgePolicy,
            defaultBlockerRules: outcome.defaultBlockerRules,
            notificationMode: outcome.notificationMode,
            inactiveBehavior: outcome.inactiveBehavior,
            teamContext: outcome.teamContext
        )
        // A Settings reload after a CLI write must not move an open template's save base.
        let expectedRevision = createRevision ?? currentRevision
        let snapshot = try store.createProfile(configuration, expectedRevision: expectedRevision)
        createRevision = nil
        onOwnWrite?(expectedRevision, snapshot.revision)
        adoptCommittedProfiles?(snapshot.document)
        profiles = snapshot.document.profiles
        activeProfileID = snapshot.document.activeProfileID
        currentRevision = snapshot.revision
        selectionEpoch += 1
        selectedProfileID = outcome.id
        if let profile = snapshot.document.profile(id: outcome.id) {
            savedProfile = profile
            draft = ProfileEditTransaction.draft(for: profile, revision: snapshot.revision)
        }
        message = String(localized: "Created “\(outcome.name)”.")
        onCreated?(outcome.id)
        return outcome.id
    }

    @discardableResult
    func activateSelectedProfile() -> Bool {
        guard let selectedProfileID, !hasUnsavedWork else { return false }
        if let profileActivator {
            guard let receipt = profileActivator(selectedProfileID) else {
                message = String(localized: "The profile could not be activated. Your current selection and drafts are unchanged.")
                refreshListKeepingDraft()
                return false
            }
            adoptActivation(receipt.written, previousRevision: receipt.before)
            return true
        }
        do {
            let snapshot = try store.use(profileID: selectedProfileID, expectedRevision: currentRevision)
            adoptActivation(snapshot, previousRevision: currentRevision)
            return true
        } catch {
            message = Self.describe(error)
            reload(selecting: selectedProfileID)
            return false
        }
    }

    @discardableResult
    func duplicateSelectedProfile() -> Bool {
        guard let sourceID = selectedProfileID, !hasUnsavedWork, !isReadOnly else { return false }
        let previousRevision = currentRevision
        do {
            let result = try store.duplicateProfile(
                id: sourceID,
                expectedRevision: previousRevision
            )
            onOwnWrite?(previousRevision, result.snapshot.revision)
            adoptCommittedProfiles?(result.snapshot.document)
            cancelRosterRefresh()
            profiles = result.snapshot.document.profiles
            activeProfileID = result.snapshot.document.activeProfileID
            currentRevision = result.snapshot.revision
            isReadOnly = result.snapshot.isReadOnly
            selectionEpoch += 1
            selectedProfileID = result.duplicatedID
            if let profile = result.snapshot.document.profile(id: result.duplicatedID) {
                savedProfile = profile
                draft = ProfileEditTransaction.draft(for: profile, revision: result.snapshot.revision)
                message = String(localized: "Duplicated “\(profile.name)”.")
            } else {
                savedProfile = nil
                draft = nil
                message = String(localized: "The duplicated profile could not be opened.")
            }
            return true
        } catch {
            message = Self.describe(error)
            refreshListKeepingDraft()
            return false
        }
    }

    @discardableResult
    func deleteProfile(id: String, expectedRevision: UInt64, confirmedActiveID: String) -> Bool {
        guard !hasUnsavedWork, !isReadOnly else { return false }
        let previousRevision = expectedRevision
        do {
            let snapshot = try store.deleteProfile(id: id, expectedRevision: expectedRevision)
            onOwnWrite?(previousRevision, snapshot.revision)
            let activeChanged = snapshot.document.activeProfileID != confirmedActiveID
            if activeChanged {
                if let activateDeletedProfile {
                    activateDeletedProfile(snapshot.document)
                } else {
                    adoptCommittedProfiles?(snapshot.document)
                }
            } else {
                adoptCommittedProfiles?(snapshot.document)
            }
            cancelRosterRefresh()
            profiles = snapshot.document.profiles
            activeProfileID = snapshot.document.activeProfileID
            currentRevision = snapshot.revision
            isReadOnly = snapshot.isReadOnly
            selectionEpoch += 1
            let nextID = snapshot.document.profile(id: snapshot.document.activeProfileID)?.id
                ?? snapshot.document.profiles.first?.id
            selectedProfileID = nextID
            if let nextID, let profile = snapshot.document.profile(id: nextID) {
                savedProfile = profile
                draft = ProfileEditTransaction.draft(for: profile, revision: snapshot.revision)
            } else {
                savedProfile = nil
                draft = nil
            }
            message = activeChanged
                ? String(localized: "Deleted “\(id)”. The active profile is now \(snapshot.document.activeProfileID).")
                : String(localized: "Deleted “\(id)”.")
            return true
        } catch {
            message = Self.describe(error)
            refreshListKeepingDraft()
            return false
        }
    }

    private func adoptActivation(_ snapshot: ProfilesSnapshot, previousRevision: UInt64) {
        if previousRevision != snapshot.revision {
            onOwnWrite?(previousRevision, snapshot.revision)
        }
        adoptCommittedProfiles?(snapshot.document)
        profiles = snapshot.document.profiles
        activeProfileID = snapshot.document.activeProfileID
        currentRevision = snapshot.revision
        if let profile = snapshot.document.profile(id: selectedProfileID ?? "") {
            savedProfile = profile
            draft = ProfileEditTransaction.draft(for: profile, revision: snapshot.revision)
        }
        message = String(localized: "“\(selectedProfile?.name ?? selectedProfileID ?? "")” is active.")
    }

    // MARK: - Team roster sync

    /// Reads the selected team's roster through the app's injected refresher and records the
    /// answer against the profile, org/team and revision captured at click time.
    ///
    /// The draft on screen is never replaced: an in-flight answer belongs to the selection and
    /// revision that asked for it. If either moved while the read was out, the answer is dropped
    /// and the current draft stays exactly where the person left it. A written answer advances
    /// the draft's base without discarding edits, so the next Save stays live; a refusal keeps
    /// the draft and reports why.
    func syncTeamRoster() async {
        guard !isRefreshingRoster else { return }
        guard let draft, let profile = selectedProfile, let context = draft.team?.context else { return }
        guard context.memberSource != .manual else { return }
        guard let rosterRefresher else {
            message = String(localized: "This build cannot read GitHub teams.")
            return
        }
        let issues = SettingsTeamMembersModel.issues(in: TeamRosterDraft(context: context))
        if let firstIssue = issues.first {
            message = firstIssue
            return
        }
        await performRosterSync(draft: draft, profile: profile, context: context, refresher: rosterRefresher)
    }

    /// A selection change orphans any answer still on its way: it belonged to the profile that
    /// was on screen when the read started, so the new selection must not show "Syncing…" for it.
    private func cancelRosterRefresh() {
        activeRefreshToken = nil
        isRefreshingRoster = false
    }

    private func performRosterSync(
        draft: ProfileEditDraft,
        profile: Profile,
        context: TeamContext,
        refresher: TeamRosterRefresher
    ) async {
        guard let savedTeam = savedProfile?.teamContext else {
            message = String(localized: "The profile this page edits no longer exists.")
            return
        }
        let org = (context.githubTeam?.org ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let slug = (context.githubTeam?.slug ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let savedOrg = (savedTeam.githubTeam?.org ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let savedSlug = (savedTeam.githubTeam?.slug ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard context.memberSource == savedTeam.memberSource,
              org == savedOrg,
              slug == savedSlug else {
            message = String(localized: "Save these team settings first: Sync now reads the roster for the team as it is saved.")
            return
        }
        let snapshot = store.snapshot()
        guard snapshot.document.profile(id: profile.id) != nil else {
            message = String(localized: "The profile this page edits no longer exists.")
            return
        }
        guard snapshot.document.activeProfileID == profile.id else {
            message = String(localized: "Activate this profile before syncing its team roster.")
            return
        }
        guard snapshot.revision == draft.baseRevision else {
            message = String(localized: "The team configuration was updated elsewhere while this page was open. Your edits are still here; Discard drops them and loads the latest configuration.")
            return
        }
        let request = TeamRosterRequest(
            profileID: profile.id,
            org: org,
            slug: slug,
            revision: draft.baseRevision
        )
        let token = UUID()
        let epoch = selectionEpoch
        activeRefreshToken = token
        isRefreshingRoster = true
        defer {
            if activeRefreshToken == token {
                activeRefreshToken = nil
                isRefreshingRoster = false
            }
        }
        let result = await refresher(request)
        let writtenRevision: UInt64?
        switch result {
        case .success(let answer): writtenRevision = answer.revision
        case .failure(let reason): writtenRevision = reason.revision
        }
        if writtenRevision != nil {
            onRosterCommitted?()
        }
        guard activeRefreshToken == token,
              selectionEpoch == epoch,
              selectedProfileID == request.profileID,
              let currentDraft = self.draft,
              currentDraft.profileID == request.profileID,
              currentDraft.baseRevision == request.revision else { return }

        let delivered = store.snapshot()
        profiles = delivered.document.profiles
        activeProfileID = delivered.document.activeProfileID
        diagnostics = delivered.diagnostics.map(\.message)
        problem = delivered.problem.map(Self.describe(problem:))
        isReadOnly = delivered.isReadOnly

        switch result {
        case .success(let answer):
            message = answer.memberCount == 0
                ? String(localized: "The team returned no members; the previous roster and its failure were kept.")
                : (answer.memberCount == 1
                    ? String(localized: "Synced \(answer.memberCount) member.")
                    : String(localized: "Synced \(answer.memberCount) members."))
            adoptRosterSync(
                answerRevision: answer.revision,
                previousRevision: request.revision,
                delivered: delivered,
                profileID: request.profileID,
                requestedOrg: request.org,
                requestedSlug: request.slug
            )
        case .failure(let reason):
            message = reason.message
            adoptRosterSync(
                answerRevision: reason.revision,
                previousRevision: request.revision,
                delivered: delivered,
                profileID: request.profileID,
                requestedOrg: request.org,
                requestedSlug: request.slug
            )
        }
    }

    /// Moves this profile's committed side onto the revision the sync wrote, keeping every edit
    /// the draft already carries. Only a delivered file at exactly the answered revision is
    /// adopted: a later write this page never saw stays refused as stale on the next Save.
    private func adoptRosterSync(
        answerRevision: UInt64?,
        previousRevision: UInt64,
        delivered: ProfilesSnapshot,
        profileID: String,
        requestedOrg: String,
        requestedSlug: String
    ) {
        guard let answerRevision, delivered.revision == answerRevision,
              let writtenProfile = delivered.document.profile(id: profileID) else { return }
        savedProfile = writtenProfile
        currentRevision = answerRevision
        onOwnWrite?(previousRevision, answerRevision)
        adoptCommittedProfiles?(delivered.document)
        if let current = draft, current.profileID == profileID {
            var team = current.team
            let currentContext = current.team?.context
            let sourceIncludesTeam = currentContext?.memberSource == .githubTeam
                || currentContext?.memberSource == .hybrid
            let sameRequestedTeam = sourceIncludesTeam
                && currentContext?.githubTeam?.org == requestedOrg
                && currentContext?.githubTeam?.slug == requestedSlug
            if sameRequestedTeam {
                team?.context.githubTeam = writtenProfile.teamContext?.githubTeam
            }
            draft = ProfileEditDraft(
                profileID: current.profileID,
                basics: current.basics,
                team: team,
                views: current.views,
                advanced: current.advanced,
                baseRevision: answerRevision
            )
        }
    }

    private static func describe(problem: ProfilesProblem) -> String {
        switch problem {
        case .unreadable:
            return String(localized: "The profiles file could not be read; fix it before editing profiles.")
        case .unsupportedVersion(let found):
            return String(localized: "The profiles file is schema \(found), newer than this build supports; it is read-only.")
        }
    }

    private static func describe(_ error: Error) -> String {
        switch error {
        case ProfilesStoreError.revisionConflict(_, let actual):
            return String(localized: "The profiles file changed elsewhere (revision \(actual)). Your edits are still here; discard and reopen to use the newer version.")
        case ProfilesStoreError.unknownProfile(let id):
            return String(localized: "Profile “\(id)” is no longer available. Your edits are still here.")
        case ProfilesStoreError.invalidProfile(let violations):
            return String(localized: "Cannot save: \(ProfilesService.localizedDescription(violations)).")
        case ProfilesStoreError.readOnly:
            return String(localized: "The profiles file is newer than this build and is read-only.")
        case ProfilesStoreError.fileUnreadable:
            return String(localized: "The profiles file could not be read.")
        default:
            return error.localizedDescription
        }
    }
}

enum ProfileTeamRosterEditing {
    static func visibleLogins(in context: TeamContext, now: Date) -> [String] {
        let sync = TeamSyncOutcome.derive(
            lastFailure: context.githubTeam?.lastFailure,
            lastSyncedAt: context.githubTeam?.lastSyncedAt
        )
        return resolveTeamMembers(context, sync: sync, now: now).logins
    }

    static func addingMember(_ raw: String, to context: TeamContext) -> TeamContext? {
        let login = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !login.isEmpty,
              !context.members.contains(where: { $0.login.caseInsensitiveCompare(login) == .orderedSame }) else {
            return nil
        }
        var updated = context
        updated.members.append(TeamMemberEntry(login: login))
        return updated
    }
}

/// Settings → Profiles.
struct ProfilesSettingsPage: View {
    @ObservedObject var model: ProfileSettingsModel

    var body: some View {
        Section("Profiles") {
            if let problem = model.problem {
                Text(problem)
                    .foregroundColor(.secondary)
            }
            if !model.diagnostics.isEmpty {
                Text(model.diagnostics.joined(separator: "\n"))
                    .font(.caption)
                    .foregroundColor(.orange)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("settings-profiles-diagnostics")
            }

            ForEach(model.profiles, id: \.id) { profile in
                row(profile)
            }

            HStack {
                Button("New Profile…") { model.beginCreate() }
                    // One form at a time: the open draft is never replaced from under the person.
                    .disabled(model.form != nil)
                    .accessibilityIdentifier("settings-profiles-new")
                Spacer()
                Button("Import Profile…") { model.importFromFile() }
                    .accessibilityIdentifier("settings-profiles-import")
            }
        }

        if model.form != nil {
            formSection
        }

        if let message = model.message {
            Section {
                Text(message)
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func row(_ profile: Profile) -> some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(profile.name)
                    if profile.id == model.activeProfileID {
                        Text("Active")
                            .font(.caption2)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1)
                            .background(Capsule().fill(Color.accentColor.opacity(0.15)))
                    }
                }
                Text(subtitle(profile))
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            Spacer()
            Button("Edit") { model.beginEdit(profile.id) }
                .disabled(model.form != nil)
            Button("Export…") { model.export(profile.id) }
        }
    }

    private func subtitle(_ profile: Profile) -> String {
        var parts: [String] = [
            profile.kind == .team ? String(localized: "Team") : String(localized: "Personal"),
            profile.id
        ]
        if profile.notificationMode == .focusMute { parts.append(String(localized: "notifications off")) }
        if let members = profile.teamContext?.members.count, members > 0 {
            parts.append(String(localized: "\(members) members"))
        }
        return parts.joined(separator: " · ")
    }

    @ViewBuilder
    private var formSection: some View {
        let isEditing = model.editingID != nil
        Section(isEditing ? "Edit Profile" : "New Profile") {
            if !isEditing {
                TextField("Identifier", text: binding(\.id),
                          prompt: Text("lower-case, no spaces (e.g. team-dev)"))
                Picker("Kind", selection: binding(\.kind)) {
                    Text("Personal").tag(ProfileKind.personal)
                    Text("Team").tag(ProfileKind.team)
                }
                .pickerStyle(.segmented)
            }
            TextField("Name", text: binding(\.name), prompt: Text("e.g. Team backend"))
            TextField("Icon (optional)", text: binding(\.icon), prompt: Text("SF Symbol (e.g. person.3.fill)"))
            TextField("Accent (optional)", text: binding(\.accent),
                      prompt: Text("color name or #RRGGBB (e.g. mint, #3E86F5)"))
            Toggle("Silence notifications (focus mute)", isOn: Binding(
                get: { model.form?.notificationMode == .focusMute },
                set: { isOn in
                    model.updateForm { $0.notificationMode = isOn ? .focusMute : .normal }
                }
            ))
            if !isEditing, model.form?.kind == .team {
                TextField("Members", text: binding(\.members),
                          prompt: Text("comma-separated GitHub logins (e.g. octocat, hubot)"))
            }
            if !isEditing {
                Button("Apply Recommended Views") { model.applyRecommendedViews() }
                    .help("Pin the recommended views for this profile kind in the menu bar")
                    .accessibilityIdentifier("settings-profiles-apply-recommended")
                if model.form != nil {
                    profilePreview
                }
            }

            if !model.violations.isEmpty {
                ForEach(Array(model.violations.enumerated()), id: \.offset) { _, violation in
                    Text(ProfilesService.localizedDescription([violation]))
                        .font(.caption)
                        .foregroundColor(.red)
                }
            }

            HStack {
                Button("Cancel") { model.cancelForm() }
                Spacer()
                Button(isEditing ? "Save" : "Create") { model.saveForm() }
                    .disabled(!model.canSave)
                    .keyboardShortcut(.defaultAction)
            }
        }
    }

    private func binding<Value>(_ path: WritableKeyPath<ProfileFormDraft, Value>) -> Binding<Value> {
        Binding(
            get: { model.form?[keyPath: path] ?? ProfileFormDraft()[keyPath: path] },
            set: { newValue in model.updateForm { $0[keyPath: path] = newValue } }
        )
    }

    private var profilePreview: some View {
        let views = model.formPreviewViews
        let slots = PinnedSlotsAdapter.slots(from: views)
        return VStack(alignment: .leading, spacing: 6) {
            Text("Menu bar").font(.caption).foregroundStyle(.secondary)
            SavedViewsFilterRail(
                items: SavedViewsRail.items(
                    slots: slots,
                    isPreview: true,
                    title: { id in
                        if id == PinnedSlots.allID { return String(localized: "All") }
                        guard let view = views.first(where: { $0.id == id }) else { return id }
                        if view.isBuiltin, let key = view.titleKey {
                            return NSLocalizedString(key, comment: "Saved view name")
                        }
                        return view.name
                    },
                    reading: { _ in nil },
                    isSubFilterOn: { _ in false }
                ),
                selection: nil,
                isPreview: true,
                isEnabled: true,
                onSelect: { _ in },
                onToggleNumber: { _ in },
                keyHint: { id in slots.slot(of: id).map { $0 + 1 } },
                drag: nil
            )
            .frame(width: 400)
            .accessibilityIdentifier("settings-profiles-preview")
        }
    }
}

@MainActor
private struct BlankCustomProfileSheet: View {
    @ObservedObject var model: ProfileSettingsModel
    var onCancel: () -> Void
    var onCommitted: (String) -> Void

    private func binding<Value>(_ path: WritableKeyPath<ProfileFormDraft, Value>) -> Binding<Value> {
        Binding(
            get: { model.form?[keyPath: path] ?? ProfileFormDraft()[keyPath: path] },
            set: { value in model.updateForm { $0[keyPath: path] = value } }
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Blank Custom Profile")
                .font(.headline)
            TextField("Identifier", text: binding(\.id), prompt: Text("lower-case, no spaces"))
                .accessibilityIdentifier("settings-profile-blank-id")
            Picker("Kind", selection: binding(\.kind)) {
                Text("Personal").tag(ProfileKind.personal)
                Text("Team").tag(ProfileKind.team)
            }
            .pickerStyle(.segmented)
            TextField("Name", text: binding(\.name), prompt: Text("Profile name"))
            TextField("Icon (optional)", text: binding(\.icon), prompt: Text("SF Symbol"))
            TextField("Accent (optional)", text: binding(\.accent), prompt: Text("color name or #RRGGBB"))
            Toggle("Silence notifications (focus mute)", isOn: Binding(
                get: { model.form?.notificationMode == .focusMute },
                set: { enabled in
                    model.updateForm { $0.notificationMode = enabled ? .focusMute : .normal }
                }
            ))
            if model.form?.kind == .team {
                TextField("Members", text: binding(\.members), prompt: Text("comma-separated GitHub logins"))
            }
            Button("Apply Recommended Views") { model.applyRecommendedViews() }
                .accessibilityIdentifier("settings-profile-blank-recommended")
            if model.form != nil && !model.violations.isEmpty {
                ForEach(Array(model.violations.enumerated()), id: \.offset) { _, violation in
                    Text(ProfilesService.localizedDescription([violation]))
                        .font(.caption)
                        .foregroundStyle(.red)
                }
            }
            if let message = model.message {
                Text(message)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
            HStack {
                Button("Cancel", role: .cancel, action: onCancel)
                    .keyboardShortcut(.cancelAction)
                Spacer()
                Button("Create") {
                    guard let profileID = model.saveForm() else { return }
                    onCommitted(profileID)
                }
                .disabled(!model.canSave)
                .keyboardShortcut(.defaultAction)
                .accessibilityIdentifier("settings-profile-blank-create")
            }
        }
        .padding(20)
        .frame(width: 420, height: 460)
        .onAppear {
            if model.form == nil { model.beginCreate() }
        }
    }
}

private struct ProfileLabeledRow<Content: View>: View {
    let title: LocalizedStringKey
    let required: Bool
    let content: Content

    init(_ title: LocalizedStringKey, required: Bool = false, @ViewBuilder content: () -> Content) {
        self.title = title
        self.required = required
        self.content = content()
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            HStack(alignment: .firstTextBaseline, spacing: 2) {
                Spacer(minLength: 0)
                Text(title)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.trailing)
                    .fixedSize(horizontal: false, vertical: true)
                if required {
                    Text("*")
                        .foregroundStyle(.red)
                        .accessibilityLabel("required")
                }
            }
            .frame(width: 130, alignment: .trailing)
            content
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

struct ProfilesSettingsWorkspace: View {
    @ObservedObject var model: ProfilesSettingsWorkspaceModel
    @ObservedObject var packageModel: ProfileSettingsModel
    @ObservedObject var viewsModel: SettingsViewsModel
    @Binding var section: ProfileSettingsSection
    var inputCandidates: InputCandidateSource
    var directory: InputDirectory?
    var onProfileSelected: (String) -> Void
    var promptCopied: Bool = false
    var onCopyAgentPrompt: () -> Void = {}

    @State private var pendingProfileID: String?
    @State private var showSwitchConfirmation = false
    @State private var activeSheet: WorkspaceSheet?
    @State private var templateModel: ProfileTemplateFormModel?
    @State private var newMember = ""
    @State private var showCustomThresholds = false
    @State private var showBadgePolicy = false
    @State private var showInactiveBehavior = false
    @State private var showTeamOpsThresholds = false
    @State private var showRefreshPolicies = false
    @State private var pendingDelete: PendingProfileDelete?
    @State private var copiedIdentifier = false

    var body: some View {
        VStack(spacing: 0) {
            contextBar
            Divider()
            agentHeroBar
            Divider()
            sectionPicker
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if let problem = model.problem {
                        Text(problem).foregroundStyle(.secondary)
                    }
                    if !model.diagnostics.isEmpty {
                        Text(model.diagnostics.joined(separator: "\n"))
                            .font(.caption)
                            .foregroundStyle(.orange)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityIdentifier("settings-profiles-diagnostics")
                    }
                    if let selected = model.selectedProfile {
                        switch section {
                        case .basicAndTeam:
                            basicAndTeam(selected)
                        case .viewsAndMenuBar:
                            SettingsViewsSection(
                                model: viewsModel,
                                isProfileTransaction: true,
                                recommendedViewsContext: model.recommendedViewsContext
                            )
                        case .advanced:
                            advanced(selected)
                        }
                    } else {
                        VStack(spacing: 6) {
                            Image(systemName: "person.crop.rectangle.stack")
                                .font(.title2)
                                .foregroundStyle(.secondary)
                            Text("No profiles")
                                .foregroundStyle(.secondary)
                        }
                    }
                    if let message = model.message ?? packageModel.message {
                        Text(message)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityIdentifier("settings-profile-workspace-message")
                    }
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 16)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("settings-profiles-workspace")
        .onAppear(perform: adoptViewsDraft)
        .onChange(of: viewsModel.draft) { _ in adoptViewsDraft() }
        .onChange(of: model.selectedProfileID) { selectedID in
            copiedIdentifier = false
            guard let selectedID, viewsModel.editingProfileID != selectedID else { return }
            onProfileSelected(selectedID)
        }
        .onChange(of: packageModel.form) { form in
            if form == nil, activeSheet == .blankCustom {
                activeSheet = nil
            }
        }
        .confirmationDialog(
            "This profile has unsaved changes.",
            isPresented: $showSwitchConfirmation,
            titleVisibility: .visible
        ) {
            Button("Save") { finishProfileSwitch(.save) }
                .accessibilityIdentifier("settings-profile-switch-save")
            Button("Discard Changes", role: .destructive) { finishProfileSwitch(.discard) }
                .accessibilityIdentifier("settings-profile-switch-discard")
            Button("Cancel", role: .cancel) { pendingProfileID = nil }
                .accessibilityIdentifier("settings-profile-switch-cancel")
        } message: {
            Text("Save or discard this profile before opening another one.")
        }
        .confirmationDialog(
            "Delete “\(pendingDelete?.name ?? "profile")”?",
            isPresented: Binding(
                get: { pendingDelete != nil },
                set: { if !$0 { pendingDelete = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button("Delete Profile", role: .destructive) {
                guard let request = pendingDelete else { return }
                pendingDelete = nil
                model.deleteProfile(
                    id: request.id,
                    expectedRevision: request.revision,
                    confirmedActiveID: request.activeProfileID
                )
            }
            .accessibilityIdentifier("settings-profile-delete-confirm")
            Button("Cancel", role: .cancel) { pendingDelete = nil }
                .accessibilityIdentifier("settings-profile-delete-cancel")
        } message: {
            Text("This removes the profile and its saved Views. This action cannot be undone.")
        }
        .sheet(item: $activeSheet) { sheet in
            switch sheet {
            case .template:
                if let templateModel {
                    NewProfileTemplateSheet(
                        model: templateModel,
                        promptCopied: promptCopied,
                        onCopyAgentPrompt: onCopyAgentPrompt,
                        submit: { outcome in
                            let createdID = try model.create(outcome)
                            activeSheet = nil
                            onProfileSelected(createdID)
                        },
                        onCancel: { activeSheet = nil },
                        onStartFromScratch: {
                            activeSheet = nil
                            packageModel.beginCreate()
                            activeSheet = .blankCustom
                        },
                        onImport: {
                            activeSheet = nil
                            importPackage()
                        }
                    )
                }
            case .blankCustom:
                BlankCustomProfileSheet(
                    model: packageModel,
                    onCancel: {
                        packageModel.cancelForm()
                        activeSheet = nil
                    },
                    onCommitted: { profileID in
                        activeSheet = nil
                        model.reload(selecting: profileID)
                        viewsModel.reload()
                    }
                )
            }
        }
    }

    private enum WorkspaceSheet: String, Identifiable {
        case template
        case blankCustom

        var id: String { rawValue }
    }

    private struct PendingProfileDelete {
        let id: String
        let name: String
        let revision: UInt64
        let activeProfileID: String
    }

    private func adoptViewsDraft() {
        guard viewsModel.editingProfileID == model.selectedProfileID,
              model.draft?.views != viewsModel.draft else { return }
        model.updateDraft { $0.views = viewsModel.draft }
    }

    private func importPackage() {
        guard let importedID = packageModel.importFromFile() else { return }
        model.reload(selecting: importedID)
    }

    /// One line at the top of the full-width Profiles pane: a native dropdown that switches the
    /// profile being edited, then the compact New… button and the ⋯ actions menu.
    private var contextBar: some View {
        HStack(spacing: 8) {
            profileSwitcher
                .frame(maxWidth: .infinity, alignment: .leading)
                .layoutPriority(0)
            Button("New…") { beginCreate() }
                .disabled(model.hasUnsavedWork || model.isReadOnly)
                .fixedSize()
                .layoutPriority(1)
                .accessibilityIdentifier("settings-profiles-new")
            profileActionsMenu
                .fixedSize()
                .layoutPriority(1)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private var profileSwitcher: some View {
        if let selected = model.selectedProfile {
            ZStack(alignment: .leading) {
                HStack(spacing: 6) {
                    Circle()
                        .fill(Color(nsColor: ProfileAccentAssignment.effectiveColor(
                            forProfileID: selected.id,
                            among: model.profiles
                        )))
                        .frame(width: 10, height: 10)
                        .fixedSize()
                    Text(model.draft?.basics.name ?? selected.name)
                        .font(.system(size: 13, weight: .semibold))
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Text(selected.kind == .team ? "Team" : "Personal")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize()
                    if selected.id == model.activeProfileID {
                        Text("Active")
                            .font(.caption2)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1)
                            .background(Capsule().fill(Color.accentColor.opacity(0.15)))
                            .fixedSize()
                    }
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.down")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                .accessibilityHidden(true)

                ProfileSwitcherTrigger(
                    profiles: model.profiles,
                    activeProfileID: model.activeProfileID,
                    selectedID: selected.id,
                    label: profileSwitcherTitle(selected, name: model.draft?.basics.name),
                    title: { profileSwitcherTitle($0, showsActive: false) },
                    onSelect: { requestSelect($0) }
                )
                .frame(maxWidth: .infinity)
                .frame(height: 32)
            }
            .padding(.horizontal, 8)
            .background(
                RoundedRectangle(cornerRadius: 6)
                    .fill(Color(nsColor: .controlBackgroundColor))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 6)
                    .stroke(Color(nsColor: .separatorColor), lineWidth: 1)
            )
            .frame(maxWidth: .infinity, minHeight: 32, alignment: .leading)
            .accessibilityElement(children: .contain)
        } else {
            Text("No profiles")
                .foregroundStyle(.secondary)
                .accessibilityIdentifier("settings-profile-switcher")
        }
    }

    private var profileActionsMenu: some View {
        Menu {
            Button("Import Profile…") { importPackage() }
                .disabled(model.hasUnsavedWork || model.isReadOnly)
                .accessibilityIdentifier("settings-profiles-import")
            if let selected = model.selectedProfileID {
                Button("Export Profile…") { packageModel.export(selected) }
                    .accessibilityIdentifier("settings-profiles-export")
                Divider()
                Button("Duplicate") {
                    model.duplicateSelectedProfile()
                }
                .disabled(model.hasUnsavedWork || model.isReadOnly)
                .accessibilityIdentifier("settings-profiles-duplicate")
            }
            if model.selectedProfileID != nil, model.activeProfileID != model.selectedProfileID {
                Divider()
                Button("Make Active") { model.activateSelectedProfile() }
                    .disabled(model.hasUnsavedWork || model.isReadOnly)
                    .accessibilityIdentifier("settings-profiles-activate")
            }
        } label: {
            Image(systemName: "ellipsis")
                .frame(width: 22, height: 20)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .accessibilityLabel("Profile actions")
        .accessibilityIdentifier("settings-profiles-actions")
    }

    private func beginCreate() {
        let snapshot = model.prepareToCreate()
        templateModel = ProfileTemplateFormModel(
            directory: directory,
            candidateSource: { inputCandidates },
            blockerRules: model.draft?.advanced.defaultBlockerRules ?? BlockerRules(),
            takenNames: Set(snapshot.document.profiles.map(\.name)),
            takenIdentifiers: Set(snapshot.document.profiles.map(\.id))
        )
        activeSheet = .template
    }

    private func profileSwitcherTitle(
        _ profile: Profile,
        name: String? = nil,
        showsActive: Bool = true
    ) -> String {
        let kind = profile.kind == .team ? String(localized: "Team") : String(localized: "Personal")
        let active = showsActive && profile.id == model.activeProfileID
            ? " · " + String(localized: "Active")
            : ""
        return "\(name ?? profile.name) — \(kind)\(active)"
    }

    private var sectionPicker: some View {
        GeometryReader { geometry in
            ProfileSectionSegmentedControl(selection: $section)
                .frame(width: geometry.size.width, height: 24)
        }
        .frame(maxWidth: .infinity)
        .frame(height: 24)
        .padding(.horizontal, 20)
        .padding(.top, 12)
        .padding(.bottom, 10)
    }

    /// One compact row between the profile switcher and the section picker. The badge stack
    /// reserves its spread width so hovering never pushes the title or the copy feedback.
    private var agentHeroBar: some View {
        HStack(spacing: 4) {
            CodingAgentBadgeStack(size: 18, overlap: 5, expandedSpacing: 2)
            Text("and more")
                .font(.system(size: 9))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
            Text("Configure via Coding Agent")
                .font(.system(size: 11, weight: .semibold))
                .lineLimit(1)
                .minimumScaleFactor(0.8)
            Text("Recommended")
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(Color.accentColor)
                .padding(.horizontal, 4)
                .padding(.vertical, 1)
                .background(Capsule().fill(Color.accentColor.opacity(0.14)))
                .fixedSize(horizontal: true, vertical: false)
            Spacer(minLength: 2)
            CopyAgentPromptButton(
                copied: promptCopied,
                identifier: "settings-copy-agent-prompt",
                style: .compact,
                action: onCopyAgentPrompt
            )
            .fixedSize(horizontal: true, vertical: false)
            .layoutPriority(1)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity, minHeight: 40, maxHeight: 44, alignment: .leading)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("settings-agent-hero")
    }

    private func basicAndTeam(_ profile: Profile) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            GroupBox("Basic") {
                VStack(alignment: .leading, spacing: 10) {
                    ProfileLabeledRow("Identifier") {
                        HStack(spacing: 8) {
                            Text(profile.id)
                                .font(.system(.body, design: .monospaced))
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Button {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(profile.id, forType: .string)
                                copiedIdentifier = true
                            } label: {
                                Label(copiedIdentifier ? "Copied" : "Copy", systemImage: copiedIdentifier ? "checkmark" : "doc.on.doc")
                            }
                            .buttonStyle(.borderless)
                            .help("Copy identifier")
                            .accessibilityLabel("Copy identifier")
                            .accessibilityIdentifier("settings-profile-copy-identifier")
                        }
                    }
                    ProfileLabeledRow("Name", required: true) {
                        TextField("Name", text: basicBinding(\.name), prompt: Text("e.g. Team backend"))
                            .labelsHidden()
                            .textFieldStyle(.roundedBorder)
                            .accessibilityLabel("Name")
                            .accessibilityIdentifier("settings-profile-name")
                    }
                    ProfileLabeledRow("Icon") {
                        HStack(spacing: 8) {
                            ProfileIconPreview(
                                symbolName: iconPreviewName(profile, draftIcon: model.draft?.basics.icon)
                            )
                                .frame(width: 24, height: 24)
                            TextField("", text: optionalBinding(\.icon), prompt: Text("SF Symbol, e.g. person.3.fill"))
                                .labelsHidden()
                                .textFieldStyle(.roundedBorder)
                                .accessibilityLabel("SF Symbol")
                                .accessibilityIdentifier("settings-profile-icon")
                        }
                    }
                    ProfileLabeledRow("Accent Color") {
                        HStack(spacing: 10) {
                            HStack(spacing: 6) {
                                automaticAccentButton
                                ForEach(accentSwatches, id: \.self) { name in
                                    Button {
                                        model.updateDraft { $0.basics.accent = name }
                                    } label: {
                                        Circle()
                                            .fill(Color(nsColor: ProfileAccent.color(for: name) ?? .controlAccentColor))
                                            .frame(width: 16, height: 16)
                                            .overlay(
                                                Circle()
                                                    .stroke(Color.primary.opacity(0.7), lineWidth: isSelectedAccent(name) ? 2 : 0)
                                                    .padding(-3)
                                            )
                                            .frame(width: 22, height: 22)
                                    }
                                    .buttonStyle(.plain)
                                    .help(name.capitalized)
                                    .accessibilityLabel("Accent color \(name)")
                                    .accessibilityAddTraits(isSelectedAccent(name) ? .isSelected : [])
                                    .accessibilityIdentifier("settings-profile-accent-swatch-\(name)")
                                }
                            }
                            .fixedSize()
                            TextField(
                                "",
                                text: optionalBinding(\.accent),
                                prompt: Text("e.g. #3E86F5 or blue")
                            )
                            .labelsHidden()
                            .textFieldStyle(.roundedBorder)
                            .accessibilityLabel("Accent Color")
                            .accessibilityIdentifier("settings-profile-accent")
                        }
                    }
                    ProfileLabeledRow("Notifications") {
                        VStack(alignment: .leading, spacing: 4) {
                            Picker("Notifications", selection: Binding(
                                get: { model.draft?.basics.notificationMode ?? .normal },
                                set: { mode in
                                    model.updateDraft { $0.basics.notificationMode = mode }
                                }
                            )) {
                                Text("Normal").tag(NotificationMode.normal)
                                Text("Focus Mute").tag(NotificationMode.focusMute)
                            }
                            .labelsHidden()
                            .pickerStyle(.segmented)
                            .accessibilityLabel("Notifications")
                            .accessibilityIdentifier("settings-profile-focus-mute")
                            Text("Focus Mute silences notifications from this profile without stopping its PR state from updating.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
                .padding(.vertical, 6)
            }

            if profile.kind == .team {
                teamEditor(profile)
            }
        }
    }

    private var accentSwatches: [String] {
        ["blue", "teal", "green", "yellow", "orange", "red", "purple"]
    }

    /// "Automatic": the colour the profile is drawn with while it stores no accent. The swatch
    /// repaints as the draft or the list changes, so it always shows the colour the panel bar and
    /// the switcher are about to use.
    private var automaticAccentButton: some View {
        let automatic = automaticAccent
        let selected = isAutomaticAccent
        return Button {
            model.updateDraft { $0.basics.accent = nil }
        } label: {
            ZStack {
                Circle()
                    .fill(Color(nsColor: ProfileAccent.color(for: automatic) ?? .controlAccentColor))
                    .frame(width: 16, height: 16)
                Text(verbatim: "A")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(.white)
            }
            .frame(width: 22, height: 22)
            .overlay(
                Circle()
                    .stroke(Color.primary.opacity(0.7), lineWidth: selected ? 2 : 0)
                    .padding(-3)
            )
        }
        .buttonStyle(.plain)
        .help(Text("Automatic"))
        .accessibilityLabel(Text("Automatic"))
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("settings-profile-accent-swatch-auto")
    }

    private var automaticAccent: String {
        ProfileAccentAssignment.automaticAccent(
            forProfileID: model.selectedProfile?.id,
            among: model.profiles
        )
    }

    private var isAutomaticAccent: Bool {
        (model.draft?.basics.accent ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func isSelectedAccent(_ name: String) -> Bool {
        let current = (model.draft?.basics.accent ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !current.isEmpty else { return false }
        // `blue` and the hex AppKit actually draws for it are the same colour here, exactly as they
        // are for automatic avoidance: the swatch that shows it reads as selected for either
        // spelling.
        return !ProfileAccentPalette.signatures(forAccent: current)
            .isDisjoint(with: ProfileAccentPalette.signatures(forAccent: name))
    }

    private func iconPreviewName(_ profile: Profile, draftIcon: String?) -> String {
        let raw = (draftIcon ?? profile.icon ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if !raw.isEmpty, NSImage(systemSymbolName: raw, accessibilityDescription: nil) != nil {
            return raw
        }
        return profile.kind == .team ? "person.3.fill" : "person.fill"
    }

    private func teamEditor(_ profile: Profile) -> some View {
        let context = model.draft?.team?.context ?? profile.teamContext
            ?? TeamContext(memberSource: .manual)
        let memberLogins = visibleTeamLogins(context)
        return VStack(alignment: .leading, spacing: 12) {
            GroupBox("Team Roster") {
                VStack(alignment: .leading, spacing: 10) {
                    ProfileLabeledRow("Source") {
                        Picker("Source", selection: teamBinding(\.memberSource, fallback: context.memberSource)) {
                            Text("Manual").tag(MemberSource.manual)
                            Text("GitHub Team").tag(MemberSource.githubTeam)
                            Text("Hybrid").tag(MemberSource.hybrid)
                        }
                        .labelsHidden()
                        .pickerStyle(.segmented)
                        .accessibilityLabel("Source")
                        .accessibilityIdentifier("settings-profile-team-source")
                    }
                    if context.memberSource != .manual {
                        Text("GitHub Team")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                        ProfileLabeledRow("Organization", required: true) {
                            CandidateField(
                                prompt: "e.g. SampleOrg",
                                text: Binding(
                                    get: { context.githubTeam?.org ?? "" },
                                    set: { setTeamOrganization($0, context: context) }
                                ),
                                candidates: CandidateMatching.deduplicated(
                                    inputCandidates.organizations
                                        + (directory?.current.organizations ?? [])
                                ),
                                identifier: "settings-profile-team-org"
                            )
                        }
                        ProfileLabeledRow("Team Slug", required: true) {
                            CandidateField(
                                prompt: "e.g. backend",
                                text: Binding(
                                    get: { context.githubTeam?.slug ?? "" },
                                    set: { setTeamSlug($0, context: context) }
                                ),
                                candidates: CandidateMatching.deduplicated(
                                    inputCandidates.teamSlugs(in: context.githubTeam?.org ?? "")
                                        + (directory?.current.teams[context.githubTeam?.org.lowercased() ?? ""] ?? [])
                                ),
                                identifier: "settings-profile-team-slug"
                            )
                        }
                        ProfileLabeledRow("Sync") {
                            HStack(spacing: 8) {
                                Text(teamSyncSummary(context.githubTeam))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                                    .accessibilityIdentifier("settings-profile-team-sync-status")
                                Spacer(minLength: 4)
                                Button(model.isRefreshingRoster ? "Syncing…" : "Sync Now") {
                                    Task { await model.syncTeamRoster() }
                                }
                                .disabled(model.isRefreshingRoster)
                                .fixedSize()
                                .accessibilityIdentifier("settings-profile-team-sync")
                            }
                        }
                    }
                    ProfileLabeledRow("Members") {
                        VStack(alignment: .leading, spacing: 8) {
                            HStack(spacing: 8) {
                                CandidateField(
                                    prompt: "Add by GitHub login…",
                                    text: $newMember,
                                    candidates: inputCandidates.members(
                                        inTeamSlug: context.githubTeam?.slug ?? "",
                                        organization: context.githubTeam?.org ?? "",
                                        draftMembers: context.members.map(\.login)
                                    ),
                                    identifier: "settings-profile-team-new-member"
                                )
                                Button("Add") {
                                    addMember(newMember, context: context)
                                }
                                .disabled(newMember.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                                .fixedSize()
                                .accessibilityIdentifier("settings-profile-team-add-member")
                            }
                            if memberLogins.isEmpty {
                                Text(context.memberSource == .manual
                                    ? "A hand-written roster needs at least one member."
                                    : "No members yet. Sync the team or add a login above.")
                                    .font(.caption)
                                    .foregroundStyle(context.memberSource == .manual ? .orange : .secondary)
                            } else if memberLogins.count > 6 {
                                ScrollView(.vertical) {
                                    memberRows(memberLogins, context: context)
                                        .padding(.trailing, 4)
                                }
                                .frame(maxHeight: 200)
                                .accessibilityIdentifier("settings-profile-team-members-scroll")
                            } else {
                                memberRows(memberLogins, context: context)
                            }
                        }
                    }
                }
                .padding(.vertical, 6)
            }

        }
    }

    private func memberRows(_ logins: [String], context: TeamContext) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(logins, id: \.self) { login in
                memberRow(login, context: context)
            }
        }
    }

    private func visibleTeamLogins(_ context: TeamContext) -> [String] {
        ProfileTeamRosterEditing.visibleLogins(in: context, now: Date())
    }

    private func memberSourceBadge(_ login: String, context: TeamContext) -> String {
        let inManual = context.members.contains { $0.login.caseInsensitiveCompare(login) == .orderedSame }
        let inRemote = context.githubTeam?.logins.contains { $0.caseInsensitiveCompare(login) == .orderedSame } == true
        if context.memberSource == .manual { return String(localized: "Manual") }
        if case .failed = TeamSyncOutcome.derive(
            lastFailure: context.githubTeam?.lastFailure,
            lastSyncedAt: context.githubTeam?.lastSyncedAt
        ) {
            return String(localized: "Manual")
        }
        if context.memberSource == .githubTeam {
            return inRemote && context.githubTeam?.logins.isEmpty == false
                ? String(localized: "GitHub")
                : String(localized: "Manual")
        }
        if inManual && inRemote { return String(localized: "Both") }
        return inRemote ? String(localized: "GitHub") : String(localized: "Manual")
    }

    private func memberRow(_ login: String, context: TeamContext) -> some View {
        let hours = slaBinding(login, context: context).wrappedValue
        return HStack(spacing: 8) {
            Text("@\(login)")
                .fontWeight(.medium)
                .lineLimit(1)
                .truncationMode(.middle)
            Text(memberSourceBadge(login, context: context))
                .font(.caption2)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(Capsule().fill(Color.secondary.opacity(0.12)))
                .fixedSize()
            Spacer(minLength: 4)
            Menu {
                Button("No SLA override") { setMemberSLA(nil, login: login, context: context) }
                Divider()
                ForEach(slaChoices(for: hours), id: \.self) { value in
                    Button("\(value) hours") { setMemberSLA(value, login: login, context: context) }
                        .accessibilityIdentifier("settings-profile-team-sla-option-\(login)-\(value)")
                }
            } label: {
                Text(hours.map { "SLA \($0)h" } ?? "SLA default")
                    .lineLimit(1)
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .accessibilityLabel("SLA for \(login)")
            .accessibilityIdentifier("settings-profile-team-sla-\(login)")
            Button {
                updateTeam(context) { value in
                    value.members.removeAll { $0.login.caseInsensitiveCompare(login) == .orderedSame }
                    if let key = value.memberOverrides.keys.first(where: { $0.caseInsensitiveCompare(login) == .orderedSame }) {
                        value.memberOverrides[key]?.slaHours = nil
                    }
                }
            } label: {
                Image(systemName: "trash")
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.borderless)
            .help("Remove @\(login)")
            .accessibilityLabel("Remove \(login)")
            .accessibilityIdentifier("settings-profile-team-remove-\(login)")
            .disabled(isRemoteOnlyMember(login, context: context))
        }
        .padding(.vertical, 3)
    }

    private func slaChoices(for current: Int?) -> [Int] {
        var values = [4, 8, 12, 24, 48]
        if let current, !values.contains(current) { values.append(current); values.sort() }
        return values
    }

    private func setMemberSLA(_ hours: Int?, login: String, context: TeamContext) {
        updateTeam(context) { team in
            let key = team.memberOverrides.keys.first { $0.caseInsensitiveCompare(login) == .orderedSame } ?? login
            var override = team.memberOverrides[key] ?? MemberOverride()
            override.slaHours = hours
            team.memberOverrides[key] = override
        }
    }

    private func isRemoteOnlyMember(_ login: String, context: TeamContext) -> Bool {
        let isManual = context.members.contains { $0.login.caseInsensitiveCompare(login) == .orderedSame }
        let isRemote = context.memberSource != .manual
            && context.githubTeam?.logins.contains { $0.caseInsensitiveCompare(login) == .orderedSame } == true
        return isRemote && !isManual
    }

    private func advanced(_ profile: Profile) -> some View {
        guard model.draft != nil else { return AnyView(EmptyView()) }
        return AnyView(VStack(alignment: .leading, spacing: 12) {
            GroupBox {
                VStack(alignment: .leading, spacing: 10) {
                    Text("Blocker Rules")
                        .font(.headline)
                    Picker("Blocker rules preset", selection: presetBinding) {
                        Text("Relaxed (48h)").tag(BlockerRulesPreset.relaxed)
                        Text("Standard (24h)").tag(BlockerRulesPreset.standard)
                        Text("Strict Release (12h)").tag(BlockerRulesPreset.releaseWatch)
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityLabel("Blocker Rules")
                    .accessibilityIdentifier("settings-profile-blocker-preset")
                    DisclosureGroup("Custom Thresholds", isExpanded: $showCustomThresholds) {
                        blockerRulesEditor
                    }
                    .accessibilityIdentifier("settings-profile-custom-thresholds")
                }
                .padding(.vertical, 6)
            }

            DisclosureGroup("Menu Bar Badge Policy", isExpanded: $showBadgePolicy) {
                badgePolicyEditor
            }
            .accessibilityIdentifier("settings-profile-badge-policy")

            DisclosureGroup("Inactive Profile Behavior", isExpanded: $showInactiveBehavior) {
                inactiveBehaviorEditor
            }
            .accessibilityIdentifier("settings-profile-inactive-behavior")

            if profile.kind == .team {
                DisclosureGroup("Team Ops Thresholds", isExpanded: $showTeamOpsThresholds) {
                    teamOpsThresholdsEditor
                }
                .accessibilityIdentifier("settings-profile-teamops-thresholds")
            }

            DisclosureGroup("Per-view refresh policy", isExpanded: $showRefreshPolicies) {
                refreshPolicyEditor
            }
            .accessibilityIdentifier("settings-profile-refresh-policies")

            if profile.id != "personal-default" {
                HStack {
                    Spacer(minLength: 0)
                    Button("Delete Profile…", role: .destructive) {
                        pendingDelete = PendingProfileDelete(
                            id: profile.id,
                            name: model.draft?.basics.name ?? profile.name,
                            revision: model.draft?.baseRevision ?? 0,
                            activeProfileID: model.activeProfileID
                        )
                    }
                    .disabled(model.hasUnsavedWork || model.isReadOnly)
                    .help(model.hasUnsavedWork ? "Save or discard changes before deleting this profile." : "Delete this profile")
                    .accessibilityIdentifier("settings-profile-delete")
                }
                .padding(.top, 4)
            }
        })
    }

    private var badgePolicyEditor: some View {
        VStack(alignment: .leading, spacing: 10) {
            ProfileLabeledRow("Custom badge") {
                Toggle("Use a custom badge policy", isOn: Binding(
                    get: { model.draft?.advanced.badgePolicy != nil },
                    set: { enabled in
                        model.updateDraft {
                            $0.advanced.badgePolicy = enabled
                                ? ($0.advanced.badgePolicy ?? BadgePolicy())
                                : nil
                        }
                    }
                ))
                .labelsHidden()
                .accessibilityLabel("Use a custom badge policy")
                .accessibilityIdentifier("settings-profile-badge-custom")
            }
            if let policy = model.draft?.advanced.badgePolicy {
                ProfileLabeledRow("Count Mode") {
                    Picker("Count Mode", selection: Binding(
                        get: { policy.countMode },
                        set: { mode in
                            model.updateDraft { $0.advanced.badgePolicy?.countMode = mode }
                        }
                    )) {
                        Text("Action required").tag(BadgeCountMode.actionRequired)
                        Text("All open").tag(BadgeCountMode.allOpen)
                        Text("Blocked only").tag(BadgeCountMode.blockedOnly)
                    }
                    .labelsHidden()
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityIdentifier("settings-profile-badge-count-mode")
                }
                ProfileLabeledRow("Views") {
                    let views = model.draft?.views ?? []
                    VStack(alignment: .leading, spacing: 4) {
                        if views.isEmpty {
                            Text("No views in this profile yet.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        } else {
                            ForEach(views, id: \.id) { view in
                                Toggle(isOn: badgeViewBinding(view.id)) {
                                    Text(LocalizedStringKey(view.titleKey ?? view.name))
                                }
                                .toggleStyle(.checkbox)
                                .accessibilityIdentifier("settings-profile-badge-view-\(view.id)")
                            }
                        }
                    }
                }
            }
        }
        .padding(.vertical, 6)
    }

    private var inactiveBehaviorEditor: some View {
        VStack(alignment: .leading, spacing: 10) {
            ProfileLabeledRow("Background refresh") {
                Toggle("Keep refreshing in the background", isOn: Binding(
                    get: { (model.draft?.advanced.inactiveBehavior.polling ?? .suspend) == .continue },
                    set: { enabled in
                        model.updateDraft { $0.advanced.inactiveBehavior.polling = enabled ? .continue : .suspend }
                    }
                ))
                .labelsHidden()
                .accessibilityLabel("Background refresh")
                .accessibilityIdentifier("settings-profile-inactive-background-refresh")
            }
            ProfileLabeledRow("Digest") {
                Toggle("Allow digest notifications", isOn: Binding(
                    get: { (model.draft?.advanced.inactiveBehavior.notifications ?? .mute) == .allow },
                    set: { enabled in
                        model.updateDraft { $0.advanced.inactiveBehavior.notifications = enabled ? .allow : .mute }
                    }
                ))
                .labelsHidden()
                .accessibilityLabel("Digest notifications")
                .accessibilityIdentifier("settings-profile-inactive-digest")
            }
            ProfileLabeledRow("Menu bar badge") {
                Toggle("Include in the menu bar badge", isOn: Binding(
                    get: { (model.draft?.advanced.inactiveBehavior.badge ?? .exclude) == .include },
                    set: { enabled in
                        model.updateDraft { $0.advanced.inactiveBehavior.badge = enabled ? .include : .exclude }
                    }
                ))
                .labelsHidden()
                .accessibilityLabel("Include in the menu bar badge")
                .accessibilityIdentifier("settings-profile-inactive-badge")
            }
            Text("Inactive profiles stay quiet by default. Background refresh, badges and digest notifications use extra GitHub quota and battery; digests are still sent at most once every 30 minutes and only when there is new work.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("settings-profile-inactive-quota-note")
        }
        .padding(.vertical, 6)
    }

    private var teamOpsThresholdsEditor: some View {
        let team = model.draft?.team?.context ?? TeamContext(memberSource: .manual)
        return VStack(alignment: .leading, spacing: 10) {
            ProfileLabeledRow("Overdue review hours") {
                numberField(
                    "Overdue review hours",
                    teamIntBinding(\.loadThresholds.overdueReviewHours, fallback: team.loadThresholds.overdueReviewHours)
                )
                .accessibilityIdentifier("settings-profile-teamops-overdue-hours")
            }
            ProfileLabeledRow("Busy open reviews") {
                numberField(
                    "Busy open reviews",
                    teamIntBinding(\.loadThresholds.busyOpenReviews, fallback: team.loadThresholds.busyOpenReviews)
                )
                .accessibilityIdentifier("settings-profile-teamops-busy-reviews")
            }
            ProfileLabeledRow("CI common cause") {
                numberField(
                    "Common-cause CI failures",
                    teamIntBinding(\.ciCommonCauseThreshold, fallback: team.ciCommonCauseThreshold)
                )
                .accessibilityIdentifier("settings-profile-teamops-ci-common-cause")
            }
            ProfileLabeledRow("Nudge template") {
                VStack(alignment: .leading, spacing: 4) {
                    TextField("", text: teamStringBinding(\.nudgeTemplate, fallback: team.nudgeTemplate))
                        .labelsHidden()
                        .textFieldStyle(.roundedBorder)
                        .accessibilityLabel("Nudge template")
                        .accessibilityIdentifier("settings-profile-teamops-nudge")
                    Text("Variables: {login}, {repo}, {number}. The CI common-cause alert needs this many pull requests.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .padding(.vertical, 6)
    }

    private var refreshPolicyEditor: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(model.draft?.views ?? [], id: \.id) { view in
                VStack(alignment: .leading, spacing: 4) {
                    Text(LocalizedStringKey(view.titleKey ?? view.name))
                        .font(.callout.weight(.medium))
                    ProfileLabeledRow("Refresh mode") {
                        Picker("Refresh mode", selection: refreshModeBinding(for: view.id)) {
                            Text("On demand").tag(ViewRefreshMode.onDemand)
                            Text("Background").tag(ViewRefreshMode.background)
                            Text("Manual").tag(ViewRefreshMode.manual)
                        }
                        .labelsHidden()
                        .accessibilityIdentifier("settings-profile-refresh-mode-\(view.id)")
                    }
                    ProfileLabeledRow("Interval (seconds)") {
                        numberField("Interval (seconds)", refreshIntBinding(for: view.id, keyPath: \.intervalSeconds))
                            .accessibilityIdentifier("settings-profile-refresh-interval-\(view.id)")
                    }
                    ProfileLabeledRow("Max items") {
                        numberField("Max items", refreshIntBinding(for: view.id, keyPath: \.maxItems))
                            .accessibilityIdentifier("settings-profile-refresh-max-items-\(view.id)")
                    }
                    if let issue = view.refreshPolicy.validationIssues.first {
                        Text(issue.message)
                            .font(.caption)
                            .foregroundStyle(.red)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityIdentifier("settings-profile-refresh-error-\(view.id)")
                    }
                }
                .padding(.vertical, 4)
            }
        }
        .padding(.top, 6)
    }

    /// Every refresh-policy edit lands in the Views draft the page and the window Save share, so
    /// the same field is saved by the same transaction and validated by the same rules.
    private func updateRefreshPolicy(_ id: String, _ change: (inout ViewRefreshPolicy) -> Void) {
        if viewsModel.editingProfileID == model.selectedProfileID {
            viewsModel.updateRefreshPolicy(id, change)
        } else {
            model.updateDraft { draft in
                guard let index = draft.views.firstIndex(where: { $0.id == id }) else { return }
                change(&draft.views[index].refreshPolicy)
            }
        }
    }

    private func refreshModeBinding(for id: String) -> Binding<ViewRefreshMode> {
        Binding(
            get: {
                model.draft?.views.first { $0.id == id }?.refreshPolicy.mode
                    ?? ViewRefreshPolicy().mode
            },
            set: { mode in
                updateRefreshPolicy(id) { $0.mode = mode }
            }
        )
    }

    private func refreshIntBinding(
        for id: String,
        keyPath: WritableKeyPath<ViewRefreshPolicy, Int>
    ) -> Binding<Int> {
        Binding(
            get: {
                model.draft?.views.first { $0.id == id }?.refreshPolicy[keyPath: keyPath]
                    ?? ViewRefreshPolicy()[keyPath: keyPath]
            },
            set: { value in
                updateRefreshPolicy(id) { $0[keyPath: keyPath] = value }
            }
        )
    }

    private var blockerRulesEditor: some View {
        VStack(alignment: .leading, spacing: 6) {
            ruleField("Stale after hours", keyPath: \.staleHours)
            ruleField("Unassigned review hours", keyPath: \.unassignedReviewHours)
            Toggle("Treat drafts as blocked", isOn: rulesBinding(\.treatDraftAsBlocked))
            Toggle("Exclude weekends from staleness", isOn: rulesBinding(\.excludeWeekendsForStaleness))
            Toggle("Ignore bot-only threads", isOn: rulesBinding(\.ignoreBotOnlyThreads))
            Toggle("Treat optional CI failures as blocked", isOn: rulesBinding(\.treatOptionalCIFailureAsBlocked))
            Toggle("Allow ready without review", isOn: rulesBinding(\.allowReadyWithoutReview))
        }
        .padding(.top, 6)
    }

    private func ruleField(_ title: LocalizedStringKey, keyPath: WritableKeyPath<BlockerRules, Int>) -> some View {
        ProfileLabeledRow(title) {
            numberField(title, Binding(
                get: { model.draft?.advanced.defaultBlockerRules[keyPath: keyPath] ?? 0 },
                set: { value in model.updateDraft { $0.advanced.defaultBlockerRules[keyPath: keyPath] = max(1, value) } }
            ))
        }
    }

    private func numberField(_ title: LocalizedStringKey, _ value: Binding<Int>) -> some View {
        TextField("", value: value, format: .number, prompt: Text("e.g. 24"))
            .labelsHidden()
            .textFieldStyle(.roundedBorder)
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityLabel(Text(title))
    }

    private var presetBinding: Binding<BlockerRulesPreset> {
        Binding(
            get: {
                guard let rules = model.draft?.advanced.defaultBlockerRules else { return .standard }
                return BlockerRulesPreset.allCases.first {
                    ProfileEditTransaction.rules(for: $0, current: rules).staleHours == rules.staleHours
                        && ProfileEditTransaction.rules(for: $0, current: rules).unassignedReviewHours == rules.unassignedReviewHours
                } ?? .standard
            },
            set: { preset in
                model.updateDraft {
                    $0.advanced.defaultBlockerRules = ProfileEditTransaction.rules(
                        for: preset,
                        current: $0.advanced.defaultBlockerRules
                    )
                }
            }
        )
    }

    private func rulesBinding<Value>(_ keyPath: WritableKeyPath<BlockerRules, Value>) -> Binding<Value> {
        Binding(
            get: { model.draft?.advanced.defaultBlockerRules[keyPath: keyPath] ?? BlockerRules()[keyPath: keyPath] },
            set: { value in model.updateDraft { $0.advanced.defaultBlockerRules[keyPath: keyPath] = value } }
        )
    }

    private func basicBinding<Value>(_ keyPath: WritableKeyPath<ProfileBasics, Value>) -> Binding<Value> {
        Binding(
            get: { model.draft?.basics[keyPath: keyPath] ?? ProfileEditTransaction.draft(for: model.selectedProfile ?? Profile(id: "", name: "", kind: .personal), revision: 0).basics[keyPath: keyPath] },
            set: { value in model.updateDraft { $0.basics[keyPath: keyPath] = value } }
        )
    }

    private func optionalBinding(_ keyPath: WritableKeyPath<ProfileBasics, String?>) -> Binding<String> {
        Binding(
            get: { model.draft?.basics[keyPath: keyPath] ?? "" },
            set: { value in
                model.updateDraft { $0.basics[keyPath: keyPath] = value.isEmpty ? nil : value }
            }
        )
    }

    private func teamBinding<Value>(
        _ keyPath: WritableKeyPath<TeamContext, Value>,
        fallback: Value
    ) -> Binding<Value> {
        Binding(
            get: { model.draft?.team?.context[keyPath: keyPath] ?? fallback },
            set: { value in updateTeam(model.draft?.team?.context ?? TeamContext(memberSource: .manual)) { $0[keyPath: keyPath] = value } }
        )
    }

    private func teamIntBinding(
        _ keyPath: WritableKeyPath<TeamContext, Int>,
        fallback: Int
    ) -> Binding<Int> {
        Binding(
            get: { model.draft?.team?.context[keyPath: keyPath] ?? fallback },
            set: { value in updateTeam(model.draft?.team?.context ?? TeamContext(memberSource: .manual)) { $0[keyPath: keyPath] = max(1, value) } }
        )
    }

    private func teamStringBinding(
        _ keyPath: WritableKeyPath<TeamContext, String>,
        fallback: String
    ) -> Binding<String> {
        Binding(
            get: { model.draft?.team?.context[keyPath: keyPath] ?? fallback },
            set: { value in updateTeam(model.draft?.team?.context ?? TeamContext(memberSource: .manual)) { $0[keyPath: keyPath] = value } }
        )
    }

    private func badgeViewBinding(_ viewID: String) -> Binding<Bool> {
        Binding(
            get: { model.draft?.advanced.badgePolicy?.includeViewIds.contains(viewID) == true },
            set: { included in
                model.updateDraft {
                    var policy = $0.advanced.badgePolicy ?? BadgePolicy()
                    if included {
                        if !policy.includeViewIds.contains(viewID) {
                            policy.includeViewIds.append(viewID)
                        }
                    } else {
                        policy.includeViewIds.removeAll { $0 == viewID }
                    }
                    $0.advanced.badgePolicy = policy
                }
            }
        )
    }

    private func slaBinding(_ login: String, context: TeamContext) -> Binding<Int?> {
        Binding(
            get: {
                context.memberOverrides.first { $0.key.caseInsensitiveCompare(login) == .orderedSame }?.value.slaHours
            },
            set: { value in
                updateTeam(context) { team in
                    let key = team.memberOverrides.keys.first { $0.caseInsensitiveCompare(login) == .orderedSame } ?? login
                    var override = team.memberOverrides[key] ?? MemberOverride()
                    override.slaHours = value
                    team.memberOverrides[key] = override
                }
            }
        )
    }

    private func updateTeam(_ original: TeamContext, _ change: (inout TeamContext) -> Void) {
        var context = original
        change(&context)
        model.updateDraft { $0.team = TeamDraft(context: context) }
    }

    private func setTeamOrganization(_ organization: String, context: TeamContext) {
        updateTeam(context) { team in
            var cache = team.githubTeam ?? GitHubTeamCache(org: "", slug: "")
            if cache.org.caseInsensitiveCompare(organization) != .orderedSame {
                cache = GitHubTeamCache(org: organization, slug: cache.slug)
            }
            cache.org = organization
            team.githubTeam = cache
        }
    }

    private func setTeamSlug(_ slug: String, context: TeamContext) {
        updateTeam(context) { team in
            var cache = team.githubTeam ?? GitHubTeamCache(org: "", slug: "")
            if cache.slug.caseInsensitiveCompare(slug) != .orderedSame {
                cache = GitHubTeamCache(org: cache.org, slug: slug)
            }
            cache.slug = slug
            team.githubTeam = cache
        }
    }

    private func addMember(_ raw: String, context: TeamContext) {
        guard let updated = ProfileTeamRosterEditing.addingMember(raw, to: context) else { return }
        updateTeam(context) { $0 = updated }
        newMember = ""
    }

    private func teamSyncSummary(_ cache: GitHubTeamCache?) -> String {
        guard let cache else { return String(localized: "Never synced.") }
        if let failure = cache.lastFailure {
            return String(localized: "Last attempt failed: \(failure.reason)")
        }
        guard let at = cache.lastSyncedAt else { return String(localized: "Never synced.") }
        return String(
            localized: "Last synced \(at.formatted(date: .abbreviated, time: .shortened)): \(cache.logins.count) members."
        )
    }

    private func requestSelect(_ id: String) {
        guard id != model.selectedProfileID else { return }
        guard model.hasUnsavedWork || viewsModel.hasUnsavedWork else {
            model.selectProfile(id)
            return
        }
        pendingProfileID = id
        showSwitchConfirmation = true
    }

    private func finishProfileSwitch(_ answer: SettingsViewsLeaveGuard.Answer) {
        guard let pendingProfileID else { return }
        self.pendingProfileID = nil
        switch answer {
        case .save:
            guard saveProfileDraft() else { return }
        case .discard:
            model.discard()
            viewsModel.reload()
        case .cancel:
            return
        }
        if model.selectProfile(pendingProfileID) {
            viewsModel.reload()
        }
    }

    private func saveProfileDraft() -> Bool {
        viewsModel.commitEditing()
        guard viewsModel.editor == nil else { return false }
        adoptViewsDraft()
        guard model.save() else { return false }
        viewsModel.reload()
        return true
    }
}

enum ProfileAgentCLILocator {
    static let previewLauncherEnvironmentKey = "GHPR_AGENT_PROMPT_CLI"
    static let productionBundleIdentifier = "com.xiaocang.PRDashboard"

    enum Resolution: Equatable {
        case executable(String)
        case previewLauncherMissing
        case notInstalled
    }

    /// The login account's home, not `NSHomeDirectory()`: a fixture/preview may launch with
    /// `CFFIXED_USER_HOME` pointing at a sandbox, while the Agent's shell expands `$HOME` to the
    /// login account's home. Only the login home may be replaced with `"$HOME"` in the Prompt.
    static func accountHomeDirectory() -> String {
        guard let account = getpwuid(getuid()), let directory = account.pointee.pw_dir else { return "" }
        return String(cString: directory)
    }

    static func resolve(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        bundleURL: URL = Bundle.main.bundleURL,
        bundleIdentifier: String? = Bundle.main.bundleIdentifier,
        loginHomeDirectory: String = ProfileAgentCLILocator.accountHomeDirectory(),
        fileManager: FileManager = .default,
        stableInstallPaths: [String]? = nil
    ) -> Resolution {
        let identifier = bundleIdentifier ?? ""
        let hasPreviewLauncherValue = environment.keys.contains(previewLauncherEnvironmentKey)
        let previewIdentity = hasPreviewLauncherValue
            || (!identifier.isEmpty && identifier != productionBundleIdentifier)
        if previewIdentity {
            guard let launcher = environment[previewLauncherEnvironmentKey],
                  isExecutableFile(launcher, fileManager: fileManager) else {
                return .previewLauncherMissing
            }
            return .executable(standardized(launcher))
        }

        let bundleCandidates = [
            bundleURL.appendingPathComponent("Contents/Resources/ghpr").path,
            bundleURL.appendingPathComponent("Contents/MacOS/ghpr").path,
            bundleURL.appendingPathComponent("Contents/Helpers/ghpr").path
        ]
        for candidate in bundleCandidates where isExecutableFile(candidate, fileManager: fileManager) {
            return .executable(standardized(candidate))
        }

        let home = normalizedLoginHome(loginHomeDirectory)
        let stable = stableInstallPaths ?? defaultStableInstallPaths(home: home)
        for candidate in stable where isExecutableFile(candidate, fileManager: fileManager) {
            return .executable(standardized(candidate))
        }

        let pathDirectories = (environment["PATH"] ?? "").split(separator: ":", omittingEmptySubsequences: true)
        for directory in pathDirectories {
            let absolute = String(directory)
            guard absolute.hasPrefix("/") else { continue }
            let candidate = URL(fileURLWithPath: absolute).appendingPathComponent("ghpr").path
            if isExecutableFile(candidate, fileManager: fileManager) {
                return .executable(standardized(candidate))
            }
        }
        return .notInstalled
    }

    /// A shell token that can be pasted as the first word of every command. Paths under the login
    /// home use `"$HOME"` followed by a single-quoted relative suffix; other paths are entirely
    /// single-quoted, so spaces, quotes and shell metacharacters survive intact.
    static func commandToken(for executablePath: String, loginHomeDirectory: String) -> String {
        let path = standardized(executablePath)
        let home = normalizedLoginHome(loginHomeDirectory)
        if !home.isEmpty {
            if path == home { return "\"$HOME\"" }
            if path.hasPrefix(home + "/") {
                let relative = "/" + String(path.dropFirst(home.count + 1))
                return "\"$HOME\"" + singleQuoted(relative)
            }
        }
        return singleQuoted(path)
    }

    static func isExecutableFile(_ path: String, fileManager: FileManager = .default) -> Bool {
        guard path.hasPrefix("/"), isSafeForMarkdownCode(path) else { return false }
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: path, isDirectory: &isDirectory), !isDirectory.boolValue else {
            return false
        }
        return fileManager.isExecutableFile(atPath: path)
    }

    /// Paths are rendered inside Markdown inline code, so a backtick or any control/newline
    /// character would truncate or split the snippet. Sizes with ordinary spaces and single
    /// quotes remain valid and are shell-quoted when rendered.
    private static func isSafeForMarkdownCode(_ path: String) -> Bool {
        path.unicodeScalars.allSatisfy { scalar in
            scalar.value >= 0x20
                && scalar.value != 0x7F
                && scalar != "`"
                && !CharacterSet.newlines.contains(scalar)
        }
    }

    private static func defaultStableInstallPaths(home: String) -> [String] {
        var paths = [
            "/opt/homebrew/bin/ghpr",
            "/usr/local/bin/ghpr"
        ]
        if !home.isEmpty {
            paths.append(home + "/.local/bin/ghpr")
        }
        return paths
    }

    private static func standardized(_ path: String) -> String {
        URL(fileURLWithPath: path).standardizedFileURL.path
    }

    private static func normalizedLoginHome(_ path: String) -> String {
        guard !path.isEmpty else { return "" }
        var home = URL(fileURLWithPath: path).standardizedFileURL.path
        while home.count > 1 && home.hasSuffix("/") { home.removeLast() }
        return home == "/" ? "" : home
    }

    private static func singleQuoted(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}

enum ProfileAgentPrompt {
    static func make(
        profiles: [Profile],
        activeProfileID: String,
        cli: ProfileAgentCLILocator.Resolution,
        loginHomeDirectory: String = ProfileAgentCLILocator.accountHomeDirectory()
    ) -> String {
        let validProfiles = profiles.compactMap { profile -> (id: String, kind: String)? in
            guard let id = safeProfileID(profile.id) else { return nil }
            return (id, profile.kind.rawValue)
        }
        let active = safeProfileID(activeProfileID).flatMap { activeID in
            validProfiles.first { $0.id == activeID }
        }
        let activeJSON: Any = active.map { ["id": $0.id, "type": $0.kind] as Any } ?? NSNull()
        let goal = """
        User's goal:
        > (Describe what you want, for example: create a release-watching Profile for the current repository, or adjust the four Menu Bar views.)
        """

        switch cli {
        case .executable(let path):
            let invocation = ProfileAgentCLILocator.commandToken(
                for: path,
                loginHomeDirectory: loginHomeDirectory
            )
            let contextJSON = encodeContext([
                "cliCommand": invocation,
                "activeProfile": activeJSON,
                "existingProfileIDs": validProfiles.map(\.id)
            ])
            return """
            You are helping configure the local ghpr-view macOS app using its local `ghpr` CLI. Do not use MCP tools.

            Local context (JSON):
            ```json
            \(contextJSON)
            ```
            CLI invocation: `\(invocation)` (already shell-quoted). Use this exact executable for every command below; do not substitute bare `ghpr`, rely on a previous `export`, or scan for another installation. Do not print or include other absolute local paths.

            Follow this workflow:
            1. Run `\(invocation) profile list --json` and `\(invocation) profile --help` first to inspect current profiles, the exact revision, and supported commands. If an older build exits non-zero for `--help`, you may still read its usage output to detect supported commands. For an existing profile, run `\(invocation) profile export <id>` to inspect its current JSON. Use the help usage as the capability probe: check whether it lists the `profile apply` subcommand (the help body may still print `ghpr profile apply <path|-> --id <profile-id> --revision N [--dry-run] [--json]`). When it lists `profile apply`, edit the exported package (or pass it via stdin `-`) and validate with `\(invocation) profile apply <path|-> --id <profile-id> --revision N --dry-run`; when it is absent, use only the supported `create`/`edit`/`import`/`use` subcommands through the same executable (pass the current `--revision N` wherever help lists it, including `\(invocation) profile import <path|-> --revision N`) and explain any limits. If the user is in a git repository, you may inspect `git remote -v` to infer org/repo names.
            2. If the goal is unclear, ask at most two concise questions.
            3. Prepare and validate the complete change. `--dry-run` uses the same validation without writing. Before writing, show a compact preview table with Profile name, type, accent, notification mode; the four Menu Bar slots (Slot 1 is always All); added or changed Search/Milestone views and BlockerRules; and Team roster, GitHub Team, and SLA when relevant.
            4. Wait for the user's explicit confirmation before any write. Then use the exact current `--revision` required by the supported command. Treat `revision` as an exact decimal integer: copy it verbatim between JSON and command-line arguments, and never parse, store, or reformat it as a floating-point number. A revision conflict fails and must not be retried automatically: re-read the profiles, update the preview, and ask again.
            5. Keep GitHub strictly read-only. Never read, request, print, or modify credentials or tokens. Keep new custom view notifications off (`notifications.mode = "off"`). Do not include credentials, shell environment, socket paths, or unrelated local file paths in output.

            \(goal)
            """
        case .previewLauncherMissing:
            let contextJSON = encodeContext([
                "cliCommand": NSNull(),
                "activeProfile": activeJSON,
                "existingProfileIDs": validProfiles.map(\.id)
            ])
            return """
            You are helping configure the local ghpr-view macOS app using its local `ghpr` CLI. Do not use MCP tools.

            Local context (JSON):
            ```json
            \(contextJSON)
            ```
            This preview build could not find its dedicated `ghpr` launcher: the configured launcher path is missing or not executable. Do not fall back to another `ghpr` installation, socket, or PATH lookup. Tell the user the preview launcher is unavailable and ask them to relaunch the preview with a valid dedicated launcher, then copy this prompt again.

            \(goal)
            """
        case .notInstalled:
            let contextJSON = encodeContext([
                "cliCommand": NSNull(),
                "activeProfile": activeJSON,
                "existingProfileIDs": validProfiles.map(\.id)
            ])
            return """
            You are helping configure the local ghpr-view macOS app using its local `ghpr` CLI. Do not use MCP tools.

            Local context (JSON):
            ```json
            \(contextJSON)
            ```
            This Mac has no usable `ghpr` executable that the app could find in its built-in location, standard install directories, or GUI-visible PATH. Do not guess a path, scan version directories, or use another binary. Tell the user they have two options:
            - Install the `ghpr` CLI, then copy this prompt again so the app can resolve the installed executable.
            - Provide the full path to an existing executable `ghpr`. First verify that path is an executable file (for example with `test -x` and by running its `--help`), and only then continue with the profile workflow using that verified path directly in every command. Simply copying the prompt again after the user supplies a path will not let a Finder-launched app find it.

            Once the path is verified, keep the same guardrails: inspect with `profile list --json`, `profile --help`, and `profile export <id>`; preview every change and wait for explicit confirmation before writing; use `--dry-run` when supported and pass the exact decimal `--revision`; keep GitHub strictly read-only; never read or print credentials; and set `notifications.mode = "off"` for new custom views.

            \(goal)
            """
        }
    }

    private static func encodeContext(_ context: [String: Any]) -> String {
        if let data = try? JSONSerialization.data(withJSONObject: context, options: [.prettyPrinted, .sortedKeys]),
           let value = String(data: data, encoding: .utf8) {
            return value
        }
        return #"{"cliCommand":null,"activeProfile":null,"existingProfileIDs":[]}"#
    }

    private static func safeProfileID(_ value: String) -> String? {
        guard value.range(of: "^[a-z0-9][a-z0-9-_]{1,63}$", options: .regularExpression) != nil else {
            return nil
        }
        return value
    }
}

struct CopyAgentPromptButton: View {
    enum Style {
        case inline
        case compact
        case prominent
    }

    let copied: Bool
    let identifier: String
    var style: Style = .inline
    let action: () -> Void

    @ViewBuilder
    var body: some View {
        switch style {
        case .inline:
            Button(action: action) {
                label
                    .foregroundStyle(copied ? Color.green : Color.secondary)
            }
            .buttonStyle(.borderless)
            .help("Copy a prompt that lets Claude Code, Cursor, or Codex configure your profiles via the ghpr CLI.")
            .accessibilityIdentifier(identifier)
        case .compact:
            Button(action: action) {
                label
                    .font(.system(size: 10))
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .tint(copied ? Color.green : Color.accentColor)
            .help("Copy a prompt that lets Claude Code, Cursor, or Codex configure your profiles via the ghpr CLI.")
            .accessibilityIdentifier(identifier)
        case .prominent:
            Button(action: action) {
                label
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.regular)
            .tint(copied ? Color.green : Color.accentColor)
            .help("Copy a prompt that lets Claude Code, Cursor, or Codex configure your profiles via the ghpr CLI.")
            .accessibilityIdentifier(identifier)
        }
    }

    private var label: some View {
        Label(
            copied ? "Copied — paste into your agent" : "Copy Agent Prompt",
            systemImage: copied ? "checkmark" : "doc.on.doc"
        )
        .lineLimit(1)
        .minimumScaleFactor(0.8)
    }
}

enum CodingAgentBadges {
    static var accessibleSummary: String {
        String(localized: "Claude Code, Codex, VS Code, OpenCode, Pi, OMP, and more. Any Coding Agent that can run the ghpr CLI works too.")
    }
}

enum CodingAgentBadge: String, CaseIterable, Identifiable {
    case claudeCode
    case codex
    case vsCode
    case openCode
    case pi
    case omp

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .claudeCode: return "Claude Code"
        case .codex: return "Codex"
        case .vsCode: return "VS Code"
        case .openCode: return "OpenCode"
        case .pi: return "Pi"
        case .omp: return "OMP"
        }
    }

    var fillColors: [Color] {
        switch self {
        case .claudeCode:
            return [Color(red: 0xD9 / 255.0, green: 0x77 / 255.0, blue: 0x57 / 255.0)]
        case .codex:
            return [Color(red: 0x14 / 255.0, green: 0x14 / 255.0, blue: 0x16 / 255.0)]
        case .vsCode:
            return [Color(red: 0x00 / 255.0, green: 0x7A / 255.0, blue: 0xCC / 255.0)]
        case .openCode:
            return [Color(red: 0x27 / 255.0, green: 0x27 / 255.0, blue: 0x2A / 255.0)]
        case .pi:
            return [Color(red: 0x63 / 255.0, green: 0x66 / 255.0, blue: 0xF1 / 255.0)]
        case .omp:
            return [
                Color(red: 0xF5 / 255.0, green: 0x9E / 255.0, blue: 0x0B / 255.0),
                Color(red: 0xEC / 255.0, green: 0x48 / 255.0, blue: 0x99 / 255.0)
            ]
        }
    }
}

/// A vector-only Coding Agent badge: a rounded tile, a geometric mark, and a 0.5pt inner
/// highlight. No bitmaps, so it stays sharp at 16pt and adapts to either appearance.
struct CodingAgentBadgeMark: View {
    let badge: CodingAgentBadge
    let size: CGFloat

    var body: some View {
        Canvas { context, canvasSize in
            let scale = min(canvasSize.width, canvasSize.height)
            let bounds = CGRect(origin: .zero, size: canvasSize)
            let radius = scale * 0.28
            let tile = Path(roundedRect: bounds.insetBy(dx: 0.25, dy: 0.25), cornerRadius: radius)
            switch badge {
            case .omp:
                context.fill(tile, with: .linearGradient(
                    Gradient(colors: badge.fillColors),
                    startPoint: .zero,
                    endPoint: CGPoint(x: canvasSize.width, y: canvasSize.height)
                ))
            default:
                context.fill(tile, with: .color(badge.fillColors[0]))
            }

            func point(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
                CGPoint(x: x * scale, y: y * scale)
            }

            func stroke(_ path: Path, width: CGFloat, color: Color) {
                context.stroke(
                    path,
                    with: .color(color),
                    style: StrokeStyle(lineWidth: width, lineCap: .round, lineJoin: .round)
                )
            }

            func piPath(top: CGFloat, bottom: CGFloat, left: CGFloat, right: CGFloat) -> Path {
                let legLeft = left + (right - left) * 0.27
                let legRight = left + (right - left) * 0.73
                var path = Path()
                path.move(to: point(left, top))
                path.addLine(to: point(right, top))
                path.move(to: point(legLeft, top))
                path.addLine(to: point(legLeft - 0.03, bottom))
                path.move(to: point(legRight, top))
                path.addLine(to: point(legRight + 0.02, bottom))
                return path
            }

            switch badge {
            case .claudeCode:
                var burst = Path()
                let center = CGPoint(x: scale * 0.5, y: scale * 0.5)
                for index in 0..<8 {
                    let angle = CGFloat(index) * .pi / 4
                    burst.move(to: CGPoint(
                        x: center.x + cos(angle) * scale * 0.09,
                        y: center.y + sin(angle) * scale * 0.09
                    ))
                    burst.addLine(to: CGPoint(
                        x: center.x + cos(angle) * scale * 0.31,
                        y: center.y + sin(angle) * scale * 0.31
                    ))
                }
                stroke(burst, width: scale * 0.07, color: .white)
            case .codex:
                let emerald = Color(red: 0x10 / 255.0, green: 0xA3 / 255.0, blue: 0x7F / 255.0)
                var path = Path()
                path.move(to: point(0.23, 0.32))
                path.addLine(to: point(0.42, 0.50))
                path.addLine(to: point(0.23, 0.68))
                path.move(to: point(0.50, 0.68))
                path.addLine(to: point(0.76, 0.68))
                stroke(path, width: scale * 0.085, color: emerald)
            case .vsCode:
                var path = Path()
                path.move(to: point(0.68, 0.20))
                path.addLine(to: point(0.35, 0.50))
                path.addLine(to: point(0.68, 0.80))
                path.move(to: point(0.50, 0.30))
                path.addLine(to: point(0.29, 0.50))
                path.addLine(to: point(0.50, 0.70))
                stroke(path, width: scale * 0.08, color: .white)
            case .openCode:
                var path = Path()
                path.move(to: point(0.38, 0.28))
                path.addLine(to: point(0.24, 0.28))
                path.addLine(to: point(0.24, 0.72))
                path.addLine(to: point(0.38, 0.72))
                path.move(to: point(0.62, 0.28))
                path.addLine(to: point(0.76, 0.28))
                path.addLine(to: point(0.76, 0.72))
                path.addLine(to: point(0.62, 0.72))
                stroke(path, width: scale * 0.075, color: .white)
            case .pi:
                stroke(piPath(top: 0.36, bottom: 0.68, left: 0.29, right: 0.71), width: scale * 0.08, color: .white)
            case .omp:
                stroke(piPath(top: 0.42, bottom: 0.71, left: 0.24, right: 0.64), width: scale * 0.075, color: .white)
                var bolt = Path()
                bolt.move(to: point(0.77, 0.17))
                bolt.addLine(to: point(0.67, 0.33))
                bolt.addLine(to: point(0.74, 0.33))
                bolt.addLine(to: point(0.69, 0.47))
                stroke(bolt, width: scale * 0.06, color: .white)
            }

            let highlight = Path(
                roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5),
                cornerRadius: max(0, radius - 0.25)
            )
            context.stroke(highlight, with: .color(.white.opacity(0.32)), lineWidth: 0.5)
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

/// The six overlapping badges in the Profiles hero bar. The frame reserves the spread width so
/// hovering only moves the badges, never the title or the copy feedback beside them.
struct CodingAgentBadgeStack: View {
    var size: CGFloat = 18
    var overlap: CGFloat = 5
    var expandedSpacing: CGFloat = 2

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovering = false

    private var expandedWidth: CGFloat {
        let count = CGFloat(CodingAgentBadge.allCases.count)
        return count * size + (count - 1) * expandedSpacing
    }

    var body: some View {
        HStack(spacing: isHovering && !reduceMotion ? expandedSpacing : -overlap) {
            ForEach(CodingAgentBadge.allCases) { badge in
                CodingAgentBadgeMark(badge: badge, size: size)
                    .overlay(
                        RoundedRectangle(cornerRadius: size * 0.28, style: .continuous)
                            .strokeBorder(Color(nsColor: .windowBackgroundColor), lineWidth: 2)
                    )
            }
        }
        .frame(width: expandedWidth, alignment: .leading)
        .contentShape(Rectangle())
        .onHover { isHovering = $0 }
        .animation(reduceMotion ? nil : .spring(response: 0.18, dampingFraction: 0.72), value: isHovering)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: CodingAgentBadges.accessibleSummary))
        .help(Text(verbatim: CodingAgentBadges.accessibleSummary))
        .accessibilityIdentifier("settings-agent-badges")
    }
}

private final class ProfileIconPreviewContainer: NSView {
    let symbolImageView = NSImageView()

    override var intrinsicContentSize: NSSize {
        NSSize(width: 24, height: 24)
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        configureAccessibility()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        configureAccessibility()
    }

    private func configureAccessibility() {
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel(String(localized: "Icon preview"))
        setAccessibilityIdentifier("settings-profile-icon-preview")

        symbolImageView.imageScaling = .scaleProportionallyDown
        symbolImageView.setContentHuggingPriority(.required, for: .horizontal)
        symbolImageView.setContentHuggingPriority(.required, for: .vertical)
        symbolImageView.setAccessibilityElement(true)
        symbolImageView.setAccessibilityRole(.image)
        symbolImageView.setAccessibilityLabel(String(localized: "Icon preview"))
        symbolImageView.setAccessibilityIdentifier("settings-profile-icon-preview-symbol")
        symbolImageView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(symbolImageView)
        NSLayoutConstraint.activate([
            symbolImageView.widthAnchor.constraint(equalToConstant: 20),
            symbolImageView.heightAnchor.constraint(equalToConstant: 20),
            symbolImageView.centerXAnchor.constraint(equalTo: centerXAnchor),
            symbolImageView.centerYAnchor.constraint(equalTo: centerYAnchor)
        ])
    }
}

private struct ProfileIconPreview: NSViewRepresentable {
    let symbolName: String

    func makeNSView(context: Context) -> ProfileIconPreviewContainer {
        ProfileIconPreviewContainer()
    }

    func updateNSView(_ container: ProfileIconPreviewContainer, context: Context) {
        let configuration = NSImage.SymbolConfiguration(pointSize: 20, weight: .regular)
        container.symbolImageView.image = NSImage(
            systemSymbolName: symbolName,
            accessibilityDescription: String(localized: "Icon preview")
        )?.withSymbolConfiguration(configuration)
    }
}

/// The labelled badge legend used inside the New Profile hero card.
struct CodingAgentBadgesLegend: View {
    var body: some View {
        HStack(spacing: 6) {
            ForEach(CodingAgentBadge.allCases) { badge in
                HStack(spacing: 4) {
                    CodingAgentBadgeMark(badge: badge, size: 16)
                    Text(verbatim: badge.displayName)
                        .font(.caption2)
                        .lineLimit(1)
                }
            }
            Text("and more")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: CodingAgentBadges.accessibleSummary))
        .help(Text(verbatim: CodingAgentBadges.accessibleSummary))
        .accessibilityIdentifier("new-profile-agent-badges")
    }
}

/// The full-width hit area of the profile context menu. SwiftUI's borderless `Menu` only hit-tests
/// its intrinsic title, so the native menu is raised from a transparent AppKit button laid over the
/// visible profile row.
private struct ProfileSwitcherTrigger: NSViewRepresentable {
    let profiles: [Profile]
    let activeProfileID: String
    let selectedID: String
    let label: String
    let title: (Profile) -> String
    let onSelect: (String) -> Void

    final class Coordinator: NSObject {
        var profiles: [Profile] = []
        var activeProfileID = ""
        var title: (Profile) -> String = { $0.name }
        var onSelect: (String) -> Void = { _ in }

        @objc func showMenu(_ sender: NSButton) {
            guard !profiles.isEmpty else { return }
            let menu = NSMenu(title: String(localized: "Switch Profile"))
            // One plan for the whole list: automatic accents are resolved with every other
            // profile in view, so two automatic profiles never show the same dot.
            let plan = ProfileAccentAssignment.plan(for: profiles)
            for profile in profiles {
                let isActive = profile.id == activeProfileID
                let activeSuffix = isActive ? " · " + String(localized: "Active") : ""
                let itemTitle = title(profile) + activeSuffix
                let item = NSMenuItem(title: itemTitle, action: #selector(selectItem(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = profile.id
                item.state = isActive ? .on : .off
                item.image = Self.dotImage(plan.color(forProfileID: profile.id))
                item.setAccessibilityIdentifier("settings-profile-switch-item-\(profile.id)")
                menu.addItem(item)
            }
            menu.popUp(positioning: nil, at: NSPoint(x: 0, y: 0), in: sender)
        }

        @objc func selectItem(_ sender: NSMenuItem) {
            guard let id = sender.representedObject as? String else { return }
            onSelect(id)
        }

        private static func dotImage(_ color: NSColor) -> NSImage {
            let image = NSImage(size: NSSize(width: 8, height: 8))
            image.lockFocus()
            color.setFill()
            NSBezierPath(ovalIn: NSRect(x: 0, y: 0, width: 8, height: 8)).fill()
            image.unlockFocus()
            image.isTemplate = false
            return image
        }
    }

    final class TriggerButton: NSButton {
        override var intrinsicContentSize: NSSize {
            NSSize(width: NSView.noIntrinsicMetric, height: 32)
        }

        override func hitTest(_ point: NSPoint) -> NSView? {
            guard let superview else { return nil }
            let local = convert(point, from: superview)
            return bounds.contains(local) ? self : nil
        }

        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> TriggerButton {
        let button = TriggerButton(title: "", target: context.coordinator, action: #selector(Coordinator.showMenu(_:)))
        button.isBordered = false
        button.image = nil
        button.imagePosition = .noImage
        button.focusRingType = .none
        button.setAccessibilityElement(true)
        button.setAccessibilityRole(.menuButton)
        button.setAccessibilityIdentifier("settings-profile-switcher")
        button.setContentHuggingPriority(.required, for: .vertical)
        button.setContentCompressionResistancePriority(.required, for: .vertical)
        return button
    }

    func updateNSView(_ button: TriggerButton, context: Context) {
        let coordinator = context.coordinator
        coordinator.profiles = profiles
        coordinator.activeProfileID = activeProfileID
        coordinator.title = title
        coordinator.onSelect = onSelect
        button.setAccessibilityLabel(label)
        button.setAccessibilityValue(selectedID)
    }
}

/// A native `NSSegmentedControl` whose segments share the full right-pane width. SwiftUI's
/// segmented `Picker` keeps its intrinsic 393pt width even when its outer frame is wider.
private struct ProfileSectionSegmentedControl: NSViewRepresentable {
    @Binding var selection: ProfileSettingsSection

    private static let sections: [ProfileSettingsSection] = [.basicAndTeam, .viewsAndMenuBar, .advanced]
    private static var labels: [String] {
        [
            String(localized: "Basic & Team"),
            String(localized: "Views & Menu Bar"),
            String(localized: "Advanced")
        ]
    }

    final class Coordinator: NSObject {
        var selection: Binding<ProfileSettingsSection>

        init(_ selection: Binding<ProfileSettingsSection>) {
            self.selection = selection
        }

        @objc func changed(_ sender: NSSegmentedControl) {
            let index = sender.selectedSegment
            guard ProfileSectionSegmentedControl.sections.indices.contains(index) else { return }
            selection.wrappedValue = ProfileSectionSegmentedControl.sections[index]
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator($selection) }

    func makeNSView(context: Context) -> NSSegmentedControl {
        let control = NSSegmentedControl(
            labels: Self.labels,
            trackingMode: .selectOne,
            target: context.coordinator,
            action: #selector(Coordinator.changed(_:))
        )
        control.segmentStyle = .automatic
        control.segmentDistribution = .fillEqually
        control.selectedSegment = Self.sections.firstIndex(of: selection) ?? 0
        control.setAccessibilityLabel(String(localized: "Profile settings section"))
        control.setAccessibilityIdentifier("settings-profile-sections")
        control.setContentHuggingPriority(.defaultLow, for: .horizontal)
        control.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return control
    }

    func updateNSView(_ control: NSSegmentedControl, context: Context) {
        context.coordinator.selection = $selection
        let index = Self.sections.firstIndex(of: selection) ?? 0
        if control.selectedSegment != index {
            control.selectedSegment = index
        }
    }
}
