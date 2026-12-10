import Foundation

/// The pull requests of one round, addressable by repository and number.
///
/// Built once per round and handed to every row: a row must not walk the whole list, and two rows must
/// not be able to see different lists. It only looks up. The view's own rules decide which rows a view
/// contains and which blockers it reports; CI, review, threads and conflicts are whatever the app last
/// saw about that pull request. A match is rendered by the same native row as All.
enum SavedViewRowSnapshotLookup {

    struct Index {
        private let byKey: [String: PullRequest]

        init(_ list: PRList) {
            // A pull request can appear in more than one section; the sections are how the app groups
            // them, not distinct records, so a later copy of the same key describes the same request.
            let all = list.pullRequests + list.mentionedPullRequests
                + list.directMentionPullRequests + list.mergedPullRequests
            var byKey: [String: PullRequest] = [:]
            for pr in all {
                byKey[Self.key(repository: "\(pr.repositoryOwner)/\(pr.repositoryName)", number: pr.number)] = pr
            }
            self.byKey = byKey
        }

        /// `nil` means this round did not describe the pull request. It is not a zero-valued row.
        func pullRequest(repository: String, number: Int) -> PullRequest? {
            byKey[Self.key(repository: repository, number: number)]
        }

        private static func key(repository: String, number: Int) -> String {
            // The number alone is not an identity: the same number exists in every repository.
            "\(repository)#\(number)"
        }
    }

    static func index(_ list: PRList) -> Index { Index(list) }
}
