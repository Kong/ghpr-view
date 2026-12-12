import Darwin
import Dispatch
import Foundation
import os

private let localSocketLogger = Logger(subsystem: "com.prdashboard", category: "LocalSocketServer")

enum LocalSocketServerError: LocalizedError {
    case alreadyRunning(String)
    case refusingForeignSocket(String)
    case posix(String)

    var errorDescription: String? {
        switch self {
        case .alreadyRunning(let path):
            return "Another PRDashboard local socket server is already listening at \(path)."
        case .refusingForeignSocket(let path):
            return "Refusing to replace \(path) because it is not a socket owned by this user."
        case .posix(let message):
            return message
        }
    }
}

final class LocalSocketServer {
    private static let maxRequestBytes = 1024 * 1024

    private let socketPath: String
    private let snapshotProvider: @MainActor () -> LocalSnapshot
    private let reviewImporter: @MainActor (String, Int, LocalReviewImportPayload) throws -> LocalReviewImportResult
    /// The Saved Views commands need the app's view state, which lives on the main actor.
    private let savedViewsProvider: (@MainActor (LocalAPIRequest, LocalAPICommand) -> LocalAPIResponse)?
    /// Profiles and Team Ops. Same shape as `savedViewsProvider`: the app owns the store, this
    /// file only routes.
    private let profilesProvider: (@MainActor (LocalAPIRequest, LocalAPICommand) -> LocalAPIResponse)?
    /// Whether the profiles file holds an id. Kept separate from `snapshotProvider` so `snapshot`
    /// and `pr` can refuse an unknown id without this file knowing how profiles are stored.
    private let profileExists: (@MainActor (String) -> Bool)?
    private let queue = DispatchQueue(label: "com.prdashboard.local-socket-server")
    private let queueKey = DispatchSpecificKey<Bool>()

    private var listenFD: Int32 = -1
    private var acceptSource: DispatchSourceRead?
    private var listenerClosed: DispatchGroup?
    #if DEBUG
    private var lastStartError: Error?
    #endif

    init(
        socketPath: String = LocalSocketPath.defaultPath(),
        snapshotProvider: @escaping @MainActor () -> LocalSnapshot,
        reviewImporter: @escaping @MainActor (String, Int, LocalReviewImportPayload) throws -> LocalReviewImportResult,
        savedViewsProvider: (@MainActor (LocalAPIRequest, LocalAPICommand) -> LocalAPIResponse)? = nil,
        profilesProvider: (@MainActor (LocalAPIRequest, LocalAPICommand) -> LocalAPIResponse)? = nil,
        profileExists: (@MainActor (String) -> Bool)? = nil
    ) {
        self.socketPath = socketPath
        self.snapshotProvider = snapshotProvider
        self.reviewImporter = reviewImporter
        self.savedViewsProvider = savedViewsProvider
        self.profilesProvider = profilesProvider
        self.profileExists = profileExists
        queue.setSpecific(key: queueKey, value: true)
    }

    deinit {
        stop()
    }

    func start() {
        queue.async { [weak self] in
            self?.startOnQueue()
        }
    }

    func stop() {
        if DispatchQueue.getSpecific(key: queueKey) == true {
            // A source callback can release the last reference. Its own queue must remain free
            // to run the cancel handler after that callback returns.
            stopOnQueue()
            return
        }
        let closed = queue.sync {
            stopOnQueue()
            return listenerClosed
        }
        // Dispatch cancels asynchronously. The path remains in the filesystem, but after stop
        // returns it must no longer accept connections or prevent another instance taking it over.
        closed?.wait()
    }

    private func startOnQueue() {
        guard listenFD < 0 else { return }

        do {
            try prepareSocketDirectory()
            try removeStaleSocketIfNeeded()

            var bound = false
            let fd = socket(AF_UNIX, SOCK_STREAM, 0)
            guard fd >= 0 else {
                throw LocalSocketServerError.posix(
                    POSIXErrorFormatter.message(function: "socket")
                )
            }

            do {
                try configureListeningSocket(fd)
                #if DEBUG
                try beforeBindForTesting?()
                #endif
                try UnixSocketAddress.withAddress(path: socketPath) { address, length in
                    guard bind(fd, address, length) == 0 else {
                        throw LocalSocketServerError.posix(
                            POSIXErrorFormatter.message(function: "bind")
                        )
                    }
                }
                // From here the file at `socketPath` is ours: `bind` created it. Before it, the name
                // belongs to whoever else put it there.
                bound = true

                guard chmod(socketPath, S_IRUSR | S_IWUSR) == 0 else {
                    throw LocalSocketServerError.posix(
                        POSIXErrorFormatter.message(function: "chmod")
                    )
                }

                guard listen(fd, SOMAXCONN) == 0 else {
                    throw LocalSocketServerError.posix(
                        POSIXErrorFormatter.message(function: "listen")
                    )
                }

                listenFD = fd
                let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
                source.setEventHandler { [weak self] in
                    self?.acceptPendingConnections()
                }
                let closed = DispatchGroup()
                closed.enter()
                source.setCancelHandler {
                    close(fd)
                    closed.leave()
                }
                listenerClosed = closed
                acceptSource = source
                source.resume()

                localSocketLogger.info("Local CLI socket listening at \(self.socketPath, privacy: .public)")
            } catch {
                close(fd)
                // Only a step that failed *after* `bind` leaves a file this process created. A
                // failure before it — `setsockopt`, or `bind` itself losing a race with another
                // listener — must not remove the path: it belongs to someone else, and taking the
                // name away leaves a running app listening where no client can reach it. The same
                // reason `stopOnQueue` no longer unlinks.
                if bound {
                    unlink(socketPath)
                }
                throw error
            }
        } catch {
            #if DEBUG
            lastStartError = error
            #endif
            localSocketLogger.error("Failed to start local CLI socket: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func stopOnQueue() {
        if let acceptSource {
            acceptSource.cancel()
            self.acceptSource = nil
        } else if listenFD >= 0 {
            close(listenFD)
        }

        listenFD = -1
        // The file is deliberately left alone. One path serves every build of the app on this
        // machine — the installed copy, a `--tag dev` preview, an app-hosted test host — so a
        // process that stops cannot tell whether the name still belongs to the listener it created
        // or to a newer one that replaced it, and removing the name would take a *running* app's
        // socket away from every client while it keeps listening on a descriptor nobody can reach.
        // Owning the descriptor is not enough to decide this: a predecessor whose name was already
        // replaced still owns its own descriptor, so an ownership test would delete its successor.
        //
        // Nothing needs the cleanup: `removeStaleSocketIfNeeded` at start refuses a path that is
        // being served and removes one that is not, so a clean exit leaves a dead file that the next
        // start clears before binding. Clients are not told the difference either — a failed
        // `connect` reports "not accepting local CLI connections at <path>" for a missing file and
        // for a silent one alike.
    }

    private func configureListeningSocket(_ fd: Int32) throws {
        var noSigPipe: Int32 = 1
        _ = setsockopt(
            fd,
            SOL_SOCKET,
            SO_NOSIGPIPE,
            &noSigPipe,
            socklen_t(MemoryLayout.size(ofValue: noSigPipe))
        )

        let flags = fcntl(fd, F_GETFL, 0)
        guard flags >= 0,
              fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0 else {
            throw LocalSocketServerError.posix(
                POSIXErrorFormatter.message(function: "fcntl")
            )
        }
    }

    private func prepareSocketDirectory() throws {
        let parent = (socketPath as NSString).deletingLastPathComponent
        try FileManager.default.createDirectory(atPath: parent, withIntermediateDirectories: true)
        if parent == LocalSocketPath.defaultDirectory().path {
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: parent)
        }
    }

    private func removeStaleSocketIfNeeded() throws {
        var info = stat()
        if lstat(socketPath, &info) != 0 {
            if errno == ENOENT { return }
            throw LocalSocketServerError.posix(
                POSIXErrorFormatter.message(function: "lstat")
            )
        }

        let isSocket = (info.st_mode & S_IFMT) == S_IFSOCK
        if info.st_uid != getuid() || !isSocket {
            throw LocalSocketServerError.refusingForeignSocket(socketPath)
        }

        if socketAcceptsConnections(at: socketPath) {
            throw LocalSocketServerError.alreadyRunning(socketPath)
        }

        guard unlink(socketPath) == 0 || errno == ENOENT else {
            throw LocalSocketServerError.posix(
                POSIXErrorFormatter.message(function: "unlink")
            )
        }
    }

    #if DEBUG
    /// Runs immediately before `bind`, so a test can make another process take the path in the
    /// window between the staleness check and the bind — the only way that race is reachable.
    var beforeBindForTesting: (() throws -> Void)?

    func lastStartErrorForTesting() -> Error? {
        queue.sync { lastStartError }
    }

    func isListeningForTesting() -> Bool {
        queue.sync { listenFD >= 0 }
    }
    #endif

    private func socketAcceptsConnections(at path: String) -> Bool {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }

        return (try? UnixSocketAddress.withAddress(path: path) { address, length in
            connect(fd, address, length) == 0
        }) ?? false
    }

    private func acceptPendingConnections() {
        while true {
            let clientFD = accept(listenFD, nil, nil)
            if clientFD >= 0 {
                Self.configureAcceptedSocket(clientFD)
                processConnection(clientFD)
            } else if errno == EWOULDBLOCK || errno == EAGAIN {
                return
            } else if errno == EINTR {
                continue
            } else {
                localSocketLogger.error("accept failed: \(String(cString: strerror(errno)), privacy: .public)")
                return
            }
        }
    }

    // accept() on Darwin inherits O_NONBLOCK from the listening socket,
    // but the per-connection handlers below use blocking recv/send.
    private static func configureAcceptedSocket(_ fd: Int32) {
        var noSigPipe: Int32 = 1
        _ = setsockopt(
            fd,
            SOL_SOCKET,
            SO_NOSIGPIPE,
            &noSigPipe,
            socklen_t(MemoryLayout.size(ofValue: noSigPipe))
        )
        let flags = fcntl(fd, F_GETFL, 0)
        if flags >= 0 {
            _ = fcntl(fd, F_SETFL, flags & ~O_NONBLOCK)
        }
    }

    private func processConnection(_ fd: Int32) {
        DispatchQueue.global(qos: .utility).async { [weak self] in
            defer { close(fd) }

            guard Self.authorizePeer(fd) else {
                let response = LocalAPIResponse.failure(
                    code: .unauthorizedPeer,
                    message: "Local API peer UID does not match the app UID."
                )
                try? Self.writeResponse(response, to: fd)
                return
            }

            let response: LocalAPIResponse
            do {
                let request = try Self.readRequest(from: fd)
                response = self?.makeResponseSynchronously(for: request) ??
                    .failure(code: .internalError, message: "Local socket server stopped.")
            } catch {
                response = .failure(
                    code: .invalidRequest,
                    message: error.localizedDescription
                )
            }

            do {
                try Self.writeResponse(response, to: fd)
            } catch {
                localSocketLogger.error("Failed to write local CLI response: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    private static func authorizePeer(_ fd: Int32) -> Bool {
        var uid: uid_t = 0
        var gid: gid_t = 0
        guard getpeereid(fd, &uid, &gid) == 0 else {
            return false
        }
        return uid == getuid()
    }

    private func makeResponseSynchronously(for request: LocalAPIRequest) -> LocalAPIResponse {
        let semaphore = DispatchSemaphore(value: 0)
        var response: LocalAPIResponse?

        Task { @MainActor in
            response = LocalAPIHandler.response(
                for: request,
                snapshotProvider: snapshotProvider,
                reviewImporter: reviewImporter,
                savedViewsProvider: savedViewsProvider,
                profilesProvider: profilesProvider,
                profileExists: profileExists
            )
            semaphore.signal()
        }

        guard semaphore.wait(timeout: .now() + 5) == .success,
              let response else {
            return .failure(
                code: .internalError,
                message: "Timed out while handling local API request."
            )
        }

        return response
    }

    private static func readRequest(from fd: Int32) throws -> LocalAPIRequest {
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)

        while true {
            let result = buffer.withUnsafeMutableBytes { rawBuffer in
                recv(fd, rawBuffer.baseAddress, rawBuffer.count, 0)
            }

            if result > 0 {
                if let newlineIndex = buffer.prefix(result).firstIndex(of: 0x0A) {
                    data.append(contentsOf: buffer.prefix(newlineIndex))
                    break
                }

                if data.count + result > maxRequestBytes {
                    throw LocalSocketClientError.invalidResponse("Local API request is too large.")
                }
                data.append(contentsOf: buffer.prefix(result))
            } else if result == 0 {
                break
            } else if errno == EINTR {
                continue
            } else {
                throw LocalSocketClientError.readFailed(
                    POSIXErrorFormatter.message(function: "recv")
                )
            }
        }

        guard !data.isEmpty else {
            throw LocalSocketClientError.invalidResponse("Local API request is empty.")
        }

        return try LocalAPIJSON.decode(LocalAPIRequest.self, from: data)
    }

    private static func writeResponse(_ response: LocalAPIResponse, to fd: Int32) throws {
        var payload = try LocalAPIJSON.encode(response)
        payload.append(0x0A)

        try payload.withUnsafeBytes { rawBuffer in
            guard let baseAddress = rawBuffer.baseAddress else { return }
            var bytesWritten = 0

            while bytesWritten < rawBuffer.count {
                let result = send(
                    fd,
                    baseAddress.advanced(by: bytesWritten),
                    rawBuffer.count - bytesWritten,
                    0
                )

                if result > 0 {
                    bytesWritten += result
                } else if result < 0 && errno == EINTR {
                    continue
                } else {
                    throw LocalSocketClientError.writeFailed(
                        POSIXErrorFormatter.message(function: "send")
                    )
                }
            }
        }
    }
}
