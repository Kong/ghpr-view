import AppKit
import SwiftUI
import Combine

final class MenuTracker: ObservableObject {
    static let shared = MenuTracker()

    @Published private(set) var isTracking = false

    private var trackedMenus: Set<ObjectIdentifier> = []
    private var cancellables = Set<AnyCancellable>()

    init(notificationCenter: NotificationCenter = .default) {
        notificationCenter.publisher(for: NSMenu.didBeginTrackingNotification)
            .compactMap { $0.object as? NSMenu }
            .receive(on: DispatchQueue.main)
            .sink { [weak self] menu in
                self?.beginTracking(menu)
            }
            .store(in: &cancellables)

        notificationCenter.publisher(for: NSMenu.didEndTrackingNotification)
            .compactMap { $0.object as? NSMenu }
            .receive(on: DispatchQueue.main)
            .sink { [weak self] menu in
                self?.endTracking(menu)
            }
            .store(in: &cancellables)

        notificationCenter.publisher(for: NSApplication.didResignActiveNotification)
            .sink { [weak self] _ in
                self?.resetTracking()
            }
            .store(in: &cancellables)

        notificationCenter.publisher(for: NSApplication.didHideNotification)
            .sink { [weak self] _ in
                self?.resetTracking()
            }
            .store(in: &cancellables)
    }

    func beginTracking(_ menu: NSMenu) {
        trackedMenus.insert(ObjectIdentifier(menu))
        updateTrackingState()
    }

    func endTracking(_ menu: NSMenu) {
        trackedMenus.remove(ObjectIdentifier(menu))
        updateTrackingState()
    }

    private func resetTracking() {
        trackedMenus.removeAll()
        if isTracking {
            isTracking = false
        }
    }

    private func updateTrackingState() {
        let newValue = !trackedMenus.isEmpty
        guard newValue != isTracking else { return }
        isTracking = newValue
    }
}

/// The shared visual layout for a tracked PR and an external Saved View member.
/// The latter supplies only evidence it actually carries, never a synthetic PullRequest.
struct PRRowLayout<Title: View, Signals: View, Supplementary: View, Trailing: View>: View {
    let repository: String
    let number: Int
    let author: String?
    let avatarURL: URL?
    let time: String
    let timeHelp: String
    let isPinned: Bool
    let query: String
    @ViewBuilder let title: () -> Title
    @ViewBuilder let signals: () -> Signals
    @ViewBuilder let supplementary: () -> Supplementary
    @ViewBuilder let trailing: () -> Trailing

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            CachedAvatarView(url: avatarURL, authorInitial: author ?? "?")
                .frame(width: 28, height: 28)
                .clipShape(Circle())
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 6) {
                    if isPinned { Image(systemName: "pin.fill").foregroundColor(.orange) }
                    SearchHighlightedText(text: repository, query: query)
                        .font(.system(size: 11, weight: .medium))
                        .lineLimit(1).truncationMode(.middle)
                    SearchHighlightedText(text: "#\(number)", query: query).fixedSize().monospacedDigit()
                    Spacer(minLength: 4)
                    Text(time).fixedSize().help(timeHelp).accessibilityLabel(timeHelp)
                }
                .font(.system(size: 11))
                .foregroundColor(.secondary)
                .allowsHitTesting(false)
                title()
                PRSignalLayout(spacing: 8, lineSpacing: 4) {
                    if let author {
                        SearchHighlightedText(text: author, query: query)
                            .foregroundColor(.secondary).allowsHitTesting(false)
                    }
                    signals()
                }
                .font(.system(size: 11))
                supplementary()
            }
            trailing()
        }
        .padding(.vertical, 6)
        .padding(.horizontal, 8)
    }
}

struct SavedViewBlockerSignals: View {
    let blockers: [SavedViewAPIBlocker]
    var hasNativeConflict = false
    var hasNativeCIFailure = false

    nonisolated static func visibleBlockers(
        _ blockers: [SavedViewAPIBlocker],
        hasNativeConflict: Bool,
        hasNativeCIFailure: Bool
    ) -> [SavedViewAPIBlocker] {
        var seen = Set<String>()
        return blockers.filter { blocker in
            guard blocker.isBlocking else { return false }
            switch BlockerKind(rawValue: blocker.kind) {
            case .mergeConflict where hasNativeConflict: return false
            case .ciFailed where hasNativeCIFailure: return false
            default: return seen.insert(blocker.kind).inserted
            }
        }
    }

    var body: some View {
        let visible = Self.visibleBlockers(blockers, hasNativeConflict: hasNativeConflict,
                                          hasNativeCIFailure: hasNativeCIFailure)
        ForEach(visible, id: \.kind) { blocker in
            let badge = Self.presentation(for: blocker.kind)
            Label(badge.title, systemImage: badge.symbol)
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(badge.tint)
                .fixedSize(horizontal: true, vertical: false)
                .prRowBadgeSurface(badge.tint.opacity(0.14))
                .delayedHoverTooltip(String(localized: "\(badge.title) — from this view's rule"))
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(Text("\(badge.title), from this view's rule"))
                .accessibilityIdentifier("pr-saved-view-blocker-\(blocker.kind)")
        }
    }

    private static func presentation(for raw: String) -> (title: String, symbol: String, tint: Color) {
        switch BlockerKind(rawValue: raw) {
        case .mergeConflict: return (String(localized: "Conflict"), "exclamationmark.triangle.fill", .red)
        case .ciFailed: return (String(localized: "CI failed"), "xmark.circle.fill", .red)
        case .stale: return (String(localized: "Stalled"), "clock", .orange)
        case .unassignedReview: return (String(localized: "Review overdue"), "person.crop.circle.badge.clock", .orange)
        case .changesRequested: return (String(localized: "Changes requested"), "arrow.uturn.backward", .orange)
        case .unresolvedThreads: return (String(localized: "Unresolved threads"), "bubble.left.fill", .orange)
        default:
            let title = raw.isEmpty ? String(localized: "Blocked")
                : raw.replacingOccurrences(of: "_", with: " ").capitalized
            return (title, "exclamationmark.triangle.fill", .orange)
        }
    }
}

/// External members get native row spacing and an avatar placeholder, not invented review or CI.
struct ExternalSavedPRRow: View {
    let row: SavedViewRow
    let onOpen: () -> Void
    var onPin: (() -> Void)? = nil

    var body: some View {
        let time = row.updatedAt.formatted(date: .abbreviated, time: .shortened)
        PRRowLayout(repository: row.ref.repository, number: row.ref.number, author: row.authorLogin,
                    avatarURL: nil, time: time, timeHelp: time, isPinned: row.isPinned, query: "") {
            Text(row.title).font(.system(size: 13, weight: .medium)).lineLimit(2)
                .lineSpacing(1).fixedSize(horizontal: false, vertical: true)
                .allowsHitTesting(false)
        } signals: {
            Label("CI and review not collected", systemImage: "questionmark.circle")
                .foregroundStyle(.secondary)
                .accessibilityIdentifier("pr-saved-view-evidence-unavailable")
            SavedViewBlockerSignals(blockers: row.blockers)
        } supplementary: {
            EmptyView()
        } trailing: {
            // Reserve the same trailing width as the matched row’s detail button.
            Color.clear.frame(width: 28, height: 28).allowsHitTesting(false)
        }
        .background {
            Button(action: onOpen) { Rectangle().fill(.clear).contentShape(Rectangle()) }
                .buttonStyle(.plain)
                .accessibilityLabel("Open \(row.ref.repository) #\(row.ref.number), \(row.title)")
                .accessibilityIdentifier("panel-saved-open-\(row.ref.identifier)")
        }
        .contextMenu {
            Button("Open in Browser", action: onOpen)
            Button("Copy URL") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(row.url.absoluteString, forType: .string)
            }
            if let onPin { Button(row.isPinned ? "Unpin" : "Pin to Top", action: onPin) }
        }
    }
}

struct PRRowView: View {
    let pr: PullRequest
    let onOpen: () -> Void
    let onOpenJira: (String) -> Void
    let onCopyURL: () -> Void
    var onMarkReviewCommentsRead: (() -> Void)?
    var onMarkReviewCommentsUnread: (() -> Void)?
    var onRerunFailedCI: (() -> Void)?
    var onUpdateBranchWithRebase: (() -> Void)?
    var onLoadHoverDetail: (() -> Void)?
    var onTogglePin: (() -> Void)?
    var onAnalyzeCIFailure: (() -> Void)?
    var onOpenRawDiagnostics: (() -> Void)?
    var onRunSkill: ((String) -> Void)?
    var onInstallBrowserUserscript: (() -> Void)?
    var onOpenBrowserIntegrationSettings: (() -> Void)?
    var onNotifyRaft: (() -> Void)?
    var onToggleFollow: (() -> Void)?
    var isFollowed = false
    var runnableSkills: [SkillDefinition] = []
    var extensionRun: SkillRun?
    var extensionAnalysis: CIAnalysis?
    var extensionTags: Set<PRTag> = []
    var isPinned: Bool = false
    var isOpening: Bool = false
    var isUpdatingBranch: Bool = false
    var isLoadingHoverDetail: Bool = false
    var showCIStatus: Bool = true
    var showConflictStatus: Bool = true
    var showMyReviewStatus: Bool = false
    var showCmuxStatus: Bool = false
    var jiraMetadataEnabled: Bool = false
    var showJiraTicket: Bool = true
    var searchText: String = ""
    var onboardingManager: OnboardingManager? = nil
    var approvalOnboardingPRID: Int? = nil
    var reviewStatusOnboardingPRID: Int? = nil
    var now: Date? = nil
    var latestFactsDescription: String? = nil
    var savedViewBlockers: [SavedViewAPIBlocker] = []
    @Environment(\.allowsRemoteAvatars) private var allowsRemoteAvatars
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @ObservedObject private var menuTracker = MenuTracker.shared

    @State private var isHovered = false
    @State private var detailRequest: UInt64 = 0

    private var updateBranchWithRebaseAction: (() -> Void)? {
        pr.category == .authored ? onUpdateBranchWithRebase : nil
    }

    private var searchHighlightQuery: String {
        PRSearchScope.parse(searchText).term
    }

    private var searchMatchContext: PRSearchMatchContext? {
        let query = searchHighlightQuery
        guard !query.isEmpty else { return nil }

        let visibleValues = [
            pr.repoFullName,
            "#\(pr.number)",
            String(pr.number),
            pr.title,
            pr.author,
            pr.jiraTicket ?? ""
        ]
        guard !visibleValues.contains(where: { PRSearchScope.contains(query, in: $0) }) else {
            return nil
        }

        let hiddenCandidates: [(String, String?)] = [
            ("Jira", pr.jiraTitle),
            ("Jira status", pr.jiraStatusName),
            ("Jira status category", pr.jiraStatusCategoryKey)
        ]
        for (label, value) in hiddenCandidates {
            if let value, PRSearchScope.contains(query, in: value) {
                return PRSearchMatchContext(label: label, value: value)
            }
        }
        if let labelMatch = pr.jiraLabels?.first(where: { PRSearchScope.contains(query, in: $0) }) {
            return PRSearchMatchContext(label: "Jira label", value: labelMatch)
        }

        return nil
    }

    private var timeDisplay: String {
        let displayDate = pr.lastCommitAt ?? pr.updatedAt
        let prefix = pr.lastCommitAt == nil ? "~" : ""

        let referenceDate = now ?? Date()
        if abs(displayDate.timeIntervalSince(referenceDate)) < 24 * 60 * 60 {
            return prefix + DateFormatters.relativeFormatter.localizedString(for: displayDate, relativeTo: referenceDate)
        } else {
            return prefix + DateFormatters.shortDateTime.string(from: displayDate)
        }
    }

    private var timeHelp: String {
        let source = pr.lastCommitAt == nil ? "PR updated (fallback)" : "Last commit"
        let date = pr.lastCommitAt ?? pr.updatedAt
        return "\(source): \(date.formatted(.dateTime.year().month().day().hour().minute().second().timeZone()))"
    }

    @MainActor
    static func closeDetails() {
        PRHoverDetailTrackingView.cancelAll()
        PRHoverDetailPanelController.shared.closeAll()
    }

    @MainActor
    static var isPresentingFocusedDetails: Bool { PRHoverDetailPanelController.shared.isFocused }

    @MainActor
    static var detailUIResourceCount: Int {
        PRHoverDetailTrackingView.pendingHoverTaskCount + PRHoverDetailPanelController.shared.activeResourceCount
    }

    var body: some View {
        #if GHPR_PROFILE
        let profile = PerformanceProfile.begin("RowBody")
        defer { PerformanceProfile.end(profile) }
        #endif
        return PRRowLayout(
            repository: pr.repoFullName, number: pr.number, author: pr.author,
            avatarURL: pr.authorAvatarURL, time: timeDisplay, timeHelp: timeHelp,
            isPinned: isPinned, query: searchHighlightQuery
        ) {
            SearchHighlightedText(text: pr.title, query: searchHighlightQuery)
                .font(.system(size: 13, weight: .medium))
                .lineLimit(2)
                .lineSpacing(1)
                .fixedSize(horizontal: false, vertical: true)
                .foregroundColor(.primary)
                .allowsHitTesting(false)
                .prHoverDetail(
                    pr,
                    onOpenJira: onOpenJira,
                    onUpdateBranchWithRebase: updateBranchWithRebaseAction,
                    onLoadHoverDetail: onLoadHoverDetail,
                    isUpdatingBranch: isUpdatingBranch,
                    isLoadingHoverDetail: isLoadingHoverDetail,
                    jiraMetadataEnabled: jiraMetadataEnabled,
                    allowsRemoteAvatars: allowsRemoteAvatars,
                    reduceMotion: reduceMotion,
                    focusedRequest: detailRequest
                )
        } signals: {
            if showJiraTicket, let ticket = pr.jiraTicket {
                Button { onOpenJira(ticket) } label: {
                    SearchHighlightedText(text: ticket, query: searchHighlightQuery)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundColor(.accentColor)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background {
                            RoundedRectangle(cornerRadius: 4)
                                .fill(reduceTransparency
                                    ? Color(nsColor: .controlBackgroundColor)
                                    : Color.accentColor.opacity(0.07))
                        }
                        .overlay {
                            RoundedRectangle(cornerRadius: 4)
                                .stroke(colorSchemeContrast == .increased
                                    ? Color.primary : Color.clear,
                                    lineWidth: colorSchemeContrast == .increased ? 1 : 0)
                        }
                        .frame(minHeight: 28)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Open Jira issue \(ticket)")
                .delayedHoverTooltip(String(localized: "This is the Jira ticket linked to this PR."))
                .accessibilityIdentifier("pr-jira-\(pr.id)")
                .panelControlGeometry("jira")
            }
            coreSignals
                .environment(\.compactPRRowBadges, true)
                .allowsHitTesting(false)
            if isOpening {
                if reduceMotion {
                    Text("Opening…").foregroundColor(.secondary)
                } else {
                    ProgressView().controlSize(.mini)
                }
            }
            SavedViewBlockerSignals(
                blockers: savedViewBlockers,
                hasNativeConflict: showConflictStatus && pr.hasBaseConflicts,
                hasNativeCIFailure: showCIStatus && pr.ciStatus == .failure
            )
        } supplementary: {
            if let searchMatchContext {
                SearchMatchContextView(context: searchMatchContext, query: searchHighlightQuery)
                    .allowsHitTesting(false)
            }
        } trailing: {
            Button { detailRequest &+= 1 } label: {
                Image(systemName: "info.circle")
                    .font(.system(size: 14))
                    .frame(width: 28, height: 28)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Details")
            .accessibilityLabel("Details for PR #\(pr.number)")
            .accessibilityIdentifier("pr-details-\(pr.id)")
            .panelControlGeometry("details")
        }
        .background {
            Button(action: onOpen) {
                Rectangle().fill(Color.clear).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(isOpening)
            .accessibilityLabel("Open \(pr.repoFullName) #\(pr.number), \(pr.title)")
            .accessibilityIdentifier("pr-row-\(pr.id)")
            .panelControlGeometry("open")
            .accessibilityValue(latestFactsDescription.map { "\($0). \(timeHelp)" } ?? timeHelp)
        }
        .background(isHovered ? Color.primary.opacity(0.05) : Color.clear)
        .cornerRadius(6)
        .animation(PanelMotion.feedback(reduceMotion: reduceMotion), value: isHovered)
        .onHover { hovering in
            if !menuTracker.isTracking { isHovered = hovering }
        }
        .onChange(of: menuTracker.isTracking) { isTracking in
            if !isTracking { isHovered = false }
        }
        .contextMenu {
            if RaftExternalAgentIntegration.isBackport(pr), let onNotifyRaft {
                Button("Notify Raft") {
                    onNotifyRaft()
                }
                Divider()
            }
            Button("Open in Browser") {
                onOpen()
            }
            .disabled(isOpening)
            Button("Details…") { detailRequest &+= 1 }
            Button("Copy URL") {
                onCopyURL()
            }
            if let onToggleFollow {
                Button(isFollowed ? "Unfollow" : "Follow", action: onToggleFollow)
            }
            if let onInstallBrowserUserscript {
                Divider()
                Button {
                    onInstallBrowserUserscript()
                } label: {
                    Label(
                        "Install Tampermonkey Userscript in Browser…",
                        systemImage: "arrow.up.right.square"
                    )
                }
            } else if let onOpenBrowserIntegrationSettings {
                Divider()
                Button {
                    onOpenBrowserIntegrationSettings()
                } label: {
                    Label(
                        "Open Browser Integration Settings…",
                        systemImage: "puzzlepiece.extension"
                    )
                }
            }
            let canMarkRead = pr.unreadUnresolvedCount > 0 && onMarkReviewCommentsRead != nil
            let canMarkUnread = pr.readUnresolvedCount > 0 && onMarkReviewCommentsUnread != nil
            if canMarkRead || canMarkUnread {
                Divider()
                if canMarkRead, let onMarkReviewCommentsRead {
                    Button {
                        DispatchQueue.main.async { onMarkReviewCommentsRead() }
                    } label: {
                        Label("Mark as Read", systemImage: "checkmark.circle")
                    }
                }
                if canMarkUnread, let onMarkReviewCommentsUnread {
                    Button {
                        DispatchQueue.main.async { onMarkReviewCommentsUnread() }
                    } label: {
                        Label("Mark as Unread", systemImage: "circle.fill")
                    }
                }
            }
            if let onTogglePin {
                Divider()
                Button {
                    DispatchQueue.main.async { onTogglePin() }
                } label: {
                    Label(
                        isPinned ? "Unpin" : "Pin to Top",
                        systemImage: isPinned ? "pin.slash" : "pin"
                    )
                }
            }
            if pr.checkFailureCount > 0 ||
                extensionAnalysis != nil ||
                (onRunSkill != nil && !runnableSkills.isEmpty) {
                Divider()
            }
            if pr.checkFailureCount > 0 || extensionAnalysis != nil {
                if pr.checkFailureCount > 0, let onAnalyzeCIFailure {
                    Button {
                        onAnalyzeCIFailure()
                    } label: {
                        Label("Analyze CI Failure in Checks", systemImage: "sparkles")
                    }
                }
                if extensionAnalysis != nil, let onOpenRawDiagnostics {
                    Button {
                        onOpenRawDiagnostics()
                    } label: {
                        Label("Raw diagnostics", systemImage: "waveform.path.ecg")
                    }
                }
                if pr.category == .authored, let onRerunFailedCI {
                    Button {
                        onRerunFailedCI()
                    } label: {
                        Label("Rerun Failed CI", systemImage: "arrow.clockwise")
                    }
                }
            }
            if let onRunSkill, !runnableSkills.isEmpty {
                Menu {
                    ForEach(runnableSkills) { skill in
                        Button(skill.displayName) {
                            onRunSkill(skill.id)
                        }
                    }
                } label: {
                    Label("Run Skill", systemImage: "play.circle")
                }
            }
        }
    }

    @ViewBuilder
    private var coreSignals: some View {
        if pr.isDraft { DraftBadge() }
        if pr.approvalCount > 0 { approvalBadge }
        if let mentionCount = pr.mentionCount, mentionCount > 0 { MentionBadge(count: mentionCount) }
        if showConflictStatus, pr.hasBaseConflicts {
            ConflictBadge().accessibilityIdentifier("pr-conflict-\(pr.id)")
        }
        if showCmuxStatus, pr.isOpenInCmux == true {
            Text("cmux")
                .foregroundColor(.purple)
                .delayedHoverTooltip(String(localized: "This PR is currently open as a tab in cmux."))
                .accessibilityIdentifier("pr-cmux-\(pr.id)")
        }
        if showCIStatus, let ciStatus = pr.ciStatus {
            CIStatusIcon(
                status: ciStatus,
                successCount: pr.checkSuccessCount,
                failureCount: pr.checkFailureCount,
                pendingCount: pr.checkPendingCount,
                isRunning: pr.ciIsRunning,
                workflows: pr.ciWorkflows
            )
            .accessibilityIdentifier("pr-ci-\(pr.id)")
        }
        if pr.category == .reviewRequest, showMyReviewStatus, let reviewStatus = pr.myReviewStatus {
            reviewStatusBadge(reviewStatus)
        }
        if pr.unreadUnresolvedCount > 0 {
            Label("\(pr.unreadUnresolvedCount)", systemImage: "bubble.left.fill")
                .foregroundColor(.orange)
                .delayedHoverTooltip("\(pr.unreadUnresolvedCount) unread unresolved threads")
                .accessibilityLabel("\(pr.unreadUnresolvedCount) unread unresolved threads")
        }
        if pr.readUnresolvedCount > 0 {
            Label("\(pr.readUnresolvedCount)", systemImage: "bubble.left")
                .foregroundColor(.secondary)
                .delayedHoverTooltip("\(pr.readUnresolvedCount) read unresolved threads")
                .accessibilityLabel("\(pr.readUnresolvedCount) read unresolved threads")
        }
        if let extensionRun {
            Label(extensionRun.progressMessage ?? extensionRun.status.displayName, systemImage: "waveform.path.ecg")
                .foregroundColor(.purple)
        } else if let extensionAnalysis {
            Label(extensionAnalysis.verdict.displayName, systemImage: "sparkles")
                .foregroundColor(extensionAnalysisColor)
        }
        ForEach(extensionTags.map(\.displayName).sorted(), id: \.self) { tag in
            Label(tag, systemImage: "tag").foregroundColor(.secondary)
        }
    }

    private var extensionAnalysisColor: Color {
        switch extensionAnalysis?.verdict {
        case .likelyFlaky:
            return .orange
        case .likelyRelated:
            return .red
        case .needsInvestigation:
            return Color(red: 0.49, green: 0.23, blue: 0.88)
        case nil:
            return .secondary
        }
    }

    @ViewBuilder
    private var approvalBadge: some View {
        let badge = ApprovalBadge(count: pr.approvalCount)
            .preference(key: FirstApprovalBadgeIDPreferenceKey.self, value: pr.id)

        if let onboardingManager, approvalOnboardingPRID == pr.id {
            badge.onboardingAnchor(onboardingManager, step: .approvals)
        } else {
            badge
        }
    }

    @ViewBuilder
    private func reviewStatusBadge(_ reviewStatus: MyReviewStatus) -> some View {
        let badge = MyReviewStatusBadge(status: reviewStatus)
            .preference(key: FirstReviewStatusBadgeIDPreferenceKey.self, value: pr.id)

        if let onboardingManager, reviewStatusOnboardingPRID == pr.id {
            badge.onboardingAnchor(onboardingManager, step: .myReviewStatus)
        } else {
            badge
        }
    }
}

private struct PRSignalLayout: Layout {
    var spacing: CGFloat
    var lineSpacing: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        arrange(subviews, width: proposal.width ?? .infinity).size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let arrangement = arrange(subviews, width: bounds.width)
        for (index, origin) in arrangement.origins.enumerated() {
            subviews[index].place(
                at: CGPoint(x: bounds.minX + origin.x, y: bounds.minY + origin.y),
                anchor: .topLeading,
                proposal: ProposedViewSize(width: arrangement.sizes[index].width, height: arrangement.sizes[index].height)
            )
        }
    }

    private func arrange(_ subviews: Subviews, width: CGFloat) -> (size: CGSize, origins: [CGPoint], sizes: [CGSize]) {
        let availableWidth = max(0, width)
        var origins: [CGPoint] = []
        var sizes: [CGSize] = []
        var x: CGFloat = 0
        var y: CGFloat = 0
        var lineHeight: CGFloat = 0
        var usedWidth: CGFloat = 0
        var lineStartIndex = 0
        for (index, subview) in subviews.enumerated() {
            let ideal = subview.sizeThatFits(.unspecified)
            let size = subview.sizeThatFits(ProposedViewSize(width: min(ideal.width, availableWidth), height: nil))
            if x > 0, x + size.width > availableWidth {
                for rowIndex in lineStartIndex..<index {
                    origins[rowIndex].y += (lineHeight - sizes[rowIndex].height) / 2
                }
                lineStartIndex = index
                x = 0
                y += lineHeight + lineSpacing
                lineHeight = 0
            }
            origins.append(CGPoint(x: x, y: y))
            sizes.append(size)
            usedWidth = max(usedWidth, x + size.width)
            x += size.width + spacing
            lineHeight = max(lineHeight, size.height)
        }
        for rowIndex in lineStartIndex..<subviews.count {
            origins[rowIndex].y += (lineHeight - sizes[rowIndex].height) / 2
        }
        return (CGSize(width: usedWidth, height: y + lineHeight), origins, sizes)
    }
}

private struct PRSearchMatchContext {
    let label: String
    let value: String
}

private struct SearchMatchContextView: View {
    let context: PRSearchMatchContext
    let query: String

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 9, weight: .medium))
                .foregroundColor(.secondary)

            Text("\(context.label):")
                .font(.system(size: 11, weight: .medium))
                .foregroundColor(.secondary)

            SearchHighlightedText(text: context.value, query: query)
                .font(.system(size: 11))
                .foregroundColor(.secondary)
                .lineLimit(1)
                .truncationMode(.tail)
        }
    }
}

private struct SearchHighlightedText: View {
    let text: String
    let query: String

    @ViewBuilder
    var body: some View {
        if query.isEmpty {
            Text(text)
        } else {
            Text(PRSearchHighlight.attributedString(text, query: query))
        }
    }
}

private enum PRSearchHighlight {
    static func attributedString(_ text: String, query: String) -> AttributedString {
        var attributed = AttributedString(text)
        guard !query.isEmpty else { return attributed }

        var searchStart = text.startIndex
        while searchStart < text.endIndex,
              let range = text.range(
                of: query,
                options: [.caseInsensitive, .diacriticInsensitive],
                range: searchStart..<text.endIndex,
                locale: .current
              ) {
            if let attributedRange = Range(range, in: attributed) {
                attributed[attributedRange].backgroundColor = Color.yellow.opacity(0.45)
            }
            searchStart = range.upperBound
        }

        return attributed
    }
}

#if DEBUG
struct PRRowView_Previews: PreviewProvider {
    static var previews: some View {
        VStack {
            PRRowView(
                pr: PullRequest(
                    id: 1,
                    number: 123,
                    title: "Add new feature for user authentication with OAuth 2.0",
                    author: "xiaocang",
                    authorAvatarURL: URL(string: "https://avatars.githubusercontent.com/u/1?v=4"),
                    repositoryOwner: "owner",
                    repositoryName: "repo",
                    url: URL(string: "https://github.com/owner/repo/pull/123")!,
                    state: .open,
                    isDraft: true,
                    createdAt: Date(),
                    updatedAt: Date(),
                    mergedAt: nil,
                    body: "Mentions #456",
                    conversationComments: [],
                    lastCommitAt: Date(),
                    headCommitOid: nil,
                    reviewThreads: [
                        ReviewThread(id: "1", isResolved: false, isOutdated: false, path: nil, line: nil, comments: [])
                    ],
                    category: .authored,
                    hasBaseConflicts: true,
                    ciStatus: .failure,
                    checkSuccessCount: 3,
                    checkFailureCount: 2,
                    checkPendingCount: 0,
                    myLastReviewState: nil,
                    myLastReviewAt: nil,
                    reviewRequestedAt: nil,
                    myThreadsAllResolved: false,
                    approvalCount: 2,
                    changesRequestedCount: 0,
                    jiraTicket: "EG-1234"
                ),
                onOpen: {},
                onOpenJira: { _ in },
                onCopyURL: {}
            )
            PRRowView(
                pr: PullRequest(
                    id: 2,
                    number: 456,
                    title: "Review requested: Fix bug in payment processing",
                    author: "otherdev",
                    authorAvatarURL: nil,
                    repositoryOwner: "owner",
                    repositoryName: "repo",
                    url: URL(string: "https://github.com/owner/repo/pull/456")!,
                    state: .open,
                    isDraft: false,
                    createdAt: Date(),
                    updatedAt: Date(),
                    mergedAt: nil,
                    body: nil,
                    conversationComments: [],
                    lastCommitAt: Date(),
                    headCommitOid: nil,
                    reviewThreads: [],
                    category: .reviewRequest,
                    hasBaseConflicts: false,
                    ciStatus: .success,
                    checkSuccessCount: 5,
                    checkFailureCount: 0,
                    checkPendingCount: 0,
                    myLastReviewState: .changesRequested,
                    myLastReviewAt: Date().addingTimeInterval(-3600),
                    reviewRequestedAt: nil,
                    myThreadsAllResolved: false,
                    approvalCount: 0,
                    changesRequestedCount: 0
                ),
                onOpen: {},
                onOpenJira: { _ in },
                onCopyURL: {},
                showMyReviewStatus: true
            )
        }
        .frame(width: 350)
        .padding()
    }
}
#endif

private enum PRHoverDetailSide {
    case left
    case right
}

private enum PRHoverDetailMetrics {
    static let cardWidth: CGFloat = 404
    static let rowHeight: CGFloat = 26
    static let rowSpacing: CGFloat = 4
    static let verticalPadding: CGFloat = 10
    static let maxFailedWorkflowRows: Int = 3
    static let failedWorkflowLineHeight: CGFloat = 17
    static let failedWorkflowLineSpacing: CGFloat = 2
    static let arrowWidth: CGFloat = 8
    static let arrowHeight: CGFloat = 16
    static let outsideGap: CGFloat = 0
    static let screenMargin: CGFloat = 8

    static func visibleFailedWorkflowCount(for pr: PullRequest) -> Int {
        min(pr.failedWorkflowNames.count, maxFailedWorkflowRows)
    }

    static func failedWorkflowLineCount(for pr: PullRequest) -> Int {
        let visibleCount = visibleFailedWorkflowCount(for: pr)
        guard visibleCount > 0 else { return 0 }
        return visibleCount + (pr.failedWorkflowNames.count > visibleCount ? 1 : 0)
    }

    static func checksRowHeight(for pr: PullRequest) -> CGFloat {
        let lineCount = failedWorkflowLineCount(for: pr)
        guard lineCount > 0 else { return 0 }
        let contentHeight = CGFloat(lineCount) * failedWorkflowLineHeight +
            CGFloat(max(lineCount - 1, 0)) * failedWorkflowLineSpacing
        return max(rowHeight, contentHeight)
    }

    static func unresolvedRowHeight(for pr: PullRequest) -> CGFloat {
        pr.unresolvedCount > 0 ? rowHeight : 0
    }

    static func jiraRowHeight(for pr: PullRequest) -> CGFloat {
        pr.jiraTicket == nil ? 0 : rowHeight
    }

    static func cardHeight(for pr: PullRequest) -> CGFloat {
        let checksHeight = checksRowHeight(for: pr)
        let unresolvedHeight = unresolvedRowHeight(for: pr)
        let jiraHeight = jiraRowHeight(for: pr)
        let rowCount = 2 + (jiraHeight > 0 ? 1 : 0) + (unresolvedHeight > 0 ? 1 : 0) + (checksHeight > 0 ? 1 : 0)
        let rowsHeight = rowHeight * 2 + jiraHeight + unresolvedHeight + checksHeight
        return rowsHeight + CGFloat(max(rowCount - 1, 0)) * rowSpacing + verticalPadding * 2
    }

    static func windowSize(for pr: PullRequest) -> CGSize {
        CGSize(width: cardWidth + arrowWidth, height: cardHeight(for: pr))
    }
}

private enum PRHoverDetailPalette {
    private static func darkAware(dark: NSColor, light: NSColor) -> NSColor {
        NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light
        }
    }

    static let background = darkAware(
        dark: NSColor(calibratedWhite: 0.14, alpha: 0.98),
        light: NSColor(calibratedRed: 1.0, green: 0.997, blue: 0.975, alpha: 0.98)
    )
    static let border = darkAware(
        dark: NSColor(calibratedWhite: 1.0, alpha: 0.12),
        light: NSColor(calibratedWhite: 0.0, alpha: 0.14)
    )
    static let hairline = darkAware(
        dark: NSColor(calibratedWhite: 1.0, alpha: 0.08),
        light: NSColor(calibratedWhite: 0.0, alpha: 0.055)
    )
    static let shadow = NSColor(calibratedWhite: 0.0, alpha: 0.25)
}
/// Deliberately not private: the hover detail is the All list's own, and the saved-view card
/// renders the same rows. Sharing the one implementation is what keeps the two lists from
/// drifting; a second copy here would be the start of two hover details that disagree.
extension View {
    func prHoverDetail(
        _ pr: PullRequest,
        onOpenJira: @escaping (String) -> Void,
        onUpdateBranchWithRebase: (() -> Void)?,
        onLoadHoverDetail: (() -> Void)?,
        isUpdatingBranch: Bool,
        isLoadingHoverDetail: Bool,
        jiraMetadataEnabled: Bool,
        allowsRemoteAvatars: Bool,
        reduceMotion: Bool,
        focusedRequest: UInt64
    ) -> some View {
        background(PRHoverDetailTrackingArea(
            pr: pr,
            onOpenJira: onOpenJira,
            onUpdateBranchWithRebase: onUpdateBranchWithRebase,
            onLoadHoverDetail: onLoadHoverDetail,
            isUpdatingBranch: isUpdatingBranch,
            isLoadingHoverDetail: isLoadingHoverDetail,
            jiraMetadataEnabled: jiraMetadataEnabled,
            allowsRemoteAvatars: allowsRemoteAvatars,
            reduceMotion: reduceMotion,
            focusedRequest: focusedRequest
        ))
    }
}

private struct PRHoverDetailTrackingArea: NSViewRepresentable {
    let pr: PullRequest
    let onOpenJira: (String) -> Void
    let onUpdateBranchWithRebase: (() -> Void)?
    let onLoadHoverDetail: (() -> Void)?
    let isUpdatingBranch: Bool
    let isLoadingHoverDetail: Bool
    let jiraMetadataEnabled: Bool
    let allowsRemoteAvatars: Bool
    let reduceMotion: Bool
    let focusedRequest: UInt64
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.panelDisplayRowID) private var displayRowID

    func makeNSView(context: Context) -> PRHoverDetailTrackingView {
        let view = PRHoverDetailTrackingView()
        PRHoverDetailTrackingView.instances.add(view)
        updateNSView(view, context: context)
        return view
    }

    func updateNSView(_ nsView: PRHoverDetailTrackingView, context: Context) {
        nsView.setEnabled(isEnabled)
        nsView.updatePayload(
            pr: pr,
            originRowID: displayRowID,
            onOpenJira: onOpenJira,
            onUpdateBranchWithRebase: onUpdateBranchWithRebase,
            onLoadHoverDetail: onLoadHoverDetail,
            isUpdatingBranch: isUpdatingBranch,
            isLoadingHoverDetail: isLoadingHoverDetail,
            jiraMetadataEnabled: jiraMetadataEnabled,
            allowsRemoteAvatars: allowsRemoteAvatars,
            reduceMotion: reduceMotion,
            focusedRequest: focusedRequest
        )
    }
}

private final class PRHoverDetailTrackingView: NSView {
    static let instances = NSHashTable<PRHoverDetailTrackingView>.weakObjects()

    static var pendingHoverTaskCount: Int {
        instances.allObjects.filter { $0.hoverTask != nil }.count
    }

    static func cancelAll() {
        for view in instances.allObjects {
            view.isHovered = false
            view.hoverTask?.cancel()
            view.hoverTask = nil
            view.didRequestHoverDetail = false
        }
    }
    private var pr: PullRequest?
    private var originRowID: PRPanelRowID?
    private var onOpenJira: ((String) -> Void)?
    private var onUpdateBranchWithRebase: (() -> Void)?
    private var onLoadHoverDetail: (() -> Void)?
    private var isUpdatingBranch = false
    private var isLoadingHoverDetail = false
    private var jiraMetadataEnabled = false
    private var allowsRemoteAvatars = true
    private var reduceMotion = false
    private var focusedRequest: UInt64 = 0

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    private var trackingArea: NSTrackingArea?
    private var hoverTask: Task<Void, Never>?
    private var isHovered = false
    private var didRequestHoverDetail = false

    private var isEnabled = true

    func setEnabled(_ enabled: Bool) {
        guard isEnabled != enabled else { return }
        isEnabled = enabled
        if !enabled {
            isHovered = false
            hideDetail()
        }
    }

    func updatePayload(
        pr: PullRequest,
        originRowID: PRPanelRowID?,
        onOpenJira: @escaping (String) -> Void,
        onUpdateBranchWithRebase: (() -> Void)?,
        onLoadHoverDetail: (() -> Void)?,
        isUpdatingBranch: Bool,
        isLoadingHoverDetail: Bool,
        jiraMetadataEnabled: Bool,
        allowsRemoteAvatars: Bool,
        reduceMotion: Bool,
        focusedRequest: UInt64
    ) {
        let prChanged = self.pr?.id != pr.id
        self.pr = pr
        self.originRowID = originRowID
        self.onOpenJira = onOpenJira
        self.onUpdateBranchWithRebase = onUpdateBranchWithRebase
        self.onLoadHoverDetail = onLoadHoverDetail
        self.isUpdatingBranch = isUpdatingBranch
        self.isLoadingHoverDetail = isLoadingHoverDetail
        self.jiraMetadataEnabled = jiraMetadataEnabled
        self.allowsRemoteAvatars = allowsRemoteAvatars
        self.reduceMotion = reduceMotion
        let requestsFocus = self.focusedRequest != focusedRequest
        self.focusedRequest = focusedRequest
        guard isEnabled else { return }

        if requestsFocus {
            hoverTask?.cancel()
            showDetail(mode: .focused)
            return
        }

        if prChanged, isHovered {
            didRequestHoverDetail = false
            hideDetail()
            scheduleDetail()
        } else if PRHoverDetailPanelController.shared.isVisible(for: ownerID) {
            showDetail()
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea {
            removeTrackingArea(trackingArea)
        }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.activeAlways, .inVisibleRect, .mouseEnteredAndExited, .mouseMoved],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        guard isEnabled else { return }
        isHovered = true
        didRequestHoverDetail = false
        PRHoverDetailPanelController.shared.cancelHide(ownerID: ownerID)
        scheduleDetail()
    }

    override func mouseMoved(with event: NSEvent) {
        guard PRHoverDetailPanelController.shared.isVisible(for: ownerID) else { return }
        showDetail()
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
        didRequestHoverDetail = false
        hoverTask?.cancel()
        hoverTask = nil
        PRHoverDetailPanelController.shared.scheduleHide(ownerID: ownerID)
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow == nil {
            isHovered = false
            hideDetail()
        }
        super.viewWillMove(toWindow: newWindow)
    }

    private var ownerID: ObjectIdentifier {
        ObjectIdentifier(self)
    }

    private func scheduleDetail() {
        guard isEnabled else { return }
        hoverTask?.cancel()
        hoverTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 500_000_000)
            guard !Task.isCancelled, let self, self.isHovered else { return }
            self.showDetail()
        }
    }

    private func showDetail(mode: PRDetailPresentationMode = .hover) {
        guard isEnabled, let pr else { return }
        requestHoverDetailIfNeeded()
        PRHoverDetailPanelController.shared.show(
            pr: pr,
            anchorView: self,
            ownerID: ownerID,
            originRowID: originRowID,
            onOpenJira: { [weak self] issueKey in
                guard let self else { return }
                PRHoverDetailPanelController.shared.hide(ownerID: self.ownerID)
                self.onOpenJira?(issueKey)
            },
            onUpdateBranchWithRebase: onUpdateBranchWithRebase,
            isUpdatingBranch: isUpdatingBranch,
            isLoadingHoverDetail: isLoadingHoverDetail,
            jiraMetadataEnabled: jiraMetadataEnabled,
            allowsRemoteAvatars: allowsRemoteAvatars,
            reduceMotion: reduceMotion,
            mode: mode
        )
    }

    private func requestHoverDetailIfNeeded() {
        guard !didRequestHoverDetail else { return }
        didRequestHoverDetail = true
        onLoadHoverDetail?()
    }

    private func hideDetail() {
        hoverTask?.cancel()
        hoverTask = nil
        PRHoverDetailPanelController.shared.hide(ownerID: ownerID)
    }
}

enum PRHoverDetailPanelVisibilityKey {
    static let isVisible = "isVisible"
}

extension Notification.Name {
    static let prHoverDetailPanelVisibilityDidChange = Notification.Name("PRHoverDetailPanelVisibilityDidChange")
}

private enum PRDetailPresentationMode {
    case hover
    case focused
}

private final class PRDetailPanel: NSPanel {
    var presentationMode: PRDetailPresentationMode = .hover
    var onEscape: (() -> Void)?
    override var canBecomeKey: Bool { presentationMode == .focused }
    override var canBecomeMain: Bool { false }
    override func cancelOperation(_ sender: Any?) { onEscape?() }
}

@MainActor
private final class PRHoverDetailPanelController {
    static let shared = PRHoverDetailPanelController()

    private var panel: PRDetailPanel?
    private var visibleOwnerID: ObjectIdentifier?
    private weak var anchorView: NSView?
    private var hideTask: Task<Void, Never>?
    private var localMouseMonitor: Any?
    private var globalMouseMonitor: Any?
    private var mode: PRDetailPresentationMode = .hover
    var isFocused: Bool { mode == .focused }
    var activeResourceCount: Int {
        (panel?.isVisible == true ? 1 : 0) + (hideTask == nil ? 0 : 1)
            + (localMouseMonitor == nil ? 0 : 1) + (globalMouseMonitor == nil ? 0 : 1)
    }
    private weak var returnWindow: NSWindow?
    private weak var returnResponder: NSResponder?
    private var focusedOriginRowID: PRPanelRowID?

    func closeAll() {
        if let ownerID = visibleOwnerID { hide(ownerID: ownerID, restoreFocus: false) }
    }
    func isVisible(for ownerID: ObjectIdentifier) -> Bool {
        visibleOwnerID == ownerID && panel?.isVisible == true
    }

    func show(
        pr: PullRequest,
        anchorView: NSView,
        ownerID: ObjectIdentifier,
        originRowID: PRPanelRowID?,
        onOpenJira: @escaping (String) -> Void,
        onUpdateBranchWithRebase: (() -> Void)?,
        isUpdatingBranch: Bool,
        isLoadingHoverDetail: Bool,
        jiraMetadataEnabled: Bool,
        allowsRemoteAvatars: Bool,
        reduceMotion: Bool,
        mode: PRDetailPresentationMode
    ) {
        guard let placement = placement(for: anchorView, pr: pr) else { return }
        if self.mode == .focused, mode == .hover {
            guard visibleOwnerID == ownerID else { return }
        }
        let effectiveMode: PRDetailPresentationMode = self.mode == .focused && visibleOwnerID == ownerID ? .focused : mode
        let enteringFocused = mode == .focused && (self.mode != .focused || visibleOwnerID != ownerID)
        if mode == .focused {
            focusedOriginRowID = originRowID
            returnWindow = anchorView.window
            returnResponder = anchorView.window?.firstResponder
        }
        self.mode = effectiveMode
        let wasVisible = visibleOwnerID != nil
        cancelHide(ownerID: ownerID)
        visibleOwnerID = ownerID
        self.anchorView = anchorView
        if !wasVisible {
            notifyVisibilityChanged(isVisible: true)
        }

        let rootView = PRHoverDetailPanelView(
            pr: pr,
            side: placement.side,
            arrowY: placement.arrowY,
            size: placement.frame.size,
            onOpenJira: onOpenJira,
            onUpdateBranchWithRebase: onUpdateBranchWithRebase,
            isUpdatingBranch: isUpdatingBranch,
            isLoadingHoverDetail: isLoadingHoverDetail,
            jiraMetadataEnabled: jiraMetadataEnabled
        )
        .environment(\.allowsRemoteAvatars, allowsRemoteAvatars)
        .transaction { transaction in
            if reduceMotion {
                transaction.animation = nil
                transaction.disablesAnimations = true
            }
        }

        let panel = panel ?? makePanel()
        self.panel = panel
        panel.presentationMode = effectiveMode
        panel.onEscape = { [weak self] in self?.hide(ownerID: ownerID, restoreFocus: true) }

        let frameSize = placement.frame.size
        if let existing = panel.contentView as? PRHoverDetailHostingView,
           existing.ownerID == ownerID {
            existing.rootView = AnyView(rootView)
            if existing.frame.size != frameSize {
                existing.frame = NSRect(origin: .zero, size: frameSize)
            }
        } else {
            let hostingView = PRHoverDetailHostingView(rootView: AnyView(rootView))
            hostingView.ownerID = ownerID
            hostingView.frame = NSRect(origin: .zero, size: frameSize)
            panel.contentView = hostingView
        }
        panel.setFrame(placement.frame, display: true)

        panel.alphaValue = 1
        if effectiveMode == .focused {
            if mode == .focused {
                panel.makeKeyAndOrderFront(nil)
            }
            if enteringFocused {
                panel.recalculateKeyViewLoop()
                panel.selectNextKeyView(nil)
            }
            removeMouseMonitors()
        } else {
            panel.orderFront(nil)
            ensureMouseMonitors()
        }
    }

    func hide(ownerID: ObjectIdentifier, restoreFocus: Bool = false) {
        guard visibleOwnerID == ownerID else { return }
        hideTask?.cancel()
        hideTask = nil
        visibleOwnerID = nil
        anchorView = nil
        mode = .hover
        removeMouseMonitors()
        panel?.orderOut(nil)
        panel?.alphaValue = 1
        if restoreFocus, let returnWindow, returnWindow.isVisible {
            returnWindow.makeKey()
            if let returnResponder { returnWindow.makeFirstResponder(returnResponder) }
            NotificationCenter.default.post(
                name: .panelFocusedDetailsDidClose,
                object: returnWindow,
                userInfo: focusedOriginRowID.map { ["originRowID": $0] }
            )
        }
        returnWindow = nil
        returnResponder = nil
        focusedOriginRowID = nil
        notifyVisibilityChanged(isVisible: false)
    }

    func scheduleHide(ownerID: ObjectIdentifier) {
        guard visibleOwnerID == ownerID else { return }
        guard mode == .hover else { return }
        guard hideTask == nil else { return }
        hideTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 220_000_000)
            guard !Task.isCancelled, let self,
                  self.visibleOwnerID == ownerID, self.mode == .hover else { return }
            self.hideTask = nil
            if self.isPointerInsideHoverRegion() {
                return
            }
            self.hide(ownerID: ownerID)
        }
    }

    func cancelHide(ownerID: ObjectIdentifier) {
        guard visibleOwnerID == ownerID else { return }
        hideTask?.cancel()
        hideTask = nil
    }

    func panelMouseEntered(ownerID: ObjectIdentifier) {
        cancelHide(ownerID: ownerID)
    }

    func panelMouseExited(ownerID: ObjectIdentifier) {
        scheduleHide(ownerID: ownerID)
    }

    func panelMouseMoved(ownerID: ObjectIdentifier) {
        guard visibleOwnerID == ownerID else { return }
        if isPointerInsideHoverRegion() {
            cancelHide(ownerID: ownerID)
        } else {
            scheduleHide(ownerID: ownerID)
        }
    }

    private func makePanel() -> PRDetailPanel {
        let panel = PRDetailPanel(
            contentRect: NSRect(origin: .zero, size: CGSize(width: PRHoverDetailMetrics.cardWidth, height: 1)),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = false
        panel.ignoresMouseEvents = false
        panel.acceptsMouseMovedEvents = true
        panel.hidesOnDeactivate = false
        panel.isFloatingPanel = true
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .transient]
        panel.isReleasedWhenClosed = false
        return panel
    }

    private func placement(
        for anchorView: NSView,
        pr: PullRequest
    ) -> (frame: NSRect, side: PRHoverDetailSide, arrowY: CGFloat)? {
        guard let window = anchorView.window else { return nil }

        let anchorInWindow = anchorView.convert(anchorView.bounds, to: nil)
        let anchorScreen = window.convertToScreen(anchorInWindow)
        let popoverFrame = window.frame
        let screen = window.screen ?? NSScreen.main
        let visibleFrame = screen?.visibleFrame ?? NSScreen.screens.first?.visibleFrame ?? popoverFrame
        let size = PRHoverDetailMetrics.windowSize(for: pr)

        let rightSpace = visibleFrame.maxX - popoverFrame.maxX
        let leftSpace = popoverFrame.minX - visibleFrame.minX
        let side: PRHoverDetailSide = rightSpace >= size.width + PRHoverDetailMetrics.outsideGap || rightSpace >= leftSpace
            ? .right
            : .left

        let rawX: CGFloat
        switch side {
        case .right:
            rawX = popoverFrame.maxX + PRHoverDetailMetrics.outsideGap
        case .left:
            rawX = popoverFrame.minX - PRHoverDetailMetrics.outsideGap - size.width
        }

        let minX = visibleFrame.minX + PRHoverDetailMetrics.screenMargin
        let maxX = visibleFrame.maxX - size.width - PRHoverDetailMetrics.screenMargin
        let x = min(max(rawX, minX), maxX)

        let anchorMidY = anchorScreen.midY
        let rawY = anchorMidY - size.height / 2
        let minY = visibleFrame.minY + PRHoverDetailMetrics.screenMargin
        let maxY = visibleFrame.maxY - size.height - PRHoverDetailMetrics.screenMargin
        let y = min(max(rawY, minY), maxY)

        let arrowY = min(
            max((y + size.height) - anchorMidY, 18),
            size.height - 18
        )

        return (
            NSRect(x: x, y: y, width: size.width, height: size.height),
            side,
            arrowY
        )
    }

    private func ensureMouseMonitors() {
        if localMouseMonitor == nil {
            localMouseMonitor = NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved]) { [weak self] event in
                Task { @MainActor in
                    self?.handlePointerMoved()
                }
                return event
            }
        }
        if globalMouseMonitor == nil {
            globalMouseMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.mouseMoved]) { [weak self] _ in
                Task { @MainActor in
                    self?.handlePointerMoved()
                }
            }
        }
    }

    private func removeMouseMonitors() {
        if let localMouseMonitor {
            NSEvent.removeMonitor(localMouseMonitor)
            self.localMouseMonitor = nil
        }
        if let globalMouseMonitor {
            NSEvent.removeMonitor(globalMouseMonitor)
            self.globalMouseMonitor = nil
        }
    }

    private func handlePointerMoved() {
        guard let ownerID = visibleOwnerID else { return }
        if isPointerInsideHoverRegion() {
            cancelHide(ownerID: ownerID)
        } else {
            scheduleHide(ownerID: ownerID)
        }
    }

    private func isPointerInsideHoverRegion() -> Bool {
        guard let panel,
              panel.isVisible,
              let anchorView,
              let window = anchorView.window else {
            return false
        }

        let mouseLocation = NSEvent.mouseLocation
        let anchorFrame = window.convertToScreen(anchorView.convert(anchorView.bounds, to: nil))
            .insetBy(dx: -10, dy: -18)
        let panelFrame = panel.frame.insetBy(dx: -6, dy: -6)

        if anchorFrame.contains(mouseLocation) || panelFrame.contains(mouseLocation) {
            return true
        }

        let minX = min(anchorFrame.minX, panelFrame.minX)
        let maxX = max(anchorFrame.maxX, panelFrame.maxX)
        let minY = min(anchorFrame.minY, panelFrame.minY) - 30
        let maxY = max(anchorFrame.maxY, panelFrame.maxY) + 30
        let bridge = NSRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
        return bridge.contains(mouseLocation)
    }

    private func notifyVisibilityChanged(isVisible: Bool) {
        NotificationCenter.default.post(
            name: .prHoverDetailPanelVisibilityDidChange,
            object: nil,
            userInfo: [PRHoverDetailPanelVisibilityKey.isVisible: isVisible]
        )
    }
}

private final class PRHoverDetailHostingView: NSHostingView<AnyView> {
    var ownerID: ObjectIdentifier?
    private var trackingArea: NSTrackingArea?

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea {
            removeTrackingArea(trackingArea)
        }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.activeAlways, .inVisibleRect, .mouseEnteredAndExited, .mouseMoved],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        guard let ownerID else { return }
        PRHoverDetailPanelController.shared.panelMouseEntered(ownerID: ownerID)
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        guard let ownerID else { return }
        PRHoverDetailPanelController.shared.panelMouseExited(ownerID: ownerID)
    }

    override func mouseMoved(with event: NSEvent) {
        super.mouseMoved(with: event)
        guard let ownerID else { return }
        PRHoverDetailPanelController.shared.panelMouseMoved(ownerID: ownerID)
    }
}

private struct PRHoverDetailPanelView: View {
    let pr: PullRequest
    let side: PRHoverDetailSide
    let arrowY: CGFloat
    let size: CGSize
    let onOpenJira: (String) -> Void
    let onUpdateBranchWithRebase: (() -> Void)?
    let isUpdatingBranch: Bool
    let isLoadingHoverDetail: Bool
    let jiraMetadataEnabled: Bool

    @StateObject private var tooltipPresenter = HoverTooltipPresenter()

    private var cardOffsetX: CGFloat {
        side == .right ? PRHoverDetailMetrics.arrowWidth : 0
    }

    var body: some View {
        ZStack(alignment: .topLeading) {
            PRHoverDetailShape(side: side, arrowY: arrowY)
                .fill(Color(nsColor: PRHoverDetailPalette.background))
                .overlay(
                    PRHoverDetailShape(side: side, arrowY: arrowY)
                        .stroke(Color(nsColor: PRHoverDetailPalette.border), lineWidth: 1)
                )
                .shadow(color: Color(nsColor: PRHoverDetailPalette.shadow), radius: 6, y: 1)

            content
                .frame(
                    width: PRHoverDetailMetrics.cardWidth,
                    height: size.height,
                    alignment: .topLeading
                )
                .offset(x: cardOffsetX)
        }
        .frame(width: size.width, height: size.height)
        .coordinateSpace(name: HoverTooltipCoordinateSpace.name)
        .environment(\.hoverTooltipPresenter, tooltipPresenter)
        .overlay(alignment: .topLeading) {
            HoverTooltipOverlay(presenter: tooltipPresenter)
        }
    }

    private var content: some View {
        PRHoverDetailInfoTable(
            pr: pr,
            onOpenJira: onOpenJira,
            onUpdateBranchWithRebase: onUpdateBranchWithRebase,
            isUpdatingBranch: isUpdatingBranch,
            isLoadingHoverDetail: isLoadingHoverDetail,
            jiraMetadataEnabled: jiraMetadataEnabled
        )
            .padding(.horizontal, 12)
            .padding(.vertical, PRHoverDetailMetrics.verticalPadding)
    }
}

private struct PRHoverDetailInfoTable: View {
    let pr: PullRequest
    let onOpenJira: (String) -> Void
    let onUpdateBranchWithRebase: (() -> Void)?
    let isUpdatingBranch: Bool
    let isLoadingHoverDetail: Bool
    let jiraMetadataEnabled: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: PRHoverDetailMetrics.rowSpacing) {
            baseRow
            if pr.jiraTicket != nil {
                jiraRow
            }
            reviewsRow
            if pr.unresolvedCount > 0 {
                unresolvedRow
            }
            if !pr.failedWorkflowNames.isEmpty {
                checksRow
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var baseRow: some View {
        PRHoverDetailRow(label: "Base") {
            HStack(spacing: 7) {
                Text(baseBranchText)
                    .font(branchFont)
                    .foregroundColor(.primary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(maxWidth: canUpdateWithRebase ? 98 : 158, alignment: .leading)

                PRHoverDetailInlineStatus(
                    icon: baseStatusIcon,
                    text: baseStatusText,
                    color: baseStatusColor,
                    maxWidth: canUpdateWithRebase ? 86 : 122
                )

                if canUpdateWithRebase {
                    Button(action: { onUpdateBranchWithRebase?() }) {
                        HStack(spacing: 4) {
                            if isUpdatingBranch {
                                ProgressView()
                                    .controlSize(.mini)
                                    .scaleEffect(0.45)
                                    .frame(width: 10, height: 10)
                            } else {
                                Image(systemName: "arrow.triangle.2.circlepath")
                                    .font(.system(size: 10, weight: .semibold))
                            }
                            Text("Rebase")
                                .font(.system(size: 11, weight: .semibold))
                        }
                        .frame(height: 18)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    .disabled(isUpdatingBranch)
                    .help("Update with rebase")
                }
            }
        }
    }

    private var jiraRow: some View {
        PRHoverDetailRow(label: "Jira") {
            HStack(spacing: 6) {
                jiraTicketView

                if let statusName = pr.jiraStatusName?.nonEmpty {
                    jiraStatusView(statusName)
                } else if jiraMetadataIsLoading {
                    HStack(spacing: 5) {
                        ProgressView()
                            .controlSize(.mini)
                            .scaleEffect(0.45)
                            .frame(width: 11, height: 11)
                        Text("Loading")
                            .font(valueFont)
                            .foregroundColor(.secondary)
                    }
                }

                ForEach(visibleJiraLabels, id: \.self) { label in
                    PRHoverDetailChip(text: label, color: .blue)
                }

                if hiddenJiraLabelCount > 0 {
                    PRHoverDetailChip(text: "+\(hiddenJiraLabelCount)", color: .secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var reviewsRow: some View {
        PRHoverDetailRow(label: "Reviews") {
            if reviewsAreLoading {
                HStack(spacing: 6) {
                    ProgressView()
                        .controlSize(.mini)
                        .scaleEffect(0.45)
                        .frame(width: 11, height: 11)
                    Text("Loading review details")
                        .font(valueFont)
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                }
            } else {
                HStack(spacing: 8) {
                    PRHoverDetailAvatars(
                        icon: approvalIcon,
                        color: approvalColor,
                        usernames: pr.approvalAuthors ?? [],
                        fallbackText: approvalText,
                        fallbackTooltipText: approvalTooltipText,
                        maxWidth: 206
                    )

                    Text("·")
                        .font(valueFont)
                        .foregroundColor(.secondary)

                    PRHoverDetailAvatars(
                        icon: changesIcon,
                        color: changesColor,
                        usernames: pr.changesRequestedAuthors ?? [],
                        fallbackText: changesRequestedText,
                        fallbackTooltipText: changesRequestedTooltipText,
                        maxWidth: 108
                    )
                }
            }
        }
    }

    private var unresolvedRow: some View {
        PRHoverDetailRow(label: "Unresolved") {
            PRHoverDetailAvatars(
                icon: "bubble.left.and.bubble.right.fill",
                color: .orange,
                usernames: unresolvedThreadDetails.map(\.sourceAuthor),
                fallbackText: unresolvedSummaryText,
                fallbackTooltipText: unresolvedTooltipText
            )
        }
    }

    private var checksRow: some View {
        PRHoverDetailRow(
            label: "Checks",
            height: PRHoverDetailMetrics.checksRowHeight(for: pr),
            topAligned: true
        ) {
            VStack(alignment: .leading, spacing: PRHoverDetailMetrics.failedWorkflowLineSpacing) {
                ForEach(visibleFailedWorkflowNames, id: \.self) { workflowName in
                    PRHoverDetailInlineStatus(
                        icon: "xmark.circle.fill",
                        text: workflowName,
                        color: .red
                    )
                    .frame(height: PRHoverDetailMetrics.failedWorkflowLineHeight, alignment: .leading)
                }

                if hiddenFailedWorkflowCount > 0 {
                    PRHoverDetailInlineStatus(
                        icon: "ellipsis.circle",
                        text: "+\(hiddenFailedWorkflowCount) more failed",
                        color: .secondary
                    )
                    .frame(height: PRHoverDetailMetrics.failedWorkflowLineHeight, alignment: .leading)
                }
            }
        }
    }

    private var valueFont: Font {
        .system(size: 11.5, weight: .medium)
    }

    private var branchFont: Font {
        .system(size: 11, weight: .medium, design: .monospaced)
    }

    private var baseBranchText: String {
        pr.baseRefName?.isEmpty == false ? pr.baseRefName! : "unknown"
    }

    private var jiraMetadataIsLoading: Bool {
        jiraMetadataEnabled && pr.jiraTicket != nil && pr.jiraMetadataFetchedAt == nil
    }

    private var visibleJiraLabels: [String] {
        Array((pr.jiraLabels ?? []).prefix(3))
    }

    private var hiddenJiraLabelCount: Int {
        max((pr.jiraLabels ?? []).count - visibleJiraLabels.count, 0)
    }

    private var jiraTicketView: some View {
        Button {
            if let ticket = pr.jiraTicket {
                onOpenJira(ticket)
            }
        } label: {
            PRHoverDetailChip(text: pr.jiraTicket ?? "", color: .blue)
        }
        .buttonStyle(.plain)
        .help("Open Jira issue")
    }

    private func jiraStatusView(_ statusName: String) -> some View {
        let presentation = jiraStatusPresentation
        return Button {
            if let ticket = pr.jiraTicket {
                onOpenJira(ticket)
            }
        } label: {
            PRHoverDetailChip(
                text: statusName,
                color: presentation.color,
                icon: presentation.icon,
                maxWidth: 112
            )
        }
        .buttonStyle(.plain)
        .help("Open Jira issue")
    }

    private var jiraStatusPresentation: (icon: String, color: Color) {
        switch pr.jiraStatusCategoryKey?.lowercased() {
        case "done":
            return ("checkmark.circle.fill", .green)
        case "indeterminate":
            return ("clock.circle.fill", .orange)
        case "new":
            return ("circle", .secondary)
        default:
            return ("questionmark.circle", .secondary)
        }
    }

    private var reviewsAreLoading: Bool {
        (pr.approvalAuthors == nil || pr.changesRequestedAuthors == nil) && isLoadingHoverDetail
    }

    private var approvalText: String {
        if let authors = pr.approvalAuthors, !authors.isEmpty {
            return authors.joined(separator: ", ")
        }
        if pr.approvalCount > 0 {
            return "\(pr.approvalCount) approved"
        }
        return "No approvals"
    }

    private var approvalTooltipText: String {
        if let authors = pr.approvalAuthors, !authors.isEmpty {
            return "Approved by \(authors.joined(separator: ", "))"
        }
        if pr.approvalCount > 0 {
            return "\(pr.approvalCount) approved"
        }
        return "No approvals"
    }

    private var changesRequestedText: String {
        if let authors = pr.changesRequestedAuthors, !authors.isEmpty {
            return authors.joined(separator: ", ")
        }
        let count = pr.changesRequestedCount ?? 0
        if count > 0 {
            return "\(count) requested"
        }
        return "No changes"
    }

    private var changesRequestedTooltipText: String {
        if let authors = pr.changesRequestedAuthors, !authors.isEmpty {
            return "Changes requested by \(authors.joined(separator: ", "))"
        }
        let count = pr.changesRequestedCount ?? 0
        if count > 0 {
            return "\(count) changes requested"
        }
        return "No changes requested"
    }

    private var unresolvedThreadDetails: [PRHoverUnresolvedThreadDetail] {
        pr.reviewThreads
            .filter(\.isUnresolved)
            .map(PRHoverUnresolvedThreadDetail.init(thread:))
    }

    private var unresolvedSummaryText: String {
        authorCountText(from: unresolvedThreadDetails.map(\.sourceAuthor))
    }

    private var unresolvedTooltipText: String {
        let count = unresolvedThreadDetails.count
        let authors = authorCountText(from: unresolvedThreadDetails.map(\.sourceAuthor))
        let header = "\(count) unresolved \(count == 1 ? "thread" : "threads") by \(authors)"
        let lines = unresolvedThreadDetails.map { detail in
            "\(detail.sourceAuthor) - \(detail.locationText)"
        }

        return ([header] + lines).joined(separator: "\n")
    }

    private func authorCountText(from authors: [String]) -> String {
        var orderedAuthors: [String] = []
        var counts: [String: Int] = [:]

        for author in authors {
            if counts[author] == nil {
                orderedAuthors.append(author)
            }
            counts[author, default: 0] += 1
        }

        return orderedAuthors.map { author in
            let count = counts[author] ?? 0
            return count > 1 ? "\(author) (\(count))" : author
        }
        .joined(separator: ", ")
    }

    private var baseStatus: (text: String, icon: String, color: Color) {
        if pr.hasBaseConflicts {
            return ("Conflict", "xmark.octagon.fill", .red)
        }
        switch pr.baseNeedsUpdate {
        case .some(true):
            return ("Out-of-date", "arrow.triangle.2.circlepath", .orange)
        case .some(false):
            return ("Up to date", "checkmark.circle.fill", .green)
        case .none:
            if isLoadingHoverDetail {
                return ("Checking", "clock", .secondary)
            }
            return ("Unknown", "questionmark.circle", .secondary)
        }
    }

    private var baseStatusText: String { baseStatus.text }
    private var baseStatusIcon: String { baseStatus.icon }
    private var baseStatusColor: Color { baseStatus.color }

    private var hasApprovals: Bool {
        pr.approvalAuthors?.isEmpty == false || pr.approvalCount > 0
    }

    private var hasChangesRequested: Bool {
        pr.changesRequestedAuthors?.isEmpty == false || (pr.changesRequestedCount ?? 0) > 0
    }

    private var approvalIcon: String {
        hasApprovals ? "checkmark.circle.fill" : "checkmark.circle"
    }

    private var approvalColor: Color {
        hasApprovals ? .green : .secondary
    }

    private var changesIcon: String {
        hasChangesRequested ? "xmark.circle.fill" : "xmark.circle"
    }

    private var changesColor: Color {
        hasChangesRequested ? .red : .secondary
    }

    private var canUpdateWithRebase: Bool {
        pr.category == .authored &&
            pr.baseNeedsUpdate == true &&
            pr.graphqlNodeId != nil &&
            onUpdateBranchWithRebase != nil
    }

    private var visibleFailedWorkflowNames: [String] {
        Array(pr.failedWorkflowNames.prefix(PRHoverDetailMetrics.maxFailedWorkflowRows))
    }

    private var hiddenFailedWorkflowCount: Int {
        max(pr.failedWorkflowNames.count - PRHoverDetailMetrics.maxFailedWorkflowRows, 0)
    }
}

private struct PRHoverUnresolvedThreadDetail {
    let sourceAuthor: String
    let locationText: String

    init(thread: ReviewThread) {
        sourceAuthor = thread.comments.first?.author.nonEmpty ?? "unknown"

        if let path = thread.path?.nonEmpty, let line = thread.line {
            locationText = "\(path):\(line)"
        } else if let path = thread.path?.nonEmpty {
            locationText = path
        } else {
            locationText = "unknown location"
        }
    }
}

private extension String {
    var nonEmpty: String? {
        isEmpty ? nil : self
    }
}

private struct PRHoverDetailRow<Content: View>: View {
    let label: String
    let height: CGFloat
    let topAligned: Bool
    let content: Content

    init(
        label: String,
        height: CGFloat = PRHoverDetailMetrics.rowHeight,
        topAligned: Bool = false,
        @ViewBuilder content: () -> Content
    ) {
        self.label = label
        self.height = height
        self.topAligned = topAligned
        self.content = content()
    }

    var body: some View {
        HStack(alignment: topAligned ? .top : .center, spacing: 8) {
            Text(label)
                .font(.system(size: 11, weight: .semibold))
                .foregroundColor(.secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.82)
                .frame(width: 52, alignment: .leading)
                .padding(.top, topAligned ? 1 : 0)

            content
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(height: height, alignment: topAligned ? .topLeading : .center)
    }
}

private struct PRHoverDetailInlineStatus: View {
    let icon: String
    let text: String
    let color: Color
    var maxWidth: CGFloat?

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: icon)
                .font(.system(size: 10, weight: .semibold))
                .foregroundColor(color)
                .frame(width: 12)

            Text(text)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundColor(.primary)
                .lineLimit(1)
                .truncationMode(.tail)
        }
        .frame(maxWidth: maxWidth, alignment: .leading)
    }
}

private struct PRHoverDetailChip: View {
    let text: String
    let color: Color
    var icon: String?
    var maxWidth: CGFloat?

    var body: some View {
        HStack(spacing: 3) {
            if let icon {
                Image(systemName: icon)
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundColor(color)
            }

            Text(text)
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundColor(color)
                .lineLimit(1)
                .truncationMode(.tail)
        }
        .padding(.horizontal, 5)
        .padding(.vertical, 2)
        .frame(maxWidth: maxWidth, alignment: .leading)
        .background(color.opacity(0.12))
        .cornerRadius(4)
    }
}

private struct PRHoverDetailAvatars: View {
    let icon: String
    let color: Color
    let usernames: [String]
    let fallbackText: String
    let fallbackTooltipText: String
    var maxWidth: CGFloat?

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: icon)
                .font(.system(size: 10, weight: .semibold))
                .foregroundColor(color)
                .frame(width: 12)

            if usernames.isEmpty {
                Text(fallbackText)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundColor(.primary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .delayedHoverTooltip(fallbackTooltipText)
            } else {
                StackedAvatarsView(usernames: usernames)
            }
        }
        .frame(maxWidth: maxWidth, alignment: .leading)
    }
}

private struct StackedAvatarsView: View {
    let usernames: [String]
    var avatarSize: CGFloat = 14
    var maxVisible: Int = 5

    @State private var isHovered = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var deduped: [String] {
        var seen = Set<String>()
        var out: [String] = []
        for u in usernames where seen.insert(u).inserted {
            out.append(u)
        }
        return out
    }

    private var visible: [String] {
        Array(deduped.prefix(maxVisible))
    }

    private var extraCount: Int {
        max(0, deduped.count - maxVisible)
    }

    private var spacing: CGFloat {
        isHovered ? 2 : -(avatarSize * 0.3)
    }

    private func avatarURL(for username: String) -> URL? {
        URL(string: "https://github.com/\(username).png?size=40")
    }

    var body: some View {
        HStack(spacing: spacing) {
            ForEach(Array(visible.enumerated()), id: \.element) { index, username in
                CachedAvatarView(
                    url: avatarURL(for: username),
                    authorInitial: username
                )
                .frame(width: avatarSize, height: avatarSize)
                .clipShape(Circle())
                .overlay(
                    Circle().stroke(Color(NSColor.windowBackgroundColor), lineWidth: 1)
                )
                .zIndex(Double(visible.count - index))
                .delayedHoverTooltip(username)
            }
            if extraCount > 0 {
                Text("+\(extraCount)")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundColor(.secondary)
                    .padding(.leading, 2)
            }
        }
        .animation(PanelMotion.state(reduceMotion: reduceMotion), value: isHovered)
        .onHover { isHovered = $0 }
    }
}

private struct PRHoverDetailShape: Shape {
    let side: PRHoverDetailSide
    let arrowY: CGFloat

    func path(in rect: CGRect) -> Path {
        let arrowWidth = PRHoverDetailMetrics.arrowWidth
        let arrowHalfHeight = PRHoverDetailMetrics.arrowHeight / 2
        let radius: CGFloat = 12
        let cardRect: CGRect

        switch side {
        case .right:
            cardRect = CGRect(
                x: rect.minX + arrowWidth,
                y: rect.minY,
                width: rect.width - arrowWidth,
                height: rect.height
            )
        case .left:
            cardRect = CGRect(
                x: rect.minX,
                y: rect.minY,
                width: rect.width - arrowWidth,
                height: rect.height
            )
        }

        let arrowCenterY = min(max(arrowY, radius + arrowHalfHeight), rect.height - radius - arrowHalfHeight)
        var path = Path()

        path.move(to: CGPoint(x: cardRect.minX + radius, y: cardRect.minY))
        path.addLine(to: CGPoint(x: cardRect.maxX - radius, y: cardRect.minY))
        path.addQuadCurve(
            to: CGPoint(x: cardRect.maxX, y: cardRect.minY + radius),
            control: CGPoint(x: cardRect.maxX, y: cardRect.minY)
        )

        if side == .left {
            path.addLine(to: CGPoint(x: cardRect.maxX, y: arrowCenterY - arrowHalfHeight))
            path.addLine(to: CGPoint(x: cardRect.maxX + arrowWidth, y: arrowCenterY))
            path.addLine(to: CGPoint(x: cardRect.maxX, y: arrowCenterY + arrowHalfHeight))
        }

        path.addLine(to: CGPoint(x: cardRect.maxX, y: cardRect.maxY - radius))
        path.addQuadCurve(
            to: CGPoint(x: cardRect.maxX - radius, y: cardRect.maxY),
            control: CGPoint(x: cardRect.maxX, y: cardRect.maxY)
        )
        path.addLine(to: CGPoint(x: cardRect.minX + radius, y: cardRect.maxY))
        path.addQuadCurve(
            to: CGPoint(x: cardRect.minX, y: cardRect.maxY - radius),
            control: CGPoint(x: cardRect.minX, y: cardRect.maxY)
        )

        if side == .right {
            path.addLine(to: CGPoint(x: cardRect.minX, y: arrowCenterY + arrowHalfHeight))
            path.addLine(to: CGPoint(x: cardRect.minX - arrowWidth, y: arrowCenterY))
            path.addLine(to: CGPoint(x: cardRect.minX, y: arrowCenterY - arrowHalfHeight))
        }

        path.addLine(to: CGPoint(x: cardRect.minX, y: cardRect.minY + radius))
        path.addQuadCurve(
            to: CGPoint(x: cardRect.minX + radius, y: cardRect.minY),
            control: CGPoint(x: cardRect.minX, y: cardRect.minY)
        )
        path.closeSubpath()
        return path
    }
}
