import Foundation

// MARK: - Saved Views H · browser prefill import
//
// The browser (userscript) opens `ghpr://view/import?...` from a GitHub PR search or Milestone
// page. Everything in that URL came from outside the app, so it is validated before any UI opens:
// `source` is a route label, never trusted to mean anything else, and the parameters each source
// accepts are checked against the same shape the Settings editor would accept.
//
// The URL only asks for a prefilled editor. Nothing is saved until the person presses Save in the
// target profile, and Cancel leaves the file untouched.

enum SavedViewImportSource: String, Equatable, Sendable {
    case githubPullSearch = "github-pull-search"
    case githubMilestone = "github-milestone"
}

enum SavedViewImportPrefill: Equatable, Sendable {
    case search(query: String, repository: String?)
    case milestone(repository: String, number: Int)
}

enum SavedViewImportURLError: Error, Equatable, LocalizedError, Sendable {
    case malformedURL
    case unsupportedScheme
    case unsupportedRoute
    case missingSource
    case unsupportedSource(String)
    case duplicateParameter(String)
    case missingParameter(String)
    case invalidParameter(String)
    case queryTooLong(Int)
    case numberOutOfRange(String)

    var errorDescription: String? {
        switch self {
        case .malformedURL: return "The link is not a valid URL."
        case .unsupportedScheme: return "Only ghpr:// links can be imported."
        case .unsupportedRoute: return "The link does not point at a view import."
        case .missingSource: return "The link has no import source."
        case .unsupportedSource(let value): return "Unknown import source “\(value)”."
        case .duplicateParameter(let name): return "The link repeats “\(name)”."
        case .missingParameter(let name): return "The link is missing “\(name)”."
        case .invalidParameter(let name): return "The link has an invalid “\(name)”."
        case .queryTooLong(let limit): return "The search query is longer than \(limit) characters."
        case .numberOutOfRange(let name): return "The link has a milestone number out of range for “\(name)”."
        }
    }
}

enum SavedViewImportURL {
    static let scheme = "ghpr"
    static let host = "view"
    static let path = "/import"
    static let maximumQueryLength = 1024
    static let maximumRepositoryLength = 140

    /// Parses an incoming `ghpr://` URL. Anything that is not a `ghpr://view/import` link returns
    /// `.unsupportedRoute` (or `.unsupportedScheme`), which the app logs and ignores.
    static func parse(_ url: URL) -> Result<SavedViewImportPrefill, SavedViewImportURLError> {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return .failure(.malformedURL)
        }
        guard components.scheme?.lowercased() == scheme else {
            return .failure(.unsupportedScheme)
        }
        guard components.host?.lowercased() == host,
              components.path.lowercased() == path else {
            return .failure(.unsupportedRoute)
        }
        guard components.user == nil, components.password == nil, components.port == nil else {
            return .failure(.malformedURL)
        }

        var values: [String: String] = [:]
        for item in components.queryItems ?? [] {
            let name = item.name.lowercased()
            guard values[name] == nil else { return .failure(.duplicateParameter(name)) }
            values[name] = item.value ?? ""
        }

        guard let sourceRaw = values["source"] else { return .failure(.missingSource) }
        guard let source = SavedViewImportSource(rawValue: sourceRaw) else {
            return .failure(.unsupportedSource(sourceRaw))
        }

        switch source {
        case .githubPullSearch:
            if values["milestone"] != nil {
                return .failure(.invalidParameter("milestone"))
            }
            guard let rawQuery = values["query"] else { return .failure(.missingParameter("query")) }
            let query: String
            switch validateQuery(rawQuery) {
            case .failure(let error): return .failure(error)
            case .success(let value): query = value
            }
            let repository: String?
            if let rawRepository = values["repository"] {
                switch validateRepository(rawRepository) {
                case .failure(let error): return .failure(error)
                case .success(let value): repository = value
                }
            } else {
                repository = nil
            }
            return .success(.search(query: query, repository: repository))

        case .githubMilestone:
            if values["query"] != nil {
                return .failure(.invalidParameter("query"))
            }
            guard let rawRepository = values["repository"] else {
                return .failure(.missingParameter("repository"))
            }
            let repository: String
            switch validateRepository(rawRepository) {
            case .failure(let error): return .failure(error)
            case .success(let value): repository = value
            }
            guard let rawNumber = values["milestone"] else {
                return .failure(.missingParameter("milestone"))
            }
            let number: Int
            switch validateMilestoneNumber(rawNumber) {
            case .failure(let error): return .failure(error)
            case .success(let value): number = value
            }
            return .success(.milestone(repository: repository, number: number))
        }
    }

    /// Builds the link the userscript opens. Spaces and reserved characters are percent-encoded
    /// (never `+`), so `parse(makeURL(...))` gives back the query byte for byte.
    static func makeURL(
        source: SavedViewImportSource,
        repository: String? = nil,
        query: String? = nil,
        milestone: Int? = nil
    ) -> URL? {
        var components = URLComponents()
        components.scheme = scheme
        components.host = host
        components.path = path
        var items = [URLQueryItem(name: "source", value: source.rawValue)]
        if let repository { items.append(URLQueryItem(name: "repository", value: repository)) }
        if let query { items.append(URLQueryItem(name: "query", value: query)) }
        if let milestone { items.append(URLQueryItem(name: "milestone", value: String(milestone))) }
        components.queryItems = items
        return components.url
    }

    /// The search view's saved query for a `github-pull-search` link.
    ///
    /// A GitHub PR search page (`/owner/repo/pulls?q=…`) is narrowed to its repository by the
    /// page around it. A saved view has no page, so the same narrowing is written into the query
    /// as GitHub's `repo:owner/name` qualifier. GitHub ORs several `repo:` qualifiers, which would
    /// widen the view past the page rather than keep it: when the query already names a repository,
    /// the author's own scope is left exactly as written.
    static func searchQuery(_ query: String, repository: String?) -> String {
        guard let repository = repository?.trimmingCharacters(in: .whitespacesAndNewlines),
              !repository.isEmpty else { return query }
        let hasRepositoryQualifier = SearchQueryConditions.tokens(in: query).contains { token in
            token.lowercased().hasPrefix("repo:")
        }
        guard !hasRepositoryQualifier else { return query }
        return "repo:\(repository) \(query)"
    }

    // MARK: - Field validation

    private static func validateQuery(_ raw: String) -> Result<String, SavedViewImportURLError> {
        // Control characters are refused in the raw value, before trimming: a leading newline or
        // trailing tab is still a control character in the link, not whitespace to forgive.
        if raw.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }) {
            return .failure(.invalidParameter("query"))
        }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .failure(.missingParameter("query")) }
        guard trimmed.count <= maximumQueryLength else {
            return .failure(.queryTooLong(maximumQueryLength))
        }
        return .success(trimmed)
    }

    private static func validateRepository(_ raw: String) -> Result<String, SavedViewImportURLError> {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= maximumRepositoryLength else {
            return .failure(.invalidParameter("repository"))
        }
        let parts = trimmed.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2 else { return .failure(.invalidParameter("repository")) }
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_.-")
        for part in parts {
            guard !part.isEmpty, part != ".", part != "..",
                  part.unicodeScalars.allSatisfy({ allowed.contains($0) }) else {
                return .failure(.invalidParameter("repository"))
            }
        }
        return .success(parts.joined(separator: "/"))
    }

    private static func validateMilestoneNumber(_ raw: String) -> Result<Int, SavedViewImportURLError> {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .failure(.missingParameter("milestone")) }
        guard trimmed.allSatisfy({ $0.isASCII && $0.isNumber }), !trimmed.hasPrefix("0") else {
            return .failure(.invalidParameter("milestone"))
        }
        guard let number = Int(trimmed), number > 0 else {
            return .failure(.numberOutOfRange("milestone"))
        }
        return .success(number)
    }
}
