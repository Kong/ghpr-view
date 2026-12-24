import Foundation

struct ReviewThread: Identifiable, Codable {
    let id: String
    let isResolved: Bool
    let isOutdated: Bool
    let path: String?
    let line: Int?
    let comments: [ReviewComment]
    // GitHub returns only the first few comment bodies in the list response.
    var lastCommentLogin: String? = nil
    // Overlay applied by PRManager from its persisted Set<String>; not encoded.
    var isRead: Bool = false

    enum CodingKeys: String, CodingKey {
        case id, isResolved, isOutdated, path, line, comments, lastCommentLogin
    }

    var latestComment: ReviewComment? {
        comments.last
    }

    var latestCommentAuthor: String? {
        lastCommentLogin ?? latestComment?.author
    }

    var isUnresolved: Bool {
        !isResolved && !isOutdated
    }

    var isUnreadUnresolved: Bool {
        isUnresolved && !isRead
    }

    var isReadUnresolved: Bool {
        isUnresolved && isRead
    }
}

struct ReviewComment: Identifiable, Codable {
    let id: String
    let author: String
    let body: String
    let createdAt: Date
}
