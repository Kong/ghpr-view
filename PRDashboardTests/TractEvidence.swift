import XCTest

/// Generic tract-evidence/0.1 recorder for the Swift test target.
///
/// Tests wrap the behavior they already exercise in `TractEvidence.record(scope)` and emit raw
/// boundary facts. One JSONL file is written per test process under `build/tract-swift/evidence.jsonl`
/// (or `TRACT_EVIDENCE_DIR`). Contracts filter the scopes they own.
final class TractEvidenceScope {
    fileprivate let writer: TractEvidenceWriter
    fileprivate let scopeID: String
    private var sequence = 1

    fileprivate init(writer: TractEvidenceWriter, scopeID: String) {
        self.writer = writer
        self.scopeID = scopeID
    }

    fileprivate func nextSequence() -> Int {
        defer { sequence += 1 }
        return sequence
    }

    func emit(
        _ name: String,
        _ data: [String: Any] = [:],
        file: String = #filePath,
        function: String = #function
    ) {
        writer.appendEvent(
            scopeID: scopeID,
            sequence: nextSequence(),
            name: name,
            kind: "emit",
            data: data,
            source: TractEvidenceSource.source(file: file, function: function)
        )
    }
}

private enum TractEvidenceSource {
    static let repositoryRoot: URL = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()

    static func source(file: String, function: String) -> [String: Any] {
        let rootPrefix = repositoryRoot.path.hasSuffix("/") ? repositoryRoot.path : repositoryRoot.path + "/"
        let relative = file.hasPrefix(rootPrefix)
            ? String(file.dropFirst(rootPrefix.count))
            : URL(fileURLWithPath: file).lastPathComponent
        return ["file": relative, "func": function, "line": 0]
    }
}

final class TractEvidenceWriter {
    static let shared: TractEvidenceWriter? = try? TractEvidenceWriter()

    let runID = UUID().uuidString.lowercased()
    private let handle: FileHandle

    private init() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let directory = ProcessInfo.processInfo.environment["TRACT_EVIDENCE_DIR"]
            .map { URL(fileURLWithPath: $0, isDirectory: true) }
            ?? root.appendingPathComponent("build/tract-swift", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let fileURL = directory.appendingPathComponent("evidence.jsonl")
        try Data().write(to: fileURL)
        handle = try FileHandle(forWritingTo: fileURL)
        try handle.seekToEnd()
        try append([
            "type": "meta",
            "spec": "tract-evidence/0.1",
            "run_id": runID,
            "sdk": "ghpr-swift/0.1",
            "ts": Int(Date().timeIntervalSince1970 * 1000),
        ])
    }

    deinit {
        try? handle.close()
    }

    fileprivate func appendEvent(
        scopeID: String,
        eventID: String? = nil,
        sequence: Int,
        name: String,
        kind: String,
        data: [String: Any],
        source: [String: Any]
    ) {
        var record: [String: Any] = [
            "type": "event",
            "id": eventID ?? "\(runID)-\(UUID().uuidString.lowercased())",
            "trace_id": runID,
            "scope_id": scopeID,
            "seq": sequence,
            "name": name,
            "kind": kind,
            "src": source,
        ]
        if !data.isEmpty { record["data"] = data }
        do {
            try append(record)
        } catch {
            XCTFail("Tract evidence write failed: \(error)")
        }
    }

    fileprivate func appendClose(scopeID: String, complete: Bool) {
        do {
            try append([
                "type": "close",
                "trace_id": runID,
                "scope_id": scopeID,
                "complete": complete,
                "pending_async": 0,
            ])
        } catch {
            XCTFail("Tract evidence write failed: \(error)")
        }
    }

    private func append(_ object: [String: Any]) throws {
        var data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        data.append(0x0A)
        try handle.write(contentsOf: data)
    }
}

enum TractEvidence {
    static func record(
        _ scopeName: String,
        file: String = #filePath,
        function: String = #function,
        _ body: (TractEvidenceScope) throws -> Void
    ) rethrows {
        guard let writer = TractEvidenceWriter.shared else {
            XCTFail("Tract evidence file could not be initialized")
            return
        }
        let scopeID = "\(writer.runID)-\(UUID().uuidString.lowercased())"
        let scope = TractEvidenceScope(writer: writer, scopeID: scopeID)
        writer.appendEvent(
            scopeID: scopeID,
            eventID: scopeID,
            sequence: scope.nextSequence(),
            name: scopeName,
            kind: "scope",
            data: [:],
            source: TractEvidenceSource.source(file: file, function: function)
        )
        do {
            try body(scope)
            writer.appendClose(scopeID: scopeID, complete: true)
        } catch {
            writer.appendClose(scopeID: scopeID, complete: false)
            throw error
        }
    }
}
