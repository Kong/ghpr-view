import SwiftUI
import AppKit

struct PRActivityActions {
    var observe: () -> Void
    var openURL: (URL) -> Void
    /// Marks the recorded events behind one card read. The card stays and the blue dot goes: what was
    /// recorded did not stop happening, and the ledger is where "I have seen this" belongs.
    var markRead: (Set<String>) -> Void
    var markHandled: ([String]) -> Void
    var snooze: ([String], TimeInterval) -> Void
    var setMuted: (MonitoredPR, Bool) -> Void
    /// The persisted record for a pull request identity (`owner/repo#number`). The card draws what
    /// the pipeline will actually honour, not what was last clicked in this window.
    var muteState: (String) -> PRMuteState
    var setMuteState: (MonitoredPR, PRMuteState) -> Void
    var setTracked: (MonitoredPR, Bool) -> Void
    var retry: (DigestBatch) -> Void
}

struct PRActivityView: View {
    @ObservedObject var viewModel: PRListViewModel
    @ObservedObject var navigation: ActivityNavigation
    @ObservedObject var recorder: NotificationEventRecorder
    var body: some View {
        PRActivityContent(
            snapshot: viewModel.activity,
            groups: viewModel.activityItemsByPR,
            recorder: recorder,
            mutedIdentifiers: Set(viewModel.activity.monitoredPRs.filter(viewModel.isActivityMuted).map { $0.reference.identifier }),
            actions: PRActivityActions(
                observe: { viewModel.refreshActivity() },
                openURL: { NSWorkspace.shared.open($0) },
                markRead: { viewModel.markActivityRead($0) },
                markHandled: { viewModel.markActivityHandled($0) },
                snooze: { viewModel.snoozeActivity($0, until: Date().addingTimeInterval($1)) },
                setMuted: { viewModel.setActivityMuted($1, pr: $0) },
                muteState: { viewModel.activityMuteState(for: $0) },
                setMuteState: { pr, state in
                    viewModel.setActivityMuteState(state, pr: pr)
                },
                setTracked: { viewModel.setActivityTracking($0, tracked: $1) },
                retry: { viewModel.retryActivityDigest($0) }
            ), navigation: navigation
        )
        .modifier(PRSubscriptionControls(subscribe: viewModel.subscribeToPullRequest))
    }
}

struct PRSubscriptionControls: ViewModifier {
    var subscribe: (String) async throws -> Void
    @State private var showingSubscription = false

    func body(content: Content) -> some View {
        content
            .safeAreaInset(edge: .bottom) {
                HStack {
                    Button("Follow") { showingSubscription = true }
                    Spacer()
                }
                .padding(12)
            }
            .sheet(isPresented: $showingSubscription) {
                PRSubscriptionForm(subscribe: subscribe, close: { showingSubscription = false })
                    .frame(width: 420)
            }
    }
}

struct PRSubscriptionForm: View {
    var subscribe: (String) async throws -> Void
    var close: () -> Void
    var keepResultVisible = false
    @State private var link = ""
    @State private var subscriptionError: String?
    @State private var result: String?
    @State private var subscribing = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Follow a GitHub link").font(.headline)
            if let result {
                HStack {
                    Image(systemName: "checkmark.circle").accessibilityHidden(true)
                    Text(result).accessibilityIdentifier("subscription-result")
                }
                Button("Done", action: close).keyboardShortcut(.defaultAction)
            } else {
                Text("Paste a pull request URL.").foregroundStyle(.secondary)
                if keepResultVisible {
                    HStack {
                        PanelSubscriptionURLField(text: $link)
                            .frame(height: 24)
                        Button("Paste") {
                            if let clipboardText = NSPasteboard.general.string(forType: .string) {
                                link = clipboardText.trimmingCharacters(in: .whitespacesAndNewlines)
                                subscriptionError = nil
                            }
                        }
                        .accessibilityIdentifier("subscription-paste")
                    }
                } else {
                    TextField("https://github.com/owner/repo/pull/123", text: $link)
                        .accessibilityIdentifier("activity-subscription-url")
                }
                if let subscriptionError {
                    Text(subscriptionError).foregroundStyle(.red)
                }
                HStack {
                    Spacer()
                    Button("Cancel", action: close).keyboardShortcut(.cancelAction)
                    Button("Follow") {
                        subscribing = true
                        subscriptionError = nil
                        let submittedLink = link
                        Task { @MainActor in
                            defer { subscribing = false }
                            do {
                                try await subscribe(submittedLink)
                                if keepResultVisible, let reference = PullRequestReference.parseGitHubPRLink(submittedLink) {
                                    result = String(localized: "Following \(reference.identifier)")
                                } else {
                                    close()
                                }
                            } catch {
                                subscriptionError = error.localizedDescription
                            }
                        }
                    }
                    .keyboardShortcut(.defaultAction)
                    .disabled(link.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
        .padding(16)
        .disabled(subscribing)
        .interactiveDismissDisabled(subscribing)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("subscription-form")
    }
}

/// The status-item popover has its own native focus coordinator.
private struct PanelSubscriptionURLField: NSViewRepresentable {
    @Binding var text: String

    func makeCoordinator() -> Coordinator { Coordinator(text: $text) }

    func makeNSView(context: Context) -> Field {
        let field = Field()
        field.placeholderString = "https://github.com/owner/repo/pull/123"
        field.setAccessibilityIdentifier("activity-subscription-url")
        field.setAccessibilityLabel(String(localized: "Pull request URL"))
        field.isEditable = true
        field.isSelectable = true
        field.isBezeled = true
        field.bezelStyle = .roundedBezel
        field.delegate = context.coordinator
        field.stringValue = text
        return field
    }

    func updateNSView(_ field: Field, context: Context) {
        context.coordinator.text = $text
        let editor = field.currentEditor()
        guard (editor?.string ?? field.stringValue) != text else { return }
        if let editor { editor.string = text }
        field.stringValue = text
    }

    final class Field: NSTextField {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            DispatchQueue.main.async { [weak self] in
                guard let self, let window = self.window, window.isVisible else { return }
                if !NSApp.isActive { NSApp.activate(ignoringOtherApps: true) }
                if !window.isKeyWindow { window.makeKey() }
                window.makeFirstResponder(self)
            }
        }

        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        override func mouseDown(with event: NSEvent) {
            if !NSApp.isActive { NSApp.activate(ignoringOtherApps: true) }
            if let window, !window.isKeyWindow { window.makeKey() }
            super.mouseDown(with: event)
        }
    }

    final class Coordinator: NSObject, NSTextFieldDelegate {
        var text: Binding<String>

        init(text: Binding<String>) { self.text = text }

        func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSTextField else { return }
            text.wrappedValue = field.stringValue
        }
    }
}

struct PRActivityContent: View {
    let snapshot: PRActivitySnapshot
    let groups: [(pr: MonitoredPR, items: [PRActionItem])]
    @ObservedObject var recorder: NotificationEventRecorder
    let mutedIdentifiers: Set<String>
    let actions: PRActivityActions
    @ObservedObject var navigation: ActivityNavigation
    @State private var showsIncompleteSources = false
    /// Which recorded events the list is showing. `Notified` is the default because it is what the
    /// person was actually told about; everything else is one click away.
    @State private var timelineMode: NotificationTimelineRange = .notified
    @State private var hideBotEvents = true
    @State private var showsResolved = false
    @State private var showsDetails: Set<String> = []

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Divider()
            ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 10) {
                    notificationContext
                        .id(ActivityNotificationTarget.context)
                    if let error = snapshot.errorMessage {
                        banner(error, symbol: "exclamationmark.triangle.fill", tint: .orange)
                    }
                    coverageSection
                    actionSection
                    trackedSection
                    if !snapshot.batches.isEmpty {
                        digestSection
                    }
                }
                .padding(12)
            }
            .onAppear { scrollToNotification(proxy) }
            .onChange(of: navigation.requestRevision) { _ in scrollToNotification(proxy) }
            }
        }
        .frame(minWidth: 520, minHeight: 420)
    }

    // MARK: - Header

    private var header: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Text(statusText)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Button {
                    actions.observe()
                } label: {
                    Label("Observe now", systemImage: "arrow.clockwise")
                }
                .controlSize(.small)
                .help("Run one activity observation pass now")
            }
            if let account = snapshot.account {
                Text("\(account.displayName) · \(snapshot.monitoredPRs.count) monitored PR(s)")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(12)
    }

    private var statusText: String {
        if snapshot.isPaused { return String(localized: "paused") }
        guard snapshot.isRunning else { return String(localized: "not running") }
        if snapshot.isEstablishingBaseline { return String(localized: "establishing baseline") }
        guard let lastPass = snapshot.lastPassAt else { return String(localized: "starting") }
        return String(localized: "last observation \(lastPass.formatted(date: .omitted, time: .shortened))")
    }

    // MARK: - Coverage

    @ViewBuilder
    private var coverageSection: some View {
        if let coverage = snapshot.coverage, !coverage.isComplete {
            banner(
                String(localized: "Discovery is incomplete (\(coverage.incompleteOrigins.map(originLabel).joined(separator: ", "))); some PRs may be missing until the next pass."),
                symbol: "magnifyingglass.circle",
                tint: .yellow
            )
        }
        if !incompleteSourceGroups.isEmpty {
            incompleteSourcesBanner
        }
    }

    private var incompleteSourcesBanner: some View {
        let groups = incompleteSourceGroups
        let count = groups.reduce(0) { $0 + $1.count }
        return VStack(alignment: .leading, spacing: 6) {
            Button {
                showsIncompleteSources.toggle()
            } label: {
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: "clock.badge.exclamationmark")
                        .foregroundStyle(.yellow)
                    Image(systemName: showsIncompleteSources ? "chevron.down" : "chevron.right")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .padding(.top, 2)
                    Text(incompleteSummary(groups, count: count))
                        .font(.caption)
                        .foregroundStyle(.primary)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                }
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("activity-incomplete-sources")
            .accessibilityValue(showsIncompleteSources ? "Expanded" : "Collapsed")

            if showsIncompleteSources {
                ForEach(groups) { group in
                    VStack(alignment: .leading, spacing: 2) {
                        Text("\(group.count) \(group.label)")
                            .font(.caption.weight(.medium))
                        ForEach(group.details, id: \.self) { detail in
                            Text(detail)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(3)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Text(group.prs.joined(separator: ", "))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.yellow.opacity(0.12))
        .cornerRadius(6)
    }

    private func incompleteSummary(_ groups: [IncompleteObservationGroup], count: Int) -> String {
        let parts = groups.map { "\($0.count) \($0.label)" }.joined(separator: ", ")
        return String(localized: "Not fully observed (\(count)): \(parts). Checkpoints were kept unchanged.")
    }

    private var incompleteSourceGroups: [IncompleteObservationGroup] {
        var order: [String] = []
        var grouped: [String: (prs: [String], details: [String])] = [:]
        for pr in snapshot.monitoredPRs {
            for source in MonitorSourceKind.allCases {
                guard let reason = pr.unhealthyReason(for: source) else { continue }
                let label = "\(PRActivityDigestFormatter.sourceLabel(source)) (\(reason.warningQualifier))"
                if grouped[label] == nil {
                    order.append(label)
                    grouped[label] = ([], [])
                }
                grouped[label]?.prs.append("\(pr.reference.repoFullName)#\(pr.reference.number)")
                if let detail = reason.warningDetail, !detail.isEmpty, grouped[label]?.details.contains(detail) == false {
                    grouped[label]?.details.append(detail)
                }
            }
        }
        return order.compactMap { label in
            guard let group = grouped[label] else { return nil }
            return IncompleteObservationGroup(label: label, prs: group.prs, details: group.details)
        }
    }

    private struct IncompleteObservationGroup: Identifiable {
        let label: String
        let prs: [String]
        let details: [String]
        var id: String { label }
        var count: Int { prs.count }
    }

    private func originLabel(_ origin: MonitorOrigin) -> String {
        switch origin {
        case .authored: return String(localized: "authored")
        case .requested: return String(localized: "review requested")
        case .reviewed: return String(localized: "reviewed by you")
        case .commented: return String(localized: "you commented")
        case .assigned: return String(localized: "assigned to you")
        case .explicit: return String(localized: "tracked")
        }
    }

    // MARK: - Notifications

    /// The cards, straight from what the recorder wrote. The rules are the recorder's; this view
    /// only chooses the options and draws the answer, so there is one implementation of "what
    /// reached the person" and not two that can disagree.
    private var timeline: NotificationTimeline {
        recorder.timeline(options: NotificationTimelineOptions(hideBots: hideBotEvents, hideSelf: true))
    }

    private var listedEntries: [NotificationTimelineEntry] {
        timelineMode == .notified ? timeline.notified : timeline.allEvents
    }

    /// Resolved cards follow the same range, and each range built its own: Notified counts and dates
    /// only what reached the person, All events counts what was recorded, held back or not.
    private var listedResolved: [NotificationTimelineEntry] {
        timelineMode == .notified ? timeline.notifiedResolved : timeline.allResolved
    }

    /// The ledger itself, unfiltered: the empty state and the "hidden" line describe what was
    /// recorded, not the section currently drawn.
    private var recordedEventCount: Int { recorder.ledger.events.count }

    private var hiddenBotGroupCount: Int {
        Set(recorder.ledger.events.filter(\.isBot).map(\.groupKey)).count
    }

    private func monitoredPR(for entry: NotificationTimelineEntry) -> MonitoredPR? {
        snapshot.monitoredPRs.first { pr in
            "\(pr.reference.repoFullName)#\(pr.reference.number)"
                .compare(entry.pr.identity, options: .caseInsensitive) == .orderedSame
        }
    }

    /// The action items one card's events belong to. Acting on a card acts on exactly those.
    ///
    /// The ledger keys an event by the id its upstream change carries, and the monitor's action items
    /// are the reminder this card's pull request is still part of. Where the two vocabularies do not
    /// meet yet the card simply has no reminder to act on, which is why the reminder actions disable
    /// themselves instead of guessing at a neighbour.
    private func actionItemIDs(for entry: NotificationTimelineEntry) -> [String] {
        let eventIDs = Set(entry.eventIDs)
        let items = groups.first {
            "\($0.pr.reference.repoFullName)#\($0.pr.reference.number)"
                .compare(entry.pr.identity, options: .caseInsensitive) == .orderedSame
        }?.items ?? []
        return items.filter { !eventIDs.isDisjoint(with: Set($0.eventIDs)) }.map(\.id)
    }

    /// The batch a notification click came from, when it names one this window knows.
    private var clickedBatch: DigestBatch? {
        guard let batchID = navigation.digestBatchID else { return nil }
        return snapshot.batches.first { $0.id == batchID }
    }

    /// Whether this card holds an event the clicked batch actually covered. That — not which
    /// reminder the events belong to — is what decides where the click lands.
    private func isTargetCard(_ entry: NotificationTimelineEntry) -> Bool {
        guard let covered = clickedBatch.map({ Set($0.coveredEventIDs) }) else { return false }
        return !covered.isDisjoint(with: Set(entry.eventIDs))
    }

    @ViewBuilder
    private var actionSection: some View {
        if recordedEventCount == 0 {
            Text(snapshot.isEstablishingBaseline
                 ? String(localized: "The first observation is still running. Existing activity is recorded silently as a baseline, so you are not notified about old events.")
                 : String(localized: "Nothing needs your attention right now. New activity is collected in the background."))
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(.vertical, 6)
        } else {
            HStack(spacing: 8) {
                Picker("Range", selection: $timelineMode) {
                    Text("Notified").tag(NotificationTimelineRange.notified)
                    Text("All events").tag(NotificationTimelineRange.all)
                }
                .pickerStyle(.segmented)
                .frame(width: 220)
                .accessibilityIdentifier("activity-timeline-mode")
                Spacer()
                Toggle("Hide bots", isOn: $hideBotEvents)
                    .toggleStyle(.checkbox)
                    .accessibilityIdentifier("activity-timeline-hide-bots")
            }
            Text(timelineMode == .notified
                 ? "Only what actually reached you. Held-back events are under All events."
                 : "Everything recorded, including what was held back and why.")
                .font(.caption2)
                .foregroundStyle(.secondary)

            if listedEntries.isEmpty {
                Text(timelineMode == .notified
                     ? String(localized: "Nothing was delivered in this range. Switch to All events to see what was held back.")
                     : String(localized: "No activity is recorded yet."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 6)
            }
            ForEach(listedEntries) { entry in
                card(entry)
            }
            if !listedResolved.isEmpty {
                DisclosureGroup(isExpanded: $showsResolved) {
                    ForEach(listedResolved) { entry in
                        card(entry)
                    }
                } label: {
                    Text(String(localized: "Resolved (\(listedResolved.count))"))
                        .font(.caption)
                        .accessibilityIdentifier("activity-timeline-resolved")
                }
            }
            if hideBotEvents, hiddenBotGroupCount > 0 {
                Text(String(localized: "\(hiddenBotGroupCount) bot notification(s) hidden."))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func card(_ entry: NotificationTimelineEntry) -> some View {
        let pr = monitoredPR(for: entry)
        let itemIDs = actionItemIDs(for: entry)
        // The ledger's identity is lower-cased for grouping; mute records are keyed by the pull
        // request's own reference. Ask with the matched PR, or a mixed-case repository reads as
        // unmuted while delivery stays quiet.
        let muted = actions.muteState(ActivityMuteLookup.identity(ledger: entry.pr.identity, matched: pr?.reference))
        return VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Button {
                    actions.openURL(entry.pr.url)
                } label: {
                    Text(entry.pr.identity)
                        .font(.system(size: 12, weight: .semibold))
                }
                .buttonStyle(.plain)
                Text(PRActivityDigestFormatter.reasonLabel(for: entry.reason))
                    .font(.system(size: 10, weight: .medium))
                    .padding(.horizontal, 4)
                    .padding(.vertical, 1)
                    .background(Color.secondary.opacity(0.15))
                    .cornerRadius(3)
                if entry.count > 1 {
                    Text("\(entry.count) events")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                if !entry.isRead {
                    Circle()
                        .fill(Color.accentColor)
                        .frame(width: 6, height: 6)
                        .accessibilityLabel(String(localized: "Unread"))
                        .accessibilityIdentifier("activity-card-unread-\(entry.id)")
                }
                Spacer()
                if entry.resolution.isResolved {
                    Text("Resolved")
                        .font(.caption2)
                        .padding(.horizontal, 4)
                        .padding(.vertical, 1)
                        .background(Color.green.opacity(0.15))
                        .cornerRadius(3)
                }
                if let pr {
                    menu(for: pr)
                }
            }
            Text(entry.pr.title)
                .font(.caption)
                .lineLimit(2)
                .foregroundStyle(.secondary)
            HStack(spacing: 6) {
                Text(entry.triggeredAt.formatted(date: .abbreviated, time: .shortened))
                    .accessibilityLabel(fullTimestamp(entry.triggeredAt))
                    .help(fullTimestamp(entry.triggeredAt))
                if !entry.channels.isEmpty {
                    Text(entry.channels.map(channelLabel).joined(separator: " · "))
                }
                if !muteSummary(muted).isEmpty {
                    Text(muteSummary(muted))
                        .foregroundStyle(.secondary)
                }
            }
            .font(.caption2)
            .foregroundStyle(.secondary)

            if entry.count > 1 {
                Button(showsDetails.contains(entry.id) ? "Hide events" : "Show \(entry.count) events") {
                    if showsDetails.contains(entry.id) {
                        showsDetails.remove(entry.id)
                    } else {
                        showsDetails.insert(entry.id)
                    }
                }
                .buttonStyle(.link)
                .font(.caption2)
                .accessibilityIdentifier("activity-timeline-details-\(entry.id)")

                if showsDetails.contains(entry.id) {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(entry.details) { event in
                            deliveryRow(event)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        }
                    }
                    .padding(.leading, 8)
                }
            } else if let only = entry.details.first {
                // The card already shows the moment and the channels that delivered, so this line
                // carries only what the card cannot: a failure, a rule, or that nothing was sent.
                deliveryRow(only, showsTime: false)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            HStack(spacing: 8) {
                Button("Open PR") {
                    actions.openURL(entry.pr.url)
                }
                .controlSize(.small)
                Button("Mark as read") {
                    // The ledger keys each event by its own id; `eventIDs` carries the upstream ids
                    // a digest intersects with, and marking those read would match nothing.
                    actions.markRead(Set(entry.details.map(\.id)))
                }
                .controlSize(.small)
                .accessibilityIdentifier("activity-card-mark-read")
                .disabled(entry.isRead)
                .help("Clears the unread dot. It does not reply, resolve, rerun CI, or change GitHub.")
                Menu("Snooze") {
                    Button("1 hour") { actions.snooze(itemIDs, 3600) }
                    Button("24 hours") { actions.snooze(itemIDs, 24 * 3600) }
                    Button("7 days") { actions.snooze(itemIDs, 7 * 24 * 3600) }
                }
                .controlSize(.small)
                .frame(width: 80)
                .disabled(itemIDs.isEmpty)
                if let pr {
                    muteControl(pr, state: muted)
                }
                Spacer()
            }
        }
        .padding(.vertical, 6)
        .overlay(alignment: .bottom) { Divider() }
        // One id per card, never one per reminder: a single action item keeps collecting events, so
        // two cards fifteen minutes apart would otherwise share an anchor and the click could land
        // on either. `scrollToNotification` resolves the batch to the card holding its events.
        .id(ActivityNotificationTarget.reminder(id: "card:\(entry.id)"))
        .background(isTargetCard(entry) ? Color.accentColor.opacity(0.08) : Color.clear)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("activity-card-\(entry.id)")
    }

    /// The four-state mute entry. Two of the four look alike and are not: "until merged" ends at
    /// merge, "muted (old record)" ends only when the person says so.
    @ViewBuilder
    private func muteControl(_ pr: MonitoredPR, state: PRMuteState) -> some View {
        Menu {
            if case .none = state {
                Button("Mute for 2 hours") { setMute(.until(Date().addingTimeInterval(2 * 3600)), pr) }
                Button("Mute for 24 hours") { setMute(.until(Date().addingTimeInterval(24 * 3600)), pr) }
                Button("Mute until merged") { setMute(.untilMerged, pr) }
            } else {
                Button("Unmute") { setMute(.none, pr) }
                if case .legacyIndefinite = state {
                    // Nothing to re-arm: the old record has no horizon to choose, and it only goes
                    // away when the person says so.
                } else {
                    Divider()
                    Button("Mute for 2 hours") { setMute(.until(Date().addingTimeInterval(2 * 3600)), pr) }
                    Button("Mute for 24 hours") { setMute(.until(Date().addingTimeInterval(24 * 3600)), pr) }
                    Button("Mute until merged") { setMute(.untilMerged, pr) }
                }
            }
        } label: {
            Label(state == PRMuteState.none ? "Mute" : "Muted",
                  systemImage: state == PRMuteState.none ? "bell.slash" : "bell.badge.slash")
        }
        .controlSize(.small)
        .accessibilityIdentifier("activity-card-mute-\(pr.reference.identifier)")
    }

    /// The card asks the store what the record is; there is no copy of the choice in this window.
    private func setMute(_ state: PRMuteState, _ pr: MonitoredPR) {
        actions.setMuteState(pr, state)
    }

    private func channelLabel(_ channel: NotificationChannel) -> String {
        switch channel {
        case .macOS: return "Desktop"
        case .slack: return "Slack"
        case .raft: return "Raft"
        case .sound: return "Sound"
        case .badge: return "Badge"
        }
    }

    /// Why an event was not delivered, in the words the recorder wrote it with.
    private func suppressionLabel(_ reason: NotificationSuppressionReason) -> String {
        switch reason {
        case .focusMute: return String(localized: "another profile had focus")
        case .notificationsOff: return String(localized: "notifications are off")
        case .mutePR: return String(localized: "this pull request is muted")
        case .muteLegacy: return String(localized: "muted by an older record")
        case .digestWindow: return String(localized: "waiting for the next digest")
        case .optionalCI: return String(localized: "optional check failed")
        case .notRequiredCI: return String(localized: "check is not required")
        case .selfAction: return String(localized: "you did this")
        case .botAuthor: return String(localized: "authored by a bot")
        case .duplicate: return String(localized: "already announced")
        }
    }

    private func muteSummary(_ state: PRMuteState) -> String {
        switch state {
        case .none:
            return ""
        case .until(let deadline):
            return String(localized: "Muted until \(deadline.formatted(date: .omitted, time: .shortened))")
        case .untilMerged:
            return String(localized: "Muted until merged")
        case .legacyIndefinite:
            return String(localized: "Muted (old record)")
        }
    }

    private func menu(for pr: MonitoredPR) -> some View {
        Menu {
            Button(mutedIdentifiers.contains(pr.reference.identifier) ? "Unmute notifications" : "Mute notifications") {
                actions.setMuted(pr, !mutedIdentifiers.contains(pr.reference.identifier))
            }
            Button(pr.isExplicitlyTracked ? "Stop tracking" : "Track this PR") {
                actions.setTracked(pr, !pr.isExplicitlyTracked)
            }
            Divider()
            Button("Open on GitHub") {
                if let url = pr.url {
                    actions.openURL(url)
                }
            }
        } label: {
            Image(systemName: "ellipsis.circle")
        }
        .menuStyle(.borderlessButton)
        .frame(width: 24)
    }


    // MARK: - Tracked PRs

    @ViewBuilder
    private var trackedSection: some View {
        let tracked = snapshot.monitoredPRs.filter(\.isExplicitlyTracked)
        if !tracked.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                Text("Tracked")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                ForEach(tracked, id: \.prNodeID) { pr in
                    HStack {
                        Text("\(pr.reference.repoFullName)#\(pr.reference.number)")
                            .font(.caption2)
                        Spacer()
                        Button("Stop tracking") {
                            actions.setTracked(pr, false)
                        }
                        .controlSize(.small)
                    }
                }
            }
            .padding(.vertical, 6)
            Divider()
        }
    }

    // MARK: - Digest deliveries

    private var digestSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Digest deliveries")
                .font(.caption)
                .foregroundStyle(.secondary)
            ForEach(displayedBatches) { batch in
                VStack(alignment: .leading, spacing: 3) {
                    HStack {
                        Text(batch.createdAt.formatted(date: .abbreviated, time: .shortened))
                            .font(.caption2)
                        Text(batch.entries.map { "\($0.reference.repoFullName)#\($0.reference.number)" }.joined(separator: ", "))
                            .font(.caption2)
                            .lineLimit(1)
                            .foregroundStyle(.secondary)
                        Spacer()
                        if batch.deliveries.contains(where: { $0.status == .failed || $0.status == .unknown }) {
                            Button("Retry") { actions.retry(batch) }
                                .controlSize(.small)
                        }
                    }
                    ForEach(batch.deliveries, id: \.channel) { delivery in
                        Text("\(delivery.channel.rawValue): \(PRActivityDigestFormatter.deliveryLabel(delivery.status))\(delivery.failureMessage.map { " — \($0)" } ?? "")")
                            .font(.caption2)
                            .foregroundStyle(delivery.status == .delivered || delivery.status == .superseded ? .secondary : .primary)
                    }
                }
            }
        }
        .padding(.vertical, 6)
    }

    // MARK: - Helpers
    private var notificationContextValue: ActivityNotificationContext {
        ActivityNavigation.resolve(batchID: navigation.digestBatchID, snapshot: snapshot)
    }

    private var displayedBatches: [DigestBatch] {
        var batches = Array(snapshot.batches.suffix(5).reversed())
        if case .available(let batch, _) = notificationContextValue,
           !batches.contains(where: { $0.id == batch.id }) {
            batches.insert(batch, at: 0)
        }
        return batches
    }

    @ViewBuilder
    private var notificationContext: some View {
        switch notificationContextValue {
        case .none:
            EmptyView()
        case .missing:
            Text("This notification is no longer available in local history")
                .font(.caption)
                .accessibilityIdentifier("activity-digest-context")
        case .available(let batch, let items):
            VStack(alignment: .leading, spacing: 6) {
                Text("Notification · \(batch.createdAt.formatted(date: .abbreviated, time: .shortened))")
                    .font(.caption.weight(.semibold))
                    .accessibilityLabel("Notification \(fullTimestamp(batch.createdAt))")
                ForEach(batch.entries) { entry in
                    VStack(alignment: .leading, spacing: 2) {
                        Text("\(entry.reference.repoFullName)#\(entry.reference.number) · \(entry.reasons.map(PRActivityDigestFormatter.reasonLabel).joined(separator: ", "))")
                        let current = items.filter { entry.actionItemIDs.contains($0.id) }
                        Text(current.isEmpty ? "No longer in current reminders" : current.map { PRActivityDigestFormatter.stateLabel($0.state) }.joined(separator: " · "))
                            .foregroundStyle(.secondary)
                    }
                    .font(.caption2)
                }
            }
            .padding(8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.accentColor.opacity(0.08))
            .accessibilityIdentifier("activity-digest-context")
        }
    }

    /// Lands on the card that holds an event this batch delivered. A batch whose events are not in
    /// the current range (held back, or already resolved out of sight) falls back to the summary,
    /// which is always on screen and says what the batch was about.
    private func scrollToNotification(_ proxy: ScrollViewProxy) {
        guard let batch = clickedBatch else { return }
        let covered = Set(batch.coveredEventIDs)
        // The cards on screen, not both sections: the two ranges anchor the same pull request on
        // different events, so a batch the Notified range delivered has no card under the All events
        // anchor and the scroll would land nowhere.
        let card = timeline.card(covering: covered, in: timelineMode)
        if card?.resolution.isResolved == true {
            // The card lives in the collapsed section; opening it is what makes the scroll land on
            // the card rather than on the disclosure row above it.
            showsResolved = true
        }
        var transaction = Transaction()
        transaction.disablesAnimations = true
        let target = card.map { ActivityNotificationTarget.reminder(id: "card:\($0.id)") } ?? .context
        withTransaction(transaction) { proxy.scrollTo(target, anchor: .top) }
    }

    private func fullTimestamp(_ date: Date) -> String {
        date.formatted(.dateTime.year().month().day().hour().minute().second().timeZone(.identifier(.long)))
    }

    /// One event's delivery, told apart the way the record tells it: what got through, what was tried
    /// and failed on which channel and why, what a rule held back, or that nothing was attempted at
    /// all. A channel that delivered beside one that failed keeps both answers — the card counts as
    /// notified, and expanding it still shows the channel that did not get through.
    ///
    /// `showsTime` is off for the single-event line under the card, where the card itself already
    /// shows the moment and the channels that delivered.
    @ViewBuilder
    private func deliveryRow(_ event: NotificationEvent, showsTime: Bool = true) -> some View {
        let standing = event.deliveryStanding
        // A card whose only answer is "delivered" needs no second line under it; the card itself
        // already says so. Everything else — a failure, a rule, an observation — gets one.
        let hasStatus = showsTime || !standing.failed.isEmpty || standing.heldBack != nil
            || standing.isObservationOnly
        if hasStatus {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                if showsTime {
                    Text(event.triggeredAt.formatted(date: .omitted, time: .shortened))
                        .monospacedDigit()
                }
                if showsTime, !standing.delivered.isEmpty {
                    Text(String(localized: "delivered on \(standing.delivered.map(channelLabel).joined(separator: ", "))"))
                }
                ForEach(standing.failed, id: \.channel) { failure in
                    Text(String(localized: "failed on \(channelLabel(failure.channel))")
                         + (failure.message.isEmpty ? "" : ": \(failure.message)"))
                }
                if let reason = standing.heldBack {
                    Text(String(localized: "held back"))
                    Text("· \(suppressionLabel(reason))")
                } else if standing.isObservationOnly {
                    Text(String(localized: "recorded, nothing sent"))
                }
                if let ruleHit = event.ruleHit {
                    Text(ruleHit)
                }
            }
        }
    }


    private func banner(_ text: String, symbol: String, tint: Color) -> some View {
        HStack(alignment: .top, spacing: 6) {
            Image(systemName: symbol)
                .foregroundStyle(tint)
            Text(text)
                .font(.caption)
                .fixedSize(horizontal: false, vertical: true)
            Spacer()
        }
        .padding(8)
        .background(tint.opacity(0.12))
        .cornerRadius(6)
    }
}
