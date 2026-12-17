import Combine
import Foundation

/// The state of the New Profile… sheet's template form.
///
/// A separate model rather than `@State` inside the view for the same reason the other Settings
/// pages have one: "can this be created yet", "which id will it get" and "what does the directory
/// already know" are decidable without a window, so they are unit-tested instead of eyeballed.
///
/// It holds no opinion about persistence: `outcome()` is a value the host commits once.
@MainActor
final class ProfileTemplateFormModel: ObservableObject {
    @Published var kind: ProfileTemplateKind = .personalDaily {
        didSet { if kind != oldValue { directoryNotice = nil } }
    }
    @Published var name: String = ""
    @Published var identifier: String = ""
    @Published var organization: String = ""
    @Published var teamSlug: String = ""
    @Published var members: String = ""
    @Published var milestoneOrganization: String = ""
    @Published var milestoneRepositoryName: String = ""
    @Published var milestoneTitle: String = ""
    @Published private(set) var milestoneNumber: Int? = nil
    @Published private(set) var directoryBusy = false
    @Published private(set) var directoryNotice: String?

    /// The blocking rules the new profile starts with. The host passes the preset it shows in
    /// Advanced; the sheet never decides them.
    var blockerRules: BlockerRules

    /// Nil means this build cannot read GitHub directories: every field stays free text.
    let directory: InputDirectory?
    /// The same cache-only repository candidates used by the Saved View editor.
    let candidateSource: () -> InputCandidateSource
    /// Names and ids already in the profiles file. Only automatic values step around them.
    let takenNames: Set<String>
    let takenIdentifiers: Set<String>
    private var selectedMilestoneRepository: String?
    private var selectedMilestoneTitle: String?

    /// A fixture-friendly seam: tests inject a model without a store or a network.
    init(
        directory: InputDirectory? = nil,
        candidateSource: @escaping () -> InputCandidateSource = { InputCandidateSource() },
        blockerRules: BlockerRules = BlockerRules(),
        takenNames: Set<String> = [],
        takenIdentifiers: Set<String> = []
    ) {
        self.directory = directory
        self.candidateSource = candidateSource
        self.blockerRules = blockerRules
        self.takenNames = takenNames
        self.takenIdentifiers = takenIdentifiers
    }

    // MARK: - What the form would create

    var input: ProfileTemplateInput {
        ProfileTemplateInput(
            name: name,
            id: identifier,
            organization: organization,
            teamSlug: teamSlug,
            members: ProfileTemplateFormModel.parseMembers(members),
            milestoneRepository: milestoneRepository,
            milestoneTitle: milestoneTitle,
            milestoneNumber: milestoneNumber,
            blockerRules: blockerRules
        )
    }

    var issues: [ProfileTemplateIssue] {
        ProfileTemplateFactory.issues(
            for: kind,
            input: input,
            takenNames: takenNames,
            takenIdentifiers: takenIdentifiers
        )
    }

    var canCreate: Bool { issues.isEmpty }

    /// The name the created profile would have, shown under an empty name field so "zero required
    /// fields" is visible rather than merely true.
    var effectiveName: String {
        ProfileTemplateFactory.resolvedName(kind, input, takenNames: takenNames)
    }

    /// The id the created profile would get. Derived from the name unless one was typed.
    var effectiveIdentifier: String {
        ProfileTemplateFactory.resolvedIdentifier(
            kind,
            input,
            takenNames: takenNames,
            takenIdentifiers: takenIdentifiers
        )
    }

    func outcome() -> ProfileTemplateOutcome? {
        ProfileTemplateFactory.make(
            kind: kind,
            input: input,
            takenNames: takenNames,
            takenIdentifiers: takenIdentifiers
        )
    }

    // MARK: - Directory-backed suggestions

    /// `owner/name`, as the two milestone fields spell it.
    var milestoneRepository: String {
        let org = milestoneOrganization.trimmingCharacters(in: .whitespacesAndNewlines)
        let repo = milestoneRepositoryName.trimmingCharacters(in: .whitespacesAndNewlines)
        if org.isEmpty { return "" }
        if repo.isEmpty { return "" }
        return "\(org)/\(repo)"
    }

    var organizationSuggestions: [String] {
        CandidateMatching.deduplicated(
            candidateSource().organizations + (directory?.current.organizations ?? [])
        )
    }

    /// Team slugs for the organization named right now, when the session already knows them.
    var teamSuggestions: [String] {
        let org = organization.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !org.isEmpty else { return [] }
        return directory?.current.teams[org] ?? []
    }

    /// Open milestones of the repository named right now, when the session already knows them.
    var milestoneSuggestions: [OpenMilestone] {
        let repo = milestoneRepository.lowercased()
        guard !repo.isEmpty else { return [] }
        return directory?.current.milestones[repo] ?? []
    }

    /// Repositories under the organization currently entered, from the shared candidate cache.
    var repositorySuggestions: [String] {
        let org = milestoneOrganization.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !org.isEmpty else { return [] }
        return candidateSource().repositories(in: org)
    }

    func chooseMilestoneRepository(_ repository: String) {
        let organization = RepositoryName.organization(of: repository)
        let name = RepositoryName.name(of: repository)
        guard !organization.isEmpty, !name.isEmpty else { return }
        setMilestoneOrganization(organization)
        setMilestoneRepositoryName(name)
    }

    func setMilestoneRepositoryName(_ value: String) {
        milestoneRepositoryName = value
        if let selectedMilestoneRepository,
           selectedMilestoneRepository != normalizedRepository(milestoneRepository) {
            clearMilestoneSelection(clearTitle: true)
        }
    }

    /// Picking a suggested milestone records its number with its title: the number is the only
    /// stable identity a milestone has, and re-typing the title does not produce it.
    func chooseMilestone(_ milestone: OpenMilestone) {
        milestoneTitle = milestone.title
        selectedMilestoneRepository = normalizedRepository(milestoneRepository)
        selectedMilestoneTitle = normalizedTitle(milestone.title)
        milestoneNumber = milestone.number
    }

    func setMilestoneTitle(_ value: String) {
        milestoneTitle = value
        // A typed title remains title-only even when it happens to match another cached suggestion:
        // the selected number belongs to the title that was actually clicked.
        if let selectedMilestoneTitle,
           selectedMilestoneTitle != normalizedTitle(value) {
            clearMilestoneSelection(clearTitle: false)
        }
    }

    /// Changes the repository owner. A selected milestone belongs to the repository it was read in.
    func setMilestoneOrganization(_ value: String) {
        milestoneOrganization = value
        if value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            milestoneRepositoryName = ""
        }
        if let selectedMilestoneRepository,
           selectedMilestoneRepository != normalizedRepository(milestoneRepository) {
            clearMilestoneSelection(clearTitle: true)
        }
    }

    // MARK: - Reads

    /// One request, asked for by the person: typing never reaches GitHub.
    func refreshOrganizations() {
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
                self.directoryNotice = String(localized: "Could not read organizations: \(failure.message)")
            }
        }
    }

    func refreshTeams() {
        guard let directory, directory.isAvailable else { return }
        let org = organization.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !org.isEmpty else {
            directoryNotice = String(localized: "Choose an organization first.")
            return
        }
        directoryBusy = true
        directoryNotice = nil
        Task { @MainActor [weak self] in
            let result = await directory.teams(in: org)
            guard let self else { return }
            self.directoryBusy = false
            switch result {
            case .success(let slugs):
                self.directoryNotice = slugs.isEmpty
                    ? String(localized: "\(org) has no team this account can see.")
                    : String(localized: "Read \(slugs.count) team(s) in \(org).")
            case .failure(let failure):
                self.directoryNotice = String(localized: "Could not read \(org)'s teams: \(failure.message)")
            }
        }
    }

    func refreshMilestones() {
        guard let directory, directory.isAvailable else { return }
        let repo = milestoneRepository
        guard !repo.isEmpty else {
            directoryNotice = String(localized: "Choose an organization and a repository first.")
            return
        }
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

    static func parseMembers(_ text: String) -> [String] {
        text.split(whereSeparator: { ", \n\t".contains($0) })
            .map { String($0).trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }

    private func clearMilestoneSelection(clearTitle: Bool) {
        selectedMilestoneRepository = nil
        selectedMilestoneTitle = nil
        milestoneNumber = nil
        if clearTitle {
            milestoneTitle = ""
        }
    }

    private func normalizedRepository(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private func normalizedTitle(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }
}
