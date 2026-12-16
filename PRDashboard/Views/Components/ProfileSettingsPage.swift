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
    /// strings: an empty accent is "no accent", which draws the system colour.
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

    func saveForm() {
        guard let form else { return }
        let draft = form.asProfileDraft()
        let isEditing = editingID != nil
        do {
            let snapshot: ProfilesSnapshot
            if let editingID {
                snapshot = try store.updateProfile(id: editingID, draft: draft, expectedRevision: formRevision)
            } else {
                snapshot = try store.createProfile(draft, expectedRevision: formRevision)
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
        } catch {
            handleFailure(error, keepingDraft: true)
        }
    }

    // MARK: - Import and export

    func importFromFile() {
        guard let url = (chooseImportFile ?? Self.openImportPanel)() else { return }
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
        } catch {
            handleFailure(error, keepingDraft: false)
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
        "Cannot save: " + ProfilesService.describe(violations) + "."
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
        var parts: [String] = [profile.kind == .team ? "Team" : "Personal", profile.id]
        if profile.notificationMode == .focusMute { parts.append("notifications off") }
        if let members = profile.teamContext?.members.count, members > 0 {
            parts.append("\(members) members")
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
                      prompt: Text("colour name or #RRGGBB (e.g. mint, #3E86F5)"))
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
                    Text(ProfilesService.describe([violation]))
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
