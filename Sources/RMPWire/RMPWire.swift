// SPDX-License-Identifier: GPL-3.0-or-later
// RMPWire — same-user local IPC between the `rmp` CLI and the running
// Retro Music Player GUI over a Unix domain socket. No daemon, no network.
//
// Security model (same-user only):
// - The socket lives in a per-user directory created mode 0700, verified
//   to be a real directory (not a symlink) owned by the effective uid;
//   the socket file itself is chmod 0600 after bind.
// - The server verifies peer credentials on every
//   accepted connection and drops peers whose uid differs.
// - A lifetime flock on a lock file in the endpoint directory guarantees
//   exactly one server per endpoint, and lets a stale socket left by a
//   crashed app be unlinked and rebound safely.
//
// Framing: 4-byte big-endian length prefix + payload, both directions.
// Messages are capped at `maxMessageSize`. The client never retries a
// request after its bytes have been sent (requests may be non-idempotent);
// it only re-attempts *connects* while waiting for a just-launched app.

import AppKit
import Darwin
import Foundation

public enum RMPWireError: Error, Sendable {
    case messageTooLarge(limit: Int)
    case malformedMessage(String)
    case notRunning
    case timedOut(String)
    case connectionFailed(String)
    case appLaunchFailed(String)
    case alreadyServing
    case insecurePath(String)
    case peerNotAuthorized
    case ioError(String)
}

extension RMPWireError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .notRunning: return "Retro Music Player is not running"
        case .messageTooLarge(let limit):
            return "message exceeds the \(limit)-byte limit"
        case .malformedMessage(let detail):
            return "malformed message: \(detail)"
        case .timedOut(let detail):
            return "timed out: \(detail)"
        case .connectionFailed(let detail):
            return "connection failed: \(detail)"
        case .appLaunchFailed(let detail):
            return "could not launch Retro Music Player: \(detail)"
        case .alreadyServing:
            return "an RMPWire server is already running for this endpoint"
        case .insecurePath(let detail):
            return "insecure socket path: \(detail)"
        case .peerNotAuthorized:
            return "peer is not the current user"
        case .ioError(let detail):
            return "I/O error: \(detail)"
        }
    }
}

public enum RMPWire {
    /// Hard cap for a single framed message, either direction (16 MiB).
    public static let maxMessageSize = 16 * 1024 * 1024
    /// How long a client waits for a response after sending (300 s).
    public static let responseTimeout: TimeInterval = 300
    /// How long a client waits for a just-launched app to start serving.
    public static let launchTimeout: TimeInterval = 30

    private static let sendTimeout: TimeInterval = 60
    private static let serverReadTimeout: TimeInterval = 60

    private static let solSocket = SOL_SOCKET
    private static let soError = SO_ERROR
    private static let soReceiveTimeout = SO_RCVTIMEO
    private static let soSendTimeout = SO_SNDTIMEO
    private static let soNoSigPipe = SO_NOSIGPIPE
    private static let sunPathLimit = 104

    // MARK: - Server

    public typealias Reply = (data: Data, quit: Bool)

    /// Starts the IPC server and retains it for the lifetime of the app.
    /// Claim ownership before constructing the audio engine or opening stores.
    @MainActor
    public static func serve(
        acceptanceRoot: String?,
        handler: @escaping @MainActor @Sendable (Data) async -> Reply
    ) throws {
        let path = try endpointPath(acceptanceRoot: acceptanceRoot)
        if let existing = server {
            if existing.path == path { return }
            throw RMPWireError.alreadyServing
        }
        server = try Server.start(path: path, handler: handler)
    }

    @MainActor
    private static var server: Server?

    private final class Server: @unchecked Sendable {
        let path: String
        private let listenFD: Int32
        private let lockFD: Int32
        private let handler: @MainActor @Sendable (Data) async -> Reply

        private init(
            path: String,
            listenFD: Int32,
            lockFD: Int32,
            handler: @escaping @MainActor @Sendable (Data) async -> Reply
        ) {
            self.path = path
            self.listenFD = listenFD
            self.lockFD = lockFD
            self.handler = handler
        }

        deinit {
            if listenFD >= 0 { Darwin.close(listenFD) }
            unlink(path)
            if lockFD >= 0 {
                flock(lockFD, LOCK_UN)
                Darwin.close(lockFD)
            }
        }

        static func start(
            path: String,
            handler: @escaping @MainActor @Sendable (Data) async -> Reply
        ) throws -> Server {
            let directory = (path as NSString).deletingLastPathComponent
            try ensureSecureDirectory(directory)
            let socketName = (path as NSString).lastPathComponent

            // Hold an exclusive flock for the server's whole life: a second
            // app instance must not steal the endpoint.
            let lockPath = (directory as NSString)
                .appendingPathComponent(".\(socketName).lock")
            let lockFD = open(lockPath, O_CREAT | O_RDWR, 0o600)
            guard lockFD >= 0 else {
                throw RMPWireError.ioError("lock file: \(String(cString: strerror(errno)))")
            }
            guard flock(lockFD, LOCK_EX | LOCK_NB) == 0 else {
                Darwin.close(lockFD)
                throw RMPWireError.alreadyServing
            }

            do {
                try clearStaleSocket(at: path)
                let fd = try bindSocket(at: path)
                let server = Server(path: path, listenFD: fd, lockFD: lockFD, handler: handler)
                server.acceptLoop()
                return server
            } catch {
                if errno == EADDRINUSE {
                    flock(lockFD, LOCK_UN)
                    Darwin.close(lockFD)
                    throw RMPWireError.alreadyServing
                }
                flock(lockFD, LOCK_UN)
                Darwin.close(lockFD)
                throw error
            }
        }

        private func acceptLoop() {
            let listenFD = self.listenFD
            let handler = self.handler
            let slots = DispatchSemaphore(value: 8)
            DispatchQueue.global(qos: .default).async {
                while true {
                    slots.wait()
                    let conn = accept(listenFD, nil, nil)
                    if conn < 0 {
                        slots.signal()
                        if errno == EINTR { continue }
                        break
                    }
                    DispatchQueue.global(qos: .default).async {
                        guard peerIsCurrentUser(conn) else {
                            Darwin.close(conn)
                            slots.signal()
                            return
                        }
                        setNoSigPipe(conn)
                        setTimeout(conn, option: soReceiveTimeout, seconds: serverReadTimeout)
                        setTimeout(conn, option: soSendTimeout, seconds: responseTimeout)
                        guard let request = try? readFrame(conn) else {
                            Darwin.close(conn)
                            slots.signal()
                            return
                        }
                        Task {
                            let response = await handler(request)
                            DispatchQueue.global().async {
                                defer {
                                    Darwin.close(conn)
                                    slots.signal()
                                }
                                try? writeFrame(conn, response.data)
                                // AppKit may exit synchronously. Finish the reply first.
                                if response.quit {
                                    Task { @MainActor in NSApp.terminate(nil) }
                                }
                            }
                        }
                    }
                }
            }
        }

        /// Removes a leftover socket file from a dead process. A live
        /// listener means another server owns the endpoint.
        private static func clearStaleSocket(at path: String) throws {
            var st = stat()
            guard lstat(path, &st) == 0 else {
                if errno == ENOENT { return }
                throw RMPWireError.ioError("stat socket: \(String(cString: strerror(errno)))")
            }
            guard (st.st_mode & S_IFMT) == S_IFSOCK else {
                throw RMPWireError.insecurePath("\(path) exists and is not a socket")
            }
            switch attemptConnect(path: path, timeoutMs: 300) {
            case .connected(let fd):
                Darwin.close(fd)
                throw RMPWireError.alreadyServing
            case .absent:
                unlink(path)
            case .failed(let error):
                throw error
            }
        }

        private static func bindSocket(at path: String) throws -> Int32 {
            let fd = socket(AF_UNIX, SOCK_STREAM, 0)
            guard fd >= 0 else {
                throw RMPWireError.ioError("socket: \(String(cString: strerror(errno)))")
            }
            setNoSigPipe(fd)
            var addr = address(path)
            let bound = withUnsafeBytes(of: &addr) { raw in
                bind(
                    fd, raw.baseAddress!.assumingMemoryBound(to: sockaddr.self),
                    socklen_t(MemoryLayout<sockaddr_un>.size))
            }
            guard bound == 0 else {
                let message = String(cString: strerror(errno))
                Darwin.close(fd)
                throw RMPWireError.ioError("bind \(path): \(message)")
            }
            _ = chmod(path, 0o600)
            guard listen(fd, 32) == 0 else {
                let message = String(cString: strerror(errno))
                Darwin.close(fd)
                unlink(path)
                throw RMPWireError.ioError("listen: \(message)")
            }
            return fd
        }
    }

    // MARK: - Client

    /// Sends one framed request to the running app and awaits the framed
    /// response. When no server answers, launches the app (enclosing .app
    /// bundle in the background, or the sibling `MidiPlayerApp` binary in
    /// dev builds) and waits for it to serve. Once the request bytes are
    /// sent it is never retried.
    public static func request(_ data: Data, launchIfNeeded: Bool) async throws -> Data {
        guard data.count <= maxMessageSize else {
            throw RMPWireError.messageTooLarge(limit: maxMessageSize)
        }
        let root = environmentAcceptanceRoot()
        let path = try endpointPath(acceptanceRoot: root)
        let directory = (path as NSString).deletingLastPathComponent
        try ensureSecureDirectory(directory)

        let conn = try await connectOrLaunch(
            path: path, acceptanceRoot: root, launchIfNeeded: launchIfNeeded)
        return try exchange(data, on: conn)
    }

    /// A simultaneous foreground launch lost the server lock. Forward its
    /// request to the winner without launching another copy or taking the
    /// CLI launch lock (which may still be held by the original client).
    public static func requestExisting(_ data: Data, acceptanceRoot: String?) async throws -> Data {
        let path = try endpointPath(acceptanceRoot: acceptanceRoot)
        return try exchange(data, on: await waitForServer(path: path))
    }

    private static func exchange(_ data: Data, on conn: Int32) throws -> Data {
        defer { Darwin.close(conn) }
        guard peerIsCurrentUser(conn) else { throw RMPWireError.peerNotAuthorized }

        setNoSigPipe(conn)
        setTimeout(conn, option: soSendTimeout, seconds: sendTimeout)
        setTimeout(conn, option: soReceiveTimeout, seconds: responseTimeout)
        // The request goes out exactly once from here on.
        try writeFrame(conn, data)
        let response = try readFrame(conn)
        return response
    }

    private static func connectOrLaunch(path: String, acceptanceRoot: String?, launchIfNeeded: Bool)
        async throws -> Int32
    {
        switch attemptConnect(path: path, timeoutMs: 2000) {
        case .connected(let fd):
            return fd
        case .failed(let error):
            throw error
        case .absent:
            guard launchIfNeeded else { throw RMPWireError.notRunning }
        }

        // Serialize launchers: the first client launches, the rest re-check
        // after acquiring the launch lock and find the server up by then.
        let directory = (path as NSString).deletingLastPathComponent
        let socketName = (path as NSString).lastPathComponent
        let launchLockPath = (directory as NSString)
            .appendingPathComponent(".\(socketName).launch.lock")
        let lock = try await FileLock.acquire(path: launchLockPath, timeout: launchTimeout)

        defer { lock.release() }
        switch attemptConnect(path: path, timeoutMs: 1000) {
        case .connected(let fd): return fd
        case .failed(let error): throw error
        case .absent: try await launchApp(acceptanceRoot: acceptanceRoot)
        }
        return try await waitForServer(path: path)
    }

    private static func waitForServer(path: String) async throws -> Int32 {

        // Poll connects (nothing sent yet) until the app is serving.
        let deadline = Date().addingTimeInterval(launchTimeout)
        while Date() < deadline {
            switch attemptConnect(path: path, timeoutMs: 1000) {
            case .connected(let fd):
                return fd
            case .failed(let error):
                throw error
            case .absent:
                break
            }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        throw RMPWireError.timedOut("app did not start serving within \(Int(launchTimeout)) s")
    }

    /// Launches the GUI: the enclosing .app bundle via LaunchServices in
    /// the background when running from one, otherwise the sibling
    /// `MidiPlayerApp` binary next to this (symlink-resolved) executable.
    @MainActor
    private static func launchApp(acceptanceRoot: String?) async throws {
        guard let executable = Bundle.main.executableURL?.resolvingSymlinksInPath() else {
            throw RMPWireError.appLaunchFailed("Cannot locate rmp")
        }
        let directory = executable.deletingLastPathComponent()
        let bundle = directory.deletingLastPathComponent().deletingLastPathComponent()
        // Ignore windows saved by a previous GUI launch for this process only.
        // Scene launch suppression alone does not prevent AppKit restoration.
        let arguments =
            ["--headless", "-ApplePersistenceIgnoreState", "YES"]
            + (acceptanceRoot.map { ["--acceptance-root", $0] } ?? [])
        if bundle.pathExtension == "app" {
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.activates = false
            configuration.createsNewApplicationInstance = acceptanceRoot != nil
            configuration.arguments = arguments
            _ = try await NSWorkspace.shared.openApplication(
                at: bundle, configuration: configuration)
            return
        }
        let sibling = directory.appendingPathComponent("MidiPlayerApp").path
        let process = Process()
        process.executableURL = URL(fileURLWithPath: sibling)
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            throw RMPWireError.appLaunchFailed("sibling launch: \(error.localizedDescription)")
        }
    }

    // MARK: - Endpoint derivation

    private static func environmentAcceptanceRoot() -> String? {
        guard let raw = ProcessInfo.processInfo.environment["RMP_ACCEPTANCE_ROOT"] else {
            return nil
        }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        var path = (trimmed as NSString).expandingTildeInPath
        if !path.hasPrefix("/") {
            path = (FileManager.default.currentDirectoryPath as NSString)
                .appendingPathComponent(path)
        }
        return (path as NSString).standardizingPath
    }

    /// Socket path for an endpoint. Normal: `$TMPDIR/rmp-wire-<uid>/sock`.
    /// Acceptance: `<root>/rmp-wire/sock`, falling back to a hashed name
    /// under `$TMPDIR` when `sun_path` (104 bytes) would overflow.
    private static func endpointPath(acceptanceRoot root: String?) throws -> String {
        let directory: String
        if let root {
            let candidate = (root as NSString).appendingPathComponent("rmp-wire")
            if candidate.utf8.count + 6 < sunPathLimit {
                directory = candidate
            } else {
                directory = (NSTemporaryDirectory() as NSString)
                    .appendingPathComponent("rmp-wire-\(fnv1a(root))")
            }
        } else {
            directory = (NSTemporaryDirectory() as NSString)
                .appendingPathComponent("rmp-wire-\(getuid())")
        }
        let path = (directory as NSString).appendingPathComponent("sock")
        guard path.utf8.count < sunPathLimit else {
            throw RMPWireError.insecurePath("Socket path too long")
        }
        return path
    }

    private static func fnv1a(_ string: String) -> String {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in string.utf8 {
            hash ^= UInt64(byte)
            hash &*= 0x0000_0100_0000_01b3
        }
        return String(hash, radix: 16)
    }

    // MARK: - Directory security

    /// Creates the endpoint directory if needed and verifies it is a
    /// non-symlink directory owned by the effective uid with owner-only
    /// permissions (repairing permissions when we own it).
    private static func ensureSecureDirectory(_ path: String) throws {
        let fm = FileManager.default
        if !fm.fileExists(atPath: path) {
            try fm.createDirectory(
                atPath: path, withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700])
        }
        var st = stat()
        guard lstat(path, &st) == 0 else {
            throw RMPWireError.ioError("stat \(path): \(String(cString: strerror(errno)))")
        }
        guard (st.st_mode & S_IFMT) == S_IFDIR else {
            throw RMPWireError.insecurePath("\(path) is not a directory")
        }
        guard st.st_uid == getuid() else {
            throw RMPWireError.insecurePath("\(path) is not owned by the current user")
        }
        if (st.st_mode & 0o077) != 0 {
            guard chmod(path, 0o700) == 0 else {
                throw RMPWireError.insecurePath("\(path) has group/world permissions")
            }
        }
    }

    // MARK: - Socket helpers

    private enum ConnectAttempt {
        case connected(Int32)
        case absent
        case failed(RMPWireError)
    }

    private static func attemptConnect(path: String, timeoutMs: Int32) -> ConnectAttempt {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            return .failed(.ioError("socket: \(String(cString: strerror(errno)))"))
        }
        setNoSigPipe(fd)
        var flags = fcntl(fd, F_GETFL, 0)
        if flags >= 0 { _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK) }

        var addr = address(path)
        let result = withUnsafeBytes(of: &addr) { raw in
            connect(
                fd, raw.baseAddress!.assumingMemoryBound(to: sockaddr.self),
                socklen_t(MemoryLayout<sockaddr_un>.size))
        }
        if result == 0 {
            clearNonBlocking(fd, flags: &flags)
            return .connected(fd)
        }
        let connectError = errno
        if connectError == EINPROGRESS {
            var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
            let polled = poll(&pfd, 1, timeoutMs)
            if polled > 0, (pfd.revents & Int16(POLLOUT)) != 0 {
                var socketError: Int32 = 0
                var length = socklen_t(MemoryLayout<Int32>.size)
                guard getsockopt(fd, solSocket, soError, &socketError, &length) == 0 else {
                    Darwin.close(fd)
                    return .failed(.connectionFailed(path))
                }
                if socketError == 0 {
                    clearNonBlocking(fd, flags: &flags)
                    return .connected(fd)
                }
                Darwin.close(fd)
                return mapConnectError(socketError, path: path)
            }
            Darwin.close(fd)
            return .failed(.timedOut("connect to \(path)"))
        }
        Darwin.close(fd)
        return mapConnectError(connectError, path: path)
    }

    private static func mapConnectError(_ error: Int32, path: String) -> ConnectAttempt {
        switch error {
        case ENOENT, ECONNREFUSED, ENOTDIR:
            return .absent
        default:
            return .failed(.ioError("connect \(path): \(String(cString: strerror(error)))"))
        }
    }

    private static func clearNonBlocking(_ fd: Int32, flags: inout Int32) {
        if flags >= 0 { _ = fcntl(fd, F_SETFL, flags & ~O_NONBLOCK) }
    }

    private static func setNoSigPipe(_ fd: Int32) {
        var value: Int32 = 1
        setsockopt(fd, solSocket, soNoSigPipe, &value, socklen_t(MemoryLayout<Int32>.size))
    }

    private static func setTimeout(_ fd: Int32, option: Int32, seconds: TimeInterval) {
        var timeout = timeval(tv_sec: Int(seconds), tv_usec: 0)
        setsockopt(fd, solSocket, option, &timeout, socklen_t(MemoryLayout<timeval>.size))
    }

    private static func address(_ path: String) -> sockaddr_un {
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        addr.sun_len = UInt8(path.utf8.count + 2)
        withUnsafeMutableBytes(of: &addr.sun_path) { $0.copyBytes(from: path.utf8) }
        return addr
    }

    private static func peerIsCurrentUser(_ fd: Int32) -> Bool {
        var uid: uid_t = 0
        var gid: gid_t = 0
        return getpeereid(fd, &uid, &gid) == 0 && uid == geteuid()
    }

    // MARK: - Framing

    private static func writeFrame(_ fd: Int32, _ payload: Data) throws {
        guard payload.count <= maxMessageSize else {
            throw RMPWireError.messageTooLarge(limit: maxMessageSize)
        }
        var header = UInt32(payload.count).bigEndian
        try sendAll(fd, Data(bytes: &header, count: 4))
        if !payload.isEmpty {
            try sendAll(fd, payload)
        }
    }

    private static func readFrame(_ fd: Int32) throws -> Data {
        var header = [UInt8](repeating: 0, count: 4)
        try recvAll(fd, &header, count: 4)
        let length = Int(
            (UInt32(header[0]) << 24) | (UInt32(header[1]) << 16) | (UInt32(header[2]) << 8)
                | UInt32(header[3]))
        guard length <= maxMessageSize else {
            throw RMPWireError.malformedMessage("length \(length) exceeds limit")
        }
        var payload = [UInt8](repeating: 0, count: length)
        if length > 0 {
            try recvAll(fd, &payload, count: length)
        }
        return Data(payload)
    }

    private static func sendAll(_ fd: Int32, _ data: Data) throws {
        try data.withUnsafeBytes { raw in
            var sent = 0
            while sent < raw.count {
                let n = send(
                    fd, raw.baseAddress!.advanced(by: sent),
                    raw.count - sent, 0)
                if n < 0 {
                    if errno == EINTR { continue }
                    if errno == EAGAIN || errno == EWOULDBLOCK {
                        throw RMPWireError.timedOut("send")
                    }
                    throw RMPWireError.ioError("send: \(String(cString: strerror(errno)))")
                }
                if n == 0 {
                    throw RMPWireError.connectionFailed("peer closed during send")
                }
                sent += n
            }
        }
    }

    private static func recvAll(_ fd: Int32, _ buffer: inout [UInt8], count: Int) throws {
        var received = 0
        while received < count {
            let n = buffer.withUnsafeMutableBufferPointer { mutable in
                recv(
                    fd, mutable.baseAddress!.advanced(by: received),
                    count - received, 0)
            }
            if n < 0 {
                if errno == EINTR { continue }
                if errno == EAGAIN || errno == EWOULDBLOCK {
                    throw RMPWireError.timedOut("receive")
                }
                throw RMPWireError.ioError("receive: \(String(cString: strerror(errno)))")
            }
            if n == 0 {
                throw RMPWireError.connectionFailed("peer closed mid-message")
            }
            received += n
        }
    }

    // MARK: - Launch lock

    private final class FileLock: @unchecked Sendable {
        private var fd: Int32

        private init(fd: Int32) { self.fd = fd }

        func release() {
            if fd >= 0 {
                flock(fd, LOCK_UN)
                Darwin.close(fd)
                fd = -1
            }
        }

        deinit { release() }

        static func acquire(path: String, timeout: TimeInterval) async throws -> FileLock {
            let fd = open(path, O_CREAT | O_RDWR, 0o600)
            guard fd >= 0 else {
                throw RMPWireError.ioError("launch lock: \(String(cString: strerror(errno)))")
            }
            let deadline = Date().addingTimeInterval(timeout)
            while true {
                if flock(fd, LOCK_EX | LOCK_NB) == 0 {
                    return FileLock(fd: fd)
                }
                if errno != EWOULDBLOCK && errno != EINTR {
                    let message = String(cString: strerror(errno))
                    Darwin.close(fd)
                    throw RMPWireError.ioError("launch lock: \(message)")
                }
                if Date() >= deadline {
                    Darwin.close(fd)
                    throw RMPWireError.timedOut("waiting for another client to launch the app")
                }
                try await Task.sleep(nanoseconds: 50_000_000)
            }
        }
    }
}
