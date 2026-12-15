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
        /// Every copy of a pull request the round carried, before the list order overwrote one with
        /// another. Milestones picks its own winning observation, so it needs to find the copy that
        /// matches this round's row rather than whichever section came last.
        private let candidatesByKey: [String: [PullRequest]]

        init(_ list: PRList) {
            // A pull request can appear in more than one section; the sections are how the app groups
            // them, not distinct records, so a later copy of the same key describes the same request.
            let all = list.pullRequests + list.mentionedPullRequests
                + list.directMentionPullRequests + list.mergedPullRequests
            var byKey: [String: PullRequest] = [:]
            var candidatesByKey: [String: [PullRequest]] = [:]
            for pr in all {
                let key = Self.key(repository: "\(pr.repositoryOwner)/\(pr.repositoryName)", number: pr.number)
                byKey[key] = pr
                candidatesByKey[key, default: []].append(pr)
            }
            self.byKey = byKey
            self.candidatesByKey = candidatesByKey
        }

        /// `nil` means this round did not describe the pull request. It is not a zero-valued row.
        func pullRequest(repository: String, number: Int) -> PullRequest? {
            byKey[Self.key(repository: repository, number: number)]
        }

        /// The copy of the pull request that matches a Milestones row's winning observation.
        ///
        /// Milestones chooses one observation per pull request (newest, then the later collection
        /// round) and draws the card from that row. The section order is not an observation order:
        /// an older copy can sit in a later section and overwrite the newer one in `byKey`, so the
        /// Milestones surfaces ask for the copy that carries the row's own update time and state.
        /// When `updatedAt` and state tie, the aggregation keeps the first observation in section
        /// order (authored, review requests, mentioned, direct mentions, merged); the candidates
        /// here are in that same order, so the first match is the copy the sections draw.
        /// No exact copy means no native card rather than a card from an older observation.
        func pullRequest(matching snapshot: LocalPRSnapshot) -> PullRequest? {
            let key = Self.key(repository: snapshot.repository, number: snapshot.number)
            guard let candidates = candidatesByKey[key] else { return nil }
            return candidates.first { candidate in
                candidate.updatedAt == snapshot.updatedAt
                    && candidate.state.rawValue.caseInsensitiveCompare(snapshot.state) == .orderedSame
            }
        }

        private static func key(repository: String, number: Int) -> String {
            // The number alone is not an identity: the same number exists in every repository.
            "\(repository)#\(number)"
        }
    }

    static func index(_ list: PRList) -> Index { Index(list) }
}
