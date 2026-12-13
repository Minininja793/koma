import Darwin
import Foundation

// MARK: - IPC Errors

public enum KomaIPCError: Error, LocalizedError, Sendable {
    case invalidSocketPath(String)
    case socketCreationFailed(Int32)
    case bindFailed(path: String, errno: Int32)
    case listenFailed(Int32)
    case connectionFailed(path: String, errno: Int32)
    case ioFailed(String)
    case timeout(TimeInterval)
    case invalidResponse(String)
    case remoteError(IPCErrorObject)

    public var errorDescription: String? {
        switch self {
        case .invalidSocketPath(let reason):
            return "Invalid Unix domain socket path: \(reason)"
        case .socketCreationFailed(let code):
            return "Failed to create Unix domain socket (errno \(code): \(String(cString: strerror(code))))."
        case .bindFailed(let path, let code):
            return "Failed to bind Unix domain socket at '\(path)' (errno \(code): \(String(cString: strerror(code))))."
        case .listenFailed(let code):
            return "Failed to listen on Unix domain socket (errno \(code): \(String(cString: strerror(code))))."
        case .connectionFailed(let path, let code):
            return "Failed to connect to Unix domain socket at '\(path)' (errno \(code): \(String(cString: strerror(code))))."
        case .ioFailed(let message):
            return "Unix socket IPC I/O error: \(message)"
        case .timeout(let seconds):
            return "Unix socket IPC timed out after \(String(format: "%.2f", seconds))s."
        case .invalidResponse(let message):
            return "Invalid JSON-RPC 2.0 IPC response: \(message)"
        case .remoteError(let error):
            return error.errorDescription
        }
    }
}

// MARK: - Low-Level POSIX Socket Helpers

private enum UnixSocketHelpers {
    static func makeSockAddrUn(path: String) throws -> (sockaddr_un, socklen_t) {
        let utf8 = Array(path.utf8)
        var addr = sockaddr_un()
        let maxLen = MemoryLayout.size(ofValue: addr.sun_path)
        guard !utf8.isEmpty, utf8.count < maxLen else {
            throw KomaIPCError.invalidSocketPath(
                "Socket path '\(path)' is \(utf8.count) UTF-8 bytes; macOS sun_path limit is \(maxLen - 1) bytes."
            )
        }
        addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        addr.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &addr.sun_path) { rawBuf in
            rawBuf.initializeMemory(as: UInt8.self, repeating: 0)
            for (i, byte) in utf8.enumerated() {
                rawBuf[i] = byte
            }
        }
        return (addr, socklen_t(MemoryLayout<sockaddr_un>.size))
    }

    static func disableSigPipe(fd: Int32) {
        var one: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
    }

    static func setTimeouts(fd: Int32, timeout: TimeInterval) {
        let clamped = max(0.05, timeout)
        let secs = Int(floor(clamped))
        let usecs = __darwin_suseconds_t(((clamped - Double(secs)) * 1_000_000.0).rounded())
        var tv = timeval(tv_sec: secs, tv_usec: usecs)
        let len = socklen_t(MemoryLayout<timeval>.size)
        _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, len)
        _ = setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, len)
    }

    static func writeAll(fd: Int32, data: Data, timeout: TimeInterval) throws {
        try data.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return }
            var totalWritten = 0
            let totalBytes = rawBuf.count
            while totalWritten < totalBytes {
                let n = Darwin.write(fd, base.advanced(by: totalWritten), totalBytes - totalWritten)
                if n > 0 {
                    totalWritten += n
                } else if n < 0 {
                    let err = errno
                    if err == EINTR { continue }
                    if err == EAGAIN || err == EWOULDBLOCK {
                        throw KomaIPCError.timeout(timeout)
                    }
                    throw KomaIPCError.ioFailed("write failed (errno \(err): \(String(cString: strerror(err))))")
                } else {
                    throw KomaIPCError.ioFailed("Socket closed while writing.")
                }
            }
        }
    }

    /// Read bytes until `\n` (0x0A) or EOF. Returns `nil` if clean EOF with 0 bytes read.
    static func readLine(fd: Int32, timeout: TimeInterval, maxBytes: Int = 32 * 1024 * 1024) throws -> Data? {
        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 4096)

        while true {
            let n = Darwin.read(fd, &chunk, chunk.count)
            if n > 0 {
                if let nlIndex = chunk[0..<n].firstIndex(of: 0x0A) {
                    buffer.append(contentsOf: chunk[0..<nlIndex])
                    return buffer
                }
                buffer.append(contentsOf: chunk[0..<n])
                if buffer.count > maxBytes {
                    throw KomaIPCError.ioFailed("Line exceeded maximum size of \(maxBytes) bytes.")
                }
            } else if n == 0 {
                return buffer.isEmpty ? nil : buffer
            } else {
                let err = errno
                if err == EINTR { continue }
                if err == EAGAIN || err == EWOULDBLOCK {
                    throw KomaIPCError.timeout(timeout)
                }
                throw KomaIPCError.ioFailed("read failed (errno \(err): \(String(cString: strerror(err))))")
            }
        }
    }

    static func encodeLine<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        var data = try encoder.encode(value)
        data.append(0x0A)
        return data
    }
}

// MARK: - Unix Domain Socket IPC Client

/// Pure-Swift POSIX `AF_UNIX` newline-delimited JSON-RPC 2.0 client for the Koma live GUI bridge.
public final class KomaIPCClient: Sendable {
    public let socketURL: URL
    public let timeout: TimeInterval

    private let idBox = RequestIDCounter()

    public init(socketURL: URL = KomaIPCPaths.socketURL, timeout: TimeInterval = 2.0) {
        self.socketURL = socketURL.standardizedFileURL
        self.timeout = timeout
    }

    /// Non-destructively probes whether a live Koma IPC server is listening on `socketURL`.
    public func isServerAlive() -> Bool {
        let path = socketURL.path
        guard FileManager.default.fileExists(atPath: path) else {
            return false
        }
        guard let (addr, addrLen) = try? UnixSocketHelpers.makeSockAddrUn(path: path) else {
            return false
        }
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { Darwin.close(fd) }

        UnixSocketHelpers.disableSigPipe(fd: fd)
        UnixSocketHelpers.setTimeouts(fd: fd, timeout: min(timeout, 0.5))

        var mutableAddr = addr
        let result = withUnsafePointer(to: &mutableAddr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                Darwin.connect(fd, saPtr, addrLen)
            }
        }
        return result == 0
    }

    /// Send a typed `IPCMethod` JSON-RPC 2.0 request over the Unix domain socket.
    public func send(method: IPCMethod, params: [String: JSONValue]? = nil) throws -> JSONValue {
        try send(method: method.rawValue, params: params)
    }

    /// Send a JSON-RPC 2.0 request over the Unix domain socket and return the decoded `result`.
    public func send(method: String, params: [String: JSONValue]? = nil) throws -> JSONValue {
        let path = socketURL.path
        let (addr, addrLen) = try UnixSocketHelpers.makeSockAddrUn(path: path)

        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw KomaIPCError.socketCreationFailed(errno)
        }
        defer { Darwin.close(fd) }

        UnixSocketHelpers.disableSigPipe(fd: fd)
        UnixSocketHelpers.setTimeouts(fd: fd, timeout: timeout)

        var mutableAddr = addr
        let connectRes = withUnsafePointer(to: &mutableAddr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                Darwin.connect(fd, saPtr, addrLen)
            }
        }
        guard connectRes == 0 else {
            throw KomaIPCError.connectionFailed(path: path, errno: errno)
        }

        let reqId = idBox.next()
        let request = IPCRequest(id: .int(reqId), method: method, params: params)
        let payload = try UnixSocketHelpers.encodeLine(request)
        try UnixSocketHelpers.writeAll(fd: fd, data: payload, timeout: timeout)

        guard let responseData = try UnixSocketHelpers.readLine(fd: fd, timeout: timeout) else {
            throw KomaIPCError.invalidResponse("Server closed connection without sending a response.")
        }

        let response: IPCResponse
        do {
            response = try JSONDecoder().decode(IPCResponse.self, from: responseData)
        } catch {
            throw KomaIPCError.invalidResponse("Failed to decode JSON-RPC response: \(error)")
        }

        if let remoteErr = response.error {
            throw KomaIPCError.remoteError(remoteErr)
        }
        return response.result ?? .null
    }
}

private final class RequestIDCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var current = 0

    func next() -> Int {
        lock.lock()
        current += 1
        let val = current
        lock.unlock()
        return val
    }
}

// MARK: - Unix Domain Socket IPC Server

/// Pure-Swift POSIX `AF_UNIX` newline-delimited JSON-RPC 2.0 server reusable by `KomaApp` and tests.
public final class KomaIPCServer: @unchecked Sendable {
    public let socketURL: URL

    private let handler: @Sendable (IPCRequest) async -> IPCResponse
    private let stateLock = NSLock()
    private let acceptQueue: DispatchQueue
    private let acceptGroup = DispatchGroup()

    private var listenFD: Int32 = -1
    private var running: Bool = false

    public var isRunning: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return running
    }

    public init(
        socketURL: URL = KomaIPCPaths.socketURL,
        handler: @escaping @Sendable (IPCRequest) async -> IPCResponse
    ) {
        self.socketURL = socketURL.standardizedFileURL
        self.handler = handler
        self.acceptQueue = DispatchQueue(label: "com.koma.ipc.server.accept", qos: .userInitiated)
    }

    deinit {
        stop()
    }

    /// Create, bind, and start listening on the Unix domain socket.
    public func start() throws {
        stateLock.lock()
        if running {
            stateLock.unlock()
            return
        }
        stateLock.unlock()

        let path = socketURL.path
        let (addr, addrLen) = try UnixSocketHelpers.makeSockAddrUn(path: path)

        // Ensure parent directory exists
        let parentDir = socketURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parentDir, withIntermediateDirectories: true)

        // Clean any stale socket file at target path
        _ = Darwin.unlink(path)

        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw KomaIPCError.socketCreationFailed(errno)
        }

        UnixSocketHelpers.disableSigPipe(fd: fd)

        var mutableAddr = addr
        let bindRes = withUnsafePointer(to: &mutableAddr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                Darwin.bind(fd, saPtr, addrLen)
            }
        }
        guard bindRes == 0 else {
            let err = errno
            Darwin.close(fd)
            throw KomaIPCError.bindFailed(path: path, errno: err)
        }

        guard Darwin.listen(fd, 16) == 0 else {
            let err = errno
            Darwin.close(fd)
            _ = Darwin.unlink(path)
            throw KomaIPCError.listenFailed(err)
        }

        stateLock.lock()
        self.listenFD = fd
        self.running = true
        stateLock.unlock()

        acceptGroup.enter()
        acceptQueue.async { [weak self] in
            defer { self?.acceptGroup.leave() }
            self?.runAcceptLoop(listenFD: fd)
        }
    }

    /// Stop accepting new connections, close the listening socket, and remove the socket file.
    public func stop() {
        stateLock.lock()
        let wasRunning = running
        let fd = listenFD
        running = false
        listenFD = -1
        stateLock.unlock()

        if fd >= 0 {
            _ = Darwin.shutdown(fd, SHUT_RDWR)
            Darwin.close(fd)
        }
        if wasRunning {
            _ = acceptGroup.wait(timeout: .now() + 1.0)
        }
        _ = Darwin.unlink(socketURL.path)
    }

    // MARK: - Accept & Connection Handling

    private func runAcceptLoop(listenFD: Int32) {
        while isRunning {
            var pfd = pollfd(fd: listenFD, events: Int16(POLLIN), revents: 0)
            let pollRes = Darwin.poll(&pfd, 1, 50)
            if pollRes < 0 {
                if errno == EINTR { continue }
                break
            }
            if pollRes == 0 {
                continue
            }
            if (pfd.revents & Int16(POLLERR | POLLHUP | POLLNVAL)) != 0 {
                break
            }

            let clientFD = Darwin.accept(listenFD, nil, nil)
            if clientFD < 0 {
                let err = errno
                if err == EINTR { continue }
                if !isRunning { break }
                continue
            }

            UnixSocketHelpers.disableSigPipe(fd: clientFD)
            UnixSocketHelpers.setTimeouts(fd: clientFD, timeout: 10.0)

            let requestHandler = self.handler
            Task.detached {
                await Self.handleClient(fd: clientFD, handler: requestHandler)
            }
        }
    }

    private static func handleClient(
        fd: Int32,
        handler: @escaping @Sendable (IPCRequest) async -> IPCResponse
    ) async {
        defer { Darwin.close(fd) }

        while true {
            let lineData: Data?
            do {
                lineData = try UnixSocketHelpers.readLine(fd: fd, timeout: 10.0)
            } catch {
                return
            }

            guard let data = lineData else {
                // Clean EOF (including liveness probe)
                return
            }
            if data.isEmpty {
                continue
            }

            let response: IPCResponse
            do {
                let request = try JSONDecoder().decode(IPCRequest.self, from: data)
                response = await handler(request)
            } catch {
                response = IPCResponse.failure(
                    id: nil,
                    code: IPCErrorObject.parseErrorCode,
                    message: "Failed to parse JSON-RPC 2.0 request: \(error.localizedDescription)"
                )
            }

            do {
                let encoded = try UnixSocketHelpers.encodeLine(response)
                try UnixSocketHelpers.writeAll(fd: fd, data: encoded, timeout: 10.0)
            } catch {
                return
            }
        }
    }
}
