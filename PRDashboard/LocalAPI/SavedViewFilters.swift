import Foundation

// MARK: - Saved Views F · filter expression
//
// Parsed on the app side only. The wire carries the raw tokens, so the CLI — which compiles the
// wire types without the app's models — never has to know what a stage is.

/// Parsed filter expression. Parsing happens once, at the request boundary, so unknown values
/// fail there with `invalid_filter` instead of silently matching nothing.
struct SavedViewFilters: Equatable, Sendable {
    var blockers: Set<BlockerKind> = []
    var stages: Set<PRStage> = []

    var isEmpty: Bool { blockers.isEmpty && stages.isEmpty }

    /// Values may be blocker kinds or stages, in one comma-separated list, because that is how
    /// people type them. Anything else is an error, not a no-op.
    /// One mapping for every caller: an unknown token is `invalid_filter`, never "matches nothing".
    static func parseResult(_ raw: [String]) -> Result<SavedViewFilters, SavedViewAPIRequestFailure> {
        do {
            return .success(try parse(raw))
        } catch let error as SavedViewFilterError {
            switch error {
            case .unknownValue(let value):
                return .failure(.invalidFilter(value))
            }
        } catch {
            return .failure(.invalidFilter("unparseable filter"))
        }
    }

    static func parse(_ raw: [String]) throws -> SavedViewFilters {
        var filters = SavedViewFilters()
        for token in raw {
            for piece in token.split(separator: ",") {
                let value = piece.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !value.isEmpty else { continue }
                if let stage = PRStage(rawValue: value) {
                    filters.stages.insert(stage)
                } else if let blocker = BlockerKind(rawValue: value) {
                    filters.blockers.insert(blocker)
                } else {
                    throw SavedViewFilterError.unknownValue(value)
                }
            }
        }
        return filters
    }

    func matches(stage: PRStage, blockers: [BlockerKind]) -> Bool {
        if !stages.isEmpty && !stages.contains(stage) { return false }
        if !self.blockers.isEmpty && !blockers.contains(where: { self.blockers.contains($0) }) {
            return false
        }
        return true
    }
}

enum SavedViewFilterError: Error, Equatable {
    case unknownValue(String)
}
