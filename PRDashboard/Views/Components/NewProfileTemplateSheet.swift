import SwiftUI

/// The one-screen New Profile… sheet: pick a template, answer at most two questions, create.
///
/// The sheet never writes. It hands the finished configuration to `submit`, which is the host's
/// single transaction; a rejection keeps the sheet open with everything the person typed, and only
/// success closes it. That is the whole reason `submit` throws rather than returning a Bool.
struct NewProfileTemplateSheet: View {
    @ObservedObject var model: ProfileTemplateFormModel
    var promptCopied: Bool = false
    var onCopyAgentPrompt: () -> Void = {}
    /// Commits the profile. A thrown error is shown in place, and the sheet stays open.
    var submit: (ProfileTemplateOutcome) async throws -> Void
    var onCancel: () -> Void
    /// Hands the existing blank custom-profile flow back to the host.
    var onStartFromScratch: () -> Void = {}
    /// Hands the existing import flow back to the host.
    var onImport: () -> Void = {}

    @State private var isSubmitting = false
    @State private var submitError: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    agentHeroCard
                    manualDivider
                    templatePicker
                    nameFields
                    if model.kind.asksForTeam { teamFields }
                    if model.kind.asksForMilestone { milestoneFields }
                    if !model.issues.isEmpty { issuesList }
                    if let submitError { errorRow(submitError) }
                }
                .padding(16)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            Divider()
            footer
        }
        .frame(width: 520, height: 570)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("new-profile-template-sheet")
    }

    // MARK: - Header

    private var header: some View {
        HStack(spacing: 10) {
            Image(systemName: model.kind.icon)
                .font(.title2)
                .foregroundStyle(.tint)
            VStack(alignment: .leading, spacing: 2) {
                Text("New Profile")
                    .font(.headline)
                Text(model.kind.summary)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
        .padding(16)
    }

    // MARK: - Template

    private var agentHeroCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text("Configure with Coding Agent")
                    .font(.headline)
                Spacer(minLength: 4)
                Text("Recommended")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(Color.accentColor)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(Color.accentColor.opacity(0.14)))
            }
            Text("Let your agent inspect your repos and set up views via ghpr CLI.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            CodingAgentBadgesLegend()
            CopyAgentPromptButton(
                copied: promptCopied,
                identifier: "new-profile-copy-agent-prompt",
                style: .prominent,
                action: onCopyAgentPrompt
            )
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 12)
                .fill(
                    LinearGradient(
                        colors: [Color.accentColor.opacity(0.14), Color.accentColor.opacity(0.04)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .strokeBorder(Color.accentColor.opacity(0.35), lineWidth: 1)
        )
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("new-profile-agent-hero")
    }

    private var manualDivider: some View {
        HStack(spacing: 8) {
            Rectangle()
                .fill(Color(nsColor: .separatorColor))
                .frame(height: 1)
            Text("or set up manually")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize()
            Rectangle()
                .fill(Color(nsColor: .separatorColor))
                .frame(height: 1)
        }
        .accessibilityElement(children: .combine)
    }

    private var templatePicker: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Start from")
                .font(.subheadline.weight(.medium))
            LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 8) {
                ForEach(ProfileTemplateKind.allCases, id: \.self) { kind in
                    templateCard(kind)
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("new-profile-template-picker")
    }

    private func templateCard(_ kind: ProfileTemplateKind) -> some View {
        let selected = model.kind == kind
        return Button {
            model.kind = kind
            submitError = nil
        } label: {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: kind.icon)
                    .frame(width: 18)
                VStack(alignment: .leading, spacing: 2) {
                    Text(kind.defaultName)
                        .font(.system(size: 12, weight: .semibold))
                    Text(kind.summary)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .multilineTextAlignment(.leading)
                }
                Spacer(minLength: 0)
            }
            .padding(8)
            .frame(maxWidth: .infinity, minHeight: 62, alignment: .topLeading)
            .background(
                RoundedRectangle(cornerRadius: 8)
                    .fill(selected ? Color.accentColor.opacity(0.14) : Color.secondary.opacity(0.07))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8)
                    .strokeBorder(selected ? Color.accentColor : Color.clear, lineWidth: 1)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("new-profile-template-\(kind.rawValue)")
        .accessibilityValue(selected ? "selected" : "")
    }

    // MARK: - Name

    private var nameFields: some View {
        VStack(alignment: .leading, spacing: 6) {
            TextField(
                "Name",
                text: $model.name,
                prompt: Text(model.effectiveName)
            )
            .textFieldStyle(.roundedBorder)
            .accessibilityIdentifier("new-profile-name")
            HStack(spacing: 6) {
                Text("Identifier")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                TextField(
                    "Identifier",
                    text: $model.identifier,
                    prompt: Text(model.effectiveIdentifier)
                )
                .textFieldStyle(.roundedBorder)
                .font(.system(size: 11, design: .monospaced))
                .accessibilityIdentifier("new-profile-identifier")
            }
            Text("Created as \"\(model.effectiveName)\" · \(model.effectiveIdentifier)")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .accessibilityIdentifier("new-profile-summary")
        }
    }

    // MARK: - Team

    private var teamFields: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Team")
                .font(.subheadline.weight(.medium))
            HStack(spacing: 6) {
                TextField("GitHub organization", text: $model.organization, prompt: Text("e.g. SampleOrg"))
                    .textFieldStyle(.roundedBorder)
                    .accessibilityIdentifier("new-profile-organization")
                Button("Read teams") { model.refreshTeams() }
                    .disabled(model.directory?.isAvailable != true || model.organization.isEmpty)
                    .accessibilityIdentifier("new-profile-read-teams")
            }
            if !model.teamSuggestions.isEmpty {
                suggestionRow(model.teamSuggestions, identifier: "new-profile-team-suggestions") { slug in
                    model.teamSlug = slug
                }
            }
            TextField("GitHub team", text: $model.teamSlug, prompt: Text("e.g. gateway-team"))
                .textFieldStyle(.roundedBorder)
                .accessibilityIdentifier("new-profile-team-slug")
            TextField("Members (optional)", text: $model.members, prompt: Text("e.g. alice, bob"))
                .textFieldStyle(.roundedBorder)
                .accessibilityIdentifier("new-profile-members")
            Text("Leave the organization and team empty and the roster is whatever you type here. Filling both lets the roster sync from GitHub; typed members stay as overrides.")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Button("Read organizations") { model.refreshOrganizations() }
                .disabled(model.directory?.isAvailable != true)
                .accessibilityIdentifier("new-profile-read-organizations")
            if !model.organizationSuggestions.isEmpty {
                suggestionRow(model.organizationSuggestions, identifier: "new-profile-organization-suggestions") { org in
                    model.organization = org
                }
            }
        }
    }

    // MARK: - Milestone

    private var milestoneFields: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Milestone")
                .font(.subheadline.weight(.medium))
            HStack(spacing: 6) {
                TextField(
                    "Organization",
                    text: Binding(
                        get: { model.milestoneOrganization },
                        set: { model.setMilestoneOrganization($0) }
                    ),
                    prompt: Text("e.g. SampleOrg")
                )
                .textFieldStyle(.roundedBorder)
                .accessibilityIdentifier("new-profile-milestone-organization")
                TextField(
                    "Repository",
                    text: Binding(
                        get: { model.milestoneRepositoryName },
                        set: { model.setMilestoneRepositoryName($0) }
                    ),
                    prompt: Text("e.g. sampleorg")
                )
                    .textFieldStyle(.roundedBorder)
                    .accessibilityIdentifier("new-profile-milestone-repository")
            }
            if !model.repositorySuggestions.isEmpty {
                suggestionRow(
                    model.repositorySuggestions,
                    identifier: "new-profile-milestone-repository-suggestions"
                ) { repository in
                    model.chooseMilestoneRepository(repository)
                }
            }
            HStack(spacing: 6) {
                TextField(
                    "Milestone",
                    text: Binding(
                        get: { model.milestoneTitle },
                        set: { model.setMilestoneTitle($0) }
                    ),
                    prompt: Text("e.g. 3.10.0")
                )
                .textFieldStyle(.roundedBorder)
                .accessibilityIdentifier("new-profile-milestone-title")
                Button("Read milestones") { model.refreshMilestones() }
                    .disabled(model.directory?.isAvailable != true || model.milestoneRepository.isEmpty)
                    .accessibilityIdentifier("new-profile-read-milestones")
            }
            if !model.milestoneSuggestions.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(model.milestoneSuggestions, id: \.number) { milestone in
                        Button("\(milestone.title) · #\(milestone.number)") {
                            model.chooseMilestone(milestone)
                        }
                        .buttonStyle(.link)
                    }
                }
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("new-profile-milestone-suggestions")
            }
            Text("The profile opens on this milestone and keeps it pinned next to All.")
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
    }

    // MARK: - Problems

    private var issuesList: some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(Array(model.issues.enumerated()), id: \.offset) { _, issue in
                Text(issue.message)
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("new-profile-issues")
    }

    private func errorRow(_ message: String) -> some View {
        Text(message)
            .font(.caption)
            .foregroundStyle(.red)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityIdentifier("new-profile-submit-error")
    }

    private func suggestionRow(
        _ values: [String],
        identifier: String,
        pick: @escaping (String) -> Void
    ) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(values, id: \.self) { value in
                    Button(value) { pick(value) }
                        .buttonStyle(.link)
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(identifier)
    }

    // MARK: - Footer

    private var footer: some View {
        HStack {
            Button("From Blank Custom", action: onStartFromScratch)
                .accessibilityIdentifier("new-profile-start-blank")
            Button("Import…", action: onImport)
                .accessibilityIdentifier("new-profile-import")
            if let notice = model.directoryNotice {
                Text(notice)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            } else if model.directoryBusy {
                ProgressView().controlSize(.small)
            }
            Spacer()
            Button("Cancel", action: onCancel)
                .keyboardShortcut(.cancelAction)
                .accessibilityIdentifier("new-profile-cancel")
            Button("Create") { submitTemplate() }
                .keyboardShortcut(.defaultAction)
                .disabled(!model.canCreate || isSubmitting)
                .accessibilityIdentifier("new-profile-create")
        }
        .padding(16)
    }

    private func submitTemplate() {
        guard let outcome = model.outcome() else { return }
        submitError = nil
        isSubmitting = true
        Task { @MainActor in
            do {
                try await submit(outcome)
                isSubmitting = false
            } catch {
                isSubmitting = false
                // The sheet stays open, with every field as it was: a rejected create must not cost
                // the person what they typed.
                submitError = error.localizedDescription
            }
        }
    }
}
