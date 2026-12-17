import SwiftUI

/// A text field that offers what the app already knows while staying a text field.
///
/// The list is a shortcut, never a gate: every value can still be typed by hand, which is what
/// keeps the form usable offline, signed-out, or when the account cannot see the organization
/// somebody is configuring. Losing focus, submitting, or picking a row all leave the typed text
/// exactly as it stands, so a draft is never rewritten behind the person's back.
struct CandidateField: View {
    /// Shown above the field when the caller does not draw its own label. Empty means the caller
    /// owns the label (a `fieldRow`, a `LabeledContent`); the field then only carries it for
    /// accessibility.
    var title: String = ""
    /// The example the placeholder shows: a format hint, not a value.
    var prompt: String
    @Binding var text: String
    var candidates: [String]
    var identifier: String
    /// When false the field is not editable — its parent has not been answered yet.
    var isEnabled: Bool = true
    /// Why a disabled field is disabled. Shown under it, because a grey box with no sentence
    /// reads as broken rather than as blocked.
    var disabledExplanation: String?
    /// Runs when the person submits (Return) or picks a row, so a caller can start work the same
    /// way the plain field did on `.onSubmit`.
    var submit: (() -> Void)?
    /// Runs when a row is picked, with the picked text. A caller whose field means more than "fill
    /// the text in" uses this instead of `submit`: picking a milestone title, for one, records that
    /// title rather than starting the number lookup a Return in the same field starts.
    var onChoose: ((String) -> Void)?
    /// Runs when the field gains or loses focus. The milestone editor starts its number lookup on
    /// the way out, which is work a plain `@FocusState` used to own in that view.
    var focusChanged: ((Bool) -> Void)?

    @FocusState private var isFocused: Bool

    private var matches: [String] {
        guard isEnabled else { return [] }
        let ranked = CandidateMatching.ranked(text, candidates: candidates)
        // A list whose only entry is what is already typed offers nothing and covers the next row.
        return ranked.filter { $0.compare(text.trimmingCharacters(in: .whitespacesAndNewlines),
                                          options: .caseInsensitive) != .orderedSame }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if !title.isEmpty {
                Text(LocalizedStringKey(title))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            TextField("", text: $text, prompt: Text(LocalizedStringKey(prompt)))
                .textFieldStyle(.roundedBorder)
                .focused($isFocused)
                .disabled(!isEnabled)
                .accessibilityIdentifier(identifier)
                .accessibilityLabel(title.isEmpty ? LocalizedStringKey(prompt) : LocalizedStringKey(title))
                .onSubmit { submit?() }
                .onChange(of: isFocused) { focused in focusChanged?(focused) }
            if !isEnabled, let disabledExplanation {
                Text(LocalizedStringKey(disabledExplanation))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("\(identifier)-blocked")
            }
            if isFocused, !matches.isEmpty {
                suggestionList
            }
        }
    }

    private var suggestionList: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(matches, id: \.self) { candidate in
                Button {
                    text = candidate
                    // Choosing is not typing: when the caller gave the choice its own meaning, the
                    // submit path (which reads the field as the person left it) is not run.
                    if let onChoose {
                        onChoose(candidate)
                    } else {
                        submit?()
                    }
                } label: {
                    Text(candidate)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.vertical, 3)
                        .padding(.horizontal, 6)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("\(identifier)-suggestion-\(candidate)")
            }
        }
        .background(
            RoundedRectangle(cornerRadius: 6)
                .fill(Color(nsColor: .controlBackgroundColor))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 6)
                .stroke(Color(nsColor: .separatorColor))
        )
        // The list is an offer, not a control: it must not steal the keyboard from the field
        // that is being typed into.
        .accessibilityElement(children: .contain)
    }
}
