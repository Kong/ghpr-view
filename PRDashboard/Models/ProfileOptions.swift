enum ProfileKind: String, Codable, Sendable, CaseIterable {
    case personal
    case team
}

enum NotificationMode: String, Codable, Sendable, CaseIterable {
    case normal
    case focusMute = "focus_mute"
}
