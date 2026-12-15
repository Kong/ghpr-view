import Foundation

/// Reads the `login` field of GitHub's team-members response.
///
/// Kept apart from the client so the shape is testable without a network: the client's job is the
/// request and the paging, this is what the bytes mean.
enum TeamRosterResponse {

    enum ParseError: Error, Equatable {
        case notAnArray
        case missingLogin(index: Int)
    }

    /// Logins in the order GitHub returned them, deduped case-insensitively with the first spelling
    /// kept — two entries differing only in case are one person, and picking either would make the
    /// roster's spelling depend on page order.
    static func logins(from data: Data) throws -> [String] {
        let object: Any
        do {
            object = try JSONSerialization.jsonObject(with: data)
        } catch {
            throw ParseError.notAnArray
        }
        guard let rows = object as? [[String: Any]] else { throw ParseError.notAnArray }

        var seen = Set<String>()
        var result: [String] = []
        for (index, row) in rows.enumerated() {
            guard let login = (row["login"] as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines),
                  !login.isEmpty else {
                throw ParseError.missingLogin(index: index)
            }
            guard seen.insert(login.lowercased()).inserted else { continue }
            result.append(login)
        }
        return result
    }
}
